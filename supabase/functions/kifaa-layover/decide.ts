// Layover alerts: what to do at one check of one trip. Pure: no network, no database.
// The plan itself comes from layover-core.js, the same file the web page uses.
import "./layover-core.js";
// deno-lint-ignore no-explicit-any
export const L = (globalThis as any).KifaaLayover;

const M = 60_000;
export const SOON_MIN = 15;          // "head back soon" this long before leave-by
export const MOVED_MIN = 5;          // a leave-by this much earlier than last told is worth a message
export const GAP_MIN = 10;           // not more than one "changed" message in this time
export const MAX_CHANGES = 6;        // "changed" messages per trip (soon / now / stop always go)
export const LIVE_FROM_MIN = 240;    // look at traffic from 4 hours before leave-by
export const RECHECK_FAR_MIN = 30;
export const RECHECK_NEAR_MIN = 10;  // in the last hour before leave-by
export const DEFAULT_EXTRA_MIN = 25; // added to the drive when live traffic can't be read

export const ADDRESS: Record<string, string> = {
  mall: "The Dubai Mall, Dubai, United Arab Emirates",
  burj: "Burj Khalifa, Dubai, United Arab Emirates",
  frame: "Dubai Frame, Dubai, United Arab Emirates",
  museum: "Museum of the Future, Dubai, United Arab Emirates",
  creek: "Al Fahidi Historical Neighbourhood, Dubai, United Arab Emirates",
};
export const AIRPORT = "Dubai International Airport, Dubai, United Arab Emirates";
const ZONE_MIN: Record<string, number> = { mall: 20, burj: 20, frame: 20, museum: 20, creek: 20 };

export type Trip = {
  land_at: string; depart_at: string; stops: string[]; easy: boolean; bags: boolean; outside: boolean;
  delay_min: number; gate_min: number; traffic_min: number;
  told_leave_by: string | null; told_stops: string[] | null;
  soon_sent: boolean; now_sent: boolean; changes_sent: number; last_message_at: string | null;
};
export type Kind = "plan" | "changed" | "soon" | "now" | "airside" | "return_now";
export type Decision = {
  kind: Kind | null; stops: string[]; dropped: string[]; leaveBy: number | null; trafficMin: number;
  gateBy: number; boardAt: number; windowMin: number; reason: string | null; driveBack: number | null;
  nextCheck: number; done: boolean; trafficKnown: boolean;
};

function toCore(t: Trip, trafficMin: number) {
  return { landAt: Date.parse(t.land_at), departAt: Date.parse(t.depart_at), visa: "ok", wants: t.stops.slice(),
    bags: t.bags, easy: t.easy, outside: t.outside,
    events: { delay: t.delay_min, traffic: trafficMin, gate: t.gate_min } };
}

// People forget to say they have left. Once they were told a plan and could be out, assume they are.
function settle(now: number, t: Trip): Trip {
  const out = t.outside || (t.told_leave_by !== null && now >= L.windowFor(toCore(t, 0)).exitAt);
  return out === t.outside ? t : { ...t, outside: out };
}

// Which drive to ask Google about, or null while it is too early to be useful.
export function liveQuery(now: number, trip: Trip): { from: string; at: number } | null {
  const t = settle(now, trip);
  const p = L.plan(toCore(t, t.traffic_min));
  if (p.outcome !== "city" || p.leaveBy - now > LIVE_FROM_MIN * M) return null;
  return { from: p.stops[p.stops.length - 1].id, at: Math.max(now, p.leaveBy) };
}

// liveMin: Google's drive time from the last stop to the airport, null if it wasn't asked for,
// undefined if it was asked for and failed.
export function decide(now: number, trip: Trip, liveMin: number | null | undefined): Decision {
  const t = settle(now, trip);
  let traffic = t.traffic_min, known = typeof liveMin === "number";
  const before = L.plan(toCore(t, traffic));
  const last = before.stops[before.stops.length - 1];
  if (known && last) traffic = Math.max(0, Math.ceil(liveMin as number) - ZONE_MIN[last.id]);
  // Unknown: assume it is busy, but only in the last hour. Earlier, one failed look must not cut a stop for good.
  else if (liveMin === undefined && before.outcome === "city" && before.leaveBy - now <= 60 * M)
    traffic = Math.max(traffic, DEFAULT_EXTRA_MIN);
  let p = L.plan(toCore(t, traffic));

  // Already at (or past) the last stop: nothing left to cut, only the way back matters.
  if (t.outside && last && now >= last.start && before.outcome === "city") {
    const driveBack = ZONE_MIN[last.id] + traffic;
    p = { ...before, dropped: [], driveBack, leaveBy: L.windowFor(toCore(t, traffic)).backBy - driveBack * M };
  }
  const w = p.window;
  const base = { stops: p.stops.map((s: { id: string }) => s.id) as string[], leaveBy: null as number | null,
    dropped: [] as string[], trafficMin: traffic, trafficKnown: known, gateBy: w.gateBy, boardAt: w.boardAt,
    windowMin: Math.max(0, w.minutes), reason: p.reason as string | null, driveBack: null as number | null };
  if (p.outcome !== "city")
    return { ...base, kind: p.outcome === "return_now" ? "return_now" : "airside", nextCheck: now, done: true };

  const leaveBy = p.leaveBy as number;
  const told = t.told_leave_by ? Date.parse(t.told_leave_by) : null;
  const dropped = (t.told_stops ?? t.stops).filter((s) => !base.stops.includes(s));
  const out = { ...base, leaveBy, dropped, driveBack: p.driveBack as number };
  // Next check: often near leave-by, and exactly on the two reminders.
  const nextFor = (soonSent: boolean, nowSent: boolean) => {
    const toLeave = leaveBy - now;
    const marks = [now + (toLeave > 60 * M ? RECHECK_FAR_MIN : RECHECK_NEAR_MIN) * M];
    if (toLeave > LIVE_FROM_MIN * M) marks[0] = leaveBy - LIVE_FROM_MIN * M;
    if (!soonSent && leaveBy - SOON_MIN * M > now) marks.push(leaveBy - SOON_MIN * M);
    if (!nowSent && leaveBy > now) marks.push(leaveBy);
    return Math.min(...marks);
  };
  const pick = (kind: Kind | null, done = false): Decision => ({ ...out, kind, done,
    nextCheck: nextFor(t.soon_sent || kind === "soon" || kind === "now", t.now_sent || kind === "now") });

  if (now >= leaveBy) {
    // Still in the airport when it is time to be coming back: the visit is off.
    if (!t.outside && !told) return { ...pick("airside", true), stops: [], leaveBy: null, reason: "short" };
    return t.now_sent ? pick(null, true) : pick("now", true);
  }
  if (told === null) return pick("plan");
  if (!t.soon_sent && leaveBy - now <= SOON_MIN * M) return pick("soon");
  const changed = dropped.length > 0 || told - leaveBy >= MOVED_MIN * M;
  const recently = t.last_message_at !== null && now - Date.parse(t.last_message_at) < GAP_MIN * M;
  // A cut stop always gets a message; a small move waits its turn.
  if (changed && (dropped.length > 0 || (!recently && t.changes_sent < MAX_CHANGES))) return pick("changed");
  return pick(null);
}

// ------------------------------------------------------------------ message text
const NAMES: Record<string, Record<string, string>> = {
  en: { mall: "Dubai Mall", burj: "Burj Khalifa", frame: "Dubai Frame", museum: "Museum of the Future", creek: "Old Dubai and the Creek" },
  ar: { mall: "دبي مول", burj: "برج خليفة", frame: "برواز دبي", museum: "متحف المستقبل", creek: "دبي القديمة والخور" },
};
export function message(d: Decision, lang: string): string {
  const ar = lang === "ar";
  const n = NAMES[ar ? "ar" : "en"];
  const list = (ids: string[]) => new Intl.ListFormat(ar ? "ar" : "en-GB").format(ids.map((i) => n[i]));
  const time = (ms: number) => new Intl.DateTimeFormat(ar ? "ar-EG-u-nu-arab" : "en-GB",
    { hour: "2-digit", minute: "2-digit", hourCycle: "h23", timeZone: "Asia/Dubai" }).format(new Date(ms));
  const num = (v: number) => new Intl.NumberFormat(ar ? "ar-EG-u-nu-arab" : "en-GB").format(v);
  const lb = d.leaveBy === null ? "" : time(d.leaveBy);
  const traffic = d.trafficKnown
    ? (ar ? `الطريق إلى المطار: نحو ${num(d.driveBack!)} دقيقة حسب خرائط Google.` : `Drive to the airport: about ${d.driveBack} min (Google Maps).`)
    : (ar ? `سأتابع الطريق قبل موعد عودتك. التقدير الآن: ${num(d.driveBack ?? 0)} دقيقة.` : `I'll check traffic closer to the time. Estimate for now: ${d.driveBack ?? 0} min.`);
  const unknown = ar ? "لم أتمكن من قراءة حركة المرور الآن، فأضفت وقتًا احتياطيًا." : "I couldn't read live traffic just now, so I added extra time.";
  const drive = d.trafficKnown || d.kind === "plan" ? traffic : unknown;
  const gate = ar ? `الهدف: عند البوابة ${time(d.gateBy)}، والصعود نحو ${time(d.boardAt)}. راجع بطاقة الصعود.`
                  : `Aim: at your gate by ${time(d.gateBy)}; boarding about ${time(d.boardAt)}. Check your boarding pass.`;
  switch (d.kind) {
    case "plan": return ar
      ? `✈️ توقفك في دبي\nالخطة: ${list(d.stops)}\n⏰ غادر المدينة قبل ${lb}\n${d.dropped.length ? `حُذف لضيق الوقت: ${list(d.dropped)}\n` : ""}${drive}\n${gate}\nهذا تقدير وليس ضمانًا.`
      : `✈️ Your Dubai layover\nPlan: ${list(d.stops)}\n⏰ Leave the city by ${lb}\n${d.dropped.length ? `Left out, not enough time: ${list(d.dropped)}\n` : ""}${drive}\n${gate}\nThis is an estimate, not a guarantee.`;
    case "changed": return ar
      ? `🔄 تغيّرت خطة توقفك\n${d.dropped.length ? `اترك: ${list(d.dropped)}\n` : ""}⏰ الموعد الجديد لمغادرة المدينة: ${lb}\n${drive}`
      : `🔄 Your layover plan changed\n${d.dropped.length ? `Skip: ${list(d.dropped)}\n` : ""}⏰ New time to leave the city: ${lb}\n${drive}`;
    case "soon": return ar ? `⏳ استعد للعودة إلى المطار. غادر قبل ${lb}.\n${drive}` : `⏳ Get ready to head back. Leave by ${lb}.\n${drive}`;
    case "now": return ar ? `🚕 غادر الآن إلى مطار دبي الدولي.\n${drive}\n${gate}` : `🚕 Leave now for Dubai International Airport.\n${drive}\n${gate}`;
    case "return_now": return ar ? `🚕 عُد إلى المطار الآن. لم يعد الوقت يكفي لبقية الأماكن.\n${gate}` : `🚕 Go back to the airport now. There is no longer time for the remaining stops.\n${gate}`;
    case "airside": return ar
      ? `🛑 ابقَ في المطار.\n${d.reason === "closed" ? "الأماكن التي اخترتها مغلقة خلال وقتك الآمن." : "الوقت خارج المطار لا يكفي لحماية رحلتك التالية."}\nتوقفت تنبيهات هذا التوقف.`
      : `🛑 Stay in the airport.\n${d.reason === "closed" ? "The places you chose are closed during your safe time." : "There isn't enough time outside to protect your next flight."}\nAlerts for this layover have stopped.`;
  }
  return "";
}
