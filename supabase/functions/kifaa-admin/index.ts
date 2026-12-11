// KIFAA admin (KIFAA multi-user project): pilot invites for the owner.
//
// The page sends the signed-in user's Supabase session JWT; this function checks it with auth.getUser
// and refuses anyone who isn't in kifaa_admins. It never sends email: it returns an invite link that the
// admin passes on privately. The link is the approval page with a random code (?invite=...), valid 7 days
// and usable once. Fetching the page (for example a chat app's link preview) does nothing; the person taps
// Continue, the page sends "claim", and only then is a fresh Supabase sign-in link made and opened.
//
// Actions (POST JSON):
//   invite {email}   create the account if needed, add it to the pilot (3 chats a day), return an invite link
//   link {user_id}   a new invite link for a pilot participant or the judge account (cancels older unused ones)
//   claim {code}     no sign-in needed: exchange a valid code for a one-time Supabase sign-in link
// JWT verification is off at the gateway; the token is checked here.

import "jsr:@supabase/functions-js/edge-runtime.d.ts";
import { createClient } from "npm:@supabase/supabase-js@2";

const db = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, {
  auth: { persistSession: false, autoRefreshToken: false },
});
const PAGE_URL = "https://ibrahim82.github.io/kifaa-approvals/";
const ALLOWED_ORIGINS = new Set(["https://ibrahim82.github.io", "http://localhost:8765", "http://127.0.0.1:8765"]);
const EMAIL = /^[^\s@<>()",;:]{1,64}@[A-Za-z0-9.-]{1,190}\.[A-Za-z]{2,24}$/;
const CODE = /^[0-9a-f]{32}$/;
const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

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
    status, headers: { ...cors(req), "Content-Type": "application/json", "Cache-Control": "no-store" },
  });
}

async function signInLink(email: string, fresh: boolean): Promise<{ link: string; user: string; created: boolean }> {
  if (fresh) {
    const { data, error } = await db.auth.admin.generateLink({ type: "invite", email, options: { redirectTo: PAGE_URL } });
    if (!error && data?.properties?.action_link && data.user?.id) {
      return { link: data.properties.action_link, user: data.user.id, created: true };
    }
    const msg = `${error?.message ?? ""} ${(error as any)?.code ?? ""}`;
    if (!/already|exists|registered/i.test(msg)) throw new Error("invite_failed");
  }
  const { data, error } = await db.auth.admin.generateLink({ type: "magiclink", email, options: { redirectTo: PAGE_URL } });
  if (error || !data?.properties?.action_link || !data.user?.id) throw new Error("link_failed");
  return { link: data.properties.action_link, user: data.user.id, created: false };
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response(null, { status: 204, headers: cors(req) });
  if (req.method !== "POST") return json(req, 405, { error: "method_not_allowed" });
  if (Number(req.headers.get("content-length") ?? "0") > 4096) return json(req, 413, { error: "too_large" });
  let b: any;
  try { b = JSON.parse((await req.text()).slice(0, 4096)); } catch { return json(req, 400, { error: "bad_request" }); }

  // Invited person, not signed in yet: the code is the only credential.
  if (b?.action === "claim") {
    const code = typeof b.code === "string" ? b.code.trim().toLowerCase() : "";
    if (!CODE.test(code)) return json(req, 404, { error: "invite_invalid" });
    try {
      const { data: user, error } = await db.rpc("kifaa_invite_code_claim", { p_code: code });
      if (error) throw new Error("claim_failed");
      if (!user) return json(req, 404, { error: "invite_invalid" });
      const { data: u, error: uErr } = await db.auth.admin.getUserById(user as string);
      if (uErr || !u?.user?.email) throw new Error("claim_failed");
      const r = await signInLink(u.user.email, true);
      return json(req, 200, { link: r.link });
    } catch (e) {
      console.error("kifaa-admin", "claim", e instanceof Error ? e.message : "error");
      return json(req, 502, { error: "server_error" });
    }
  }

  const jwt = (req.headers.get("authorization") ?? "").replace(/^Bearer\s+/i, "");
  if (!jwt) return json(req, 401, { error: "not_signed_in" });
  const { data: auth, error: authErr } = await db.auth.getUser(jwt);
  const admin = auth?.user?.id;
  if (authErr || !admin) return json(req, 401, { error: "not_signed_in" });
  const { data: isAdmin, error: adminErr } = await db.rpc("kifaa_is_admin", { p_user: admin });
  if (adminErr) return json(req, 500, { error: "server_error" });
  if (isAdmin !== true) return json(req, 403, { error: "not_admin" });

  const inviteLink = async (user: string) => {
    const { data: code, error } = await db.rpc("kifaa_invite_code_create", { p_admin: admin, p_user: user });
    if (error || typeof code !== "string") throw new Error("link_failed");
    return `${PAGE_URL}?invite=${code}`;
  };

  try {
    if (b?.action === "invite") {
      const email = typeof b.email === "string" ? b.email.trim().toLowerCase() : "";
      if (!EMAIL.test(email)) return json(req, 400, { error: "bad_email" });
      const r = await signInLink(email, true);
      const { data: added, error } = await db.rpc("kifaa_pilot_add", { p_admin: admin, p_user: r.user });
      if (error) throw new Error("add_failed");
      // The account now exists; its Supabase link is not handed out. The invite code is.
      return json(req, 200, { link: await inviteLink(r.user), new_account: r.created, again: !!added?.again, expires_days: 7 });
    }
    if (b?.action === "link") {
      if (typeof b.user_id !== "string" || !UUID.test(b.user_id)) return json(req, 400, { error: "bad_user" });
      const { data: part } = await db.rpc("kifaa_pilot_is_participant", { p_user: b.user_id });
      const { data: demo } = await db.rpc("kifaa_is_demo", { p_user: b.user_id });
      if (part !== true && demo !== true) return json(req, 404, { error: "not_participant" });
      return json(req, 200, { link: await inviteLink(b.user_id), expires_days: 7 });
    }
    return json(req, 400, { error: "unknown_action" });
  } catch (e) {
    const code = e instanceof Error ? e.message : "server_error";
    console.error("kifaa-admin", b?.action, code);
    return json(req, 502, { error: ["invite_failed", "link_failed", "add_failed"].includes(code) ? code : "server_error" });
  }
});
