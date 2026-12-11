// Search-and-compare logic that needs no network: cuisine labels, sensitive-query check, links,
// scoring and reason lines. Pure, so it can be tested alone (rank_test.ts).

export type Category = "product" | "restaurant" | "hotel";

export type Candidate = {
  ref: string;               // "google_places:<place id>"
  name: string;
  rating: number | null;     // 0-5
  ratingCount: number;
  priceLevel: number | null; // 1-4 (Google), null when not given
  cuisine: string | null;    // KIFAA label, e.g. "lebanese"
  position: number;          // Google's own order, 0 = most relevant
};

export type Context = {
  personalization: boolean;
  events: number;
  venues: Record<string, number>;   // decayed weight per ref
  cuisines: Record<string, number>; // decayed weight per cuisine label
};

export type Ranked<T extends Candidate> = T & {
  score: number;
  reason: string;
  why: { factor: string; share: number; detail: string }[];
};

// ------------------------------------------------------------------ cuisine labels
const CUISINE_WORDS: Record<string, string> = {
  afghani: "afghani", african: "african", american: "american", arabic: "middle_eastern", asian: "asian",
  bbq: "barbecue", barbecue: "barbecue", brazilian: "brazilian", breakfast: "breakfast", brunch: "brunch",
  burger: "burger", burgers: "burger", cafe: "cafe", coffee: "cafe", chinese: "chinese", emirati: "emirati",
  filipino: "filipino", french: "french", greek: "greek", indian: "indian", indonesian: "indonesian",
  italian: "italian", japanese: "japanese", korean: "korean", lebanese: "lebanese", mediterranean: "mediterranean",
  mexican: "mexican", "middle eastern": "middle_eastern", pakistani: "pakistani", persian: "persian",
  pizza: "pizza", ramen: "ramen", seafood: "seafood", shawarma: "middle_eastern", spanish: "spanish",
  steak: "steak", sushi: "sushi", syrian: "middle_eastern", thai: "thai", turkish: "turkish", vegan: "vegan",
  vegetarian: "vegetarian", vietnamese: "vietnamese",
  "لبناني": "lebanese", "هندي": "indian", "ياباني": "japanese", "إيطالي": "italian", "صيني": "chinese",
  "تركي": "turkish", "شاورما": "middle_eastern", "بيتزا": "pizza", "سوشي": "sushi", "مأكولات بحرية": "seafood",
  "برجر": "burger", "قهوة": "cafe", "إماراتي": "emirati", "عربي": "middle_eastern",
};
const TYPE_ALIASES: Record<string, string> = {
  hamburger_restaurant: "burger", steak_house: "steak", coffee_shop: "cafe", cafe: "cafe", bakery: "bakery",
  sushi_restaurant: "sushi", pizza_restaurant: "pizza", ramen_restaurant: "ramen", barbecue_restaurant: "barbecue",
  middle_eastern_restaurant: "middle_eastern", fast_food_restaurant: "fast_food", brunch_restaurant: "brunch",
  breakfast_restaurant: "breakfast", vegan_restaurant: "vegan", vegetarian_restaurant: "vegetarian",
};

export function cuisineFromType(primaryType: string | undefined | null): string | null {
  if (!primaryType) return null;
  if (TYPE_ALIASES[primaryType]) return TYPE_ALIASES[primaryType];
  const m = /^([a-z_]{2,30})_restaurant$/.exec(primaryType);
  return m && m[1] !== "restaurant" ? m[1] : null;
}

export function cuisineFromQuery(query: string): string | null {
  const q = query.toLowerCase();
  for (const [word, label] of Object.entries(CUISINE_WORDS)) {
    if (q.includes(word)) return label;
  }
  return null;
}

// ------------------------------------------------------------------ sensitive queries (never recorded)
const SENSITIVE = [
  "pharmacy", "medicine", "medication", "prescription", "pill", "tablet for", "pregnan", "fertility", "ovulation",
  "condom", "lubricant", "sexual", "erectile", "viagra", "contracept", "std test", "hiv", "insulin", "antidepress",
  "quran", "prayer mat", "rosary", "bible", "adult toy",
  "صيدلية", "دواء", "حبوب", "حمل", "خصوبة", "واقي", "جنسي", "منع الحمل", "سجادة صلاة", "مصحف", "مسبحة",
];
export function isSensitive(query: string): boolean {
  const q = query.toLowerCase();
  return SENSITIVE.some((w) => q.includes(w));
}

// ------------------------------------------------------------------ links (untagged until affiliate accounts exist)
export const links = {
  amazon: (q: string) => "https://www.amazon.ae/s?k=" + encodeURIComponent(q),
  noon: (q: string) => "https://www.noon.com/uae-en/search/?q=" + encodeURIComponent(q),
  talabat: () => "https://www.talabat.com/uae",
  booking: (name: string, area: string | undefined, checkin?: string, checkout?: string, guests?: number) => {
    const p = new URLSearchParams({ ss: area ? `${name}, ${area}` : name });
    if (checkin) p.set("checkin", checkin);
    if (checkout) p.set("checkout", checkout);
    if (guests) p.set("group_adults", String(guests));
    return "https://www.booking.com/searchresults.html?" + p.toString();
  },
};

// ------------------------------------------------------------------ scoring
// score = 0.35 fit + 0.25 value + 0.15 quality + 0.25 personal; without personal: 0.47 / 0.33 / 0.20.
export const bayes = (rating: number | null, n: number) =>
  rating == null ? 3.8 : (n * rating + 20 * 3.8) / (n + 20);

const squash = (a: number) => 0.5 + 0.5 * (a / (1 + Math.abs(a)));
const pretty = (s: string) => s.replace(/_/g, " ").replace(/^./, (c) => c.toUpperCase());

export function rank<T extends Candidate>(items: T[], ctx: Context): { ranked: Ranked<T>[]; hidden: number } {
  const personal = ctx.personalization && ctx.events > 0;
  // A venue the user marked "not for me" (and never chose since) is hidden, not just lowered.
  const kept = items.filter((c) => (ctx.venues[c.ref] ?? 0) > -0.5);
  const n = Math.max(1, items.length);
  const ranked = kept.map((c) => {
    const fit = 1 - c.position / n;
    const value = c.priceLevel == null ? 0.5 : Math.max(0, Math.min(1, (4 - c.priceLevel) / 3));
    const quality = Math.max(0, Math.min(1, (bayes(c.rating, c.ratingCount) - 1) / 4));
    const venueW = ctx.venues[c.ref] ?? 0;
    const cuisineW = c.cuisine ? ctx.cuisines[c.cuisine] ?? 0 : 0;
    const raw = venueW + 0.5 * cuisineW;
    const pers = personal && raw !== 0 ? squash(raw) : personal ? 0.5 : 0;
    const w = personal ? [0.35, 0.25, 0.15, 0.25] : [0.47, 0.33, 0.20, 0];
    const parts = [
      { factor: "fit", v: w[0] * fit,
        detail: c.position === 0 ? "Closest match to your search" : `Match rank ${c.position + 1} for your search` },
      { factor: "value", v: w[1] * value,
        detail: c.priceLevel == null ? "Price level not given" : c.priceLevel === 0 ? "Free" : `Price level ${c.priceLevel} of 4` },
      { factor: "quality", v: w[2] * quality,
        detail: c.rating == null ? "No rating yet"
          : `Rated ${c.rating.toFixed(1)} from ${c.ratingCount.toLocaleString("en-US")} reviews` },
      { factor: "personal", v: w[3] * pers,
        detail: venueW >= 0.5 ? "You've chosen this place before"
          : venueW > 0 ? "You looked at this before"
          : cuisineW > 0 && c.cuisine ? `You often pick ${pretty(c.cuisine)}` : "No history for this one" },
    ];
    const score = parts.reduce((s, p) => s + p.v, 0);
    // Reason line: up to two facts, most telling first: your history, then the rating, then fit and price.
    const order = ["personal", "quality", "fit", "value"];
    const useful = parts.filter((p) => p.v > 0.01 && !/not given|No rating|No history/.test(p.detail))
                        .filter((p) => p.factor !== "quality" || c.ratingCount >= 20)
                        .sort((a, b) => order.indexOf(a.factor) - order.indexOf(b.factor)).slice(0, 2);
    const reason = (useful.length ? useful : parts.slice(0, 1)).map((p) => p.detail).join(" · ");
    const why = parts.map((p) => ({ factor: p.factor, share: score > 0 ? Math.round((p.v / score) * 100) / 100 : 0,
                                    detail: p.detail }));
    return { ...c, score: Math.round(score * 1000) / 1000, reason, why };
  });
  ranked.sort((a, b) => b.score - a.score);
  return { ranked, hidden: items.length - kept.length };
}

export const PRICE_LEVELS: Record<string, number> = {
  PRICE_LEVEL_FREE: 0, PRICE_LEVEL_INEXPENSIVE: 1, PRICE_LEVEL_MODERATE: 2,
  PRICE_LEVEL_EXPENSIVE: 3, PRICE_LEVEL_VERY_EXPENSIVE: 4,
};
export const PRICE_LEVEL_NAMES = ["", "PRICE_LEVEL_INEXPENSIVE", "PRICE_LEVEL_MODERATE",
  "PRICE_LEVEL_EXPENSIVE", "PRICE_LEVEL_VERY_EXPENSIVE"];
