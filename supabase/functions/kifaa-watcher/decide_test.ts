// Run: node --experimental-strip-types --no-warnings decide_test.ts   (17 checks of the watcher's message rules)
import { decide, type Prev } from "./decide.ts";
const M = 60_000;
const now = new Date("2026-12-10T10:00:00Z");
const due = (min: number) => new Date(now.getTime() + min * M);
const base: Prev = { isNew: false, messagesSent: 1, alertsSent: 0, notifiedDurationS: 1200, notifiedState: "on_time",
  notifiedDelayS: 0, nudgeSent: false, goodSent: false, lastMessageAt: new Date(now.getTime() - 20 * M) };
let fail = 0;
function check(name: string, got: unknown, want: unknown) {
  const ok = JSON.stringify(got) === JSON.stringify(want);
  if (!ok) fail++;
  console.log(`${ok ? "PASS" : "FAIL"} ${name}: got ${JSON.stringify(got)}${ok ? "" : ` want ${JSON.stringify(want)}`}`);
}
// event in 60 min, 20 min drive: leave-by in 30 min
let d = decide(now, due(60), 1200, { ...base, isNew: true, messagesSent: 0, lastMessageAt: null });
check("first check sends the plan", [d.kind, d.state, (d.leaveBy.getTime() - now.getTime()) / M], ["plan", "on_time", 30]);
d = decide(now, due(60), 1260, base);
check("1 more minute: nothing, next check in 5 (within 30 min of leave-by)", [d.kind, (d.nextCheck.getTime() - now.getTime()) / M], [null, 5]);
d = decide(now, due(90), 1260, base);
check("far from leave-by: next check in 10", (d.nextCheck.getTime() - now.getTime()) / M, 10);
d = decide(now, due(60), 1200 + 240, base);
check("4 min worse: nothing", d.kind, null);
d = decide(now, due(60), 1200 + 480, base);
check("8 min and 40% worse: worse alert", [d.kind, d.state], ["worse", "on_time"]);
d = decide(now, due(60), 1200 + 480, { ...base, lastMessageAt: new Date(now.getTime() - 4 * M) });
check("worse but last message 4 min ago: wait for the gap", [d.kind, (d.nextCheck.getTime() - now.getTime()) / M], [null, 5]);
// event in 30 min, 35 min drive: late by 5
d = decide(now, due(30), 2100, base);
check("trip becomes late: late alert with delay", [d.kind, d.state, d.delayS / 60], ["late", "late", 5]);
d = decide(now, due(30), 2400, { ...base, notifiedState: "late", notifiedDelayS: 300, notifiedDurationS: 2100, alertsSent: 1 });
check("still late, delay grew 5 min: nothing", d.kind, null);
d = decide(now, due(30), 2820, { ...base, notifiedState: "late", notifiedDelayS: 300, notifiedDurationS: 2100, alertsSent: 1 });
check("still late, delay grew 12 min: late again", [d.kind, d.delayS / 60], ["late", 17]);
d = decide(now, due(30), 2820, { ...base, notifiedState: "late", notifiedDelayS: 300, alertsSent: 3 });
check("3 alerts already: nothing", d.kind, null);
// event in 33 min, 20 min drive: leave-by in 3 min -> tight
d = decide(now, due(33), 1200, base);
check("leave-by in 3 min: nudge", [d.kind, d.state], ["nudge", "tight"]);
d = decide(now, due(33), 1200, { ...base, nudgeSent: true });
check("nudge already sent: nothing", d.kind, null);
// back on time after late
d = decide(now, due(60), 1200, { ...base, notifiedState: "late", notifiedDelayS: 300, notifiedDurationS: 3900 });
check("late then on time: good news", [d.kind, d.state], ["good", "on_time"]);
d = decide(now, due(60), 1200, { ...base, notifiedState: "late", goodSent: true });
check("good news only once", d.kind, null);
d = decide(now, due(60), 1200, { ...base, messagesSent: 5 });
check("5 messages already: nothing", d.kind, null);
// done rules
d = decide(now, due(10), 1200, base);
check("leave-by 20 min ago: stop tracking", d.done, true);
d = decide(now, due(31), 1200, base);
check("leave-by in 1 min: keep tracking", d.done, false);
// nudge timing: event in 60 min, 20 min drive -> leave-by in 30 min; a check lands 4.5 min before leave-by when that is sooner
d = decide(now, due(38), 1200, base);
check("leave-by in 8 min: next check 4.5 min before leave-by", (d.nextCheck.getTime() - now.getTime()) / M, 3.5);
d = decide(now, due(38), 1200, { ...base, nudgeSent: true });
check("nudge already sent: normal 5-min recheck", (d.nextCheck.getTime() - now.getTime()) / M, 5);
// finished on the last useful check: leave-by 12 min ago, next check would be past leave-by + 15
d = decide(now, due(18), 1200, { ...base, nudgeSent: true });
check("last check marks done", d.done, true);
// the original test case: plan at 14:50 for 15:39, 22-min drive -> leave-by 15:06:30; check at 15:01:00 -> next at 15:02:00
d = decide(new Date("2026-12-10T11:01:00Z"), new Date("2026-12-10T11:39:00Z"), 1350, { ...base, notifiedDurationS: 1350, lastMessageAt: new Date("2026-12-10T10:50:04Z") });
check("real case: nudge check at 15:02 (4.5 min before 15:06:30)", d.nextCheck.toISOString(), "2026-12-10T11:02:00.000Z");
console.log(fail ? `${fail} FAILED` : "all passed");
process.exit(fail ? 1 : 0);
