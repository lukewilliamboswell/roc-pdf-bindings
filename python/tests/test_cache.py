"""wasmtime's compilation cache: on by default, off by option or by
environment variable. Each case runs in a new process, because the module is
compiled once per process."""

from __future__ import annotations

import json
import os
import subprocess
import sys
from pathlib import Path

import pytest
from helpers import CACHE_DIR, SKELETON_HASH, cache_config

import roc_pdf as pdf

# Compiles (as `init` says), renders the skeleton, and prints the seconds
# each took and the cache setting in effect.
PROBE = """
import hashlib, json, sys, time
import roc_pdf
from roc_pdf import _render
setting = json.loads(sys.argv[1])
started = time.perf_counter()
if setting is not None:
    roc_pdf.init(compilation_cache=setting)
else:
    roc_pdf.init()
compiled = time.perf_counter()
data = roc_pdf.render_json(open(sys.argv[2], "rb").read())
print(json.dumps({"compile": compiled - started, "sha256": hashlib.sha256(data).hexdigest(), "cache": _render._loaded.cache}))
"""


def probe(setting: object, environment: dict[str, str] | None = None) -> dict[str, object]:
    env = dict(os.environ, **(environment or {}))
    skeleton = Path(__file__).resolve().parents[2] / "corpus" / "skeleton" / "request.json"
    result = subprocess.run([sys.executable, "-c", PROBE, json.dumps(setting), str(skeleton)], env=env, capture_output=True, text=True)
    assert result.returncode == 0, result.stderr
    outcome: dict[str, object] = json.loads(result.stdout)
    assert outcome["sha256"] == SKELETON_HASH
    return outcome


def cached_files(directory: Path) -> list[Path]:
    return [path for path in directory.rglob("*") if path.is_file()] if directory.exists() else []


def test_cache_on_and_off(tmp_path: Path) -> None:
    directory = tmp_path / "cache"
    config = str(cache_config(directory, tmp_path / "cache.toml"))
    cold = probe(config)
    assert cached_files(directory), "a compile with the cache on writes the cache"
    warm = probe(config)
    off = probe(False)
    assert off["cache"] is False
    timings = {name: round(float(str(outcome["compile"])), 3) for name, outcome in [("cold", cold), ("warm", warm), ("off", off)]}
    sys.stderr.write(f"compile seconds: {timings}\n")
    assert timings["warm"] < timings["cold"] and timings["warm"] < timings["off"], timings


def test_environment_turns_the_cache_off() -> None:
    assert probe(None, {"ROC_PDF_COMPILATION_CACHE": "0"})["cache"] is False


def test_environment_setting(monkeypatch: pytest.MonkeyPatch) -> None:
    from roc_pdf import _render

    monkeypatch.delenv("ROC_PDF_COMPILATION_CACHE", raising=False)
    assert _render._cache_setting(None) is True, "the cache is on by default"
    monkeypatch.setenv("ROC_PDF_COMPILATION_CACHE", "1")
    assert _render._cache_setting(None) is True
    monkeypatch.setenv("ROC_PDF_COMPILATION_CACHE", "0")
    assert _render._cache_setting(None) is False


def test_environment_value_is_checked() -> None:
    result = subprocess.run([sys.executable, "-c", "import roc_pdf; roc_pdf.init()"], env=dict(os.environ, ROC_PDF_COMPILATION_CACHE="yes"), capture_output=True, text=True)
    assert result.returncode != 0 and "ROC_PDF_COMPILATION_CACHE is 'yes'; set it to 0 or 1" in result.stderr


def test_compiled_once_per_process() -> None:
    # conftest.py compiled the module with the tests' cache configuration.
    pdf.init()
    pdf.init(compilation_cache=CACHE_DIR.parent / "wasmtime-cache.toml")
    with pytest.raises(RuntimeError, match="already compiled"):
        pdf.init(compilation_cache=False)
