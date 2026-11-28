#!/usr/bin/env node
// Checks that `npm pack` would publish exactly the intended files: the
// compiled JavaScript and declarations of every module in src/, the module,
// the README, the licences and package.json. Then packs the tarball, installs
// it into an empty project and renders the skeleton through the package
// name. Run after scripts/build.mjs.
//
//   node test/pack.mjs

import { execFileSync } from "node:child_process";
import { createHash } from "node:crypto";
import { mkdirSync, mkdtempSync, readdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join, relative, resolve } from "node:path";
import { fileURLToPath } from "node:url";

const PACKAGE = resolve(dirname(fileURLToPath(import.meta.url)), "..");
const ROOT = resolve(PACKAGE, "..");

function walk(directory) {
  return readdirSync(directory, { withFileTypes: true }).flatMap((entry) =>
    entry.isDirectory() ? walk(join(directory, entry.name)) : [join(directory, entry.name)],
  );
}

const modules = walk(join(PACKAGE, "src")).map((path) => relative(join(PACKAGE, "src"), path).split("\\").join("/").replace(/(\.d)?\.ts$/, ""));
const expected = new Set([
  "package.json",
  "README.md",
  "LICENSE",
  "dist/roc_pdf.wasm",
  ...modules.flatMap((module) => [`dist/${module}.js`, `dist/${module}.d.ts`]),
  ...readdirSync(join(ROOT, "licenses")).map((name) => `licenses/${name}`),
]);

// npm is npm.cmd on Windows, which needs a shell to run.
const output = execFileSync("npm", ["pack", "--dry-run", "--json", "--ignore-scripts"], { cwd: PACKAGE, encoding: "utf8", shell: process.platform === "win32" });
const [report] = JSON.parse(output);
const actual = new Set(report.files.map((file) => file.path));

const missing = [...expected].filter((path) => !actual.has(path)).sort();
const extra = [...actual].filter((path) => !expected.has(path)).sort();
if (missing.length > 0 || extra.length > 0) {
  console.error(`pack.mjs: npm pack would publish the wrong files; missing: ${missing.join(", ") || "none"}; unexpected: ${extra.join(", ") || "none"}`);
  process.exit(1);
}
const manifest = JSON.parse(readFileSync(join(PACKAGE, "package.json"), "utf8"));
if (Object.keys(manifest.dependencies ?? {}).length > 0) {
  console.error("pack.mjs: the package must have no runtime dependencies");
  process.exit(1);
}
console.log(`pack.mjs: ${report.filename}: ${report.entryCount} files, ${report.size} bytes packed, ${report.unpackedSize} unpacked`);
for (const path of [...actual].sort()) console.log(`  ${path}`);

// Install the tarball into an empty project and render the skeleton through
// the package name, as a user would.
const scratch = mkdtempSync(join(tmpdir(), "roc-pdf-pack-"));
try {
  const npm = (args, cwd) => execFileSync("npm", args, { cwd, encoding: "utf8", shell: process.platform === "win32" });
  const [packed] = JSON.parse(npm(["pack", "--json", "--ignore-scripts", "--pack-destination", scratch], PACKAGE));
  const project = join(scratch, "project");
  mkdirSync(project);
  writeFileSync(join(project, "package.json"), JSON.stringify({ name: "consumer", version: "1.0.0", private: true, type: "module" }));
  npm(["install", "--no-audit", "--no-fund", "--ignore-scripts", join(scratch, packed.filename)], project);
  const request = JSON.parse(readFileSync(join(ROOT, "corpus", "skeleton", "request.json"), "utf8"));
  const expectedHash = readFileSync(join(ROOT, "corpus", "skeleton", "expected.sha256"), "utf8").trim().split(/\s+/)[0];
  writeFileSync(
    join(project, "consumer.mjs"),
    [
      'import { createHash } from "node:crypto";',
      'import { render, versions } from "roc-pdf";',
      `const pdf = await render(${JSON.stringify(request.document)}, ${JSON.stringify(request.options)});`,
      'console.log(JSON.stringify({ sha256: createHash("sha256").update(pdf).digest("hex"), wasmSha256: versions().wasmSha256 }));',
    ].join("\n"),
  );
  const result = JSON.parse(execFileSync(process.execPath, ["consumer.mjs"], { cwd: project, encoding: "utf8" }));
  const shippedHash = createHash("sha256").update(readFileSync(join(PACKAGE, "dist", "roc_pdf.wasm"))).digest("hex");
  if (result.sha256 !== expectedHash || result.wasmSha256 !== shippedHash) {
    console.error(`pack.mjs: the installed package rendered ${result.sha256} (expected ${expectedHash}) and reports module ${result.wasmSha256} (shipped ${shippedHash})`);
    process.exit(1);
  }
  console.log(`pack.mjs: installed from ${packed.filename}, the skeleton renders through "roc-pdf" (sha256 ${result.sha256})`);
} finally {
  rmSync(scratch, { recursive: true, force: true });
}
