// KIFAA Trust Gateway (KIFAA multi-user project).
//
// The agent's only door to saved data. Every call carries the agent session token the user's app
// received from public.start_agent_session. The token goes to the database unchanged; the gw_*
// functions work out the user from it. This code never reads, accepts or passes a user id.
//
// Request:  POST { "tool": "<name>", "args": { ... } }
//           Authorization: Bearer <agent session token>
// Response: { "ok": true, "result": ... }  or  { "ok": false, "error": { "code", "message" } }
//
// JWT verification is off because the agent token is not a Supabase JWT; the database checks it.

import "jsr:@supabase/functions-js/edge-runtime.d.ts";
import { createClient } from "npm:@supabase/supabase-js@2";

const SUPABASE_URL = Deno.env.get("SUPABASE_URL");
const SERVICE_ROLE_KEY = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
if (!SUPABASE_URL || !SERVICE_ROLE_KEY) throw new Error("Gateway configuration is incomplete");

const db = createClient(SUPABASE_URL, SERVICE_ROLE_KEY, {
  auth: { persistSession: false, autoRefreshToken: false },
});

type Kind = "text" | "int" | "bool" | "uuid" | "time" | "date" | "object" | "array";
// [name the agent sends, database parameter, kind, required]
type Arg = [string, string, Kind, boolean];

const TOOLS: Record<string, { fn: string; args: Arg[] }> = {
  get_user_context: { fn: "gw_get_user_context", args: [] },
  get_recent_summaries: { fn: "gw_get_recent_summaries", args: [["limit", "p_limit", "int", false]] },
  list_goals: { fn: "gw_list_goals", args: [["status", "p_status", "text", false]] },
  list_tasks: {
    fn: "gw_list_tasks",
    args: [
      ["status", "p_status", "text", false],
      ["from", "p_from", "time", false],
      ["to", "p_to", "time", false],
    ],
  },
  upsert_goal: {
    fn: "gw_upsert_goal",
    args: [
      ["title", "p_title", "text", true],
      ["user_wording", "p_user_wording", "text", true],
      ["description", "p_description", "text", false],
      ["status", "p_status", "text", false],
      ["target_date", "p_target", "date", false],
      ["goal_id", "p_goal_id", "uuid", false],
    ],
  },
  upsert_task: {
    fn: "gw_upsert_task",
    args: [
      ["title", "p_title", "text", true],
      ["goal_id", "p_goal_id", "uuid", false],
      ["status", "p_status", "text", false],
      ["priority", "p_priority", "int", false],
      ["due_at", "p_due", "time", false],
      ["location", "p_location", "text", false],
      ["task_id", "p_task_id", "uuid", false],
    ],
  },
  save_session_summary: {
    fn: "gw_save_session_summary",
    args: [
      ["summary", "p_summary", "text", true],
      ["open_items", "p_open_items", "array", false],
    ],
  },
  propose_memory: {
    fn: "gw_propose_memory",
    args: [
      ["content", "p_content", "text", true],
      ["category", "p_category", "text", true],
    ],
  },
  create_consent_request: {
    fn: "gw_create_consent_request",
    args: [
      ["action_type", "p_action_type", "text", true],
      ["parameters", "p_parameters", "object", true],
      ["summary", "p_summary", "text", true],
      ["trust_assessment", "p_trust_assessment", "object", true],
      ["risk", "p_risk", "text", false],
      ["ttl_minutes", "p_ttl_minutes", "int", false],
    ],
  },
  get_consent_status: { fn: "gw_get_consent_status", args: [["request_id", "p_request_id", "uuid", true]] },
  // For the Action Execution Agent only. It can only record a simulation.
  execute_simulated_action: {
    fn: "gw_execute_simulated_action",
    args: [
      ["decision_id", "p_decision_id", "uuid", true],
      ["parameters", "p_parameters", "object", true],
    ],
  },
};

const TOKEN_RE = /^[0-9a-f]{64}$/;
const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

function reply(status: number, body: unknown): Response {
  return Response.json(body, { status, headers: { "cache-control": "no-store" } });
}
function fail(status: number, code: string, message: string): Response {
  return reply(status, { ok: false, error: { code, message } });
}

function valid(kind: Kind, v: unknown): boolean {
  switch (kind) {
    case "text": return typeof v === "string" && v.length <= 8000;
    case "int": return Number.isInteger(v);
    case "bool": return typeof v === "boolean";
    case "uuid": return typeof v === "string" && UUID_RE.test(v);
    case "time": return typeof v === "string" && !Number.isNaN(Date.parse(v));
    case "date": return typeof v === "string" && /^\d{4}-\d{2}-\d{2}$/.test(v);
    case "object": return !!v && typeof v === "object" && !Array.isArray(v);
    case "array": return Array.isArray(v);
  }
}

// Messages raised by gw_* functions are written for the agent; anything else is reported generically.
function fromDbError(err: { code?: string; message?: string }): Response {
  const msg = err.message ?? "request failed";
  switch (err.code) {
    case "28000": return fail(401, "unauthorized", "Invalid or expired agent session.");
    case "P0002": return fail(404, "not_found", msg);
    case "42501": return fail(403, "forbidden", msg);
    case "54000": return fail(429, "limit", msg);
    case "22023": case "23514": case "22P02": case "22007": case "22008": return fail(400, "invalid", msg);
    case "23503": return fail(400, "invalid", "A referenced item does not exist for this user.");
    case "P0001":
      // Raised by triggers such as check_task_goal_owner.
      return fail(400, "invalid", msg);
    default:
      console.error("gateway error", err.code);
      return fail(500, "internal", "The gateway could not complete the request.");
  }
}

Deno.serve(async (req) => {
  if (req.method !== "POST") return fail(405, "method", "Use POST.");

  const auth = req.headers.get("authorization") ?? "";
  const token = auth.startsWith("Bearer ") ? auth.slice(7).trim() : "";
  if (!TOKEN_RE.test(token)) return fail(401, "unauthorized", "Missing or malformed agent session token.");

  const raw = await req.text();
  if (raw.length > 32768) return fail(413, "too_large", "Request too large.");
  let body: { tool?: unknown; args?: unknown };
  try {
    body = JSON.parse(raw);
  } catch {
    return fail(400, "invalid", "Body must be JSON.");
  }

  const tool = typeof body.tool === "string" ? body.tool : "";
  const spec = Object.hasOwn(TOOLS, tool) ? TOOLS[tool] : undefined;
  if (!spec) return fail(400, "unknown_tool", "Unknown tool.");

  const args = body.args ?? {};
  if (typeof args !== "object" || Array.isArray(args)) return fail(400, "invalid", "args must be an object.");
  const given = args as Record<string, unknown>;

  const known = new Set(spec.args.map(([name]) => name));
  for (const key of Object.keys(given)) {
    if (!known.has(key)) return fail(400, "invalid", `Unknown argument: ${key}`);
  }

  const params: Record<string, unknown> = { p_token: token };
  for (const [name, dbName, kind, required] of spec.args) {
    const v = given[name];
    if (v === undefined || v === null) {
      if (required) return fail(400, "invalid", `Missing argument: ${name}`);
      continue; // the database default applies
    }
    if (!valid(kind, v)) return fail(400, "invalid", `Invalid value for ${name}.`);
    params[dbName] = v;
  }

  const { data, error } = await db.rpc(spec.fn, params);
  if (error) return fromDbError(error);
  return reply(200, { ok: true, result: data });
});
