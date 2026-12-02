import type { Address, ContractFunctionArgs, Hex, PublicClient } from "viem";
import { automationAbi, dcaAbi, rebalanceAbi } from "./abis.ts";
import { mortise } from "./addresses.ts";
import type { Action } from "./actions.ts";

/**
 * Module states, built and checked by each module's own encoder so the SDK never re-implements the layout.
 * Enable a module with gate.setModule(module, true, state), and give the module (as actor) adapter access,
 * markets and caps like an agent.
 */
export const moduleState = {
  /** The same action every `interval` seconds, `runs` times from `firstAt`; only `keeper` may trigger it. */
  dca: (client: PublicClient, a: { action: Action; keeper: Address; interval: bigint; firstAt: bigint; runs: number }): Promise<Hex> =>
    client.readContract({ address: mortise.dca, abi: dcaAbi, functionName: "encodePlan", args: [a.action, a.keeper, a.interval, a.firstAt, a.runs] }),

  /** Up to eight tasks: scheduled, recurring or price-triggered actions, each run by its own keeper. */
  automation: (client: PublicClient, tasks: ContractFunctionArgs<typeof automationAbi, "pure", "encodeTasks">[0]): Promise<Hex> =>
    client.readContract({ address: mortise.automation, abi: automationAbi, functionName: "encodeTasks", args: [tasks] }),

  /** Token pairs kept near a target share of their Chainlink value. */
  rebalance: (client: PublicClient, pairs: ContractFunctionArgs<typeof rebalanceAbi, "pure", "encodePairs">[0]): Promise<Hex> =>
    client.readContract({ address: mortise.rebalance, abi: rebalanceAbi, functionName: "encodePairs", args: [pairs] }),
};
