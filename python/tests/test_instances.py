"""The module lifecycle: one compiled module, one instance per thread, reused
across renders, and replaced after a trap or a render that grew its memory
past the threshold."""

from __future__ import annotations

import threading
from collections.abc import Callable

import pytest
from helpers import SKELETON, SKELETON_HASH, sha256

import roc_pdf as pdf
from roc_pdf import _render

pytestmark = pytest.mark.usefixtures("fresh_instance")


def current() -> object:
    return getattr(_render._local, "instance", None)


def test_reuse() -> None:
    pdf.render_json(SKELETON)
    instance = current()
    assert instance is not None
    for _ in range(20):
        assert sha256(pdf.render_json(SKELETON)) == SKELETON_HASH
        assert current() is instance
    with pytest.raises(pdf.PdfDiagnosticsError):
        pdf.render_json('{"schema":1,"options":{},"document":{"language":"en","title":"t","contents":[],"extra":1}}')
    assert current() is instance, "a diagnostics response keeps the instance"


def test_memory_cap_trap_replaces_the_instance() -> None:
    pdf.render_json(SKELETON)
    before = current()
    with pytest.raises(pdf.PdfLimitError) as raised:
        pdf.render_json(SKELETON, max_memory_bytes=262144)
    assert raised.value.trap == "memory_cap" and "max_memory_bytes (262144)" in str(raised.value)
    assert current() is None, "a trapped instance is dropped"
    assert sha256(pdf.render_json(SKELETON)) == SKELETON_HASH
    assert current() is not None and current() is not before


def test_other_traps_are_internal_errors(monkeypatch: pytest.MonkeyPatch) -> None:
    """A protocol trap cannot be reached through the API, which validates
    every limit, so this test bypasses that validation: max_json_depth 257
    makes the module trap with kind `protocol`."""
    pdf.render_json(SKELETON)

    def unchecked(limits: object, caller: str) -> tuple[int, ...]:
        return (0, 257, 0, 0, 0, 0)

    monkeypatch.setattr(_render, "_limit_args", unchecked)
    with pytest.raises(pdf.PdfInternalError) as raised:
        pdf.render_json(SKELETON)
    assert raised.value.trap == "protocol" and raised.value.error == "internal"
    assert current() is None
    monkeypatch.undo()
    assert sha256(pdf.render_json(SKELETON)) == SKELETON_HASH


def test_memory_threshold_replaces_the_instance() -> None:
    """A render whose linear memory ends above the threshold leaves no
    instance behind; one that stays below keeps it."""
    pdf.render_json(SKELETON)
    assert current() is not None
    big = bytearray(_render.INSTANCE_MEMORY_THRESHOLD + 1)
    with pytest.raises(pdf.PdfDiagnosticsError) as raised:
        pdf.render_json(SKELETON, resources={"big": big})
    assert raised.value.diagnostics[0].feature == "wire.unreferenced_resource"
    assert current() is None
    assert sha256(pdf.render_json(SKELETON)) == SKELETON_HASH


def test_an_exception_mid_call_drops_the_instance(monkeypatch: pytest.MonkeyPatch) -> None:
    """An interrupted call may leave buffers in the instance, so the next
    render gets a new one."""
    pdf.render_json(SKELETON)

    def interrupted(self: object, data: object) -> int:
        raise KeyboardInterrupt

    monkeypatch.setattr(_render._Instance, "put", interrupted)
    with pytest.raises(KeyboardInterrupt):
        pdf.render_json(SKELETON)
    assert current() is None
    monkeypatch.undo()
    assert sha256(pdf.render_json(SKELETON)) == SKELETON_HASH


def test_threads_render_at_once() -> None:
    """Several threads render concurrently, each on its own instance, and
    every result is exact."""
    results: dict[int, list[str]] = {}
    # The instances themselves, kept alive so their ids stay distinct.
    instances: dict[int, object] = {}
    errors: list[BaseException] = []
    start = threading.Barrier(4)

    def work(index: int) -> Callable[[], None]:
        def run() -> None:
            try:
                start.wait()
                results[index] = [sha256(pdf.render_json(SKELETON)) for _ in range(10)]
                instances[index] = current()
            except BaseException as error:  # reported below
                errors.append(error)

        return run

    threads = [threading.Thread(target=work(index)) for index in range(4)]
    for thread in threads:
        thread.start()
    for thread in threads:
        thread.join()
    assert not errors
    assert all(hashes == [SKELETON_HASH] * 10 for hashes in results.values()) and len(results) == 4
    assert len({id(instance) for instance in instances.values()}) == 4, "each thread has its own instance"
