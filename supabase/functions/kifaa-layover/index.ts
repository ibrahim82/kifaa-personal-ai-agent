// KIFAA layover alerts. Separate from kifaa-watcher on purpose: appointment alerts don't depend on this.
//
// One caller: pg_cron (public.kifaa_layover_tick) with x-kifaa-cron, the same secret kifaa-watcher uses.
// Edge function secrets, already set for kifaa-watcher: GOOGLE_MAPS_API_KEY, TELEGRAM_BOT_TOKEN.
// JWT verification is off: the cron secret is checked instead.
// Google receives a public landmark, the airport and a time. Never a name, flight or live location.

import "jsr:@supabase/functions-js/edge-runtime.d.ts";
import { createClient } from "npm:@supabase/supabase-js@2";
import { ADDRESS, AIRPORT, decide, liveQuery, message, type Trip } from "./decide.ts";

const db = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, {
  auth: { persistSession: false, autoRefreshToken: false },
});
const MAPS_KEY = Deno.env.get("GOOGLE_MAPS_API_KEY") ?? Deno.env.get("Google Maps Route") ?? "";
const BOT_TOKEN = Deno.env.get("TELEGRAM_BOT_TOKEN") ?? "";
const json = (body: unknown, status = 200) => Response.json(body, { status });

let cronSecret = "";
async function authorised(given: string | null): Promise<boolean> {
  if (!given) return false;
  if (!cronSecret) {
    const { data, error } = await db.rpc("kifaa_internal_secret", { p_name: "kifaa_watcher_secret" });
    if (error || typeof data !== "string" || data.length < 32) throw new Error("secret unavailable");
    cronSecret = data;
  }
  if (given.length !== cronSecret.length) return false;
  let d = 0;
  for (let i = 0; i < given.length; i++) d |= given.charCodeAt(i) ^ cronSecret.charCodeAt(i);
  return d === 0;
}

async function driveMinutes(from: string, at: number): Promise<number> {
  const body: Record<string, unknown> = {
    origin: { address: ADDRESS[from] }, destination: { address: AIRPORT },
    travelMode: "DRIVE", routingPreference: "TRAFFIC_AWARE_OPTIMAL", units: "METRIC",
  };
  // Google predicts traffic for a future time; without one it uses traffic now.
  if (at - Date.now() > 5 * 60_000) body.departureTime = new Date(at).toISOString();
  const res = await fetch("https://routes.googleapis.com/directions/v2:computeRoutes", {
    method: "POST", signal: AbortSignal.timeout(10000), body: JSON.stringify(body),
    headers: { "Content-Type": "application/json", "X-Goog-Api-Key": MAPS_KEY, "X-Goog-FieldMask": "routes.duration" },
  });
  if (!res.ok) throw new Error(`routes ${res.status}`);
  const s = parseInt(String((await res.json())?.routes?.[0]?.duration ?? ""), 10);
  if (!Number.isFinite(s)) throw new Error("no route");
  return s / 60;
}

async function deliver(chatId: number, text: string): Promise<"ok" | "gone" | "retry"> {
  try {
    const res = await fetch(`https://api.telegram.org/bot${BOT_TOKEN}/sendMessage`, {
      method: "POST", signal: AbortSignal.timeout(10000), headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ chat_id: chatId, text, link_preview_options: { is_disabled: true } }),
    });
    const body = await res.json().catch(() => ({}));
    if (res.ok && body.ok) return "ok";
    if (res.status === 403 || /chat not found|user is deactivated|bot was blocked|chat was deleted/i.test(String(body.description ?? ""))) {
      await db.rpc("kifaa_watcher_telegram_gone", { p_chat_id: chatId });
      return "gone";
    }
  } catch { /* network trouble: retry */ }
  return "retry";
}

type Row = Trip & { id: string; version: number; chat_id: number; language: string };
async function check(row: Row): Promise<string> {
  const now = Date.now();
  let live: number | null | undefined = null;
  const q = liveQuery(now, row);
  if (q) {
    try { live = await driveMinutes(q.from, q.at); }
    catch (e) { live = undefined; console.error("kifaa-layover maps", e instanceof Error ? e.message.slice(0, 40) : "error"); }
  }
  const d = decide(now, row, live);
  let sent = false;
  if (d.kind) {
    const how = await deliver(row.chat_id, message(d, row.language));
    if (how !== "ok") {
      // Nothing recorded as told, so the same message is tried again next minute (up to 5 times).
      await db.rpc("kifaa_layover_send_failed", { p_id: row.id, p_gone: how === "gone" });
      return how;
    }
    sent = true;
  }
  const { error } = await db.rpc("kifaa_layover_record", {
    p_id: row.id, p_version: row.version, p_kind: d.kind, p_sent: sent, p_done: d.done,
    p_leave_by: d.leaveBy === null ? null : new Date(d.leaveBy).toISOString(),
    p_stops: d.stops, p_traffic_min: d.trafficMin, p_next_check_at: new Date(d.nextCheck).toISOString(),
  });
  if (error) { console.error("kifaa-layover record failed"); return "error"; }
  return d.kind ?? "quiet";
}

Deno.serve(async (req) => {
  if (req.method !== "POST") return json({ error: "method not allowed" }, 405);
  try {
    if (!(await authorised(req.headers.get("x-kifaa-cron")))) return json({ error: "unauthorized" }, 401);
    if (!MAPS_KEY || !BOT_TOKEN) return json({ skipped: "not configured", google_maps: !!MAPS_KEY, telegram: !!BOT_TOKEN });
    const { data, error } = await db.rpc("kifaa_layover_claim");
    if (error) return json({ error: "could not load trips" }, 500);
    const results: Record<string, number> = {};
    for (const row of (data ?? []) as Row[]) {
      const r = await check(row).catch(() => "error");
      results[r] = (results[r] ?? 0) + 1;
    }
    return json({ results });
  } catch {
    console.error("kifaa-layover failed");
    return json({ error: "internal" }, 500);
  }
});
