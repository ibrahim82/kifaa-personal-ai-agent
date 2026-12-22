// KIFAA travel watcher (KIFAA multi-user project).
//
// Three callers, each with its own secret:
//  - pg_cron (via public.kifaa_watcher_tick) sends x-kifaa-cron when a task is due for a check.
//  - Telegram sends X-Telegram-Bot-Api-Secret-Token with each bot update (/start <code>, /stop, and taps on
//    the Approve / Not now buttons of a calendar suggestion).
//  - The setup call (public.kifaa_watcher_call('{"action":"setup_telegram"}') run by the owner in SQL)
//    sets the bot's webhook and stores the bot's username for the approval page.
//
// User-supplied secrets (edge function secrets): GOOGLE_MAPS_API_KEY, TELEGRAM_BOT_TOKEN.
// The cron secret can also run {"action":"check_maps"}: one route between two public landmarks, no user data.
// JWT verification is off: none of these callers has a Supabase JWT; the secrets above are checked instead.

import "jsr:@supabase/functions-js/edge-runtime.d.ts";
import { createClient } from "npm:@supabase/supabase-js@2";
import { BUFFER_MIN, decide, type Decision, type Prev, type State } from "./decide.ts";
import { accessToken, CalError, gcal } from "./google.ts";
import { checkStoredParams, googleBody } from "./caltime.ts";
import {
  buttons, driveProposal, fromGoogle, type Lang, outcomeText, parseCallback, proposalMessage, proposalParams, proposalSummary,
} from "./proactive.ts";

const SUPABASE_URL = Deno.env.get("SUPABASE_URL")!;
const db = createClient(SUPABASE_URL, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, {
  auth: { persistSession: false, autoRefreshToken: false },
});
// "Google Maps Route" is the name the owner first saved the key under; both names work.
const MAPS_KEY = Deno.env.get("GOOGLE_MAPS_API_KEY") ?? Deno.env.get("Google Maps Route") ?? "";
const BOT_TOKEN = Deno.env.get("TELEGRAM_BOT_TOKEN") ?? "";
const SELF_URL = `${SUPABASE_URL}/functions/v1/kifaa-watcher`;

const ARRIVE_EARLY_MIN = BUFFER_MIN; // leave-by time aims to arrive this many minutes early
const MAX_ERRORS = 3;
// Timing and message rules live in decide.ts.

const secrets = new Map<string, string>();
async function secret(name: string): Promise<string> {
  if (!secrets.has(name)) {
    const { data, error } = await db.rpc("kifaa_internal_secret", { p_name: name });
    if (error || typeof data !== "string" || data.length < 32) throw new Error("secret unavailable");
    secrets.set(name, data);
  }
  return secrets.get(name)!;
}
function same(a: string, b: string): boolean {
  if (a.length !== b.length) return false;
  let d = 0;
  for (let i = 0; i < a.length; i++) d |= a.charCodeAt(i) ^ b.charCodeAt(i);
  return d === 0;
}
const json = (body: unknown, status = 200) => Response.json(body, { status });

// ------------------------------------------------------------------ Google Routes
type Route = { durationS: number; staticS: number; meters: number };
async function computeRoute(origin: string, destination: string, lang: string): Promise<Route> {
  const res = await fetch("https://routes.googleapis.com/directions/v2:computeRoutes", {
    method: "POST",
    headers: {
      "Content-Type": "application/json",
      "X-Goog-Api-Key": MAPS_KEY,
      "X-Goog-FieldMask": "routes.duration,routes.staticDuration,routes.distanceMeters",
    },
    signal: AbortSignal.timeout(10000),
    body: JSON.stringify({
      origin: { address: origin },
      destination: { address: destination },
      travelMode: "DRIVE",
      routingPreference: "TRAFFIC_AWARE_OPTIMAL",
      languageCode: lang === "ar" ? "ar" : "en",
      units: "METRIC",
    }),
  });
  if (!res.ok) {
    const text = await res.text();
    throw new Error(`routes ${res.status}: ${text.slice(0, 200)}`);
  }
  const body = await res.json();
  const r = body?.routes?.[0];
  if (!r?.duration) throw new Error("no route found");
  const secs = (s: string | undefined) => (s ? parseInt(String(s).replace(/s$/, ""), 10) : NaN);
  const durationS = secs(r.duration);
  const staticS = secs(r.staticDuration);
  return { durationS, staticS: Number.isFinite(staticS) ? staticS : durationS, meters: r.distanceMeters ?? 0 };
}

// ------------------------------------------------------------------ Telegram
async function telegram(method: string, payload: Record<string, unknown>) {
  const res = await fetch(`https://api.telegram.org/bot${BOT_TOKEN}/${method}`, {
    method: "POST",
    signal: AbortSignal.timeout(10000),
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify(payload),
  });
  const body = await res.json().catch(() => ({}));
  if (!res.ok || !body.ok) throw new TelegramError(res.status, String(body.description ?? ""));
  return body.result;
}
class TelegramError extends Error {
  constructor(public status: number, public description: string) {
    super(`telegram ${status}: ${description}`);
  }
}
const send = (chatId: number, text: string, markup?: unknown) =>
  telegram("sendMessage", { chat_id: chatId, text, link_preview_options: { is_disabled: true },
    ...(markup ? { reply_markup: markup } : {}) });

// "gone": the user blocked the bot or the chat no longer exists, so the link is removed.
// "retry": anything else (rate limit, Telegram or network trouble); the caller backs off.
type Delivery = "ok" | "gone" | "retry";
async function deliver(chatId: number, text: string): Promise<Delivery> {
  try {
    await send(chatId, text);
    return "ok";
  } catch (e) {
    if (e instanceof TelegramError &&
        (e.status === 403 || /chat not found|user is deactivated|bot was blocked|chat was deleted/i.test(e.description))) {
      console.error("kifaa-watcher telegram gone", e.status);
      await db.rpc("kifaa_watcher_telegram_gone", { p_chat_id: chatId });
      return "gone";
    }
    console.error("kifaa-watcher telegram failed", e instanceof TelegramError ? e.status : "network");
    return "retry";
  }
}

// ------------------------------------------------------------------ wording
type Row = {
  task_id: string; title: string; due_at: string; destination: string; start_from: string;
  origin_address: string | null; chat_id: number; timezone: string; language: string;
  alert_status: string | null; notified_duration_s: number | null; leave_by: string | null;
  messages_sent: number | null; errors: number | null;
  notified_state: State | null; notified_delay_s: number | null; nudge_sent: boolean; good_sent: boolean;
  alerts_sent: number; last_message_at: string | null; rescheduled: boolean; send_failures: number;
};

function fmt(d: Date, row: Row, withDay = false): string {
  const opts: Intl.DateTimeFormatOptions = { timeZone: row.timezone, hour: "numeric", minute: "2-digit" };
  if (withDay) Object.assign(opts, { weekday: "short", day: "numeric", month: "short" });
  try {
    return new Intl.DateTimeFormat(row.language === "ar" ? "ar-AE" : "en-GB", opts).format(d);
  } catch {
    return new Intl.DateTimeFormat("en-GB", { ...opts, timeZone: "Asia/Dubai" }).format(d);
  }
}
const mins = (s: number) => Math.max(1, Math.round(s / 60));
const mapsLink = (origin: string, dest: string) =>
  "https://www.google.com/maps/dir/?api=1&travelmode=driving&origin=" + encodeURIComponent(origin) +
  "&destination=" + encodeURIComponent(dest);

function firstMessage(row: Row, r: Route, now: Date, leaveBy: Date): string {
  const due = new Date(row.due_at);
  const eta = new Date(now.getTime() + r.durationS * 1000);
  const heavy = r.durationS >= r.staticS * 1.25;
  const late = eta.getTime() > due.getTime();
  const lateMin = Math.round((eta.getTime() - due.getTime()) / 60000);
  const from = row.start_from === "work" ? (row.language === "ar" ? "العمل" : "work") : (row.language === "ar" ? "المنزل" : "home");
  if (row.language === "ar") {
    return [
      `${row.rescheduled ? "تحديث: " : ""}تنبيه الطريق: ${row.title}`,
      `الوجهة: ${row.destination}`,
      `الموعد: ${fmt(due, row, true)}`,
      `مدة القيادة الآن من ${from}: ${mins(r.durationS)} دقيقة` +
        (heavy ? ` (زحمة، المعتاد ${mins(r.staticS)} دقيقة)` : ""),
      leaveBy.getTime() > now.getTime()
        ? `اخرج قبل: ${fmt(leaveBy, row)} لتصل قبل الموعد بـ ${ARRIVE_EARLY_MIN} دقائق.`
        : late ? `اخرج الآن. ستصل تقريبًا ${fmt(eta, row)}، متأخرًا نحو ${lateMin} دقيقة.`
               : `اخرج الآن.`,
      `وقت الوصول إذا خرجت الآن: ${fmt(eta, row)}`,
      `الاتجاهات: ${mapsLink(row.origin_address!, row.destination)}`,
      `سأراسلك مرة أخرى إذا ساءت حركة المرور. هذا تقدير، والزحمة قد تتغير.`,
    ].join("\n");
  }
  return [
    `${row.rescheduled ? "Updated: " : ""}Travel alert: ${row.title}`,
    `Going to: ${row.destination}`,
    `When: ${fmt(due, row, true)}`,
    `Drive time now from ${from}: ${mins(r.durationS)} min` +
      (heavy ? ` (heavy traffic, usually ${mins(r.staticS)} min)` : ""),
    leaveBy.getTime() > now.getTime()
      ? `Leave by: ${fmt(leaveBy, row)} to arrive ${ARRIVE_EARLY_MIN} minutes early.`
      : late ? `Leave now. You'll arrive around ${fmt(eta, row)}, about ${lateMin} min late.`
             : `Leave now.`,
    `ETA if you leave now: ${fmt(eta, row)}`,
    `Directions: ${mapsLink(row.origin_address!, row.destination)}`,
    `I'll message you again if traffic gets worse. Traffic estimates can change.`,
  ].join("\n");
}

function worseMessage(row: Row, r: Route, now: Date, leaveBy: Date): string {
  const eta = new Date(now.getTime() + r.durationS * 1000);
  const was = mins(row.notified_duration_s ?? r.staticS);
  if (row.language === "ar") {
    return [
      `حركة المرور ساءت: ${row.title}`,
      `مدة القيادة الآن ${mins(r.durationS)} دقيقة (كانت ${was}).`,
      leaveBy.getTime() > now.getTime() ? `اخرج قبل: ${fmt(leaveBy, row)}` : `اخرج الآن.`,
      `وقت الوصول إذا خرجت الآن: ${fmt(eta, row)}`,
    ].join("\n");
  }
  return [
    `Traffic got worse: ${row.title}`,
    `Drive time is now ${mins(r.durationS)} min (was ${was}).`,
    leaveBy.getTime() > now.getTime() ? `New leave-by time: ${fmt(leaveBy, row)}` : `Leave now.`,
    `ETA if you leave now: ${fmt(eta, row)}`,
  ].join("\n");
}

function nudgeMessage(row: Row, r: Route, now: Date): string {
  const eta = new Date(now.getTime() + r.durationS * 1000);
  if (row.language === "ar") {
    return [
      `حان وقت الخروج إلى ${row.title} (${fmt(new Date(row.due_at), row)})`,
      `مدة القيادة الآن ${mins(r.durationS)} دقيقة. ستصل تقريبًا ${fmt(eta, row)}.`,
      `الاتجاهات: ${mapsLink(row.origin_address!, row.destination)}`,
    ].join("\n");
  }
  return [
    `Time to leave for ${row.title} (${fmt(new Date(row.due_at), row)})`,
    `Drive time now: ${mins(r.durationS)} min. You'd arrive around ${fmt(eta, row)}.`,
    `Directions: ${mapsLink(row.origin_address!, row.destination)}`,
  ].join("\n");
}

function lateMessage(row: Row, r: Route, now: Date, delayS: number): string {
  const eta = new Date(now.getTime() + r.durationS * 1000);
  if (row.language === "ar") {
    return [
      `ستتأخر نحو ${mins(delayS)} دقيقة عن ${row.title} (${fmt(new Date(row.due_at), row)})`,
      `مدة القيادة الآن ${mins(r.durationS)} دقيقة. إذا خرجت الآن ستصل تقريبًا ${fmt(eta, row)}.`,
      `الاتجاهات: ${mapsLink(row.origin_address!, row.destination)}`,
      `يمكن لكفاءة أن يجهّز لك رسالة اعتذار عن التأخير لترسلها بنفسك.`,
    ].join("\n");
  }
  return [
    `You'll be about ${mins(delayS)} min late for ${row.title} (${fmt(new Date(row.due_at), row)})`,
    `Drive time now: ${mins(r.durationS)} min. Leaving now, you'd arrive around ${fmt(eta, row)}.`,
    `Directions: ${mapsLink(row.origin_address!, row.destination)}`,
    `KIFAA can draft a short "running late" note for you to send yourself.`,
  ].join("\n");
}

function goodMessage(row: Row, r: Route, leaveBy: Date): string {
  return row.language === "ar"
    ? `خبر جيد: ستصل في الوقت إلى ${row.title}. اخرج قبل ${fmt(leaveBy, row)} (القيادة ${mins(r.durationS)} دقيقة الآن).`
    : `Good news: you're on time for ${row.title} again. Leave by ${fmt(leaveBy, row)} (${mins(r.durationS)} min drive now).`;
}

// ------------------------------------------------------------------ the watcher
async function record(taskId: string, args: Record<string, unknown>) {
  const { error } = await db.rpc("kifaa_watcher_record", { p_task_id: taskId, ...args });
  if (error) console.error("kifaa-watcher record failed", error.code);
}

async function check(row: Row): Promise<string> {
  const now = new Date();
  const isNew = row.alert_status === null;                    // no state yet, or the task's time/place changed

  if (!row.origin_address) {
    if (!isNew) return "skip";
    const text = row.language === "ar"
      ? `لا أستطيع حساب الطريق إلى "${row.title}": لا يوجد عنوان ${row.start_from === "work" ? "العمل" : "المنزل"} محفوظ. أضفه في صفحة KIFAA.`
      : `I can't plan the drive to "${row.title}": no ${row.start_from} address is saved. Add it on the KIFAA page.`;
    if (await deliver(row.chat_id, text) === "gone") return "telegram_gone";
    await record(row.task_id, { p_status: "no_origin", p_message_kind: "no_origin", p_reset: true });
    return "no_origin";
  }

  let route: Route;
  try {
    route = await computeRoute(row.origin_address, row.destination, row.language);
  } catch (e) {
    // Status only: Google's error text can repeat the addresses.
    console.error("kifaa-watcher route failed", String(e).match(/routes (\d+)/)?.[1] ?? "no route");
    const errors = (isNew ? 0 : row.errors ?? 0) + 1;
    if (errors >= MAX_ERRORS) {
      const text = row.language === "ar"
        ? `لم أتمكن من حساب الطريق إلى "${row.destination}" لموعد ${row.title}. تحقّق من العنوان وخطّط للوقت بنفسك.`
        : `I couldn't get a route to "${row.destination}" for ${row.title}. Check the address and plan your own buffer.`;
      if (await deliver(row.chat_id, text) === "gone") return "telegram_gone";
      await record(row.task_id, { p_status: "failed", p_error: true, p_message_kind: "failed", p_reset: isNew });
      return "failed";
    }
    await record(row.task_id, {
      p_status: "watching", p_error: true, p_reset: isNew,
      p_next_check_at: new Date(now.getTime() + 60_000).toISOString(),
    });
    return "route_error";
  }

  const prev: Prev = {
    isNew, messagesSent: row.messages_sent ?? 0, alertsSent: row.alerts_sent ?? 0,
    notifiedDurationS: row.notified_duration_s, notifiedState: row.notified_state,
    notifiedDelayS: row.notified_delay_s, nudgeSent: !!row.nudge_sent, goodSent: !!row.good_sent,
    lastMessageAt: row.last_message_at ? new Date(row.last_message_at) : null,
  };
  const d: Decision = decide(now, new Date(row.due_at), route.durationS, prev);
  const status = d.done ? "done" : "watching";

  if (!d.kind) {
    // No news: keep the leave-by time the user already has, check again later.
    await record(row.task_id, { p_status: status, p_next_check_at: d.nextCheck.toISOString() });
    return d.done ? "done" : "unchanged";
  }
  const text =
    d.kind === "plan" ? firstMessage(row, route, now, d.leaveBy) :
    d.kind === "worse" ? worseMessage(row, route, now, d.leaveBy) :
    d.kind === "late" ? lateMessage(row, route, now, d.delayS) :
    d.kind === "nudge" ? nudgeMessage(row, route, now) :
    goodMessage(row, route, d.leaveBy);
  const sent = await deliver(row.chat_id, text);
  if (sent === "gone") return "telegram_gone";
  if (sent === "retry") {
    await db.rpc("kifaa_watcher_send_failed", { p_task_id: row.task_id });
    return "send_retry";
  }
  await record(row.task_id, {
    p_status: status, p_notified_duration_s: route.durationS, p_leave_by: d.leaveBy.toISOString(),
    p_next_check_at: d.nextCheck.toISOString(), p_message_kind: d.kind, p_reset: d.kind === "plan",
    p_state: d.state, p_delay_s: d.delayS,
  });
  if (d.kind === "plan" || d.kind === "worse" || d.kind === "late") await suggestFix(row, d.leaveBy);
  return d.kind;
}


// ------------------------------------------------------------------ proactive calendar fix
// After a plan, worse or late alert: if the drive overlaps one of the user's own meetings, offer to move
// that meeting to a free slot after the appointment. Best effort: any problem here never affects the alert.
async function suggestFix(row: Row, leaveBy: Date) {
  try {
    const { data: ctx } = await db.rpc("kifaa_proactive_context", { p_task_id: row.task_id });
    if (!ctx?.refresh_token) return;
    const at = await accessToken(ctx.refresh_token);
    const due = new Date(row.due_at);
    const q = new URLSearchParams({
      timeMin: new Date(Math.min(leaveBy.getTime(), Date.now())).toISOString(),
      timeMax: new Date(due.getTime() + 16 * 3600_000).toISOString(),
      singleEvents: "true", orderBy: "startTime", maxResults: "50",
      fields: "items(id,summary,start,end,status,transparency,organizer(self),attendees(self,responseStatus))",
    });
    const data = await gcal(at, "GET", "/calendars/primary/events?" + q.toString());
    const events = (data.items ?? []).map((e: any) => fromGoogle(e, row.timezone)).filter(Boolean);
    const p = driveProposal(events, leaveBy.getTime(), due.getTime(), row.title, Date.now());
    if (!p) return;
    const minutesLeft = Math.max(15, Math.floor((p.event.start - Date.now()) / 60_000));
    const { data: c, error } = await db.rpc("kifaa_proactive_consent", {
      p_user: ctx.user_id, p_origin: "watcher", p_parameters: proposalParams(p), p_summary: proposalSummary(p),
      p_ttl_minutes: minutesLeft,
    });
    if (error || c?.outcome !== "created") return;
    const lang: Lang = c.language === "ar" ? "ar" : "en";
    try {
      const m = await send(row.chat_id, proposalMessage(p, lang), buttons("ask", c.request_id, c.params_hash, lang));
      await db.rpc("kifaa_proactive_message", { p_request_id: c.request_id, p_chat_id: row.chat_id, p_message_id: m.message_id });
    } catch {
      await db.rpc("kifaa_proactive_withdraw", { p_request_id: c.request_id });
    }
  } catch (e) {
    console.error("kifaa-watcher proactive failed", e instanceof CalError ? e.kind : e instanceof Error ? e.name : "error");
  }
}

type Go = { outcome: "go"; execution_id: string; user_id: string; parameters: any; refresh_token: string };

// Runs one approved, already-consumed suggestion in Google Calendar. Returns the words for the user.
async function runChange(go: Go, lang: Lang): Promise<string> {
  const p = go.parameters;
  const problem = checkStoredParams("update_calendar_event", p);
  if (problem) {
    await db.rpc("kifaa_cal_finish", { p_exec: go.execution_id, p_ok: false, p_external_ref: null, p_note: "invalid" });
    return outcomeText("refused", lang, problem);
  }
  try {
    const at = await accessToken(go.refresh_token);
    const ev = await gcal(at, "PATCH", `/calendars/primary/events/${encodeURIComponent(p.event_id)}?fields=id`, googleBody(p.set));
    await db.rpc("kifaa_cal_finish", { p_exec: go.execution_id, p_ok: true, p_external_ref: ev?.id ?? p.event_id,
      p_note: "Changed in the user's Google Calendar (KIFAA suggestion)." });
    await db.rpc("kifaa_cal_mark", { p_user: go.user_id, p_ok: true });
    return outcomeText("done", lang);
  } catch (e) {
    const kind = e instanceof CalError ? e.kind : "internal";
    await db.rpc("kifaa_cal_finish", { p_exec: go.execution_id, p_ok: false, p_external_ref: null, p_note: kind });
    if (kind === "needs_reconnect") await db.rpc("kifaa_cal_mark", { p_user: go.user_id, p_ok: false, p_error: "needs_reconnect" });
    if (kind === "down") return outcomeText("uncertain", lang);
    return outcomeText("failed", lang, e instanceof CalError ? e.message : "the calendar request failed.");
  }
}

// Edit the suggestion message to show where it stands; the original text stays above the status line.
async function showOutcome(chatId: number, messageId: number | null, original: string, status: string, markup?: unknown) {
  const base = original.split("\n\n▶ ")[0];
  const text = (base ? base + "\n\n▶ " : "") + status;
  if (messageId) {
    try {
      await telegram("editMessageText", { chat_id: chatId, message_id: messageId, text,
        reply_markup: markup ?? { inline_keyboard: [] } });
      return;
    } catch { /* message too old or unchanged: send a new one */ }
  }
  await send(chatId, status).catch(() => {});
}

// A tap on Approve, "Yes, move it" or Not now.
async function telegramCallback(cq: any) {
  const answer = (text?: string) => telegram("answerCallbackQuery", { callback_query_id: cq.id, ...(text ? { text } : {}) }).catch(() => {});
  const chat = cq?.message?.chat;
  const parsed = parseCallback(cq?.data);
  if (!parsed || !chat || chat.type !== "private" || Number(cq.from?.id) !== Number(chat.id)) { await answer(); return json({ ok: true }); }
  const chatId = Number(chat.id), messageId = Number(cq.message.message_id) || null, original = String(cq.message.text ?? "");
  const { data, error } = await db.rpc("kifaa_tg_decide", {
    p_chat_id: chatId, p_request_id: parsed.requestId, p_hash8: parsed.hash8, p_step: parsed.step,
  });
  await answer();
  if (error || !data) { console.error("kifaa-watcher decide failed", error?.code ?? "empty"); return json({ ok: true }); }
  const lang: Lang = data.language === "ar" ? "ar" : "en";
  switch (data.outcome) {
    case "confirm":
      await showOutcome(chatId, messageId, original, outcomeText("confirm", lang), buttons("confirm", parsed.requestId, data.params_hash, lang));
      break;
    case "go":
      await showOutcome(chatId, messageId, original, await runChange(data as Go, lang));
      break;
    case "declined": case "expired": case "used":
      await showOutcome(chatId, messageId, original, outcomeText(data.outcome, lang));
      break;
    case "unlinked":
      break;
    default:
      await showOutcome(chatId, messageId, original, outcomeText("refused", lang, String(data.reason ?? "")));
  }
  return json({ ok: true });
}

// Suggestions the user approved on the web page instead of in Telegram.
async function runWebApproved(): Promise<number> {
  const { data, error } = await db.rpc("kifaa_proactive_take");
  if (error) { console.error("kifaa-watcher take failed", error.code); return 0; }
  for (const go of (data ?? []) as (Go & { chat_id: number | null; message_id: number | null; language: string })[]) {
    const lang: Lang = go.language === "ar" ? "ar" : "en";
    const words = await runChange(go, lang);
    if (go.chat_id) await showOutcome(go.chat_id, go.message_id, "", words);
  }
  return (data ?? []).length;
}

// Traffic-free trip time for tracked events up to 6 hours ahead, so long trips are checked earlier.
async function estimate(e: { task_id: string; destination: string; origin_address: string; language: string }) {
  try {
    const r = await computeRoute(e.origin_address, e.destination, e.language);
    await db.rpc("kifaa_watcher_set_typical", { p_task_id: e.task_id, p_typical_s: r.staticS });
    return "estimated";
  } catch (err) {
    console.error("kifaa-watcher estimate failed", String(err).match(/routes (\d+)/)?.[1] ?? "no route");
    await db.rpc("kifaa_watcher_set_typical", { p_task_id: e.task_id, p_typical_s: null });
    return "estimate_error";
  }
}

// One "Stopped tracking" message for an event that was cancelled, done, untracked or deleted after
// the user already got a message about it.
type Notice = { id: number; title: string; reason: string; attempts: number; chat_id: number; language: string };
function noticeText(n: Notice): string {
  const ar: Record<string, string> = {
    cancelled: "تم إلغاؤه", done: "تم تعليمه كمنجز", untracked: "أوقفت متابعته", deleted: "تم حذفه",
  };
  const en: Record<string, string> = {
    cancelled: "it was cancelled", done: "it's marked done", untracked: "you turned tracking off", deleted: "it was deleted",
  };
  return n.language === "ar"
    ? `توقفت متابعة الطريق إلى ${n.title}: ${ar[n.reason] ?? ar.cancelled}.`
    : `Stopped tracking ${n.title}: ${en[n.reason] ?? en.cancelled}.`;
}
async function notify(n: Notice): Promise<string> {
  const sent = await deliver(n.chat_id, noticeText(n));
  if (sent === "gone") return "telegram_gone";
  await db.rpc("kifaa_watcher_notice_done", { p_id: n.id, p_sent: sent === "ok" });
  return sent === "ok" ? "stopped" : "notice_retry";
}

async function tick() {
  const configured = { google_maps: MAPS_KEY.length > 0, telegram: BOT_TOKEN.length > 0 };
  if (!configured.google_maps || !configured.telegram) {
    // Names only, never values: helps spot a secret saved under a different name.
    const similar = Object.keys(Deno.env.toObject()).filter((k) => /google|maps|route|telegram|bot/i.test(k));
    return json({ skipped: "not configured", configured, similar_secret_names: similar });
  }
  const { data, error } = await db.rpc("kifaa_watcher_due");
  if (error) return json({ error: "could not load due tasks" }, 500);
  const results: Record<string, number> = {};
  const approved = await runWebApproved();
  if (approved) results.suggestion_run = approved;
  const due = (data?.due ?? []) as Row[];
  const toEstimate = (data?.estimate ?? []) as any[];
  const notices = (data?.notices ?? []) as Notice[];
  for (const n of notices) {
    const outcome = await notify(n).catch(() => "error");
    results[outcome] = (results[outcome] ?? 0) + 1;
  }
  for (const e of toEstimate) {
    const outcome = await estimate(e);
    results[outcome] = (results[outcome] ?? 0) + 1;
  }
  for (const row of due) {
    let outcome: string;
    try {
      outcome = await check(row);
    } catch (e) {
      console.error("kifaa-watcher check failed", e instanceof Error ? e.name : "error");
      outcome = "error";
    }
    results[outcome] = (results[outcome] ?? 0) + 1;
  }
  return json({ checked: due.length, estimated: toEstimate.length, notices: notices.length, results });
}

async function checkMaps() {
  if (!MAPS_KEY) return json({ maps: "no key" }, 400);
  try {
    const r = await computeRoute("The Dubai Mall, Dubai", "Dubai International Airport Terminal 3", "en");
    return json({ maps: "ok", duration_min: mins(r.durationS), usual_min: mins(r.staticS), km: Math.round(r.meters / 1000) });
  } catch (e) {
    return json({ maps: "error", detail: String(e).slice(0, 300) }, 502);
  }
}

async function setupTelegram() {
  if (!BOT_TOKEN) return json({ error: "TELEGRAM_BOT_TOKEN is not set" }, 400);
  const me = await telegram("getMe", {});
  await db.rpc("kifaa_set_setting", { p_key: "telegram_bot_username", p_value: me.username });
  await telegram("setWebhook", {
    url: SELF_URL,
    secret_token: await secret("kifaa_telegram_webhook_secret"),
    allowed_updates: ["message", "callback_query"],
    drop_pending_updates: true,
  });
  await telegram("setMyCommands", {
    commands: [
      { command: "start", description: "Link this chat to KIFAA travel alerts" },
      { command: "stop", description: "Stop travel alerts in this chat" },
    ],
  });
  return json({ bot_username: me.username, webhook: "set" });
}

async function telegramUpdate(update: any) {
  if (update?.callback_query) return await telegramCallback(update.callback_query);
  const msg = update?.message;
  if (!msg?.chat || msg.chat.type !== "private" || typeof msg.text !== "string") return json({ ok: true });
  const chatId = Number(msg.chat.id);
  const text = msg.text.trim();
  const ar = String(msg.from?.language_code ?? "").startsWith("ar");

  if (text.startsWith("/start")) {
    const code = text.split(/\s+/)[1] ?? "";
    if (!code) {
      await send(chatId, ar
        ? "لربط هذه المحادثة، افتح صفحة KIFAA واضغط «ربط تيليجرام»."
        : "To link this chat, open the KIFAA page and tap \"Link Telegram\".");
      return json({ ok: true });
    }
    const { data } = await db.rpc("kifaa_complete_telegram_link", { p_code: code, p_chat_id: chatId });
    const linked = data?.outcome === "linked";
    const useAr = data?.language ? data.language === "ar" : ar;
    await send(chatId, linked
      ? (useAr ? "تم الربط. سأرسل لك هنا تنبيهات الطريق للمواعيد التي تطلب من كفاءة متابعتها، وأقترح عليك نقل اجتماع إذا تعارض معها، ولا أغيّر شيئًا قبل موافقتك. أرسل /stop لإيقافها."
               : "Linked. I'll send travel alerts here for the events you ask KIFAA to track, and suggest moving a meeting if it gets in the way. I never change anything until you approve. Send /stop to turn them off.")
      : (useAr ? "هذا الرمز غير صالح أو منتهي. اطلب رابطًا جديدًا من صفحة KIFAA."
               : "That link is invalid or has expired. Get a new one from the KIFAA page."));
    return json({ ok: true });
  }
  if (text.startsWith("/stop")) {
    await db.rpc("kifaa_unlink_telegram_chat", { p_chat_id: chatId });
    await send(chatId, ar ? "توقفت تنبيهات الطريق. يمكنك الربط مجددًا من صفحة KIFAA."
                          : "Travel alerts are off. You can link again from the KIFAA page.");
    return json({ ok: true });
  }
  await send(chatId, ar ? "هذه المحادثة لتنبيهات الطريق فقط. تحدّث مع KIFAA في التطبيق."
                        : "This chat only sends travel alerts. Talk to KIFAA in the app.");
  return json({ ok: true });
}

Deno.serve(async (req) => {
  if (req.method !== "POST") return json({ error: "method not allowed" }, 405);
  const length = Number(req.headers.get("content-length") ?? "0");
  if (length > 65536) return json({ error: "too large" }, 413);

  const cron = req.headers.get("x-kifaa-cron");
  const tg = req.headers.get("x-telegram-bot-api-secret-token");
  try {
    if (cron) {
      if (!same(cron, await secret("kifaa_watcher_secret"))) return json({ error: "unauthorized" }, 401);
      const body = await req.json().catch(() => ({}));
      if (body?.action === "setup_telegram") return await setupTelegram();
      if (body?.action === "check_maps") return await checkMaps();
      if (body?.action === "tick") return await tick();
      return json({ error: "unknown action" }, 400);
    }
    if (tg) {
      if (!same(tg, await secret("kifaa_telegram_webhook_secret"))) return json({ error: "unauthorized" }, 401);
      return await telegramUpdate(await req.json().catch(() => ({})));
    }
  } catch (e) {
    console.error("kifaa-watcher failed", String(e).slice(0, 300));
    return json({ error: "internal" }, 500);
  }
  return json({ error: "unauthorized" }, 401);
});
