// Run: node --experimental-transform-types sandbox_test.ts   (google.ts needs transform, not just strip)
(globalThis as any).Deno ??= { env: { get: () => undefined } };   // google.ts reads its settings at import
const { parseSandboxPath, sandboxCall, sandboxResult } = await import("./sandbox.ts");
import { googleBody, normalizeFields, shapeEvent, findClashes } from "./caltime.ts";
let pass = 0, fail = 0;
const t = async (name: string, f: () => unknown) => { try { await f(); pass++; } catch (e) { fail++; console.log("FAIL", name, (e as Error).message); } };
const eq = (a: unknown, b: unknown) => { if (JSON.stringify(a) !== JSON.stringify(b)) throw new Error(`${JSON.stringify(a)} != ${JSON.stringify(b)}`); };
const rejects = async (f: () => Promise<unknown>, kind: string) => {
  try { await f(); } catch (e: any) { if (e?.kind === kind) return; throw new Error("wrong error: " + e?.kind + " " + e?.message); }
  throw new Error("did not throw");
};

// A fake database that records the call and answers like gw_sandbox_call.
function fakeDb(answer: any) {
  const calls: any[] = [];
  return { calls, rpc: async (name: string, args: any) => { calls.push({ name, args }); return typeof answer === "function" ? answer(args) : answer; } };
}

await t("list path", () => { const p = parseSandboxPath("/calendars/primary/events?timeMin=a&timeMax=b"); eq([p.id, p.query.get("timeMin")], [null, "a"]); });
await t("event path decodes id", () => eq(parseSandboxPath("/calendars/primary/events/sbx%2Dab?fields=id").id, "sbx-ab"));
await t("other paths refused", () => { try { parseSandboxPath("/users/me/calendarList"); throw new Error("no"); } catch (e: any) { eq(e.kind, "invalid"); } });
await t("nested path refused", () => { try { parseSandboxPath("/calendars/primary/events/a/instances"); throw new Error("no"); } catch (e: any) { eq(e.kind, "invalid"); } });
await t("404 is not_found", () => rejects(async () => sandboxResult({ error: 404 }), "not_found"));
await t("403 is denied", () => rejects(async () => sandboxResult({ error: 403, reason: "no approved change is running" }), "denied"));
await t("400 is invalid", () => rejects(async () => sandboxResult({ error: 400, reason: "full" }), "invalid"));
await t("delete returns null like Google's 204", () => eq(sandboxResult({ deleted: true }), null));

await t("list goes to the database with the range", async () => {
  const db = fakeDb({ data: { timeZone: "Asia/Dubai", items: [] }, error: null });
  const call = sandboxCall(db, "tok");
  const q = new URLSearchParams({ timeMin: "2026-12-14T00:00:00.000Z", timeMax: "2026-12-15T00:00:00.000Z", fields: "items(id)" });
  eq(await call("GET", "/calendars/primary/events?" + q), { timeZone: "Asia/Dubai", items: [] });
  eq(db.calls[0], { name: "gw_sandbox_call", args: { p_token: "tok", p_method: "GET", p_event_id: null,
    p_from: "2026-12-14T00:00:00.000Z", p_to: "2026-12-15T00:00:00.000Z", p_body: null, p_exec: null } });
});
await t("a list needs a range", () => rejects(() => sandboxCall(fakeDb({ data: {}, error: null }), "tok")("GET", "/calendars/primary/events"), "invalid"));
await t("a write passes the execution and Google's body", async () => {
  const db = fakeDb({ data: { id: "sbx1" }, error: null });
  const set = normalizeFields({ start: "2026-12-14T10:30", end: "2026-12-14T11:00" }, true);
  await sandboxCall(db, "tok")("PATCH", "/calendars/primary/events/sbx1?fields=id,htmlLink", googleBody(set), "exec-1");
  const a = db.calls[0].args;
  eq([a.p_method, a.p_event_id, a.p_exec, a.p_body.start.dateTime, a.p_body.start.timeZone], ["PATCH", "sbx1", "exec-1", "2026-12-14T10:30:00", "Asia/Dubai"]);
});
await t("a database error reads as down", () => rejects(() => sandboxCall(fakeDb({ data: null, error: { message: "x" } }), "tok")("GET", "/calendars/primary/events/sbx1"), "down"));
await t("sandbox events shape and clash like Google's", () => {
  const items = [
    { id: "a", summary: "Team sync", start: { dateTime: "2026-12-14T05:30:00Z", timeZone: "Asia/Dubai" }, end: { dateTime: "2026-12-14T06:30:00Z", timeZone: "Asia/Dubai" }, organizer: { self: false } },
    { id: "b", summary: "Call with supplier", start: { dateTime: "2026-12-14T06:00:00Z", timeZone: "Asia/Dubai" }, end: { dateTime: "2026-12-14T06:30:00Z", timeZone: "Asia/Dubai" }, organizer: { self: true } },
  ].map(shapeEvent);
  eq(findClashes(items).map((c) => [c.a, c.b, c.overlap_minutes]), [["a", "b", 30]]);
});
console.log(`${pass} passed, ${fail} failed`);
if (fail) throw new Error("tests failed");
