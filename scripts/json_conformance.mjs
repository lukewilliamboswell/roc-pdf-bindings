#!/usr/bin/env node
// Runs JSONTestSuite's parsing cases (third_party/JSONTestSuite/test_parsing)
// through the module's JSON parser, using the raw module ABI from Node.
//
//   node scripts/json_conformance.mjs <module.wasm> <test_parsing dir> <decisions.json>
//
// Each file is the request JSON of one render in a fresh instance, with the
// default limits. A file is rejected when the response is a `wire.invalid_json`
// or `wire.max_json_*` diagnostic, rejected for a duplicate key when it is
// `wire.duplicate_key`, and accepted when the parser passed it on, which for
// these files always ends in a decoding diagnostic. Every `y_` file must be
// accepted, except the files <decisions.json> lists under `duplicate_keys`:
// RFC 8259 allows repeated names, and the module rejects them on purpose.
// Every `n_` file must be rejected, and every `i_` file must match its
// recorded decision. Exits 1 on any mismatch.

import { readdirSync, readFileSync } from "node:fs";
import { join } from "node:path";

const ABI_VERSION = 2;

const [modulePath, suiteDir, decisionsPath] = process.argv.slice(2);
if (!decisionsPath) {
  console.error("usage: json_conformance.mjs <module.wasm> <test_parsing dir> <decisions.json>");
  process.exit(2);
}

const module = new WebAssembly.Module(readFileSync(modulePath));
const recorded = JSON.parse(readFileSync(decisionsPath, "utf8"));
const decisions = recorded.decisions;
const duplicateKeys = recorded.duplicate_keys;

function parse(bytes) {
  const { exports } = new WebAssembly.Instance(module, {});
  if (exports.rp_abi_version() !== ABI_VERSION) throw new Error(`module ABI ${exports.rp_abi_version()} is not ${ABI_VERSION}`);
  const ptr = bytes.length === 0 ? 0 : exports.rp_alloc(bytes.length) >>> 0;
  if (bytes.length > 0) new Uint8Array(exports.memory.buffer, ptr, bytes.length).set(bytes);
  const status = exports.rp_render(ptr, bytes.length, 0, 0, 0, 0, 0, 0);
  const result = new Uint8Array(exports.memory.buffer, exports.rp_result_ptr() >>> 0, exports.rp_result_len() >>> 0).slice();
  exports.rp_reset();
  if (status === 0) return { decision: "accept", feature: "pdf" };
  const feature = JSON.parse(new TextDecoder().decode(result)).diagnostics[0].feature;
  if (feature === "wire.duplicate_key") return { decision: "reject_duplicate_key", feature };
  const rejected = feature === "wire.invalid_json" || feature.startsWith("wire.max_json_");
  return { decision: rejected ? "reject" : "accept", feature };
}

const failures = [];
const counts = { y: 0, n: 0, i: 0 };
const files = readdirSync(suiteDir).filter((name) => name.endsWith(".json")).sort();
for (const name of files) {
  const kind = name[0];
  let outcome;
  try {
    outcome = parse(readFileSync(join(suiteDir, name)));
  } catch (error) {
    failures.push(`${name}: ${error}`);
    continue;
  }
  const expected = duplicateKeys.includes(name) ? "reject_duplicate_key" : kind === "y" ? "accept" : kind === "n" ? "reject" : decisions[name];
  if (expected === undefined) {
    failures.push(`${name}: no recorded decision (got ${outcome.decision}, ${outcome.feature})`);
  } else if (outcome.decision !== expected && !(expected === "reject" && outcome.decision === "reject_duplicate_key")) {
    failures.push(`${name}: ${outcome.decision} (${outcome.feature}), expected ${expected}`);
  }
  counts[kind] += 1;
}
for (const name of [...Object.keys(decisions), ...duplicateKeys]) {
  if (!files.includes(name)) failures.push(`${name}: decision recorded for a file that is not in the suite`);
}

console.error(
  `json conformance: ${counts.y} y_ (${duplicateKeys.length} rejected for duplicate keys), ${counts.n} n_, ${counts.i} i_ as recorded; ${failures.length} failures`,
);
for (const failure of failures) console.error(`  ${failure}`);
process.exit(failures.length === 0 ? 0 : 1);
