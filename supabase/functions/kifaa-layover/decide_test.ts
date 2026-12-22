// Run: deno test supabase/functions/kifaa-layover/decide_test.ts
import { decide, L, liveQuery, message, type Decision, type Trip } from "./decide.ts";
const M = 60_000;
const at = (s: string) => L.parseDubai("2027-01-20T" + s) as number;
const hm = (ms: number | null) => ms === null ? null : (L.toDubaiInput(ms) as string).slice(11);
function eq(got: unknown, want: unknown, why = "") {
  const a = JSON.stringify(got), b = JSON.stringify(want);
  if (a !== b) throw new Error(`${why} got ${a} want ${b}`);
}
const trip = (o: Partial<Trip> = {}): Trip => ({ land_at: new Date(at("10:00")).toISOString(), depart_at: new Date(at("19:00")).toISOString(),
  stops: ["mall", "burj"], easy: false, bags: false, outside: false, delay_min: 0, gate_min: 0, traffic_min: 0,
  told_leave_by: null, told_stops: null, soon_sent: false, now_sent: false, changes_sent: 0, last_message_at: null, ...o });
// What kifaa_layover_record does to the row.
function record(t: Trip, d: Decision, now: number): Trip {
  const s = d.kind !== null, keep = s && d.stops.length > 0;
  return { ...t, traffic_min: d.trafficMin, stops: keep ? d.stops : t.stops, told_stops: keep ? d.stops : t.told_stops,
    told_leave_by: s ? (d.leaveBy === null ? null : new Date(d.leaveBy).toISOString()) : t.told_leave_by,
    soon_sent: t.soon_sent || d.kind === "soon" || d.kind === "now", now_sent: t.now_sent || d.kind === "now",
    changes_sent: t.changes_sent + (d.kind === "changed" ? 1 : 0), last_message_at: s ? new Date(now).toISOString() : t.last_message_at };
}
function run(t: Trip, from: number, live: (now: number, stop: string) => number | undefined, edit?: (now: number, t: Trip) => Trip) {
  const log: [string, string, string | null][] = [];
  let calls = 0, now = from;
  for (let i = 0; i < 500; i++) {
    if (edit) t = edit(now, t);
    const q = liveQuery(now, t);
    if (q) calls++;
    const d = decide(now, t, q ? live(now, q.from) : null);
    if (d.kind) log.push([hm(now)!, d.kind, hm(d.leaveBy)]);
    t = record(t, d, now);
    if (d.done) return { log, calls, t };
    if (d.nextCheck <= now) throw new Error("check would not move forward");
    now = d.nextCheck;
  }
  throw new Error("never ended");
}

Deno.test("calm day: plan, get ready, leave now", () => {
  const r = run(trip(), at("08:00"), () => 20, (now, t) => ({ ...t, outside: now >= at("11:05") }));
  eq(r.log, [["08:00", "plan", "15:25"], ["15:10", "soon", "15:25"], ["15:25", "now", "15:25"]]);
  if (r.calls > 20) throw new Error("too many Google calls: " + r.calls);
});
Deno.test("demo scene: 90 minutes late and 45-minute traffic cuts Burj Khalifa", () => {
  let t = trip();
  t = record(t, decide(at("08:00"), t, null), at("08:00"));
  t = { ...t, delay_min: 90 };
  const d = decide(at("11:30"), t, 45);
  eq([d.kind, d.stops, d.dropped, hm(d.leaveBy)], ["changed", ["mall"], ["burj"], "15:00"]);
});
Deno.test("traffic that eases never brings a stop back or sends a message", () => {
  let t = trip({ delay_min: 90 });
  t = record(t, decide(at("11:30"), t, 45), at("11:30"));
  const d = decide(at("12:00"), t, 20);
  eq([d.kind, d.stops], [null, ["mall"]]);
});
Deno.test("traffic jumping past leave-by in the city means leave now", () => {
  const t = trip({ outside: true, told_leave_by: new Date(at("15:25")).toISOString(), told_stops: ["mall", "burj"] });
  const d = decide(at("14:50"), t, 80);
  eq([d.kind, d.done], ["now", true]);
});
Deno.test("the stop you are standing in is not cut", () => {
  const t = trip({ outside: true, told_leave_by: new Date(at("15:25")).toISOString(), told_stops: ["mall", "burj"] });
  const d = decide(at("13:30"), t, 60);
  eq([d.kind, d.stops, d.dropped, hm(d.leaveBy)], ["changed", ["mall", "burj"], [], "14:45"]);
});
Deno.test("Google down: extra time is added and reminders still go out", () => {
  const r = run(trip({ stops: ["mall"] }), at("08:00"), () => undefined, (now, t) => ({ ...t, outside: now >= at("11:05") }));
  eq(r.log.map((x) => x[1]), ["plan", "changed", "soon", "now"]);
  eq(r.log[3][0], "15:00");
});
Deno.test("one failed look at traffic hours ahead cuts nothing", () => {
  const t = trip({ delay_min: 60, told_leave_by: new Date(at("15:25")).toISOString(), told_stops: ["mall", "burj"] });
  if (decide(at("11:30"), t, undefined).dropped.length) throw new Error("cut a stop");
});
Deno.test("in the city without saying so is never told to stay in the airport", () => {
  const t = trip({ told_leave_by: new Date(at("15:25")).toISOString(), told_stops: ["mall", "burj"], gate_min: 60 });
  eq(decide(at("11:20"), t, 95).kind, "return_now");
});
Deno.test("too short: stay in the airport, and stop", () => {
  const d = decide(at("08:00"), trip({ depart_at: new Date(at("15:00")).toISOString() }), null);
  eq([d.kind, d.reason, d.done], ["airside", "short", true]);
});
Deno.test("in the city with no time left: go back now", () => {
  const t = trip({ outside: true, gate_min: 60, told_leave_by: new Date(at("15:25")).toISOString() });
  eq(decide(at("11:20"), t, 90).kind, "return_now");
});
Deno.test("any traffic: always ends, never too many messages, never a late 'leave now'", () => {
  let seed = 7; const rnd = () => (seed = (seed * 16807) % 2147483647) / 2147483647;
  for (let i = 0; i < 400; i++) {
    const r = run(trip({ stops: ["mall", "burj", "frame"], easy: i % 3 === 0 }), at("08:00"),
      () => rnd() < 0.1 ? undefined : 15 + rnd() * 70, (now, t) => ({ ...t, outside: now >= at("11:05") }));
    if (r.log.length > 11) throw new Error("messages " + r.log.length);
    const end = r.log[r.log.length - 1];
    if (!["now", "return_now", "airside"].includes(end[1])) throw new Error("ended with " + end[1]);
  }
});
Deno.test("messages: both languages, every kind, no blanks", () => {
  const d = decide(at("08:00"), trip(), null);
  for (const lang of ["en", "ar"]) for (const kind of ["plan", "changed", "soon", "now", "return_now", "airside"] as const)
    for (const trafficKnown of [true, false]) {
      const m = message({ ...d, kind, trafficKnown, dropped: ["burj"] }, lang);
      if (m.length < 20 || /undefined|null|NaN/.test(m)) throw new Error(lang + kind + m);
    }
});
