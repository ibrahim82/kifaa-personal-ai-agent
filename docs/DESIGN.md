# KIFAA Trust Gateway: design

The system prompt tells KIFAA what it must not do. This gateway makes the database refuse those things even if the model or the agent code gets them wrong.

## Files

| File | What it is |
|---|---|
| `supabase/migrations/20261210120000_kifaa_trust_gateway.sql` | Tables, row-level security, app functions, gateway functions, privileges |
| `supabase/functions/kifaa-gateway/index.ts` | The edge function the agent calls. It whitelists the tools and holds no privileges of its own |
| `supabase/tests/kifaa_gateway_test.sql` | About 50 checks covering isolation, memories, consent, simulation, audit and privileges. Rolls itself back |

## Two callers, kept apart

```
 User's app ── Supabase Auth JWT ──► PostgREST ──► public tables (RLS: own rows only)
                                                  └► public.approve_consent / deny / revoke
                                                  └► public.review_memory
                                                  └► public.start_agent_session ──► agent token (shown once)
                                                                                         │
 KIFAA agent runtime ── agent token ──► kifaa-gateway edge function ──► gateway.* functions
                                         (role kifaa_gateway: EXECUTE on gateway.* only, no table access)
```

- **The app** signs in normally. Row-level security limits it to the user's own rows. Only the app can approve or deny consent, confirm memories, and start or end agent sessions.
- **The agent** never holds a Supabase login. When a conversation starts, the app mints an agent session token. It's random, valid for 12 hours, and only its hash is stored. The token goes to the agent runtime. Every gateway function works out the user from that token, and none of them accepts a user id. That makes §0's "no gateway tool takes a user_id from you" a database fact.
- The edge function connects as a login role whose only privilege is calling `gateway.*`. A bug in the function can't read tables directly, and it can't reach any user's rows without that user's token.

## How each prompt rule is enforced

| Prompt rule | Enforced by |
|---|---|
| §0: one user per session; never mix users | The token resolves to one user inside the database. RLS on every table. Tasks can only link to the same user's goals (composite foreign key) |
| §0: no gateway tool takes a user_id | No gateway function has a user-id parameter, and the edge function rejects unknown arguments |
| §0, §12: save a goal only after the user confirms it in their own words | `upsert_goal` refuses an empty `user_wording` and stores the wording with the goal |
| §0, §7: memories stay pending until the user confirms them in the app | The agent can only insert `pending`. Only `public.review_memory`, which needs the user's app login, confirms. `get_user_context` returns confirmed memories only |
| §7: no sensitive memories | Partly enforced. Categories are a fixed, low-sensitivity list and content is capped at 500 characters. The database can't read the text itself (see Gaps) |
| §5.2–5.3: consult Trust and Consent; BLOCK is final | `create_consent_request` requires an assessment with ALLOW or ASK_USER. It refuses BLOCK and audits the refusal |
| §5.4–5.6: a pending request isn't approval; verify through the gateway | The status starts as `pending`. Only the user's app can approve. `get_consent_status` returns a `decision_id` only when the request is approved and unexpired |
| §5.7–5.9: only a gateway decision_id counts | `execute_simulated_action` accepts only an approved `consent_requests.id` belonging to the same user. The Trust Agent's `assessment_id` is stored as a record only |
| §5: changed parameters void the approval | The database computes the parameter hash. Parameters are frozen once created. Approval must quote the hash the app displayed, and execution must send parameters with the same hash |
| §5: denied, expired or revoked means stop | Status changes are limited by a trigger. Expired requests are marked `expired` when checked, and an approval can be used once (`consumed`) |
| §5: no batching under one consent | One consent covers one action: the `action_executions.consent_id` is unique |
| §6: simulation mode | `action_executions.mode` can only be `'simulation'`. Real execution needs a new, reviewed migration. Every simulated result says nothing was sent, booked, set or paid |
| §5.10, §9: audit evidence; don't claim unconfirmed results | Every write and every refusal is logged in `audit_log`, which can't be edited, deleted or truncated |
| §0: deleting data happens in the app's settings | The app can delete its own memories, summaries, goals, tasks and places through RLS |

## Setup (when you're ready)

1. Use a dedicated Supabase project for KIFAA, not one shared with Eduflow or Rafiq.
2. Apply the migration.
3. Create the gateway login role yourself. Run this in the SQL editor so the password stays out of git:
   ```sql
   create role kifaa_gateway_svc login password '<long random password>' in role kifaa_gateway;
   ```
4. Store its pooler connection string as the function secret `KIFAA_GATEWAY_DB_URL`. The format is `postgresql://kifaa_gateway_svc.<project-ref>:<password>@<pooler-host>:6543/postgres`.
5. Deploy the edge function with `supabase functions deploy kifaa-gateway --no-verify-jwt`. The agent token isn't a Supabase JWT, so the function checks it itself.
6. Run `supabase/tests/kifaa_gateway_test.sql` as `postgres`. It ends with a deliberate error whose message lists PASS or FAIL for each check, and nothing is kept.

## What the app must do

- Call `start_agent_session(channel)` when a conversation opens, and pass the token to the agent runtime only, never to the browser's logs or storage. Call `end_agent_sessions()` on sign-out.
- On the approval screen, show the request's `summary`, `params`, cost, deadline and risk notes. Send back the `params_hash` you displayed with `approve_consent(id, params_hash)`.
- For gaze or pointer users, only an explicit Confirm selection should call `approve_consent` (§14).

## Gaps: rules the database can't enforce

1. **The trust assessment is supplied by the agent.** The agent could fabricate an ALLOW. To harden this, let the Trust and Consent Agent write its assessment through its own credential, or sign it, and verify that in `create_consent_request`.
2. **Sensitive text in memories and summaries.** The database can limit categories and length but can't understand content. Consider a classifier in the edge function before `propose_memory` and `save_session_summary`.
3. **Rate limits.** Only pending memories are capped (50). Add per-token request limits at the edge.
4. **Audit retention.** The audit log outlives account deletion on purpose. Decide a retention period that fits the privacy law you operate under, and write the purge job as a reviewed migration.
5. **Google Maps** calls don't pass through this gateway. The minimal-data rules in §15 remain prompt-only.
6. **Untested here.** No Postgres was available locally, so the SQL and the edge function have been reviewed but not run. Run the test script before relying on any of this.
