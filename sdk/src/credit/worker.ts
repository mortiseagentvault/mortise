// Runs the credit agent's WebAssembly module, in a thread of its own: a proof keeps it busy for seconds. The module can
// ask for randomness and the time, and have this thread's parent post to a URL or keep its state. Nothing else is lent
// to it. While the parent does either, this thread waits, so to the module its host's functions answer at once.
import { parentPort, receiveMessageOnPort, workerData, type MessagePort } from "node:worker_threads";
import { webcrypto } from "node:crypto";

/** What the parent is asked for, one thing at a time. */
export type Asked = { post: { url: string; kind: string; body: Uint8Array; ms: number } } | { save: string };
/** Its answer. */
export type Told = { status: number; body: Uint8Array } | { error: string } | { saved: true };

export interface WorkerData {
  module: WebAssembly.Module;
  task: string;
  port: MessagePort;
  /** One 32-bit word: 1 once an answer waits at the port. */
  flag: SharedArrayBuffer;
  /** Milliseconds since 1970 to go by, in place of the machine's own time. */
  now?: number;
}

interface Exports {
  memory: WebAssembly.Memory;
  room(length: number): number;
  free(at: number, length: number): void;
  run(at: number, length: number): bigint;
}

const { module, task, port, flag, now } = workerData as WorkerData;
const waiting = new Int32Array(flag);
let place = "";

function ask(asked: Asked): Told {
  port.postMessage(asked);
  for (;;) {
    Atomics.wait(waiting, 0, 0);
    Atomics.store(waiting, 0, 0);
    const told = receiveMessageOnPort(port) as { message: Told } | undefined;
    if (told) return told.message;
  }
}

const encoder = new TextEncoder();
const decoder = new TextDecoder();
const bytes = (at: number, length: number) => new Uint8Array(agent.memory.buffer, at >>> 0, length >>> 0);
const text = (at: number, length: number) => decoder.decode(bytes(at, length));
/** Bytes placed in the module, as it takes them: their place and length in one number. */
const place64 = (parts: Uint8Array[]): bigint => {
  const length = parts.reduce((sum, part) => sum + part.length, 0);
  if (length === 0) return 0n;
  const at = agent.room(length) >>> 0;
  if (at === 0) throw new Error("no memory for an answer");
  let next = at;
  for (const part of parts) {
    bytes(next, part.length).set(part);
    next += part.length;
  }
  return BigInt.asIntN(64, (BigInt(at) << 32n) | BigInt(length));
};

const host = {
  post(url: number, urls: number, kind: number, kinds: number, body: number, length: number, ms: number): bigint {
    const told = ask({ post: { url: text(url, urls), kind: text(kind, kinds), body: bytes(body, length).slice(), ms: ms >>> 0 } });
    if ("status" in told) return place64([Uint8Array.of(told.status & 0xff, told.status >> 8), told.body]);
    return place64([new Uint8Array(2), encoder.encode("error" in told ? told.error : "no answer")]);
  },
  now: () => now ?? Date.now(),
  save(state: number, length: number): bigint {
    const told = ask({ save: text(state, length) });
    return "saved" in told ? 0n : place64([encoder.encode(("error" in told && told.error) || "no reason given")]);
  },
  random(to: number, length: number) {
    const out = bytes(to, length);
    for (let at = 0; at < out.length; at += 65_536) webcrypto.getRandomValues(out.subarray(at, at + 65_536));
  },
  stopped(at: number, length: number) {
    place = text(at, length);
  },
};

const agent = new WebAssembly.Instance(module, { host }).exports as unknown as Exports;
try {
  const input = encoder.encode(task);
  const at = agent.room(input.length);
  bytes(at, input.length).set(input);
  const packed = BigInt.asUintN(64, agent.run(at, input.length));
  parentPort!.postMessage(text(Number(packed >> 32n), Number(packed & 0xffff_ffffn)));
} catch (err) {
  parentPort!.postMessage(JSON.stringify({ error: `the credit agent stopped${place ? ` at ${place}` : ""}: ${err instanceof Error ? err.message : String(err)}` }));
}
