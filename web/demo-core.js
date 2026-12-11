// KIFAA public demo: pure, client-side simulation logic.
// No network, no Supabase, no real accounts. The page renders this state;
// tests/demo.test.js exercises the same code with Node's built-in runner.
(function (root, factory) {
  const api = factory();
  if (typeof module === "object" && module.exports) module.exports = api;
  else root.KifaaDemo = api;
})(typeof self !== "undefined" ? self : this, function () {
  "use strict";

  const UNDO_WINDOW_MS = 60000;
  const EXPIRIES = ["once", "7d", "until-revoke"];

  // How much each kind of access matters if it is shared too widely.
  const SCOPE_WEIGHT = {
    leave_time: 1, appointment_time: 1, appointment_place: 2,
    health_note: 4, medication_list: 5, family_contact: 2,
    all_messages: 6, location_history: 6, contacts: 5, photos: 4, calendar_all: 5,
  };

  function classifyRisk(request) {
    const scopes = request.scopes || [];
    const reasons = [];
    let score = 0;
    for (const s of scopes) score += SCOPE_WEIGHT[s] || 2;
    if (scopes.includes("all_messages")) reasons.push("all_messages");
    if (scopes.includes("location_history")) reasons.push("location_history");
    if (scopes.includes("contacts")) reasons.push("contacts");
    if (scopes.includes("calendar_all")) reasons.push("calendar_all");
    if (scopes.length >= 4) reasons.push("many_kinds");
    if (request.expiry === "until-revoke" && score >= 6) reasons.push("open_ended");
    const level = score >= 10 ? "high" : score >= 4 ? "medium" : "low";
    // Flagged = KIFAA actively warns and recommends denying or narrowing.
    const flagged = level === "high" || reasons.length >= 2 || reasons.includes("many_kinds");
    return { score, level, flagged, reasons };
  }

  function expiryDate(expiry, now) {
    if (expiry === "7d") return new Date(now.getTime() + 7 * 24 * 3600 * 1000).toISOString();
    return null; // "once" is used up by one run; "until-revoke" ends only when withdrawn
  }

  function seed(now, opts) {
    now = now || new Date();
    opts = opts || {};
    const requests = [
      {
        id: "leave-reminder", kind: "reminder", status: "pending",
        title: { en: "Remind you when to leave for the dentist",
                 ar: "تذكيرك بموعد الخروج إلى طبيب الأسنان" },
        detail: { en: "KIFAA checked the drive: 35 minutes. It asks to set one reminder: leave tomorrow at 9:40 for your 10:30 appointment.",
                  ar: "تحقّق كفاءة من الطريق: ٣٥ دقيقة. يطلب ضبط تذكير واحد: الخروج غدًا الساعة ٩:٤٠ لموعدك الساعة ١٠:٣٠." },
        recipient: "you", scopes: ["appointment_time", "leave_time"], expiry: "once",
      },
      {
        id: "share-health-note", kind: "share", status: "pending",
        title: { en: "Share a health note with your daughter Sara",
                 ar: "مشاركة ملاحظة صحية مع ابنتك سارة" },
        detail: { en: "Sara asked how the clinic visit went. KIFAA prepared a short note: the visit went well and the next check is in three months. Nothing is sent until you approve exactly this.",
                  ar: "سألت سارة عن زيارة العيادة. أعدّ كفاءة ملاحظة قصيرة: الزيارة كانت جيدة والفحص القادم بعد ثلاثة أشهر. لن يُرسل شيء قبل موافقتك على هذا بالضبط." },
        recipient: "sara", scopes: ["health_note"], expiry: "once",
      },
      {
        id: "excessive-data", kind: "share", status: "pending",
        title: { en: "“FamilyCare Plus” asks for your messages and location history",
                 ar: "«FamilyCare Plus» يطلب رسائلك وسجلّ موقعك" },
        detail: { en: "A care app connected by a relative asks for all your messages, your full location history, your contacts and your whole calendar, with no end date.",
                  ar: "تطبيق رعاية وصله أحد الأقارب يطلب كل رسائلك وسجلّ موقعك الكامل وجهات اتصالك وتقويمك كله، دون تاريخ انتهاء." },
        recipient: "familycare", scopes: ["all_messages", "location_history", "contacts", "calendar_all"],
        expiry: "until-revoke",
      },
    ];
    for (const r of requests) r.risk = classifyRisk(r);
    return {
      requests,
      memories: [
        { id: "mem-tea", status: "pending", category: "preference",
          label: { en: "tea without sugar", ar: "الشاي بدون سكر" },
          text: { en: "You like your tea without sugar.", ar: "تحب الشاي بدون سكر." } },
        { id: "mem-walk", status: "pending", category: "pattern",
          label: { en: "evening walk", ar: "المشي المسائي" },
          text: { en: "You usually walk after the evening prayer, around 8 pm.",
                  ar: "عادةً تمشي بعد صلاة العشاء، حوالي الساعة ٨ مساءً." } },
        { id: "mem-clinic", status: "pending", category: "context",
          label: { en: "clinic near the corniche", ar: "العيادة قرب الكورنيش" },
          text: { en: "Your clinic visits are at the health centre near the corniche.",
                  ar: "زياراتك للعيادة في المركز الصحي قرب الكورنيش." } },
      ],
      audit: [{ seq: 1, at: now.toISOString(), type: opts.reset ? "demo_reset" : "demo_started", id: null }],
      seq: 1,
      lastDecision: null, // { kind, id, before, at } for the undo window
    };
  }

  function log(state, type, id, now, extra) {
    state.seq += 1;
    state.audit.push(Object.assign({ seq: state.seq, at: now.toISOString(), type, id }, extra || {}));
  }
  const findReq = (state, id) => state.requests.find((r) => r.id === id);
  const findMem = (state, id) => state.memories.find((m) => m.id === id);
  const clone = (o) => JSON.parse(JSON.stringify(o));

  // A fresh demo after a reset is labelled as a reset in the audit log,
  // not as a first start.
  function reset(now) { return seed(now, { reset: true }); }

  // The delete button names the actual memory, in the reader's language.
  function memoryDeleteLabel(memory, lang) {
    const name = (memory.label && (memory.label[lang] || memory.label.en)) ||
      ((memory.text && (memory.text[lang] || memory.text.en)) || "").replace(/\.$/, "");
    return lang === "ar" ? "احذف ذكرى «" + name + "»" : "Delete “" + name + "” memory";
  }

  // "Narrowed by you" is only true when something actually changed.
  function isChanged(original, candidate) {
    const a = (original.scopes || []).slice().sort().join(",");
    const b = (candidate.scopes || []).slice().sort().join(",");
    return a !== b || original.expiry !== candidate.expiry ||
      original.recipient !== candidate.recipient;
  }

  // Validate an edit without applying it, so the page can show the exact
  // candidate scope for a second-step confirmation before deciding.
  function planEdit(state, id, opts) {
    opts = opts || {};
    const r = findReq(state, id);
    if (!r) return { ok: false, error: "not_found" };
    if (r.status !== "pending") return { ok: false, error: "already_decided" };
    const scopes = opts.scopes || [];
    if (!scopes.length) return { ok: false, error: "empty_scope" };
    if (!scopes.every((s) => r.scopes.includes(s))) return { ok: false, error: "scope_widened" };
    if (!EXPIRIES.includes(opts.expiry)) return { ok: false, error: "bad_expiry" };
    if (opts.recipient && opts.recipient !== r.recipient && opts.recipient !== "you")
      return { ok: false, error: "bad_recipient" };
    const candidate = { scopes: scopes.slice(), expiry: opts.expiry,
      recipient: opts.recipient || r.recipient };
    return { ok: true, candidate, narrowed: isChanged(r, candidate),
             risk: classifyRisk(candidate) };
  }

  function decide(state, id, action, opts, now) {
    opts = opts || {}; now = now || new Date();
    const r = findReq(state, id);
    if (!r) return { ok: false, error: "not_found" };
    if (r.status !== "pending") return { ok: false, error: "already_decided" };
    if (action === "approve") {
      if (r.risk.flagged && !opts.confirmRisk) return { ok: false, error: "risk_not_confirmed" };
      state.lastDecision = { kind: "request", id, before: clone(r), at: now.toISOString() };
      r.status = "approved";
      r.decidedAt = now.toISOString();
      r.expiresAt = expiryDate(r.expiry, now);
      log(state, "approved", id, now, { expiry: r.expiry, scopes: r.scopes.slice() });
      return { ok: true, request: r };
    }
    if (action === "deny") {
      state.lastDecision = { kind: "request", id, before: clone(r), at: now.toISOString() };
      r.status = "denied";
      r.decidedAt = now.toISOString();
      log(state, "denied", id, now);
      return { ok: true, request: r };
    }
    if (action === "edit") {
      const plan = planEdit(state, id, opts);
      if (!plan.ok) return plan;
      if (plan.risk.flagged && !opts.confirmRisk)
        return { ok: false, error: "risk_not_confirmed", risk: plan.risk };
      state.lastDecision = { kind: "request", id, before: clone(r), at: now.toISOString() };
      r.scopes = plan.candidate.scopes;
      r.expiry = plan.candidate.expiry;
      r.recipient = plan.candidate.recipient;
      r.risk = plan.risk;
      r.narrowed = plan.narrowed;
      r.status = "approved";
      r.decidedAt = now.toISOString();
      r.expiresAt = expiryDate(r.expiry, now);
      log(state, plan.narrowed ? "approved_narrowed" : "approved", id, now,
        { expiry: r.expiry, scopes: r.scopes.slice() });
      return { ok: true, request: r, narrowed: plan.narrowed };
    }
    return { ok: false, error: "bad_action" };
  }

  function revoke(state, id, now) {
    now = now || new Date();
    const r = findReq(state, id);
    if (!r) return { ok: false, error: "not_found" };
    if (r.status !== "approved") return { ok: false, error: "not_approved" };
    state.lastDecision = { kind: "request", id, before: clone(r), at: now.toISOString() };
    r.status = "revoked";
    r.decidedAt = now.toISOString();
    log(state, "revoked", id, now);
    return { ok: true, request: r };
  }

  function reviewMemory(state, id, action, opts, now) {
    opts = opts || {}; now = now || new Date();
    const m = findMem(state, id);
    if (!m) return { ok: false, error: "not_found" };
    if (m.status !== "pending") return { ok: false, error: "already_decided" };
    if (action === "edit" && !(opts.text || "").trim()) return { ok: false, error: "empty_text" };
    if (!["keep", "edit", "delete"].includes(action)) return { ok: false, error: "bad_action" };
    state.lastDecision = { kind: "memory", id, before: clone(m), at: now.toISOString() };
    if (action === "keep") m.status = "kept";
    if (action === "delete") m.status = "deleted";
    if (action === "edit") { m.status = "kept"; m.editedText = opts.text.trim(); }
    log(state, "memory_" + action, id, now);
    return { ok: true, memory: m };
  }

  function undo(state, now) {
    now = now || new Date();
    const last = state.lastDecision;
    if (!last) return { ok: false, error: "nothing_to_undo" };
    if (now.getTime() - new Date(last.at).getTime() > UNDO_WINDOW_MS)
      return { ok: false, error: "undo_expired" };
    const list = last.kind === "request" ? state.requests : state.memories;
    const i = list.findIndex((x) => x.id === last.id);
    if (i < 0) return { ok: false, error: "not_found" };
    list[i] = last.before;
    state.lastDecision = null;
    log(state, "undo", last.id, now);
    return { ok: true, id: last.id, kind: last.kind };
  }

  return { seed, reset, classifyRisk, decide, planEdit, isChanged, memoryDeleteLabel,
           revoke, reviewMemory, undo, expiryDate, EXPIRIES, UNDO_WINDOW_MS };
});
