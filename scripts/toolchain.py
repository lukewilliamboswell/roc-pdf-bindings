"""Shared helpers for scripts/build.py, regenerate.py and test.py: the pins,
the pinned tools, and pinned downloads.

The Roc compiler is `$ROC` or `roc` on PATH, and Zig is `$ZIG` or `zig` on
PATH. Each is refused unless it reports the version in pins.json.
"""

from __future__ import annotations

import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
PINS = json.loads((ROOT / "pins.json").read_text(encoding="utf-8"))
CACHE = ROOT / "build" / "cache"

# Files that pin a package URL, which must agree with pins.json.
URL_PINS = {
    "roc_pdf": [
        "shim/app/main.roc",
        "native/main.roc",
        *sorted(
            path.relative_to(ROOT).as_posix()
            for path in (ROOT / "native" / "examples").glob("*/package.roc")
        ),
    ],
    "roc_parser": ["shim/app/main.roc"],
    "basic_cli": ["native/main.roc"],
}

# Package bundles whose SHA-256 pins.json records and scripts/build.py checks.
BUNDLE_PINS = ["roc_pdf", "roc_parser"]


class Failure(Exception):
    """A check or step failed; the message says which and why."""


def log(message: str) -> None:
    print(f"==> {message}", file=sys.stderr, flush=True)


def run(args: list[str], *, cwd: Path = ROOT, capture: bool = False) -> subprocess.CompletedProcess[str]:
    """Run a command, echoing it. With `capture`, output is returned as text
    (stdout and stderr together) and also printed."""
    log(" ".join(str(a) for a in args))
    if not capture:
        result = subprocess.run(args, cwd=cwd, text=True)
        if result.returncode != 0:
            raise Failure(f"{Path(args[0]).name} exited with {result.returncode}")
        return result
    result = subprocess.run(args, cwd=cwd, text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    sys.stderr.write(result.stdout)
    if result.returncode != 0:
        raise Failure(f"{Path(args[0]).name} exited with {result.returncode}")
    return result


def tool(env_var: str, default: str) -> str:
    path = os.environ.get(env_var) or shutil.which(default)
    if not path:
        raise Failure(f"{default} not found: put it on PATH or set {env_var}")
    return path


def roc() -> str:
    path = tool("ROC", "roc")
    version = subprocess.run([path, "version"], text=True, capture_output=True).stdout.strip()
    expected = PINS["roc"]["nightly"]
    if not version.endswith(expected):
        raise Failure(f"{path} reports '{version}'; pins.json requires Roc {expected}")
    return path


def zig() -> str:
    path = tool("ZIG", "zig")
    version = subprocess.run([path, "version"], text=True, capture_output=True).stdout.strip()
    expected = PINS["zig"]["version"]
    if version != expected:
        raise Failure(f"{path} reports '{version}'; pins.json requires Zig {expected}")
    return path


def sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        for block in iter(lambda: handle.read(1 << 20), b""):
            digest.update(block)
    return digest.hexdigest()


def pinned_download(url: str, sha256: str, name: str) -> Path:
    """Download `url` once into build/cache and verify its SHA-256."""
    CACHE.mkdir(parents=True, exist_ok=True)
    target = CACHE / name
    if not target.exists():
        log(f"download {url}")
        partial = target.with_suffix(target.suffix + ".part")
        with urllib.request.urlopen(url) as response, partial.open("wb") as out:
            shutil.copyfileobj(response, out)
        partial.replace(target)
    actual = sha256_file(target)
    if actual != sha256:
        target.unlink()
        raise Failure(f"{url} has SHA-256 {actual}; pins.json requires {sha256}")
    return target


def zig_glue() -> Path:
    """The compiler's own ZigGlue.roc at the pinned commit."""
    pin = PINS["roc"]["zig_glue"]
    return pinned_download(pin["url"], pin["sha256"], f"ZigGlue-{PINS['roc']['commit'][:12]}.roc")


def check_url_pins() -> None:
    """Every app header names exactly the package URLs in pins.json."""
    for key, files in URL_PINS.items():
        url = PINS[key]["url"]
        for relative in files:
            text = (ROOT / relative).read_text(encoding="utf-8")
            if f'"{url}"' not in text:
                raise Failure(f"{relative} does not use the pinned {key} URL {url}")


def check_bundles() -> None:
    """Each pinned package bundle (roc-pdf, roc-parser) still has its pinned
    SHA-256."""
    for key in BUNDLE_PINS:
        pin = PINS[key]
        pinned_download(pin["url"], pin["sha256"], f"{key.replace('_', '-')}-{pin['version']}.tar.zst")


ROC_SUMMARY = re.compile(r"(\d+) errors? and (\d+) warnings?")


def check_roc_clean(output: str, what: str) -> None:
    """`roc build` and `roc check` can report problems and still succeed;
    any error or warning fails the step."""
    match = ROC_SUMMARY.search(output)
    if match is None:
        if "No errors found" in output:
            return
        raise Failure(f"{what}: could not find Roc's problem summary in its output")
    errors, warnings = int(match.group(1)), int(match.group(2))
    if errors or warnings:
        raise Failure(f"{what}: Roc reported {errors} errors and {warnings} warnings")


def main_guard(main) -> None:
    try:
        sys.exit(main(sys.argv[1:]))
    except Failure as failure:
        print(f"error: {failure}", file=sys.stderr)
        sys.exit(1)
