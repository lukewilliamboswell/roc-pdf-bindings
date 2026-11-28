"""The exceptions a render raises. Each carries the response's `error` kind,
its diagnostics and whether they were truncated; a trap carries its kind
instead of diagnostics."""

from __future__ import annotations

from collections.abc import Sequence

from ._generated import Diagnostic, ErrorKind


class PdfError(Exception):
    """A render did not produce a PDF.

    `error` is the response's error kind, `diagnostics` its findings (empty
    for a trap), `truncated` whether the module kept only the first of
    them, and `trap` the module's trap kind (`rp_last_trap`) when the render
    trapped, else None.
    """

    error: ErrorKind
    diagnostics: tuple[Diagnostic, ...]
    truncated: bool
    trap: str | None

    def __init__(
        self,
        message: str,
        *,
        error: ErrorKind,
        diagnostics: Sequence[Diagnostic] = (),
        truncated: bool = False,
        trap: str | None = None,
    ) -> None:
        super().__init__(message)
        self.error = error
        self.diagnostics = tuple(diagnostics)
        self.truncated = truncated
        self.trap = trap


class PdfDiagnosticsError(PdfError):
    """The request or the document is wrong: `error` is `invalid_request`,
    `invalid_resource`, `invalid_document` or `unsupported_feature`, and
    each diagnostic says what and, where it is known, the JSON Pointer
    `path` into the request."""


class PdfLimitError(PdfError):
    """A limit was exceeded (`error` is `limit_exceeded`): one of the six
    render limits or one of roc-pdf's budgets, named by the diagnostic's
    `feature`; or the render's live memory passed `max_memory_bytes`
    (`trap` is `memory_cap`) or the module's memory could not grow (`trap`
    is `out_of_memory`)."""


class PdfInternalError(PdfError):
    """A defect in roc-pdf or the bindings, not a problem with the request:
    an `internal` response, or any trap other than the two memory traps."""
