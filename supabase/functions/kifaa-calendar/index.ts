// KIFAA Google Calendar connection (KIFAA multi-user project).
//
// POST (signed-in page user, Supabase session JWT):
//   {action:"status"}     -> {configured, connected, status?, connected_at?}
//   {action:"connect"}    -> {url}: Google's consent page (PKCE + one-time state, 10 minutes)
//   {action:"disconnect"} -> revokes the token at Google and deletes it (Vault secret included)
// GET .../kifaa-calendar/callback?code&state : Google sends the user here; the code is exchanged, the refresh
//   token goes to Vault, and the browser is sent back to the page's Settings.
//
// JWT verification is off: POST checks the user JWT itself, and the callback is authenticated by the one-time
// state, which is stored hashed and tied to the user who started the connection.

import "jsr:@supabase/functions-js/edge-runtime.d.ts";
import { createClient } from "npm:@supabase/supabase-js@2";
import { CAL_SCOPE, calendarConfigured, GOOGLE_CLIENT_ID, GOOGLE_CLIENT_SECRET, revoke } from "./google.ts";

const SUPABASE_URL = Deno.env.get("SUPABASE_URL")!;
const db = createClient(SUPABASE_URL, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, {
  auth: { persistSession: false, autoRefreshToken: false },
});
const REDIRECT_URI = SUPABASE_URL.replace(/\/$/, "") + "/functions/v1/kifaa-calendar/callback";

const ALLOWED_ORIGINS = new Set(["https://ibrahim82.github.io", "http://localhost:8765", "http://127.0.0.1:8765"]);
const PAGE_PATHS: Record<string, string> = {
  "https://ibrahim82.github.io": "https://ibrahim82.github.io/kifaa-approvals/",
  "http://localhost:8765": "http://localhost:8765/",
  "http://127.0.0.1:8765": "http://127.0.0.1:8765/",
};
const DEFAULT_PAGE = PAGE_PATHS["https://ibrahim82.github.io"];

function cors(req: Request): Record<string, string> {
  const origin = req.headers.get("origin") ?? "";
  return {
    "Access-Control-Allow-Origin": ALLOWED_ORIGINS.has(origin) ? origin : "https://ibrahim82.github.io",
    "Access-Control-Allow-Headers": "authorization, content-type, apikey, x-client-info",
    "Access-Control-Allow-Methods": "POST, OPTIONS",
    "Vary": "Origin",
  };
}
const json = (req: Request, status: number, body: unknown) => new Response(JSON.stringify(body), {
  status, headers: { ...cors(req), "content-type": "application/json", "cache-control": "no-store" },
});

const b64url = (bytes: Uint8Array) => btoa(String.fromCharCode(...bytes)).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
const randomString = (n: number) => b64url(crypto.getRandomValues(new Uint8Array(n)));
async function sha256(s: string): Promise<Uint8Array> {
  return new Uint8Array(await crypto.subtle.digest("SHA-256", new TextEncoder().encode(s)));
}
const hex = (b: Uint8Array) => [...b].map((x) => x.toString(16).padStart(2, "0")).join("");

async function rpc(fn: string, args: Record<string, unknown>) {
  const { data, error } = await db.rpc(fn, args);
  if (error) { console.error("kifaa-calendar db", fn, error.code); throw new Error("db"); }
  return data;
}

function back(returnUrl: string, result: "connected" | "error" | "denied") {
  const u = new URL(returnUrl);
  u.searchParams.set("calendar", result);
  u.hash = "settings";
  return new Response(null, { status: 302, headers: { location: u.toString(), "cache-control": "no-store" } });
}

async function callback(url: URL): Promise<Response> {
  const state = url.searchParams.get("state") ?? "";
  if (!/^[A-Za-z0-9_-]{40,64}$/.test(state)) return back(DEFAULT_PAGE, "error");
  const st = await rpc("kifaa_cal_state_take", { p_state_hash: hex(await sha256(state)) }).catch(() => null);
  if (!st) return back(DEFAULT_PAGE, "error");
  const returnUrl = String(st.return_url);
  if (url.searchParams.get("error")) return back(returnUrl, "denied");
  const code = url.searchParams.get("code") ?? "";
  if (!code || code.length > 512) return back(returnUrl, "error");

  let out: any = {};
  try {
    const res = await fetch("https://oauth2.googleapis.com/token", {
      method: "POST",
      headers: { "content-type": "application/x-www-form-urlencoded" },
      body: new URLSearchParams({
        grant_type: "authorization_code", code, redirect_uri: REDIRECT_URI,
        client_id: GOOGLE_CLIENT_ID, client_secret: GOOGLE_CLIENT_SECRET, code_verifier: String(st.code_verifier),
      }),
      signal: AbortSignal.timeout(8000),
    });
    out = await res.json().catch(() => ({}));
    if (!res.ok) { console.error("google code exchange", res.status, out.error ?? ""); return back(returnUrl, "error"); }
  } catch { return back(returnUrl, "error"); }

  const granted = String(out.scope ?? "").split(" ");
  if (!granted.includes(CAL_SCOPE)) {
    // The user unticked calendar access on Google's screen.
    if (out.access_token) await revoke(out.access_token);
    return back(returnUrl, "denied");
  }
  if (!out.refresh_token) { console.error("google gave no refresh token"); return back(returnUrl, "error"); }
  try {
    await rpc("kifaa_cal_store", { p_user: st.user_id, p_refresh_token: out.refresh_token, p_scope: CAL_SCOPE });
  } catch { return back(returnUrl, "error"); }
  return back(returnUrl, "connected");
}

Deno.serve(async (req) => {
  const url = new URL(req.url);
  if (req.method === "GET" && url.pathname.endsWith("/callback")) {
    try { return await callback(url); } catch { return back(DEFAULT_PAGE, "error"); }
  }
  if (req.method === "OPTIONS") return new Response(null, { status: 204, headers: cors(req) });
  if (req.method !== "POST") return json(req, 405, { error: "method_not_allowed" });
  if (Number(req.headers.get("content-length") ?? "0") > 4096) return json(req, 413, { error: "too_large" });

  const jwt = (req.headers.get("authorization") ?? "").replace(/^Bearer\s+/i, "");
  if (!jwt) return json(req, 401, { error: "not_signed_in" });
  const { data: auth, error: authErr } = await db.auth.getUser(jwt);
  const user = auth?.user?.id;
  if (authErr || !user) return json(req, 401, { error: "not_signed_in" });

  let b: any;
  try { b = await req.json(); } catch { return json(req, 400, { error: "bad_request" }); }

  try {
    switch (b?.action) {
      case "status": {
        const { data: c } = await db.from("calendar_connections").select("status, connected_at, last_used_at")
          .eq("user_id", user).maybeSingle();
        return json(req, 200, { configured: calendarConfigured(), connected: !!c, ...(c ?? {}) });
      }
      case "connect": {
        if (!calendarConfigured()) return json(req, 503, { error: "not_configured" });
        const origin = req.headers.get("origin") ?? "";
        const returnUrl = PAGE_PATHS[origin] ?? DEFAULT_PAGE;
        const state = randomString(32);
        const verifier = randomString(48);
        await rpc("kifaa_cal_state_create", { p_user: user, p_state_hash: hex(await sha256(state)),
          p_verifier: verifier, p_return_url: returnUrl });
        const auth = new URL("https://accounts.google.com/o/oauth2/v2/auth");
        auth.search = new URLSearchParams({
          client_id: GOOGLE_CLIENT_ID, redirect_uri: REDIRECT_URI, response_type: "code", scope: CAL_SCOPE,
          access_type: "offline", prompt: "consent", include_granted_scopes: "false", state,
          code_challenge: b64url(await sha256(verifier)), code_challenge_method: "S256",
        }).toString();
        return json(req, 200, { url: auth.toString() });
      }
      case "disconnect": {
        const rt = await rpc("kifaa_cal_token", { p_user: user });
        if (rt) {
          // Revoking the refresh token removes KIFAA from the user's Google account permissions too.
          await revoke(rt);
        }
        return json(req, 200, await rpc("kifaa_cal_disconnect", { p_user: user }));
      }
      default:
        return json(req, 400, { error: "bad_request" });
    }
  } catch {
    return json(req, 500, { error: "internal" });
  }
});

