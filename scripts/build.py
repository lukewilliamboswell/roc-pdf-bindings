#!/usr/bin/env python3
"""Build dist/roc_pdf.wasm from a clean checkout.

    python3 scripts/build.py                # dist/roc_pdf.wasm
    python3 scripts/build.py --debug-host   # build/debug/roc_pdf.wasm and build/debug/probe.wasm

Steps:

1. Check the pins: the Roc and Zig versions, the package URLs in the app
   headers, and the SHA-256 of the roc-pdf and roc-parser bundles.
2. Check that every generated file matches its source (regenerate.py --check).
3. Compile shim/host/host.zig with Zig to the relocatable wasm32 object
   shim/platform/targets/wasm32/host.wasm.
4. Build shim/app/main.roc with `roc build --target=wasm32 --opt=speed`.
5. Write dist/roc_pdf.wasm.sha256.

The build takes about two minutes, nearly all of it in step 4.

`--debug-host` compiles the host with Zig's safety checks (`-O safe`), which
also makes `rp_reset` trap if any Roc allocation is still live, and builds
the same app into build/debug/roc_pdf.wasm instead of dist/. It also builds
shim/probe/main.roc, a small app on the same platform that exercises the
host (a Roc `crash`, `dbg`, `expect`, resources and the memory cap), into
build/debug/probe.wasm. The `host` suite of scripts/test.py tests both. The
shipped module is always the default build.
"""

from __future__ import annotations

import argparse
import subprocess
import sys
import time
from pathlib import Path

import regenerate
from toolchain import ROOT, Failure, check_roc_clean, check_bundles, check_url_pins, log, main_guard, roc, run, sha256_file, zig

HOST_OBJECT = ROOT / "shim" / "platform" / "targets" / "wasm32" / "host.wasm"
MODULE = ROOT / "dist" / "roc_pdf.wasm"
DEBUG_DIR = ROOT / "build" / "debug"
DEBUG_MODULE = DEBUG_DIR / "roc_pdf.wasm"
PROBE_MODULE = DEBUG_DIR / "probe.wasm"

# The module's shadow stack, at the start of linear memory. It is the
# compiler's default, passed explicitly so a change of default cannot change
# the module silently. The layout is stack first, so an overflow traps.
WASM_STACK_SIZE = 8 * 1024 * 1024


def build_host(zig_path: str, debug: bool) -> None:
    HOST_OBJECT.parent.mkdir(parents=True, exist_ok=True)
    run(
        [
            zig_path,
            "build-obj",
            "-target",
            "wasm32-freestanding",
            "-O",
            "safe" if debug else "fast",
            "-fPIC",
            "-ffunction-sections",
            "-fdata-sections",
            "-fcompiler-rt",
            f"-femit-bin={HOST_OBJECT}",
            "host.zig",
        ],
        cwd=ROOT / "shim" / "host",
    )


# The probe's one `dbg`, which Roc warns about in an optimized build (and
# exits 2 for) and which the probe exists to test.
PROBE_DBG_WARNING = "`dbg` in optimized build"


def build_module(roc_path: str, app: str, module: Path) -> None:
    module.parent.mkdir(parents=True, exist_ok=True)
    args = [
        roc_path,
        "build",
        "--target=wasm32",
        "--opt=speed",
        f"--wasm-stack-size={WASM_STACK_SIZE}",
        f"--output={module}",
        app,
    ]
    if module == PROBE_MODULE:
        log(" ".join(args))
        result = subprocess.run(args, cwd=ROOT, text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        sys.stderr.write(result.stdout)
        if result.returncode not in (0, 2) or "0 errors and 1 warning found" not in result.stdout or PROBE_DBG_WARNING not in result.stdout:
            raise Failure(f"roc build {app}: expected exactly the one dbg warning")
    else:
        check_roc_clean(run(args, capture=True).stdout, f"roc build {app}")
    if not module.exists():
        raise Failure(f"roc build did not write {module}")


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--debug-host", action="store_true", help="build the safety-checked host and the probe into build/debug/")
    args = parser.parse_args(argv)

    started = time.monotonic()
    roc_path = roc()
    zig_path = zig()
    check_url_pins()
    check_bundles()
    regenerate.main(["--check"])
    build_host(zig_path, args.debug_host)
    if args.debug_host:
        build_module(roc_path, "shim/probe/main.roc", PROBE_MODULE)
        build_module(roc_path, "shim/app/main.roc", DEBUG_MODULE)
        for module in (PROBE_MODULE, DEBUG_MODULE):
            log(f"built {module.relative_to(ROOT)}: {module.stat().st_size} bytes")
        log(f"{time.monotonic() - started:.0f} s")
        return 0
    build_module(roc_path, "shim/app/main.roc", MODULE)

    digest = sha256_file(MODULE)
    (MODULE.parent / (MODULE.name + ".sha256")).write_text(f"{digest}  {MODULE.name}\n", encoding="utf-8")
    log(f"built {MODULE.relative_to(ROOT)}: {MODULE.stat().st_size} bytes, sha256 {digest}, {time.monotonic() - started:.0f} s")
    return 0


if __name__ == "__main__":
    main_guard(main)
