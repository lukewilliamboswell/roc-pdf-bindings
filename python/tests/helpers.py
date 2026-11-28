"""Paths and corpus helpers shared by the tests."""

from __future__ import annotations

import base64
import hashlib
import json
import os
from pathlib import Path
from typing import Any

ROOT = Path(__file__).resolve().parents[2]
CORPUS = ROOT / "corpus"
MODULE = Path(os.environ.get("ROC_PDF_TEST_MODULE", ROOT / "dist" / "roc_pdf.wasm"))
# wasmtime's compilation cache for the tests, kept out of the user's own.
CACHE_DIR = ROOT / "build" / "python" / "wasmtime-cache"


def cache_config(directory: Path, at: Path) -> Path:
    """A wasmtime cache configuration file at `at` caching into `directory`."""
    at.write_text(f"[cache]\ndirectory = '{directory.as_posix()}'\n", encoding="utf-8")
    return at


def sha256(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def corpus_entries() -> list[Path]:
    return sorted(path.parent for path in CORPUS.glob("*/request.json"))


def expected_hash(entry: Path) -> str:
    return (entry / "expected.sha256").read_text(encoding="utf-8").split()[0]


def corpus_resources(entry: Path) -> dict[str, bytes]:
    directory = entry / "resources"
    return {path.name: path.read_bytes() for path in sorted(directory.iterdir())} if directory.is_dir() else {}


def load(name: str) -> Any:
    return json.loads((CORPUS / name).read_text(encoding="utf-8"))


def request_bytes(case: dict[str, Any]) -> bytes:
    if "request_base64" in case:
        return base64.b64decode(case["request_base64"])
    text: str = case["request"]
    return text.encode("utf-8")


def limit_request(spec: dict[str, Any]) -> bytes:
    """The request of a corpus/limits.json case, as scripts/test.py builds it."""
    if spec["base"] == "skeleton":
        return (CORPUS / "skeleton" / "request.json").read_bytes() + b" " * spec.get("trailing_spaces", 0)
    title = spec["title"]
    if "nested_arrays" in title:
        value = "[" * title["nested_arrays"] + "]" * title["nested_arrays"]
    else:
        value = "[" + ",".join(["0"] * title["zeros"]) + "]"
    return ('{"schema":1,"options":{},"document":{"language":"en","title":' + value + ',"contents":[]}}').encode()


SKELETON = (CORPUS / "skeleton" / "request.json").read_bytes()
SKELETON_HASH = expected_hash(CORPUS / "skeleton")
