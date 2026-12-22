// Run: node --experimental-strip-types caltime_test.ts
import {
  checkStoredParams, describeRepeat, describeWhen, recurrenceRule, findClashes, googleBody, normalizeFields, parseTime, shapeEvent, toLocal, zonedToEpoch,
} from "./caltime.ts";
let pass = 0, fail = 0;
const t = (name: string, f: () => void) => { try { f(); pass++; } catch (e) { fail++; console.log("FAIL", name, (e as Error).message); } };
const eq = (a: unknown, b: unknown) => { if (JSON.stringify(a) !== JSON.stringify(b)) throw new Error(`${JSON.stringify(a)} != ${JSON.stringify(b)}`); };
const throws = (f: () => unknown, re: RegExp) => { try { f(); } catch (e) { if (re.test((e as Error).message)) return; throw new Error("wrong error: " + (e as Error).message); } throw new Error("did not throw"); };
const NOW = Date.parse("2026-12-11T08:00:00Z");
Date.now = () => NOW; // checkStoredParams reads the clock itself; fixed here so these dates never go stale

t("dubai wall clock", () => eq(new Date(zonedToEpoch("2026-12-14T16:00", "Asia/Dubai")).toISOString(), "2026-12-14T12:00:00.000Z"));
t("london DST summer", () => eq(new Date(zonedToEpoch("2027-07-01T09:00", "Europe/London")).toISOString(), "2027-07-01T08:00:00.000Z"));
t("bad date", () => eq(Number.isNaN(zonedToEpoch("2027-02-31T09:00", "Asia/Dubai")), true));
t("month 13 rejected", () => eq(Number.isNaN(zonedToEpoch("2026-13-14T09:00", "Asia/Dubai")), true));
t("hour 25 rejected", () => eq(Number.isNaN(zonedToEpoch("2026-12-14T25:00", "Asia/Dubai")), true));
t("offset time kept", () => eq(parseTime("2026-12-14T16:00:00+04:00", "Asia/Dubai")!.google.dateTime, "2026-12-14T16:00:00+04:00"));
t("create normalizes", () => eq(normalizeFields({ title: "  Dentist ", start: "2026-12-14T16:00", end: "2026-12-14T17:00", location: "DHCC" }, false, NOW),
  { title: "Dentist", location: "DHCC", all_day: false, start: "2026-12-14T16:00:00", end: "2026-12-14T17:00:00", timezone: "Asia/Dubai" }));
t("create needs title", () => throws(() => normalizeFields({ start: "2026-12-14T16:00", end: "2026-12-14T17:00" }, false, NOW), /title is required/));
t("end after start", () => throws(() => normalizeFields({ title: "x", start: "2026-12-14T16:00", end: "2026-12-14T15:00" }, false, NOW), /end must be after/));
t("no far past", () => throws(() => normalizeFields({ title: "x", start: "2026-12-01T16:00", end: "2026-12-01T17:00" }, false, NOW), /between yesterday/));
t("no far future", () => throws(() => normalizeFields({ title: "x", start: "2028-06-01T16:00", end: "2028-06-01T17:00" }, false, NOW), /between yesterday/));
t("too long", () => throws(() => normalizeFields({ title: "x", start: "2026-12-14T16:00", end: "2026-12-30T17:00" }, false, NOW), /14 days/));
t("bad zone", () => throws(() => normalizeFields({ title: "x", start: "2026-12-14T16:00", end: "2026-12-14T17:00", timezone: "Mars/Base" }, false, NOW), /IANA/));
t("all day default end", () => eq(normalizeFields({ title: "Holiday", start: "2026-12-24", all_day: true }, false, NOW),
  { title: "Holiday", all_day: true, start: "2026-12-24", end: "2026-12-25", timezone: "Asia/Dubai" }));
t("partial title only", () => eq(normalizeFields({ title: "New name" }, true, NOW), { title: "New name" }));
t("partial clear place", () => eq(normalizeFields({ location: null }, true, NOW), { location: null }));
t("partial time needs end", () => throws(() => normalizeFields({ start: "2026-12-14T16:00" }, true, NOW), /end is required/));
t("control chars stripped", () => eq(normalizeFields({ title: "A\u0007B" }, true, NOW).title, "AB"));
t("google body timed", () => eq(googleBody({ title: "D", start: "2026-12-14T16:00:00", end: "2026-12-14T17:00:00", all_day: false, timezone: "Asia/Dubai" }),
  { summary: "D", start: { dateTime: "2026-12-14T16:00:00", timeZone: "Asia/Dubai" }, end: { dateTime: "2026-12-14T17:00:00", timeZone: "Asia/Dubai" } }));
t("google body clear place", () => eq(googleBody({ location: null }), { location: "" }));
t("describe timed", () => eq(describeWhen({ start: "2026-12-14T16:00:00", end: "2026-12-14T17:00:00", timezone: "Asia/Dubai" }), "Mon 14 Dec 2026, 16:00–17:00 (Asia/Dubai)"));
t("describe all day", () => eq(describeWhen({ start: "2026-12-24", end: "2026-12-25", all_day: true }), "Thu 24 Dec 2026, all day"));
t("toLocal", () => eq(toLocal("2026-12-14T12:00:00Z", "Asia/Dubai"), "2026-12-14T16:00"));
const good = { calendar: "primary", change: "create", event: normalizeFields({ title: "D", start: "2026-12-14T16:00", end: "2026-12-14T17:00" }, false, NOW) };
t("stored ok", () => eq(checkStoredParams("create_calendar_event", good), null));
t("stored wrong action", () => eq(checkStoredParams("delete_calendar_event", good), "not a calendar change"));
t("stored tampered", () => eq(!!checkStoredParams("create_calendar_event", { ...good, event: { ...good.event, start: "2026-12-14T16:00" } }), true));
t("stored other calendar", () => eq(checkStoredParams("create_calendar_event", { ...good, calendar: "work@x" }), "not a calendar change"));
t("stored bad event id", () => eq(checkStoredParams("delete_calendar_event", { calendar: "primary", change: "delete", event_id: "../x", before: {} }), "bad event_id"));
t("stored empty update", () => eq(checkStoredParams("update_calendar_event", { calendar: "primary", change: "update", event_id: "abcdef", set: {}, before: {} }), "nothing to change"));
const ev = (id: string, s: string, e: string, extra: any = {}) => shapeEvent({ id, summary: id, start: { dateTime: s }, end: { dateTime: e }, ...extra });
t("clash found", () => eq(findClashes([ev("a", "2026-12-14T10:00:00+04:00", "2026-12-14T11:00:00+04:00"), ev("b", "2026-12-14T10:30:00+04:00", "2026-12-14T11:30:00+04:00")]),
  [{ a: "a", b: "b", overlap_minutes: 30 }]));
t("back to back no clash", () => eq(findClashes([ev("a", "2026-12-14T10:00:00+04:00", "2026-12-14T11:00:00+04:00"), ev("b", "2026-12-14T11:00:00+04:00", "2026-12-14T12:00:00+04:00")]), []));
t("free and declined ignored", () => eq(findClashes([ev("a", "2026-12-14T10:00:00+04:00", "2026-12-14T11:00:00+04:00", { transparency: "transparent" }),
  ev("b", "2026-12-14T10:00:00+04:00", "2026-12-14T11:00:00+04:00", { attendees: [{ self: true, responseStatus: "declined" }] }),
  ev("c", "2026-12-14T10:00:00+04:00", "2026-12-14T11:00:00+04:00")]), []));
t("contained clash", () => eq(findClashes([ev("a", "2026-12-14T09:00:00+04:00", "2026-12-14T12:00:00+04:00"), ev("b", "2026-12-14T10:00:00+04:00", "2026-12-14T10:30:00+04:00")]),
  [{ a: "a", b: "b", overlap_minutes: 30 }]));

// Repeating events
const rep = normalizeFields({ title: "Team sync", start: "2026-12-12T09:30", end: "2026-12-12T10:30", repeat: "daily" }, false, NOW);
t("repeat daily kept", () => eq(rep.repeat, "daily"));
t("repeat rule daily", () => eq(googleBody(rep).recurrence, ["RRULE:FREQ=DAILY"]));
t("repeat weekdays", () => eq(recurrenceRule({ ...rep, repeat: "weekdays" }), "RRULE:FREQ=WEEKLY;BYDAY=MO,TU,WE,TH,FR"));
t("repeat until dubai end of day", () => eq(recurrenceRule(normalizeFields({ title: "x", start: "2026-12-12T09:30", end: "2026-12-12T10:30", repeat: "daily", repeat_until: "2027-05-06" }, false, NOW)),
  "RRULE:FREQ=DAILY;UNTIL=20270506T195959Z"));
t("repeat until all day", () => eq(recurrenceRule(normalizeFields({ title: "x", start: "2026-12-12", all_day: true, repeat: "weekly", repeat_until: "2027-01-30" }, false, NOW)),
  "RRULE:FREQ=WEEKLY;UNTIL=20270130"));
t("repeat bad value", () => throws(() => normalizeFields({ title: "x", start: "2026-12-12T09:30", end: "2026-12-12T10:30", repeat: "hourly" }, false, NOW), /daily, weekdays or weekly/));
t("repeat not on update", () => throws(() => normalizeFields({ repeat: "daily" }, true, NOW), /only be set when adding/));
t("until needs repeat", () => throws(() => normalizeFields({ title: "x", start: "2026-12-12T09:30", end: "2026-12-12T10:30", repeat_until: "2027-01-01" }, false, NOW), /needs repeat/));
t("until before start", () => throws(() => normalizeFields({ title: "x", start: "2026-12-12T09:30", end: "2026-12-12T10:30", repeat: "daily", repeat_until: "2026-12-11" }, false, NOW), /on or after/));
t("until too far", () => throws(() => normalizeFields({ title: "x", start: "2026-12-12T09:30", end: "2026-12-12T10:30", repeat: "daily", repeat_until: "2028-03-01" }, false, NOW), /13 months/));
t("repeat needs local times", () => throws(() => normalizeFields({ title: "x", start: "2026-12-12T09:30:00+04:00", end: "2026-12-12T10:30:00+04:00", repeat: "daily" }, false, NOW), /YYYY-MM-DDTHH:MM/));
t("describe repeat", () => eq(describeRepeat(rep), ", repeating every day with no end date"));
t("describe repeat until", () => eq(describeRepeat({ ...rep, repeat_until: "2027-05-06" }), ", repeating every day until Thu 6 May 2027"));
const goodRep = { calendar: "primary", change: "create", event: rep };
t("stored repeat ok", () => eq(checkStoredParams("create_calendar_event", goodRep), null));
t("stored repeat tampered", () => eq(!!checkStoredParams("create_calendar_event", { ...goodRep, event: { ...rep, repeat: "hourly" } }), true));
t("stored repeat in update refused", () => eq(!!checkStoredParams("update_calendar_event", { calendar: "primary", change: "update", event_id: "abcdef", set: { repeat: "daily" }, before: {} }), true));
t("single event has no recurrence", () => eq("recurrence" in googleBody(good.event), false));
t("instance marked as repeating", () => eq(shapeEvent({ id: "a_20261212", recurringEventId: "a", start: { dateTime: "x" }, end: { dateTime: "y" } }).repeats, true));
console.log(`${pass} passed, ${fail} failed`);
if (fail) throw new Error("tests failed");
