// Google Calendar helpers shared by kifaa-calendar (connect/disconnect) and kifaa-mcp (read and approved changes).
// The OAuth client ID and secret are Supabase secrets the owner saves; refresh tokens live in Supabase Vault.
// Nothing here logs tokens, event titles, times or places.

export const GOOGLE_CLIENT_ID = Deno.env.get("GOOGLE_OAUTH_CLIENT_ID") ?? "";
export const GOOGLE_CLIENT_SECRET = Deno.env.get("GOOGLE_OAUTH_CLIENT_SECRET") ?? "";
export const CAL_SCOPE = "https://www.googleapis.com/auth/calendar.events";
export const calendarConfigured = () => !!(GOOGLE_CLIENT_ID && GOOGLE_CLIENT_SECRET);

export type CalKind = "not_configured" | "not_connected" | "needs_reconnect" | "denied" | "not_found" | "down" | "invalid";
export class CalError extends Error {
  constructor(public kind: CalKind, msg: string) { super(msg); }
}

export async function accessToken(refreshToken: string): Promise<string> {
  if (!calendarConfigured()) throw new CalError("not_configured", "Google Calendar isn't set up for KIFAA yet.");
  let res: Response;
  try {
    res = await fetch("https://oauth2.googleapis.com/token", {
      method: "POST",
      headers: { "content-type": "application/x-www-form-urlencoded" },
      body: new URLSearchParams({
        grant_type: "refresh_token", refresh_token: refreshToken,
        client_id: GOOGLE_CLIENT_ID, client_secret: GOOGLE_CLIENT_SECRET,
      }),
      signal: AbortSignal.timeout(8000),
    });
  } catch { throw new CalError("down", "Google sign-in isn't answering right now."); }
  const out = await res.json().catch(() => ({}));
  if (res.ok && typeof out.access_token === "string") return out.access_token;
  if (out.error === "invalid_grant") {
    throw new CalError("needs_reconnect", "Google Calendar access has expired or was removed. Reconnect it in Settings.");
  }
  console.error("google token status", res.status, out.error ?? "");
  throw new CalError("down", "Google sign-in failed.");
}

export async function gcal(token: string, method: string, path: string, body?: unknown): Promise<any> {
  let res: Response;
  try {
    res = await fetch("https://www.googleapis.com/calendar/v3" + path, {
      method,
      headers: { authorization: "Bearer " + token, ...(body ? { "content-type": "application/json" } : {}) },
      body: body ? JSON.stringify(body) : undefined,
      signal: AbortSignal.timeout(10000),
    });
  } catch { throw new CalError("down", "Google Calendar isn't answering right now."); }
  if (res.status === 204) return null;
  if (res.status === 404 || res.status === 410) throw new CalError("not_found", "That event no longer exists in Google Calendar.");
  if (res.status === 401) throw new CalError("needs_reconnect", "Google Calendar access has expired. Reconnect it in Settings.");
  if (res.status === 403) {
    // Google's reason codes carry no user data; log them so the cause is visible.
    const out = await res.json().catch(() => ({}));
    const reasons = [
      ...(out?.error?.errors ?? []).map((x: any) => x?.reason),
      ...(out?.error?.details ?? []).map((x: any) => x?.reason),
      out?.error?.status,
    ].filter((x) => typeof x === "string" && /^[A-Za-z_]{1,60}$/.test(x));
    console.error("gcal 403", reasons.join(","));
    if (reasons.some((r) => /accessNotConfigured|SERVICE_DISABLED/.test(r))) {
      throw new CalError("denied", "The Google Calendar API isn't turned on in KIFAA's Google Cloud project, so Google refuses every calendar request. Reconnecting won't help: the KIFAA owner must enable the Google Calendar API in Google Cloud Console (APIs & Services → Library), wait a few minutes, then try again.");
    }
    if (reasons.some((r) => /insufficientPermissions|ACCESS_TOKEN_SCOPE_INSUFFICIENT/.test(r))) {
      throw new CalError("needs_reconnect", "KIFAA wasn't given permission to change calendar events. Reconnect Google Calendar in Settings and keep the calendar permission ticked.");
    }
    if (reasons.some((r) => /rateLimitExceeded|userRateLimitExceeded|quotaExceeded|RATE_LIMIT_EXCEEDED/.test(r))) {
      throw new CalError("down", "Google Calendar is limiting requests right now. Try again in a few minutes.");
    }
    throw new CalError("denied", "Google refused the calendar request (" + (reasons[0] ?? "no reason given") + "). Reconnecting probably won't help; the KIFAA owner should check the Google Cloud setup.");
  }
  if (res.status === 400) throw new CalError("invalid", "Google rejected the event details.");
  if (!res.ok) { console.error("gcal status", res.status); throw new CalError("down", "Google Calendar returned an error."); }
  return await res.json();
}

export async function revoke(token: string) {
  try {
    await fetch("https://oauth2.googleapis.com/revoke", {
      method: "POST", headers: { "content-type": "application/x-www-form-urlencoded" },
      body: new URLSearchParams({ token }), signal: AbortSignal.timeout(6000),
    });
  } catch { /* best effort: the local copy is deleted either way */ }
}
