// KIFAA compare for the approval page (KIFAA multi-user project).
//
// The page sends the signed-in user's Supabase session JWT; this function checks it with auth.getUser and
// works only on that user's data, through the kifaa_cmp_* functions (service_role only). The browser never
// sees the Google key. Ranking and recording use the same code and database functions as the agent's tools,
// so a choice made on the page shapes KIFAA's suggestions in chat and the other way round.
//
// Google Places content is shown live and never stored; only place ids are kept (Google's terms allow that).
// Lookups count toward the shared daily cap (kifaa_places_take), and only accounts on the chat allowlist
// may search, so a stranger who signs up cannot use up the cap.

import "jsr:@supabase/functions-js/edge-runtime.d.ts";
import { createClient } from "npm:@supabase/supabase-js@2";
import {
  type Category, type Context, cuisineFromQuery, cuisineFromType, isSensitive, links, PRICE_LEVEL_NAMES, PRICE_LEVELS, rank,
} from "./rank.ts";

const SUPABASE_URL = Deno.env.get("SUPABASE_URL");
const SERVICE_ROLE_KEY = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
if (!SUPABASE_URL || !SERVICE_ROLE_KEY) throw new Error("KIFAA compare configuration is incomplete");
const db = createClient(SUPABASE_URL, SERVICE_ROLE_KEY, { auth: { persistSession: false, autoRefreshToken: false } });
const MAPS_KEY = Deno.env.get("GOOGLE_MAPS_API_KEY") ?? Deno.env.get("Google Maps Route") ?? "";

const ALLOWED_ORIGINS = new Set(["https://ibrahim82.github.io", "http://localhost:8765", "http://127.0.0.1:8765"]);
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

class Fail extends Error { constructor(public status: number, public code: string, msg: string) { super(msg); } }

// ------------------------------------------------------------------ input checks
const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
const REF = /^(google_places|amazon_ae|noon_ae|talabat_ae|booking):[A-Za-z0-9_-]{3,255}$/;
const YMD = /^\d{4}-\d{2}-\d{2}$/;
const CUISINE = /^[a-z_]{2,30}$/;
const bad = (msg: string) => new Fail(400, "invalid", msg);
const str = (v: unknown, min: number, max: number, name: string) => {
  if (typeof v !== "string" || v.trim().length < min || v.length > max) throw bad(`${name} must be ${min}-${max} characters`);
  return v.trim();
};
const optStr = (v: unknown, max: number, name: string) => (v === undefined || v === null || v === "" ? undefined : str(v, 1, max, name));
const oneOf = <T extends string>(v: unknown, list: readonly T[], name: string): T => {
  if (typeof v !== "string" || !list.includes(v as T)) throw bad(`bad ${name}`);
  return v as T;
};
const optNum = (v: unknown, lo: number, hi: number, int: boolean, name: string) => {
  if (v === undefined || v === null || v === "") return undefined;
  const n = Number(v);
  if (!Number.isFinite(n) || n < lo || n > hi || (int && !Number.isInteger(n))) throw bad(`bad ${name}`);
  return n;
};
const refs = (v: unknown, min: number, max: number) => {
  if (!Array.isArray(v) || v.length < min || v.length > max || !v.every((r) => typeof r === "string" && REF.test(r))) {
    throw bad(`pick ${min}-${max} options`);
  }
  return [...new Set(v as string[])];
};
const ymd = (v: unknown, name: string) => {
  if (v === undefined || v === null || v === "") return undefined;
  if (typeof v !== "string" || !YMD.test(v) || Number.isNaN(Date.parse(v))) throw bad(`bad ${name}`);
  return v;
};

// ------------------------------------------------------------------ database
async function rpc<T>(fn: string, params: Record<string, unknown>): Promise<T> {
  const { data, error } = await db.rpc(fn, params);
  if (error) {
    if (error.code === "P0002") throw new Fail(404, "not_found", "That comparison no longer exists.");
    if (error.code === "54000") throw new Fail(409, "limit", error.message);
    if (error.code === "22023" || error.code === "23514") throw bad("That option reference isn't valid.");
    console.error("kifaa-compare db error", error.code);
    throw new Fail(500, "internal", "Something went wrong. Try again.");
  }
  return data as T;
}

// ------------------------------------------------------------------ Google Places (New)
const PLACE_FIELDS = ["id", "displayName", "rating", "userRatingCount", "priceLevel", "primaryType",
  "formattedAddress", "googleMapsUri", "currentOpeningHours.openNow", "businessStatus"];
const DETAIL_FIELDS = [...PLACE_FIELDS, "currentOpeningHours.weekdayDescriptions", "nationalPhoneNumber",
  "websiteUri", "delivery", "takeout", "dineIn", "reservable", "servesVegetarianFood", "outdoorSeating"];
type Place = Record<string, any>;

async function placesTake(n: number) {
  const { data, error } = await db.rpc("kifaa_places_take", { p_n: n });
  if (error) throw new Fail(503, "unavailable", "Place search is unavailable right now.");
  if (!data) throw new Fail(429, "limit", "KIFAA's daily limit for place lookups is used up. It resets at midnight Dubai time.");
}
async function placesFetch(url: string, init: RequestInit, fields: string[]): Promise<any> {
  if (!MAPS_KEY) throw new Fail(503, "unavailable", "Place search isn't set up.");
  let res: Response;
  try {
    res = await fetch(url, { ...init, signal: AbortSignal.timeout(8000),
      headers: { ...(init.headers ?? {}), "X-Goog-Api-Key": MAPS_KEY, "X-Goog-FieldMask": fields.join(",") } });
  } catch { throw new Fail(503, "unavailable", "Google place search didn't answer. Try again in a minute."); }
  if (res.status === 404) return null;
  if (!res.ok) { console.error("places status", res.status); throw new Fail(503, "unavailable", "Google place search is unavailable right now."); }
  return await res.json();
}
function shapePlace(p: Place, category: Category, position: number, queryCuisine: string | null) {
  const lvl = p.priceLevel ? PRICE_LEVELS[p.priceLevel] ?? 0 : 0;
  return {
    ref: "google_places:" + p.id, name: p.displayName?.text ?? "Unnamed place",
    rating: typeof p.rating === "number" ? p.rating : null, ratingCount: p.userRatingCount ?? 0,
    priceLevel: p.priceLevel ? lvl : null, price: p.priceLevel && lvl === 0 ? "Free" : lvl ? "$".repeat(lvl) : null,
    cuisine: category === "restaurant" ? cuisineFromType(p.primaryType) ?? queryCuisine : null,
    openNow: p.currentOpeningHours?.openNow ?? null, closedPermanently: p.businessStatus === "CLOSED_PERMANENTLY",
    address: p.formattedAddress ?? null, mapsUrl: p.googleMapsUri ?? null, position,
  };
}

async function details(list: string[], category: Category) {
  const placeRefs = list.filter((r) => r.startsWith("google_places:"));
  if (placeRefs.length) await placesTake(placeRefs.length);
  return await Promise.all(list.map(async (ref) => {
    if (!ref.startsWith("google_places:")) return { ref, available: false, note: "No live data for this source yet." };
    const p = await placesFetch(`https://places.googleapis.com/v1/places/${encodeURIComponent(ref.slice(14))}`,
      { method: "GET" }, DETAIL_FIELDS);
    if (!p) return { ref, available: false, note: "This place is no longer listed on Google Maps." };
    const s = shapePlace(p, category, 0, null);
    return {
      ref, available: !s.closedPermanently, name: s.name, rating: s.rating, reviews: s.ratingCount, price: s.price,
      cuisine: s.cuisine, open_now: s.openNow, address: s.address, maps_url: s.mapsUrl,
      hours: p.currentOpeningHours?.weekdayDescriptions ?? null, phone: p.nationalPhoneNumber ?? null,
      website: p.websiteUri ?? null,
      ...(category === "restaurant" ? {
        delivery: p.delivery ?? null, takeout: p.takeout ?? null, dine_in: p.dineIn ?? null,
        reservable: p.reservable ?? null, vegetarian_options: p.servesVegetarianFood ?? null,
        outdoor_seating: p.outdoorSeating ?? null, delivery_link: links.talabat(),
      } : {}),
      ...(category === "hotel" ? { booking_link: links.booking(s.name, undefined) } : {}),
      ...(s.closedPermanently ? { note: "Google Maps lists this place as permanently closed." } : {}),
    };
  }));
}

// ------------------------------------------------------------------ actions
async function search(user: string, b: any) {
  const category = oneOf(b.category, ["restaurant", "hotel", "product"] as const, "category");
  const query = str(b.query, 2, 200, "Search");
  const near = optStr(b.near, 120, "Area");
  const open_now = b.open_now === true ? true : undefined;
  const min_rating = optNum(b.min_rating, 1, 5, false, "rating");
  const max_price_level = optNum(b.max_price_level, 1, 4, true, "price level");
  const checkin = ymd(b.checkin, "check-in"), checkout = ymd(b.checkout, "check-out");
  const guests = optNum(b.guests, 1, 12, true, "guests");
  const language = b.language === "ar" ? "ar" : "en";
  const sensitive = isSensitive(query);
  const filters: Record<string, unknown> = {};
  for (const [k, v] of Object.entries({ near, open_now, min_rating, max_price_level, checkin, checkout, guests })) {
    if (v !== undefined) filters[k] = v;
  }

  if (category === "product") {
    if (!sensitive) await rpc("kifaa_cmp_log_search", { p_user: user, p_session: null, p_category: "product",
      p_query: query, p_filters: filters, p_refs: [], p_source: "page_search_listings" });
    return { category, query, prices_available: false, recorded: !sensitive,
      sources: [{ source: "Amazon.ae", url: links.amazon(query) }, { source: "Noon", url: links.noon(query) }] };
  }

  const ctx = await rpc<Context>("kifaa_cmp_context", { p_user: user });
  const queryCuisine = category === "restaurant" ? cuisineFromQuery(query) : null;
  const body: Record<string, unknown> = {
    textQuery: near ? `${query} near ${near}` : query, pageSize: 8, regionCode: "AE", languageCode: language,
    includedType: category === "hotel" ? "lodging" : "restaurant",
  };
  if (open_now) body.openNow = true;
  if (min_rating) body.minRating = Math.round(min_rating * 2) / 2;
  if (max_price_level && category === "restaurant") body.priceLevels = PRICE_LEVEL_NAMES.slice(1, max_price_level + 1);
  await placesTake(1);
  const res = await placesFetch("https://places.googleapis.com/v1/places:searchText",
    { method: "POST", headers: { "Content-Type": "application/json" }, body: JSON.stringify(body) },
    PLACE_FIELDS.map((f) => "places." + f));
  const shaped = (res?.places ?? []).map((p: Place, i: number) => shapePlace(p, category, i, queryCuisine))
    .filter((p: { closedPermanently: boolean }) => !p.closedPermanently);
  const useCtx: Context = sensitive ? { personalization: false, events: 0, venues: ctx.venues, cuisines: {} } : ctx;
  const { ranked, hidden } = rank(shaped, useCtx);
  const results = ranked.map((r) => ({
    ref: r.ref, name: r.name, rating: r.rating, reviews: r.ratingCount, price: r.price, cuisine: r.cuisine,
    open_now: r.openNow, address: r.address, maps_url: r.mapsUrl,
    ...(category === "restaurant" ? { delivery_link: links.talabat() } : {}),
    ...(category === "hotel" ? { booking_link: links.booking(r.name, near, checkin, checkout, guests) } : {}),
    reason: r.reason, why: r.why,
  }));
  if (!sensitive) {
    await rpc("kifaa_cmp_log_search", { p_user: user, p_session: null, p_category: category, p_query: query,
      p_filters: filters, p_refs: results.map((r) => r.ref), p_source: "page_search_listings" });
  }
  return { category, query, results, hidden_not_for_me: hidden, recorded: !sensitive,
           personalized: !sensitive && ctx.personalization && ctx.events > 0 };
}

async function compare(user: string, b: any) {
  const category = oneOf(b.category, ["restaurant", "hotel"] as const, "category");
  const list = refs(b.refs, 2, 4);
  if (list.length < 2) throw bad("Pick at least two different options.");
  const items = await details(list, category);
  for (const it of items as { ref: string; cuisine?: string | null }[]) {
    await rpc("kifaa_cmp_record_event", { p_user: user, p_session: null, p_category: category, p_ref: it.ref,
      p_kind: "compare", p_cuisine: it.cuisine && CUISINE.test(it.cuisine) ? it.cuisine : null, p_source: "page_compare" });
  }
  return { category, items };
}

async function feedback(user: string, b: any) {
  const category = oneOf(b.category, ["restaurant", "hotel", "product"] as const, "category");
  const [ref] = refs([b.ref], 1, 1);
  const kind = oneOf(b.kind, ["click", "save", "unsave", "outcome", "not_for_me"] as const, "kind");
  const reason = b.reason === undefined || b.reason === null ? null
    : oneOf(b.reason, ["price", "brand", "too_far", "cuisine", "quality", "other"] as const, "reason");
  const cuisine = typeof b.cuisine === "string" && CUISINE.test(b.cuisine) ? b.cuisine : null;
  return await rpc("kifaa_cmp_record_event", { p_user: user, p_session: null, p_category: category, p_ref: ref,
    p_kind: kind, p_reason: reason, p_cuisine: cuisine, p_source: "page_listing_feedback" });
}

async function open(user: string, b: any) {
  if (typeof b.comparison_id !== "string" || !UUID.test(b.comparison_id)) throw bad("bad comparison id");
  const c = await rpc<{ comparison_id: string; category: Category; title: string | null; refs: string[]; created_at: string }>(
    "kifaa_cmp_get", { p_user: user, p_id: b.comparison_id });
  if (c.category === "product") return { ...c, items: [] };
  return { comparison_id: c.comparison_id, category: c.category, title: c.title, created_at: c.created_at,
           items: await details(c.refs, c.category) };
}

async function status(user: string, allowed: boolean) {
  const day = new Intl.DateTimeFormat("en-CA", { timeZone: "Asia/Dubai" }).format(new Date());
  const [{ data: cap }, { data: used }] = await Promise.all([
    db.from("kifaa_settings").select("value").eq("key", "places_daily_cap").maybeSingle(),
    db.from("places_usage").select("requests").eq("day", day).maybeSingle(),
  ]);
  const limit = Number(cap?.value ?? 100);
  return { has_access: allowed, lookups_left: Math.max(0, limit - Number(used?.requests ?? 0)), lookups_per_day: limit,
           maps_configured: !!MAPS_KEY };
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response(null, { status: 204, headers: cors(req) });
  if (req.method !== "POST") return json(req, 405, { error: "method_not_allowed" });
  if (Number(req.headers.get("content-length") ?? "0") > 16384) return json(req, 413, { error: "too_large" });

  const jwt = (req.headers.get("authorization") ?? "").replace(/^Bearer\s+/i, "");
  if (!jwt) return json(req, 401, { error: "not_signed_in" });
  const { data: auth, error: authErr } = await db.auth.getUser(jwt);
  const user = auth?.user?.id;
  if (authErr || !user) return json(req, 401, { error: "not_signed_in" });

  let b: any;
  try { b = await req.json(); } catch { return json(req, 400, { error: "bad_request" }); }
  if (!b || typeof b !== "object") return json(req, 400, { error: "bad_request" });

  try {
    const [{ data: access }, { data: guest }] = await Promise.all([
      db.from("kifaa_chat_access").select("user_id").eq("user_id", user).maybeSingle(),
      db.from("kifaa_guest_accounts").select("user_id").eq("user_id", user).maybeSingle(),
    ]);
    // Guest accounts ("Try the real agent") chat with the agent but don't spend the shared lookups on page search.
    const allowed = !!access && !guest;
    if (b.action === "status") return json(req, 200, await status(user, allowed));
    // Saved comparisons and feedback are the user's own data; Google lookups need the allowlist.
    switch (b.action) {
      case "list": return json(req, 200, { comparisons: await rpc("kifaa_cmp_list", { p_user: user }) });
      case "delete": {
        if (typeof b.comparison_id !== "string" || !UUID.test(b.comparison_id)) throw bad("bad comparison id");
        return json(req, 200, await rpc("kifaa_cmp_delete", { p_user: user, p_session: null, p_id: b.comparison_id,
          p_source: "page_delete_comparison" }));
      }
      case "save": {
        const category = oneOf(b.category, ["restaurant", "hotel", "product"] as const, "category");
        const title = optStr(b.title, 120, "Title");
        return json(req, 200, await rpc("kifaa_cmp_save", { p_user: user, p_session: null, p_category: category,
          p_refs: refs(b.refs, 2, 4), p_title: title ?? null, p_source: "page_save_comparison" }));
      }
      case "feedback": return json(req, 200, await feedback(user, b));
    }
    if (!allowed) return json(req, 403, { error: "no_access", message: "Search on the page is limited to invited accounts for now." });
    switch (b.action) {
      case "search": return json(req, 200, await search(user, b));
      case "compare": return json(req, 200, await compare(user, b));
      case "open": return json(req, 200, await open(user, b));
    }
    return json(req, 400, { error: "bad_request" });
  } catch (e) {
    if (e instanceof Fail) return json(req, e.status, { error: e.code, message: e.message });
    console.error("kifaa-compare failure");
    return json(req, 500, { error: "internal", message: "Something went wrong. Try again." });
  }
});
