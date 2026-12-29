import { execFileSync } from "node:child_process";
import { rmSync } from "node:fs";
import { createRequire } from "node:module";
import { bundle, bundleCredit } from "./bundle.mjs";

rmSync("dist", { recursive: true, force: true });
// The Node-only parts (a file store for HSS indices) live in their own entry, so the main one runs anywhere. It
// bundles only part of viem, which the main entry bundles too, so the main entry's notices, written last, cover both.
await bundle({ entry: "src/node.ts", outfile: "dist/node.js", platform: "node" });
await bundle({ entry: "src/credit/index.ts", outfile: "dist/credit.js", platform: "node" });
await bundleCredit("dist");
await bundle({ entry: "src/index.ts", outfile: "dist/index.js", platform: "neutral" });
const tsc = createRequire(import.meta.url).resolve("typescript/bin/tsc");
execFileSync(process.execPath, [tsc, "-p", "tsconfig.build.json"], { stdio: "inherit" });
