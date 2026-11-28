"""roc-pdf: accessible, archival PDF 2.0 documents from Python.

Experimental. Build a document from the generated types and constructors,
then render it:

    import roc_pdf as pdf

    doc = pdf.Document(language="en", title="Hello", contents=[pdf.title("Hello")])
    data = pdf.render(doc, profile="accessible_archive")

The document types, constructors and their JSON are generated from the wire
types of the WebAssembly module; `render`, `render_json`, the exceptions and
the module lifecycle are in this package's own modules.
"""

from . import _generated
from ._errors import PdfDiagnosticsError, PdfError, PdfInternalError, PdfLimitError
from ._generated import *  # noqa: F403
from ._render import (
    ABI_VERSION,
    INSTANCE_MEMORY_THRESHOLD,
    SCHEMA_VERSION,
    Limits,
    RenderOptions,
    Resource,
    Versions,
    init,
    render,
    render_json,
    request_json,
    versions,
)

__all__ = [
    "ABI_VERSION",
    "INSTANCE_MEMORY_THRESHOLD",
    "SCHEMA_VERSION",
    "Limits",
    "PdfDiagnosticsError",
    "PdfError",
    "PdfInternalError",
    "PdfLimitError",
    "RenderOptions",
    "Resource",
    "Versions",
    "init",
    "render",
    "render_json",
    "request_json",
    "versions",
]
__all__ += _generated.__all__
