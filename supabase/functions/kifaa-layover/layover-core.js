// KIFAA layover mode: pure planning logic. No network, no accounts, no page access.
// The page renders what this returns; tests/layover.test.js runs the same code in Node.
//
// The one rule: a city plan is offered only when it fits between "out of the airport" and
// "back at the airport", with fixed buffers before BOARDING (not departure). If it doesn't
// fit, the answer is to stay airside. Every number below is a planning assumption, shown to
// the traveller, and not live airport data.
(function (root, factory) {
  const api = factory();
  if (typeof module === "object" && module.exports) module.exports = api;
  else root.KifaaLayover = api;
})(typeof self !== "undefined" ? self : this, function () {
  "use strict";

  const MIN = 60000;
  const DUBAI_OFFSET_MIN = 240; // UTC+4 all year, no daylight saving
  const DAY_MIN = 1440;

  const TIMES = {
    boardingLead: 60,   // boarding is treated as starting this long before departure
    gateBuffer: 75,     // be at the gate this long before boarding
    departureChecks: 60, // check-in area, passport control and security on the way back
    deplane: 20,
    arrivalsPassport: 45,
    bagsOut: 30, bagsBack: 60,   // only when bags are collected in Dubai
    easyOut: 30, easyBack: 30, easyStop: 15, // more time: wheelchair, children, slower walking
  };
  const MIN_WINDOW = 180;       // less than this outside the airport is not worth the risk
  const MAX_LAYOVER = 24 * 60;

  // Opening hours are typical ones, in minutes after midnight in Dubai.
  const STOPS = [
    { id: "mall", zone: "downtown", stay: 90, open: 600, close: 1440 },
    { id: "burj", zone: "downtown", stay: 75, open: 540, close: 1380 },
    { id: "frame", zone: "zabeel", stay: 60, open: 540, close: 1260 },
    { id: "museum", zone: "zabeel", stay: 90, open: 600, close: 1260 },
    { id: "creek", zone: "creek", stay: 75, open: 600, close: 1320 },
  ];
  const DRIVE = { "airport-downtown": 20, "airport-zabeel": 20, "airport-creek": 20,
    "downtown-zabeel": 15, "creek-downtown": 25, "creek-zabeel": 20 };
  const SAME_ZONE = 10; // a walk, not a drive: traffic doesn't change it

  const VISA = ["ok", "none", "unsure"];

  // "2027-01-20T10:00" typed by the traveller is Dubai time, whatever the device's time zone is.
  function parseDubai(text) {
    const m = /^(\d{4})-(\d{2})-(\d{2})T(\d{2}):(\d{2})/.exec(text || "");
    if (!m) return NaN;
    return Date.UTC(+m[1], +m[2] - 1, +m[3], +m[4], +m[5]) - DUBAI_OFFSET_MIN * MIN;
  }
  function toDubaiInput(ms) {
    return new Date(ms + DUBAI_OFFSET_MIN * MIN).toISOString().slice(0, 16);
  }
  const minuteOfDay = (ms) => (((ms / MIN + DUBAI_OFFSET_MIN) % DAY_MIN) + DAY_MIN) % DAY_MIN;

  function travel(a, b, traffic) {
    if (a === b) return SAME_ZONE;
    return DRIVE[[a, b].sort().join("-")] + traffic;
  }

  // Earliest start at or after `at` that finishes before closing time.
  function openStart(stop, at, stay) {
    const m = minuteOfDay(at);
    if (m < stop.open) return at + (stop.open - m) * MIN;
    if (m + stay <= stop.close) return at;
    return at + (DAY_MIN - m + stop.open) * MIN;
  }

  function schedule(stops, w, traffic, easy) {
    let at = w.exitAt, zone = "airport", leaveAirport = null;
    const out = [];
    for (const s of stops) {
      const stay = s.stay + (easy ? TIMES.easyStop : 0);
      const drive = travel(zone, s.zone, traffic);
      const start = openStart(s, at + drive * MIN, stay);
      if (leaveAirport === null) leaveAirport = start - drive * MIN; // wait airside, not on the pavement
      const end = start + stay * MIN;
      out.push({ id: s.id, zone: s.zone, start, end, drive });
      at = end; zone = s.zone;
    }
    const driveBack = travel(zone, "airport", traffic);
    return { stops: out, leaveAirport, driveBack, leaveBy: w.backBy - driveBack * MIN,
             fits: at + driveBack * MIN <= w.backBy };
  }

  function windowFor(trip) {
    const ev = trip.events;
    const out = TIMES.deplane + TIMES.arrivalsPassport + (trip.bags ? TIMES.bagsOut : 0) + (trip.easy ? TIMES.easyOut : 0);
    const back = TIMES.departureChecks + (trip.bags ? TIMES.bagsBack : 0) + (trip.easy ? TIMES.easyBack : 0) + ev.gate;
    const landAt = trip.landAt + ev.delay * MIN;
    const boardAt = trip.departAt - TIMES.boardingLead * MIN;
    const gateBy = boardAt - TIMES.gateBuffer * MIN;
    const exitAt = landAt + out * MIN;
    const backBy = gateBy - back * MIN;
    return { landAt, exitAt, backBy, gateBy, boardAt, departAt: trip.departAt,
             outMin: out, backMin: back, minutes: Math.round((backBy - exitAt) / MIN) };
  }

  // The whole decision. Outcomes:
  //   city        a plan that fits
  //   airside     stay in the airport (reason: visa | short | closed)
  //   return_now  already in the city and nothing fits any more
  function plan(trip) {
    const w = windowFor(trip);
    const base = { window: w, stops: [], dropped: [] };
    if (trip.visa !== "ok") return Object.assign(base, { outcome: "airside", reason: "visa" });
    const refuse = (reason) => Object.assign(base, trip.outside
      ? { outcome: "return_now", reason } : { outcome: "airside", reason });
    if (!trip.outside && w.minutes < MIN_WINDOW) return refuse("short");
    const kept = [];
    let best = null;
    for (const id of trip.wants) {
      const stop = STOPS.find((s) => s.id === id);
      const tryIt = schedule(kept.concat(stop), w, trip.events.traffic, trip.easy);
      if (tryIt.fits) { kept.push(stop); best = tryIt; } else base.dropped.push(id);
    }
    if (!best) {
      // Would the first choice fit if everything were open? Then the hours are the problem.
      const first = STOPS.find((s) => s.id === trip.wants[0]);
      const anyTime = schedule([Object.assign({}, first, { open: 0, close: DAY_MIN * 2 })], w, trip.events.traffic, trip.easy);
      return refuse(anyTime.fits ? "closed" : "short");
    }
    return Object.assign(base, { outcome: "city", reason: null, stops: best.stops,
      leaveAirport: best.leaveAirport, driveBack: best.driveBack, leaveBy: best.leaveBy });
  }

  function start(input) {
    const landAt = input.landAt, departAt = input.departAt;
    if (!Number.isFinite(landAt) || !Number.isFinite(departAt)) return { ok: false, error: "times" };
    const length = (departAt - landAt) / MIN;
    if (length <= 0) return { ok: false, error: "order" };
    if (length > MAX_LAYOVER) return { ok: false, error: "too_long" };
    if (!VISA.includes(input.visa)) return { ok: false, error: "visa" };
    const wants = STOPS.map((s) => s.id).filter((id) => (input.wants || []).includes(id));
    if (!wants.length) return { ok: false, error: "stops" };
    const trip = { landAt, departAt, visa: input.visa, wants, bags: !!input.bags, easy: !!input.easy,
      outside: false, events: { delay: 0, traffic: 0, gate: 0 }, car: null, changes: [] };
    trip.plan = plan(trip);
    return { ok: true, trip };
  }

  // Something changed (demo buttons stand in for live flight, traffic and gate feeds).
  // The plan only ever shrinks here: a dropped stop doesn't come back by itself.
  function update(trip, kind, minutes) {
    if (kind === "outside") {
      if (trip.plan.outcome !== "city" || trip.outside) return { ok: false, error: "not_now" };
      trip.outside = true;
      trip.changes.push({ kind, minutes: 0, dropped: [], from: trip.plan.leaveBy, to: trip.plan.leaveBy, outcome: "city", carVoided: false });
      return { ok: true, change: trip.changes[trip.changes.length - 1] };
    }
    if (!["delay", "traffic", "gate"].includes(kind) || !(minutes > 0)) return { ok: false, error: "bad_event" };
    if (kind === "delay" && trip.outside) return { ok: false, error: "already_landed" };
    if (trip.plan.outcome !== "city") return { ok: false, error: "not_now" };
    const before = trip.plan;
    trip.wants = before.stops.map((s) => s.id);
    trip.events[kind] += minutes;
    trip.plan = plan(trip);
    const moved = trip.plan.outcome !== "city" || trip.plan.leaveBy !== before.leaveBy
      || trip.plan.stops.length !== before.stops.length;
    // An approval covers exactly what was shown. If the pick-up changes, it no longer applies.
    let carVoided = false;
    if (moved && trip.car) { carVoided = trip.car.status === "approved"; trip.car = null; }
    const change = { kind, minutes, dropped: trip.plan.outcome === "city" ? trip.plan.dropped : before.stops.map((s) => s.id),
      from: before.leaveBy, to: trip.plan.outcome === "city" ? trip.plan.leaveBy : null,
      outcome: trip.plan.outcome, carVoided };
    trip.changes.push(change);
    return { ok: true, change };
  }

  // The car back to the airport: asked for, then approved or denied. Always simulated.
  function carRequest(trip) {
    if (trip.plan.outcome !== "city") return null;
    const last = trip.plan.stops[trip.plan.stops.length - 1];
    return { from: last.id, pickupAt: trip.plan.leaveBy };
  }
  function decideCar(trip, action, shown) {
    const now = carRequest(trip);
    if (!now) return { ok: false, error: "no_plan" };
    if (trip.car) return { ok: false, error: "already_decided" };
    if (!shown || shown.from !== now.from || shown.pickupAt !== now.pickupAt) return { ok: false, error: "changed" };
    if (action !== "approve" && action !== "deny") return { ok: false, error: "bad_action" };
    trip.car = Object.assign({ status: action === "approve" ? "approved" : "denied" }, now);
    return { ok: true, car: trip.car };
  }

  return { start, plan, update, carRequest, decideCar, parseDubai, toDubaiInput, windowFor,
           STOPS, TIMES, MIN_WINDOW, MAX_LAYOVER, MIN };
});
