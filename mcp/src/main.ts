#!/usr/bin/env node
import { StdioServerTransport } from "@modelcontextprotocol/sdk/server/stdio.js";
import { configFromEnv, connect, rpcUrlFromEnv } from "./config.ts";
import { createServer } from "./server.ts";
import { describeSetup, quantumNew } from "./setup.ts";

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
  const cfg = configFromEnv();
  const hide = hideRpc(cfg.rpcUrl);
  let connection;
  try {
    connection = await connect(cfg);
  } catch (err) {
    throw new Error(hide(err instanceof Error ? err.message : String(err)));
  }
  const server = createServer(connection, hide);
  await server.connect(new StdioServerTransport());
  // stdout carries the protocol; diagnostics go to stderr.
  console.error(`mortise-mcp: agent ${connection.agent} in vault ${connection.vault}`);
}

main().catch((err) => {
  console.error(`mortise-mcp: ${err instanceof Error ? err.message : String(err)}`);
  process.exit(1);
});
