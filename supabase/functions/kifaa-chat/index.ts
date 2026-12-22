// KIFAA chat (KIFAA multi-user project): lets a signed-in user of the approval page talk to the
// KIFAA agent on Claude Managed Agents.
//
// The caller sends their Supabase sign-in token; this function checks it, then acts only on that
// user's own conversation. The Anthropic API key (edge function secret ANTHROPIC_API_KEY, saved by
// the owner) never leaves this function. Each conversation gets its own KIFAA agent token, stored
// only in a per-conversation Anthropic vault; ending the conversation deletes the vault and revokes
// the token. Each conversation is capped at $3 by a Managed Agents session budget ($1 for guest
// accounts, setting guest_chat_budget_cents), and all guest chats together have a daily cap.
//
// Actions (POST JSON): status | start | send {conversation_id, text} | poll {conversation_id} | end {conversation_id}
//   | new: end the open conversation and start a fresh one, but only if today's limit allows a new one
//     (otherwise nothing is ended)
//   | delete_history: end any open conversation, then permanently delete all of the caller's conversations at
//     Anthropic (sessions and vaults). Ids wait in chat_purge_queue until Anthropic confirms; leftovers are retried.
// JWT verification is off at the gateway; the token is checked here with auth.getUser.

import "jsr:@supabase/functions-js/edge-runtime.d.ts";
import { createClient } from "npm:@supabase/supabase-js@2";
import Anthropic from "npm:@anthropic-ai/sdk@1.19.0";

const SUPABASE_URL = Deno.env.get("SUPABASE_URL")!;
const db = createClient(SUPABASE_URL, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, {
  auth: { persistSession: false, autoRefreshToken: false },
});
// The key is normally saved as ANTHROPIC_API_KEY; any secret whose name mentions Anthropic or Claude
// and whose value looks like an Anthropic API key is also accepted, so a different name still works.
function findKey(): string {
  const exact = Deno.env.get("ANTHROPIC_API_KEY")?.trim();
  if (exact) return exact;
  for (const [name, value] of Object.entries(Deno.env.toObject())) {
    if (/anthropic|claude/i.test(name) && /^sk-ant-/.test(value.trim())) return value.trim();
  }
  return "";
}
const API_KEY = findKey();
const anthropic = API_KEY ? new Anthropic({ apiKey: API_KEY }) : null;
const KIFAA_MCP_URL = `${SUPABASE_URL}/functions/v1/kifaa-mcp`;
const BUDGET_CENTS = "300";
const MAX_TEXT = 4000;
const MAX_EVENTS = 3000;

const ALLOWED_ORIGINS = new Set([
  "https://ibrahim82.github.io",
  "http://localhost:8765",
  "http://127.0.0.1:8765",
]);

function cors(req: Request): Record<string, string> {
  const origin = req.headers.get("origin") ?? "";
  return {
    "Access-Control-Allow-Origin": ALLOWED_ORIGINS.has(origin) ? origin : "https://ibrahim82.github.io",
    "Access-Control-Allow-Headers": "authorization, content-type, apikey, x-client-info",
    "Access-Control-Allow-Methods": "POST, OPTIONS",
    "Vary": "Origin",
  };
}

function json(req: Request, status: number, body: unknown): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: { ...cors(req), "content-type": "application/json", "cache-control": "no-store" },
  });
}

const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
const TAG = /^\[channel:[^\]\n]{0,200}\]\s*/;

// Optional voice details from the page, checked here so nothing the browser sends can reach the tag unvalidated.
//   input: "voice" when the message was dictated; stt_confidence 0..1 when the user sent it without editing.
//   output: "speech" when the page reads KIFAA's replies aloud.
//   format: "plain" when the user turned on plain language (short sentences, one question at a time).
//   scam_guard: "on" is added in the send action when the user turned on scam protection in Settings.
//   channel: "gaze" when the page's gaze mode is on (dwell or switch); input is then "button" (an answer choice or
//   quick phrase) or "keyboard" (the on-screen keyboard), and lang is "ar" or "en".
function channelTag(body: any): string {
  if (body?.channel !== "gaze") return "text";
  let tag = "gaze";
  if (body?.input === "button" || body?.input === "keyboard") tag += ` | input: ${body.input}`;
  if (body?.lang === "ar" || body?.lang === "en") tag += ` | lang: ${body.lang}`;
  return tag;
}
function voiceTag(body: any): string {
  let tag = "";
  if (body?.input === "voice") {
    tag += " | input: voice";
    const c = Number(body?.stt_confidence);
    if (Number.isFinite(c) && c >= 0 && c <= 1) tag += ` | stt_confidence: ${c.toFixed(2)}`;
  }
  if (body?.output === "speech") tag += " | output: speech";
  if (body?.format === "plain") tag += " | format: plain";
  return tag;
}

type Conv = {
  conversation_id: string;
  status: string;
  anthropic_session_id: string | null;
  created_at: string;
  timezone: string;
  has_access: boolean;
};

async function rpc<T>(fn: string, args: Record<string, unknown>): Promise<T> {
  const { data, error } = await db.rpc(fn, args);
  if (error) throw new Error(`${fn}: ${error.message}`);
  return data as T;
}

function sentAt(timezone: string): string {
  const fmt = (tz: string) =>
    new Intl.DateTimeFormat("en-GB", {
      timeZone: tz, weekday: "long", day: "numeric", month: "long", year: "numeric",
      hour: "2-digit", minute: "2-digit", hourCycle: "h23",
    }).format(new Date());
  try {
    return `${fmt(timezone)} (${timezone})`;
  } catch {
    return `${fmt("Asia/Dubai")} (Asia/Dubai)`;
  }
}

function textOf(content: unknown): string {
  if (!Array.isArray(content)) return "";
  return content.filter((b: any) => b?.type === "text" && typeof b.text === "string").map((b: any) => b.text).join("");
}

async function startConversation(userId: string) {
  const begin = await rpc<any>("kifaa_chat_begin", { p_user: userId });
  if (begin?.outcome === "open_exists") return { conversation_id: begin.conversation_id, resumed: true };
  if (begin?.outcome === "no_access") return { error: "no_access" };
  if (begin?.outcome === "daily_limit") return { error: "daily_limit", limit: begin.limit };
  if (begin?.outcome === "guest_busy") return { error: "guest_busy" };
  if (begin?.outcome !== "created") throw new Error("unexpected begin result");

  const convId: string = begin.conversation_id;
  const agent = begin.agent ?? {};
  // Guest chats get the smaller budget the database hands back (setting guest_chat_budget_cents).
  const budgetCents = begin.guest && Number(begin.budget_cents) > 0 ? String(Math.floor(Number(begin.budget_cents))) : BUDGET_CENTS;
  let vaultId: string | null = null;
  try {
    const vault = await anthropic!.beta.vaults.create({ display_name: `KIFAA chat ${convId.slice(0, 8)}` });
    vaultId = vault.id;
    await anthropic!.beta.vaults.credentials.create(vault.id, {
      display_name: "KIFAA gateway token",
      auth: { type: "static_bearer", mcp_server_url: KIFAA_MCP_URL, token: begin.agent_token },
    } as any);
    const session = await anthropic!.beta.sessions.create({
      agent: { type: "agent", id: agent.agent_id, version: agent.version },
      environment_id: agent.environment_id,
      vault_ids: [vault.id],
      title: `KIFAA chat ${convId.slice(0, 8)}`,
      budget: { type: "limit", max_list_cost: { amount: budgetCents, currency: "USD" } },
    } as any);
    await rpc("kifaa_chat_bind", { p_conversation: convId, p_anthropic_session_id: session.id, p_vault_id: vault.id });
    return { conversation_id: convId, resumed: false };
  } catch (err) {
    if (vaultId) await anthropic!.beta.vaults.delete(vaultId).catch(() => {});
    await rpc("kifaa_chat_fail", { p_conversation: convId, p_error: String((err as Error)?.message ?? err) }).catch(() => {});
    throw err;
  }
}

type PurgeItem = { id: number; session: string | null; vault: string | null };
// Delete queued sessions and vaults at Anthropic. "Already gone" counts as done.
async function purge(items: PurgeItem[]): Promise<{ done: number; failed: number }> {
  const done: number[] = [], failed: number[] = [];
  let lastErr = "";
  const gone = (e: any) => e?.status === 404;
  for (const it of items) {
    try {
      if (it.session) await anthropic!.beta.sessions.delete(it.session).catch((e: any) => { if (!gone(e)) throw e; });
      if (it.vault) await anthropic!.beta.vaults.delete(it.vault).catch((e: any) => { if (!gone(e)) throw e; });
      done.push(it.id);
    } catch (e: any) {
      failed.push(it.id);
      lastErr = `http_${e?.status ?? "error"}`;
    }
  }
  if (done.length || failed.length) {
    await rpc("kifaa_chat_purge_done", { p_done: done, p_failed: failed, p_error: lastErr || null }).catch(() => {});
  }
  return { done: done.length, failed: failed.length };
}
// Retry a few leftovers in the background (only ids are involved, never content).
function purgeLeftovers() {
  if (!anthropic) return;
  const job = rpc<PurgeItem[]>("kifaa_chat_purge_take", { p_n: 3 }).then((items) => (items?.length ? purge(items) : null)).catch(() => {});
  (globalThis as any).EdgeRuntime?.waitUntil?.(job);
}

async function poll(conv: Conv) {
  const sid = conv.anthropic_session_id!;
  const messages: { role: string; text: string; at: string | null }[] = [];
  let lastUser = -1, lastIdle = -1, i = 0;
  let stop: any = null;
  const errors: string[] = [];
  for await (const ev of anthropic!.beta.sessions.events.list(sid, { limit: 1000 } as any) as AsyncIterable<any>) {
    if (++i > MAX_EVENTS) break;
    const at = ev.processed_at ?? ev.created_at ?? null;
    switch (ev.type) {
      case "user.message": {
        lastUser = i;
        const text = textOf(ev.content).replace(TAG, "");
        if (text) messages.push({ role: "user", text, at });
        break;
      }
      case "agent.message": {
        const text = textOf(ev.content);
        if (text) messages.push({ role: "kifaa", text, at });
        break;
      }
      case "agent.mcp_tool_use":
        if (typeof ev.name === "string") messages.push({ role: "tool", text: ev.name, at });
        break;
      case "session.status_idle":
        lastIdle = i;
        stop = ev.stop_reason ?? null;
        break;
      case "session.error":
        errors.push(String(ev.error?.message ?? ev.error?.type ?? "error"));
        break;
    }
  }

  // Tool calls are set to run without pausing. If one ever waits for approval, nobody reviews
  // calls here, so refuse it rather than leave the conversation stuck.
  if (stop?.type === "requires_action" && lastIdle > lastUser && Array.isArray(stop.event_ids)) {
    await anthropic!.beta.sessions.events.send(sid, {
      events: stop.event_ids.map((id: string) => ({ type: "user.tool_confirmation", tool_use_id: id, result: "deny" })),
    } as any).catch(() => {});
  }

  const session: any = await anthropic!.beta.sessions.retrieve(sid);
  const running = session.status === "running" || session.status === "rescheduling";
  const cost = session.usage?.list_cost;
  return {
    conversation_id: conv.conversation_id,
    status: conv.status,
    messages,
    busy: conv.status === "active" && (running || lastUser > lastIdle),
    stop: lastIdle > lastUser ? stop?.type ?? null : null,
    errors: errors.slice(-3),
    cost_usd: cost ? Number(cost.amount) / 100 : null,
    budget_usd: Number(BUDGET_CENTS) / 100,
  };
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response(null, { status: 204, headers: cors(req) });
  // Health check: says only whether an Anthropic key is configured. No user data.
  if (req.method === "GET") return json(req, 200, { configured: !!anthropic });
  if (req.method !== "POST") return json(req, 405, { error: "method_not_allowed" });

  const jwt = (req.headers.get("authorization") ?? "").replace(/^Bearer\s+/i, "");
  if (!jwt) return json(req, 401, { error: "not_signed_in" });
  const { data: auth, error: authErr } = await db.auth.getUser(jwt);
  const userId = auth?.user?.id;
  if (authErr || !userId) return json(req, 401, { error: "not_signed_in" });

  let body: any;
  try {
    body = await req.json();
  } catch {
    return json(req, 400, { error: "bad_request" });
  }
  const action = body?.action;
  const convArg = body?.conversation_id;
  if (convArg !== undefined && (typeof convArg !== "string" || !UUID.test(convArg))) {
    return json(req, 400, { error: "bad_request" });
  }

  try {
    if (action === "status") {
      purgeLeftovers();
      const conv = await rpc<Conv | null>("kifaa_chat_get", { p_user: userId, p_conversation: null });
      const { data: access } = await db.from("kifaa_chat_access").select("user_id").eq("user_id", userId).maybeSingle();
      return json(req, 200, {
        configured: !!anthropic,
        has_access: !!access,
        open_conversation: conv ? { conversation_id: conv.conversation_id, status: conv.status, created_at: conv.created_at } : null,
      });
    }

    if (!anthropic) return json(req, 503, { error: "not_configured" });

    if (action === "start") {
      const result = await startConversation(userId);
      return json(req, "error" in result ? 403 : 200, result);
    }

    if (action === "new") {
      const { data: acc } = await db.from("kifaa_chat_access").select("daily_limit").eq("user_id", userId).maybeSingle();
      if (!acc) return json(req, 403, { error: "no_access" });
      const since = new Date(Date.now() - 24 * 3600 * 1000).toISOString();
      const { count } = await db.from("chat_conversations").select("id", { count: "exact", head: true })
        .eq("user_id", userId).gt("created_at", since);
      if ((count ?? 0) >= acc.daily_limit) return json(req, 403, { error: "daily_limit", limit: acc.daily_limit });
      const open = await rpc<Conv | null>("kifaa_chat_get", { p_user: userId, p_conversation: null });
      if (open && (open.status === "active" || open.status === "starting")) {
        const res = await rpc<any>("kifaa_chat_end", { p_user: userId, p_conversation: open.conversation_id });
        if (res?.vault_id) await anthropic.beta.vaults.delete(res.vault_id).catch(() => {});
      }
      const result = await startConversation(userId);
      return json(req, "error" in result ? 403 : 200, result);
    }

    if (action === "delete_history") {
      const res = await rpc<{ conversations: number; items: PurgeItem[] }>("kifaa_chat_forget", { p_user: userId });
      const out = await purge(res?.items ?? []);
      return json(req, 200, { conversations: res?.conversations ?? 0, deleted: out.done, pending: out.failed });
    }

    if (!convArg) return json(req, 400, { error: "bad_request" });
    const conv = await rpc<Conv | null>("kifaa_chat_get", { p_user: userId, p_conversation: convArg });
    if (!conv) return json(req, 404, { error: "not_found" });

    if (action === "send") {
      const text = typeof body.text === "string" ? body.text.trim() : "";
      if (!text || text.length > MAX_TEXT) return json(req, 400, { error: "bad_text", max: MAX_TEXT });
      if (conv.status !== "active" || !conv.anthropic_session_id) return json(req, 409, { error: "conversation_closed" });
      // Scam protection is read from the user's saved setting here, not from the page, so every client gets it.
      const { data: safety } = await db.from("safety_prefs").select("scam_guard").eq("user_id", userId).maybeSingle();
      const guard = safety?.scam_guard ? " | scam_guard: on" : "";
      try {
        await anthropic.beta.sessions.events.send(conv.anthropic_session_id, {
          events: [{ type: "user.message", content: [{ type: "text", text: `[channel: ${channelTag(body)} | sent_at: ${sentAt(conv.timezone)}${voiceTag(body)}${guard}] ${text}` }] }],
        } as any);
      } catch (err: any) {
        if (err?.status === 400) return json(req, 409, { error: "cannot_send", detail: "budget_or_waiting" });
        throw err;
      }
      await rpc("kifaa_chat_touch", { p_user: userId, p_conversation: conv.conversation_id,
        p_channel: body?.channel === "gaze" ? "gaze" : "text",
        p_input: ["voice", "button", "keyboard"].includes(body?.input) ? body.input : null });
      return json(req, 200, { ok: true });
    }

    if (action === "poll") {
      if (!conv.anthropic_session_id) return json(req, 200, { conversation_id: conv.conversation_id, status: conv.status, messages: [], busy: false });
      const result = await poll(conv);
      // Guest chats run on the smaller guest budget, so show that one.
      const { data: guestRow } = await db.from("kifaa_guest_accounts").select("user_id").eq("user_id", userId).maybeSingle();
      if (guestRow) {
        const { data: setting } = await db.from("kifaa_settings").select("value").eq("key", "guest_chat_budget_cents").maybeSingle();
        const cents = Number(setting?.value);
        result.budget_usd = (cents > 0 ? Math.floor(cents) : 100) / 100;
      }
      // Pilot metrics: keep the conversation's running cost (never lowers it).
      if (typeof result.cost_usd === "number") {
        await rpc("kifaa_chat_cost", { p_user: userId, p_conversation: conv.conversation_id, p_cost: result.cost_usd }).catch(() => {});
      }
      return json(req, 200, result);
    }

    if (action === "end") {
      const res = await rpc<any>("kifaa_chat_end", { p_user: userId, p_conversation: conv.conversation_id });
      if (res?.vault_id) await anthropic.beta.vaults.delete(res.vault_id).catch(() => {});
      return json(req, 200, { ended: true });
    }

    return json(req, 400, { error: "unknown_action" });
  } catch (err: any) {
    console.error("kifaa-chat", action, err?.status ?? "", String(err?.message ?? err).slice(0, 300));
    const authFail = err?.status === 401 || err?.status === 403;
    return json(req, 502, { error: authFail ? "anthropic_auth" : "upstream_error" });
  }
});
