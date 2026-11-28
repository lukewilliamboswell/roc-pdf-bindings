# roc-pdf for Python

**Experimental.** The API follows roc-pdf's `0.x` facade and may change in
any release.

Accessible, archival PDF 2.0 documents from Python. The package runs
[roc-pdf](https://github.com/lukewilliamboswell/roc-pdf), a pure Roc PDF
generator, compiled to one WebAssembly module, and produces the same bytes
native roc-pdf produces for the same document. Its only dependency is
[wasmtime](https://pypi.org/project/wasmtime/).

## Install

The package is not on PyPI yet. Install the wheel built by CI (the
`roc_pdf-wheel` artifact):

```sh
pip install roc_pdf-0.1.0.dev0-py3-none-any.whl
```

It needs CPython 3.11 or later on a platform wasmtime publishes wheels for.

## A first document

A document is a tree of frozen dataclasses. The constructor functions
(`pdf.title`, `pdf.paragraph`, `pdf.table`, ...) are named after the
facade's own constructors, and a string is accepted wherever a list of
inline content is expected.

```python
import roc_pdf as pdf

doc = pdf.Document(
    language="en-AU",
    title="Tax invoice HF-2026-0417",
    contents=[
        pdf.title("Tax invoice HF-2026-0417"),
        pdf.rich_paragraph([pdf.strong("Harbour & Finch Pty Ltd"), pdf.text(" · ABN 00 123 456 789")]),
        pdf.heading(level=1, text="Items"),
        pdf.table(
            caption=pdf.CaptionCaption("Items supplied under purchase order PO 88213"),
            columns=[
                pdf.Column(width=pdf.ShareColumnWidth(1), align="start"),
                pdf.Column(width="content", align="end"),
            ],
            header_rows=[pdf.Row(cells=[pdf.header(scope="column", inlines="Item"), pdf.header(scope="column", inlines="Amount (AUD)")])],
            body_rows=[pdf.Row(cells=[pdf.header(scope="row", inlines="Standing desk frame"), pdf.data(inlines="2,756.00")])],
        ),
    ],
)

data: bytes = pdf.render(doc, profile="accessible_archive")
with open("invoice.pdf", "wb") as out:
    out.write(data)
```

`render(document, *, resources=None, **options)` takes the facade's options
(`profile`, `page_size`, `theme`, `fonts`, the budgets) and the render
limits as keyword arguments. `resources` maps each name the document uses for
font, image or attachment bytes to those bytes. `render_json(json, *,
resources=None, **limits)` renders a request you serialised yourself, and
`request_json(document, **options)` shows the JSON `render` sends.

Values are checked before anything is rendered: a wrong type is a
`TypeError` and an integer out of its wire range a `ValueError`, each naming
the field, such as `document.contents[2].level`. An optional field defaults
to `None` and is left out of the request.

## Errors

When the module rejects a request, `render` raises a subclass of
`PdfError`:

- `PdfDiagnosticsError`: the request or the document is wrong.
- `PdfLimitError`: a render limit or a roc-pdf budget was exceeded, or the
  render ran out of memory.
- `PdfInternalError`: a defect in roc-pdf or this package.

Each has `.error` (the error kind), `.diagnostics` (dataclasses with
`code`, `feature`, `message`, `path` and the rest) and `.truncated`. A
diagnostic's `path` is a JSON Pointer into the request.

```python
import roc_pdf as pdf

doc = pdf.Document(language="en", title="Empty", contents=[pdf.rich_paragraph([pdf.text("Total: "), pdf.strong([])])])
try:
    pdf.render(doc)
except pdf.PdfDiagnosticsError as error:
    for diagnostic in error.diagnostics:
        print(diagnostic.feature, diagnostic.path, diagnostic.message)
```

## Limits

Every render runs under six limits with finite defaults: the request's
size, nesting depth and items, the resources' count and bytes, and the live
memory of the render. Lower them for untrusted input or raise them for a
large document; `max_json_depth` is at most 256. roc-pdf's own budgets, such
as `max_pages`, are options too.

```python
import roc_pdf as pdf

doc = pdf.Document(language="en", title="Limits", contents=[pdf.paragraph("A small, trusted document.")])
try:
    data = pdf.render(doc, max_json_bytes=64 * 1024, max_memory_bytes=256 * 1024 * 1024, max_pages=10)
except pdf.PdfLimitError as error:
    print("too large:", error)
```

## Threads and processes

The first render in a process compiles the module. wasmtime's on-disk
compilation cache is on by default, so this takes seconds once per machine
and a fraction of a second afterwards; `pdf.init(compilation_cache=False)`
or `ROC_PDF_COMPILATION_CACHE=0` turns it off.

Each thread keeps its own instance of the module, and renders release the
GIL, so a thread pool renders in parallel:

```python
from concurrent.futures import ThreadPoolExecutor

import roc_pdf as pdf


def invoice(number: int) -> bytes:
    doc = pdf.Document(language="en", title=f"Invoice {number}", contents=[pdf.title(f"Invoice {number}")])
    return pdf.render(doc)


with ThreadPoolExecutor(max_workers=4) as pool:
    pdfs = list(pool.map(invoice, range(8)))
```

An instance holds about 20 MB of memory, and up to 128 MiB after a large
render before it is replaced. Processes work too; each compiles the module
once, from the cache.
