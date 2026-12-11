# KIFAA agent (Claude Managed Agents)

KIFAA runs as a Claude Managed Agent (Claude Opus 5.5, medium effort). Its only tools are the
KIFAA Trust Gateway MCP server (`kifaa-mcp` in the "KIFAA multi-user" Supabase project). It has no
shell, file or web tools, and its environment can reach only that server.

| File | What it is |
|---|---|
| `system_prompt.md` | The single-agent version of `../KIFAA_system_prompt.md`: KIFAA performs the six specialist roles itself. Google Maps is marked as not connected. |
| `setup.ts` | Creates the environment and agent once (IDs go to `kifaa-ids.json`). Re-run after editing the prompt to publish a new agent version. |
| `conversation.ts` | What the app's backend calls: `startConversation`, `sendTurn`, `endConversation`. |
| `test-conversation.ts` | Drives a test conversation turn by turn. |

## Per-conversation flow (app backend)

1. The signed-in user's app calls Supabase `start_agent_session(p_anthropic_session_id, p_channel)`
   with their own Supabase session. The Anthropic session doesn't exist yet, so pass a placeholder
   such as `"pending"` (the column is required). Keep the returned `agent_token` on the server only.
2. `startConversation(agentToken)` puts the token in a new vault as a static bearer credential for
   the `kifaa-mcp` URL and starts a session with a $3 spending cap (`SESSION_BUDGET_CENTS` in `config.ts`).
   Anthropic adds the token to gateway calls; the agent never sees it.
3. `sendTurn(sessionId, text)` sends one user message and returns KIFAA's reply.
4. When the conversation ends: `endConversation(...)` deletes the vault and token, and the app calls
   Supabase `end_agent_session()` so the token is revoked even if a copy survives.

Conversation history stays in the Anthropic workspace until the session is deleted.

## Running

```bash
ant auth login   # or set ANTHROPIC_API_KEY
npm install
npm run setup
```
