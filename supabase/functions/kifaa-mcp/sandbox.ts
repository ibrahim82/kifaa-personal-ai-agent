// The sample calendar of a guest account ("Try the real agent").
// It answers the same Google Calendar paths and JSON that calendar.ts already uses, but every call goes to
// the database function gw_sandbox_call, so a guest's agent never reaches Google. Writes need the running
// execution of an approved consent request (exec), exactly as a real change does.

import { CalError } from "./google.ts";

export type CalCall = (method: string, path: string, body?: unknown, exec?: string) => Promise<any>;

const BASE = "/calendars/primary/events";

// "/calendars/primary/events/abc?fields=..." -> { id: "abc", query }; "/calendars/primary/events?timeMin=..." -> { id: null, query }
export function parseSandboxPath(path: string): { id: string | null; query: URLSearchParams } {
  const [p, q = ""] = path.split("?", 2);
  if (p === BASE) return { id: null, query: new URLSearchParams(q) };
  if (p.startsWith(BASE + "/")) {
    const id = decodeURIComponent(p.slice(BASE.length + 1));
    if (id && !id.includes("/")) return { id, query: new URLSearchParams(q) };
  }
  throw new CalError("invalid", "The sample calendar doesn't support that request.");
}

export function sandboxCall(db: any, token: string): CalCall {
  return async (method, path, body, exec) => {
    const { id, query } = parseSandboxPath(path);
    if (method === "GET" && !id && !(query.get("timeMin") && query.get("timeMax"))) {
      throw new CalError("invalid", "A time range is needed.");
    }
    const { data, error } = await db.rpc("gw_sandbox_call", {
      p_token: token, p_method: method, p_event_id: id,
      p_from: query.get("timeMin"), p_to: query.get("timeMax"),
      p_body: body ?? null, p_exec: exec ?? null,
    });
    if (error) throw new CalError("down", "The sample calendar isn't answering right now.");
    return sandboxResult(data);
  };
}

// Map the database answer to what gcal() would return or throw.
export function sandboxResult(data: any): any {
  if (data && typeof data.error === "number") {
    if (data.error === 404) throw new CalError("not_found", "That event no longer exists in the sample calendar.");
    if (data.error === 403) throw new CalError("denied", "The sample calendar refused this change: " + String(data.reason ?? "not allowed"));
    throw new CalError("invalid", "The sample calendar couldn't do that" + (data.reason ? `: ${data.reason}` : "."));
  }
  if (data && data.deleted) return null;
  return data;
}
