// The credit agent of ../../../private-credit/agent, as a WebAssembly module. One call does one thing: it opens the
// agent in the state it is given, and the agent has its next state kept before each step that shows the server anything.
import { readFile } from "node:fs/promises";
import { MessageChannel, Worker } from "node:worker_threads";
import type { Asked, Told, WorkerData } from "./worker.ts";

export interface AgentSettings {
  server: string;
  pool: string;
  vault: string;
  fromBlock: number;
  /** The most blocks one eth_getLogs may span, for an RPC that leaves logs out of a longer answer without a word. */
  logBlocks?: number;
  /** What the server says it takes on top of what a session spent, in percent. */
  fee: number;
}

export interface AgentTask {
  settings: AgentSettings;
  rpc: string;
  /** The seed of every note's secrets: 32 bytes in hexadecimal. */
  seed: string;
  /** The state kept last, or null before the first. */
  state: string | null;
  /** What to do, such as ["deposit", "5000000"]. */
  words: string[];
}

export interface AgentHost {
  /** Keeps the state in place of the one before, whole or not at all, and past a crash. */
  save(state: string): void | Promise<void>;
  fetch?: typeof fetch;
  /** Milliseconds since 1970 to go by, in place of the machine's own time. */
  now?: number;
}

// Run from its sources or from a package, where the build puts both files beside this one.
const sources = import.meta.url.endsWith(".ts");
const workerUrl = new URL(sources ? "./worker.ts" : "./credit-worker.js", import.meta.url);
const moduleUrl = new URL(sources ? "../../../private-credit/agent/credit.wasm" : "./credit.wasm", import.meta.url);
let compiled: Promise<WebAssembly.Module> | undefined;

/** No answer is this long, in bytes, unless something is wrong with who gives it. */
const MOST = 64 << 20;
/** An answer's bytes as they come. */
export async function* bytesOf(answer: Response): AsyncGenerator<Uint8Array> {
  let size = 0;
  for await (const part of (answer.body ?? []) as unknown as AsyncIterable<Uint8Array>) {
    if ((size += part.length) > MOST) throw new Error("the answer is too long");
    yield part;
  }
}

/** Does one thing as a vault's credit agent, and gives its answer. */
export async function runCreditAgent(task: AgentTask, host: AgentHost): Promise<unknown> {
  compiled ??= readFile(moduleUrl).then((file) => WebAssembly.compile(file));
  compiled.catch(() => (compiled = undefined));
  const module = await compiled;
  const { port1, port2 } = new MessageChannel();
  const flag = new SharedArrayBuffer(4);
  const waiting = new Int32Array(flag);
  const data: WorkerData = { module, task: JSON.stringify(task), port: port2, flag, now: host.now };
  const worker = new Worker(workerUrl, { workerData: data, transferList: [port2], env: {}, stdin: false });
  const server = `${task.settings.server.replace(/\/+$/, "")}/v1/`;

  const answer = async (asked: Asked): Promise<Told> => {
    if ("save" in asked) {
      await host.save(asked.save);
      return { saved: true };
    }
    const { url, kind, body, ms } = asked.post;
    const toRpc = url === task.rpc;
    if (!toRpc && !url.startsWith(server)) throw new Error("the agent named a URL that is neither its server's nor its RPC's");
    const [signal, until] = [AbortSignal.timeout(ms), Date.now() + ms];
    for (let pause = 1000; ; pause *= 2) {
      const answered = await (host.fetch ?? fetch)(url, {
        method: "POST",
        headers: { "content-type": kind },
        body: body as Uint8Array<ArrayBuffer>,
        // What goes to the server must not go on to another.
        redirect: toRpc ? "follow" : "error",
        signal,
      });
      const parts: Uint8Array[] = [];
      for await (const part of bytesOf(answered)) parts.push(part);
      // Asked too often: it did not take the call, and may a little later.
      if (answered.status !== 429 || pause > 4000 || Date.now() + pause >= until) return { status: answered.status, body: Buffer.concat(parts) };
      await new Promise((r) => setTimeout(r, pause));
    }
  };
  port1.on("message", (asked: Asked) => {
    void answer(asked)
      .catch((err: unknown): Told => ({ error: reason(err) }))
      .then((told) => {
        port1.postMessage(told);
        Atomics.store(waiting, 0, 1);
        Atomics.notify(waiting, 0);
      });
  });

  try {
    const said = await new Promise<string>((resolve, reject) => {
      worker.once("message", resolve);
      worker.once("error", reject);
      worker.once("exit", (code) => reject(new Error(`the credit agent ended with ${code}`)));
    });
    const { done, error } = JSON.parse(said) as { done?: unknown; error?: string };
    if (error !== undefined) throw new Error(error);
    return done;
  } finally {
    port1.close();
    await worker.terminate();
  }
}

/** Why a request failed, without its URL, which may hold an RPC's key. */
function reason(err: unknown): string {
  if (!(err instanceof Error)) return "no answer";
  if (err.name === "TimeoutError") return "no answer in time";
  const cause = err.cause as { code?: string } | undefined;
  return cause?.code ? `no answer (${cause.code})` : err.message.includes("://") ? "no answer" : err.message;
}
