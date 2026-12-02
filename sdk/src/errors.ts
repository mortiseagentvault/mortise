import { decodeErrorResult, type Abi, type Hex } from "viem";
import * as abis from "./abis.ts";

// Every error any Mortise contract, the EntryPoint or Safe7579 can raise, deduplicated by signature.
const errorAbi: Abi = (() => {
  const seen = new Set<string>();
  const out: Abi[number][] = [];
  for (const abi of Object.values(abis) as Abi[]) {
    for (const item of abi) {
      if (item.type !== "error") continue;
      const key = `${item.name}(${item.inputs.map((i) => i.type).join(",")})`;
      if (seen.has(key)) continue;
      seen.add(key);
      out.push(item);
    }
  }
  return out;
})();

/** A contract error decoded from its revert data, or undefined when the data matches none of them. */
export function decodeMortiseError(data: Hex): { name: string; args: readonly unknown[] } | undefined {
  try {
    const r = decodeErrorResult({ abi: errorAbi, data });
    return { name: r.errorName, args: r.args ?? [] };
  } catch {
    return undefined;
  }
}

/**
 * The revert data inside an error, if any. Checks the error's shape rather than its class, so it works when the
 * error comes from another copy of viem than the SDK's own (an app that installs a different viem version).
 */
export function revertData(err: unknown): Hex | undefined {
  const hex = (v: unknown): Hex | undefined => (typeof v === "string" && v.startsWith("0x") && v.length >= 10 ? (v as Hex) : undefined);
  let found: Hex | undefined;
  let e: unknown = err;
  // A viem error nests the cause that carries the data; a RootCallError carries it itself.
  for (let depth = 0; e && typeof e === "object" && depth < 20; depth++) {
    const data = (e as { data?: unknown }).data;
    found = hex(data) ?? hex((e as { raw?: unknown }).raw) ?? (data && typeof data === "object" ? hex((data as { data?: unknown }).data) : undefined);
    if (found) return found;
    e = (e as { cause?: unknown }).cause;
  }
  return undefined;
}

/** The Mortise error name behind a failed call, such as "CapExceeded", or undefined. */
export function mortiseErrorName(err: unknown): string | undefined {
  const data = revertData(err);
  return data ? decodeMortiseError(data)?.name : undefined;
}
