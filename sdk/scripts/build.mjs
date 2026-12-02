import { execFileSync } from "node:child_process";
import { rmSync } from "node:fs";
import { createRequire } from "node:module";
import { bundle } from "./bundle.mjs";

rmSync("dist", { recursive: true, force: true });
await bundle({ entry: "src/index.ts", outfile: "dist/index.js", platform: "neutral" });
const tsc = createRequire(import.meta.url).resolve("typescript/bin/tsc");
execFileSync(process.execPath, [tsc, "-p", "tsconfig.build.json"], { stdio: "inherit" });
