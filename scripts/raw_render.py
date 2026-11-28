#!/usr/bin/env python3
"""Render one request through dist/roc_pdf.wasm using only the raw module ABI
(no wrapper package), from Python with wasmtime.

    python scripts/raw_render.py <module.wasm> <request.json> <output> [--limit name=value ...] [name=path | name=zeros:N ...]

`--limit` overrides one of the six limits of `rp_render` (docs/limits.md); an
omitted limit is passed as 0, the module default. A resource is a file, or
`zeros:N` for N zero bytes written straight into module memory.

Writes the PDF to <output> and exits 0, or writes the diagnostics JSON to
<output> and exits 3. A memory-cap trap exits 4 and any other trap 5, told
apart by rp_last_trap; a usage error exits 2.
"""

import ctypes
import re
import sys
import time
from pathlib import Path

import wasmtime

ABI_VERSION = 4
# rp_last_trap values, by name.
TRAPS = ["none", "memory_cap", "out_of_memory", "roc_crashed", "protocol", "host_invariant", "unclassified"]
# The order of the limit arguments of rp_render, after json_ptr and json_len.
LIMITS = ["max_json_bytes", "max_json_depth", "max_json_items", "max_resource_count", "max_resource_bytes", "max_memory_bytes"]


def usage(message: str) -> int:
    print(message, file=sys.stderr)
    print(__doc__, file=sys.stderr)
    return 2


def main(argv: list[str]) -> int:
    limits = dict.fromkeys(LIMITS, 0)
    positional = []
    args = iter(argv)
    for arg in args:
        if arg == "--limit":
            name, _, value = next(args, "").partition("=")
            if name not in limits or not value.isdigit() or int(value) > 0xFFFFFFFF:
                return usage(f"bad limit '{name}={value}'")
            limits[name] = int(value)
        else:
            positional.append(arg)
    if len(positional) < 3:
        return usage("missing arguments")
    module_path, request_path, output_path, *resource_args = positional

    started = time.perf_counter()
    engine = wasmtime.Engine()
    module = wasmtime.Module.from_file(engine, module_path)
    store = wasmtime.Store(engine)
    instance = wasmtime.Instance(store, module, [])
    compiled = time.perf_counter()

    exports = instance.exports(store)
    memory = exports["memory"]

    # Every ABI value is a u32, which WebAssembly carries as an i32: pass
    # values above 2**31 - 1 as their two's complement and read results back
    # as unsigned, so addresses above 2 GiB work.
    def call(name: str, *args: int) -> int:
        result = exports[name](store, *(arg - (1 << 32) if arg >= 1 << 31 else arg for arg in args))
        return result & 0xFFFFFFFF if isinstance(result, int) else result

    if call("rp_abi_version") != ABI_VERSION:
        raise RuntimeError(f"module ABI {call('rp_abi_version')} is not {ABI_VERSION}")

    def reserve(length: int) -> int:
        return call("rp_alloc", length) if length else 0

    def put(data: bytes) -> int:
        ptr = reserve(len(data))
        if data:
            memory.write(store, data, ptr)
        return ptr

    try:
        for arg in resource_args:
            name, sep, source = arg.partition("=")
            if not sep:
                return usage(f"bad resource '{arg}'")
            name_bytes = name.encode("utf-8")
            name_ptr = put(name_bytes)
            zeros = re.fullmatch(r"zeros:(\d+)", source)
            if zeros:
                length = int(zeros.group(1))
                ptr = reserve(length)
                if length:
                    ctypes.memset(ctypes.addressof(memory.data_ptr(store).contents) + ptr, 0, length)
            else:
                data = Path(source).read_bytes()
                length = len(data)
                ptr = put(data)
            call("rp_add_resource", name_ptr, len(name_bytes), ptr, length)

        request = Path(request_path).read_bytes()
        status = call("rp_render", put(request), len(request), *(limits[name] for name in LIMITS))
    except wasmtime.Trap as trap:
        kind = call("rp_last_trap")
        name = TRAPS[kind] if kind < len(TRAPS) else str(kind)
        print(f"python: trap: {name} ({trap.message.splitlines()[0]})", file=sys.stderr)
        return 4 if kind == 1 else 5
    rendered = time.perf_counter()
    ptr = call("rp_result_ptr")
    length = call("rp_result_len")
    result = memory.read(store, ptr, ptr + length)
    call("rp_reset")

    Path(output_path).write_bytes(result)
    print(
        f"python: status {status}, {len(result)} bytes, "
        f"compile {(compiled - started) * 1000:.0f} ms, render {(rendered - compiled) * 1000:.0f} ms",
        file=sys.stderr,
    )
    return 0 if status == 0 else 3


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
