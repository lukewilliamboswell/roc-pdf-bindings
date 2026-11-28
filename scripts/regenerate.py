#!/usr/bin/env python3
"""Regenerate every generated file from its source.

    python3 scripts/regenerate.py          # rewrite the generated files
    python3 scripts/regenerate.py --check  # fail if any would change

Generated files, all committed:

- shim/host/roc_platform_abi.zig: the compiler's ZigGlue.roc over the
  shipping platform shim/platform/main.roc.
- every file glue/BindingsGlue.roc returns for the glue-only platform
  shim/platform/schema-root.roc (see GENERATED below).

Each glue run writes into a fresh temporary directory, so the result depends
only on the sources and the pinned tools.
"""

from __future__ import annotations

import argparse
import difflib
import sys
import tempfile
from pathlib import Path

from toolchain import ROOT, Failure, log, main_guard, roc, run, zig_glue

# Every file BindingsGlue.roc writes, relative to the repository root. A spec
# that returns a file not listed here, or omits one, fails the run.
BINDINGS_FILES = [
    "schema/roc-pdf.schema.json",
    "shim/app/WireDecode.roc",
    "npm/src/generated/types.ts",
    "python/src/roc_pdf/_generated.py",
    "docs/reference.md",
]

ZIG_GLUE_FILES = {"roc_platform_abi.zig": "shim/host/roc_platform_abi.zig"}

GENERATED = sorted(BINDINGS_FILES + list(ZIG_GLUE_FILES.values()))


def glue(roc_path: str, spec: Path, platform: str, out: Path) -> None:
    result = run([roc_path, "glue", str(spec), str(out), platform], capture=True)
    if "Glue spec returned" not in result.stdout:
        raise Failure(f"roc glue {spec.name} did not report its files")


def produced_files(out: Path) -> set[str]:
    return {path.relative_to(out).as_posix() for path in out.rglob("*") if path.is_file()}


def generate(out: Path) -> dict[str, bytes]:
    roc_path = roc()
    zig_out = out / "zig"
    zig_out.mkdir()
    glue(roc_path, zig_glue(), "shim/platform/main.roc", zig_out)
    if produced_files(zig_out) != set(ZIG_GLUE_FILES):
        raise Failure(f"ZigGlue wrote {sorted(produced_files(zig_out))}, expected {sorted(ZIG_GLUE_FILES)}")

    bindings_out = out / "bindings"
    # `roc glue` does not create directories, so make each file's parent.
    for relative in BINDINGS_FILES:
        (bindings_out / relative).parent.mkdir(parents=True, exist_ok=True)
    glue(roc_path, ROOT / "glue" / "BindingsGlue.roc", "shim/platform/schema-root.roc", bindings_out)
    if produced_files(bindings_out) != set(BINDINGS_FILES):
        raise Failure(f"BindingsGlue wrote {sorted(produced_files(bindings_out))}, expected {sorted(BINDINGS_FILES)}")

    files = {target: (zig_out / name).read_bytes() for name, target in ZIG_GLUE_FILES.items()}
    files.update({relative: (bindings_out / relative).read_bytes() for relative in BINDINGS_FILES})
    return files


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--check", action="store_true", help="fail if a generated file is stale instead of rewriting it")
    args = parser.parse_args(argv)

    with tempfile.TemporaryDirectory(prefix="roc-pdf-regenerate-") as temp:
        files = generate(Path(temp))

    stale = []
    for relative, content in sorted(files.items()):
        target = ROOT / relative
        current = target.read_bytes() if target.exists() else None
        if current == content:
            continue
        stale.append(relative)
        if args.check:
            before = (current or b"").decode("utf-8", "replace").splitlines(keepends=True)
            after = content.decode("utf-8", "replace").splitlines(keepends=True)
            sys.stderr.writelines(difflib.unified_diff(before, after, f"a/{relative}", f"b/{relative}"))
        else:
            target.parent.mkdir(parents=True, exist_ok=True)
            target.write_bytes(content)
            log(f"wrote {relative}")

    if args.check and stale:
        raise Failure(f"generated files are stale: {', '.join(stale)}; run scripts/regenerate.py")
    log("generated files are up to date" if not stale else f"regenerated {len(stale)} file(s)")
    return 0


if __name__ == "__main__":
    main_guard(main)
