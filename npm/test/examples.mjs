#!/usr/bin/env node
// Runs the README's TypeScript examples on Node, as a user would: each is
// compiled to JavaScript with tsc and run in a scratch directory inside the
// package (so `import "roc-pdf"` resolves to the built package), beside the
// files the examples read (EXAMPLE_FILES). An example must exit 0, every PDF
// it writes must be a PDF, and an example that names a ".pdf" file must
// write a new one. ```ts no-run examples are only type-checked
// (test/types.mjs). Run after scripts/build.mjs.
//
//   node test/examples.mjs

import { execFileSync } from "node:child_process";
import { copyFileSync, mkdirSync, readdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

import { EXAMPLE_FILES, readmeExamples } from "./readme.mjs";

const PACKAGE = resolve(dirname(fileURLToPath(import.meta.url)), "..");
const ROOT = resolve(PACKAGE, "..");
const OUT = join(PACKAGE, "build", "examples");

function fail(message) {
  console.error(`examples.mjs: ${message}`);
  process.exit(1);
}

rmSync(OUT, { recursive: true, force: true });
mkdirSync(join(OUT, "src"), { recursive: true });

const examples = readmeExamples(readFileSync(join(PACKAGE, "README.md"), "utf8"))
  .map((example, index) => ({ ...example, name: `example-${index + 1}` }))
  .filter((example) => example.run);
for (const example of examples) writeFileSync(join(OUT, "src", `${example.name}.ts`), example.source);
copyFileSync(join(PACKAGE, "test", "types", "node.d.ts"), join(OUT, "src", "node.d.ts"));
writeFileSync(
  join(OUT, "tsconfig.json"),
  JSON.stringify({
    compilerOptions: { target: "ES2022", module: "NodeNext", moduleResolution: "NodeNext", lib: ["ES2022", "DOM"], types: [], strict: true, outDir: "js", rootDir: "src" },
    include: ["src/*.ts"],
  }),
);
try {
  execFileSync(process.execPath, [join(PACKAGE, "node_modules", "typescript", "bin", "tsc"), "-p", join(OUT, "tsconfig.json")], { stdio: "inherit" });
} catch {
  fail("the README examples do not compile");
}

const work = join(OUT, "work");
mkdirSync(work);
for (const [name, path] of Object.entries(EXAMPLE_FILES)) copyFileSync(join(ROOT, path), join(work, name));

const pdfs = () => new Set(readdirSync(work).filter((name) => name.endsWith(".pdf")));
for (const example of examples) {
  const before = pdfs();
  try {
    execFileSync(process.execPath, [join(OUT, "js", `${example.name}.js`)], { cwd: work, stdio: ["ignore", "pipe", "inherit"] });
  } catch (error) {
    fail(`README ${example.name} failed:\n${example.source}\n${error.stdout ?? ""}`);
  }
  const written = [...pdfs()].filter((name) => !before.has(name));
  for (const name of written) {
    if (!readFileSync(join(work, name)).subarray(0, 5).equals(Buffer.from("%PDF-"))) fail(`README ${example.name} wrote ${name}, which is not a PDF`);
  }
  if (/\.pdf"/.test(example.source) && written.length === 0) fail(`README ${example.name} names a PDF but wrote none:\n${example.source}`);
  console.error(`examples.mjs: ${example.name} ran${written.length > 0 ? `, wrote ${written.join(", ")}` : ""}`);
}
console.error(`examples.mjs: ${examples.length} README examples ran on Node`);
rmSync(OUT, { recursive: true, force: true });
