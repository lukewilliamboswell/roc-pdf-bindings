#!/usr/bin/env python3
"""Test the module ABI from Python with wasmtime and no wrapper: rendering,
diagnostics, every protocol violation, trap classification through
rp_last_trap, and reuse of one instance. scripts/raw_abi.mjs is the same test
for Node; keep the two in step.

    python scripts/raw_abi.py --module <roc_pdf.wasm> --skeleton <corpus/skeleton> [--renders N] [--probe <probe.wasm>]

The last line printed is a JSON summary of the reuse run. Exits 0 when every
check passes and 1 otherwise.
"""

import argparse
import hashlib
import json
import sys
import time
from pathlib import Path

import wasmtime

ABI_VERSION = 4
# rp_last_trap values.
TRAP = {"none": 0, "memory_cap": 1, "out_of_memory": 2, "roc_crashed": 3, "protocol": 4, "host_invariant": 5, "unclassified": 6}
MAX_JSON_DEPTH_CEILING = 256
LIMITS = ["max_json_bytes", "max_json_depth", "max_json_items", "max_resource_count", "max_resource_bytes", "max_memory_bytes"]

failures = 0


def check(condition: bool, message: str) -> bool:
    global failures
    if not condition:
        failures += 1
        print(f"python abi: FAIL {message}", file=sys.stderr)
    return condition


class Trapped(Exception):
    def __init__(self, kind: int):
        self.kind = kind


class Raw:
    """One instance and the raw calls on it. Every ABI value is a u32 that
    WebAssembly carries as an i32: arguments above 2**31 - 1 are passed as
    their two's complement and results are read with `& 0xFFFFFFFF`."""

    def __init__(self, engine: wasmtime.Engine, module: wasmtime.Module):
        self.store = wasmtime.Store(engine)
        self.exports = wasmtime.Instance(self.store, module, []).exports(self.store)
        self.memory = self.exports["memory"]

    def call(self, name: str, *values: int):
        result = self.exports[name](self.store, *(value - (1 << 32) if value >= 1 << 31 else value for value in values))
        return result & 0xFFFFFFFF if isinstance(result, int) else result

    def attempt(self, body):
        """Runs `body`; returns ("trap", kind) if it trapped, else ("value", result)."""
        try:
            return "value", body()
        except wasmtime.Trap:
            return "trap", self.call("rp_last_trap")

    def memory_bytes(self) -> int:
        return self.memory.data_len(self.store)

    def put(self, data: bytes) -> int:
        if not data:
            return 0
        ptr = self.call("rp_alloc", len(data))
        self.memory.write(self.store, data, ptr)
        return ptr

    def add_resource(self, name, data: bytes) -> None:
        name_bytes = name.encode("utf-8") if isinstance(name, str) else name
        name_ptr = self.put(name_bytes)
        self.call("rp_add_resource", name_ptr, len(name_bytes), self.put(data), len(data))

    def result(self) -> bytes:
        ptr = self.call("rp_result_ptr")
        return self.memory.read(self.store, ptr, ptr + self.call("rp_result_len"))

    def render(self, request, **limits) -> tuple[int, bytes]:
        data = request.encode("utf-8") if isinstance(request, str) else request
        status = self.call("rp_render", self.put(data), len(data), *(limits.get(name, 0) for name in LIMITS))
        result = self.result()
        self.call("rp_reset")
        return status, result

    def stats(self) -> dict:
        return {"live_count": self.call("rp_heap_stat", 0), "live_bytes": self.call("rp_heap_stat", 1), "peak_bytes": self.call("rp_heap_stat", 2)}


def sha256(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def feature(data: bytes) -> str:
    return json.loads(data)["diagnostics"][0].get("feature")


def nested(depth: int) -> str:
    return '{"schema":1,"options":{},"document":{"language":"en","title":' + "[" * depth + "]" * depth + ',"contents":[]}}'


def nested_sections(depth: int) -> str:
    """Sections nested to JSON depth `depth` (even, at least 6): the deepest
    request the decoder and roc-pdf walk, which the parser alone does not."""
    inner = '{"type":"paragraph","text":"x"}'
    for _ in range((depth - 4) // 2):
        inner = '{"type":"section","contents":[' + inner + "]}"
    return '{"schema":1,"options":{},"document":{"language":"en","title":"t","contents":[' + inner + "]}}"


def expect_trap(engine, module, name: str, kind: int, body) -> None:
    """Expects `body` (given a fresh instance) to trap with `kind`, and the
    instance to stay poisoned afterwards."""
    raw = Raw(engine, module)
    outcome, value = raw.attempt(lambda: body(raw))
    if not check(outcome == "trap", f"{name}: did not trap"):
        return
    check(value == kind, f"{name}: trap kind {value}, expected {kind}")
    again = raw.attempt(lambda: raw.call("rp_reset"))
    check(again == ("trap", kind), f"{name}: rp_reset after the trap did not trap again with the same kind")
    check(raw.call("rp_abi_version") == ABI_VERSION, f"{name}: rp_abi_version failed after a trap")
    print(f"python abi: {name}: trap {value}", file=sys.stderr)


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--module", required=True)
    parser.add_argument("--skeleton", required=True, type=Path)
    parser.add_argument("--renders", type=int, default=1000)
    parser.add_argument("--probe")
    args = parser.parse_args(argv)

    engine = wasmtime.Engine()
    module = wasmtime.Module.from_file(engine, args.module)
    skeleton = (args.skeleton / "request.json").read_bytes()
    skeleton_hash = (args.skeleton / "expected.sha256").read_text(encoding="utf-8").split()[0]

    raw = Raw(engine, module)
    check(raw.call("rp_abi_version") == ABI_VERSION, "rp_abi_version")
    check(raw.call("rp_last_trap") == TRAP["none"], "rp_last_trap before any call")
    raw.call("rp_reset")
    check(raw.stats()["live_count"] == 0, "an initial rp_reset leaves nothing live")

    status, pdf = raw.render(skeleton)
    check(status == 0 and sha256(pdf) == skeleton_hash, "the skeleton renders to its expected bytes")

    status, bad = raw.render('{"schema":1,"options":{},"document":{"language":"en","title":"t","contents":[],"extra":1}}')
    check(status == 1 and feature(bad) == "wire.unknown_field", "a bad request gives diagnostics")

    status = raw.call("rp_render", 0, 0, 0, 0, 0, 0, 0, 0)
    check(status == 1 and feature(raw.result()) == "wire.invalid_json", "an empty request is invalid JSON")
    raw.call("rp_reset")
    raw.call("rp_reset")

    for index in range(100):
        raw.add_resource(f"r{index}", bytes([index]))
    raw.add_resource("", b"")
    status, many = raw.render(skeleton)
    check(status == 1 and feature(many) == "wire.unreferenced_resource", "101 resources, one empty and one with an empty name, are accepted and reported unreferenced")

    status, deep = raw.render(nested(MAX_JSON_DEPTH_CEILING - 3), max_json_depth=MAX_JSON_DEPTH_CEILING)
    check(status == 1 and feature(deep) == "wire.wrong_type", f"nesting to the max_json_depth ceiling ({MAX_JSON_DEPTH_CEILING}) parses")
    status, sections = raw.render(nested_sections(MAX_JSON_DEPTH_CEILING), max_json_depth=MAX_JSON_DEPTH_CEILING)
    check(status == 1 and feature(sections) == "semantics.container_depth", f"sections nested to the ceiling ({MAX_JSON_DEPTH_CEILING}) decode and reach roc-pdf's depth budget")
    check(raw.call("rp_last_trap") == TRAP["none"] and raw.stats()["live_count"] == 0, "no trap and nothing live after the checks")
    print("python abi: render, diagnostics, empty request, many resources and the depth ceiling", file=sys.stderr)

    def trap(name, kind, body):
        expect_trap(engine, module, name, TRAP[kind], body)

    def render_twice(raw):
        raw.call("rp_render", raw.put(skeleton), len(skeleton), 0, 0, 0, 0, 0, 0)
        raw.call("rp_render", 0, 0, 0, 0, 0, 0, 0, 0)

    def alloc_while_held(raw):
        raw.call("rp_render", 0, 0, 0, 0, 0, 0, 0, 0)
        raw.call("rp_alloc", 4)

    def len_after_reset(raw):
        raw.render("{}")
        raw.call("rp_result_len")

    def unconsumed(raw):
        raw.put(b"\x01")
        raw.call("rp_render", raw.put(skeleton), len(skeleton), 0, 0, 0, 0, 0, 0)

    def big_resource(raw):
        raw.add_resource("big", bytes(2 * 1024 * 1024))
        raw.render(skeleton, max_memory_bytes=1024 * 1024)

    def repeated(raw):
        raw.add_resource("font", b"\x01")
        raw.add_resource("font", b"\x02")

    def same_buffer(raw):
        ptr = raw.put(b"a")
        raw.call("rp_add_resource", ptr, 1, ptr, 1)

    trap("memory cap during the render", "memory_cap", lambda raw: raw.render(skeleton, max_memory_bytes=262144))
    trap("memory cap on the request buffers", "memory_cap", big_resource)
    trap("rp_render while a result is held", "protocol", render_twice)
    trap("rp_alloc while a result is held", "protocol", alloc_while_held)
    trap("rp_result_ptr with no result", "protocol", lambda raw: raw.call("rp_result_ptr"))
    trap("rp_result_len after rp_reset", "protocol", len_after_reset)
    trap("rp_render on an unknown pointer", "protocol", lambda raw: raw.call("rp_render", 8, 1, 0, 0, 0, 0, 0, 0))
    trap("rp_render with a mismatched length", "protocol", lambda raw: raw.call("rp_render", raw.put(skeleton), len(skeleton) - 1, 0, 0, 0, 0, 0, 0))
    trap("rp_render with an unconsumed buffer", "protocol", unconsumed)
    trap(f"max_json_depth above {MAX_JSON_DEPTH_CEILING}", "protocol", lambda raw: raw.render(skeleton, max_json_depth=MAX_JSON_DEPTH_CEILING + 1))
    trap("a resource name that is not UTF-8", "protocol", lambda raw: raw.add_resource(b"\xff", b"\x01"))
    trap("a repeated resource name", "protocol", repeated)
    trap("one buffer as both name and bytes", "protocol", same_buffer)
    trap("an unknown rp_heap_stat", "protocol", lambda raw: raw.call("rp_heap_stat", 3))

    # A trap the host does not raise, here an engine stack too small for the
    # deepest request the ceiling allows (244 KiB on arm64, 382 KiB on
    # x86-64), is reported as
    # unclassified.
    small_stack = wasmtime.Config()
    small_stack.max_wasm_stack = 64 * 1024
    small_engine = wasmtime.Engine(small_stack)
    expect_trap(
        small_engine,
        wasmtime.Module.from_file(small_engine, args.module),
        "an exhausted engine stack",
        TRAP["unclassified"],
        lambda raw: raw.render(nested_sections(MAX_JSON_DEPTH_CEILING), max_json_depth=MAX_JSON_DEPTH_CEILING),
    )

    # Reuse: one instance renders the skeleton `renders` times. After each
    # rp_reset nothing may be live, and linear memory must stop growing.
    raw = Raw(engine, module)
    memory = []
    max_live_after_reset = 0
    started = time.perf_counter()
    for index in range(args.renders):
        status, pdf = raw.render(skeleton)
        if not check(status == 0 and sha256(pdf) == skeleton_hash, f"reuse render {index + 1}: wrong bytes"):
            break
        stats = raw.stats()
        max_live_after_reset = max(max_live_after_reset, stats["live_count"], stats["live_bytes"])
        memory.append(raw.memory_bytes())
    elapsed = time.perf_counter() - started
    # Peak live bytes of a render, read before its rp_reset.
    raw.call("rp_render", raw.put(skeleton), len(skeleton), 0, 0, 0, 0, 0, 0)
    peak = raw.call("rp_heap_stat", 2)
    raw.call("rp_reset")
    settled = memory[min(9, len(memory) - 1)]
    check(max_live_after_reset == 0, f"reuse: {max_live_after_reset} live after an rp_reset")
    check(memory[-1] == settled, f"reuse: linear memory grew from {settled} after render 10 to {memory[-1]}")
    print(
        json.dumps(
            {
                "runtime": "python",
                "renders": len(memory),
                "live_after_every_reset": max_live_after_reset,
                "memory_after_first": memory[0],
                "memory_after_tenth": settled,
                "memory_after_last": memory[-1],
                "peak_live_bytes": peak,
                "ms_per_render": round(elapsed * 1000 / len(memory), 1),
            }
        )
    )

    if args.probe:
        probe = wasmtime.Module.from_file(engine, args.probe)
        expect_trap(engine, probe, "probe: a Roc crash", TRAP["roc_crashed"], lambda raw: raw.render("crash"))
        expect_trap(engine, probe, "probe: the cap on a Roc allocation", TRAP["memory_cap"], lambda raw: raw.render("alloc", max_json_items=2_000_000, max_memory_bytes=1_000_000))
        raw = Raw(engine, probe)
        for word in ["dbg", "expect"]:
            status, result = raw.render(word)
            check(status == 0 and result == b"" and raw.call("rp_last_trap") == TRAP["none"], f"probe: {word} is discarded")
        status, result = raw.render("alloc", max_json_items=1000)
        check(status == 0 and result == b"\x07" * 1000, "probe: alloc returns its bytes")
        raw.add_resource("a", b"xyz")
        raw.add_resource("é", b"")
        raw.add_resource("long name of a resource", b"\x00\xff")
        status, result = raw.render("resources")
        check(status == 0 and result == "a=xyz;é=;long name of a resource=".encode() + b"\x00\xff;", "probe: resources arrive intact and in order")
        status, result = raw.render("anything else")
        check(status == 1 and result == b"anything else", "probe: the request arrives intact")
        for _ in range(args.renders):
            raw.render("alloc", max_json_items=4096)
        check(raw.stats()["live_count"] == 0, "probe: nothing live after reuse")
        print("python abi: probe: dbg, expect, alloc, resources and reuse", file=sys.stderr)

    if failures:
        print(f"python abi: {failures} checks failed", file=sys.stderr)
        return 1
    print("python abi: every check passed", file=sys.stderr)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
