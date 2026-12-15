/**
 * Whether a failed read means the contract said no: it reverted, or returned nothing for a function it does not
 * have. Read by name, since the caller's client may come from another copy of viem, so instanceof cannot be relied
 * on. viem also names an internal RPC error (-32603) a revert, so a revert counts only with the node's own sign of
 * one. Any other failure means the chain did not answer, and the caller throws it.
 */
export function contractSaidNo(err: unknown): boolean {
  let reverted = false;
  let byNode = false;
  for (let e: unknown = err, depth = 0; e && typeof e === "object" && depth < 20; depth++, e = (e as { cause?: unknown }).cause) {
    const x = e as { name?: unknown; code?: unknown; details?: unknown; shortMessage?: unknown; message?: unknown };
    if (x.name === "ContractFunctionZeroDataError") return true;
    if (x.name === "ContractFunctionRevertedError") reverted = true;
    if (x.code === 3 || [x.details, x.shortMessage, x.message].some((m) => typeof m === "string" && /execution reverted/i.test(m))) byNode = true;
  }
  return reverted && byNode;
}
