// Run: deno run --allow-read proactive_test.ts   (KIFAA's own calendar suggestions)
import { readFileSync } from "node:fs";
import { buttons, clashProposal, driveProposal, fromGoogle, parseCallback, proposalMessage, proposalParams, type CalEvent } from "./proactive.ts";
import { checkStoredParams } from "./caltime.ts";
let pass = 0, fail = 0;
const ok = (c: boolean, m: string) => { c ? pass++ : (fail++, console.log("FAIL", m)); };
const at = (s: string) => Date.parse(`2027-01-20T${s}:00+04:00`);
const NOW = at("08:00");
Date.now = () => NOW;
const ev = (id: string, s: string, e: string, o: Partial<CalEvent> = {}): CalEvent => ({ id, title: id, start: at(s), end: at(e),
  timezone: "Asia/Dubai", busy: true, declined: false, organizerSelf: true, ...o });

const clash = clashProposal([ev("sync1", "09:30", "10:30", { organizerSelf: false }), ev("call1", "10:00", "10:30")], NOW)!;
ok(clash?.event.id === "call1" && clash.newStart === at("10:30"), "moves the user's own later meeting to when the first ends");
ok(clashProposal([ev("a1", "09:30", "10:30"), ev("b1", "10:00", "10:30", { organizerSelf: false })], NOW) === null, "never moves someone else's meeting");
ok(clashProposal([ev("a1", "09:30", "10:30"), ev("b1", "10:30", "11:00")], NOW) === null, "back to back is not a clash");
ok(clashProposal([ev("a1", "09:30", "10:30"), ev("b1", "10:00", "10:30", { busy: false })], NOW) === null, "free time doesn't clash");
const drive = driveProposal([ev("review", "15:00", "15:30")], at("15:20"), at("16:00"), "Dentist", NOW)!;
ok(drive?.newStart === at("17:00"), "drive: moved to an hour after the appointment starts");
ok(driveProposal([ev("review", "08:10", "09:00")], at("08:20"), at("09:30"), "Dentist", NOW) === null, "leaves a meeting starting within 15 minutes");
const p = proposalParams(clash, NOW);
ok(p.change === "update" && checkStoredParams("update_calendar_event", p) === null, "the proposal is a valid stored change");
const id = "0a1b2c3d-0000-4000-8000-0123456789ab", b = buttons("ask", id, "deadbeefcafe", "en").inline_keyboard[0];
ok(b.every((x) => x.callback_data.length <= 64), "buttons fit Telegram's limit");
const cb = parseCallback(b[0].callback_data);
ok(cb?.step === "a" && cb.requestId === id && cb.hash8 === "deadbeef", "button carries the request and hash");
ok(parseCallback("kc:a:bad:deadbeef") === null && parseCallback(null) === null, "bad button data is refused");
ok(fromGoogle({ id: "x", start: { date: "2027-01-20" }, end: { date: "2027-01-21" } }, "Asia/Dubai") === null, "all-day events are ignored");
for (const l of ["en", "ar"] as const) ok(!/undefined|null|NaN/.test(proposalMessage(drive, l)), "message " + l);
const read = (f: string) => readFileSync(new URL(f, import.meta.url), "utf8");
ok(read("./proactive.ts") === read("../kifaa-brief/proactive.ts"), "the two copies of proactive.ts match");
ok(["../kifaa-brief", "../kifaa-watcher"].every((d) => read(d + "/caltime.ts") === read("../kifaa-mcp/caltime.ts")), "the copies of caltime.ts match");
console.log(`${pass} passed, ${fail} failed`);
if (fail) throw new Error("tests failed");
