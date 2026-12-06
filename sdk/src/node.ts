import { closeSync, fsyncSync, mkdirSync, openSync, readFileSync, renameSync, statSync, unlinkSync, writeSync, constants } from "node:fs";
import { hostname } from "node:os";
import { join } from "node:path";
import { isAddress, isHex, type Hex } from "viem";
import type { HssIndexRecord, HssIndexStore } from "./hssIndex.ts";

/**
 * An HSS index store in a directory of this machine: one file per key (named by its quantumId), written to a
 * temporary file, flushed, renamed into place and the directory flushed, under a lock file that only one process
 * holds at a time. A lock left by a process that crashed inside an update is refused, not taken over: remove it by
 * hand once sure no process uses the key. Never back this directory up, sync it or copy it to another machine.
 */
export function fileIndexStore(dir: string, quantumId: Hex): HssIndexStore {
  if (!isHex(quantumId) || quantumId.length !== 34) throw new Error("quantumId must be 16 bytes");
  mkdirSync(dir, { recursive: true, mode: 0o700 });
  // Whoever can write here could lower a record and make an index sign twice: only the owner may.
  const own = (path: string, what: string) => {
    const st = statSync(path);
    if (typeof process.getuid === "function" && st.uid !== process.getuid()) throw new Error(`${what} ${path} belongs to another user`);
    if ((st.mode & 0o022) !== 0) throw new Error(`${what} ${path} is writable by other users; run chmod go-w on it`);
  };
  own(dir, "the HSS index directory");
  const file = join(dir, `${quantumId.toLowerCase()}.json`);
  const lock = `${file}.lock`;

  const read = (): HssIndexRecord | undefined => {
    let text: string;
    try {
      own(file, "the HSS index record");
      text = readFileSync(file, "utf8");
    } catch (err) {
      if ((err as NodeJS.ErrnoException).code === "ENOENT") return undefined;
      throw err;
    }
    const r = JSON.parse(text) as { quantumId?: string; next?: unknown; base?: unknown; contract?: unknown; generation?: unknown; count?: unknown };
    const ok = (v: unknown) => Number.isInteger(v) && (v as number) >= 0;
    if (
      r.quantumId?.toLowerCase() !== quantumId.toLowerCase() ||
      !ok(r.next) ||
      !ok(r.base) ||
      (r.contract !== undefined && !isAddress(String(r.contract))) ||
      (r.generation !== undefined && !ok(r.generation)) ||
      (r.count !== undefined && !ok(r.count))
    ) {
      throw new Error(`${file} is not an index record of this key`);
    }
    return {
      next: r.next as number,
      base: r.base as number,
      ...(r.contract ? { contract: r.contract as Hex } : {}),
      ...(r.generation !== undefined ? { generation: r.generation as number } : {}),
      ...(r.count !== undefined ? { count: r.count as number } : {}),
    };
  };

  const write = (r: HssIndexRecord) => {
    const tmp = `${file}.${process.pid}.tmp`;
    const fd = openSync(tmp, constants.O_WRONLY | constants.O_CREAT | constants.O_TRUNC, 0o600);
    try {
      writeSync(fd, `${JSON.stringify({ quantumId: quantumId.toLowerCase(), ...r })}\n`);
      fsyncSync(fd);
    } finally {
      closeSync(fd);
    }
    renameSync(tmp, file);
    const d = openSync(dir, constants.O_RDONLY);
    try {
      fsyncSync(d);
    } finally {
      closeSync(d);
    }
  };

  return {
    async update(fn) {
      let fd: number | undefined;
      // Another update holds the lock for milliseconds; a lock still there after five seconds is one a crashed
      // process left, and is never taken over.
      for (let tries = 0; fd === undefined; tries++) {
        try {
          fd = openSync(lock, constants.O_WRONLY | constants.O_CREAT | constants.O_EXCL, 0o600);
        } catch (err) {
          if ((err as NodeJS.ErrnoException).code !== "EEXIST") throw err;
          if (tries < 100) {
            await new Promise((r) => setTimeout(r, 50));
            continue;
          }
          let holder = "";
          try {
            holder = readFileSync(lock, "utf8").trim();
          } catch {
            // Gone in between.
          }
          throw new Error(`the HSS index of this key is locked by ${holder || "another process"} (${lock}); if no process uses it, check, then remove the lock`);
        }
      }
      try {
        writeSync(fd, `${hostname()} pid ${process.pid} since ${new Date().toISOString()}\n`);
        fsyncSync(fd);
        const { record, result } = await fn(read());
        if (record) write(record);
        return result;
      } finally {
        closeSync(fd);
        unlinkSync(lock);
      }
    },
  };
}
