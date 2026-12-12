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
  "diffLine","gazeTitle","gazeText","gazeApprove","gazeDeny","gazeCaption",
  "gaze1","gaze2","gaze3","gaze4","gaze5"];

test("road-watch and gaze sections exist on the landing, before pricing", () => {
  for (const id of ['id="road-h"', 'id="gaze-h"', 'class="journey"', 'class="tg-grid"', 'class="gaze-visual"'])
    assert.ok(html.includes(id), id);
  assert.ok(html.indexOf('id="road-h"') < html.indexOf('id="price-h"'));
  assert.ok(html.indexOf('id="gaze-h"') < html.indexOf('id="price-h"'));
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
