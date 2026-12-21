#!/usr/bin/env node
import { StdioServerTransport } from "@modelcontextprotocol/sdk/server/stdio.js";
import { configFromEnv, connect, rpcUrlFromEnv } from "./config.ts";
import { describeSetup, quantumNew } from "./setup.ts";
import { createSetupServer, homeWorkEnv, ownerToolsOn } from "./home.ts";
import { addOwnerTools } from "./owner.ts";
import { addTennyTools, tennyUrl } from "./tenny.ts";
import { McpServer } from "@modelcontextprotocol/sdk/server/mcp.js";
import { SERVER_INFO, createServer } from "./server.ts";

// The RPC URL may carry an API key; it never appears in anything this server prints or returns.
const hideRpc = (rpcUrl: string) => (s: string) => s.split(rpcUrl).join("<rpc>").replace(/(\/v2\/)[A-Za-z0-9_-]+/g, "$1<hidden>");

async function main() {
  if (process.argv[2] === "quantum-new") {
    const dir = process.argv[3];
    if (!dir || process.argv.length > 4) throw new Error("usage: mortise-mcp quantum-new <directory>");
    const rpcUrl = rpcUrlFromEnv();
    try {
      console.log(describeSetup(await quantumNew(dir, rpcUrl)));
    } catch (err) {
      throw new Error(hideRpc(rpcUrl)(err instanceof Error ? err.message : String(err)));
    }
    return;
  }
  let env = process.env;
  let human: `0x${string}` | undefined;
  if (!Object.keys(env).some((k) => k.startsWith("MORTISE_") && k !== "MORTISE_TENNY_URL")) {
    // No Mortise settings at all: only the Tenny tools, which read public data and need no key or RPC.
    const server = new McpServer({ ...SERVER_INFO });
    addTennyTools(server, tennyUrl(env));
    await server.connect(new StdioServerTransport());
    console.error("mortise-mcp: no vault settings, Tenny tools only");
    return;
  }
  // Beside the agent's own tools the Tenny tools are an extra: a bad MORTISE_TENNY_URL leaves them out, nothing more.
  let tenny: string | undefined;
  try {
    tenny = tennyUrl(env);
  } catch (err) {
    console.error(`mortise-mcp: Tenny tools left out: ${err instanceof Error ? err.message : String(err)}`);
  }
  if (env.MORTISE_HOME) {
    if (env.MORTISE_VAULT || env.MORTISE_AGENT_KEY_FILE || env.MORTISE_LEASE || env.MORTISE_QUANTUM_PHRASE_FILE) {
      throw new Error("MORTISE_HOME keeps the agent's key and vault itself: leave out MORTISE_VAULT, MORTISE_AGENT_KEY_FILE, MORTISE_LEASE and the quantum settings");
    }
    const rpcUrl = rpcUrlFromEnv(env);
    let work;
    try {
      work = homeWorkEnv(env);
    } catch (err) {
      throw new Error(hideRpc(rpcUrl)(err instanceof Error ? err.message : String(err)));
    }
    if (!work) {
      // No vault yet: the setup tools make the key, ask the owner for a vault, and find it.
      const server = createSetupServer(env, rpcUrl, hideRpc(rpcUrl));
      if (tenny) addTennyTools(server, tenny);
      await server.connect(new StdioServerTransport());
      console.error(`mortise-mcp: setup mode in ${env.MORTISE_HOME}`);
      return;
    }
    env = work.env;
    human = work.human;
  }
  const cfg = configFromEnv(env);
  const hide = hideRpc(cfg.rpcUrl);
  let connection;
  try {
    connection = await connect(cfg);
  } catch (err) {
    throw new Error(hide(err instanceof Error ? err.message : String(err)));
  }
  const server = createServer(connection, hide, { selfRun: human !== undefined });
  // A self-run vault: the agent holds the root, and its owner tools are on unless MORTISE_OWNER_TOOLS=off.
  if (human && ownerToolsOn(process.env)) addOwnerTools(server, connection, process.env.MORTISE_HOME!, human, hide);
  if (tenny) addTennyTools(server, tenny);
  await server.connect(new StdioServerTransport());
  // stdout carries the protocol; diagnostics go to stderr.
  console.error(`mortise-mcp: agent ${connection.agent} in vault ${connection.vault}`);
}

main().catch((err) => {
  console.error(`mortise-mcp: ${err instanceof Error ? err.message : String(err)}`);
  process.exit(1);
});
