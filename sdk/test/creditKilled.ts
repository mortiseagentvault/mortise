// Asks a question on a vault's credit and settles it, and is killed at one step: credit.test.ts says where.
import { creditPool } from "../src/index.ts";
import { VaultCredit } from "../src/credit/index.ts";

const { dir, vault, rpcUrl, pool, question, step } = JSON.parse(process.argv[2]!);
let at = 0;
const here = () => {
  if (at++ === step) process.kill(process.pid, "SIGKILL");
};
const watched: typeof fetch = async (url, init) => {
  here();
  const answer = await fetch(url, init);
  here();
  return answer;
};
const credit = new VaultCredit({ dir, vault, rpcUrl, pool: { ...pool, cap: creditPool.cap, limit: creditPool.limit }, fetch: watched });
await credit.ask(question);
await credit.finish();
