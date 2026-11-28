#!/usr/bin/env python3
"""Build the roc-pdf wheel around an already built module.

    python python/build_wheel.py [--module dist/roc_pdf.wasm] [--out build/python/dist]

Stages python/ into build/python/stage with the module, its build record
(`_build_info.json`: the package, roc-pdf and Roc versions and the module's
SHA-256) and the licences (LICENSE and licenses/, as the npm package
ships them), then builds a `py3-none-any` wheel with the pinned `build` and
`hatchling` from this interpreter (no build isolation, so nothing is
fetched). The module is never rebuilt here.

`check_wheel` verifies the result: exactly the intended files, the
`py3-none-any` tag, `wasmtime` in the pinned range as the only dependency,
and the bundled module byte-identical to `--module`. Prints the wheel's path
last.
"""

from __future__ import annotations

import argparse
import json
import re
import shutil
import subprocess
import sys
import tomllib
import zipfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "scripts"))

from toolchain import PINS, Failure, log, main_guard, sha256_file  # noqa: E402

PYTHON = ROOT / "python"
PACKAGE = PYTHON / "src" / "roc_pdf"
# Files of the package that are not Python source: staged here, or shipped as is.
STAGED = ["roc_pdf.wasm", "_build_info.json"]
SHIPPED = ["py.typed"]


def licences() -> list[str]:
    """This repository's LICENSE and licenses/ (roc-pdf's licence and those of
    the fonts and ICC profile compiled into the module), as the npm package
    ships them."""
    return ["LICENSE"] + sorted(f"licenses/{path.name}" for path in (ROOT / "licenses").iterdir() if path.is_file())


def project() -> dict:
    return tomllib.loads((PYTHON / "pyproject.toml").read_text(encoding="utf-8"))["project"]


def check_project(meta: dict) -> None:
    """pyproject.toml agrees with pins.json, where wasmtime in the pinned
    range is the only runtime dependency, and with npm/package.json, whose
    version the two packages share."""
    wanted = [f"wasmtime{PINS['wasmtime']}"]
    if meta["dependencies"] != wanted:
        raise Failure(f"python/pyproject.toml dependencies are {meta['dependencies']}; pins.json requires {wanted}")
    npm_version = json.loads((ROOT / "npm" / "package.json").read_text(encoding="utf-8"))["version"]
    if meta["version"] != npm_version:
        raise Failure(f"python/pyproject.toml has version {meta['version']}, but npm/package.json has {npm_version}; the two packages share one version")


def source_files() -> list[str]:
    return sorted(path.name for path in PACKAGE.glob("*.py")) + SHIPPED


def stage(module: Path, out: Path) -> Path:
    meta = project()
    check_project(meta)
    staging = out.parent / "stage"
    if staging.exists():
        shutil.rmtree(staging)
    package = staging / "src" / "roc_pdf"
    package.mkdir(parents=True)
    for name in ["pyproject.toml", "README.md"]:
        shutil.copy2(PYTHON / name, staging / name)
    for name in source_files():
        shutil.copy2(PACKAGE / name, package / name)
    shutil.copy2(module, package / "roc_pdf.wasm")
    info = {
        "package": meta["version"],
        "roc_pdf": PINS["roc_pdf"]["version"],
        "roc": PINS["roc"]["nightly"],
        "module_sha256": sha256_file(module),
    }
    (package / "_build_info.json").write_text(json.dumps(info, indent=2) + "\n", encoding="utf-8")
    shutil.copy2(ROOT / "LICENSE", staging / "LICENSE")
    shutil.copytree(ROOT / "licenses", staging / "licenses")
    return staging


def check_wheel(wheel: Path, module: Path) -> list[str]:
    """Fails unless `wheel` holds exactly the intended files; returns them."""
    meta = project()
    dist_info = f"roc_pdf-{meta['version']}.dist-info"
    expected = sorted(
        [f"roc_pdf/{name}" for name in source_files() + STAGED]
        + [f"{dist_info}/{name}" for name in ["METADATA", "WHEEL", "RECORD"]]
        + [f"{dist_info}/licenses/{name}" for name in licences()]
    )
    if not wheel.name.endswith("-py3-none-any.whl"):
        raise Failure(f"{wheel.name} is not tagged py3-none-any")
    with zipfile.ZipFile(wheel) as archive:
        names = sorted(archive.namelist())
        if names != expected:
            raise Failure(f"{wheel.name} holds {sorted(set(names) - set(expected))} unexpectedly and lacks {sorted(set(expected) - set(names))}")
        metadata = archive.read(f"{dist_info}/METADATA").decode("utf-8")
        requires = re.findall(r"^Requires-Dist: (.*)$", metadata, re.MULTILINE)
        if len(requires) != 1 or not requires[0].replace(" ", "").startswith("wasmtime"):
            raise Failure(f"{wheel.name} requires {requires}; wasmtime must be its only dependency")
        if "Tag: py3-none-any" not in archive.read(f"{dist_info}/WHEEL").decode("utf-8"):
            raise Failure(f"{wheel.name}: WHEEL does not declare py3-none-any")
        info = json.loads(archive.read("roc_pdf/_build_info.json"))
        if archive.read("roc_pdf/roc_pdf.wasm") != module.read_bytes() or info["module_sha256"] != sha256_file(module):
            raise Failure(f"{wheel.name}: the bundled module is not {module}")
    return names


def build(module: Path, out: Path) -> Path:
    if not module.exists():
        raise Failure(f"{module} does not exist; run scripts/build.py first, or download the CI artifact")
    staging = stage(module, out)
    if out.exists():
        shutil.rmtree(out)
    out.mkdir(parents=True)
    log(f"build the wheel from {staging}")
    result = subprocess.run([sys.executable, "-m", "build", "--wheel", "--no-isolation", "--outdir", str(out), str(staging)], text=True, capture_output=True)
    if result.returncode != 0:
        sys.stderr.write(result.stdout + result.stderr)
        raise Failure("python -m build failed")
    shutil.rmtree(staging)
    wheels = list(out.glob("*.whl"))
    if len(wheels) != 1:
        raise Failure(f"python -m build wrote {wheels}")
    names = check_wheel(wheels[0], module)
    log(f"{wheels[0].name}: {wheels[0].stat().st_size} bytes, {len(names)} files: {', '.join(names)}")
    return wheels[0]


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--module", type=Path, default=ROOT / "dist" / "roc_pdf.wasm")
    parser.add_argument("--out", type=Path, default=ROOT / "build" / "python" / "dist")
    args = parser.parse_args(argv)
    print(build(args.module.resolve(), args.out.resolve()))
    return 0


if __name__ == "__main__":
    main_guard(main)
