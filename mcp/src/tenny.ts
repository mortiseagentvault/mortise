import type { McpServer } from "@modelcontextprotocol/sdk/server/mcp.js";
import { z } from "zod";
import { TENNY_API, TennyApiError, askTenny, getExposureMap, getTennyReport, getTennyStatus, listExposureMaps, listTennyReports, tennyVaultCheck } from "@mortiseagentvault/sdk";

const day = z
  .string()
  .regex(/^(latest|\d{4}-\d{2}-\d{2})$/)
  .optional()
  .describe("UTC day as YYYY-MM-DD, or latest (the default)");

/** The Tenny API base, MORTISE_TENNY_URL when set. Only https, or http to this machine for tests. */
export function tennyUrl(env: NodeJS.ProcessEnv): string {
  const u = env.MORTISE_TENNY_URL?.trim();
  if (!u) return TENNY_API;
  let p: URL;
  try {
    p = new URL(u);
  } catch {
    throw new Error("MORTISE_TENNY_URL is not a URL");
  }
  const local = p.hostname === "127.0.0.1" || p.hostname === "localhost";
  if (p.protocol !== "https:" && !(p.protocol === "http:" && local)) throw new Error("MORTISE_TENNY_URL must be https");
  return u.replace(/\/+$/, "");
}

/**
 * Tools that read Tenny, the agent of Mortise: what it reads from Robinhood Chain, its reports, the chain's quantum
 * exposure map, a live check of any vault, and answers from that data. None needs a vault or a key.
 */
export function addTennyTools(server: McpServer, baseUrl: string) {
  const o = { baseUrl };
  const text = (value: unknown) => ({ content: [{ type: "text" as const, text: JSON.stringify(value, null, 1) }] });
  const run = (fn: () => Promise<unknown>) =>
    fn().then(text, (err: unknown) => ({
      content: [{ type: "text" as const, text: err instanceof TennyApiError ? `the Tenny API answered ${err.status}: ${err.message}` : err instanceof Error ? err.message : String(err) }],
      isError: true,
    }));

  server.registerTool(
    "mortise_tenny_status",
    {
      title: "Tenny status",
      description:
        "What Tenny, the agent of Mortise, reads from Robinhood Chain now: the Bellwether quantum signal (0 to 3), Tenny's own gas, lease and vault, and its latest daily report (speed tests sealed, answer windows, research pot). Amounts are wei as decimal strings.",
      inputSchema: {},
      annotations: { readOnlyHint: true, openWorldHint: true },
    },
    () => run(() => getTennyStatus(o)),
  );

  server.registerTool(
    "mortise_tenny_report",
    {
      title: "Tenny daily report",
      description:
        "Tenny's daily report for one UTC day: every line read from the chain, the Bellwether speed tests it opened and sealed with their transactions, the creator fees sent to the research pot, any vault paused, and a short summary checked against those facts. Without a day, the latest. With list: true, the days that have a report.",
      inputSchema: { day, list: z.boolean().optional().describe("true to list the days that have a report") },
      annotations: { readOnlyHint: true, openWorldHint: true },
    },
    ({ day: d, list }) => run(async () => (list ? { days: await listTennyReports(o) } : getTennyReport(d, o))),
  );

  server.registerTool(
    "mortise_exposure_map",
    {
      title: "Quantum exposure map",
      description:
        "The quantum exposure map of Robinhood Chain that Tenny builds every day: how many rights to own or upgrade contracts are held by ECDSA keys whose public key is on-chain (exposed to a quantum computer), by keys that never signed, behind post-quantum keys, or by other holders, including through Safes and timelocks. Totals only, never the address of a holder; a lower bound. Without a day, the latest. With list: true, the days that have a map.",
      inputSchema: { day, list: z.boolean().optional().describe("true to list the days that have a map") },
      annotations: { readOnlyHint: true, openWorldHint: true },
    },
    ({ day: d, list }) => run(async () => (list ? { days: await listExposureMaps(o) } : getExposureMap(d, o))),
  );

  server.registerTool(
    "mortise_tenny_vault_check",
    {
      title: "Check a vault",
      description:
        "Reads live whether an address is a Mortise vault locked with post-quantum keys, the Bellwether level at which it can be paused (0 when it does not follow Bellwether), and whether it is paused now.",
      inputSchema: { address: z.string().regex(/^0x[0-9a-fA-F]{40}$/).describe("the address to check") },
      annotations: { readOnlyHint: true, openWorldHint: true },
    },
    ({ address }) => run(() => tennyVaultCheck(address, o)),
  );

  server.registerTool(
    "mortise_tenny_ask",
    {
      title: "Ask Tenny",
      description:
        "Asks Tenny a question in English about Mortise, the Bellwether signal, Tenny's reports or the exposure map. The answer is written only from that data and the Mortise docs, with links as sources; when the data does not answer, it says so. A question naming any address is answered from the vault checks of up to three of them, with no model. A few questions an hour per sender, up to about 45 s each; prefer the other Tenny tools for plain reads.",
      inputSchema: { question: z.string().min(1).max(500) },
      annotations: { readOnlyHint: true, openWorldHint: true },
    },
    ({ question }) => run(() => askTenny(question, o)),
  );
}
