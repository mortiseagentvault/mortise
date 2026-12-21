// Packs the SDK and the MCP server, installs the tarballs in an empty folder the
// way a user would, and fails unless npm audit finds nothing and both packages work.
import { execFileSync, spawnSync } from "node:child_process";
import { mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";

const root = resolve(import.meta.dirname, "..");
const dir = mkdtempSync(join(tmpdir(), "mortise-packages-"));
const npm = (args, cwd = dir) => execFileSync("npm", args, { cwd, encoding: "utf8" });

try {
  const tarballs = ["sdk", "mcp"].map((w) => {
    const [packed] = JSON.parse(npm(["pack", "--json", "--pack-destination", dir, "-w", w], root));
    console.log(`${packed.name}@${packed.version}: ${packed.entryCount} files, ${packed.size} bytes`);
    return join(dir, packed.filename);
  });
  writeFileSync(join(dir, "package.json"), '{ "name": "check", "private": true }\n');
  npm(["install", "--no-fund", "--no-audit", ...tarballs]);

  const tree = JSON.parse(npm(["ls", "--all", "--json"]));
  const installed = Object.keys(tree.dependencies ?? {});
  const nested = installed.filter((n) => Object.keys(tree.dependencies[n].dependencies ?? {}).length > 0);
  if (installed.length !== 2 || nested.length > 0) throw new Error(`unexpected dependencies: ${JSON.stringify(tree.dependencies)}`);

  const audit = spawnSync("npm", ["audit", "--json"], { cwd: dir, encoding: "utf8" });
  const total = JSON.parse(audit.stdout).metadata.vulnerabilities.total;
  if (total !== 0) throw new Error(`npm audit found ${total} vulnerabilities`);
  console.log("npm audit: 0 vulnerabilities, no installed dependencies");

  const out = execFileSync(process.execPath, ["--input-type=module", "-e",
    'const m = await import("@mortiseagentvault/sdk"); console.log(Object.keys(m).length, m.robinhood.id);'], { cwd: dir, encoding: "utf8" });
  const [exports, chain] = out.trim().split(" ").map(Number);
  if (chain !== 4663 || !(exports > 50)) throw new Error(`SDK import printed: ${out}`);
  console.log(`SDK import: ${exports} exports, chain ${chain}`);
  const node = execFileSync(process.execPath, ["--input-type=module", "-e",
    'const m = await import("@mortiseagentvault/sdk/node"); console.log(typeof m.fileIndexStore);'], { cwd: dir, encoding: "utf8" });
  if (node.trim() !== "function") throw new Error(`SDK node entry printed: ${node}`);
  console.log("SDK node entry: fileIndexStore");

  const bin = join(dir, "node_modules", ".bin", "mortise-mcp");
  const bare = spawnSync(bin, [], { env: { PATH: process.env.PATH }, encoding: "utf8", input: "", timeout: 30_000 });
  if (!/Tenny tools only/.test(bare.stderr)) throw new Error(`mortise-mcp without settings: ${bare.status} ${bare.stderr}`);
  const mcp = spawnSync(bin, [], { env: { PATH: process.env.PATH, MORTISE_LEASE: "0x10d67377a4EBD29c348e8A78515ba21CDF609a98" }, encoding: "utf8", input: "" });
  if (mcp.status === 0 || !/MORTISE_VAULT/.test(mcp.stderr)) throw new Error(`mortise-mcp with a lease but no vault: ${mcp.status} ${mcp.stderr}`);
  console.log("mortise-mcp: starts with the Tenny tools alone without settings, and refuses a half-set agent");
} finally {
  rmSync(dir, { recursive: true, force: true });
}
