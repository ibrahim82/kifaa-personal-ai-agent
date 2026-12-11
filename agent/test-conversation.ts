// Drives a test conversation one turn at a time, so the database can be checked between turns.
//   KIFAA_AGENT_TOKEN=<64 hex> npm run test-conversation -- start
//   npm run test-conversation -- say "Hi KIFAA, what tasks do I have?"
//   npm run test-conversation -- end
import { existsSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { endConversation, listCost, sendTurn, startConversation, type Conversation } from "./conversation.ts";

const STATE = new URL("./.test-state.json", import.meta.url);
const [cmd, ...rest] = process.argv.slice(2);
const load = (): Conversation => JSON.parse(readFileSync(STATE, "utf8"));

if (cmd === "start") {
  if (existsSync(STATE)) throw new Error("a test conversation is already open; run `end` first");
  const token = process.env.KIFAA_AGENT_TOKEN ?? "";
  const conv = await startConversation(token, "KIFAA test conversation");
  writeFileSync(STATE, JSON.stringify(conv));
  console.log(`Started session ${conv.sessionId}`);
} else if (cmd === "say") {
  const conv = load();
  const r = await sendTurn(conv.sessionId, rest.join(" "));
  console.log("KIFAA:", r.text.trim());
  console.log("Tool calls:", JSON.stringify(r.toolCalls, null, 1));
  if (r.errors.length) console.log("Errors:", r.errors);
  console.log(`Stop: ${r.stopReason} | spent so far: ${await listCost(conv.sessionId)}`);
} else if (cmd === "end") {
  const conv = load();
  console.log(`Final spend: ${await listCost(conv.sessionId)}`);
  await endConversation(conv);
  rmSync(STATE);
  console.log("Vault and token deleted.");
} else {
  console.log("usage: start | say <text> | end");
}
