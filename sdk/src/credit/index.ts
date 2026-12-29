// Private AI credit for a vault's agent, from Mortise's pool: a purchase is a note the vault owns, and each session
// proves that some note of the pool pays for it without telling which. Needs Node, for the thread and the files.
import { dirname, join } from "node:path";
import { bytesToHex, concat, decodeAbiParameters, encodeAbiParameters, toFunctionSelector, type Address, type Hex, type PublicClient } from "viem";
import { creditPoolAbi } from "../abis.ts";
import { actions, type Action } from "../actions.ts";
import { creditPool } from "../addresses.ts";
import { createFile, creditFiles, lockFile, ownDirectory, readOwn, replaceFile, type Lock } from "./files.ts";
import { bytesOf, runCreditAgent, type AgentSettings } from "./program.ts";

export { runCreditAgent, type AgentHost, type AgentSettings, type AgentTask } from "./program.ts";

/** A purchase as the agent holds it. Amounts are in USDG's smallest unit, a millionth of a dollar. */
export interface CreditNote {
  /** Its number among this vault's. */
  note: number;
  /** Its place in the pool, once the purchase is final on Ethereum. Until then it opens no session. */
  index: number | null;
  /** The purchase is on chain and not final yet. With neither this nor an index it was not seen there. */
  waiting: boolean;
  left: bigint;
  sessions: number;
  /** When the pool gives what is left of it to its server, in seconds since 1970. */
  expiry: number;
  /** The last moment it can open a session. */
  lastSession: number;
  /** Whether it can pay for another session. */
  covers: boolean;
  /** How far its present session came: "requested", "again" or, once it can cost something, "shown". Null when settled. */
  step: string | null;
  /** It was closed or is being left, so it pays for nothing more. */
  leaving: boolean;
  /** Found again from the seed, and the server has not said yet how far it was spent. */
  unsure: boolean;
  recovered: boolean;
}

/** A session: any client of the chat completions API works with its URL and key until it ends or `limit` is spent. */
export interface CreditSession {
  note: number;
  url: string;
  key: string;
  /** Seconds since 1970. */
  ends: number;
  /** What its calls may cost, in millionths of a dollar. */
  limit: number;
}

/** A session as it is kept. */
interface Kept extends CreditSession {
  /** What its calls said they cost. */
  seen: number;
  /** Calls whose cost was not told yet, or never will be, when the program that made them is gone. */
  out: number;
  /** No other program made calls, and every one made here told its cost. */
  sawAll: boolean;
  /** The server was told that it is over. */
  ended: boolean;
}

export interface CreditSettled {
  note: number;
  /** "settled", or how far the server is with it. "unknown" when that could not be asked, and `why`. */
  stage: string;
  why?: string;
  cost?: bigint;
  left?: bigint;
  /** The server charged more than the calls this agent saw, and the fee. Null when it did not see them all. */
  overcharged?: boolean | null;
}

/** A way out of a note, both as the agent sends it through the Gate and as the vault's owner can send it without the agent. */
export interface CreditExit {
  index: number;
  payout: bigint;
  action: Action;
  ownerCall: { to: Address; value: bigint; data: Hex };
}

export interface CreditModel {
  id: string;
  /** Dollars a million tokens. */
  prompt: number;
  completion: number;
  maxTokens: number;
  /** The most an answer holds when the call does not say. */
  maxTokensUnlessSaid: number;
  /** The server looks at each call to it first, and refuses what sexualizes children. */
  guarded: boolean;
}

export interface CreditOptions {
  /** Where the seed, the states and the sessions are kept, for this vault alone: a directory only its user can read. */
  dir: string;
  vault: Address;
  rpcUrl: string;
  /** Another pool than Mortise's, for tests. */
  pool?: AgentSettings & { cap: bigint; limit: bigint };
  fetch?: typeof fetch;
}

export interface CreditQuestion {
  model: string;
  messages: { role: string; content: unknown }[];
  /** The most the answer may hold. The server holds what that would cost until the answer tells its cost. */
  maxTokens?: number;
  temperature?: number;
  signal?: AbortSignal;
}

export interface CreditAnswer {
  text: string;
  model: string;
  finishReason: string | null;
  /** What it cost before the server's fee, in millionths of a dollar. Undefined when the answer did not tell. */
  cost?: number;
}

/** A question the server or the model turned down, with the status it did that with. */
export class CreditRefused extends Error {
  readonly status: number;
  constructor(status: number, message: string) {
    super(message);
    this.name = "CreditRefused";
    this.status = status;
  }
}

/** A session is not used in its last seconds, so that no call finds it gone. */
const MARGIN = 60;
/** No session lasts longer, whatever the server says. */
const LONGEST = 86_400;
/** How long another program on this machine may hold the credit. */
const PATIENCE = 20_000;

/** What a CreditAdapter call does: what the vault is asked to sign up to, whoever made the call. */
export function creditCall(data: Hex): { op: "deposit"; amount: bigint; start: Hex } | { op: "close"; index: bigint; payout: bigint } | { op: "escape"; index: bigint; amount: bigint; cost: bigint } {
  const [op, args] = decodeAbiParameters([{ type: "uint8" }, { type: "bytes" }], data);
  if (op === 0) {
    const [amount, start] = decodeAbiParameters([{ type: "uint64" }, { type: "bytes32" }], args);
    return { op: "deposit", amount, start };
  }
  if (op === 1) {
    const [index, payout] = decodeAbiParameters([{ type: "uint256" }, { type: "uint64" }, { type: "bytes" }], args);
    return { op: "close", index, payout };
  }
  if (op !== 2) throw new Error(`${op} is not an operation of the credit adapter`);
  const state = [{ type: "uint64" }, { type: "uint64" }, { type: "bytes32" }, { type: "bytes32" }, { type: "bytes32" }] as const;
  const [index, [amount, cost]] = decodeAbiParameters([{ type: "uint256" }, { type: "tuple", components: state }, { type: "bytes" }], args) as unknown as [bigint, [bigint, bigint]];
  return { op: "escape", index, amount, cost };
}

/** What the pool holds of a note: null once it was closed, left or taken as expired. */
export async function creditNoteOf(client: PublicClient, index: number, pool: Address = creditPool.address) {
  const note = await client.readContract({ address: pool, abi: creditPoolAbi, functionName: "noteOf", args: [BigInt(index)] });
  if (BigInt(note.owner) === 0n) return null;
  const escape = await client.readContract({ address: pool, abi: creditPoolAbi, functionName: "escapeOf", args: [BigInt(index)] });
  return { owner: note.owner, amount: note.amount, most: note.most, expiry: note.expiry, escape: escape.due === 0 ? null : { due: escape.due, payout: escape.payout } };
}

/** A vault's private AI credit. Every program that opens the same directory works on the same credit, one at a time. */
export class VaultCredit {
  readonly #o: CreditOptions;
  readonly #settings: AgentSettings;
  readonly #files: ReturnType<typeof creditFiles>;
  readonly pool: Address;
  readonly cap: bigint;
  readonly limit: bigint;
  #turn: Promise<unknown> = Promise.resolve();
  #lock: Lock | undefined;

  constructor(o: CreditOptions) {
    const { cap, limit, ...settings } = o.pool ?? { ...creditPool, pool: creditPool.address, vault: o.vault };
    this.#o = o;
    this.pool = settings.pool as Address;
    this.cap = cap;
    this.limit = limit;
    this.#settings = {
      server: settings.server,
      pool: settings.pool,
      vault: o.vault,
      fromBlock: settings.fromBlock,
      fee: settings.fee,
      ...(settings.logBlocks === undefined ? {} : { logBlocks: settings.logBlocks }),
    };
    this.#files = creditFiles(join(o.dir, o.vault.toLowerCase()));
  }

  /** The files that bring the credit back on another machine. The seed is a secret; both belong in a backup. */
  get backup(): string[] {
    return [this.#files.seed, this.#files.state];
  }

  /** Runs `fn` while no other program or call of this one works on the credit. */
  #alone<T>(fn: () => Promise<T>): Promise<T> {
    const next = this.#turn.then(async () => {
      ownDirectory(dirname(this.#files.seed));
      const lock = await lockFile(this.#files.lock, PATIENCE);
      this.#lock = lock;
      try {
        return await fn();
      } finally {
        this.#lock = undefined;
        lock.release();
      }
    });
    this.#turn = next.catch(() => undefined);
    return next;
  }

  #write(path: string, text: string) {
    if (!this.#lock) throw new Error("the credit is not held");
    this.#lock.check();
    replaceFile(path, text);
  }

  async #agent<T>(...words: string[]): Promise<T> {
    const seed = readOwn(this.#files.seed)?.trim();
    if (!seed) throw new Error("this vault has bought no credit on this machine");
    // A seed without a state: what it bought before is found again first.
    if (words[0] !== "recover" && readOwn(this.#files.state) === null) await this.#agent("recover");
    const task = { settings: this.#settings, rpc: this.#o.rpcUrl, seed, state: readOwn(this.#files.state), words };
    return (await runCreditAgent(task, { save: (state) => this.#write(this.#files.state, state), fetch: this.#o.fetch })) as T;
  }

  /** Whether this vault's credit was ever begun here. */
  get started(): boolean {
    return readOwn(this.#files.seed) !== null;
  }

  /** The sessions the server charged more for than their answers told, also those `ask` and `close` settled. */
  get overcharged(): CreditSettled[] {
    const kept = JSON.parse(readOwn(this.#files.overcharged) ?? "[]") as (CreditSettled & { cost: number; left: number })[];
    return kept.map((s) => ({ ...s, cost: BigInt(s.cost), left: BigInt(s.left) }));
  }

  #sessions(): Kept[] {
    const text = readOwn(this.#files.sessions);
    return text === null ? [] : (JSON.parse(text) as Kept[]);
  }

  #keep(sessions: Kept[]) {
    this.#write(this.#files.sessions, JSON.stringify(sessions));
  }

  /** Changes what is kept of a session, if it still is. */
  #change(key: string, change: (session: Kept) => void) {
    const sessions = this.#sessions();
    const session = sessions.find((s) => s.key === key);
    if (!session) return;
    change(session);
    this.#keep(sessions);
  }

  /** The purchases, with those that became final since the last look. */
  notes(): Promise<CreditNote[]> {
    return this.#alone(async () => (this.started ? this.#notes() : []));
  }

  async #notes(word: "notes" | "recover" = "notes"): Promise<CreditNote[]> {
    const { notes } = await this.#agent<{ notes: (Omit<CreditNote, "left"> & { left: number })[] }>(word);
    return notes.map((note) => ({ ...note, left: BigInt(note.left) }));
  }

  /**
   * The vault's call that buys credit. It is good for sessions once the call is final on Ethereum, about 17 minutes
   * after it lands, and until about a week before the note's 30 days are over. Close it before those are over.
   */
  buy(amount: bigint): Promise<{ note: number; action: Action }> {
    this.#sized(amount);
    return this.#alone(async () => {
      // One bought under a state that is lost is found again first.
      if (this.started) await this.#notes();
      else createFile(this.#files.seed, `${bytesToHex(crypto.getRandomValues(new Uint8Array(32)))}\n`);
      const made = await this.#agent<{ note: number; call: { adapter: Hex } }>("deposit", amount.toString());
      const call = creditCall(made.call.adapter);
      if (call.op !== "deposit" || call.amount !== amount) throw new Error("the credit agent made another call than a purchase of this amount");
      return { note: made.note, action: actions.credit(made.call.adapter) };
    });
  }

  /** A purchase of this amount that no one could spend: to simulate what the vault would say, before one is made. */
  rehearsal(amount: bigint): Action {
    this.#sized(amount);
    const args = encodeAbiParameters([{ type: "uint64" }, { type: "bytes32" }], [amount, bytesToHex(crypto.getRandomValues(new Uint8Array(32)))]);
    return actions.credit(encodeAbiParameters([{ type: "uint8" }, { type: "bytes" }], [0, args]));
  }

  #sized(amount: bigint) {
    if (amount < this.cap || amount > this.limit) throw new Error(`a purchase is ${usd(this.cap)} to ${usd(this.limit)}`);
  }

  /** The session under way, or a new one. Opening one takes the proof, some seconds of one processor. */
  session(): Promise<CreditSession> {
    return this.#alone(async () => plain(await this.#session()));
  }

  async #session(): Promise<Kept> {
    const running = this.#sessions().find((s) => !s.ended && !over(s));
    if (running) return running;
    await this.#finish((s) => s.ended || over(s));
    const open = () => this.#agent<CreditSession>("session");
    const opened = await open().catch(async (err: unknown) => {
      if (!/no note covers/.test(String(err))) throw err;
      // A look finds credit the state does not hold. How far some was spent may still be to be asked.
      let notes = await this.#notes();
      if (notes.some((note) => note.unsure && note.index !== null)) notes = await this.#notes("recover");
      if (!notes.some((note) => note.covers && note.step === null)) throw err;
      return open();
    });
    const ends = Math.min(opened.ends, Math.floor(Date.now() / 1000) + LONGEST);
    const session: Kept = { note: opened.note, url: opened.url, key: opened.key, ends, limit: opened.limit, seen: 0, out: 0, sawAll: true, ended: false };
    this.#keep([...this.#sessions().filter((s) => s.note !== session.note), session]);
    return session;
  }

  /**
   * Ends the sessions under way and takes the server's signature of what is left, so the notes can go on or be closed:
   * all of them, or one note's. With `ranOut`, only those that ended by themselves.
   */
  finish(o: { ranOut?: boolean; note?: number } = {}): Promise<CreditSettled[]> {
    return this.#alone(async () => {
      if (!this.started) return [];
      const kept = this.#sessions().some((s) => s.note === o.note);
      if (o.note === undefined || kept) return this.#finish((s) => (o.note === undefined || s.note === o.note) && (!o.ranOut || s.ended || over(s)));
      // Its key never came here, so nobody uses it.
      const settled = await this.#settle(o.note);
      return settled ? [settled] : [];
    });
  }

  async #finish(which: (s: Kept) => boolean): Promise<CreditSettled[]> {
    const done: CreditSettled[] = [];
    for (const s of this.#sessions().filter(which)) {
      try {
        const settled = await this.#settle(s.note, s);
        if (settled) done.push(settled);
      } catch (err) {
        // One that cannot be settled now does not keep the others from it.
        done.push({ note: s.note, stage: "unknown", why: err instanceof Error ? err.message : String(err) });
      }
    }
    return done;
  }

  /** Ends a note's session and takes the server's signature of what is left. Null when there was nothing to settle. */
  async #settle(note: number, kept?: Kept): Promise<CreditSettled | null> {
    // What was not seen is not held against the server.
    const saw = kept !== undefined && kept.sawAll && kept.out === 0;
    if (kept) this.#change(kept.key, (s) => (s.ended = true));
    // The server may have ended it already. Where it stands is asked next.
    await this.#agent("end", String(note), String(saw ? kept.seen : (kept?.limit ?? this.cap))).catch(() => undefined);
    const steps = await this.#agent<{ stage: string; cost?: number; left?: number; overcharged?: boolean | null }[]>("settle", String(note));
    const last = steps.at(-1);
    if (last && last.stage !== "settled") return { note, stage: last.stage };
    if (kept) this.#keep(this.#sessions().filter((s) => s.key !== kept.key));
    // It was settled before, and the file not written after.
    if (!last) return null;
    const settled: CreditSettled = { note, stage: last.stage, cost: BigInt(last.cost ?? 0), left: BigInt(last.left ?? 0), overcharged: saw ? last.overcharged : null };
    if (settled.overcharged) this.#write(this.#files.overcharged, JSON.stringify([...this.overcharged, settled], (_, value) => (typeof value === "bigint" ? Number(value) : value)));
    return settled;
  }

  /** Says that a session's key is out with another program, whose calls this agent does not see. */
  shared(session: CreditSession): Promise<void> {
    return this.#alone(async () => this.#change(session.key, (s) => (s.sawAll = false)));
  }

  /**
   * Asks a model, in the session under way or a new one. A session that ran out, or has too little left, is settled and
   * the question asked in the next one, once.
   */
  async ask(q: CreditQuestion): Promise<CreditAnswer> {
    const session = await this.#begin();
    try {
      return await this.#ask(session, q);
    } catch (err) {
      const over = err instanceof CreditRefused && (err.status === 401 || (err.status === 402 && session.seen > 0));
      if (!over) throw err;
    }
    await this.#alone(() => this.#finish((s) => s.key === session.key));
    return this.#ask(await this.#begin(), q);
  }

  /** A session for a call that is about to go out. */
  #begin(): Promise<Kept> {
    return this.#alone(async () => {
      const session = await this.#session();
      this.#change(session.key, (s) => (s.out += 1));
      return session;
    });
  }

  async #ask(session: Kept, q: CreditQuestion): Promise<CreditAnswer> {
    const body = {
      model: q.model,
      messages: q.messages,
      // An answer that starts early is not given up on by what is between here and the server.
      stream: true,
      ...(q.maxTokens === undefined ? {} : { max_tokens: q.maxTokens }),
      ...(q.temperature === undefined ? {} : { temperature: q.temperature }),
    };
    let cost: number | undefined;
    try {
      const said = await (this.#o.fetch ?? fetch)(`${session.url}/chat/completions`, {
        method: "POST",
        headers: { "content-type": "application/json", authorization: `Bearer ${session.key}` },
        body: JSON.stringify(body),
        redirect: "error",
        signal: q.signal ?? null,
      });
      if (!said.ok) {
        const why = await complaint(said);
        // What the server itself turns down costs nothing. A call the provider failed on may.
        if (said.status < 500 && !why.startsWith("the model provider")) cost = 0;
        throw new CreditRefused(said.status, why);
      }
      const answer = await readAnswer(said, q.model);
      cost = answer.cost;
      return answer;
    } finally {
      const told = (s: Kept) => {
        s.out -= 1;
        if (cost === undefined) s.sawAll = false;
        else s.seen += cost;
      };
      // The answer is paid for, so it is given also when this cannot be written: the call then counts as not told.
      await this.#alone(async () => this.#change(session.key, told)).catch(() => undefined);
    }
  }

  /** The models sessions may call. Asks the server alone, and needs no credit. */
  async models(): Promise<CreditModel[]> {
    const said = await (this.#o.fetch ?? fetch)(`${this.#settings.server}/v1/models`, { signal: AbortSignal.timeout(20_000) });
    if (!said.ok) throw new CreditRefused(said.status, await complaint(said));
    const { data } = (await said.json()) as { data: { id: string; guarded: boolean; max_completion_tokens: number; max_tokens_unless_said: number; pricing: { prompt: number; completion: number } }[] };
    const million = (price: number) => Math.round(price * 1e12) / 1e6;
    return data.map((m) => ({
      id: m.id,
      prompt: million(m.pricing.prompt),
      completion: million(m.pricing.completion),
      maxTokens: m.max_completion_tokens,
      maxTokensUnlessSaid: Math.min(m.max_tokens_unless_said, m.max_completion_tokens),
      guarded: m.guarded,
    }));
  }

  /**
   * The vault's call that closes a note and brings back what is left of it. Its session is ended first. The server sees
   * which note is closed, so some hours between the last session and this keep the two apart.
   */
  close(note: number): Promise<CreditExit> {
    return this.#alone(async () => {
      let held = (await this.#notes()).find((n) => n.note === note);
      if (held?.unsure) held = (await this.#notes("recover")).find((n) => n.note === note);
      if (held?.step === "shown") {
        const settled = await this.#settle(note, this.#sessions().find((s) => s.note === note));
        if (settled && settled.stage !== "settled") throw new Error("its last session is not settled yet: the server signs it once it knows what its calls cost, in an hour at most");
      }
      const made = await this.#agent<{ index: number; payout: number; call: { adapter: Hex } }>("close", String(note));
      const call = creditCall(made.call.adapter);
      if (call.op !== "close" || call.index !== BigInt(made.index) || call.payout !== BigInt(made.payout)) throw new Error("the credit agent made another call than this note's closing");
      return { index: made.index, payout: call.payout, ...this.#exit(CLOSE, made.call.adapter) };
    });
  }

  /**
   * The vault's call that leaves with a note when the server does not agree to close it. The pool pays after its window
   * of 7 days, once anyone sends it `finish(index)`. `insist` gives the call also for a state an escape was cancelled
   * from, which may cost the note another cap.
   */
  escape(note: number, insist = false): Promise<CreditExit & { unsettled: boolean; unsure: boolean }> {
    return this.#alone(async () => {
      const made = await this.#agent<{ index: number; payout: number; unsettled: boolean; unsure: boolean; call: { adapter: Hex } }>("escape", String(note), ...(insist ? ["insist"] : []));
      const call = creditCall(made.call.adapter);
      if (call.op !== "escape" || call.index !== BigInt(made.index)) throw new Error("the credit agent made another call than this note's escape");
      // Nothing is opened from it any more.
      this.#keep(this.#sessions().filter((s) => s.note !== note));
      return { index: made.index, payout: BigInt(made.payout), unsettled: made.unsettled, unsure: made.unsure, ...this.#exit(ESCAPE, made.call.adapter) };
    });
  }

  /** The adapter's call, and the one it makes at the pool. */
  #exit(call: string, data: Hex): Pick<CreditExit, "action" | "ownerCall"> {
    const [, args] = decodeAbiParameters([{ type: "uint8" }, { type: "bytes" }], data);
    return { action: actions.credit(data), ownerCall: { to: this.pool, value: 0n, data: concat([toFunctionSelector(call), args]) } };
  }

  /** Finds the purchases again from the seed, the chain and the server, or asks again for those it did not answer for. */
  recover(): Promise<CreditNote[]> {
    return this.#alone(() => this.#notes("recover"));
  }
}

/** The pool's functions the adapter calls, with the arguments it is given. */
const CLOSE = "close(uint256,uint64,bytes)";
const ESCAPE = "escape(uint256,(uint64,uint64,bytes32,bytes32,bytes32),bytes)";

/** Whether a session's time is up. */
const over = (s: Kept) => s.ends - MARGIN <= Date.now() / 1000;
const plain = ({ note, url, key, ends, limit }: Kept): CreditSession => ({ note, url, key, ends, limit });
const usd = (amount: bigint) => `${Number(amount) / 1e6} USDG`;

async function complaint(answer: Response): Promise<string> {
  const text = await answer.text().catch(() => "");
  try {
    const { error } = JSON.parse(text) as { error?: string | { message?: string } };
    const message = typeof error === "string" ? error : error?.message;
    if (message) return message;
  } catch {
    // Not the server's own words.
  }
  return `the server answered ${answer.status}`;
}

interface Piece {
  model?: string;
  choices?: { delta?: { content?: string | null }; message?: { content?: string | null }; finish_reason?: string | null }[];
  usage?: { cost?: number } | null;
  error?: { message?: string; code?: number | string };
}

/** Puts an answer together, streamed or whole. One that breaks off is an error, whatever came before. */
async function readAnswer(said: Response, model: string): Promise<CreditAnswer> {
  const answer: CreditAnswer = { text: "", model, finishReason: null };
  const decoder = new TextDecoder();
  const streamed = !said.headers.get("content-type")?.includes("application/json");
  let [rest, whole] = ["", false];
  const take = (data: string) => {
    if (data === "[DONE]") {
      whole = true;
      return;
    }
    const piece = JSON.parse(data) as Piece;
    if (piece.error) throw new CreditRefused(502, piece.error.message ?? "the model provider failed");
    const choice = piece.choices?.[0];
    answer.text += choice?.delta?.content ?? choice?.message?.content ?? "";
    answer.finishReason = choice?.finish_reason ?? answer.finishReason;
    answer.model = piece.model ?? answer.model;
    if (typeof piece.usage?.cost === "number") answer.cost = Math.max(0, Math.ceil(piece.usage.cost * 1e6 - 1e-3));
  };
  const line = (text: string) => {
    const data = text.startsWith("data:") ? text.slice(5).trim() : "";
    if (data !== "") take(data);
  };
  for await (const part of bytesOf(said)) {
    rest += decoder.decode(part, { stream: true });
    if (!streamed) continue;
    const lines = rest.split("\n");
    rest = lines.pop()!;
    lines.forEach(line);
  }
  rest += decoder.decode();
  if (streamed) line(rest);
  else take(rest);
  if (!whole && answer.finishReason === null) throw new Error("the answer broke off");
  return answer;
}
