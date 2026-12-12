// Landing content tests: Telegram road-watch + gaze sections, EN/AR parity.
// Run: node --test tests/landing.test.js
"use strict";
const test = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");

const html = fs.readFileSync(path.join(__dirname, "..", "index.html"), "utf8");

function keysIn(blockStart, blockEnd) {
  const block = html.slice(html.indexOf(blockStart), html.indexOf(blockEnd));
  const keys = new Set();
  for (const m of block.matchAll(/(?:^|[\s{,])([A-Za-z][A-Za-z0-9]*)\s*:/g)) keys.add(m[1]);
  return keys;
}
const enKeys = keysIn("\n  en: {", "\n  ar: {");
const arBlock = html.slice(html.indexOf("\n  ar: {"));
const arKeys = new Set([...arBlock.matchAll(/(?:^|[\s{,])([A-Za-z][A-Za-z0-9]*)\s*:/g)].map((m) => m[1]));

const NEW_KEYS = ["roadTitle","roadLive","roadText","j1T","j1","j2T","j2","j3T","j3","j4T","j4",
  "j5T","j5","tgFrom","tg1Big","tg1","tg2Big","tg2","tg3Big","tg3","tg4Big","tg4","tgNote",
  "diffLine","landGazeTitle","gazeTitle","gazeText","gazeApprove","gazeDeny","gazeCaption",
  "gaze1","gaze2","gaze3","gaze4","gaze5"];

test("road-watch and gaze sections exist on the landing, before pricing", () => {
  for (const id of ['id="road-h"', 'id="land-gaze-h"', 'class="journey"', 'class="tg-grid"', 'class="gaze-visual"'])
    assert.ok(html.includes(id), id);
  assert.ok(html.indexOf('id="road-h"') < html.indexOf('id="price-h"'));
  assert.ok(html.indexOf('id="land-gaze-h"') < html.indexOf('id="price-h"'));
  assert.ok(html.indexOf('id="how-h"') < html.indexOf('id="road-h"'));
});

test("new i18n keys exist in both English and Arabic", () => {
  for (const k of NEW_KEYS) {
    assert.ok(enKeys.has(k), "en missing " + k);
    assert.ok(arKeys.has(k), "ar missing " + k);
  }
});

test("every data-t reference on the page has an English string", () => {
  const refs = new Set([...html.matchAll(/data-t="([A-Za-z0-9]+)"/g)].map((m) => m[1]));
  for (const r of refs) assert.ok(enKeys.has(r), "no en string for data-t=" + r);
});

test("differentiation line and live-Telegram honesty labels are present", () => {
  assert.ok(html.includes("Other apps remind you. KIFAA asks, watches, and updates you"));
  assert.ok(html.includes("Live today via Telegram (Muaqqib bot)"));
  assert.ok(html.includes("recreated here"));
  assert.ok(html.includes("Dubai Frame"));
  assert.ok(html.includes("Eyes, ears, hands"));
});

test("no screenshot images or external assets in the new sections", () => {
  const section = html.slice(html.indexOf('id="road-h"'), html.indexOf('id="price-h"'));
  assert.ok(!/<img|https?:\/\//.test(section));
  assert.ok(section.includes('aria-hidden="true"')); // decorative gaze visual
});

test("first screen has one main button and no pills that look tappable", () => {
  const hero = html.slice(html.indexOf('<div class="hero">'), html.indexOf('<h2 id="signin-h"'));
  assert.equal((hero.match(/class="primary/g) || []).length, 1, "exactly one primary button in the hero");
  assert.ok(hero.includes('id="guest-cta"') && hero.includes('class="primary cta-main"'));
  assert.ok(hero.includes('id="demo-cta"') && hero.includes('id="hero-signin"'), "demo and sign-in stay reachable");
  assert.ok(!hero.includes('class="chips"'), "old pill list is gone");
  assert.ok(!/<li[^>]*>\s*<button/.test(hero) && hero.includes('class="can-list"'), "list items are plain text");
  assert.ok(html.indexOf('id="guest-cta"') < html.indexOf('class="can-list"'), "main button comes before the list, so it shows first on a phone");
  for (const k of ["heroMainCta", "heroMainNote", "heroDemoCta"]) {
    assert.ok(enKeys.has(k), "en missing " + k);
    assert.ok(arKeys.has(k), "ar missing " + k);
  }
});

test("calm theme: warm paper, no pattern, contrast kept, high contrast still wins", () => {
  const i = html.indexOf("/* Calm theme (2026-12)");
  assert.ok(i > 0 && i < html.indexOf("</style>"), "calm theme block sits at the end of the styles");
  const calm = html.slice(i, html.indexOf("</style>"));
  assert.ok(/--pattern:\s*none/.test(calm), "star pattern is off");
  assert.ok(/\.gold-rule\s*{\s*display:\s*none/.test(calm), "coloured rule is replaced by a hairline");
  assert.ok(/--bg:\s*#f8f6f1/.test(calm) && /--accent:\s*#1e3a5f/.test(calm), "warm paper with KIFAA navy as the one accent");
  const lum = (h) => { const c = [1, 3, 5].map((k) => parseInt(h.slice(k, k + 2), 16) / 255)
    .map((x) => (x <= 0.03928 ? x / 12.92 : ((x + 0.055) / 1.055) ** 2.4)); return 0.2126 * c[0] + 0.7152 * c[1] + 0.0722 * c[2]; };
  const ratio = (a, b) => { const [x, y] = [lum(a), lum(b)].sort((m, n) => n - m); return (x + 0.05) / (y + 0.05); };
  const v = (name, from) => from.match(new RegExp("--" + name + ":\\s*(#[0-9a-f]{6})"))[1];
  const dark = calm.slice(calm.indexOf("prefers-color-scheme: dark"));
  for (const set of [calm, dark]) {
    assert.ok(ratio(v("ink", set), v("bg", set)) >= 7, "body text");
    assert.ok(ratio(v("muted", set), v("bg", set)) >= 4.5, "muted text");
    assert.ok(ratio(v("muted", set), v("card", set)) >= 4.5, "muted text on cards");
    assert.ok(ratio(v("field", set), v("card", set)) >= 3, "input borders");
    assert.ok(ratio(v("accent-ink", set), v("accent", set)) >= 4.5, "main button text");
  }
  assert.ok(!/anthropic|claude/i.test(calm), "no other product's name in the theme");
  assert.ok(!/:root\s*{[^}]*!important/.test(calm), "high contrast mode keeps priority");
});

test("gaze headings: landing and settings each keep their own title, ids unique, ring caption has no colour", () => {
  for (const name of ["en", "ar"]) {
    const start = html.indexOf(`\n  ${name}: {`);
    const block = html.slice(start, name === "en" ? html.indexOf("\n  ar: {") : undefined);
    const count = (block.match(/^\s*gazeTitle:/gm) || []).length;
    assert.equal(count, 1, `${name} defines gazeTitle once`);
  }
  assert.match(html, /<h2 id="land-gaze-h" data-t="landGazeTitle">/);
  assert.equal((html.match(/id="gaze-h"/g) || []).length, 1, "one gaze-h id");
  const caps = [...html.matchAll(/gazeCaption:\s*"([^"]*)"/g)].map((m) => m[1]);
  assert.equal(caps.length, 2);
  for (const c of caps) assert.ok(!/gold|ذهبي/i.test(c), c);
});
