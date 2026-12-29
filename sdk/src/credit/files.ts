// The files a vault's private credit is kept in, for programs of one machine that share them.
import { closeSync, constants, fsyncSync, linkSync, mkdirSync, openSync, readFileSync, renameSync, rmSync, statSync, unlinkSync, utimesSync, writeFileSync } from "node:fs";
import { randomUUID } from "node:crypto";
import { hostname } from "node:os";
import { dirname, join } from "node:path";

const codeOf = (err: unknown) => (err as NodeJS.ErrnoException).code;

/** Refuses a file or directory that belongs to someone else or that others can read. */
function own(path: string) {
  const st = statSync(path);
  if (typeof process.getuid === "function" && st.uid !== process.getuid()) throw new Error(`${path} belongs to another user`);
  if (process.platform !== "win32" && (st.mode & 0o077) !== 0) throw new Error(`${path} is open to other users: run chmod go-rwx on it`);
}

function sync(path: string) {
  // Windows cannot open a directory to flush it.
  if (process.platform === "win32") return;
  const fd = openSync(path, constants.O_RDONLY);
  try {
    fsyncSync(fd);
  } finally {
    closeSync(fd);
  }
}

function write(path: string, text: string) {
  const fd = openSync(path, "w", 0o600);
  try {
    // Unlike writeSync, it writes all of it or throws.
    writeFileSync(fd, text);
    fsyncSync(fd);
  } finally {
    closeSync(fd);
  }
}

/** Puts a new file in the place of another, whole or not at all, and past a crash. */
export function replaceFile(path: string, text: string) {
  write(`${path}.new`, text);
  renameSync(`${path}.new`, path);
  sync(dirname(path));
}

/** Puts a file where there is none yet, whole or not at all, and past a crash. */
export function createFile(path: string, text: string) {
  const beside = `${path}.${randomUUID()}`;
  try {
    write(beside, text);
    linkSync(beside, path);
  } finally {
    rmSync(beside, { force: true });
  }
  sync(dirname(path));
}

/** A file's text, or null when there is none. */
export function readOwn(path: string): string | null {
  try {
    own(path);
    return readFileSync(path, "utf8");
  } catch (err) {
    if (codeOf(err) === "ENOENT") return null;
    throw err;
  }
}

export function ownDirectory(path: string) {
  mkdirSync(path, { recursive: true, mode: 0o700 });
  own(path);
}

/** How often a lock is marked by its holder. */
const MARK = 2_000;
/** A lock not marked for this long is nobody's. */
const LOST = 120_000;
/** One not marked for this long is, when its process is gone or is this very one, which knows nothing of it. */
const BEFORE = 4 * MARK;

interface Holder {
  pid: number;
  host: string;
  token: string;
}

function holderOf(path: string): Holder | undefined {
  try {
    return JSON.parse(readFileSync(path, "utf8")) as Holder;
  } catch {
    // Gone in between, or not written yet.
    return undefined;
  }
}

const ageOf = (path: string) => Date.now() - (statSync(path, { throwIfNoEntry: false })?.mtimeMs ?? Date.now());

function gone(path: string): boolean {
  const [holder, age] = [holderOf(path), ageOf(path)];
  if (age > LOST) return true;
  // Its process may be in another container of the same name, and is not gone while it marks the lock.
  if (age < BEFORE) return false;
  if (!holder || holder.pid === process.pid) return true;
  // One on another machine or in another container cannot be asked.
  if (holder.host !== hostname()) return false;
  try {
    process.kill(holder.pid, 0);
    return false;
  } catch (err) {
    return codeOf(err) === "ESRCH";
  }
}

/** Removes the lock of a process that is gone. Two that find it do so one after the other, so neither takes a new one. */
function clear(path: string) {
  const turn = `${path}.turn`;
  try {
    closeSync(openSync(turn, "wx", 0o600));
  } catch (err) {
    if (codeOf(err) !== "EEXIST") throw err;
    // A turn takes no time, so this one was cut off.
    if (ageOf(turn) > BEFORE) rmSync(turn, { force: true });
    return;
  }
  try {
    if (gone(path)) rmSync(path, { force: true });
  } finally {
    rmSync(turn, { force: true });
  }
}

export interface Lock {
  /** Throws if another has it by now, which can be when this machine slept. */
  check(): void;
  release(): void;
}

/** Waits for a lock file for up to `ms`. */
export async function lockFile(path: string, ms: number): Promise<Lock> {
  const [token, until] = [randomUUID(), Date.now() + ms];
  for (;;) {
    try {
      writeFileSync(path, JSON.stringify({ pid: process.pid, host: hostname(), token } satisfies Holder), { flag: "wx", mode: 0o600 });
      break;
    } catch (err) {
      if (codeOf(err) !== "EEXIST") throw err;
    }
    if (gone(path)) clear(path);
    else if (Date.now() >= until) throw new Error(`another program works on this vault's credit now (process ${holderOf(path)?.pid ?? "unknown"}): try again in a minute`);
    await new Promise((r) => setTimeout(r, 50));
  }
  const ours = () => holderOf(path)?.token === token;
  const mark = setInterval(() => {
    try {
      if (ours()) utimesSync(path, new Date(), new Date());
    } catch {
      // `check` tells whether it is still held.
    }
  }, MARK);
  mark.unref();
  return {
    check() {
      if (!ours()) throw new Error("another program took over this vault's credit");
    },
    release() {
      clearInterval(mark);
      if (ours()) unlinkSync(path);
    },
  };
}

export const creditFiles = (dir: string) => ({
  seed: join(dir, "seed"),
  state: join(dir, "state.json"),
  sessions: join(dir, "sessions.json"),
  overcharged: join(dir, "overcharged.json"),
  lock: join(dir, "lock"),
});
