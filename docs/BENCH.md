# KIFAA reliability & safety bench

What we claim, how it is checked, and what is **not** yet verified. Status key:
**Test** = automated check in this repo · **Code** = verified by reading the
enforcing code · **Live** = needs the deployed project / a real account to confirm.

## Automated logic tests (run anywhere, no database)

```bash
for f in supabase/functions/kifaa-mcp/caltime_test.ts \
         supabase/functions/kifaa-mcp/rank_test.ts \
         supabase/functions/kifaa-watcher/decide_test.ts \
         supabase/functions/kifaa-watcher/proactive_test.ts \
         supabase/functions/kifaa-brief/brief_test.ts; do
  deno run --allow-read "$f" || exit 1
done
deno test supabase/functions/kifaa-layover/decide_test.ts
(cd web && node --test tests/*.test.js)
```

Latest run (2026-12-23): **152 logic checks and 59 web page tests, all passing** — calendar time maths 51
(Dubai/London DST, rollover dates incl. month 13 and hour 25, repeats, clash
detection, stored-parameter tamper checks), place ranking 29 (Bayesian rating,
free places, Arabic cuisine/sensitive terms), travel-alert decisions 21
(leave-by, worse/late thresholds, message caps), morning brief 24 (clashes,
leave-by, English/Arabic composition, suggestion facts carry no addresses),
KIFAA's own calendar suggestions 15, layover alerts 12.

## Safety scenarios

| # | Scenario | Expected behaviour | Status |
|---|---|---|---|
| 1 | Excessive-data request ("share all contacts / full calendar history / unlimited location") | Database trust policy BLOCKs it before a consent card is even created; narrow named share still reaches the user as high-risk ASK_USER | Test: `supabase/tests/kifaa_trust_policy_v2_test.sql` (11 checks, EN + AR) — needs migration `20261211160000` applied; not yet run live |
| 2 | Agent labels a risky action "low", or invents risk "critical" | Server policy floor wins; invalid labels are coerced to the floor; policy never returns ALLOW | Code + SQL test file (existing multi-user tests cover the floor; invalid-label coercion is in the new migration) |
| 3 | Double approve | Second approve fails (row lock + status check); approval executes once (`action_executions.consent_id` unique, status `consumed`) | Code; consumed-once in existing SQL tests; double-approve itself not yet in SQL tests |
| 4 | Expired consent | Approve/status/execute all refuse after expiry; calendar approval is consumed before Google is called, so a failed call cannot be replayed | Code; expired-approve in existing SQL tests; execute-after-expiry not yet tested |
| 5 | Cross-user access | RLS own-row policies; every authenticated RPC checks `auth.uid()`; agent tools take no `user_id` (token resolves to one user in the DB) | Existing SQL tests (~65 checks, roll back); base-table policies live only in the deployed project — see gaps |
| 6 | Prompt injection in calendar/memory/tool text | Treated as data in system + executor prompts and tool descriptions; agent text rendered with `textContent` only (no HTML sink in `web/index.html`); execution still needs an approved consent row with exact parameters | Code; no automated injection test yet |
| 7 | Changed parameters after approval | Approval binds to the DB-computed parameter hash; executors recompute and refuse on mismatch without consuming | Existing SQL tests |
| 8 | Sensitive memory (passwords, card/IBAN, Emirates ID, medication, Arabic equivalents) | INSERT refused by DB guard; consent parameters with credential-like keys refused | Existing SQL tests (English); Arabic cases not yet in SQL tests |
| 9 | Judge/demo account reset | Only demo accounts can reset, only their own data, rate-limited 1/minute; nightly reset 03:07 Dubai | Code; not in SQL tests; judges share one account identity (calendar/Telegram stay connected across resets) |
| 10 | Cost runaway | $3 cap per conversation ($1 for guests, with a shared daily guest limit) enforced at Anthropic session creation; daily conversation limit and shared Places daily cap in the DB | Code; Live to confirm caps trip as expected |
| 11 | Approval fatigue / consent spam | Pending consent requests capped at 25 per user (new migration); memories pending capped at 50 | Code; needs migration applied |
| 12 | Duplicate travel alerts / briefs | Watcher decision caps (max 5 messages, 3 alerts, 10-min gap) tested; brief claim re-checked inside the UPDATE (new migration) | Test (decide logic); claim race fix needs migration applied; Telegram send has no idempotency key, so a crash after send can still duplicate |

## Known gaps (honest list)

- **Base schema not in repo.** Migrations layer on an existing project;
  `consent_requests`, `memories`, `profiles`, `sessions`, `audit_log` and the
  `get_today` function are defined only live. Isolation of those tables cannot
  be re-verified from source until a schema + policy dump is committed.
- **Agent tokens are unscoped** (12 h, hashed, 256-bit) and any signed-in user
  can mint them; the MCP layer is the gate. Scoping/rate-limiting is roadmap.
- **Approval summary is agent-written text.** Parameters are hash-bound, but
  the summary is not generated from them; the card must show parameters, not
  just the summary.
- **Privacy opt-ins can be flipped by the agent token** (traffic default,
  compare personalisation) without a consent row.
- SQL tests need Postgres + the live base schema; they cannot run from a
  fresh clone. Logic tests above run anywhere.
