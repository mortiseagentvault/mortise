// The Tenny API read through the SDK. TENNY_TEST_URL points at a Tenny API (a local one serving real chain data in
// CI-less runs, or the public one); without it the tests are skipped.
import assert from "node:assert/strict";
import { test } from "node:test";
import { TennyApiError, askTenny, getExposureMap, getTennyReport, getTennyStatus, listExposureMaps, listTennyReports, mortise, tennyVaultCheck } from "../src/index.ts";

const baseUrl = process.env.TENNY_TEST_URL;
const o = { baseUrl };
const skip = baseUrl ? false : "TENNY_TEST_URL is not set";
const tennyVault = "0x1B0c43eC6afb293dC07D67Ee1d5C65Cb11BB0A70";

test("status, reports and the exposure map", { skip }, async () => {
  const s = await getTennyStatus(o);
  assert.ok(s.block > 140_000_000 && s.bellwetherSignal >= 0 && s.bellwetherSignal <= 3);
  assert.equal(s.vault.address.toLowerCase(), tennyVault.toLowerCase());
  assert.match(s.operator.balanceWei, /^\d+$/);
  const days = await listTennyReports(o);
  assert.ok(days.length > 0);
  const r = await getTennyReport(undefined, o);
  assert.ok(days.includes(r.day), r.day);
  assert.ok(r.text?.startsWith("Tenny daily report"));
  assert.deepEqual(await getTennyReport(r.day, o), r);
  const maps = await listExposureMaps(o);
  // Before Tenny's first full scan there is no map yet, and the latest is a 404 (unless the first one lands meanwhile).
  const m = await getExposureMap(undefined, o).catch((e: unknown) => {
    assert.ok(maps.length === 0 && e instanceof TennyApiError && e.status === 404, String(e));
    return undefined;
  });
  if (!m) return;
  const after = await listExposureMaps(o);
  assert.ok(after.includes(m.day), m.day);
  assert.equal(m.lowerBound, true);
  for (const k of ["exposed", "key", "pq", "other"] as const) assert.equal(typeof m.rights.owner[k], "number");
  assert.doesNotMatch(JSON.stringify(m), /0x[0-9a-fA-F]{40}/);
});

test("a day with no data is a 404 TennyApiError; a bad day never leaves the SDK", { skip }, async () => {
  await assert.rejects(getTennyReport("2001-01-01", o), (e: unknown) => e instanceof TennyApiError && e.status === 404);
  await assert.rejects(getExposureMap("../x", o), /YYYY-MM-DD/);
});

test("vault checks read the chain", { skip }, async () => {
  const v = await tennyVaultCheck(tennyVault, o);
  assert.equal(v.isContract, true);
  assert.equal(v.lockedPostQuantum, true);
  assert.equal(v.bellwetherLevel, 2);
  const g = await tennyVaultCheck(mortise.gate, o);
  assert.equal(g.lockedPostQuantum, false);
  await assert.rejects(tennyVaultCheck("0x12", o), /not an address/);
});

test("ask", { skip }, async () => {
  const a = await askTenny(`Is ${tennyVault} locked with post-quantum keys?`, o);
  assert.ok(a.answer.length > 0);
  assert.ok(a.sources.every((u) => u.startsWith("https://")));
  await assert.rejects(askTenny("x".repeat(501), o), /500/);
  await assert.rejects(askTenny("  ", o), /empty/);
});
