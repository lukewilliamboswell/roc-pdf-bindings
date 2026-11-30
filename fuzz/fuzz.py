#!/usr/bin/env python3
"""Fuzz the built module through its raw ABI, from Python with wasmtime.

    python fuzz/fuzz.py --module dist/roc_pdf.wasm --ci                    # the short CI run
    python fuzz/fuzz.py --module dist/roc_pdf.wasm --seconds 3600 --seed 7  # a long local run
    python fuzz/fuzz.py --module dist/roc_pdf.wasm --reproduce build/fuzz/<file>.json
    python fuzz/fuzz.py --module dist/roc_pdf.wasm --minimize build/fuzz/<file>.json

Two targets, each seeded from the corpus (corpus/*/request.json, the
acceptance cases and the rejection cases):

- `bytes` feeds arbitrary bytes to the JSON parser and the decoder: seed
  requests mutated byte by byte (flips, insertions, deletions, repeats,
  truncation, splices of two seeds, JSON tokens) and random bytes.
- `render` feeds structurally valid requests to the full render: seed
  requests with subtrees replaced by values generated from the JSON Schema
  (schema/roc-pdf.schema.json), fields added and removed, and list items
  repeated. Every generated request is checked against the schema before it
  is rendered, and every resource key it names is supplied from the corpus's
  resources.

The invariant: every input ends in a PDF, a diagnostics response that
validates against `#/$defs/Response`, or a memory-cap trap, and after every
`rp_reset` the module holds no live allocation. A `limit_exceeded` response
is a diagnostics response. Anything else is a finding: another trap kind, a
response that is not schema-valid JSON, a result that is neither, a leak, a
render that runs past `--timeout`, or an `internal` response whose feature
fuzz/known.json does not list. Before the targets, every corpus entry is
rendered and checked against its hash with nothing live after the reset,
and every reproducer fuzz/known.json names must still end as it records.

Each finding is written to `--findings` (default build/fuzz/) as a
reproducer: the target, seed and iteration, what went wrong, and the input
itself (`request_base64`, the resources, the limits). `--reproduce FILE`
renders a reproducer again and prints its outcome; `--minimize FILE` shrinks
it to FILE.min.json with the same problem. One instance is reused for every
input and reset after each; it is replaced after a trap, as a wrapper must,
and when its memory passes 128 MiB.

Inputs are a deterministic function of the seed and the iteration number,
so `--ci` and any run with `--iterations` are repeatable; `--seconds` runs
until a time budget instead. Exits 1 if there is any finding.
"""

from __future__ import annotations

import argparse
import base64
import json
import random
import sys
import threading
import time
from pathlib import Path

import wasmtime

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "scripts"))
import wire_schema  # noqa: E402

CORPUS = ROOT / "corpus"
SCHEMA = wire_schema.load()
KNOWN = json.loads((Path(__file__).resolve().parent / "known.json").read_text(encoding="utf-8"))

ABI_VERSION = 4
TRAPS = ["none", "memory_cap", "out_of_memory", "roc_crashed", "protocol", "host_invariant", "unclassified"]
LIMITS = ["max_json_bytes", "max_json_depth", "max_json_items", "max_resource_count", "max_resource_bytes", "max_memory_bytes"]
# An instance whose memory has grown past this is replaced (docs/contributing.md, "Lifecycle").
REPLACE_ABOVE = 128 * 1024 * 1024
# The CI run (--ci): a fixed seed and iteration counts, about a minute on a
# laptop.
CI_SEED = 20261128
CI_ITERATIONS = {"bytes": 30000, "render": 6000}
# roc-pdf reports some lengths near the I64 range as internal errors
# (fuzz/known.json), so the CI run keeps generated lengths within a million
# points of zero, far beyond any page. A run without --ci does not, and
# finds them.
CI_LENGTH_BOUND = 1_000_000
# The timeout needs epoch interruption, whose checks make every wasm frame
# larger: the deepest request the depth ceiling allows needs 382 KiB of
# wasmtime stack without them and 538 KiB with them on x86-64 (244 and
# 336 KiB on arm64; docs/limits.md, "The stack"). The wrappers run without
# them on wasmtime's default 512 KiB, so the fuzzer scales that default by
# the same factor, 1.41, to fit what the wrappers fit and no more.
MAX_WASM_STACK = 720 * 1024


# ---------------------------------------------------------------------------
# The module
# ---------------------------------------------------------------------------


class Module:
    """The compiled module and one live instance of it."""

    def __init__(self, path: Path, timeout: float) -> None:
        config = wasmtime.Config()
        config.epoch_interruption = True
        config.max_wasm_stack = MAX_WASM_STACK
        self.engine = wasmtime.Engine(config)
        self.module = wasmtime.Module.from_file(self.engine, str(path))
        self.timeout = timeout
        self.instances = 0
        self.fresh()

    def fresh(self) -> None:
        self.store = wasmtime.Store(self.engine)
        self.store.set_epoch_deadline(1 << 62)
        self.exports = wasmtime.Instance(self.store, self.module, []).exports(self.store)
        self.memory = self.exports["memory"]
        self.instances += 1
        if self.call("rp_abi_version") != ABI_VERSION:
            raise SystemExit(f"module ABI {self.call('rp_abi_version')} is not {ABI_VERSION}")

    def call(self, name: str, *args: int) -> int:
        result = self.exports[name](self.store, *(arg - (1 << 32) if arg >= 1 << 31 else arg for arg in args))
        return result & 0xFFFFFFFF if isinstance(result, int) else result

    def put(self, data: bytes) -> int:
        if not data:
            return 0
        ptr = self.call("rp_alloc", len(data))
        self.memory.write(self.store, data, ptr)
        return ptr

    def render(self, request: bytes, resources: list[tuple[str, bytes]], limits: dict[str, int]) -> dict:
        """One request on the live instance: `{"status": 0 | 1, "result": bytes}`
        or `{"trap": kind name}` (the instance is then replaced)."""
        timer = threading.Timer(self.timeout, self.engine.increment_epoch)
        self.store.set_epoch_deadline(1)
        timer.start()
        try:
            for name, data in resources:
                encoded = name.encode("utf-8")
                self.call("rp_add_resource", self.put(encoded), len(encoded), self.put(data), len(data))
            status = self.call("rp_render", self.put(request), len(request), *(limits.get(name, 0) for name in LIMITS))
            ptr, length = self.call("rp_result_ptr"), self.call("rp_result_len")
            result = self.memory.read(self.store, ptr, ptr + length)
            self.call("rp_reset")
            outcome = {"status": status, "result": bytes(result), "live": self.call("rp_heap_stat", 0)}
        except wasmtime.Trap as trap:
            # An interrupted store traps again on its next call until its
            # deadline moves.
            self.store.set_epoch_deadline(1 << 62)
            kind = self.call("rp_last_trap")
            name = TRAPS[kind] if kind < len(TRAPS) else str(kind)
            if trap.trap_code == wasmtime.TrapCode.INTERRUPT:
                name = "timeout"
            outcome = {"trap": name, "message": trap.message.splitlines()[0]}
            self.fresh()
        finally:
            timer.cancel()
            self.store.set_epoch_deadline(1 << 62)
        if "trap" not in outcome and self.memory.data_len(self.store) > REPLACE_ABOVE:
            self.fresh()
        return outcome


RESPONSES = wire_schema.response_validator(SCHEMA)
REQUESTS = wire_schema.request_validator(SCHEMA)


def verdict(outcome: dict) -> str | None:
    """None if the outcome keeps the invariant, else what broke it."""
    if "trap" in outcome:
        return None if outcome["trap"] == "memory_cap" else f"trap {outcome['trap']}: {outcome['message']}"
    if outcome["live"] != 0:
        return f"{outcome['live']} allocations live after rp_reset"
    if outcome["status"] == 0:
        return None if outcome["result"].startswith(b"%PDF-") else "status 0 without PDF bytes"
    if outcome["status"] != 1:
        return f"rp_render returned {outcome['status']}"
    try:
        response = json.loads(outcome["result"].decode("utf-8"))
    except (UnicodeDecodeError, ValueError) as error:
        return f"diagnostics are not JSON: {error}"
    errors = list(RESPONSES.iter_errors(response))
    if errors:
        return f"diagnostics do not match the schema at /{'/'.join(map(str, errors[0].absolute_path))}: {errors[0].message[:200]}"
    if not response["diagnostics"]:
        return "a rejection with no diagnostics"
    if response["error"] == "internal":
        features = sorted({diagnostic.get("feature", "") for diagnostic in response["diagnostics"]})
        unknown = [feature for feature in features if feature not in KNOWN["internal"]]
        if unknown:
            return f"internal error not in fuzz/known.json: {', '.join(unknown)}"
    return None


def summary(outcome: dict) -> str:
    if "trap" in outcome:
        return f"trap {outcome['trap']}"
    if outcome["status"] == 0:
        return "pdf"
    try:
        response = json.loads(outcome["result"])
        return f"{response['error']} {response['diagnostics'][0].get('feature')}"
    except (ValueError, KeyError, IndexError, TypeError):
        return "unreadable diagnostics"


# ---------------------------------------------------------------------------
# Seeds and resources
# ---------------------------------------------------------------------------


def seed_requests() -> list[bytes]:
    seeds = [path.read_bytes() for path in sorted(CORPUS.glob("*/request.json"))]
    seeds += [case["request"].encode("utf-8") for case in json.loads((CORPUS / "acceptances.json").read_text(encoding="utf-8"))]
    for case in json.loads((CORPUS / "rejections.json").read_text(encoding="utf-8")):
        seeds.append(base64.b64decode(case["request_base64"]) if "request_base64" in case else case["request"].encode("utf-8"))
    return seeds


def valid_seeds() -> list[dict]:
    """Seed requests the schema accepts: the corpus documents and the
    rejection cases that are schema-valid."""
    found = []
    for raw in seed_requests():
        try:
            value = json.loads(raw)
        except (ValueError, UnicodeDecodeError):
            continue
        try:
            json.dumps(value, ensure_ascii=False).encode("utf-8")
        except UnicodeEncodeError:
            continue  # A lone surrogate: not text the module accepts.
        if REQUESTS.is_valid(value):
            found.append(value)
    return found


def resource_pool() -> dict[str, Path]:
    """Every corpus resource, by a unique key."""
    pool = {}
    for path in sorted(CORPUS.glob("*/resources/*")):
        pool.setdefault(path.name, path)
    return pool


# ---------------------------------------------------------------------------
# The bytes target
# ---------------------------------------------------------------------------

TOKENS = [b"{", b"}", b"[", b"]", b'"', b":", b",", b"\\", b"\\u", b"\\ud800", b"0", b"-0", b"1e999", b"1.5", b"null", b"true", b"false",
          b'"type"', b'"schema":1', b'"document"', b"\xef\xbb\xbf", b"\xc3", b"\xf0\x9f\x98", b"\x00", b" ", b"\n", b"/*", b"NaN", b"[" * 40, b"{\"a\":" * 40]


def mutate_bytes(rng: random.Random, seeds: list[bytes]) -> bytes:
    if rng.random() < 0.05:
        return bytes(rng.randrange(256) for _ in range(rng.randrange(64)))
    data = bytearray(rng.choice(seeds))
    for _ in range(rng.choice([1, 1, 2, 3, 5, 8])):
        if not data:
            data.extend(rng.choice(TOKENS))
            continue
        at = rng.randrange(len(data) + 1)
        choice = rng.randrange(8)
        if choice == 0 and at < len(data):
            data[at] ^= 1 << rng.randrange(8)
        elif choice == 1 and at < len(data):
            data[at] = rng.randrange(256)
        elif choice == 2:
            del data[at : at + rng.randrange(1, 16)]
        elif choice == 3:
            data[at:at] = rng.choice(TOKENS)
        elif choice == 4:
            start = rng.randrange(len(data))
            chunk = data[start : start + rng.randrange(1, 64)]
            data[at:at] = chunk * rng.randrange(1, 4)
        elif choice == 5:
            del data[at:]
        elif choice == 6:
            other = rng.choice(seeds)
            cut = rng.randrange(len(other) + 1)
            data = data[:at] + other[cut:]
        else:
            data[at:at] = str(rng.choice([0, -1, 255, 256, 65535, 2**31, 2**32, 2**63, 2**64, -(2**63) - 1])).encode()
    return bytes(data)


# ---------------------------------------------------------------------------
# The render target: requests generated from the schema
# ---------------------------------------------------------------------------

STRINGS = ["", "a", "Heading", "Tax invoice HF-2026-0417", "en", "en-AU", "ar", "th", "zz", "#183454", "https://example.com/", "intro", "details",
           "شركة السلام", "กรุณาชำระเงิน", "वित्तीय विवरण", "仓库交接", "⌘K", "é", "‮", "\t", "line\nbreak", "x" * 300, "🙂", "2026-09-14T00:00:00Z", "Latn", "Arab", "Hani"]
# Fields whose string is a resource key (docs/wire-format.md: a facade
# `List(U8)` field keeps its name and holds a key into the resource table).
RESOURCE_FIELDS = {"bytes", "pixels"}
# The two forms of a `Length` (docs/wire-format.md), which --length-bound
# limits to that many points either side of zero.
LENGTH_FIELDS = {"points", "millipoints"}


class Generator:
    """Values valid under a schema node. With `minimal`, the smallest one:
    the first alternative with the fewest required fields, no optional
    field, empty lists, 0 or the nearest bound, and empty strings."""

    def __init__(self, rng: random.Random, pool: list[str], minimal: bool = False, length_bound: int | None = None) -> None:
        self.rng = rng
        self.pool = pool
        self.minimal = minimal
        self.length_bound = length_bound
        self.defs = SCHEMA["$defs"]

    def value(self, node: dict, field: str = "", depth: int = 0):
        rng = self.rng
        if "$ref" in node:
            return self.value(self.defs[node["$ref"].rsplit("/", 1)[1]], field, depth)
        if self.minimal:
            return self.smallest(node, field)
        if "enum" in node:
            return rng.choice(node["enum"])
        if "const" in node:
            return node["const"]
        if "oneOf" in node:
            alternatives = node["oneOf"]
            if depth > 6:
                simple = [a for a in alternatives if "const" in a or len(a.get("required", [])) <= 2]
                alternatives = simple or alternatives
            return self.value(rng.choice(alternatives), field, depth + 1)
        kind = node.get("type")
        if kind == "object":
            required = set(node.get("required", []))
            result = {}
            for name, child in node["properties"].items():
                if name in required or (depth < 8 and rng.random() < 0.3):
                    result[name] = self.value(child, name, depth + 1)
            return result
        if kind == "array":
            count = 0 if depth > 8 else rng.choice([0, 1, 1, 2, 3])
            return [self.value(node["items"], field, depth + 1) for _ in range(count)]
        if kind == "integer":
            low, high = node.get("minimum", -(2**63)), node.get("maximum", 2**64 - 1)
            if self.length_bound is not None and field in LENGTH_FIELDS:
                bound = self.length_bound * (1000 if field == "millipoints" else 1)
                low, high = max(low, -bound), min(high, bound)
            picks = [low, high, 0, 1, 2, 3, 8, 12, 100, 1000, rng.randint(low, high)]
            return min(max(rng.choice(picks), low), high)
        if kind == "string":
            if field in RESOURCE_FIELDS and self.pool:
                return rng.choice(self.pool)
            return rng.choice(STRINGS)
        if kind == "boolean":
            return rng.random() < 0.5
        if kind == "number":
            return rng.choice([0, 1, 0.5, 12.25, -3])
        raise ValueError(f"the generator does not handle {node}")

    def smallest(self, node: dict, field: str):
        if "$ref" in node:
            return self.smallest(self.defs[node["$ref"].rsplit("/", 1)[1]], field)
        if "enum" in node:
            return node["enum"][0]
        if "const" in node:
            return node["const"]
        if "oneOf" in node:
            return self.smallest(min(node["oneOf"], key=lambda a: ("const" not in a, len(a.get("required", [])))), field)
        kind = node.get("type")
        if kind == "object":
            return {name: self.smallest(child, name) for name, child in node["properties"].items() if name in node.get("required", [])}
        if kind == "array":
            return []
        if kind == "integer":
            return min(max(0, node.get("minimum", 0)), node.get("maximum", 0))
        if kind == "string":
            return self.pool[0] if field in RESOURCE_FIELDS and self.pool else ""
        if kind == "boolean":
            return False
        return 0


def selected(alternatives: list[dict], item) -> dict | None:
    """The `oneOf` alternative `item` takes, read from its shape as the glue
    spec emits it: a string constant, an object with a `type` constant, or a
    single-key object."""
    for alternative in alternatives:
        if "const" in alternative:
            if item == alternative["const"]:
                return alternative
        elif isinstance(item, dict):
            properties = alternative["properties"]
            if "type" in properties and "const" in properties["type"]:
                if item.get("type") == properties["type"]["const"]:
                    return alternative
            elif list(item) == list(properties):
                return alternative
    return None


def locations(value) -> list[tuple[object, object, dict, str, bool]]:
    """Every (container, key, schema, field name, removable) in a request:
    each place a subtree can be replaced by a generated value of the same
    schema. A list item or an optional field is removable."""
    defs = SCHEMA["$defs"]
    found = []

    def walk(item, schema, name, container, key, removable):
        while "$ref" in schema:
            schema = defs[schema["$ref"].rsplit("/", 1)[1]]
        if container is not None:
            found.append((container, key, schema, name, removable))
        if "oneOf" in schema:
            choice = selected(schema["oneOf"], item)
            if choice is not None and "properties" in choice:
                if "type" in choice["properties"] and "const" in choice["properties"]["type"]:
                    walk_object(item, choice)
                else:
                    ((child_name, child),) = choice["properties"].items()
                    walk(item[child_name], child, child_name, item, child_name, False)
        elif schema.get("type") == "object" and isinstance(item, dict):
            walk_object(item, schema)
        elif schema.get("type") == "array" and isinstance(item, list):
            for index, child in enumerate(item):
                walk(child, schema["items"], name, item, index, True)

    def walk_object(item, schema):
        required = set(schema.get("required", []))
        for child_name, child in schema["properties"].items():
            if child_name in item and not (child_name == "type" and "const" in child):
                walk(item[child_name], child, child_name, item, child_name, child_name not in required)

    walk(value, {"$ref": "#/$defs/Request"}, "", None, None, False)
    return found


def add_optional(rng: random.Random, generator: "Generator", request) -> None:
    """Adds one optional field a record of the request lacks."""
    records = []
    for container, key, schema, _, _ in locations(request):
        item = container[key]
        if "oneOf" in schema:
            schema = selected(schema["oneOf"], item) or {}
        if schema.get("type") == "object" and isinstance(item, dict):
            missing = [name for name in schema["properties"] if name not in item and name not in schema.get("required", [])]
            if missing:
                records.append((item, schema, missing))
    if records:
        item, schema, missing = rng.choice(records)
        name = rng.choice(missing)
        item[name] = generator.value(schema["properties"][name], name, depth=4)


def resource_keys(value, field: str = "") -> list[str]:
    if isinstance(value, dict):
        keys = []
        for name, child in value.items():
            if name in RESOURCE_FIELDS and isinstance(child, str):
                keys.append(child)
            else:
                keys += resource_keys(child, name)
        return keys
    if isinstance(value, list):
        return [key for child in value for key in resource_keys(child, field)]
    return []


def mutate_request(rng: random.Random, seeds: list[dict], pool: dict[str, Path], length_bound: int | None) -> tuple[dict, list[str]]:
    generator = Generator(rng, list(pool), length_bound=length_bound)
    request = json.loads(json.dumps(rng.choice(seeds)))
    if rng.random() < 0.1:
        request = generator.value({"$ref": "#/$defs/Request"})
    for _ in range(rng.choice([1, 1, 2, 3, 4])):
        spots = locations(request)
        if not spots:
            break
        container, key, schema, field, removable = rng.choice(spots)
        choice = rng.randrange(5)
        if choice == 0 or (choice in (1, 3) and not isinstance(container, list)) or (choice == 2 and not removable):
            container[key] = generator.value(schema, field, depth=rng.randrange(2, 7))
        elif choice == 1:
            container.insert(key, json.loads(json.dumps(container[key])))
        elif choice == 2:
            del container[key]
        elif choice == 3:
            container[key:key] = [json.loads(json.dumps(container[key])) for _ in range(rng.randrange(1, 8))]
        else:
            add_optional(rng, generator, request)
    # The module accepts one schema version; keep most requests on it.
    if request.get("schema") != 1 and rng.random() < 0.9:
        request["schema"] = 1
    # A key no corpus resource has (a rejection seed's) stays unsupplied.
    keys = sorted(set(resource_keys(request)) & set(pool))
    if rng.random() < 0.05 and pool:
        keys.append(rng.choice(sorted(set(pool) - set(keys)) or list(pool)))
    return request, keys


# ---------------------------------------------------------------------------
# Running
# ---------------------------------------------------------------------------


def make_input(target: str, seed: int, iteration: int, context: dict) -> dict:
    rng = random.Random(f"{target}:{seed}:{iteration}")
    if target == "bytes":
        return {"request": mutate_bytes(rng, context["bytes_seeds"]), "resources": [], "limits": {}}
    for _ in range(20):
        request, keys = mutate_request(rng, context["valid_seeds"], context["pool"], context["length_bound"])
        if REQUESTS.is_valid(request):
            break
    else:
        raise SystemExit(f"render {seed}:{iteration}: the generator produced no schema-valid request")
    limits = {}
    if rng.random() < 0.1:
        limits["max_json_depth"] = 256
    return {
        "request": json.dumps(request, ensure_ascii=False).encode("utf-8"),
        "resources": [(key, context["pool"][key].read_bytes()) for key in keys],
        "resource_paths": {key: str(context["pool"][key].relative_to(ROOT)) for key in keys},
        "limits": limits,
    }


def reproducer(target: str, seed: int, iteration: int, problem: str, given: dict, outcome: dict) -> dict:
    return {
        "target": target,
        "seed": seed,
        "iteration": iteration,
        "problem": problem,
        "outcome": summary(outcome),
        "request_base64": base64.b64encode(given["request"]).decode("ascii"),
        "resources": {name: {"path": given["resource_paths"][name]} if name in given.get("resource_paths", {}) else {"base64": base64.b64encode(data).decode("ascii")} for name, data in given["resources"]},
        "limits": given["limits"],
    }


def from_reproducer(record: dict) -> dict:
    resources = []
    for name, source in record["resources"].items():
        resources.append((name, (ROOT / source["path"]).read_bytes() if "path" in source else base64.b64decode(source["base64"])))
    return {"request": base64.b64decode(record["request_base64"]), "resources": resources, "limits": record.get("limits", {})}


def signature(problem: str | None) -> str | None:
    """What a minimized input must keep: an unknown internal error's
    features, or the kind of any other problem without its message."""
    if problem is None or problem.startswith("internal error"):
        return problem
    return problem.split(":")[0]


def minimize(module: Module, record: dict) -> dict:
    """A smaller input with the same problem: a request (render target) loses
    list items and optional fields, and has subtrees replaced by the
    smallest values the schema allows, while it stays schema-valid; a bytes
    input loses chunks of bytes. Resources no key names are dropped."""
    given = from_reproducer(record)
    wanted = signature(verdict(module.render(**given)))
    if wanted is None:
        raise SystemExit("the reproducer keeps the invariant; nothing to minimize")

    def same(request: bytes, resources) -> bool:
        return signature(verdict(module.render(request, resources, given["limits"]))) == wanted

    resources = given["resources"]
    if record["target"] == "bytes":
        data = given["request"]
        chunk = max(1, len(data) // 2)
        while chunk >= 1:
            at = 0
            while at < len(data):
                candidate = data[:at] + data[at + chunk :]
                if same(candidate, resources):
                    data = candidate
                else:
                    at += chunk
            chunk //= 2
        request_bytes = data
    else:
        value = json.loads(given["request"])
        changed = True
        while changed:
            changed = False
            for container, key, schema, field, removable in reversed(locations(value)):
                try:
                    original = container[key]
                except (IndexError, KeyError):
                    continue
                smallest = Generator(random.Random(0), [], minimal=True).value(schema, field) if not removable else None
                for attempt in (["remove"] if removable else []) + (["smallest"] if smallest is not None and smallest != original else []):
                    if attempt == "remove":
                        del container[key]
                    else:
                        container[key] = smallest
                    keys = set(resource_keys(value))
                    kept = [(name, data) for name, data in resources if name in keys]
                    encoded = json.dumps(value, ensure_ascii=False).encode("utf-8")
                    if REQUESTS.is_valid(value) and same(encoded, kept):
                        resources, changed = kept, True
                        break
                    if attempt == "remove":
                        if isinstance(container, list):
                            container.insert(key, original)
                        else:
                            container[key] = original
                    else:
                        container[key] = original
                if changed:
                    break
        request_bytes = json.dumps(value, ensure_ascii=False).encode("utf-8")
    smaller = dict(record, request_base64=base64.b64encode(request_bytes).decode("ascii"))
    smaller["resources"] = {name: source for name, source in record["resources"].items() if name in {n for n, _ in resources}}
    smaller["outcome"] = summary(module.render(request_bytes, resources, given["limits"]))
    return smaller


def render_corpus(module: Module) -> int:
    """Renders every corpus entry, with its resources and limits, on the one
    instance: each must give its expected PDF with nothing live after the
    reset."""
    import hashlib

    failed = 0
    for entry in sorted(path.parent for path in CORPUS.glob("*/request.json")):
        resources = [(path.name, path.read_bytes()) for path in sorted((entry / "resources").glob("*"))]
        limits = json.loads((entry / "limits.json").read_text(encoding="utf-8")) if (entry / "limits.json").exists() else {}
        outcome = module.render((entry / "request.json").read_bytes(), resources, limits)
        expected = (entry / "expected.sha256").read_text(encoding="utf-8").split()[0]
        if "trap" in outcome or outcome["status"] != 0 or hashlib.sha256(outcome["result"]).hexdigest() != expected or outcome["live"] != 0:
            failed += 1
            print(f"fuzz corpus {entry.name}: {summary(outcome)}, live {outcome.get('live')}, expected {expected}", file=sys.stderr)
    print(json.dumps({"target": "corpus", "entries": len(list(CORPUS.glob("*/request.json"))), "failed": failed, "live_after_every_reset": 0 if not failed else None}))
    return failed


def check_known(module: Module) -> int:
    """Renders every reproducer fuzz/known.json lists: each must still end
    as it records. A changed outcome means roc-pdf (or the shim) changed:
    remove the entry if the defect is fixed, or update it."""
    reproducers = [entry["reproducer"] for entry in KNOWN["internal"].values()] + list(KNOWN["traps"])
    changed = 0
    for path in reproducers:
        record = json.loads((ROOT / path).read_text(encoding="utf-8"))
        outcome = summary(module.render(**from_reproducer(record)))
        if outcome != record["outcome"]:
            changed += 1
            print(f"fuzz known {path}: now {outcome}, recorded {record['outcome']}", file=sys.stderr)
    print(json.dumps({"target": "known", "reproducers": len(reproducers), "changed": changed}))
    return changed


def run(module: Module, targets: list[str], seed: int, iterations: dict[str, int] | None, seconds: float | None, findings_dir: Path, length_bound: int | None) -> int:
    context = {"bytes_seeds": seed_requests(), "valid_seeds": valid_seeds(), "pool": resource_pool(), "length_bound": length_bound}
    found = render_corpus(module) + check_known(module)
    for target in targets:
        started = time.monotonic()
        counts: dict[str, int] = {}
        iteration = 0
        while True:
            if iterations is not None and iteration >= iterations[target]:
                break
            if seconds is not None and time.monotonic() - started >= seconds / len(targets):
                break
            given = make_input(target, seed, iteration, context)
            outcome = module.render(given["request"], given["resources"], given["limits"])
            label = summary(outcome).split(" ")[0]
            counts[label] = counts.get(label, 0) + 1
            problem = verdict(outcome)
            if problem:
                found += 1
                findings_dir.mkdir(parents=True, exist_ok=True)
                path = findings_dir / f"{target}-{seed}-{iteration}.json"
                path.write_text(json.dumps(reproducer(target, seed, iteration, problem, given, outcome), indent=2) + "\n", encoding="utf-8")
                print(f"fuzz {target} {seed}:{iteration}: {problem} (reproducer {path})", file=sys.stderr)
            iteration += 1
        elapsed = time.monotonic() - started
        print(json.dumps({"target": target, "seed": seed, "iterations": iteration, "seconds": round(elapsed, 1), "outcomes": dict(sorted(counts.items())), "instances": module.instances}))
    return found


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--module", type=Path, default=ROOT / "dist" / "roc_pdf.wasm")
    parser.add_argument("--target", choices=["bytes", "render", "both"], default="both")
    parser.add_argument("--seed", type=int, default=CI_SEED, help="the run's seed (default: the CI seed)")
    parser.add_argument("--iterations", type=int, help="inputs per target")
    parser.add_argument("--seconds", type=float, help="run until this time budget, shared by the targets, instead of a fixed count")
    parser.add_argument("--timeout", type=float, default=60.0, help="seconds one render may take before it is a finding")
    parser.add_argument("--length-bound", type=int, help="render target: generate lengths within this many points of zero (the CI run uses CI_LENGTH_BOUND)")
    parser.add_argument("--ci", action="store_true", help="the CI run: CI_SEED, CI_ITERATIONS and CI_LENGTH_BOUND")
    parser.add_argument("--findings", type=Path, default=ROOT / "build" / "fuzz", help="where reproducers are written")
    parser.add_argument("--reproduce", type=Path, help="render one reproducer and print its outcome")
    parser.add_argument("--minimize", type=Path, help="shrink one reproducer to <name>.min.json, keeping its problem")
    args = parser.parse_args(argv)

    module = Module(args.module, args.timeout)
    if args.minimize:
        smaller = minimize(module, json.loads(args.minimize.read_text(encoding="utf-8")))
        target = args.minimize.with_suffix(".min.json")
        target.write_text(json.dumps(smaller, indent=2) + "\n", encoding="utf-8")
        print(f"{target}: {len(base64.b64decode(smaller['request_base64']))} bytes, {smaller['outcome']}")
        print(base64.b64decode(smaller["request_base64"]).decode("utf-8", "replace"))
        return 0
    if args.reproduce:
        record = json.loads(args.reproduce.read_text(encoding="utf-8"))
        outcome = module.render(**from_reproducer(record))
        problem = verdict(outcome)
        print(f"{args.reproduce}: {summary(outcome)}; {problem or 'keeps the invariant'}")
        if "result" in outcome and outcome.get("status") == 1:
            print(outcome["result"].decode("utf-8", "replace"))
        return 1 if problem else 0

    if args.ci:
        targets, seed, iterations, length_bound = ["bytes", "render"], CI_SEED, dict(CI_ITERATIONS), CI_LENGTH_BOUND
    else:
        if args.iterations is None and args.seconds is None:
            parser.error("give --ci, --iterations or --seconds")
        targets = ["bytes", "render"] if args.target == "both" else [args.target]
        seed, length_bound = args.seed, args.length_bound
        iterations = None if args.iterations is None else dict.fromkeys(targets, args.iterations)
    found = run(module, targets, seed, iterations, args.seconds, args.findings, length_bound)
    print(f"fuzz: {found} finding{'s' if found != 1 else ''}", file=sys.stderr)
    return 1 if found else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
