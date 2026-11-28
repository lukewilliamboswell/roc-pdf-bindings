#!/usr/bin/env node
// Tests the module ABI from Node with no wrapper: rendering, diagnostics,
// every protocol violation, trap classification through rp_last_trap, and
// reuse of one instance. scripts/raw_abi.py is the same test for wasmtime;
// keep the two in step.
//
//   node scripts/raw_abi.mjs --module <roc_pdf.wasm> --skeleton <corpus/skeleton> [--renders N] [--probe <probe.wasm>]
//
// The last line printed is a JSON summary of the reuse run. Exits 0 when
// every check passes and 1 otherwise.

import { createHash } from "node:crypto";
import { readFileSync } from "node:fs";
import { join } from "node:path";

const ABI_VERSION = 4;
// rp_last_trap values.
const TRAP = { none: 0, memory_cap: 1, out_of_memory: 2, roc_crashed: 3, protocol: 4, host_invariant: 5, unclassified: 6 };
const MAX_JSON_DEPTH_CEILING = 256;

const args = process.argv.slice(2);
const option = (name, fallback) => {
  const index = args.indexOf(name);
  return index >= 0 ? args[index + 1] : fallback;
};
const modulePath = option("--module");
const skeletonDir = option("--skeleton");
const probePath = option("--probe");
const renders = Number(option("--renders", "1000"));
if (!modulePath || !skeletonDir) {
  console.error("usage: raw_abi.mjs --module <wasm> --skeleton <dir> [--renders N] [--probe <wasm>]");
  process.exit(2);
}

let failures = 0;
function check(condition, message) {
  if (!condition) {
    failures++;
    console.error(`node abi: FAIL ${message}`);
  }
  return condition;
}

// One instance and the raw calls on it. Every ABI value is a u32 that
// WebAssembly carries as an i32, so results are read with `>>> 0`.
class Raw {
  constructor(module) {
    this.exports = new WebAssembly.Instance(module, {}).exports;
  }
  call(name, ...values) {
    const result = this.exports[name](...values.map((value) => value | 0));
    return result === undefined ? undefined : result >>> 0;
  }
  // Runs `body`; returns { trap: kind } if it trapped, else { value }.
  attempt(body) {
    try {
      return { value: body() };
    } catch (error) {
      // An exhausted engine stack is a RangeError in V8, not a RuntimeError.
      if (error instanceof WebAssembly.RuntimeError || error instanceof RangeError) return { trap: this.call("rp_last_trap") };
      throw error;
    }
  }
  memoryBytes() {
    return this.exports.memory.buffer.byteLength;
  }
  put(bytes) {
    if (bytes.length === 0) return 0;
    const ptr = this.call("rp_alloc", bytes.length);
    new Uint8Array(this.exports.memory.buffer, ptr, bytes.length).set(bytes);
    return ptr;
  }
  addResource(name, bytes) {
    const nameBytes = typeof name === "string" ? new TextEncoder().encode(name) : name;
    const namePtr = this.put(nameBytes);
    this.call("rp_add_resource", namePtr, nameBytes.length, this.put(bytes), bytes.length);
  }
  // Renders and returns { status, bytes }, then resets.
  render(json, limits = {}) {
    const bytes = typeof json === "string" ? new TextEncoder().encode(json) : json;
    const order = ["max_json_bytes", "max_json_depth", "max_json_items", "max_resource_count", "max_resource_bytes", "max_memory_bytes"];
    const status = this.call("rp_render", this.put(bytes), bytes.length, ...order.map((name) => limits[name] ?? 0));
    const ptr = this.call("rp_result_ptr");
    const length = this.call("rp_result_len");
    const result = new Uint8Array(this.exports.memory.buffer, ptr, length).slice();
    this.call("rp_reset");
    return { status, bytes: result };
  }
  stats() {
    return { live_count: this.call("rp_heap_stat", 0), live_bytes: this.call("rp_heap_stat", 1), peak_bytes: this.call("rp_heap_stat", 2) };
  }
}

const sha256 = (bytes) => createHash("sha256").update(bytes).digest("hex");
const response = (bytes) => JSON.parse(new TextDecoder().decode(bytes));
const nested = (depth) => `{"schema":1,"options":{},"document":{"language":"en","title":${"[".repeat(depth)}${"]".repeat(depth)},"contents":[]}}`;
// Sections nested to JSON depth `depth` (even, at least 6): the deepest
// request the decoder and roc-pdf walk, which the parser alone does not.
const nestedSections = (depth) => {
  let inner = '{"type":"paragraph","text":"x"}';
  for (let level = 0; level < (depth - 4) / 2; level++) inner = `{"type":"section","contents":[${inner}]}`;
  return `{"schema":1,"options":{},"document":{"language":"en","title":"t","contents":[${inner}]}}`;
};

// Expects `body` (given a fresh instance) to trap with `kind`, and the
// instance to stay poisoned afterwards.
function expectTrap(module, name, kind, body) {
  const raw = new Raw(module);
  const outcome = raw.attempt(() => body(raw));
  if (!check("trap" in outcome, `${name}: did not trap`)) return;
  check(outcome.trap === kind, `${name}: trap kind ${outcome.trap}, expected ${kind}`);
  const again = raw.attempt(() => raw.call("rp_reset"));
  check("trap" in again && again.trap === kind, `${name}: rp_reset after the trap did not trap again with the same kind`);
  check(raw.call("rp_abi_version") === ABI_VERSION, `${name}: rp_abi_version failed after a trap`);
  console.error(`node abi: ${name}: trap ${outcome.trap}`);
}

const module = new WebAssembly.Module(readFileSync(modulePath));
const skeleton = readFileSync(join(skeletonDir, "request.json"));
const skeletonHash = readFileSync(join(skeletonDir, "expected.sha256"), "utf8").split(/\s+/)[0];

{
  const raw = new Raw(module);
  check(raw.call("rp_abi_version") === ABI_VERSION, "rp_abi_version");
  check(raw.call("rp_last_trap") === TRAP.none, "rp_last_trap before any call");
  raw.call("rp_reset");
  check(raw.stats().live_count === 0, "an initial rp_reset leaves nothing live");

  const pdf = raw.render(skeleton);
  check(pdf.status === 0 && sha256(pdf.bytes) === skeletonHash, "the skeleton renders to its expected bytes");

  const bad = raw.render('{"schema":1,"options":{},"document":{"language":"en","title":"t","contents":[],"extra":1}}');
  check(bad.status === 1 && response(bad.bytes).diagnostics[0].feature === "wire.unknown_field", "a bad request gives diagnostics");

  const empty = raw.call("rp_render", 0, 0, 0, 0, 0, 0, 0, 0);
  check(empty === 1 && response(new Uint8Array(raw.exports.memory.buffer, raw.call("rp_result_ptr"), raw.call("rp_result_len"))).diagnostics[0].feature === "wire.invalid_json", "an empty request is invalid JSON");
  raw.call("rp_reset");
  raw.call("rp_reset");

  for (let index = 0; index < 100; index++) raw.addResource(`r${index}`, new Uint8Array([index]));
  raw.addResource("", new Uint8Array(0));
  const many = raw.render(skeleton);
  check(many.status === 1 && response(many.bytes).diagnostics[0].feature === "wire.unreferenced_resource", "101 resources, one empty and one with an empty name, are accepted and reported unreferenced");

  const deep = raw.render(nested(MAX_JSON_DEPTH_CEILING - 3), { max_json_depth: MAX_JSON_DEPTH_CEILING });
  check(deep.status === 1 && response(deep.bytes).diagnostics[0].feature === "wire.wrong_type", `nesting to the max_json_depth ceiling (${MAX_JSON_DEPTH_CEILING}) parses`);
  const sections = raw.render(nestedSections(MAX_JSON_DEPTH_CEILING), { max_json_depth: MAX_JSON_DEPTH_CEILING });
  check(
    sections.status === 1 && response(sections.bytes).diagnostics[0].feature === "semantics.container_depth",
    `sections nested to the ceiling (${MAX_JSON_DEPTH_CEILING}) decode and reach roc-pdf's depth budget`,
  );
  check(raw.call("rp_last_trap") === TRAP.none && raw.stats().live_count === 0, "no trap and nothing live after the checks");
  console.error("node abi: render, diagnostics, empty request, many resources and the depth ceiling");
}

expectTrap(module, "memory cap during the render", TRAP.memory_cap, (raw) => raw.render(skeleton, { max_memory_bytes: 262144 }));
expectTrap(module, "memory cap on the request buffers", TRAP.memory_cap, (raw) => {
  raw.addResource("big", new Uint8Array(2 * 1024 * 1024));
  raw.render(skeleton, { max_memory_bytes: 1024 * 1024 });
});
expectTrap(module, "rp_render while a result is held", TRAP.protocol, (raw) => {
  raw.call("rp_render", raw.put(skeleton), skeleton.length, 0, 0, 0, 0, 0, 0);
  raw.call("rp_render", 0, 0, 0, 0, 0, 0, 0, 0);
});
expectTrap(module, "rp_alloc while a result is held", TRAP.protocol, (raw) => {
  raw.call("rp_render", 0, 0, 0, 0, 0, 0, 0, 0);
  raw.call("rp_alloc", 4);
});
expectTrap(module, "rp_result_ptr with no result", TRAP.protocol, (raw) => raw.call("rp_result_ptr"));
expectTrap(module, "rp_result_len after rp_reset", TRAP.protocol, (raw) => {
  raw.render("{}");
  raw.call("rp_result_len");
});
expectTrap(module, "rp_render on an unknown pointer", TRAP.protocol, (raw) => raw.call("rp_render", 8, 1, 0, 0, 0, 0, 0, 0));
expectTrap(module, "rp_render with a mismatched length", TRAP.protocol, (raw) => raw.call("rp_render", raw.put(skeleton), skeleton.length - 1, 0, 0, 0, 0, 0, 0));
expectTrap(module, "rp_render with an unconsumed buffer", TRAP.protocol, (raw) => {
  raw.put(new Uint8Array([1]));
  raw.call("rp_render", raw.put(skeleton), skeleton.length, 0, 0, 0, 0, 0, 0);
});
expectTrap(module, `max_json_depth above ${MAX_JSON_DEPTH_CEILING}`, TRAP.protocol, (raw) => raw.render(skeleton, { max_json_depth: MAX_JSON_DEPTH_CEILING + 1 }));
expectTrap(module, "a resource name that is not UTF-8", TRAP.protocol, (raw) => raw.addResource(new Uint8Array([0xff]), new Uint8Array([1])));
expectTrap(module, "a repeated resource name", TRAP.protocol, (raw) => {
  raw.addResource("font", new Uint8Array([1]));
  raw.addResource("font", new Uint8Array([2]));
});
expectTrap(module, "one buffer as both name and bytes", TRAP.protocol, (raw) => {
  const ptr = raw.put(new Uint8Array([0x61]));
  raw.call("rp_add_resource", ptr, 1, ptr, 1);
});
expectTrap(module, "an unknown rp_heap_stat", TRAP.protocol, (raw) => raw.call("rp_heap_stat", 3));

// Reuse: one instance renders the skeleton `renders` times. After each
// rp_reset nothing may be live, and linear memory must stop growing.
{
  const raw = new Raw(module);
  const memory = [];
  let maxLiveAfterReset = 0;
  let peak = 0;
  const started = performance.now();
  for (let index = 0; index < renders; index++) {
    const pdf = raw.render(skeleton);
    if (!check(pdf.status === 0 && sha256(pdf.bytes) === skeletonHash, `reuse render ${index + 1}: wrong bytes`)) break;
    const stats = raw.stats();
    maxLiveAfterReset = Math.max(maxLiveAfterReset, stats.live_count, stats.live_bytes);
    peak = Math.max(peak, raw.call("rp_heap_stat", 2));
    memory.push(raw.memoryBytes());
  }
  const elapsed = performance.now() - started;
  // Peak live bytes of a render, read before its rp_reset.
  raw.call("rp_render", raw.put(skeleton), skeleton.length, 0, 0, 0, 0, 0, 0);
  peak = raw.call("rp_heap_stat", 2);
  raw.call("rp_reset");
  const settled = memory[Math.min(9, memory.length - 1)];
  check(maxLiveAfterReset === 0, `reuse: ${maxLiveAfterReset} live after an rp_reset`);
  check(memory.at(-1) === settled, `reuse: linear memory grew from ${settled} after render 10 to ${memory.at(-1)}`);
  console.log(
    JSON.stringify({
      runtime: "node",
      renders: memory.length,
      live_after_every_reset: maxLiveAfterReset,
      memory_after_first: memory[0],
      memory_after_tenth: settled,
      memory_after_last: memory.at(-1),
      peak_live_bytes: peak,
      ms_per_render: Number((elapsed / memory.length).toFixed(1)),
    }),
  );
}

if (probePath) {
  const probe = new WebAssembly.Module(readFileSync(probePath));
  expectTrap(probe, "probe: a Roc crash", TRAP.roc_crashed, (raw) => raw.render("crash"));
  expectTrap(probe, "probe: the cap on a Roc allocation", TRAP.memory_cap, (raw) => raw.render("alloc", { max_json_items: 2_000_000, max_memory_bytes: 1_000_000 }));
  const raw = new Raw(probe);
  for (const word of ["dbg", "expect"]) {
    const result = raw.render(word);
    check(result.status === 0 && result.bytes.length === 0 && raw.call("rp_last_trap") === TRAP.none, `probe: ${word} is discarded`);
  }
  const alloc = raw.render("alloc", { max_json_items: 1000 });
  check(alloc.status === 0 && alloc.bytes.length === 1000 && alloc.bytes.every((byte) => byte === 7), "probe: alloc returns its bytes");
  raw.addResource("a", new TextEncoder().encode("xyz"));
  raw.addResource("é", new Uint8Array(0));
  raw.addResource("long name of a resource", new Uint8Array([0, 255]));
  const echoed = raw.render("resources");
  const expected = new Uint8Array([...new TextEncoder().encode("a=xyz;é=;long name of a resource="), 0, 255, 0x3b]);
  check(echoed.status === 0 && Buffer.from(echoed.bytes).equals(Buffer.from(expected)), "probe: resources arrive intact and in order");
  const other = raw.render("anything else");
  check(other.status === 1 && new TextDecoder().decode(other.bytes) === "anything else", "probe: the request arrives intact");
  for (let index = 0; index < renders; index++) raw.render("alloc", { max_json_items: 4096 });
  check(raw.stats().live_count === 0, "probe: nothing live after reuse");
  console.error("node abi: probe: dbg, expect, alloc, resources and reuse");
}

if (failures > 0) {
  console.error(`node abi: ${failures} checks failed`);
  process.exit(1);
}
console.error("node abi: every check passed");
