#!/usr/bin/env node
// Runs test/suite.mjs on the built package (npm/dist) in Node, Deno or Bun:
//
//   node test/node.mjs
//   deno run --allow-read test/node.mjs
//   bun test/node.mjs
//
// Exits 0 when every test passes.

import { readFile } from "node:fs/promises";
import process from "node:process";
import { corpusManifest } from "./manifest.mjs";
import { runSuite } from "./suite.mjs";

const ROOT = new URL("../../", import.meta.url);
const runtime = globalThis.Deno ? `deno ${globalThis.Deno.version.deno}` : globalThis.Bun ? `bun ${globalThis.Bun.version}` : `node ${process.version}`;

const roc = await import("../dist/index.js");
const { testing } = await import("../dist/loader.js");

const started = Date.now();
const { passed, failed } = await runSuite(roc, {
  read: async (path) => {
    const bytes = await readFile(new URL(path, ROOT));
    return new Uint8Array(bytes.buffer, bytes.byteOffset, bytes.byteLength);
  },
  manifest: await corpusManifest(ROOT),
  testing,
  wasmUrl: new URL("npm/dist/roc_pdf.wasm", ROOT),
  syncInstantiation: true,
  log: (line) => console.log(`[${runtime.split(" ")[0]}] ${line}`),
});
console.log(`${runtime}: ${passed} passed, ${failed} failed, ${((Date.now() - started) / 1000).toFixed(1)} s`);
process.exit(failed === 0 ? 0 : 1);
