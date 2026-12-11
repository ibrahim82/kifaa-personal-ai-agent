// Shared settings for the KIFAA Managed Agent.
export const KIFAA_MCP_URL =
  "https://xbcaspaikjeovemvnhgm.supabase.co/functions/v1/kifaa-mcp";

// IDs written by setup.ts. The app reads them; it never creates agents itself.
export const IDS_FILE = new URL("./kifaa-ids.json", import.meta.url);

// Hard spend cap for each conversation, in US cents (list prices). "300" = $3.00.
export const SESSION_BUDGET_CENTS = "300";
