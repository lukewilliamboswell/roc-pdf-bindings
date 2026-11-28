"""Every corpus document renders to native roc-pdf's bytes, from its JSON and
from the typed API, and every rejection and limit case raises the right
exception with the right diagnostic."""

from __future__ import annotations

import base64
import dataclasses
import json
from pathlib import Path
from typing import Any

import pytest
from helpers import CORPUS, corpus_entries, corpus_limits, corpus_resources, expected_hash, limit_request, load, request_bytes, sha256
from typed import build

import roc_pdf as pdf

ENTRIES = corpus_entries()
EXCEPTIONS: dict[str, type[pdf.PdfError]] = {
    "invalid_request": pdf.PdfDiagnosticsError,
    "invalid_resource": pdf.PdfDiagnosticsError,
    "invalid_document": pdf.PdfDiagnosticsError,
    "unsupported_feature": pdf.PdfDiagnosticsError,
    "limit_exceeded": pdf.PdfLimitError,
    "internal": pdf.PdfInternalError,
}


@pytest.mark.parametrize("entry", ENTRIES, ids=[entry.name for entry in ENTRIES])
def test_corpus_json(entry: Path) -> None:
    data = pdf.render_json((entry / "request.json").read_bytes(), resources=corpus_resources(entry), **corpus_limits(entry))
    assert sha256(data) == expected_hash(entry)


@pytest.mark.parametrize("entry", ENTRIES, ids=[entry.name for entry in ENTRIES])
def test_corpus_typed(entry: Path) -> None:
    """The typed API expresses the request, writes it back exactly, and
    `render` gives the same bytes."""
    original = json.loads((entry / "request.json").read_text(encoding="utf-8"))
    request = build(pdf.Request, original)
    assert request.to_json() == original
    options = {field.name: getattr(request.options, field.name) for field in dataclasses.fields(pdf.Options) if getattr(request.options, field.name) is not None}
    assert json.loads(pdf.request_json(request.document, **options)) == original
    assert sha256(pdf.render(request.document, resources=corpus_resources(entry), **options, **corpus_limits(entry))) == expected_hash(entry)


ACCEPTANCES = load("acceptances.json")


@pytest.mark.parametrize("case", ACCEPTANCES, ids=[case["name"] for case in ACCEPTANCES])
def test_acceptance(case: dict[str, Any]) -> None:
    assert sha256(pdf.render_json(case["request"])) == expected_hash(CORPUS / case.get("pdf", "skeleton"))


REJECTIONS = load("rejections.json")


@pytest.mark.parametrize("case", REJECTIONS, ids=[case["name"] for case in REJECTIONS])
def test_rejection(case: dict[str, Any]) -> None:
    resources = {name: base64.b64decode(encoded) for name, encoded in case.get("resources", {}).items()}
    with pytest.raises(pdf.PdfError) as raised:
        pdf.render_json(request_bytes(case), resources=resources)
    error = raised.value
    assert type(error) is EXCEPTIONS[case["error"]]
    assert error.error == case["error"] and error.trap is None
    first = error.diagnostics[0]
    assert first.feature == case["feature"]
    # A case without "path" asserts there is none; "offset" where given.
    assert first.path == case.get("path")
    if "offset" in case:
        assert first.offset == case["offset"]


LIMITS = load("limits.json")


@pytest.mark.parametrize("case", LIMITS, ids=[case["name"] for case in LIMITS])
def test_limit(case: dict[str, Any]) -> None:
    spec = case.get("resources", {"count": 0})
    # bytearray(n) is zeroed lazily, so a 1 GiB resource costs little until
    # it is copied into the module.
    resources: dict[str, pdf.Resource] = {f"r{number}": bytearray(spec["bytes_each"]) for number in range(spec["count"])}
    limits: pdf.Limits = case.get("limits", {})
    expected = case["expect"]
    request = limit_request(case["request"])
    if expected == "skeleton" or (isinstance(expected, dict) and "pdf" in expected):
        entry = CORPUS / (expected["pdf"] if isinstance(expected, dict) else "skeleton")
        assert sha256(pdf.render_json(request, resources=resources, **limits)) == expected_hash(entry)
        return
    with pytest.raises(pdf.PdfError) as raised:
        pdf.render_json(request, resources=resources, **limits)
    error = raised.value
    if expected == "trap":
        assert type(error) is pdf.PdfLimitError and error.trap == "memory_cap" and error.error == "limit_exceeded"
        assert error.diagnostics == ()
        return
    assert type(error) is EXCEPTIONS[expected["error"]]
    first = error.diagnostics[0]
    assert (error.error, first.feature) == (expected["error"], expected["feature"])
    if "path" in expected:
        assert first.path == expected["path"]


def test_every_corpus_entry_has_a_hash() -> None:
    assert ENTRIES and all((entry / "expected.sha256").exists() for entry in ENTRIES)
    assert CORPUS / "skeleton" in ENTRIES
