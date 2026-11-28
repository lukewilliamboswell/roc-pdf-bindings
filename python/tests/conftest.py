"""The tests exercise an installed wheel, never python/src:
`scripts/test.py --suite pypkg` builds the wheel, installs it into a scratch
directory and puts that on PYTHONPATH."""

from __future__ import annotations

from collections.abc import Iterator
from pathlib import Path

import pytest
from helpers import CACHE_DIR, ROOT, cache_config

import roc_pdf
from roc_pdf import _render


def pytest_sessionstart(session: pytest.Session) -> None:
    if Path(roc_pdf.__file__).resolve().is_relative_to(ROOT / "python" / "src"):
        raise pytest.UsageError("the tests run against an installed wheel, not python/src; use scripts/test.py --suite pypkg")
    CACHE_DIR.mkdir(parents=True, exist_ok=True)
    roc_pdf.init(compilation_cache=cache_config(CACHE_DIR, CACHE_DIR.parent / "wasmtime-cache.toml"))


@pytest.fixture
def fresh_instance() -> Iterator[None]:
    """Starts and ends the test with no instance on this thread."""
    _render._drop_instance()
    yield
    _render._drop_instance()
