#!/usr/bin/env python3
"""Build dist/roc_pdf.wasm from a clean checkout.

    python3 scripts/build.py

Steps:

1. Check the pins: the Roc and Zig versions, the package URLs in the app
   headers, and the SHA-256 of the roc-pdf bundle.
2. Check that every generated file matches its source (regenerate.py --check).
3. Compile shim/host/host.zig with Zig to the relocatable wasm32 object
   shim/platform/targets/wasm32/host.wasm.
4. Build shim/app/main.roc with `roc build --target=wasm32 --opt=speed`.
5. Write dist/roc_pdf.wasm.sha256.

The build takes about two minutes, nearly all of it in step 4.
"""

from __future__ import annotations

import argparse
import time

import regenerate
from toolchain import ROOT, Failure, check_roc_clean, check_roc_pdf_bundle, check_url_pins, log, main_guard, roc, run, sha256_file, zig

HOST_OBJECT = ROOT / "shim" / "platform" / "targets" / "wasm32" / "host.wasm"
MODULE = ROOT / "dist" / "roc_pdf.wasm"

# The compiler's default, passed explicitly so a change of default cannot
# change the module silently.
WASM_STACK_SIZE = 8 * 1024 * 1024


def build_host(zig_path: str) -> None:
    HOST_OBJECT.parent.mkdir(parents=True, exist_ok=True)
    run(
        [
            zig_path,
            "build-obj",
            "-target",
            "wasm32-freestanding",
            "-O",
            "ReleaseFast",
            "-fPIC",
            "-ffunction-sections",
            "-fdata-sections",
            "-fcompiler-rt",
            f"-femit-bin={HOST_OBJECT}",
            "host.zig",
        ],
        cwd=ROOT / "shim" / "host",
    )


def build_module(roc_path: str) -> None:
    MODULE.parent.mkdir(parents=True, exist_ok=True)
    result = run(
        [
            roc_path,
            "build",
            "--target=wasm32",
            "--opt=speed",
            f"--wasm-stack-size={WASM_STACK_SIZE}",
            f"--output={MODULE}",
            "shim/app/main.roc",
        ],
        capture=True,
    )
    check_roc_clean(result.stdout, "roc build")
    if not MODULE.exists():
        raise Failure(f"roc build did not write {MODULE}")


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.parse_args(argv)

    started = time.monotonic()
    roc_path = roc()
    zig_path = zig()
    check_url_pins()
    check_roc_pdf_bundle()
    regenerate.main(["--check"])
    build_host(zig_path)
    build_module(roc_path)

    digest = sha256_file(MODULE)
    (MODULE.parent / (MODULE.name + ".sha256")).write_text(f"{digest}  {MODULE.name}\n", encoding="utf-8")
    log(f"built {MODULE.relative_to(ROOT)}: {MODULE.stat().st_size} bytes, sha256 {digest}, {time.monotonic() - started:.0f} s")
    return 0


if __name__ == "__main__":
    main_guard(main)
