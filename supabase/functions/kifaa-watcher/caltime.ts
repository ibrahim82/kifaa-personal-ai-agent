// Pure calendar helpers (no I/O): time parsing, validation, normalized change parameters, clash detection.
// Kept free of imports so they can be unit-tested with plain Node.

// ------------------------------------------------------------------ time helpers (pure)
const LOCAL_RE = /^(\d{4})-(\d{2})-(\d{2})T(\d{2}):(\d{2})(?::(\d{2}))?$/;
const OFFSET_RE = /^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}(?::\d{2}(?:\.\d+)?)?(?:Z|[+-]\d{2}:\d{2})$/;
export const DATE_RE = /^(\d{4})-(\d{2})-(\d{2})$/;
export const DAY = 86_400_000;

export function validZone(tz: string): boolean {
  if (!/^[A-Za-z_]+(?:\/[A-Za-z0-9_+-]+){0,2}$/.test(tz) && tz !== "UTC") return false;
  try { new Intl.DateTimeFormat("en-US", { timeZone: tz }); return true; } catch { return false; }
}

function zoneOffsetMs(epoch: number, tz: string): number {
  const parts = Object.fromEntries(new Intl.DateTimeFormat("en-US", {
    timeZone: tz, hourCycle: "h23", year: "numeric", month: "2-digit", day: "2-digit",
    hour: "2-digit", minute: "2-digit", second: "2-digit",
  }).formatToParts(new Date(epoch)).map((p) => [p.type, p.value]));
  const asUtc = Date.UTC(+parts.year, +parts.month - 1, +parts.day, +parts.hour, +parts.minute, +parts.second);
  return asUtc - Math.floor(epoch / 1000) * 1000;
}

/** Wall-clock time in a zone -> epoch ms. */
export function zonedToEpoch(local: string, tz: string): number {
  const m = LOCAL_RE.exec(local);
  if (!m) return NaN;
  const guess = Date.UTC(+m[1], +m[2] - 1, +m[3], +m[4], +m[5], +(m[6] ?? 0));
  const g = new Date(guess);
  // Reject rollovers Date.UTC would silently accept: 2026-02-31, month 13, hour 25.
  if (g.getUTCFullYear() !== +m[1] || g.getUTCMonth() !== +m[2] - 1 || g.getUTCDate() !== +m[3]
      || g.getUTCHours() !== +m[4] || g.getUTCMinutes() !== +m[5]) return NaN;
  let t = guess - zoneOffsetMs(guess, tz);
  t = guess - zoneOffsetMs(t, tz);
  return t;
}

/** A time the agent passed: "YYYY-MM-DDTHH:MM" (wall clock in tz) or RFC 3339 with an offset. */
export function parseTime(s: string, tz: string): { epoch: number; google: { dateTime: string; timeZone: string } } | null {
  if (OFFSET_RE.test(s)) {
    const e = Date.parse(s);
    return Number.isFinite(e) ? { epoch: e, google: { dateTime: s, timeZone: tz } } : null;
  }
  const e = zonedToEpoch(s, tz);
  if (!Number.isFinite(e)) return null;
  const m = LOCAL_RE.exec(s)!;
  return { epoch: e, google: { dateTime: `${m[1]}-${m[2]}-${m[3]}T${m[4]}:${m[5]}:${m[6] ?? "00"}`, timeZone: tz } };
}

export function parseDate(s: string): number {
  const m = DATE_RE.exec(s);
  if (!m) return NaN;
  const t = Date.UTC(+m[1], +m[2] - 1, +m[3]);
  const d = new Date(t);
  return d.getUTCFullYear() === +m[1] && d.getUTCMonth() === +m[2] - 1 && d.getUTCDate() === +m[3] ? t : NaN;
}
const ymd = (t: number) => new Date(t).toISOString().slice(0, 10);

// ------------------------------------------------------------------ normalized change parameters (pure)
export const REPEATS = ["daily", "weekdays", "weekly"] as const;
export type Repeat = typeof REPEATS[number];
export type EventFields = {
  title?: string; start?: string; end?: string; all_day?: boolean; timezone?: string;
  location?: string | null; description?: string | null; repeat?: string; repeat_until?: string;
};
export type Norm = { title?: string; start?: string; end?: string; all_day?: boolean; timezone?: string;
  location?: string | null; description?: string | null; repeat?: Repeat; repeat_until?: string };

const clean = (s: string) => s.replace(/[\u0000-\u0008\u000B\u000C\u000E-\u001F\u007F]/g, "").trim();

/** Validates and normalizes event fields. `partial` allows any subset (for updates). Throws Error(message). */
export function normalizeFields(f: EventFields, partial: boolean, now = Date.now()): Norm {
  const out: Norm = {};
  const tz = f.timezone ?? "Asia/Dubai";
  if (!validZone(tz)) throw new Error("timezone must be an IANA zone such as Asia/Dubai");
  if (f.title !== undefined) {
    const t = clean(f.title);
    if (!t || t.length > 200) throw new Error("title must be 1 to 200 characters");
    out.title = t;
  } else if (!partial) throw new Error("title is required");
  for (const k of ["location", "description"] as const) {
    const v = f[k];
    if (v === undefined) continue;
    if (v === null || clean(v) === "") { out[k] = partial ? null : undefined; continue; }
    const c = clean(v);
    if (c.length > (k === "location" ? 300 : 1000)) throw new Error(`${k} is too long`);
    out[k] = c;
  }
  if (!partial) { if (out.location === undefined) delete out.location; if (out.description === undefined) delete out.description; }

  if (f.repeat === undefined && f.repeat_until !== undefined) throw new Error("repeat_until needs repeat");
  if (f.repeat !== undefined && partial) throw new Error("repeating can only be set when adding a new event");
  if (f.repeat !== undefined && !(REPEATS as readonly string[]).includes(f.repeat)) throw new Error("repeat must be daily, weekdays or weekly");
  const timing = f.start !== undefined || f.end !== undefined || f.all_day !== undefined;
  if (!timing) {
    if (!partial) throw new Error("start is required");
    return out;
  }
  const withRepeat = (r: Norm): Norm => {
    if (f.repeat === undefined) return r;
    r.repeat = f.repeat as Repeat;
    if (f.repeat_until !== undefined) {
      const u = parseDate(f.repeat_until), s0 = parseDate(r.start!.slice(0, 10));
      if (!Number.isFinite(u)) throw new Error("repeat_until must be a YYYY-MM-DD date");
      if (u < s0) throw new Error("repeat_until must be on or after the first day");
      if (u > s0 + 400 * DAY) throw new Error("repeat_until can be at most about 13 months after the first day");
      r.repeat_until = ymd(u);
    }
    return r;
  };
  if (f.start === undefined) throw new Error("to change the time, give start (and end)");
  if (f.all_day) {
    const s = parseDate(f.start);
    const e = f.end === undefined ? s + DAY : parseDate(f.end);
    if (!Number.isFinite(s) || !Number.isFinite(e)) throw new Error("all-day start and end must be YYYY-MM-DD dates");
    if (e <= s) throw new Error("all-day end is exclusive and must be after start (use the next day for one day)");
    if (e - s > 31 * DAY) throw new Error("all-day events can last at most 31 days");
    if (s < now - 2 * DAY || s > now + 400 * DAY) throw new Error("start must be between yesterday and about 13 months ahead");
    Object.assign(out, { all_day: true, start: ymd(s), end: ymd(e), timezone: tz });
    return withRepeat(out);
  }
  if (f.end === undefined) throw new Error("end is required with start");
  const s = parseTime(f.start, tz), e = parseTime(f.end, tz);
  if (!s || !e) throw new Error("start and end must be YYYY-MM-DDTHH:MM (local to timezone) or RFC 3339 with an offset");
  if (e.epoch <= s.epoch) throw new Error("end must be after start");
  if (e.epoch - s.epoch > 14 * DAY) throw new Error("timed events can last at most 14 days");
  if (s.epoch < now - DAY || s.epoch > now + 400 * DAY) throw new Error("start must be between yesterday and about 13 months ahead");
  if (f.repeat !== undefined && OFFSET_RE.test(f.start)) throw new Error("for a repeating event give start and end as YYYY-MM-DDTHH:MM in timezone");
  Object.assign(out, { all_day: false, start: s.google.dateTime, end: e.google.dateTime, timezone: tz });
  return withRepeat(out);
}

/** Google recurrence rule for a normalized event, or null. UNTIL is the end of that day in the event's zone. */
export function recurrenceRule(n: Norm): string | null {
  if (!n.repeat) return null;
  const freq = n.repeat === "daily" ? "FREQ=DAILY" : n.repeat === "weekdays" ? "FREQ=WEEKLY;BYDAY=MO,TU,WE,TH,FR" : "FREQ=WEEKLY";
  if (!n.repeat_until) return `RRULE:${freq}`;
  const until = n.all_day ? n.repeat_until.replaceAll("-", "")
    : new Date(zonedToEpoch(`${n.repeat_until}T23:59:59`, n.timezone ?? "Asia/Dubai")).toISOString().replace(/[-:]/g, "").replace(/\.\d{3}/, "");
  return `RRULE:${freq};UNTIL=${until}`;
}

export function describeRepeat(n: Norm): string {
  if (!n.repeat) return "";
  const what = n.repeat === "daily" ? "every day" : n.repeat === "weekdays" ? "every weekday (Mon–Fri)" : "every week";
  return n.repeat_until ? `, repeating ${what} until ${dayLabel(parseDate(n.repeat_until), "UTC")}` : `, repeating ${what} with no end date`;
}

export function googleBody(n: Norm): Record<string, unknown> {
  const body: Record<string, unknown> = {};
  if (n.title !== undefined) body.summary = n.title;
  if (n.location !== undefined) body.location = n.location ?? "";
  if (n.description !== undefined) body.description = n.description ?? "";
  if (n.start !== undefined) {
    body.start = n.all_day ? { date: n.start } : { dateTime: n.start, timeZone: n.timezone };
    body.end = n.all_day ? { date: n.end } : { dateTime: n.end, timeZone: n.timezone };
  }
  const rule = recurrenceRule(n);
  if (rule) body.recurrence = [rule];
  return body;
}

function dayLabel(t: number, tz: string): string {
  const p = Object.fromEntries(new Intl.DateTimeFormat("en-GB", { timeZone: tz, weekday: "short", day: "numeric", month: "short", year: "numeric" })
    .formatToParts(t).map((x) => [x.type, x.value]));
  return `${p.weekday} ${p.day} ${p.month} ${p.year}`;
}

export function describeWhen(n: { start?: string; end?: string; all_day?: boolean; timezone?: string }): string {
  if (!n.start) return "";
  const tz = n.timezone ?? "Asia/Dubai";
  if (n.all_day) {
    const s = parseDate(n.start), e = parseDate(n.end ?? n.start) - DAY;
    const f = (t: number) => dayLabel(t, "UTC");
    return e > s ? `${f(s)} to ${f(e)}, all day` : `${f(s)}, all day`;
  }
  const s = parseTime(n.start, tz)!, e = parseTime(n.end!, tz)!;
  const day = (t: number) => dayLabel(t, tz);
  const hm = (t: number) => new Intl.DateTimeFormat("en-GB", { timeZone: tz, hour: "2-digit", minute: "2-digit", hourCycle: "h23" }).format(t);
  return day(s.epoch) === day(e.epoch)
    ? `${day(s.epoch)}, ${hm(s.epoch)}–${hm(e.epoch)} (${tz})`
    : `${day(s.epoch)} ${hm(s.epoch)} to ${day(e.epoch)} ${hm(e.epoch)} (${tz})`;
}

// What the gateway stores and the user approves. Re-built and compared at execution time.
export type ChangeParams =
  | { calendar: "primary"; change: "create"; event: Norm }
  | { calendar: "primary"; change: "update"; event_id: string; set: Norm; before: Before }
  | { calendar: "primary"; change: "delete"; event_id: string; before: Before };
export type Before = { title: string; when: string };

export const EVENT_ID = /^[A-Za-z0-9_-]{5,1024}$/;
export const ACTION_FOR = { create: "create_calendar_event", update: "update_calendar_event", delete: "delete_calendar_event" } as const;

/** Re-validates stored parameters before running them; returns the problem or null. */
export function checkStoredParams(action: string, p: any): string | null {
  try {
    if (!p || p.calendar !== "primary" || ACTION_FOR[p.change as keyof typeof ACTION_FOR] !== action) return "not a calendar change";
    if (p.change === "create") {
      const n = normalizeFields(p.event ?? {}, false, Date.now() - 2 * DAY);
      return JSON.stringify(googleBody(n)) === JSON.stringify(googleBody(p.event)) ? null : "event fields are not normalized";
    }
    if (typeof p.event_id !== "string" || !EVENT_ID.test(p.event_id)) return "bad event_id";
    if (p.change === "update") {
      if (!p.set || !Object.keys(p.set).length) return "nothing to change";
      const n = normalizeFields(p.set, true, Date.now() - 2 * DAY);
      return JSON.stringify(googleBody(n)) === JSON.stringify(googleBody(p.set)) ? null : "changes are not normalized";
    }
    return null;
  } catch (e) { return (e as Error).message; }
}

// ------------------------------------------------------------------ Google event -> what the agent sees
export function shapeEvent(ev: any) {
  const allDay = !!ev.start?.date;
  const me = (ev.attendees ?? []).find((a: any) => a.self);
  return {
    event_id: ev.id,
    title: ev.summary ?? "(no title)",
    start: ev.start?.dateTime ?? ev.start?.date ?? null,
    end: ev.end?.dateTime ?? ev.end?.date ?? null,
    all_day: allDay,
    timezone: ev.start?.timeZone ?? null,
    location: ev.location ?? null,
    busy: ev.transparency !== "transparent",
    my_response: me?.responseStatus ?? null,
    kind: ev.eventType && ev.eventType !== "default" ? ev.eventType : null,
    link: ev.htmlLink ?? null,
    repeats: !!ev.recurringEventId,
  };
}
const epochOf = (s: string | null, allDay: boolean) => (s ? (allDay ? parseDate(s) : Date.parse(s)) : NaN);

export function findClashes(events: ReturnType<typeof shapeEvent>[]) {
  const timed = events.filter((e) => !e.all_day && e.busy && e.my_response !== "declined")
    .map((e) => ({ e, s: epochOf(e.start, false), t: epochOf(e.end, false) }))
    .filter((x) => Number.isFinite(x.s) && Number.isFinite(x.t))
    .sort((a, b) => a.s - b.s);
  const out: { a: string; b: string; overlap_minutes: number }[] = [];
  for (let i = 0; i < timed.length; i++) {
    for (let j = i + 1; j < timed.length && timed[j].s < timed[i].t; j++) {
      out.push({ a: timed[i].e.event_id, b: timed[j].e.event_id,
        overlap_minutes: Math.round((Math.min(timed[i].t, timed[j].t) - timed[j].s) / 60000) });
    }
  }
  return out;
}


export function toLocal(s: string | null, tz: string | null): string | undefined {
  if (!s) return undefined;
  const e = Date.parse(s);
  if (!Number.isFinite(e)) return undefined;
  const p = Object.fromEntries(new Intl.DateTimeFormat("en-CA", { timeZone: tz ?? "Asia/Dubai", hourCycle: "h23",
    year: "numeric", month: "2-digit", day: "2-digit", hour: "2-digit", minute: "2-digit" }).formatToParts(e).map((x) => [x.type, x.value]));
  return `${p.year}-${p.month}-${p.day}T${p.hour}:${p.minute}`;
}
