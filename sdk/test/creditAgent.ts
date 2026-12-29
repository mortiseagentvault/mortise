// Hosts the WebAssembly agent for the Rust tests of private-credit/server: CREDIT_AGENT=<this file>. It takes a config
// as the program `credit` does, then a call a line, `{"words": […], "now": …}`, and answers each with a line.
import { existsSync, readFileSync } from "node:fs";
import { createInterface } from "node:readline";
import { lockFile, replaceFile, type Lock } from "../src/credit/files.ts";
import { runCreditAgent, type AgentSettings } from "../src/credit/program.ts";

const say = (value: unknown) => process.stdout.write(`${JSON.stringify(value)}\n`);
const words = (path: string) => readFileSync(path, "utf8").trim();

let config: (AgentSettings & { rpc: string; seed: string; state: string }) | undefined;
let lock: Lock | undefined;
for await (const line of createInterface({ input: process.stdin })) {
  try {
    const said = JSON.parse(line);
    if (!config) {
      lock = await lockFile(`${said.state}.lock`, 0);
      config = said;
      say({ done: null });
      continue;
    }
    const { rpc, seed, state, ...settings } = config;
    const task = { settings, rpc: words(rpc), seed: words(seed), state: existsSync(state) ? readFileSync(state, "utf8") : null, words: said.words };
    say({ done: await runCreditAgent(task, { save: (text) => replaceFile(state, text), now: said.now }) });
  } catch (err) {
    say({ error: err instanceof Error ? err.message : String(err) });
  }
}
lock?.release();
