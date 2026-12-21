/**
 * Tenny, the agent of Mortise, publishes what it reads from Robinhood Chain over a plain JSON API: the Bellwether
 * signal and the day's speed tests, its daily reports, the quantum exposure map of the chain, a live check of any
 * vault, and answers to questions written only from that data. These functions read it without a browser.
 */

export const TENNY_API = "https://tenny.mortiseagentvault.xyz";

export interface TennyOptions {
  /** Default TENNY_API. */
  baseUrl?: string;
  /** Default globalThis.fetch. */
  fetch?: typeof fetch;
  /** Default 20 s for reads and 100 s for askTenny (the server takes up to about 95 s for a question). */
  timeoutMs?: number;
  signal?: AbortSignal;
}

/** An answer of the Tenny API that is not a success. `status` is the HTTP status: 404 for a day with no data, 429
 * when this sender asked too often, 503 when today's answers are used up, 502 when the chain or the model did not
 * answer. */
export class TennyApiError extends Error {
  readonly status: number;
  constructor(status: number, message: string) {
    super(message);
    this.name = "TennyApiError";
    this.status = status;
  }
}

export interface TennySpeedTest {
  /** Size of the speed test's discrete logarithm, in bits. */
  bits: number;
  id: number | null;
  /** "open", "sealed", "sealed-by-other", "missed" or "reverted". */
  status: string;
  openTx: string | null;
  sealTx: string | null;
}

export interface TennyReport {
  /** UTC day, YYYY-MM-DD. */
  day: string;
  /** The model's two to four sentences, checked against the facts; null when none passed the check. */
  summary: string | null;
  model: string | null;
  /** The full report, every line from the chain. */
  text?: string;
  readAtBlock: number;
  /** Unix seconds. */
  readAt: number;
  bellwether: {
    signal: number;
    highestFallenBits: number;
    fallenRungs: number;
    speedTestCount: number;
    /** Wei, as a decimal string. */
    researchPotWei: string | null;
  };
  speedTests: TennySpeedTest[];
  /** Speed tests whose 24-hour answer window closed that day. */
  answerWindowsClosed: { id: number; bits: number; sealed: boolean; answered: boolean }[];
  /** Creator fees Tenny claimed and sent to the research pot, wei as decimal strings. */
  distribute: { claimedWei: string; toPotWei: string; tx: string }[];
  /** Vaults Tenny paused through BellwetherGuard that day. */
  pausesSent: { vault: string; tx: string }[];
  warnings: string[];
}

export interface TennyStatus {
  block: number;
  /** Unix seconds. */
  blockTime: number;
  /** 0 to 3, BellwetherLadder.signal() now. */
  bellwetherSignal: number;
  /** Read now from the ladder. researchPotWei is wei as a decimal string. */
  bellwether: { highestFallenBits: number; speedTestCount: number; researchPotWei: string };
  operator: { address: string; balanceWei: string };
  vault: { address: string; paused: boolean };
  lease: { address: string; live: boolean; until: number; daysLeft: number };
  raetoCredit: { balanceUsd: number | null; error?: string };
  askBudget: { dailyUsd: number; spentTodayUsd: number };
  latestReport: Omit<TennyReport, "text"> | null;
  /** Day of the newest exposure map, or null before the first one. */
  exposureMapDay: string | null;
}

/** Rights of one kind, counted by who holds them in the end (through Safes, timelocks and proxy admins). */
export interface ExposureCount {
  /** An ECDSA key whose public key is on-chain, or a Safe or timelock such keys control. */
  exposed: number;
  /** An ECDSA key that has not signed on-chain yet. */
  key: number;
  /** Held behind post-quantum keys. */
  pq: number;
  /** A holder of another kind, or one that could not be followed. */
  other: number;
}

/**
 * The quantum exposure map of Robinhood Chain on one day: the rights to change contracts (ownership and upgrades)
 * counted by the kind of key behind them, with no address of any holder. A lower bound: it counts what can be read
 * on-chain.
 */
export interface ExposureMap {
  day: string;
  /** The block the map was read at, and its time in unix seconds. */
  block: number;
  blockTime: number;
  lowerBound: true;
  rights: { owner: ExposureCount; upgrade: ExposureCount };
  /** How many of the rights reach their holder through a Safe or a timelock. */
  through: { owner: { safe: number; timelock: number }; upgrade: { safe: number; timelock: number } };
  safes: { holding: number; allSignersEcdsa: number; exposedKeysMeetThreshold: number };
  timelocks: { holding: number; exposedPath: number };
  /** Distinct exposed keys that hold a right themselves. */
  exposedKeysHoldingDirectly: number;
  /** The previous map's totals, for the change since then. */
  previous: { day: string; rights: { owner: ExposureCount; upgrade: ExposureCount } } | null;
}

export interface TennyVaultCheck {
  address: string;
  isContract: boolean;
  /** True for a key that delegates to contract code (EIP-7702). */
  delegated: boolean;
  /** True when one of Mortise's lock checks says the vault is locked with post-quantum keys. */
  lockedPostQuantum: boolean;
  /** 0 when the vault does not follow Bellwether; otherwise the signal at which any wallet may pause it. */
  bellwetherLevel: number;
  paused: boolean;
  note: string;
}

export interface TennyAnswer {
  /** Plain English sentences that Tenny writes from the chain, its files and the docs index; a model only picks
   * which topics and docs pages answer the question. */
  answer: string;
  /** The topics the answer covers: signal, rungs, speed_tests, research_pot, report, exposure, exposure_paths, tenny. */
  topics: string[];
  model: string | null;
  /** The links in the answer, all from Tenny's data or the Mortise docs. */
  sources: string[];
  /** The block the live data was read at; null when Tenny's data did not answer the question. */
  dataBlock: number | null;
  /** For a question that names addresses: their vault checks. Such questions are answered from the checks alone. */
  vaultChecks?: TennyVaultCheck[];
}

const ADDRESS = /^0x[0-9a-fA-F]{40}$/;
const DAY = /^\d{4}-\d{2}-\d{2}$/;

async function call<T>(path: string, o: TennyOptions, init?: { method: string; body: string }, defaultMs = 20_000): Promise<T> {
  const f = o.fetch ?? globalThis.fetch;
  if (!f) throw new Error("no fetch: pass options.fetch");
  // One signal for the caller's and the timeout, without AbortSignal.any (Node 20.3 and later only).
  const ctl = new AbortController();
  const timer = setTimeout(() => ctl.abort(new DOMException("the Tenny API did not answer in time", "TimeoutError")), o.timeoutMs ?? defaultMs);
  const onAbort = () => ctl.abort(o.signal?.reason);
  if (o.signal?.aborted) onAbort();
  else o.signal?.addEventListener("abort", onAbort, { once: true });
  const signal = ctl.signal;
  const url = (o.baseUrl ?? TENNY_API).replace(/\/+$/, "") + path;
  let res: Response;
  let text: string;
  try {
    res = await f(url, {
      method: init?.method ?? "GET",
      body: init?.body,
      headers: init ? { "content-type": "application/json", accept: "application/json" } : { accept: "application/json" },
      signal,
    });
    text = await res.text();
  } finally {
    clearTimeout(timer);
    o.signal?.removeEventListener("abort", onAbort);
  }
  let body: unknown;
  try {
    body = JSON.parse(text);
  } catch {
    throw new TennyApiError(res.status, `the Tenny API answered ${res.status} with something that is not JSON`);
  }
  if (!res.ok) {
    const msg = (body as { error?: unknown } | null)?.error;
    throw new TennyApiError(res.status, typeof msg === "string" ? msg : `the Tenny API answered ${res.status}`);
  }
  return body as T;
}

const which = (day: string | undefined) => {
  if (day === undefined || day === "latest") return "latest";
  if (!DAY.test(day)) throw new Error(`a day is YYYY-MM-DD (UTC), not ${day}`);
  return day;
};

/** Bellwether, Tenny's gas, lease and vault, read live; the latest report without its full text. */
export async function getTennyStatus(o: TennyOptions = {}): Promise<TennyStatus> {
  return call("/api/v1/status", o);
}

/** Tenny's daily report of `day` (UTC, YYYY-MM-DD), the latest by default. */
export async function getTennyReport(day?: string, o: TennyOptions = {}): Promise<TennyReport> {
  return call(`/api/v1/reports/${which(day)}`, o);
}

/** The days with a daily report, oldest first. */
export async function listTennyReports(o: TennyOptions = {}): Promise<string[]> {
  return (await call<{ days: string[] }>("/api/v1/reports", o)).days;
}

/** The quantum exposure map of `day`, the latest by default. Totals only, never the address of a holder. */
export async function getExposureMap(day?: string, o: TennyOptions = {}): Promise<ExposureMap> {
  return call(`/api/v1/exposure/${which(day)}`, o);
}

/** The days with an exposure map, oldest first. */
export async function listExposureMaps(o: TennyOptions = {}): Promise<string[]> {
  return (await call<{ days: string[] }>("/api/v1/exposure", o)).days;
}

/** Whether `address` is a vault locked with post-quantum keys, its Bellwether level and whether it is paused. */
export async function tennyVaultCheck(address: string, o: TennyOptions = {}): Promise<TennyVaultCheck> {
  if (!ADDRESS.test(address)) throw new Error(`not an address: ${address}`);
  return call(`/api/v1/vault/${address}`, o);
}

/**
 * Asks Tenny a question in English, at most 500 characters. A question that names any address is answered from the
 * vault checks of up to three of them, with no model. For any other question a model picks the topics and Mortise
 * docs pages that answer it, and Tenny writes the answer from the chain, its own files and the docs index. Limited
 * per sender, per hour and per day.
 */
export async function askTenny(question: string, o: TennyOptions = {}): Promise<TennyAnswer> {
  const q = question.trim();
  if (!q) throw new Error("the question is empty");
  if (q.length > 500) throw new Error("a question is at most 500 characters");
  return call("/api/v1/ask", o, { method: "POST", body: JSON.stringify({ question: q }) }, 100_000);
}
