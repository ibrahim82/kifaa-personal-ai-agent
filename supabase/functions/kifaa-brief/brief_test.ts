import { acceptSuggestion, clashes, compose, isPlace, leaveBy, ruleSuggestion, suggestionFacts, type Item } from "./brief.ts";
let pass = 0, fail = 0;
const ok = (c: boolean, m: string) => { c ? pass++ : (fail++, console.log("FAIL", m)); };
const tz = "Asia/Dubai";
const at = (hm: string) => Date.parse(`2026-12-12T${hm}:00+04:00`);
const it = (p: Partial<Item>): Item => ({ kind: "event", title: "X", start: null, end: null, allDay: false, location: null, startFrom: "home", busy: true, tracked: false, ...p });
const items = [
  it({ title: "Birthday", allDay: true }),
  it({ title: "Team sync", start: at("09:30"), end: at("10:30"), location: "https://zoom.us/j/1" }),
  it({ title: "Supplier call", start: at("10:00"), end: at("10:30") }),
  it({ kind: "task", title: "Lunch", start: at("13:00"), location: "Dubai Mall" }),
  it({ title: "Free slot", start: at("10:00"), end: at("11:00"), busy: false }),
];
const c = clashes(items);
ok(c.length === 1 && c[0].a === 1 && c[0].b === 2 && c[0].minutes === 30, "one 30-min clash, free event ignored");
ok(clashes([it({ start: at("13:00") }), it({ start: at("13:15") })]).length === 1, "timed tasks treated as 30 min");
ok(!isPlace("https://zoom.us/j/1") && !isPlace("Microsoft Teams Meeting https://teams.microsoft.com/x") && isPlace("Dubai Mall"), "meeting links are not places");
ok(leaveBy(at("13:00"), 25 * 60) === at("12:25"), "leave-by = start - drive - 10 min");
const base = { now: at("07:00"), tz, lang: "en" as const, name: "Sam", items, leaves: [{ item: 3, leaveBy: at("12:25"), driveMin: 25, usualMin: 0 }],
  clashes: c, openUndated: 2, topUndated: ["Renew car registration"], calendar: "ok" as const, noHome: false };
const en = compose({ ...base, suggestion: ruleSuggestion(base) });
ok(en.startsWith("Good morning, Sam. Here's your Saturday 12 December."), "greeting + day");
ok(en.includes("• All day  Birthday") && en.indexOf("Birthday") < en.indexOf("Team sync"), "all-day first");
ok(en.includes("• 13:00  Lunch (Dubai Mall)") && en.includes("Leave by 12:25, about 25 min drive"), "place + leave-by");
ok(!en.includes("zoom.us"), "meeting link not shown as place");
ok(en.includes('Clash: "Team sync" and "Supplier call" overlap by 30 min.'), "clash line");
ok(en.includes('Without a time: 2 open tasks, including "Renew car registration".'), "undated tasks");
ok(en.includes('Suggestion: "Team sync" and "Supplier call" overlap'), "rule suggestion prefers clash");
ok(en.includes("Drive times use traffic right now"), "traffic note");
const ar = compose({ ...base, lang: "ar", suggestion: ruleSuggestion({ ...base, lang: "ar" }) });
ok(ar.startsWith("صباح الخير يا Sam.") && ar.includes("اليوم:") && ar.includes("تعارض:") && ar.includes("اقتراح:"), "arabic layout");
ok(ar.includes("طوال اليوم") && ar.includes("اخرج قبل"), "arabic all-day + leave-by");
const empty = { ...base, items: [], leaves: [], clashes: [], openUndated: 0, topUndated: [], calendar: "not_connected" as const };
const e = compose({ ...empty, suggestion: ruleSuggestion(empty) });
ok(e.includes("Nothing scheduled today.") && e.includes("Your day is open.") && e.includes("Connect Google Calendar in Settings"), "empty day");
const soon = { ...base, clashes: [], now: at("12:00") };
ok(ruleSuggestion(soon).includes("by 12:25"), "rule: leave soon");
const late = compose({ ...base, now: at("12:40"), suggestion: "x x x x x" });
ok(late.includes("Leave now, about 25 min drive"), "leave now when past");
ok(compose({ ...base, calendar: "needs_reconnect", suggestion: "s s s s s" }).includes("reconnect it in Settings"), "reconnect note");
ok(compose({ ...base, noHome: true, suggestion: "s s s s s" }).includes("Save your home address"), "no home note");
const many = { ...base, items: Array.from({ length: 13 }, (_, i) => it({ title: "E" + i, start: at("08:00") + i * 3600_000 })), leaves: [], clashes: [] };
ok(compose({ ...many, suggestion: "s s s s s" }).includes("And 3 more."), "caps at 10 items");
ok(acceptSuggestion("  Leave by 12:25 for lunch; traffic builds near the mall.  ") === "Leave by 12:25 for lunch; traffic builds near the mall.", "accept plain line");
ok(acceptSuggestion("See https://evil.example") === null && acceptSuggestion("hi") === null && acceptSuggestion("x".repeat(300)) === null, "reject links/short/long");
const f = suggestionFacts(base);
ok(JSON.stringify(f).includes('"has_place":true') && !JSON.stringify(f).includes("Dubai Mall"), "facts carry no addresses");
ok(f.clashes.length === 1 && f.items[3].leave_by === "12:25", "facts carry clash and leave-by");
console.log(`${pass} passed, ${fail} failed`);
if (fail) throw new Error("tests failed");
