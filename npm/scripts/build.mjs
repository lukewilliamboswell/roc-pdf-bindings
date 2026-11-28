#!/usr/bin/env node
// Builds the npm package in npm/dist from src/ and an already built module.
// It never builds the module.
//
//   node scripts/build.mjs [--module ../dist/roc_pdf.wasm]
//
// 1. Compiles src/ with tsc into dist/ (JavaScript and .d.ts).
// 2. Copies the module to dist/roc_pdf.wasm. If `<module>.sha256` exists
//    (scripts/build.py writes it), the module must match it.
// 3. Writes dist/metadata.js: the package version (which must equal
//    python/pyproject.toml's), the roc-pdf version and Roc compiler from
//    pins.json, and the module's SHA-256, which versions() returns.
// 4. Copies the repository LICENSE and licenses/ (roc-pdf's licence and those
//    of the fonts and ICC profile compiled into the module) into the package.

import { execFileSync } from "node:child_process";
import { createHash } from "node:crypto";
import { cpSync, existsSync, mkdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

const PACKAGE = resolve(dirname(fileURLToPath(import.meta.url)), "..");
const ROOT = resolve(PACKAGE, "..");
const DIST = join(PACKAGE, "dist");

function fail(message) {
  console.error(`build.mjs: ${message}`);
  process.exit(1);
}

const args = process.argv.slice(2);
let modulePath = join(ROOT, "dist", "roc_pdf.wasm");
for (let index = 0; index < args.length; index++) {
  if (args[index] === "--module" && args[index + 1] !== undefined) modulePath = resolve(args[++index]);
  else fail(`unknown argument ${args[index]}; usage: build.mjs [--module path/to/roc_pdf.wasm]`);
}
if (!existsSync(modulePath)) fail(`${modulePath} does not exist; run scripts/build.py, or download the CI artifact`);

rmSync(DIST, { recursive: true, force: true });
try {
  execFileSync(process.execPath, [join(PACKAGE, "node_modules", "typescript", "bin", "tsc"), "-p", join(PACKAGE, "tsconfig.json")], { stdio: "inherit" });
} catch {
  fail("tsc failed");
}

const wasm = readFileSync(modulePath);
const sha256 = createHash("sha256").update(wasm).digest("hex");
const recorded = `${modulePath}.sha256`;
if (existsSync(recorded)) {
  const expected = readFileSync(recorded, "utf8").split(/\s+/)[0];
  if (expected !== sha256) fail(`${modulePath} has SHA-256 ${sha256}, but ${recorded} records ${expected}`);
}
writeFileSync(join(DIST, "roc_pdf.wasm"), wasm);

// The npm and Python packages share one version; python/pyproject.toml
// must declare the same one.
const version = JSON.parse(readFileSync(join(PACKAGE, "package.json"), "utf8")).version;
const pythonVersion = /^version = "([^"]*)"$/m.exec(readFileSync(join(ROOT, "python", "pyproject.toml"), "utf8"))?.[1];
if (pythonVersion !== version) fail(`package.json has version ${version}, but python/pyproject.toml has ${pythonVersion}; the two packages share one version`);

const pins = JSON.parse(readFileSync(join(ROOT, "pins.json"), "utf8"));
const metadata = { package: version, rocPdf: pins.roc_pdf.version, roc: pins.roc.nightly, wasmSha256: sha256 };
writeFileSync(
  join(DIST, "metadata.js"),
  `// Written by scripts/build.mjs.\nexport const METADATA = Object.freeze(${JSON.stringify(metadata, null, 2)});\n`,
);
cpSync(join(PACKAGE, "src", "metadata.d.ts"), join(DIST, "metadata.d.ts"));

cpSync(join(ROOT, "LICENSE"), join(PACKAGE, "LICENSE"));
rmSync(join(PACKAGE, "licenses"), { recursive: true, force: true });
mkdirSync(join(PACKAGE, "licenses"));
cpSync(join(ROOT, "licenses"), join(PACKAGE, "licenses"), { recursive: true });

console.error(`build.mjs: dist/ built with roc_pdf.wasm ${wasm.length} bytes, sha256 ${sha256}`);
