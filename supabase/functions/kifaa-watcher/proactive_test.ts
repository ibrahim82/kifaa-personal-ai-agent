// Run: node --experimental-strip-types --no-warnings proactive_test.ts   (proactive calendar fixes)
import { readFileSync } from "node:fs";
import {
  buttons, callbackData, clashProposal, driveProposal, fromGoogle, isFree, parseCallback, proposalMessage,
  proposalParams, proposalSummary, type CalEvent,
} from "./proactive.ts";
import { checkStoredParams, googleBody } from "./caltime.ts";

let fail = 0, n = 0;
function check(name: string, got: unknown, want: unknown) {
  n++;
  const ok = JSON.stringify(got) === JSON.stringify(want);
  if (!ok) fail++;
  console.log(`${ok ? "PASS" : "FAIL"} ${name}: got ${JSON.stringify(got)}${ok ? "" : ` want ${JSON.stringify(want)}`}`);
}

const TZ = "Asia/Dubai";
const day = "2026-12-14";
const at = (hm: string) => Date.parse(`${day}T${hm}:00+04:00`);
const local = (t: number) => new Intl.DateTimeFormat("en-GB", { timeZone: TZ, hour: "2-digit", minute: "2-digit", hourCycle: "h23" }).format(t);
const ev = (id: string, s: string, e: string, extra: Partial<CalEvent> = {}): CalEvent =>
  ({ id: id + "_event", title: id, start: at(s), end: at(e), timezone: TZ, busy: true, declined: false, organizerSelf: true, ...extra });
const now = at("08:00");

// ------------------------------------------------------------------ drive window
// Leave at 10:20 for an 11:00 dentist; a 10:30-11:00 call sits in the drive.
let evs = [ev("Supplier call", "10:30", "11:00"), ev("Standup", "09:00", "09:15")];
let p = driveProposal(evs, at("10:20"), at("11:00"), "Dentist", now);
check("drive: picks the meeting inside the drive window", p?.event.title, "Supplier call");
check("drive: first free slot from 1h after the appointment, rounded", p && [local(p.newStart), local(p.newEnd)], ["12:00", "12:30"]);

evs = [ev("Supplier call", "10:30", "11:00"), ev("Lunch", "12:00", "13:00")];
p = driveProposal(evs, at("10:20"), at("11:00"), "Dentist", now);
check("drive: skips a busy slot", p && local(p.newStart), "13:00");

evs = [ev("Supplier call", "10:30", "11:00", { organizerSelf: false })];
check("drive: never moves someone else's meeting", driveProposal(evs, at("10:20"), at("11:00"), "Dentist", now), null);

evs = [ev("Supplier call", "10:30", "11:00", { busy: false })];
check("drive: ignores a free (transparent) event", driveProposal(evs, at("10:20"), at("11:00"), "Dentist", now), null);

evs = [ev("Supplier call", "10:30", "11:00")];
check("drive: leaves a meeting starting within 15 minutes alone", driveProposal(evs, at("10:20"), at("11:00"), "Dentist", at("10:20")), null);

evs = [ev("Supplier call", "11:00", "11:30")];
check("drive: a meeting starting exactly at the appointment is not in the drive", driveProposal(evs, at("10:20"), at("11:00"), "Dentist", now), null);

evs = [ev("Late call", "20:00", "21:30"), ev("Busy", "21:30", "23:59")];
check("drive: no slot after 22:00 means no proposal", driveProposal(evs, at("19:50"), at("20:30"), "Dinner", now), null);

evs = [ev("Workshop", "09:00", "14:00")];
check("drive: a meeting longer than 4 hours is not offered", driveProposal(evs, at("10:20"), at("11:00"), "Dentist", now), null);

// ------------------------------------------------------------------ clashes
evs = [ev("Team sync", "09:30", "10:30"), ev("Call with supplier", "10:00", "10:30")];
p = clashProposal(evs, now);
check("clash: moves the later one to when the earlier ends", p && [p.event.title, local(p.newStart), local(p.newEnd), p.other],
  ["Call with supplier", "10:30", "11:00", "Team sync"]);

evs = [ev("Team sync", "09:30", "10:30"), ev("Call with supplier", "10:00", "10:30"), ev("Review", "10:30", "11:30")];
p = clashProposal(evs, now);
check("clash: steps past a busy slot", p && local(p.newStart), "11:30");

evs = [ev("Team sync", "09:30", "10:30"), ev("Call with supplier", "10:00", "10:30", { organizerSelf: false })];
check("clash: someone else's meeting is not moved", clashProposal(evs, now), null);

evs = [ev("Team sync", "09:30", "10:30"), ev("Call", "10:00", "10:30", { declined: true })];
check("clash: a declined meeting is no clash", clashProposal(evs, now), null);

evs = [ev("Team sync", "09:30", "10:30"), ev("Call", "10:00", "10:30")];
check("clash: too close to now, no proposal", clashProposal(evs, at("09:45")), null);

check("isFree respects the excluded event", [isFree(evs, at("10:00"), at("10:30"), "Call_event"), isFree(evs, at("10:00"), at("10:30"), "x")], [false, false]);
check("isFree finds a gap", isFree(evs, at("10:30"), at("11:00"), "Call_event"), true);

// ------------------------------------------------------------------ the approved parameters
p = clashProposal([ev("Team sync", "09:30", "10:30"), ev("Call with supplier", "10:00", "10:30")], now)!;
const params: any = proposalParams(p, now);
check("params: a normal calendar update", [params.calendar, params.change, params.event_id], ["primary", "update", "Call with supplier_event".replace(/ /g, " ")]);
check("params: new times in the event's zone", params.set, { all_day: false, start: "2026-12-14T10:30:00", end: "2026-12-14T11:00:00", timezone: TZ });
check("params: before shows the old time", params.before.when, "Mon 14 Dec 2026, 10:00–10:30 (Asia/Dubai)");
// The event id must pass the execution check; a real Google id has no spaces.
const realId = { ...p, event: { ...p.event, id: "abc123def456" } };
check("params: pass the same check execute_calendar_change uses", checkStoredParams("update_calendar_event", proposalParams(realId, now)), null);
check("params: Google body is a time change only", Object.keys(googleBody(params.set)), ["start", "end"]);

check("summary says why and that nothing changes yet", proposalSummary(p),
  'Move "Call with supplier" from 10:00–10:30 to 10:30–11:00 today (Asia/Dubai), because it overlaps "Team sync". KIFAA suggested this; nothing changes until you approve.');
check("message (en) names both times", proposalMessage(p, "en").includes("(10:00–10:30)") && proposalMessage(p, "en").includes("Move it to 10:30–11:00"), true);
check("message (ar) is Arabic", /[؀-ۿ]/.test(proposalMessage(p, "ar")), true);

// ------------------------------------------------------------------ buttons
const id = "3f2b7c1e-9a4d-4e2b-8c1f-0a1b2c3d4e5f", hash = "a1b2c3d4e5f60718293a4b5c6d7e8f90";
const cb = callbackData("a", id, hash);
check("callback fits Telegram's 64 bytes", new TextEncoder().encode(cb).length <= 64, true);
check("callback round-trips", parseCallback(cb), { step: "a", requestId: id, hash8: "a1b2c3d4" });
check("callback rejects junk", [parseCallback("kc:x:" + id + ":a1b2c3d4"), parseCallback("kc:a:not-a-uuid:a1b2c3d4"), parseCallback(null), parseCallback("kc:a:" + id + ":A1B2C3D4")], [null, null, null, null]);
const kb = buttons("ask", id, hash, "en");
check("ask step: Approve and Not now", kb.inline_keyboard[0].map((b) => b.text), ["Approve", "Not now"]);
check("confirm step: second tap runs it", buttons("confirm", id, hash, "en").inline_keyboard[0].map((b) => parseCallback(b.callback_data)!.step), ["y", "n"]);
let threw = false;
try { callbackData("y", "bad", hash); } catch { threw = true; }
check("callback refuses a bad id", threw, true);

// ------------------------------------------------------------------ Google JSON
check("fromGoogle drops all-day events", fromGoogle({ id: "abcde", start: { date: day }, end: { date: "2026-12-15" } }, TZ), null);
check("fromGoogle reads a timed event", fromGoogle({ id: "abcde", summary: " Call ", start: { dateTime: `${day}T10:00:00+04:00` },
  end: { dateTime: `${day}T10:30:00+04:00` }, organizer: { self: true }, attendees: [{ self: true, responseStatus: "accepted" }] }, TZ)?.title, "Call");
check("fromGoogle marks someone else's event", fromGoogle({ id: "abcde", start: { dateTime: `${day}T10:00:00+04:00` },
  end: { dateTime: `${day}T10:30:00+04:00` }, organizer: { email: "x" } }, TZ)?.organizerSelf, false);

// ------------------------------------------------------------------ the brief's copy must match
const here = new URL(".", import.meta.url).pathname;
for (const f of ["proactive.ts", "caltime.ts", "google.ts"]) {
  const a = readFileSync(here + f, "utf8");
  const b = readFileSync(here + "../kifaa-brief/" + f, "utf8");
  check(`kifaa-brief/${f} is the same file`, a === b, true);
}

console.log(fail ? `${fail} of ${n} FAILED` : `all ${n} passed`);
if (fail) process.exit(1);
