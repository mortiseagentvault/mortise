// The window of an x402 payment, from the seller's terms: its maxTimeoutSeconds, at most an hour, or for a seller
// that names extra.minValidSeconds, at least five minutes past it and at most the day the escrow and X402PayerAdapter
// accept. No chain needed.
import assert from "node:assert/strict";
import { test } from "node:test";
import { getAddress } from "viem";
import { robinhoodUsdg, x402Terms, type X402Required } from "@mortiseagentvault/sdk";

// The 402 answer Idlex (idlex.network) gave on 10 Dec 2026 to POST /api/network/x402/jobs for a text job.
const IDLEX: X402Required = {
  x402Version: 1,
  accepts: [
    {
      scheme: "exact",
      network: "eip155:4663",
      maxAmountRequired: "500",
      resource: "https://www.idlex.network/api/network/x402/jobs",
      description: "Idlex text job, cheapest (0.0005 USDG), charged only once verified",
      mimeType: "application/json",
      payTo: "0x7EF6C1C8e60E93dBb7332572FA912d32Ef551c8c",
      maxTimeoutSeconds: 10800,
      asset: "0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168",
      extra: { name: "Global Dollar", version: "1", chainId: 4663, minValidSeconds: 7200, prefer: "cheapest", listed: "500" },
    },
  ],
};

const wall = () => BigInt(Math.floor(Date.now() / 1000));
const terms = (extra: Record<string, unknown>, chainNow = wall()) =>
  x402Terms({ ...IDLEX.accepts[0]!, maxTimeoutSeconds: undefined, extra: undefined, ...extra }, chainNow);
const window = (t: ReturnType<typeof x402Terms>, chainNow: bigint) => t.validBefore - (chainNow > wall() ? chainNow : wall());

test("a payment to Idlex stays valid for its maxTimeoutSeconds, past its minValidSeconds", () => {
  const chainNow = wall();
  const t = x402Terms(robinhoodUsdg(IDLEX), chainNow);
  assert.equal(t.to, getAddress("0x7EF6C1C8e60E93dBb7332572FA912d32Ef551c8c"));
  assert.equal(t.value, 500n);
  const w = window(t, chainNow);
  // Date.now may tick between the two reads.
  assert.ok(w === 10_800n || w === 10_799n, `window ${w}`);
  assert.ok(t.validAfter <= chainNow - 600n);
});

test("a seller without minValidSeconds gets its maxTimeoutSeconds, at most an hour, as before", () => {
  const now = wall();
  const near = (t: ReturnType<typeof x402Terms>, want: bigint) => {
    const w = window(t, now);
    assert.ok(w === want || w === want - 1n, `window ${w}, want ${want}`);
  };
  near(terms({ maxTimeoutSeconds: 120 }, now), 120n);
  near(terms({ maxTimeoutSeconds: 10_800 }, now), 3_600n);
  near(terms({ maxTimeoutSeconds: 7 * 86_400 }, now), 3_600n);
  near(terms({}, now), 300n);
  near(terms({ maxTimeoutSeconds: 10 }, now), 60n);
  near(terms({ maxTimeoutSeconds: 1e400 }, now), 3_600n);
  for (const bad of ["bad", -5, 0, null, Number.NaN]) near(terms({ maxTimeoutSeconds: bad as unknown as number }, now), 300n);
});

test("a seller with minValidSeconds gets at least five minutes past it, whatever its maxTimeoutSeconds", () => {
  const now = wall();
  const near = (t: ReturnType<typeof x402Terms>, want: bigint) => {
    const w = window(t, now);
    assert.ok(w === want || w === want - 1n, `window ${w}, want ${want}`);
  };
  near(terms({ maxTimeoutSeconds: 300, extra: { minValidSeconds: 7_200 } }, now), 7_500n);
  near(terms({ maxTimeoutSeconds: 7_200, extra: { minValidSeconds: 7_200 } }, now), 7_500n);
  near(terms({ extra: { minValidSeconds: "7200" } }, now), 7_500n);
  near(terms({ extra: { minValidSeconds: 7_200.5 } }, now), 7_501n);
  near(terms({ maxTimeoutSeconds: "bad" as unknown as number, extra: { minValidSeconds: 600 } }, now), 900n);
  near(terms({ maxTimeoutSeconds: 20_000, extra: { minValidSeconds: 600 } }, now), 20_000n);
  near(terms({ maxTimeoutSeconds: 300, extra: { minValidSeconds: 0 } }, now), 300n);
});

test("the window never passes the day the contracts accept, whichever clock is ahead", () => {
  const now = wall();
  const long = { maxTimeoutSeconds: 7 * 86_400, extra: { minValidSeconds: 600 } };
  const t = terms(long, now);
  assert.ok(t.validBefore - now <= 86_400n - 60n);
  assert.ok(t.validBefore - now >= 86_400n - 61n);
  assert.ok(terms({ maxTimeoutSeconds: 1e400, extra: { minValidSeconds: 600 } }, now).validBefore - now <= 86_400n - 60n);
  // This machine's clock 1000 seconds ahead of the chain's: validBefore still within a day of the chain's time.
  const behind = now - 1_000n;
  assert.ok(terms(long, behind).validBefore - behind <= 86_400n - 60n);
  // The chain's clock ahead of this machine's.
  const ahead = now + 5_000n;
  assert.equal(terms(long, ahead).validBefore - ahead, 86_400n - 60n);
  assert.equal(terms({ maxTimeoutSeconds: 10_800, extra: { minValidSeconds: 7_200 } }, ahead).validBefore - ahead, 10_800n);
  // Fractions round up, never below what the seller asks.
  assert.equal(terms({ extra: { minValidSeconds: 7_200.5 } }, ahead).validBefore - ahead, 7_501n);
  assert.equal(terms({ maxTimeoutSeconds: 120.5 }, ahead).validBefore - ahead, 121n);
});

test("terms no Mortise payment can meet are refused before anything is paid", () => {
  assert.throws(() => terms({ maxTimeoutSeconds: 300, extra: { minValidSeconds: 2 * 86_400 } }), /a Mortise payment stays open at most \d+; nothing was paid/);
  assert.throws(() => terms({ maxTimeoutSeconds: 300, extra: { minValidSeconds: 86_400 - 300 } }), /nothing was paid/);
  assert.throws(() => terms({ extra: { minValidSeconds: 1e400 } }), /valid forever; nothing was paid/);
  // This machine's clock more than a day ahead of the chain's.
  assert.throws(() => terms({ maxTimeoutSeconds: 300 }, wall() - 2n * 86_400n), /seconds ahead of the chain's; nothing was paid/);
});
