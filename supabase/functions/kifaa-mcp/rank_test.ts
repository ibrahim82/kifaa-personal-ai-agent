// Run: deno run rank_test.ts   (or node --experimental-strip-types rank_test.ts)
import { bayes, cuisineFromQuery, cuisineFromType, isSensitive, links, rank, type Candidate, type Context } from "./rank.ts";

let pass = 0, fail = 0;
const check = (name: string, ok: boolean, extra = "") => {
  if (ok) pass++; else { fail++; console.log("FAIL", name, extra); }
};

const c = (ref: string, position: number, rating: number | null, n: number, price: number | null, cuisine: string | null): Candidate =>
  ({ ref: "google_places:" + ref, name: ref, rating, ratingCount: n, priceLevel: price, cuisine, position });
const items = [
  c("aaa", 0, 4.2, 900, 3, "italian"),
  c("bbb", 1, 4.6, 1200, 2, "lebanese"),
  c("ccc", 2, 4.9, 3, 1, "lebanese"),
  c("ddd", 3, null, 0, null, "indian"),
];
const none: Context = { personalization: true, events: 0, venues: {}, cuisines: {} };

// Bayesian rating: few reviews pulled toward 3.8
check("bayes few reviews", Math.abs(bayes(4.9, 3) - 3.94) < 0.01, String(bayes(4.9, 3)));
check("bayes many reviews", bayes(4.6, 1200) > 4.58);
check("bayes none", bayes(null, 0) === 3.8);

// Cold start: no personal factor, weights 0.47/0.33/0.20
const cold = rank(items, none);
check("cold keeps all", cold.ranked.length === 4 && cold.hidden === 0);
check("cold no personal share", cold.ranked.every((r) => r.why.find((w) => w.factor === "personal")!.share === 0));
check("cold top is bbb", cold.ranked[0].ref === "google_places:bbb", cold.ranked.map((r) => r.ref).join());
check("3-review place not first", cold.ranked[0].ref !== "google_places:ccc");
check("reason has no empty facts", !cold.ranked.some((r) => /not given|No rating|No history/.test(r.reason)));

// Personal history: user often picks italian and chose aaa before
const hist: Context = { personalization: true, events: 5, venues: { "google_places:aaa": 1.2 }, cuisines: { italian: 1.5 } };
const warm = rank(items, hist);
check("history lifts aaa to top", warm.ranked[0].ref === "google_places:aaa", warm.ranked.map((r) => r.ref).join());
check("reason says chosen before", /^You've chosen this place before/.test(warm.ranked[0].reason), warm.ranked[0].reason);
check("cold reason leads with rating", /^Rated 4\.6 from 1,200 reviews/.test(cold.ranked[0].reason), cold.ranked[0].reason);
check("few reviews not quoted", !/Rated 4\.9/.test(cold.ranked.find((r) => r.ref === "google_places:ccc")!.reason));
check("shares sum to 1", Math.abs(warm.ranked[0].why.reduce((s, w) => s + w.share, 0) - 1) < 0.02);

// A place only compared once is "looked at", not "chosen"
const peek = rank(items, { personalization: true, events: 1, venues: { "google_places:ddd": 0.1 }, cuisines: {} });
check("compared only is looked at", /You looked at this before/.test(peek.ranked.find((r) => r.ref === "google_places:ddd")!.reason)
  && !peek.ranked.some((r) => /chosen/.test(r.reason)));

// Personalization off: history ignored
const off = rank(items, { ...hist, personalization: false });
check("off ignores history", off.ranked[0].ref === cold.ranked[0].ref);

// Not for me hides the venue
const nfm = rank(items, { personalization: true, events: 1, venues: { "google_places:bbb": -1 }, cuisines: {} });
check("not_for_me hidden", nfm.hidden === 1 && !nfm.ranked.some((r) => r.ref === "google_places:bbb"));
// ...even with personalization off (it is a correction, not a preference)
const nfmOff = rank(items, { personalization: false, events: 1, venues: { "google_places:bbb": -1 }, cuisines: {} });
check("not_for_me hidden when off", nfmOff.hidden === 1);

// Cuisine labels
check("type lebanese", cuisineFromType("lebanese_restaurant") === "lebanese");
check("type burger alias", cuisineFromType("hamburger_restaurant") === "burger");
check("type plain restaurant", cuisineFromType("restaurant") === null);
check("query sushi", cuisineFromQuery("best sushi in JLT") === "sushi");
check("query arabic", cuisineFromQuery("مطعم لبناني قريب") === "lebanese");

// Sensitive queries
check("sensitive pharmacy", isSensitive("24 hour pharmacy near me"));
check("sensitive arabic", isSensitive("صيدلية قريبة"));
check("not sensitive", !isSensitive("wireless earbuds under 300"));

// Links
check("amazon link", links.amazon("air fryer") === "https://www.amazon.ae/s?k=air%20fryer");
check("noon link", links.noon("air fryer").startsWith("https://www.noon.com/uae-en/search/?q=air%20fryer"));
check("booking link dates", /checkin=2026-12-20.*checkout=2026-12-22.*group_adults=2/.test(
  links.booking("Rove Downtown", "Dubai", "2026-12-20", "2026-12-22", 2)));

check("free place scores best on value", (() => { const r = rank([c("free", 1, 4.2, 900, 0, "italian"), c("paid", 0, 4.2, 900, 4, "italian")], none); return r.ranked[0].ref === "google_places:free"; })());
console.log(`${pass} passed, ${fail} failed`);
if (fail) throw new Error("tests failed");
