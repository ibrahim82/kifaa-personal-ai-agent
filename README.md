# KIFAA | كفاءة — personal AI agent

**KIFAA gets you there on time, without double bookings, and never acts without asking.**

It is a bilingual (Arabic and English) personal agent for people in Dubai who live by their calendar and drive
between meetings, and for people who can't easily type: everything works by voice, by eye gaze or with one switch.

Entry for the Dubai Chambers "Create AI Agents" championship, category Best Personal AI Agent.

- Live app: https://ibrahim82.github.io/kifaa-approvals/
- Privacy policy: https://ibrahim82.github.io/kifaa-approvals/privacy.html

## A day with KIFAA

Mariam (sample persona) is a project manager who drives from Dubai Internet City to client meetings across town.

1. **07:00, the morning brief on Telegram.** Today's events and when to leave for each. Right after it, one
   problem it found: the 10:00 supplier call sits inside the 09:30 team sync. Should it move to 10:30?
   **Approve** / **Not now**.
2. **Two taps.** Mariam taps Approve, then **Yes, move it**. KIFAA moves the call to 10:30 in her real Google
   Calendar and edits the message to say it's done. Nothing moved before the second tap.
3. **15:10, traffic gets worse.** The watcher sees she must leave by 15:20 for the 16:00 dentist, and the
   15:00 budget review is in the way. It sends the leave-by time and offers to move the review to 17:00, with the
   same two-tap approval.
4. **In the app, by voice or in Arabic.** "Compare dinner spots near Kite Beach" or "Is this message a scam?"
   KIFAA reads, plans and compares on its own, and asks before anything is changed, sent or shared.

**The agent loop:** it notices (traffic, clashes), plans (leave-by time, a free slot that doesn't clash),
asks (a consent request bound to the exact change), acts once (the approval is used up before Google is called),
and reports (every step is in the audit log, without message content).

## How it fits together

```
 Browser (web/index.html, GitHub Pages)
   │  Supabase sign-in
   ├──► Supabase database (row-level security: each user sees only their own rows)
   └──► kifaa-chat edge function ──► Claude Managed Agents (KIFAA agent, Claude Opus 5.5)
                                           │ per-conversation token, stored only in an Anthropic vault
                                           ▼
                                   kifaa-mcp edge function (the agent's only tools)
                                           │
                     Supabase database ◄───┴───► Google Calendar, Google Maps Routes / Places
 Scheduled: kifaa-watcher (traffic alerts) and kifaa-brief (morning brief) ──► Telegram
```

Safety is enforced in the database, not only in the prompt: every protected action needs a consent request the
user approves on the page; the server decides the risk level; nothing outside KIFAA happens except approved
changes to the user's own Google Calendar; every tool call is audited without storing message content.

## Folders

| Folder | What it is |
|---|---|
| `agent/` | Managed Agents setup: `system_prompt.md` (the live single-agent prompt), `executor_prompt.md`, `setup.ts` (publishes a new agent version; `npm run setup`), conversation helpers. `kifaa-ids.json` holds agent and environment IDs (not secrets). |
| `prompts/` | The original full KIFAA prompt with six specialist roles. |
| `supabase/migrations/` | Database changes, named by the version applied to the live project. |
| `supabase/functions/` | Edge functions: `kifaa-mcp` (agent tools), `kifaa-chat`, `kifaa-calendar` (Google OAuth), `kifaa-watcher`, `kifaa-brief`, `kifaa-compare`, `kifaa-admin`. |
| `supabase/tests/` | SQL test scripts; each rolls itself back. Deno tests sit next to the functions (`*_test.ts`). |
| `web/` | The approval and chat page (single HTML file) and privacy policy. Deployed from the separate public repo `ibrahim82/kifaa-approvals`. |
| `docs/` | Gateway design notes, the demo video script, and the pilot invite message and tester guide. |
| `legacy/` | The first single-user trust gateway, kept for reference. |

## Notes

- The migrations were applied on top of an existing Supabase project, so they do not build the database from an
  empty one. The live project is the source of truth for the schema.
- No keys are stored here. Secrets (Anthropic API key, Google OAuth client, Google Maps key, Telegram bot token)
  live as Supabase edge function secrets. The Supabase publishable key in `web/index.html` is public by design.
- Run the logic tests as in `docs/BENCH.md` (Node 22, no database needed).

## Deploying this branch

Nothing here is live until it is deployed. In order:

1. Apply the migrations `20261212100000_kifaa_proactive_approvals.sql`, `20261212110000_kifaa_guest_mode.sql` and
   `20261212120000_kifaa_impact.sql`.
2. In Supabase Auth settings, turn on **anonymous sign-ins** (needed for Try the real agent). Consider turning
   on CAPTCHA for anonymous sign-ins too; the database already allows at most 40 new guests an hour.
3. Deploy the edge functions `kifaa-watcher`, `kifaa-brief`, `kifaa-mcp` and `kifaa-compare`.
4. Re-run the Telegram webhook setup, so Telegram sends button taps (`callback_query`):
   `select public.kifaa_watcher_call('{"action":"setup_telegram"}');`
5. Publish `web/index.html` and `web/privacy.html` to the public `kifaa-approvals` repo.

## For judges

**Try it in one tap.** On the live app, **Try the real agent** opens the full signed-in app in a private guest
account for 24 hours: the real agent, sample data, and a sample calendar with a planned clash. Ask "Check my
calendar today" and approve the fix; the sample calendar on the page shows what changed. No sign-up, nothing
leaves KIFAA (Telegram and Google Calendar are off for guests), and the account is erased after 24 hours. The
judge test account in the submission adds a real demo Google Calendar and Telegram, so you can see the two-tap
approvals arrive on a phone. The no-sign-in demo on the page walks through the approval flow with sample data.

**Safety model.** The database, not the prompt, is the boundary: every protected action needs a consent request
the user approves (in the app, or with two taps on Telegram for a suggestion KIFAA made); the server trust policy
decides risk and BLOCKs account changes, data deletion, sensitive or excessive-scope sharing, and large payments;
approvals bind to a hash of the exact parameters and execute once; memories stay pending until the user confirms
them; every decision and refusal is audited. Nothing outside KIFAA happens except approved changes to the user's
own Google Calendar; payments, messages and bookings stay simulated. The agent's only tools are the `kifaa-mcp`
gateway; it has no shell, files or web access, and its per-conversation token is held in a vault the agent never
sees. A separate executor agent, with only the three execution/status tools, runs approved actions. KIFAA offers
at most 4 suggestions a day, and only to move one of your own meetings.

**Impact.** The landing page shows what KIFAA has done for pilot participants, as counts only: leave-by messages,
calendar changes made after approval, problems it spotted first and the share accepted, minutes saved (from the
weekly check-in), approval rate, safety stops, and voice or gaze use. It appears once at least 5 people are in
the pilot; admins, the judge account and guests are never counted.

**Evidence.** 174 automated logic checks pass (calendar maths, ranking, travel-alert decisions, morning brief,
proactive suggestions, the sample calendar). SQL test scripts cover cross-user isolation, consent integrity,
privilege boundaries, two-tap approvals, guest accounts and the impact counts, and roll themselves back. See
`docs/BENCH.md` for commands, the safety-scenario table and the honest gaps list.

**Planned pricing** (pilot estimates, not yet charged): Personal AED 29/month, Family AED 49/month, Care provider
AED 39 per person/month. Payers: the user, their family, or a care provider.

**Roadmap.** Commit a base-schema/policy dump so isolation is verifiable from source; scope and rate-limit agent
tokens; server-rendered approval summaries; consent for privacy opt-in changes; then real execution for
messaging and booking behind the same consent gateway.
