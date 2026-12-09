import type { Address, PublicClient } from "viem";
import { bellwetherGuardAbi, bellwetherLadderAbi } from "./abis.ts";
import { mortise } from "./addresses.ts";

/** What each Bellwether signal level means, from the ladder's rungs and speed tests. */
export const QUANTUM_SIGNAL_MEANING = [
  "Level 0: no rung of 160 bits or more has fallen, and no 144-bit speed test was answered within a day.",
  "Level 1: a rung of 160 bits or more fell, or a 144-bit speed test was answered within a day.",
  "Level 2: a rung of 176 bits or more fell, or a 160-bit speed test was answered within a day.",
  "Level 3: a rung of 192 bits or more fell, or a 176-bit speed test was answered within a day.",
] as const;

export interface QuantumSignal {
  block: bigint;
  /** 0 to 3, read from BellwetherLadder.signal(). */
  signal: number;
  meaning: string;
  /** The largest rung, in bits, whose discrete logarithm has been revealed. */
  highestFallenBits: bigint;
  /** ETH in the research pot, in wei. */
  pot: bigint;
  speedTests: bigint;
  vault?: {
    address: Address;
    /** 0 when the vault does not follow Bellwether; otherwise the signal at which any wallet may pause it. */
    level: number;
    /** The signal at which the vault was last paused through Bellwether, 0 if never or cleared. */
    pausedAtSignal: number;
    /** True when BellwetherGuard.trigger(vault) would pause the vault now. */
    canTrigger: boolean;
  };
}

/**
 * Reads the Bellwether quantum signal, all at one block, and, with `vault`, how that vault follows it: the level at
 * which any wallet may pause it through BellwetherGuard, and whether a pause can be sent now.
 */
export async function quantumSignal(client: PublicClient, vault?: Address): Promise<QuantumSignal> {
  const blockNumber = await client.getBlockNumber();
  const at = { blockNumber } as const;
  const [signal, highestFallenBits, pot, speedTests] = await Promise.all([
    client.readContract({ address: mortise.bellwetherLadder, abi: bellwetherLadderAbi, functionName: "signal", ...at }),
    client.readContract({ address: mortise.bellwetherLadder, abi: bellwetherLadderAbi, functionName: "highestFallenBits", ...at }),
    client.readContract({ address: mortise.bellwetherLadder, abi: bellwetherLadderAbi, functionName: "potBalance", ...at }),
    client.readContract({ address: mortise.bellwetherLadder, abi: bellwetherLadderAbi, functionName: "speedTestCount", ...at }),
  ]);
  const out: QuantumSignal = { block: blockNumber, signal, meaning: QUANTUM_SIGNAL_MEANING[signal] ?? "", highestFallenBits, pot, speedTests };
  if (vault) {
    const [level, pausedAtSignal, canTrigger] = await Promise.all([
      client.readContract({ address: mortise.bellwetherGuard, abi: bellwetherGuardAbi, functionName: "levelOf", args: [vault], ...at }),
      client.readContract({ address: mortise.bellwetherGuard, abi: bellwetherGuardAbi, functionName: "pausedAtSignal", args: [vault], ...at }),
      client.readContract({ address: mortise.bellwetherGuard, abi: bellwetherGuardAbi, functionName: "canTrigger", args: [vault], ...at }),
    ]);
    out.vault = { address: vault, level, pausedAtSignal, canTrigger };
  }
  return out;
}
