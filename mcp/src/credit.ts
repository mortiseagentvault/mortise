// Private AI credit as tools: the agent buys credit from its vault, asks models with it, and gives back what is left.
// What the vault pays and gets back goes through the Gate, within the owner's cap. The credit is kept in the SDK's
// files, and only this file's `tidy` acts without being asked: it brings back credit no session can use any more.
import { randomUUID } from "node:crypto";
import { readFileSync, rmSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import type { McpServer } from "@modelcontextprotocol/sdk/server/mcp.js";
import { z } from "zod";
import { creditPool, creditPoolAbi, leaseStatus, markets, mortise, permissions, simulateActions, type Action, type SendOptions } from "@mortiseagentvault/sdk";
import { creditCall, creditNoteOf, type CreditExit, type CreditNote, type CreditQuestion, type VaultCredit } from "@mortiseagentvault/sdk/credit";
import type { Address, Hex } from "viem";
import { inTurn, type Connection } from "./config.ts";

const USDG: Address = "0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168";
const DAY = 86_400;
// MCP hosts give up on a request after about 60 s. What takes longer is kept, and asked for again.
const PATIENCE_MS = 40_000;
/** How often credit that no session can use is looked for, and when again after something went wrong. */
const HOUR_MS = 3_600_000;
const TIDY_MS = 6 * HOUR_MS;
const AGAIN_MS = HOUR_MS / 4;
/** What is left of a purchase is left where it is when bringing it back costs about as much gas: 10 cents. */
const LEAST = 100_000n;
/** How long a purchase that was sent is waited for before it counts as lost. */
const SENT_MS = 30 * 60_000;

type Result = { content: { type: "text"; text: string }[]; isError?: boolean };
export interface CreditHelpers {
  ok(value: unknown): Result;
  fail(err: unknown): Result;
  explain(err: unknown): string;
  act(fn: (o: SendOptions) => Promise<Hex>, signal: AbortSignal | undefined, then: undefined, info: Record<string, unknown>, arrived: number): Promise<Result>;
  /** Has the vault pay for or take in what the action says, through the Gate. */
  send(action: Action, o: SendOptions): Promise<Hex>;
  /** Throws what the Gate has against the action. */
  simulate(action: Action): Promise<unknown>;
  /** What the owner lets this agent do with credit. */
  allowed(): Promise<{ live: boolean; adapter: boolean; market: boolean; cap: bigint; left: bigint }>;
  /** Whether this agent can ask its owner for more with mortise_request_change. */
  asks: boolean;
}

/** What the vault's Gate says of this agent's credit. */
export const gateOf = (c: Connection): Pick<CreditHelpers, "simulate" | "allowed"> => ({
  simulate: (action) => (c.lease ? simulateActions(c.client, c.wallet.account.address, c.vault, [action], c.lease) : simulateActions(c.client, c.agent, c.vault, [action])),
  async allowed() {
    const [p, lease] = await Promise.all([
      permissions(c.client, c.vault, c.agent, { adapters: [mortise.credit], tokens: [USDG], markets: [{ adapter: mortise.credit, market: markets.credit() }] }),
      c.lease ? leaseStatus(c.client, c.lease) : undefined,
    ]);
    const [adapter, market, cap] = [p.adapters[0]!, p.markets[0]!, p.caps[0]!];
    return { live: p.live && !p.paused && (lease?.live ?? true), adapter: adapter.canUse, market: market.allowed || adapter.openMarkets, cap: cap.limit, left: cap.left };
  },
});

const when = (seconds: number) => new Date(seconds * 1000).toISOString();
const usd = (amount: bigint | number) => (Number(amount) / 1e6).toString();
const nowSec = () => Math.floor(Date.now() / 1000);

export function addCreditTools(server: McpServer, c: Connection, credit: VaultCredit, h: CreditHelpers) {
  const file = (name: string) => join(dirname(credit.backup[0]!), name);
  /** Writes a file of the credit's folder that only this user can read. */
  const write = (name: string, text: string) => {
    rmSync(file(name), { force: true });
    writeFileSync(file(name), text, { mode: 0o600, flag: "wx" });
    return file(name);
  };

  // Work that may outlast one call of a tool: it goes on, and the next call with the same name finds it.
  const work = new Map<string, Promise<unknown>>();
  const later = Symbol("later");
  const await_ = async <T>(name: string, start: () => Promise<T>, arrived: number): Promise<T | typeof later> => {
    if (!work.has(name)) {
      const started = start();
      work.set(name, started);
      // Only an answer is asked for once. What else went wrong is tried again by the next call, and not told by it.
      started.catch(() => name.startsWith("ask-") || work.delete(name));
    }
    let timer: NodeJS.Timeout | undefined;
    const late = new Promise<typeof later>((resolve) => (timer = setTimeout(() => resolve(later), Math.max(arrived + PATIENCE_MS - Date.now(), 0))));
    try {
      const done = await Promise.race([work.get(name) as Promise<T>, late]);
      if (done !== later) work.delete(name);
      return done;
    } catch (err) {
      work.delete(name);
      throw err;
    } finally {
      clearTimeout(timer);
    }
  };

  /** The purchase sent last, also by a server before this one. The chain shows it a little later, or much later. */
  const sent = (): number | undefined => {
    try {
      const { note, at } = JSON.parse(readFileSync(file("purchase.json"), "utf8")) as { note: number; at: number };
      return Date.now() - at < SENT_MS ? note : undefined;
    } catch {
      return undefined;
    }
  };

  /** What went wrong when a purchase was last brought back, by its number. */
  const trouble = new Map<number, string>();
  const ownerCall = (note: number) => `owner-call-${note}.json`;
  /** Keeps the way out of a purchase for the vault's owner, who can always send it. */
  const forOwner = (note: number, exit: CreditExit) => {
    const { to, value, data } = exit.ownerCall;
    write(ownerCall(note), JSON.stringify({ does: creditCall(exit.action.data).op, to, value: value.toString(), data }));
    return ownerHas(note);
  };
  const ownerHas = (note: number) => `If this agent may not send it, the vault's owner can: the call the vault makes is in ${file(ownerCall(note))}`;
  /** Whether the owner has a call that closes. One that escapes may cost more, so a close is still made when it can be. */
  const ownerCloses = (note: number) => {
    try {
      return JSON.parse(readFileSync(file(ownerCall(note)), "utf8")).does === "close";
    } catch {
      return false;
    }
  };

  /** The purchases that still hold something at the pool, each with where it stands. */
  const standing = async () => {
    const out: { note: CreditNote; state: string; /** Good for sessions, or will be. */ good: boolean }[] = [];
    for (const note of await credit.notes()) {
      if (note.index === null) {
        if (note.waiting) out.push({ note, state: "bought, and good for sessions once it is final on Ethereum, about 17 minutes after it was bought", good: true });
        else if (sent() === note.note) out.push({ note, state: "sent, and not seen on chain yet", good: true });
        continue;
      }
      const held = await creditNoteOf(c.client, note.index, credit.pool);
      if (!held) continue;
      const what = held.escape
        ? `left without the server: the pool pays ${usd(held.escape.payout)} USDG after ${when(held.escape.due)}`
        : note.unsure
          ? "found again, and the server has not said yet how far it was spent"
          : note.leaving
            ? "to be brought back to the vault: mortise_credit_close sends it again"
            : note.step === "shown"
              ? "in a session, or waiting for the server to sign what its last one cost"
              : note.covers
                ? "good for sessions"
                : note.left < LEAST
                  ? "too little for another session, and to be worth the gas of bringing it back"
                  : "too old or too small for another session: this server brings back what is left, and mortise_credit_close does at once";
      const wrong = held.escape ? undefined : trouble.get(note.note);
      out.push({ note, state: wrong ? `${what}. The last try to bring it back failed: ${wrong}` : what, good: note.covers });
    }
    return out;
  };

  /** Why no session opens, in words that say what to do. */
  const why = async (err: unknown): Promise<unknown> => {
    const text = h.explain(err);
    if (/bought no credit/.test(text)) return new Error("this vault has no credit yet: buy some with mortise_credit_buy");
    if (!/no note covers a session/.test(text)) return err;
    const notes = await standing().catch(() => []);
    if (notes.length === 0) return new Error("this vault has no credit left: buy some with mortise_credit_buy");
    return new Error(`no credit is good for a session now: ${notes.map(({ note, state }) => `credit ${note.note} (${usd(note.left)} USDG) is ${state}`).join("; ")}`);
  };

  /**
   * Brings back a purchase that no session can use any more, a step at a time. Tells whether the next step should not
   * wait for the usual look. A purchase is good for sessions until 7 days before the pool gives it to its server.
   */
  const tidy = async (note: CreditNote): Promise<boolean> => {
    if (note.index === null) return false;
    const [held, now] = [await creditNoteOf(c.client, note.index, credit.pool), nowSec()];
    if (held?.escape) {
      if (held.escape.due <= now) await inTurn(c, () => c.wallet.writeContract({ address: credit.pool, abi: creditPoolAbi, functionName: "finish", args: [BigInt(note.index!)] }));
      return false;
    }
    if (!held || held.expiry <= now) return false;
    const days = (held.expiry - now) / DAY;
    if (note.step === "shown" && days > 5) {
      // Closed at a later look: the server sees which purchase is closed, and is not to see it right after a session.
      const [settled] = await credit.finish({ note: note.note, ranOut: true });
      if (settled?.why) throw new Error(settled.why);
      return settled !== undefined;
    }
    if (note.unsure && days > 3) {
      await credit.recover();
      return true;
    }
    if (note.covers || note.left < LEAST) return false;
    const may = await h.allowed();
    // What the owner is to send was made before, and not for nothing again.
    if (!(may.live && may.adapter && may.market) && ownerCloses(note.note)) throw new Error(`the vault does not let this agent use credit now. ${ownerHas(note.note)}`);
    const exit = await credit.close(note.note).catch((err: unknown) => {
      if (days > 3) throw err;
      // There is no more time to wait for the server.
      console.error(`mortise-mcp: credit ${note.note} leaves without the credit server, which does not close it: ${h.explain(err)}`);
      return credit.escape(note.note);
    });
    await inTurn(c, () => h.send(exit.action, {})).catch((err: unknown) => {
      throw new Error(`${h.explain(err)}. ${forOwner(note.note, exit)}`);
    });
    console.error(`mortise-mcp: credit ${note.note} is on its way back to the vault: ${usd(exit.payout)} USDG`);
    return false;
  };
  const tidyAll = async () => {
    let next = TIDY_MS;
    const failed = (what: string, err: unknown) => {
      next = AGAIN_MS;
      console.error(`mortise-mcp: ${what}: ${h.explain(err)}`);
    };
    try {
      for (const note of credit.started ? await credit.notes() : []) {
        try {
          // At no fixed time after a session was settled, so that the two are not told to be one's.
          if (await tidy(note)) next = Math.min(next, HOUR_MS * (1 + 2 * Math.random()));
          trouble.delete(note.note);
        } catch (err) {
          trouble.set(note.note, h.explain(err));
          failed(`credit ${note.note}`, err);
        }
      }
    } catch (err) {
      failed("private AI credit", err);
    }
    setTimeout(() => void tidyAll(), next).unref();
  };
  void tidyAll();

  server.registerTool(
    "mortise_credit_status",
    {
      title: "Private AI credit",
      description:
        "Private AI credit lets this agent ask language models and have its vault pay in USDG, while the model server cannot tell which vault pays. Returns the credit this vault holds and until when each part of it is good, the models and what they cost at most in dollars a million tokens (guarded models refuse calls that sexualize children), the terms, and what the owner still has to allow. To start: mortise_credit_buy, wait about 17 minutes, then mortise_credit_ask.",
      inputSchema: {},
      annotations: { readOnlyHint: true, openWorldHint: true },
    },
    async () => {
      try {
        const [notes, models, may] = await Promise.all([
          standing(),
          credit.models().catch((err: unknown) => `the credit server does not tell: ${h.explain(err)}`),
          h.allowed(),
        ]);
        const missing = [
          ...(may.live ? [] : ["the vault does not let this agent act now: mortise_permissions says why"]),
          ...(may.adapter ? [] : ["the credit adapter"]),
          ...(may.market ? [] : ["the credit pool as its market"]),
          ...(may.cap >= credit.cap ? [] : ["a cap of at least 2 USDG"]),
        ];
        const plug = `{"adapter":"credit","caps":[{"token":"${USDG}","amount":"25","days":30}]}`;
        return h.ok({
          credit: notes.map(({ note, state }) => ({ credit: note.note, leftUsd: usd(note.left), state, ...(note.index === null ? {} : { opensSessionsUntil: when(note.lastSession), closeBefore: when(note.expiry) }) })),
          mayBuy: missing.length === 0 ? { capLeftUsd: usd(may.left) } : { missing, ...(h.asks ? { ask: `the owner allows all of it at once: mortise_request_change with plugs [${plug}]` } : {}) },
          terms: { aPurchaseUsd: `${usd(credit.cap)} to ${usd(credit.limit)}`, aSession: `up to an hour and ${usd(credit.cap)} USDG, the ${creditPool.fee}% fee included`, note: "a session is charged in whole cents; what is not spent comes back with mortise_credit_close" },
          models: typeof models === "string" ? models : models.map((m) => ({ id: m.id, promptUsd: m.prompt, completionUsd: m.completion, maxTokens: m.maxTokens, ...(m.guarded ? { guarded: true } : {}) })),
          ...(credit.overcharged.length === 0 ? {} : { overcharged: credit.overcharged.map((s) => ({ credit: s.note, chargedUsd: usd(s.cost ?? 0n), note: "more than the answers of that session said they cost, and the fee" })) }),
          ...(credit.started ? { backUp: credit.backup } : {}),
        });
      } catch (err) {
        return h.fail(err);
      }
    },
  );

  server.registerTool(
    "mortise_credit_buy",
    {
      title: "Buy private AI credit",
      description:
        "Buys private AI credit from the vault, 2 to 25 USDG, within the owner's cap. It is good for sessions about 17 minutes later, once the purchase is final on Ethereum, and for about 23 days; what is not spent comes back to the vault with mortise_credit_close, and this server closes by itself what is too old to use. Refuses while there is credit good for sessions or on its way, unless more is true.",
      inputSchema: {
        amount: z.string().regex(/^\d+$/, "an integer string in USDG's smallest unit").default("5000000").describe("In USDG's smallest unit: 5000000 is 5 USDG"),
        more: z.boolean().default(false).describe("true to buy although there is credit already"),
      },
      annotations: { destructiveHint: true, idempotentHint: false, openWorldHint: true },
    },
    async ({ amount, more }, extra) => {
      const arrived = Date.now();
      const info = { boughtUsd: usd(BigInt(amount)), next: "good for sessions about 17 minutes after it is confirmed; mortise_credit_status says when" };
      const buy = async (o: SendOptions) => {
        try {
          const rehearsal = credit.rehearsal(BigInt(amount));
          const has = more ? undefined : (await standing()).find(({ good }) => good);
          if (has) throw new Error(`the vault holds credit already: ${usd(has.note.left)} USDG, ${has.state}`);
          // Refused here, a purchase leaves no trace in the agent's records.
          await h.simulate(rehearsal);
        } catch (err) {
          throw new Error(`${h.explain(err)}; nothing was bought`);
        }
        const { note, action } = await credit.buy(BigInt(amount));
        const onSigned = (hash: Hex) => {
          write("purchase.json", JSON.stringify({ note, at: Date.now() }));
          signed = true;
          o.onSigned?.(hash);
        };
        return h.send(action, { ...o, onSigned });
      };
      let signed = false;
      const result = await h.act(buy, extra.signal, undefined, info, arrived);
      // It went out and failed on chain, so nothing is on its way.
      if (result.isError && signed) rmSync(file("purchase.json"), { force: true });
      return result;
    },
  );

  server.registerTool(
    "mortise_credit_ask",
    {
      title: "Ask a model on private credit",
      description:
        "Asks a language model on the vault's private AI credit and returns its answer. The server passes the call on, keeps neither the question nor the answer, and does not learn which vault pays. The first question of an hour also opens a session, which takes some seconds of proving. When an answer takes longer than one tool call may, the result has an id: call again with that id alone. mortise_credit_status lists the models.",
      inputSchema: {
        model: z.string().max(200).optional().describe("A model id from mortise_credit_status"),
        prompt: z.string().min(1).optional().describe("The question, when it is one message"),
        system: z.string().min(1).optional().describe("Instructions for the model, before the question"),
        messages: z.array(z.object({ role: z.enum(["system", "user", "assistant"]), content: z.string() })).min(1).max(200).optional().describe("A whole conversation, in place of prompt"),
        maxTokens: z.number().int().min(1).optional().describe("The most the answer may hold. The session holds what that would cost until the answer is there"),
        temperature: z.number().min(0).max(2).optional(),
        id: z.string().max(60).optional().describe("From an earlier result: the answer to wait for"),
      },
      annotations: { destructiveHint: false, idempotentHint: false, openWorldHint: true },
    },
    async ({ model, prompt, system, messages, maxTokens, temperature, id }) => {
      const arrived = Date.now();
      try {
        if (id !== undefined && !(id.startsWith("ask-") && work.has(id))) throw new Error("no answer is on its way under this id");
        if (id === undefined && (!model || (prompt === undefined) === (messages === undefined))) throw new Error("give a model, and either prompt or messages");
        const question: CreditQuestion = {
          model: model ?? "",
          messages: [...(system ? [{ role: "system", content: system }] : []), ...(messages ?? [{ role: "user", content: prompt ?? "" }])],
          ...(maxTokens === undefined ? {} : { maxTokens }),
          ...(temperature === undefined ? {} : { temperature }),
        };
        const name = id ?? `ask-${randomUUID()}`;
        const answer = await await_(name, () => credit.ask(question), arrived);
        if (answer === later) return h.ok({ status: "pending", id: name, note: "the model is still at it: call mortise_credit_ask with this id" });
        const silent = answer.text === "" ? { note: "the model said nothing it can show, as when it thought until maxTokens: ask again with more" } : {};
        return h.ok({ answer: answer.text, model: answer.model, finishReason: answer.finishReason, ...(answer.cost === undefined ? {} : { costUsd: usd(answer.cost) }), ...silent });
      } catch (err) {
        return h.fail(await why(err));
      }
    },
  );

  server.registerTool(
    "mortise_credit_session",
    {
      title: "A session for another program",
      description:
        "Opens a session of the vault's private AI credit, or goes on with the one under way, for a program that speaks the chat completions API: returns its base URL and the path of a file with its key, which only this user can read. The session ends after an hour or when its limit is spent; whoever holds the key can spend it. The key is not shown here on purpose: give the program the file, not its contents to a chat.",
      inputSchema: {},
      annotations: { destructiveHint: false, idempotentHint: true, openWorldHint: true },
    },
    async () => {
      const arrived = Date.now();
      try {
        // One that comes later is kept by the credit itself, and found by the next call.
        const session = await await_(`session ${arrived}`, () => credit.session(), arrived);
        if (session === later) return h.ok({ status: "pending", note: "the session is still being opened: call mortise_credit_session again" });
        await credit.shared(session);
        return h.ok({ baseUrl: session.url, keyFile: write("session.key", session.key), ends: when(session.ends), limitUsd: usd(session.limit), note: "ask for a stream where an answer may take long, and let the client not repeat a call by itself: the first one is paid for" });
      } catch (err) {
        return h.fail(await why(err));
      }
    },
  );

  /** The credit an exit is for: the one named, or the only one there is. */
  const exiting = async (named: number | undefined) => {
    const notes = (await standing()).filter(({ note }) => note.index !== null);
    if (named !== undefined) return named;
    if (notes.length === 1) return notes[0]!.note.note;
    throw new Error(notes.length === 0 ? "this vault holds no credit to bring back" : `say which: ${notes.map(({ note }) => `credit ${note.note} has ${usd(note.left)} USDG`).join(", ")}`);
  };
  /** Sends the way out of a purchase. One the agent may not send is kept for the vault's owner. */
  const leave = async (note: number, exit: CreditExit, signal: AbortSignal, info: Record<string, unknown>, arrived: number) => {
    const result = await h.act((o) => h.send(exit.action, o), signal, undefined, { credit: note, ...info }, arrived);
    if (!result.isError) return result;
    const unsettled = info.unsettled ? ` (${info.unsettled})` : "";
    return h.fail(new Error(`${result.content[0]!.text}. ${forOwner(note, exit)}${unsettled}`));
  };
  const which = z.number().int().min(0).optional().describe("The credit's number from mortise_credit_status, when there is more than one");

  server.registerTool(
    "mortise_credit_close",
    {
      title: "Bring back unspent credit",
      description:
        "Closes private AI credit and brings what is left of it back to the vault, with the server's agreement, in one transaction. Ends the session it pays for. The server sees which purchase is closed, so call this some hours after the last session when there is time. Takes some seconds of proving; when that outlasts the call, call again.",
      inputSchema: { credit: which },
      annotations: { destructiveHint: true, idempotentHint: true, openWorldHint: true },
    },
    async ({ credit: named }, extra) => {
      const arrived = Date.now();
      try {
        const note = await exiting(named);
        const exit = await await_(`close ${note}`, () => credit.close(note), arrived - PATIENCE_MS / 2);
        if (exit === later) return h.ok({ status: "pending", note: "the closing is still being proven: call mortise_credit_close again" });
        return await leave(note, exit, extra.signal, { backUsd: usd(exit.payout) }, arrived);
      } catch (err) {
        return h.fail(new Error(`${h.explain(err)}; nothing was sent`));
      }
    },
  );

  server.registerTool(
    "mortise_credit_escape",
    {
      title: "Leave without the credit server",
      description:
        "Only when mortise_credit_close fails because the credit server is gone or refuses: brings credit back from the pool without it. The pool pays after 7 days, and this server then sends the last step. A session that is not settled costs 2 USDG of it.",
      inputSchema: { credit: which, insist: z.boolean().default(false).describe("true only after an earlier escape of this credit was cancelled, which may cost another 2 USDG") },
      annotations: { destructiveHint: true, idempotentHint: false, openWorldHint: true },
    },
    async ({ credit: named, insist }, extra) => {
      const arrived = Date.now();
      try {
        const note = await exiting(named);
        const exit = await credit.escape(note, insist);
        const info = { paysUsd: usd(exit.payout), after: "7 days", ...(exit.unsettled ? { unsettled: "a session is not settled, which may take 2 USDG off" } : {}) };
        return await leave(note, exit, extra.signal, info, arrived);
      } catch (err) {
        return h.fail(new Error(`${h.explain(err)}; nothing was sent`));
      }
    },
  );
}
