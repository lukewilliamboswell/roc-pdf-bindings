#!/usr/bin/env python3
"""Render one request through dist/roc_pdf.wasm using only the raw module ABI
(no wrapper package), from Python with wasmtime.

    python scripts/raw_render.py <module.wasm> <request.json> <output> [name=path ...]

Writes the PDF to <output> and exits 0, or writes the diagnostics JSON to
<output> and exits 3. A trap exits 1.
"""

import sys
import time
from pathlib import Path

import wasmtime

ABI_VERSION = 1
MAX_MEMORY_BYTES = 1024 * 1024 * 1024


def main(argv: list[str]) -> int:
    if len(argv) < 3:
        print(__doc__, file=sys.stderr)
        return 2
    module_path, request_path, output_path, *resource_args = argv

    started = time.perf_counter()
    engine = wasmtime.Engine()
    module = wasmtime.Module.from_file(engine, module_path)
    store = wasmtime.Store(engine)
    instance = wasmtime.Instance(store, module, [])
    compiled = time.perf_counter()

    exports = instance.exports(store)
    memory = exports["memory"]

    def call(name: str, *args: int) -> int:
        return exports[name](store, *args)

    if call("rp_abi_version") != ABI_VERSION:
        raise RuntimeError(f"module ABI {call('rp_abi_version')} is not {ABI_VERSION}")

    def put(data: bytes) -> int:
        if not data:
            return 0
        ptr = call("rp_alloc", len(data))
        memory.write(store, data, ptr)
        return ptr

    for arg in resource_args:
        name, _, path = arg.partition("=")
        name_bytes = name.encode("utf-8")
        data = Path(path).read_bytes()
        name_ptr = put(name_bytes)
        ptr = put(data)
        call("rp_add_resource", name_ptr, len(name_bytes), ptr, len(data))

    request = Path(request_path).read_bytes()
    status = call("rp_render", put(request), len(request), MAX_MEMORY_BYTES)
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
