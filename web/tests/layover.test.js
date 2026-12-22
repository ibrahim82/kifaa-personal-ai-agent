// Layover mode: planning rules and page wiring. Run: node --test tests/layover.test.js
"use strict";
const test = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");
const L = require("../layover-core.js");
const html = fs.readFileSync(path.join(__dirname, "..", "index.html"), "utf8");

const at = (s) => L.parseDubai("2027-01-20T" + s);
const hm = (ms) => L.toDubaiInput(ms).slice(11);
const go = (o) => {
  const out = L.start(Object.assign({ landAt: at("10:00"), departAt: at("19:00"), visa: "ok", wants: ["mall", "burj"] }, o));
  assert.ok(out.ok, out.error);
  return out.trip;
};

test("times are read as Dubai time on any device", () => {
  assert.equal(at("10:00"), Date.UTC(2027, 0, 20, 6, 0));
  assert.equal(L.toDubaiInput(at("10:00")), "2027-01-20T10:00");
});

test("9-hour layover: Dubai Mall and Burj Khalifa fit, counted back from boarding", () => {
  const p = go().plan;
  assert.equal(p.outcome, "city");
  assert.deepEqual(p.stops.map((s) => s.id), ["mall", "burj"]);
  assert.equal(hm(p.window.boardAt), "18:00");
  assert.equal(hm(p.window.gateBy), "16:45"); // 75 minutes before boarding
  assert.equal(hm(p.window.backBy), "15:45");
  assert.equal(hm(p.leaveBy), "15:25");
});

test("demo scene: 90 minutes late plus traffic cuts one stop and moves leave-by earlier", () => {
  const trip = go();
  L.update(trip, "delay", 90);
  const { change } = L.update(trip, "traffic", 25);
  assert.equal(trip.plan.outcome, "city");
  assert.deepEqual(trip.plan.stops.map((s) => s.id), ["mall"]);
  assert.equal(hm(trip.plan.leaveBy), "15:00");
  assert.equal(hm(trip.plan.window.gateBy), "16:45"); // the gate promise never moves
  assert.ok(change.to < change.from);
});

test("no visa, or not sure, never gets a city plan", () => {
  for (const visa of ["none", "unsure"]) {
    const p = go({ visa }).plan;
    assert.equal(p.outcome, "airside"); assert.equal(p.reason, "visa"); assert.equal(p.stops.length, 0);
  }
});

test("a short window is refused", () => {
  const p = go({ departAt: at("16:00") }).plan;
  assert.equal(p.outcome, "airside"); assert.equal(p.reason, "short");
});

test("a night layover is refused because places are closed", () => {
  const p = go({ landAt: L.parseDubai("2027-01-20T23:30"), departAt: L.parseDubai("2027-01-21T09:00") }).plan;
  assert.equal(p.outcome, "airside"); assert.equal(p.reason, "closed");
});

test("early landing waits airside until the first place opens", () => {
  const p = go({ landAt: at("04:00"), wants: ["mall"] }).plan;
  assert.equal(hm(p.stops[0].start), "10:00"); assert.equal(hm(p.leaveAirport), "09:40");
});

test("once in the city, a collapsed window means go back now", () => {
  const trip = go();
  assert.ok(L.update(trip, "outside").ok);
  assert.equal(L.update(trip, "delay", 90).error, "already_landed");
  for (let i = 0; i < 9 && trip.plan.outcome === "city"; i++) L.update(trip, "traffic", 25);
  assert.equal(trip.plan.outcome, "return_now");
});

test("the plan only shrinks, and every city plan always fits its window", () => {
  const ids = L.STOPS.map((s) => s.id);
  let cities = 0, refusals = 0;
  for (let land = 0; land < 24; land++) for (let len = 1; len <= 24; len++)
    for (const easy of [false, true]) for (const bags of [false, true]) {
      const landAt = at("00:00") + land * 60 * L.MIN;
      const trip = go({ landAt, departAt: landAt + len * 60 * L.MIN, wants: ids, easy, bags });
      let last = Infinity;
      for (const ev of [null, ["delay", 45], ["traffic", 25], ["gate", 15], ["traffic", 25]]) {
        if (ev) L.update(trip, ev[0], ev[1]);
        const p = trip.plan;
        if (p.outcome !== "city") { refusals++; assert.equal(p.stops.length, 0); break; }
        cities++;
        assert.ok(p.stops.length <= last); last = p.stops.length;
        assert.ok(p.window.minutes >= L.MIN_WINDOW);
        assert.ok(p.leaveAirport >= p.window.exitAt);
        assert.ok(p.stops[p.stops.length - 1].end <= p.leaveBy);
        assert.equal(p.leaveBy + p.driveBack * L.MIN, p.window.backBy);
        assert.ok(p.window.boardAt - p.window.gateBy >= 75 * L.MIN);
        for (const s of p.stops) {
          const d = L.STOPS.find((x) => x.id === s.id), m = Number(hm(s.start).slice(0, 2)) * 60 + Number(hm(s.start).slice(3));
          assert.ok(m >= d.open && m + (s.end - s.start) / L.MIN <= d.close, s.id + " open");
        }
      }
    }
  assert.ok(cities > 100 && refusals > 100);
});

test("the car needs approval of exactly what was shown, and a change cancels it", () => {
  const trip = go();
  const shown = L.carRequest(trip);
  assert.equal(L.decideCar(trip, "approve", Object.assign({}, shown, { pickupAt: 1 })).error, "changed");
  assert.ok(L.decideCar(trip, "approve", shown).ok);
  assert.equal(L.decideCar(trip, "approve", shown).error, "already_decided");
  const { change } = L.update(trip, "traffic", 25);
  assert.equal(change.carVoided, true); assert.equal(trip.car, null);
});

test("bad input is explained, not planned", () => {
  const s = (o) => L.start(Object.assign({ landAt: at("10:00"), departAt: at("19:00"), visa: "ok", wants: ["mall"] }, o)).error;
  assert.equal(s({ landAt: NaN }), "times"); assert.equal(s({ departAt: at("09:00") }), "order");
  assert.equal(s({ departAt: at("19:00") + 24 * 60 * L.MIN }), "too_long");
  assert.equal(s({ visa: "" }), "visa"); assert.equal(s({ wants: [] }), "stops");
});

test("page: layover strings exist in both languages and the script is loaded", () => {
  const en = html.slice(html.indexOf("\n  en: {"), html.indexOf("\n  ar: {")), ar = html.slice(html.indexOf("\n  ar: {"));
  const keys = (b) => new Set([...b.matchAll(/\b(lay[A-Z][A-Za-z0-9]*)\s*:/g)].map((m) => m[1]));
  const a = [...keys(en)].sort(), b = [...keys(ar)].sort();
  assert.ok(a.length > 40); assert.deepEqual(a, b);
  for (const m of html.matchAll(/(?:data-t(?:-label)?="|\bt\(")(lay[A-Za-z0-9]+)"/g)) assert.ok(a.includes(m[1]), m[1]);
  assert.ok(html.includes('<script src="layover-core.js"></script>'));
});
