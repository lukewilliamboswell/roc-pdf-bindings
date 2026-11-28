#!/usr/bin/env node
// Type-checks the README's TypeScript examples (every ```ts block, including
// the ```ts no-run ones) and test/types/api.ts under
// `strict` against the built declarations (dist/*.d.ts), importing the
// package by its name as a user does. Run after scripts/build.mjs.
//
//   node test/types.mjs

import { execFileSync } from "node:child_process";
import { copyFileSync, mkdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

import { readmeExamples } from "./readme.mjs";

const PACKAGE = resolve(dirname(fileURLToPath(import.meta.url)), "..");
// Inside the package directory, so `import "roc-pdf"` resolves to the
// package itself through its "exports".
const OUT = join(PACKAGE, "build", "types");

rmSync(OUT, { recursive: true, force: true });
mkdirSync(OUT, { recursive: true });

const examples = readmeExamples(readFileSync(join(PACKAGE, "README.md"), "utf8")).map((example) => example.source);
examples.forEach((source, index) => writeFileSync(join(OUT, `readme-${index + 1}.ts`), source));
copyFileSync(join(PACKAGE, "test", "types", "api.ts"), join(OUT, "api.ts"));
copyFileSync(join(PACKAGE, "test", "types", "node.d.ts"), join(OUT, "node.d.ts"));

writeFileSync(
  join(OUT, "tsconfig.json"),
  JSON.stringify(
    {
      compilerOptions: {
        target: "ES2022",
        module: "NodeNext",
        moduleResolution: "NodeNext",
        lib: ["ES2022", "DOM"],
        types: [],
        strict: true,
        noEmit: true,
        skipLibCheck: false,
      },
      include: ["*.ts"],
    },
    null,
    2,
  ),
);

try {
  execFileSync(process.execPath, [join(PACKAGE, "node_modules", "typescript", "bin", "tsc"), "-p", join(OUT, "tsconfig.json")], { stdio: "inherit" });
} catch {
  console.error("types.mjs: the README examples or test/types/api.ts do not compile under strict");
  process.exit(1);
}
console.error(`types.mjs: ${examples.length} README examples and test/types/api.ts compile under strict`);
rmSync(OUT, { recursive: true, force: true });
