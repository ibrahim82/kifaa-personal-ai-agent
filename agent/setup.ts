// One-time setup (re-run to push prompt or config changes).
// Creates the KIFAA environment, the Action Execution sub-agent and the KIFAA coordinator the first time
// and records their IDs in kifaa-ids.json; later runs update the same agents, which makes new versions.
//
// Split of duties:
//  - KIFAA (coordinator, Claude Opus 5.5) has every gateway tool except the two execution tools.
//  - KIFAA Action Execution (Claude Haiku 5.5) has only get_consent_status, execute_simulated_action and
//    execute_calendar_change (real changes to the user's own Google Calendar, after approval),
//    and sees only the task KIFAA sends it, never the conversation.
// Both reach the gateway with the conversation's own token (the session's vault), so a sub-agent can
// only ever reach the same user's data.
import Anthropic from "@anthropic-ai/sdk";
import { existsSync, readFileSync, writeFileSync } from "node:fs";
import { IDS_FILE, KIFAA_MCP_URL } from "./config.ts";

const client = new Anthropic();
const read = (f: string) => readFileSync(new URL(f, import.meta.url), "utf8");

const kifaaServer = [{ type: "url" as const, name: "kifaa", url: KIFAA_MCP_URL }];

const executorConfig = {
  name: "KIFAA Action Execution",
  description:
    "Runs exactly one already-approved KIFAA action: for real if it is a change to the user's own Google Calendar, otherwise as a simulation. Send it the request_id, the gateway decision_id and the exact approved parameters; it re-checks the approval with the gateway, runs it once and reports the gateway's outcome. Never send it anything that get_consent_status has not shown as approved.",
  model: { id: "claude-haiku-5-5", effort: "low" as const },
  system: read("./executor_prompt.md"),
  mcp_servers: kifaaServer,
  tools: [
    {
      type: "mcp_toolset" as const,
      mcp_server_name: "kifaa",
      // Allowlist: every other gateway tool is off for this agent.
      default_config: { enabled: false, permission_policy: { type: "always_allow" as const } },
      configs: [
        { name: "get_consent_status", enabled: true },
        { name: "execute_simulated_action", enabled: true },
        { name: "execute_calendar_change", enabled: true },
      ],
    },
  ],
};

function coordinatorConfig(executor: { id: string; version: number }) {
  return {
    name: "KIFAA",
    description:
      "KIFAA (كفاءة): personal planning agent. Works through the KIFAA Trust Gateway MCP server; simulation mode, except approved changes to the user's own Google Calendar.",
    model: { id: "claude-opus-5-5", effort: "medium" as const },
    system: read("./system_prompt.md"),
    mcp_servers: kifaaServer,
    // Only the gateway's tools, minus execution (that belongs to the Action Execution agent).
    // No sandbox tools (bash, files, web). The gateway enforces consent, so calls run without a pause.
    tools: [
      {
        type: "mcp_toolset" as const,
        mcp_server_name: "kifaa",
        // Allowlist, like the executor: a future gateway tool is OFF for the coordinator
        // until it is reviewed and added here. Execution tools are deliberately absent.
        default_config: { enabled: false, permission_policy: { type: "always_allow" as const } },
        configs: [
          { name: "compare_listings", enabled: true },
          { name: "create_consent_request", enabled: true },
          { name: "delete_comparison", enabled: true },
          { name: "get_consent_status", enabled: true },
          { name: "get_recent_summaries", enabled: true },
          { name: "get_travel_status", enabled: true },
          { name: "get_user_context", enabled: true },
          { name: "list_calendar_events", enabled: true },
          { name: "list_comparisons", enabled: true },
          { name: "list_goals", enabled: true },
          { name: "list_tasks", enabled: true },
          { name: "open_comparison", enabled: true },
          { name: "propose_calendar_change", enabled: true },
          { name: "propose_memory", enabled: true },
          { name: "record_listing_feedback", enabled: true },
          { name: "save_comparison", enabled: true },
          { name: "save_session_summary", enabled: true },
          { name: "search_listings", enabled: true },
          { name: "set_compare_preferences", enabled: true },
          { name: "set_traffic_default", enabled: true },
          { name: "upsert_goal", enabled: true },
          { name: "upsert_task", enabled: true },
        ],
      },
    ],
    multiagent: {
      type: "multiagent_20261001" as const,
      subagents: {
        type: "enabled" as const,
        predefined_agents: [{ type: "agent" as const, id: executor.id, version: executor.version }],
        inline_agents: { type: "disabled" as const }, // only the listed agent; no ad-hoc copies
      },
      workflows: { type: "disabled" as const },
    },
  };
}

type Ids = {
  environment_id: string;
  agent_id: string;
  agent_version: number;
  executor_agent_id?: string;
  executor_agent_version?: number;
};
let ids: Ids | null = existsSync(IDS_FILE) ? JSON.parse(readFileSync(IDS_FILE, "utf8")) : null;

if (!ids) {
  const environment = await client.beta.environments.create({
    name: "kifaa",
    config: {
      type: "cloud",
      // Deny-by-default egress; only the agents' declared MCP server is reachable.
      networking: { type: "limited", allow_mcp_servers: true },
    },
  });
  ids = { environment_id: environment.id, agent_id: "", agent_version: 0 };
  console.log(`Created environment ${environment.id}`);
}

// 1. The Action Execution sub-agent.
if (!ids.executor_agent_id) {
  const ex = await client.beta.agents.create(executorConfig as any);
  ids.executor_agent_id = ex.id;
  ids.executor_agent_version = ex.version;
  console.log(`Created Action Execution agent ${ex.id} (version ${ex.version})`);
} else {
  const ex = await client.beta.agents.update(ids.executor_agent_id, {
    ...executorConfig,
    version: ids.executor_agent_version,
  } as any);
  console.log(`Action Execution agent ${ex.id}: version ${ids.executor_agent_version} -> ${ex.version}`);
  ids.executor_agent_version = ex.version;
}

// 2. The KIFAA coordinator, pinned to that executor version.
const coord = coordinatorConfig({ id: ids.executor_agent_id!, version: ids.executor_agent_version! });
if (!ids.agent_id) {
  const agent = await client.beta.agents.create(coord as any);
  ids.agent_id = agent.id;
  ids.agent_version = agent.version;
  console.log(`Created agent ${agent.id} (version ${agent.version})`);
} else {
  const agent = await client.beta.agents.update(ids.agent_id, { ...coord, version: ids.agent_version } as any);
  console.log(`Agent ${agent.id}: version ${ids.agent_version} -> ${agent.version}`);
  ids.agent_version = agent.version;
}

writeFileSync(IDS_FILE, JSON.stringify(ids, null, 2) + "\n");
