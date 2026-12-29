import { readFileSync, rmSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { bundle, bundleCredit } from "../../sdk/scripts/bundle.mjs";

const { version } = JSON.parse(readFileSync("package.json", "utf8"));
if (!readFileSync("src/server.ts", "utf8").includes(`version: "${version}"`)) {
  throw new Error(`src/server.ts does not report version ${version}`);
}

rmSync("dist", { recursive: true, force: true });
await bundleCredit("dist");
await bundle({
  entry: "src/main.ts",
  outfile: "dist/main.js",
  platform: "node",
  // Bundle the SDK from source so the output holds one copy of viem.
  alias: {
    "@mortiseagentvault/sdk/credit": fileURLToPath(new URL("../../sdk/src/credit/index.ts", import.meta.url)),
    "@mortiseagentvault/sdk/node": fileURLToPath(new URL("../../sdk/src/node.ts", import.meta.url)),
    "@mortiseagentvault/sdk": fileURLToPath(new URL("../../sdk/src/index.ts", import.meta.url)),
  },
});
