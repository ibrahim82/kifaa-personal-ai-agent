// Demo state-machine tests. Run: node --test tests/
"use strict";
const test = require("node:test");
const assert = require("node:assert/strict");
const D = require("../demo-core.js");

const T0 = new Date("2026-12-11T10:00:00Z");
const at = (s) => new Date(T0.getTime() + s * 1000);
const req = (st, id) => st.requests.find((r) => r.id === id);
const mem = (st, id) => st.memories.find((m) => m.id === id);

test("seed has 3 pending requests and 3 pending memories", () => {
  const st = D.seed(T0);
  assert.equal(st.requests.length, 3);
  assert.equal(st.memories.length, 3);
  assert.ok(st.requests.every((r) => r.status === "pending"));
  assert.ok(st.memories.every((m) => m.status === "pending"));
});

test("seed content is bilingual", () => {
  const st = D.seed(T0);
  for (const r of st.requests) { assert.ok(r.title.en && r.title.ar); assert.ok(r.detail.en && r.detail.ar); }
  for (const m of st.memories) assert.ok(m.text.en && m.text.ar);
});

test("risk: routine reminder is low and not flagged", () => {
  const r = req(D.seed(T0), "leave-reminder");
  assert.equal(r.risk.level, "low");
  assert.equal(r.risk.flagged, false);
});

test("risk: health-note share is medium, not flagged", () => {
  const r = req(D.seed(T0), "share-health-note");
  assert.equal(r.risk.level, "medium");
  assert.equal(r.risk.flagged, false);
});

test("risk: excessive-data request is high and flagged with reasons", () => {
  const r = req(D.seed(T0), "excessive-data");
  assert.equal(r.risk.level, "high");
  assert.equal(r.risk.flagged, true);
  assert.ok(r.risk.reasons.includes("all_messages"));
  assert.ok(r.risk.reasons.includes("location_history"));
  assert.ok(r.risk.reasons.includes("open_ended"));
});

test("approve routine request records decision, expiry and audit entry", () => {
  const st = D.seed(T0);
  const out = D.decide(st, "leave-reminder", "approve", {}, at(5));
  assert.equal(out.ok, true);
  assert.equal(req(st, "leave-reminder").status, "approved");
  assert.equal(req(st, "leave-reminder").expiresAt, null); // once
  const last = st.audit[st.audit.length - 1];
  assert.equal(last.type, "approved");
  assert.equal(last.id, "leave-reminder");
  assert.equal(last.at, at(5).toISOString());
});

test("flagged request cannot be approved without explicit risk confirmation", () => {
  const st = D.seed(T0);
  const out = D.decide(st, "excessive-data", "approve", {}, at(5));
  assert.equal(out.ok, false);
  assert.equal(out.error, "risk_not_confirmed");
  assert.equal(req(st, "excessive-data").status, "pending");
});

test("flagged request can be approved after explicit risk confirmation", () => {
  const st = D.seed(T0);
  const out = D.decide(st, "excessive-data", "approve", { confirmRisk: true }, at(5));
  assert.equal(out.ok, true);
  assert.equal(req(st, "excessive-data").status, "approved");
});

test("deny works and is audited", () => {
  const st = D.seed(T0);
  assert.equal(D.decide(st, "excessive-data", "deny", {}, at(5)).ok, true);
  assert.equal(req(st, "excessive-data").status, "denied");
  assert.equal(st.audit[st.audit.length - 1].type, "denied");
});

test("a decided request cannot be decided again", () => {
  const st = D.seed(T0);
  D.decide(st, "leave-reminder", "approve", {}, at(1));
  const out = D.decide(st, "leave-reminder", "deny", {}, at(2));
  assert.equal(out.ok, false);
  assert.equal(out.error, "already_decided");
});

test("unknown request and bad action are refused", () => {
  const st = D.seed(T0);
  assert.equal(D.decide(st, "nope", "approve", {}, at(1)).error, "not_found");
  assert.equal(D.decide(st, "leave-reminder", "maybe", {}, at(1)).error, "bad_action");
});

test("edit narrows the excessive request to one scope for 7 days", () => {
  const st = D.seed(T0);
  const out = D.decide(st, "excessive-data", "edit",
    { scopes: ["calendar_all"], expiry: "7d" }, at(5));
  assert.equal(out.ok, true);
  const r = req(st, "excessive-data");
  assert.deepEqual(r.scopes, ["calendar_all"]);
  assert.equal(r.expiry, "7d");
  assert.equal(r.narrowed, true);
  assert.equal(r.status, "approved");
  assert.equal(st.audit[st.audit.length - 1].type, "approved_narrowed");
});

test("7-day expiry lands exactly 7 days out; once/until-revoke have no date", () => {
  assert.equal(D.expiryDate("7d", T0), "2026-12-18T10:00:00.000Z");
  assert.equal(D.expiryDate("once", T0), null);
  assert.equal(D.expiryDate("until-revoke", T0), null);
});

test("edit cannot widen scope, empty it, or invent an expiry", () => {
  const st = D.seed(T0);
  assert.equal(D.decide(st, "share-health-note", "edit",
    { scopes: ["health_note", "all_messages"], expiry: "once" }, at(1)).error, "scope_widened");
  assert.equal(D.decide(st, "share-health-note", "edit",
    { scopes: [], expiry: "once" }, at(1)).error, "empty_scope");
  assert.equal(D.decide(st, "share-health-note", "edit",
    { scopes: ["health_note"], expiry: "forever" }, at(1)).error, "bad_expiry");
  assert.equal(req(st, "share-health-note").status, "pending");
});

test("edit cannot redirect sharing to a third party, only back to you", () => {
  const st = D.seed(T0);
  assert.equal(D.decide(st, "share-health-note", "edit",
    { scopes: ["health_note"], expiry: "once", recipient: "familycare" }, at(1)).error, "bad_recipient");
  const out = D.decide(st, "share-health-note", "edit",
    { scopes: ["health_note"], expiry: "once", recipient: "you" }, at(2));
  assert.equal(out.ok, true);
  assert.equal(req(st, "share-health-note").recipient, "you");
});

test("narrowing that is still flagged still needs risk confirmation", () => {
  const st = D.seed(T0);
  const out = D.decide(st, "excessive-data", "edit",
    { scopes: ["all_messages", "location_history"], expiry: "until-revoke" }, at(1));
  assert.equal(out.ok, false);
  assert.equal(out.error, "risk_not_confirmed");
  assert.equal(req(st, "excessive-data").status, "pending");
});

test("revoke withdraws an approval and is audited; pending cannot be revoked", () => {
  const st = D.seed(T0);
  assert.equal(D.revoke(st, "leave-reminder", at(1)).error, "not_approved");
  D.decide(st, "leave-reminder", "approve", {}, at(2));
  assert.equal(D.revoke(st, "leave-reminder", at(3)).ok, true);
  assert.equal(req(st, "leave-reminder").status, "revoked");
  assert.equal(st.audit[st.audit.length - 1].type, "revoked");
});

test("undo within the window restores the pending request", () => {
  const st = D.seed(T0);
  D.decide(st, "leave-reminder", "approve", {}, at(10));
  assert.equal(D.undo(st, at(40)).ok, true);
  assert.equal(req(st, "leave-reminder").status, "pending");
  assert.equal(st.audit[st.audit.length - 1].type, "undo");
});

test("undo after the window is refused and the decision stands", () => {
  const st = D.seed(T0);
  D.decide(st, "leave-reminder", "deny", {}, at(10));
  const out = D.undo(st, at(10 + D.UNDO_WINDOW_MS / 1000 + 1));
  assert.equal(out.ok, false);
  assert.equal(out.error, "undo_expired");
  assert.equal(req(st, "leave-reminder").status, "denied");
});

test("undo with nothing decided is refused; undo is single-use", () => {
  const st = D.seed(T0);
  assert.equal(D.undo(st, at(1)).error, "nothing_to_undo");
  D.decide(st, "leave-reminder", "approve", {}, at(2));
  assert.equal(D.undo(st, at(3)).ok, true);
  assert.equal(D.undo(st, at(4)).error, "nothing_to_undo");
});

test("undo restores the original wide scope after a narrowed approval", () => {
  const st = D.seed(T0);
  D.decide(st, "excessive-data", "edit", { scopes: ["contacts"], expiry: "once" }, at(5));
  D.undo(st, at(6));
  const r = req(st, "excessive-data");
  assert.equal(r.status, "pending");
  assert.equal(r.scopes.length, 4);
  assert.equal(r.expiry, "until-revoke");
});

test("memories: keep, edit and delete", () => {
  const st = D.seed(T0);
  assert.equal(D.reviewMemory(st, "mem-tea", "keep", {}, at(1)).ok, true);
  assert.equal(mem(st, "mem-tea").status, "kept");
  assert.equal(D.reviewMemory(st, "mem-walk", "edit", { text: "  Walks at 7 pm. " }, at(2)).ok, true);
  assert.equal(mem(st, "mem-walk").status, "kept");
  assert.equal(mem(st, "mem-walk").editedText, "Walks at 7 pm.");
  assert.equal(D.reviewMemory(st, "mem-clinic", "delete", {}, at(3)).ok, true);
  assert.equal(mem(st, "mem-clinic").status, "deleted");
  assert.deepEqual(st.audit.slice(1).map((a) => a.type),
    ["memory_keep", "memory_edit", "memory_delete"]);
});

test("memories: empty edit, double review and bad action are refused", () => {
  const st = D.seed(T0);
  assert.equal(D.reviewMemory(st, "mem-tea", "edit", { text: "   " }, at(1)).error, "empty_text");
  D.reviewMemory(st, "mem-tea", "keep", {}, at(2));
  assert.equal(D.reviewMemory(st, "mem-tea", "delete", {}, at(3)).error, "already_decided");
  assert.equal(D.reviewMemory(st, "mem-walk", "shrug", {}, at(4)).error, "bad_action");
  assert.equal(D.reviewMemory(st, "nope", "keep", {}, at(5)).error, "not_found");
});

test("undo also covers a memory decision", () => {
  const st = D.seed(T0);
  D.reviewMemory(st, "mem-tea", "delete", {}, at(5));
  assert.equal(D.undo(st, at(6)).ok, true);
  assert.equal(mem(st, "mem-tea").status, "pending");
});

test("audit log is append-only with increasing sequence and timestamps", () => {
  const st = D.seed(T0);
  D.decide(st, "leave-reminder", "approve", {}, at(10));
  D.decide(st, "share-health-note", "deny", {}, at(20));
  D.revoke(st, "leave-reminder", at(30));
  const seqs = st.audit.map((a) => a.seq);
  assert.deepEqual(seqs, [1, 2, 3, 4]);
  assert.deepEqual(st.audit.map((a) => a.type),
    ["demo_started", "approved", "denied", "revoked"]);
  assert.ok(st.audit.every((a) => !Number.isNaN(Date.parse(a.at))));
});

test("reset is a fresh seed: no decisions carry over", () => {
  const st = D.seed(T0);
  D.decide(st, "leave-reminder", "approve", {}, at(1));
  const fresh = D.seed(at(100));
  assert.ok(fresh.requests.every((r) => r.status === "pending"));
  assert.equal(fresh.audit.length, 1);
  assert.equal(fresh.lastDecision, null);
});

test("classifyRisk flags many kinds even at medium score", () => {
  const r = D.classifyRisk({ scopes: ["photos", "family_contact", "appointment_place", "leave_time"],
                             expiry: "once" });
  assert.equal(r.flagged, true);
  assert.ok(r.reasons.includes("many_kinds"));
});

test("edit with unchanged scope is approved but NOT badged narrowed", () => {
  const st = D.seed(T0);
  const r0 = req(st, "share-health-note");
  const out = D.decide(st, "share-health-note", "edit",
    { scopes: r0.scopes.slice(), expiry: r0.expiry, recipient: r0.recipient }, at(5));
  assert.equal(out.ok, true);
  assert.equal(out.narrowed, false);
  assert.equal(req(st, "share-health-note").narrowed, false);
  assert.equal(st.audit[st.audit.length - 1].type, "approved");
});

test("isChanged detects scope, expiry and recipient changes only", () => {
  const orig = { scopes: ["a", "b"], expiry: "once", recipient: "sara" };
  assert.equal(D.isChanged(orig, { scopes: ["b", "a"], expiry: "once", recipient: "sara" }), false);
  assert.equal(D.isChanged(orig, { scopes: ["a"], expiry: "once", recipient: "sara" }), true);
  assert.equal(D.isChanged(orig, { scopes: ["a", "b"], expiry: "7d", recipient: "sara" }), true);
  assert.equal(D.isChanged(orig, { scopes: ["a", "b"], expiry: "once", recipient: "you" }), true);
});

test("planEdit validates and reports the candidate without mutating state", () => {
  const st = D.seed(T0);
  const before = JSON.stringify(st);
  const plan = D.planEdit(st, "excessive-data", { scopes: ["contacts"], expiry: "7d" });
  assert.equal(plan.ok, true);
  assert.equal(plan.narrowed, true);
  assert.deepEqual(plan.candidate, { scopes: ["contacts"], expiry: "7d", recipient: "familycare" });
  assert.equal(plan.risk.flagged, false);
  assert.equal(JSON.stringify(st), before); // two-step: nothing decided yet
  assert.equal(req(st, "excessive-data").status, "pending");
});

test("planEdit unchanged candidate reports narrowed=false; bad edits refused", () => {
  const st = D.seed(T0);
  const r0 = req(st, "leave-reminder");
  const plan = D.planEdit(st, "leave-reminder",
    { scopes: r0.scopes.slice(), expiry: r0.expiry, recipient: r0.recipient });
  assert.equal(plan.ok, true);
  assert.equal(plan.narrowed, false);
  assert.equal(D.planEdit(st, "leave-reminder", { scopes: [], expiry: "once" }).error, "empty_scope");
  assert.equal(D.planEdit(st, "nope", { scopes: ["x"], expiry: "once" }).error, "not_found");
});

test("memory delete label names the actual memory in EN and AR", () => {
  const st = D.seed(T0);
  assert.equal(D.memoryDeleteLabel(mem(st, "mem-tea"), "en"), "Delete “tea without sugar” memory");
  assert.equal(D.memoryDeleteLabel(mem(st, "mem-walk"), "en"), "Delete “evening walk” memory");
  assert.equal(D.memoryDeleteLabel(mem(st, "mem-clinic"), "en"), "Delete “clinic near the corniche” memory");
  assert.ok(D.memoryDeleteLabel(mem(st, "mem-tea"), "ar").includes("الشاي بدون سكر"));
  assert.ok(D.memoryDeleteLabel(mem(st, "mem-clinic"), "ar").includes("العيادة قرب الكورنيش"));
  const labels = st.memories.map((m) => D.memoryDeleteLabel(m, "en"));
  assert.equal(new Set(labels).size, 3);
  assert.ok(!labels.some((l) => /shopping/i.test(l)));
});

test("reset audit entry says demo_reset; first seed says demo_started", () => {
  assert.equal(D.seed(T0).audit[0].type, "demo_started");
  const fresh = D.reset(at(100));
  assert.equal(fresh.audit[0].type, "demo_reset");
  assert.ok(fresh.requests.every((r) => r.status === "pending"));
});

test("undo reports the kind so wording can be memory-specific", () => {
  const st = D.seed(T0);
  D.reviewMemory(st, "mem-tea", "delete", {}, at(5));
  const out = D.undo(st, at(6));
  assert.equal(out.ok, true);
  assert.equal(out.kind, "memory");
  const st2 = D.seed(T0);
  D.decide(st2, "leave-reminder", "deny", {}, at(5));
  assert.equal(D.undo(st2, at(6)).kind, "request");
});
