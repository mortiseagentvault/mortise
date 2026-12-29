// Shared esbuild step for the published packages. The output carries its
// dependencies inline, so installing a package pulls no third-party code.
import { build } from "esbuild";
import { createHash } from "node:crypto";
import { copyFileSync, existsSync, readdirSync, readFileSync, writeFileSync } from "node:fs";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

const LICENSES = new Set(["MIT", "ISC", "0BSD", "BSD-2-Clause", "BSD-3-Clause"]);
// Only viem's WebSocket transport reaches these, and the packages use HTTP.
const EXCLUDED = ["ws", "isows"];

export async function bundle({ entry, outfile, platform, alias = {} }) {
  const result = await build({
    entryPoints: [entry],
    outfile,
    bundle: true,
    format: "esm",
    platform,
    target: platform === "node" ? "node20" : "es2022",
    mainFields: ["module", "main"],
    conditions: ["import", "module", "default"],
    external: EXCLUDED,
    alias,
    legalComments: "none",
    metafile: true,
    logLevel: "warning",
  });

  const [output] = Object.values(result.metafile.outputs);
  // Nothing may be left to load at run time except Node built-ins in the Node build.
  const left = output.imports.map((i) => i.path).filter((p) => platform !== "node" || !p.startsWith("node:"));
  if (left.length > 0) throw new Error(`${outfile} still imports ${left.join(", ")}`);
  const used = Object.entries(output.inputs).filter(([, i]) => i.bytesInOutput > 0).map(([p]) => resolve(p));
  writeNotices(used, join(dirname(outfile), "THIRD_PARTY_NOTICES.txt"));
}

/** Puts the credit agent's thread and WebAssembly module where the bundle beside them looks for them. */
export async function bundleCredit(dir) {
  const from = (path) => fileURLToPath(new URL(path, import.meta.url));
  await bundle({ entry: from("../src/credit/worker.ts"), outfile: join(dir, "credit-worker.js"), platform: "node" });
  const module = readFileSync(from("../../private-credit/agent/credit.wasm"));
  const [hash] = readFileSync(from("../../private-credit/agent/credit.wasm.sha256"), "utf8").split(" ");
  if (createHash("sha256").update(module).digest("hex") !== hash) throw new Error("credit.wasm is not the module its hash names");
  writeFileSync(join(dir, "credit.wasm"), module);
  copyFileSync(from("../../private-credit/agent/NOTICES.txt"), join(dir, "credit.wasm.NOTICES.txt"));
}

function packageRoot(file) {
  const parts = file.split("/node_modules/");
  const rest = parts.pop().split("/");
  const name = rest[0].startsWith("@") ? `${rest[0]}/${rest[1]}` : rest[0];
  return join(parts.join("/node_modules/"), "node_modules", name);
}

function writeNotices(files, target) {
  const roots = [...new Set(files.filter((f) => f.includes("/node_modules/")).map(packageRoot))].sort();
  const sections = roots.map((root) => {
    const pkg = JSON.parse(readFileSync(join(root, "package.json"), "utf8"));
    if (!LICENSES.has(pkg.license)) throw new Error(`${pkg.name}: license ${pkg.license} is not on the allow list`);
    const file = readdirSync(root).find((f) => /^(license|licence)(\.(md|txt))?$/i.test(f));
    if (!file || !existsSync(join(root, file))) throw new Error(`${pkg.name}: no license file`);
    return `${pkg.name}@${pkg.version} (${pkg.license})\n\n${readFileSync(join(root, file), "utf8").trim()}\n`;
  });
  const head = "This package bundles the following third-party code. Their licenses follow.\n";
  writeFileSync(target, [head, ...sections].join("\n" + "-".repeat(72) + "\n\n"));
}
