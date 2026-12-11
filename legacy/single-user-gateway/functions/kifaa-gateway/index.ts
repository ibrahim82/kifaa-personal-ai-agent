// KIFAA Trust Gateway: the only door from the KIFAA agent runtime to the database.
//
// Request:  POST { "tool": "<name>", "args": { ... } }
//           Authorization: Bearer <agent session token from public.start_agent_session>
// Response: { "ok": true, "result": ... } or { "ok": false, "error": { "code", "message" } }
//
// The function connects as a login role that belongs to kifaa_gateway, which can do nothing except call
// the gateway.* functions. Those functions work out the user from the token, so this code never handles
// a user id, and a bug here cannot reach another user's rows without that user's token.
//
// Deploy with JWT verification off (the agent token is not a Supabase JWT):
//   supabase functions deploy kifaa-gateway --no-verify-jwt
// Secret: KIFAA_GATEWAY_DB_URL, the pooler connection string for the kifaa_gateway login role.

import postgres from "npm:postgres@3.4.5";

const dbUrl = Deno.env.get("KIFAA_GATEWAY_DB_URL");
if (!dbUrl) throw new Error("KIFAA_GATEWAY_DB_URL is not set");

// prepare: false is required by the transaction pooler.
const sql = postgres(dbUrl, { prepare: false, max: 5, idle_timeout: 20 });

type PgType =
  | "text" | "integer" | "boolean" | "uuid" | "timestamptz" | "jsonb"
  | "public.item_status" | "public.memory_category" | "public.protected_action";

type ToolSpec = {
  fn: string;
  // [name the agent sends, Postgres parameter name, type, required]
  args: Array<[string, string, PgType, boolean]>;
};

// The whitelist. Function and parameter names below are the only identifiers ever placed in SQL text;
// every value is sent as a bound parameter.
const TOOLS: Record<string, ToolSpec> = {
  get_user_context: { fn: "get_user_context", args: [] },
  get_recent_summaries: { fn: "get_recent_summaries", args: [["limit", "p_limit", "integer", false]] },
  list_goals: { fn: "list_goals", args: [["include_closed", "p_include_closed", "boolean", false]] },
  list_tasks: {
    fn: "list_tasks",
    args: [
      ["from", "p_from", "timestamptz", false],
      ["to", "p_to", "timestamptz", false],
      ["include_closed", "p_include_closed", "boolean", false],
    ],
  },
  upsert_goal: {
    fn: "upsert_goal",
    args: [
      ["title", "p_title", "text", true],
      ["user_wording", "p_user_wording", "text", true],
      ["description", "p_description", "text", false],
      ["status", "p_status", "public.item_status", false],
      ["goal_id", "p_goal_id", "uuid", false],
    ],
  },
  upsert_task: {
    fn: "upsert_task",
    args: [
      ["title", "p_title", "text", true],
      ["due_at", "p_due_at", "timestamptz", false],
      ["location", "p_location", "text", false],
      ["notes", "p_notes", "text", false],
      ["goal_id", "p_goal_id", "uuid", false],
      ["status", "p_status", "public.item_status", false],
      ["task_id", "p_task_id", "uuid", false],
    ],
  },
  save_session_summary: {
    fn: "save_session_summary",
    args: [
      ["summary", "p_summary", "text", true],
      ["open_items", "p_open_items", "text", false],
    ],
  },
  propose_memory: {
    fn: "propose_memory",
    args: [
      ["category", "p_category", "public.memory_category", true],
      ["content", "p_content", "text", true],
    ],
  },
  create_consent_request: {
    fn: "create_consent_request",
    args: [
      ["action_type", "p_action_type", "public.protected_action", true],
      ["params", "p_params", "jsonb", true],
      ["summary", "p_summary", "text", true],
      ["trust_assessment", "p_trust_assessment", "jsonb", true],
      ["cost_text", "p_cost_text", "text", false],
      ["deadline", "p_deadline", "timestamptz", false],
      ["risk_notes", "p_risk_notes", "text", false],
      ["ttl_minutes", "p_ttl_minutes", "integer", false],
    ],
  },
  get_consent_status: { fn: "get_consent_status", args: [["consent_id", "p_consent_id", "uuid", true]] },
  // For the Action Execution Agent only. In this deployment it can only record a simulation.
  execute_simulated_action: {
    fn: "execute_simulated_action",
    args: [
      ["decision_id", "p_decision_id", "uuid", true],
      ["params", "p_params", "jsonb", true],
    ],
  },
};

const TOKEN_RE = /^[0-9a-f]{64}$/;

function reply(status: number, body: unknown): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: { "content-type": "application/json", "cache-control": "no-store" },
  });
}

function fail(status: number, code: string, message: string): Response {
  return reply(status, { ok: false, error: { code, message } });
}

// Map database errors to safe messages. Raised messages from gateway functions are written for the
// agent; anything else is reported generically so internals do not leak.
function fromDbError(e: unknown): Response {
  const err = e as { code?: string; message?: string };
  const msg = err.message ?? "request failed";
  switch (err.code) {
    case "28000": return fail(401, "unauthorized", "Invalid or expired agent session.");
    case "P0002": return fail(404, "not_found", msg);
    case "42501": return fail(403, "forbidden", msg);
    case "54000": return fail(429, "limit", msg);
    case "22023": case "23514": case "22P02": case "22007": case "22008":
      return fail(400, "invalid", msg);
    case "23503": return fail(400, "invalid", "A referenced item does not exist for this user.");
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

  let body: { tool?: unknown; args?: unknown };
  try {
    body = await req.json();
  } catch {
    return fail(400, "invalid", "Body must be JSON.");
  }

  const tool = typeof body.tool === "string" ? body.tool : "";
  const spec = Object.hasOwn(TOOLS, tool) ? TOOLS[tool] : undefined;
  if (!spec) return fail(400, "unknown_tool", "Unknown tool.");

  const args = (body.args ?? {}) as Record<string, unknown>;
  if (typeof args !== "object" || Array.isArray(args)) return fail(400, "invalid", "args must be an object.");

  const known = new Set(spec.args.map(([name]) => name));
  for (const key of Object.keys(args)) {
    if (!known.has(key)) return fail(400, "invalid", `Unknown argument: ${key}`);
  }

  const params: unknown[] = [token];
  const named: string[] = ["p_token => $1::text"];
  for (const [name, pgName, type, required] of spec.args) {
    const value = args[name];
    if (value === undefined || value === null) {
      if (required) return fail(400, "invalid", `Missing argument: ${name}`);
      continue; // let the database default apply
    }
    if (type === "jsonb") {
      if (typeof value !== "object" || Array.isArray(value)) {
        return fail(400, "invalid", `${name} must be a JSON object.`);
      }
      params.push(JSON.stringify(value));
    } else if (type === "integer" || type === "boolean") {
      params.push(String(value));
    } else {
      if (typeof value !== "string") return fail(400, "invalid", `${name} must be a string.`);
      params.push(value);
    }
    named.push(`${pgName} => $${params.length}::${type}`);
  }

  try {
    const rows = await sql.unsafe(`select gateway.${spec.fn}(${named.join(", ")}) as result`, params as string[]);
    return reply(200, { ok: true, result: rows[0]?.result ?? null });
  } catch (e) {
    return fromDbError(e);
  }
});
