#!/usr/bin/env node
// Renders one request through dist/roc_pdf.wasm using only the raw module
// ABI (no wrapper package), from Node.
//
//   node scripts/raw_render.mjs <module.wasm> <request.json> <output> [name=path ...]
//
// Writes the PDF to <output> and exits 0, or writes the diagnostics JSON to
// <output> and exits 3. A trap exits 1.

import { readFileSync, writeFileSync } from "node:fs";

const ABI_VERSION = 1;
const MAX_MEMORY_BYTES = 1024 * 1024 * 1024;

const [modulePath, requestPath, outputPath, ...resourceArgs] = process.argv.slice(2);
if (!outputPath) {
  console.error("usage: raw_render.mjs <module.wasm> <request.json> <output> [name=path ...]");
  process.exit(2);
}

const started = performance.now();
const module = new WebAssembly.Module(readFileSync(modulePath));
const { exports } = new WebAssembly.Instance(module, {});
const compiled = performance.now();

if (exports.rp_abi_version() !== ABI_VERSION) {
  throw new Error(`module ABI ${exports.rp_abi_version()} is not ${ABI_VERSION}`);
}

function put(bytes) {
  if (bytes.length === 0) return 0;
  const ptr = exports.rp_alloc(bytes.length);
  new Uint8Array(exports.memory.buffer, ptr, bytes.length).set(bytes);
  return ptr;
}

for (const arg of resourceArgs) {
  const split = arg.indexOf("=");
  const name = new TextEncoder().encode(arg.slice(0, split));
  const bytes = readFileSync(arg.slice(split + 1));
  const namePtr = put(name);
  const ptr = put(bytes);
  exports.rp_add_resource(namePtr, name.length, ptr, bytes.length);
}

const json = readFileSync(requestPath);
const status = exports.rp_render(put(json), json.length, MAX_MEMORY_BYTES);
const rendered = performance.now();
const result = new Uint8Array(exports.memory.buffer, exports.rp_result_ptr(), exports.rp_result_len()).slice();
exports.rp_reset();

writeFileSync(outputPath, result);
console.error(
  `node: status ${status}, ${result.length} bytes, compile ${(compiled - started).toFixed(0)} ms, render ${(rendered - compiled).toFixed(0)} ms`,
);
process.exit(status === 0 ? 0 : 3);
