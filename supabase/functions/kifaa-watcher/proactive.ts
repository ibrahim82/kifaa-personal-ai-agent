// Proactive calendar fixes, no I/O, so it can be unit-tested with plain Node (proactive_test.ts).
//
// KIFAA notices a problem on its own (a traffic alert says the user must leave during a meeting, or the
// morning brief sees two meetings that overlap) and PROPOSES one calendar change. Nothing changes until the
// user approves that exact change: the proposal becomes an ordinary consent request with a params_hash, and
// the Telegram buttons carry the first 8 characters of that hash, so a tap can only approve what was shown.
//
// The same file is copied into kifaa-brief (functions here have no shared folder); proactive_test.ts checks
// that the two copies match.

import { describeWhen, normalizeFields, toLocal, type ChangeParams } from "./caltime.ts";

const MIN = 60_000;
const HALF_HOUR = 30 * MIN;

export type Lang = "en" | "ar";

/** A timed event from the user's primary Google Calendar, as the watcher and the brief read it. */
export type CalEvent = {
  id: string;
  title: string;
  start: number;          // epoch ms
  end: number;
  timezone: string;       // the event's own zone, else the calendar's, else the user's
  busy: boolean;          // transparency != transparent
  declined: boolean;      // the user declined it
  organizerSelf: boolean; // the user owns it, so moving it doesn't move other people's copy
};

export type Proposal = {
  reason: "drive" | "clash";
  event: CalEvent;
  newStart: number;
  newEnd: number;
  other: string | null;   // the appointment or meeting it collides with (title), for the message
};

/** Google event JSON -> CalEvent, or null for all-day, cancelled, declined-by-self or malformed events. */
export function fromGoogle(ev: any, fallbackTz: string): CalEvent | null {
  if (!ev || typeof ev.id !== "string" || ev.status === "cancelled") return null;
  if (!ev.start?.dateTime || !ev.end?.dateTime) return null;
  const start = Date.parse(ev.start.dateTime), end = Date.parse(ev.end.dateTime);
  if (!Number.isFinite(start) || !Number.isFinite(end) || end <= start) return null;
  const me = (ev.attendees ?? []).find((a: any) => a?.self);
  return {
    id: ev.id,
    title: typeof ev.summary === "string" && ev.summary.trim() ? ev.summary.trim() : "(no title)",
    start, end,
    timezone: ev.start.timeZone ?? fallbackTz,
    busy: ev.transparency !== "transparent",
    declined: me?.responseStatus === "declined",
    organizerSelf: ev.organizer ? !!ev.organizer.self : true,
  };
}

const blocking = (e: CalEvent) => e.busy && !e.declined;
// Only events the user owns and that last at most 4 hours are worth offering to move.
const movable = (e: CalEvent) => blocking(e) && e.organizerSelf && e.end - e.start <= 4 * 60 * MIN;

/** Wall-clock hour (with fraction) of t in tz. */
export function localHour(t: number, tz: string): number {
  const p = Object.fromEntries(new Intl.DateTimeFormat("en-US", { timeZone: tz, hourCycle: "h23", hour: "2-digit", minute: "2-digit" })
    .formatToParts(t).map((x) => [x.type, x.value]));
  return +p.hour + +p.minute / 60;
}
const localDay = (t: number, tz: string) => new Intl.DateTimeFormat("en-CA", { timeZone: tz }).format(t);

/** True if no blocking event other than `except` overlaps [s, e). */
export function isFree(events: CalEvent[], s: number, e: number, except: string): boolean {
  return !events.some((x) => x.id !== except && blocking(x) && x.start < e && x.end > s);
}

export const roundUpHalfHour = (t: number) => Math.ceil(t / HALF_HOUR) * HALF_HOUR;

/** First free slot of `dur` from `from`, in 30-minute steps, same local day, ending by `latestHour`. */
function firstFree(events: CalEvent[], ev: CalEvent, from: number, latestHour: number, tries = 6): number | null {
  const dur = ev.end - ev.start;
  const day = localDay(ev.start, ev.timezone);
  for (let i = 0, s = from; i < tries; i++, s += HALF_HOUR) {
    const e = s + dur;
    if (localDay(s, ev.timezone) !== day || localDay(e - 1, ev.timezone) !== day) return null;
    if (localHour(e - 1, ev.timezone) >= latestHour) return null;
    if (isFree(events, s, e, ev.id)) return s;
  }
  return null;
}

/**
 * The drive to an appointment starts at leaveBy and the appointment starts at dueAt. If the user owns a
 * meeting that sits in that window, offer to move it to the first free slot from one hour after the
 * appointment starts. Events already under way (or starting within 15 minutes) are left alone.
 */
export function driveProposal(events: CalEvent[], leaveBy: number, dueAt: number, appointment: string, now: number,
                              latestHour = 22): Proposal | null {
  const hit = events
    .filter((e) => movable(e) && e.start < dueAt && e.end > leaveBy && e.start > now + 15 * MIN)
    .sort((a, b) => a.start - b.start)[0];
  if (!hit) return null;
  const s = firstFree(events, hit, roundUpHalfHour(dueAt + 60 * MIN), latestHour);
  return s === null ? null : { reason: "drive", event: hit, newStart: s, newEnd: s + (hit.end - hit.start), other: appointment };
}

/**
 * Two of today's meetings overlap: offer to move the later-starting one (if the user owns it) to start
 * when the earlier one ends, or the next free half hour after that. Only meetings at least 30 minutes away.
 */
export function clashProposal(events: CalEvent[], now: number, latestHour = 22): Proposal | null {
  const timed = events.filter(blocking).sort((a, b) => a.start - b.start || a.end - b.end);
  for (let i = 0; i < timed.length; i++) {
    for (let j = i + 1; j < timed.length; j++) {
      const a = timed[i], b = timed[j];
      if (b.start >= a.end) break;
      if (!movable(b) || b.start <= now + 30 * MIN) continue;
      const s = firstFree(events, b, a.end, latestHour, 4) ?? firstFree(events, b, roundUpHalfHour(a.end), latestHour, 4);
      if (s !== null) return { reason: "clash", event: b, newStart: s, newEnd: s + (b.end - b.start), other: a.title };
    }
  }
  return null;
}

/** The exact change the user approves: a normal update_calendar_event, checked again at execution. */
export function proposalParams(p: Proposal, now = Date.now()): ChangeParams {
  const tz = p.event.timezone;
  const set = normalizeFields({ start: toLocal(new Date(p.newStart).toISOString(), tz), end: toLocal(new Date(p.newEnd).toISOString(), tz), timezone: tz }, true, now);
  const before = {
    title: p.event.title.slice(0, 200),
    when: describeWhen({ start: toLocal(new Date(p.event.start).toISOString(), tz), end: toLocal(new Date(p.event.end).toISOString(), tz), timezone: tz }),
  };
  return { calendar: "primary", change: "update", event_id: p.event.id, set, before };
}

const hm = (t: number, tz: string, lang: Lang) =>
  new Intl.DateTimeFormat(lang === "ar" ? "ar-AE" : "en-GB", { timeZone: tz, hour: "2-digit", minute: "2-digit", hourCycle: "h23" }).format(t);
const cut = (s: string, n = 60) => { const t = s.replace(/\s+/g, " ").trim(); return t.length > n ? t.slice(0, n - 1) + "…" : t; };

/** Stored as the consent request's summary (English, like every other request) and shown on the web page. */
export function proposalSummary(p: Proposal): string {
  const tz = p.event.timezone;
  const why = p.reason === "drive"
    ? `you need to leave for "${cut(p.other ?? "your appointment")}" during it`
    : `it overlaps "${cut(p.other ?? "another meeting")}"`;
  return `Move "${cut(p.event.title)}" from ${hm(p.event.start, tz, "en")}–${hm(p.event.end, tz, "en")} to ` +
    `${hm(p.newStart, tz, "en")}–${hm(p.newEnd, tz, "en")} today (${tz}), because ${why}. KIFAA suggested this; nothing changes until you approve.`;
}

/** The Telegram text that goes with the buttons. */
export function proposalMessage(p: Proposal, lang: Lang): string {
  const tz = p.event.timezone, t = cut(p.event.title), o = cut(p.other ?? "");
  const from = `${hm(p.event.start, tz, lang)}–${hm(p.event.end, tz, lang)}`;
  const to = `${hm(p.newStart, tz, lang)}–${hm(p.newEnd, tz, lang)}`;
  if (lang === "ar") {
    const why = p.reason === "drive" ? `عليك المغادرة إلى "${o}" أثناءه` : `يتعارض مع "${o}"`;
    return `اقتراح: «${t}» (${from}) ${why}. هل أنقله إلى ${to} اليوم؟ هذا الوقت فارغ في تقويمك.\nلن يتغيّر شيء قبل موافقتك.`;
  }
  const why = p.reason === "drive" ? `you need to leave for "${o}" during it` : `it overlaps "${o}"`;
  return `Suggestion: "${t}" (${from}) is a problem because ${why}. Move it to ${to} today? That time is free in your calendar.\nNothing changes until you approve.`;
}

// ------------------------------------------------------------------ Telegram buttons
// callback_data is at most 64 bytes: "kc:<step>:<uuid>:<first 8 of params_hash>" is 50.
//   a = Approve (first tap: asks to confirm), y = Yes, move it (second tap: runs it), n = Not now.
export type Step = "a" | "y" | "n";
const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/;

export function callbackData(step: Step, requestId: string, paramsHash: string): string {
  if (!UUID.test(requestId) || !/^[0-9a-f]{8}/.test(paramsHash)) throw new Error("bad consent reference");
  return `kc:${step}:${requestId}:${paramsHash.slice(0, 8)}`;
}

export function parseCallback(data: unknown): { step: Step; requestId: string; hash8: string } | null {
  if (typeof data !== "string" || data.length > 64) return null;
  const m = /^kc:([ayn]):([0-9a-f-]{36}):([0-9a-f]{8})$/.exec(data);
  if (!m || !UUID.test(m[2])) return null;
  return { step: m[1] as Step, requestId: m[2], hash8: m[3] };
}

export function buttons(step: "ask" | "confirm", requestId: string, paramsHash: string, lang: Lang) {
  const ar = lang === "ar";
  const row = step === "ask"
    ? [{ text: ar ? "موافقة" : "Approve", callback_data: callbackData("a", requestId, paramsHash) },
       { text: ar ? "ليس الآن" : "Not now", callback_data: callbackData("n", requestId, paramsHash) }]
    : [{ text: ar ? "نعم، انقله" : "Yes, move it", callback_data: callbackData("y", requestId, paramsHash) },
       { text: ar ? "إلغاء" : "Cancel", callback_data: callbackData("n", requestId, paramsHash) }];
  return { inline_keyboard: [row] };
}

/** Words for each outcome of a tap, shown by editing the suggestion message. */
export function outcomeText(kind: "confirm" | "done" | "declined" | "expired" | "used" | "refused" | "uncertain" | "failed",
                            lang: Lang, detail = ""): string {
  const ar = lang === "ar";
  switch (kind) {
    case "confirm": return ar ? "تأكيد أخير: هل أنقل الموعد في تقويم Google الآن؟" : "One more tap to be sure: move it in your Google Calendar now?";
    case "done": return ar ? "تم. نقلتُ الموعد في تقويمك." + (detail ? `\n${detail}` : "") : "Done. I moved it in your calendar." + (detail ? `\n${detail}` : "");
    case "declined": return ar ? "حسنًا، تركتُ تقويمك كما هو." : "OK, I left your calendar as it is.";
    case "expired": return ar ? "انتهت صلاحية هذا الاقتراح، فلم أغيّر شيئًا." : "This suggestion has expired, so nothing was changed.";
    case "used": return ar ? "تم التعامل مع هذا الاقتراح من قبل." : "This suggestion was already handled.";
    case "refused": return ar ? "لم أغيّر شيئًا: " + detail : "Nothing was changed: " + detail;
    case "uncertain": return ar ? "لم يرد تقويم Google في الوقت المحدد، فقد يكون التغيير تمّ أو لم يتمّ. تحقّق من تقويمك قبل المحاولة مجددًا."
                                : "Google Calendar didn't answer in time, so this may or may not have gone through. Check your calendar before trying again.";
    case "failed": return ar ? "لم يتغيّر شيء: " + detail : "Nothing was changed: " + detail;
  }
}
