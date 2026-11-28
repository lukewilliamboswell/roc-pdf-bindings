#!/usr/bin/env python3
"""Download the pinned Zig for this machine, verify its SHA-256, and unpack
it under build/zig. Prints the directory that holds the `zig` binary.

    python3 scripts/install_zig.py            # prints the directory
    python3 scripts/install_zig.py >> "$GITHUB_PATH"

Used by CI; locally any Zig of the pinned version on PATH (or `$ZIG`) works.
"""

from __future__ import annotations

import platform
import tarfile
from pathlib import Path

from toolchain import PINS, ROOT, Failure, main_guard, pinned_download

SYSTEMS = {("Linux", "x86_64"): "x86_64-linux", ("Darwin", "arm64"): "aarch64-macos"}


def main(argv: list[str]) -> int:
    system = SYSTEMS.get((platform.system(), platform.machine()))
    downloads = PINS["zig"]["downloads"]
    if system is None or system not in downloads:
        raise Failure(f"no pinned Zig download for {platform.system()} {platform.machine()}")
    pin = downloads[system]
    archive = pinned_download(pin["url"], pin["sha256"], Path(pin["url"]).name)
    target = ROOT / "build" / "zig"
    directory = target / Path(pin["url"]).name.removesuffix(".tar.xz")
    if not (directory / "zig").exists():
        target.mkdir(parents=True, exist_ok=True)
        with tarfile.open(archive) as tar:
            tar.extractall(target, filter="tar")
    if not (directory / "zig").exists():
        raise Failure(f"{archive.name} did not contain {directory.name}/zig")
    print(directory)
    return 0


if __name__ == "__main__":
    main_guard(main)
