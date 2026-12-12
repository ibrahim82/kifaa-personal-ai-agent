# KIFAA reliability & safety bench

What we claim, how it is checked, and what is **not** yet verified. Status key:
**Test** = automated check in this repo · **Code** = verified by reading the
enforcing code · **Live** = needs the deployed project / a real account to confirm.

## Automated logic tests (run anywhere, no database)

```bash
for f in supabase/functions/kifaa-mcp/caltime_test.ts \
         supabase/functions/kifaa-mcp/rank_test.ts \
         supabase/functions/kifaa-watcher/decide_test.ts \
         supabase/functions/kifaa-brief/brief_test.ts \
         supabase/functions/kifaa-watcher/proactive_test.ts; do
  node --experimental-strip-types --no-warnings "$f" || exit 1
done
node --experimental-transform-types --no-warnings supabase/functions/kifaa-mcp/sandbox_test.ts
```

Latest run (2026-12-12): **174 checks, all passing** — calendar time maths 51
(Dubai/London DST, rollover dates incl. month 13 and hour 25, repeats, clash
detection, stored-parameter tamper checks), place ranking 29 (Bayesian rating,
free places, Arabic cuisine/sensitive terms), travel-alert decisions 21
(leave-by, worse/late thresholds, message caps), morning brief 24 (clashes,
leave-by, English/Arabic composition, suggestion facts carry no addresses),
proactive suggestions 36 (which meeting may move, free-slot search, never
someone else's meeting or one starting too soon, Telegram button data within
64 bytes, English/Arabic text, the copies used by the watcher and the brief
are identical), sample calendar 13 (paths, error mapping, approvals passed
through, Google-shaped events clash the same way).

## Database tests (SQL, roll themselves back)

New in this round, run against a local Postgres 16 with stand-ins for the base
tables the live project defines (see gaps): two-tap approvals
`supabase/tests/kifaa_proactive_test.sql` (29 checks), guest accounts
`supabase/tests/kifaa_guest_test.sql` (62 checks), pilot impact
`supabase/tests/kifaa_impact_test.sql` (23 checks), all passing. Run each in the
SQL editor after its migration; the final error message is the report.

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
| 9 | Judge/demo account reset | Only demo accounts can reset, only their own data, rate-limited 1/minute; nightly reset 03:07 Dubai | Code; not in SQL tests; the shared judge account keeps its calendar/Telegram across resets |
| 9b | Guest accounts ("Try the real agent") | Each visitor gets their own account; only a fresh anonymous visit can become one; 40 new guests an hour; 10 chats a day; no Telegram, Google Calendar or page search; the sample calendar changes only through an approved, running execution of that exact change; erased after 24 h with conversations queued for deletion at Anthropic | Test: `kifaa_guest_test.sql` (62 checks); Live to confirm anonymous sign-in and the hourly clean-up |
| 13 | KIFAA suggests a change by itself (leave-by alert, morning brief) | Only a time change to the user's own meeting; at most 4 a day and one open per event; two taps (Approve, then Yes) from the linked Telegram chat; the tapped button must match the request and its parameter hash; expired or used requests refuse; nothing moves before the second tap | Test: `proactive_test.ts` (36) and `kifaa_proactive_test.sql` (29); Live to confirm with a real Telegram chat |
| 14 | Impact numbers on the public page | Counts only, from an hourly cache; hidden below 5 participants; admins, the judge account and guests excluded; visitors cannot run the counting queries | Test: `kifaa_impact_test.sql` (23 checks) |
| 10 | Cost runaway | $3 cap per conversation enforced at Anthropic session creation; daily conversation limit and shared Places daily cap in the DB | Code; Live to confirm caps trip as expected |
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
  fresh clone. The three new SQL tests were run against stand-ins for the base
  tables, so they should be run once more in the live project after the
  migrations are applied. Logic tests above run anywhere.
- **Guest accounts and page search.** Guests can't use page search, but the
  agent's own place lookups in a guest chat still count against the shared
  daily Places cap.
