// Runtime helpers for the app's backend: one KIFAA conversation = one Managed Agents session.
//
// Per-conversation token flow:
//   1. The signed-in user's app calls Supabase `start_agent_session(...)` and gets a fresh
//      agent_token (valid 12 h, revocable). Only the backend sees it.
//   2. startConversation() stores that token in a new vault as a static bearer credential for
//      the kifaa-mcp URL. Anthropic injects it into MCP calls; the agent never sees the token.
//   3. endConversation() deletes the vault (purging the token). The app also calls Supabase
//      `end_agent_session()` so the token stops working even if a copy survives somewhere.
import Anthropic from "@anthropic-ai/sdk";
import { readFileSync } from "node:fs";
import { IDS_FILE, KIFAA_MCP_URL, SESSION_BUDGET_CENTS } from "./config.ts";

export const client = new Anthropic();

function ids(): { environment_id: string; agent_id: string; agent_version: number } {
  return JSON.parse(readFileSync(IDS_FILE, "utf8"));
}

export type Conversation = { sessionId: string; vaultId: string };

export async function startConversation(agentToken: string, title = "KIFAA conversation"): Promise<Conversation> {
  if (!/^[0-9a-f]{64}$/.test(agentToken)) throw new Error("agent token must be 64 hex characters");
  const { environment_id, agent_id, agent_version } = ids();

  // One vault per conversation, so ending it deletes exactly this token.
  const vault = await client.beta.vaults.create({ display_name: title });
  try {
    await client.beta.vaults.credentials.create(vault.id, {
      display_name: "KIFAA gateway token",
      auth: { type: "static_bearer", mcp_server_url: KIFAA_MCP_URL, token: agentToken },
    });
    const session = await client.beta.sessions.create({
      agent: { type: "agent", id: agent_id, version: agent_version },
      environment_id,
      vault_ids: [vault.id],
      title,
      budget: { type: "limit", max_list_cost: { amount: SESSION_BUDGET_CENTS, currency: "USD" } },
    });
    return { sessionId: session.id, vaultId: vault.id };
  } catch (err) {
    await client.beta.vaults.delete(vault.id).catch(() => {});
    throw err;
  }
}

export type TurnResult = {
  text: string;
  toolCalls: { name: string; input: unknown; isError?: boolean }[];
  stopReason: string;
  errors: string[];
};

// Sends one user message and waits until KIFAA finishes its reply.
export async function sendTurn(
  sessionId: string,
  text: string,
  onText: (chunk: string) => void = () => {},
): Promise<TurnResult> {
  const result: TurnResult = { text: "", toolCalls: [], stopReason: "", errors: [] };
  // Stream first, then send, so no early event is missed.
  const stream = await client.beta.sessions.events.stream(sessionId);
  await client.beta.sessions.events.send(sessionId, {
    events: [{ type: "user.message", content: [{ type: "text", text }] }],
  });

  let sawRunning = false;
  for await (const event of stream as AsyncIterable<any>) {
    switch (event.type) {
      case "session.status_running":
        sawRunning = true;
        break;
      case "agent.message":
        for (const block of event.content ?? []) {
          if (block.type === "text") {
            result.text += block.text;
            onText(block.text);
          }
        }
        break;
      case "agent.mcp_tool_use":
        result.toolCalls.push({ name: event.name, input: event.input });
        if (event.evaluated_permission === "ask") {
          // The toolset is always_allow, so this shouldn't happen. If it does, refuse:
          // nobody is reviewing tool calls one by one.
          await client.beta.sessions.events.send(sessionId, {
            events: [{ type: "user.tool_confirmation", tool_use_id: event.id, result: "deny" }],
          });
        }
        break;
      case "agent.mcp_tool_result":
        if (event.is_error && result.toolCalls.length) result.toolCalls[result.toolCalls.length - 1].isError = true;
        break;
      case "session.error":
        result.errors.push(JSON.stringify(event.error ?? event));
        break;
      case "session.status_idle":
        // An idle left over from before this message arrived doesn't end the turn.
        if (!sawRunning && event.stop_reason?.type === "end_turn") break;
        if (event.stop_reason?.type === "requires_action") break; // waiting on a confirmation we sent
        result.stopReason = event.stop_reason?.type ?? "idle";
        return result;
      case "session.status_terminated":
        result.stopReason = "terminated";
        return result;
    }
  }
  result.stopReason = "stream_closed";
  return result;
}

// Ends the conversation on the Anthropic side: deletes the vault and its token.
// The session's history stays in your Anthropic workspace until you delete the session.
export async function endConversation(conv: Conversation): Promise<void> {
  await client.beta.vaults.delete(conv.vaultId);
}

export async function listCost(sessionId: string): Promise<string> {
  const s: any = await client.beta.sessions.retrieve(sessionId);
  const c = s.usage?.list_cost;
  return c ? `$${(Number(c.amount) / 100).toFixed(2)} ${c.currency}` : "unknown";
}
