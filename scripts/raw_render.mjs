#!/usr/bin/env node
// Renders one request through dist/roc_pdf.wasm using only the raw module
// ABI (no wrapper package), from Node.
//
//   node scripts/raw_render.mjs <module.wasm> <request.json> <output> [--limit name=value ...] [name=path | name=zeros:N ...]
//
// `--limit` overrides one of the six limits of `rp_render` (docs/limits.md);
// an omitted limit is passed as 0, the module default. A resource is a file,
// or `zeros:N` for N zero bytes written straight into module memory.
//
// Writes the PDF to <output> and exits 0, or writes the diagnostics JSON to
// <output> and exits 3. A memory-cap trap exits 4 and any other trap 5, told
// apart by rp_last_trap; a usage error exits 2.

import { readFileSync, writeFileSync } from "node:fs";

const ABI_VERSION = 4;
// rp_last_trap values, by name.
const TRAPS = ["none", "memory_cap", "out_of_memory", "roc_crashed", "protocol", "host_invariant", "unclassified"];
// The order of the limit arguments of rp_render, after json_ptr and json_len.
const LIMITS = ["max_json_bytes", "max_json_depth", "max_json_items", "max_resource_count", "max_resource_bytes", "max_memory_bytes"];

function usage(message) {
  console.error(message);
  console.error("usage: raw_render.mjs <module.wasm> <request.json> <output> [--limit name=value ...] [name=path | name=zeros:N ...]");
  process.exit(2);
}

const args = process.argv.slice(2);
const limits = Object.fromEntries(LIMITS.map((name) => [name, 0]));
const positional = [];
for (let index = 0; index < args.length; index++) {
  if (args[index] === "--limit") {
    const [name, value] = (args[++index] ?? "").split("=");
    if (!(name in limits) || !/^\d+$/.test(value ?? "") || Number(value) > 0xffffffff) usage(`bad limit '${args[index]}'`);
    limits[name] = Number(value);
  } else {
    positional.push(args[index]);
  }
}
const [modulePath, requestPath, outputPath, ...resourceArgs] = positional;
if (!outputPath) usage("missing arguments");

const started = performance.now();
const module = new WebAssembly.Module(readFileSync(modulePath));
const { exports } = new WebAssembly.Instance(module, {});
const compiled = performance.now();

if (exports.rp_abi_version() !== ABI_VERSION) {
  throw new Error(`module ABI ${exports.rp_abi_version()} is not ${ABI_VERSION}`);
}

// WebAssembly returns a u32 as a signed JavaScript number: `>>> 0` reads an
// address above 2 GiB correctly.
function reserve(length) {
  return length === 0 ? 0 : exports.rp_alloc(length) >>> 0;
}

function put(bytes) {
  const ptr = reserve(bytes.length);
  if (bytes.length > 0) new Uint8Array(exports.memory.buffer, ptr, bytes.length).set(bytes);
  return ptr;
}

let status;
try {
  for (const arg of resourceArgs) {
    const split = arg.indexOf("=");
    if (split < 0) usage(`bad resource '${arg}'`);
    const name = new TextEncoder().encode(arg.slice(0, split));
    const source = arg.slice(split + 1);
    const namePtr = put(name);
    let ptr;
    let length;
    const zeros = /^zeros:(\d+)$/.exec(source);
    if (zeros) {
      length = Number(zeros[1]);
      ptr = reserve(length);
      if (length > 0) new Uint8Array(exports.memory.buffer, ptr, length).fill(0);
    } else {
      const bytes = readFileSync(source);
      length = bytes.length;
      ptr = put(bytes);
    }
    exports.rp_add_resource(namePtr, name.length, ptr, length);
  }

  const json = readFileSync(requestPath);
  status = exports.rp_render(put(json), json.length, ...LIMITS.map((name) => limits[name]));
} catch (error) {
  // An exhausted engine stack is a RangeError in V8, not a RuntimeError.
  if (error instanceof WebAssembly.RuntimeError || error instanceof RangeError) {
    const kind = exports.rp_last_trap() >>> 0;
    console.error(`node: trap: ${TRAPS[kind] ?? kind} (${error.message})`);
    process.exit(kind === 1 ? 4 : 5);
  }
  throw error;
}
const rendered = performance.now();
const result = new Uint8Array(exports.memory.buffer, exports.rp_result_ptr() >>> 0, exports.rp_result_len() >>> 0).slice();
exports.rp_reset();

writeFileSync(outputPath, result);
console.error(
  `node: status ${status}, ${result.length} bytes, compile ${(compiled - started).toFixed(0)} ms, render ${(rendered - compiled).toFixed(0)} ms`,
);
process.exit(status === 0 ? 0 : 3);
