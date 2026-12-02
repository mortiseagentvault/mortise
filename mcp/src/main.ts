#!/usr/bin/env node
import { StdioServerTransport } from "@modelcontextprotocol/sdk/server/stdio.js";
import { configFromEnv, connect } from "./config.ts";
import { createServer } from "./server.ts";

async function main() {
  const cfg = configFromEnv();
  // The RPC URL may carry an API key; it never appears in anything this server prints or returns.
  const hide = (s: string) => s.split(cfg.rpcUrl).join("<rpc>").replace(/(\/v2\/)[A-Za-z0-9_-]+/g, "$1<hidden>");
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
