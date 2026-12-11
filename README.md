# KIFAA | كفاءة — personal AI agent

KIFAA is a bilingual (Arabic and English) personal assistant that plans your day, tracks traffic to your
appointments, manages your Google Calendar with your approval, compares restaurants and hotels, and sends a
morning brief and travel alerts on Telegram. It is built for accessibility: voice input and read-aloud,
plain-language mode, display settings, and a gaze/switch mode for people who use eye trackers or a single switch.

Entry for the Dubai Chambers "Create AI Agents" championship, category Best Personal AI Agent.

- Live app: https://ibrahim82.github.io/kifaa-approvals/
- Privacy policy: https://ibrahim82.github.io/kifaa-approvals/privacy.html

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
| `docs/` | Gateway design notes and the demo video script. |
| `legacy/` | The first single-user trust gateway, kept for reference. |

## Notes

- The migrations were applied on top of an existing Supabase project, so they do not build the database from an
  empty one. The live project is the source of truth for the schema.
- No keys are stored here. Secrets (Anthropic API key, Google OAuth client, Google Maps key, Telegram bot token)
  live as Supabase edge function secrets. The Supabase publishable key in `web/index.html` is public by design.
- Run the logic tests with `deno test supabase/functions/kifaa-mcp/caltime_test.ts` (and the other `*_test.ts` files).
