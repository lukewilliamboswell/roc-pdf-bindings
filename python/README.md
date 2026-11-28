# roc-pdf for Python

Accessible, archival PDF 2.0 documents from Python. The package runs
[roc-pdf](https://github.com/lukewilliamboswell/roc-pdf), a pure Roc PDF
generator, compiled to one WebAssembly module, and produces the same bytes
native roc-pdf produces for the same document. Its only dependency is
[wasmtime](https://pypi.org/project/wasmtime/).

**Experimental.** The package is on `0.x`, as roc-pdf's facade is. The API
and the document format follow roc-pdf and may change in any minor release.

This guide covers, in order: [installing](#install), [a first
document](#a-first-document), [rich text](#rich-text), [tables](#tables),
[images, fonts and other resources](#images-fonts-and-other-resources),
[page templates and furniture](#page-templates-and-furniture), [profiles
and options](#profiles-and-options), [errors](#errors), [limits](#limits),
[the raw JSON](#rendering-json), [threads and
processes](#threads-and-processes), and [known
limitations](#known-limitations). Every type and field is listed in the
[wire type reference](https://github.com/lukewilliamboswell/roc-pdf-bindings/blob/main/docs/reference.md).

## Install

The package is not on PyPI yet. Install the wheel a release or CI run
builds (the `roc_pdf-wheel` artifact); pip fetches wasmtime from PyPI:

```sh
pip install ./roc_pdf-0.1.0-py3-none-any.whl
```

Once it is published, `pip install roc-pdf` will install the same package.
It needs CPython 3.11 or later on a platform wasmtime publishes wheels for,
and the wheel is about 7.2 MB.

## A first document

A document is a tree of frozen dataclasses: a language, a title and a list
of blocks. The constructor functions (`pdf.title`, `pdf.paragraph`,
`pdf.heading`, `pdf.table` and the rest) are named after roc-pdf's own
constructors. Save this as `first.py` and run `python first.py`:

```python
import roc_pdf as pdf

doc = pdf.Document(
    language="en-AU",
    title="Hello from roc-pdf",
    contents=[
        pdf.title("Hello from roc-pdf"),
        pdf.heading(level=1, text="Introduction"),
        pdf.paragraph("This PDF was rendered by roc-pdf, compiled to WebAssembly."),
    ],
)

data: bytes = pdf.render(doc, profile="accessible_archive")
with open("first.pdf", "wb") as out:
    out.write(data)
```

`render(document, *, resources=None, **options)` compiles the module on
first use and returns the PDF bytes. The `accessible_archive` profile, also
the default, makes a tagged PDF/A-4 and PDF/UA-2 document; the
[profiles](#profiles-and-options) section lists the others.

The first render in a process compiles the module, which takes a few
seconds once per machine; wasmtime caches the result on disk, so later
processes start in a fraction of a second.

## Rich text

A `paragraph` holds plain text. A `rich_paragraph` holds inline content:
`text`, `strong`, `emphasis`, `code`, `quote`, `inline_link`, `line_break`
and the rest. Wherever inline content is expected, a string stands for a
`text` inline, alone or in the list.

```python
import roc_pdf as pdf

doc = pdf.Document(
    language="en",
    title="Release notes",
    contents=[
        pdf.title("Release notes"),
        pdf.rich_paragraph([pdf.strong("Faster exports."), " Large tables now render ", pdf.emphasis("twice"), " as fast."]),
        pdf.rich_paragraph(
            ["Call ", pdf.code("render()"), " as before.", pdf.line_break(), "See ", pdf.inline_link(uri="https://example.com/changes", inlines="the change log"), "."]
        ),
        pdf.bullets(["Tables", "Images", "Fonts"]),
    ],
)
with open("rich-text.pdf", "wb") as out:
    out.write(pdf.render(doc))
```

## Tables

A table has columns (a width and an alignment each), optional header and
footer rows, body rows and a caption. A `header` cell names its scope; a
`data` cell is an ordinary cell. A cell's `layout` spans columns or rows,
aligns or fills it.

```python
import roc_pdf as pdf

doc = pdf.Document(
    language="en-AU",
    title="Tax invoice HF-2026-0417",
    contents=[
        pdf.title("Tax invoice HF-2026-0417"),
        pdf.table(
            caption=pdf.CaptionCaption("Items supplied"),
            columns=[
                pdf.Column(width=pdf.ShareColumnWidth(1), align="start"),
                pdf.Column(width="content", align="end"),
            ],
            header_rows=[pdf.Row(cells=[pdf.header(scope="column", inlines="Item"), pdf.header(scope="column", inlines="Amount (AUD)")])],
            body_rows=[
                pdf.Row(cells=[pdf.header(scope="row", inlines="Standing desk frame"), pdf.data(inlines="2,756.00")]),
                pdf.Row(cells=[pdf.header(scope="row", inlines="Delivery"), pdf.data(inlines="180.00")]),
            ],
            footer_rows=[pdf.Row(cells=[pdf.data(inlines="Total 2,936.00", layout=pdf.CellProps(column_span=2, align=pdf.AlignedCellAlign("end")))])],
        ),
    ],
)
with open("table.pdf", "wb") as out:
    out.write(pdf.render(doc))
```

A union whose variants carry a value, such as a column width or a length,
has one class per variant, named after the variant and the union:
`pdf.ShareColumnWidth(1)` is `{"share": 1}`, `pdf.PointsLength(12)` is
`{"points": 12}`, and a variant without a value is its string, such as
`"content"`. The [reference](https://github.com/lukewilliamboswell/roc-pdf-bindings/blob/main/docs/reference.md)
names the class of every variant.

## Images, fonts and other resources

Images, fonts and attached files are resources: bytes passed by name in
`resources`. The document refers to them by that name in its `bytes` and
`pixels` fields. Every resource must be used, and every name used must be
supplied.

This example registers a TrueType font as the body face and places a JPEG
photograph in a figure. Put `photo.jpg`, a photograph in sRGB, and
`PublicSans-Regular.ttf` and `PublicSans-Bold.ttf` (or any TrueType font
with Latin coverage) beside `images.py`, and run `python images.py`:

```python
from pathlib import Path

import roc_pdf as pdf


def points(value: int) -> pdf.Length:
    return pdf.PointsLength(value)


doc = pdf.Document(
    language="en",
    title="Drying yard",
    contents=[
        pdf.title("Drying yard"),
        pdf.rich_paragraph([pdf.strong("Public Sans"), " sets this text, from a font passed as a resource."]),
        pdf.figure(
            alt="Timber boards stacked to air-dry under a roof.",
            caption=pdf.CaptionCaption("Figure 1. The drying yard"),
            drawing=pdf.Drawing(
                commands=[
                    pdf.image(
                        image=pdf.jpeg_srgb(bytes="photo.jpg", orientation="require_display_ready"),
                        placement=pdf.Rect(x=points(0), y=points(0), width=points(400), height=points(215)),
                    )
                ]
            ),
        ),
    ],
)

data = pdf.render(
    doc,
    fonts=[
        pdf.file(name="public-regular", bytes="PublicSans-Regular.ttf", scripts=["Latn"], provision="built_in"),
        pdf.file(name="public-bold", bytes="PublicSans-Bold.ttf", scripts=["Latn"], provision="built_in"),
    ],
    theme=pdf.Theme(family=pdf.RegisteredFamilyChoice(pdf.FamilyFaces(regular="public-regular", bold="public-bold"))),
    resources={name: Path(name).read_bytes() for name in ["photo.jpg", "PublicSans-Regular.ttf", "PublicSans-Bold.ttf"]},
)
Path("images.pdf").write_bytes(data)
```

- **Fonts.** `fonts` registers fonts in order: `pdf.file` for a font from
  resources, `pdf.built_in` for one of the packaged faces. The theme then
  names faces by their `name`: `family` for a family, `face` for one face,
  and `font_selection` for an ordered fallback policy across scripts.
  Without `fonts`, the packaged Inter, Merriweather and Fira Code families
  are used (`pdf.Theme(family=pdf.BuiltInFamilyChoice("serif"))` picks one).
- **Images.** `pdf.jpeg_srgb` takes a JPEG in sRGB, with an orientation
  policy for its Exif orientation. `pdf.rgb8` and `pdf.image_source_gray8`
  take packed pixels with their dimensions and row stride, and an optional
  alpha plane, each a resource. An image is always part of a drawing, which
  a `figure`, an `anchored_figure`, a `decoration` or page furniture places.
- **Attached files.** `associated_files` on the document embeds files such
  as machine-readable invoice data, under a `*_with_files` profile:

```python
from pathlib import Path

import roc_pdf as pdf

doc = pdf.Document(
    language="en",
    title="Invoice with data",
    contents=[pdf.title("Invoice with data"), pdf.paragraph("The line items are attached as XML.")],
    associated_files=[
        pdf.AssociatedFile(
            bytes="invoice.xml",
            filename="invoice.xml",
            media_type="application/xml",
            relationship="data",
            necessity="supplemental",
            modified="2026-09-14T00:00:00Z",
            description="Invoice line items",
        )
    ],
)
data = pdf.render(doc, profile="accessible_archive_with_files", resources={"invoice.xml": Path("invoice.xml").read_bytes()})
Path("attachment.pdf").write_bytes(data)
```

## Page templates and furniture

`templates` gives the first page and the continuation pages a header and a
footer region, each with a height and furniture at its `start`, `center`
and `end`. Furniture is text or a drawing; `page_number` and `total_pages`
fill in as each page is laid out, and `reserved_width` keeps their width
fixed so the text does not move between pages.

```python
import roc_pdf as pdf

page_of = pdf.reserved_width(
    width=pdf.PointsLength(80), align="end", inlines=["Page ", pdf.page_number("decimal"), " of ", pdf.total_pages("decimal")]
)
footer = pdf.Region(height=pdf.PointsLength(16), end=[pdf.furniture_text([page_of])])
header = pdf.Region(height=pdf.PointsLength(16), start=[pdf.furniture_text("Operations manual")])

doc = pdf.Document(
    language="en",
    title="Operations manual",
    contents=[pdf.paragraph("The first page."), pdf.page_break(), pdf.paragraph("The second page.")],
    templates=pdf.PageTemplates(first=pdf.FirstPageTemplate(footer=footer), continuation=pdf.PageTemplate(header=header, footer=footer)),
)
with open("templates.pdf", "wb") as out:
    out.write(pdf.render(doc))
```

Furniture is never wrapped, shrunk or clipped: a region too short for its
text, or a reserved width too narrow, is rejected with the
`layout.template_region_overflow` diagnostic at the region's path. The
theme's `furniture` sets furniture's own text style, and `page_margin` the
margins around the regions.

## Profiles and options

The keyword arguments of `render` are roc-pdf's options and the
[limits](#limits):

| Option | Values |
| --- | --- |
| `profile` | `accessible_archive` (the default: PDF/A-4 and PDF/UA-2), `accessible_archive_with_files` (adds PDF/A-4f attached files), `archive` (PDF/A-4), `archive_with_files` (PDF/A-4f), `standard` (plain PDF 2.0), `accessible_form` (for form fields, which the bindings do not carry yet) |
| `wtpdf` | `declare_accessibility` adds the WTPDF declaration to an accessible profile |
| `page_size` | `a4` (the default), `a4_landscape`, `letter`, `letter_landscape`, `pdf.CustomPageSize(pdf.Size(width=..., height=...))` |
| `theme` | `pdf.Theme`: typography, colours, spacing, margins, table style and fonts; every field is optional |
| `fonts` | The font registry ([above](#images-fonts-and-other-resources)) |
| `compression` | `balanced` (the default), `fastest`, `smallest` |
| `max_pages` (1,024 by default), `budgets` and the other `*_budgets` | roc-pdf's work and size budgets ([limits](#limits)) |

```python
import roc_pdf as pdf

doc = pdf.Document(language="en-US", title="Letter", contents=[pdf.title("Letter"), pdf.paragraph("Set on a US letter page in the serif family.")])
data = pdf.render(
    doc,
    profile="archive",
    page_size="letter",
    compression="smallest",
    theme=pdf.Theme(
        family=pdf.BuiltInFamilyChoice("serif"),
        title=pdf.TextStyle(size=pdf.PointsLength(24), color=pdf.srgb8(red=24, green=52, blue=84)),
        page_margin=pdf.PageMargin(top=pdf.PointsLength(54), bottom=pdf.PointsLength(54)),
    ),
)
with open("options.pdf", "wb") as out:
    out.write(data)
```

A profile is checked as well as declared: a document that cannot meet its
profile is rejected with diagnostics rather than rendered.

## Errors

When the module rejects a request, `render` raises a subclass of
`PdfError`:

| Exception | When |
| --- | --- |
| `PdfDiagnosticsError` | The request, a resource or the document was rejected |
| `PdfLimitError` | A limit or a roc-pdf budget was exceeded, or the render ran out of memory |
| `PdfInternalError` | A defect in roc-pdf or this package, not in your document; please report it |

Each has `.error`, `.diagnostics`, `.truncated` and `.trap`. `.error` says
what was rejected: `invalid_request` (the JSON, or a field of the wrong
shape), `invalid_resource` (a font, an image or a missing or unused
resource), `invalid_document` (a rule of the profile or the facade),
`unsupported_feature`, `limit_exceeded` or `internal`. `.trap` is set when
the module stopped instead of answering: `memory_cap` for
`max_memory_bytes` on a `PdfLimitError`, or the kind of failure on a
`PdfInternalError`.

Each diagnostic is a `pdf.Diagnostic` with a `code`, a `message`, a
`feature` (such as `wire.unknown_field` or `wire.missing_resource`) where
known, and a `path`: a [JSON Pointer](https://www.rfc-editor.org/rfc/rfc6901)
to the offending node of the request. `/document/contents/2/inlines/1` is
the second inline of the third block; `/options/theme` is the theme. A
diagnostic without a path concerns the document as a whole. `details` holds
roc-pdf's own evidence, and `clause_references` the clauses of the standard
a rule comes from.

```python
import roc_pdf as pdf

doc = pdf.Document(language="en", title="Empty", contents=[pdf.rich_paragraph(["Total: ", pdf.strong([])])])
try:
    pdf.render(doc)
except pdf.PdfDiagnosticsError as error:
    for diagnostic in error.diagnostics:
        print(error.error, diagnostic.feature, diagnostic.path, diagnostic.message)
```

Values are checked before anything is rendered: a wrong type is a
`TypeError` and an integer out of its wire range a `ValueError`, each
naming the field, such as `document.contents[2].level`. `request_json`
shows the JSON `render` would send.

## Limits

Every render runs under six limits with finite defaults, each a keyword
argument: `max_json_bytes` (16 MiB), `max_json_depth` (128, at most 256),
`max_json_items` (1,000,000), `max_resource_count` (1,024),
`max_resource_bytes` (256 MiB) and `max_memory_bytes` (1 GiB of live
memory). roc-pdf's own budgets, such as `max_pages`, are options too.
Lower them to bound untrusted input, or raise them for a legitimately
large document;
[limits.md](https://github.com/lukewilliamboswell/roc-pdf-bindings/blob/main/docs/limits.md)
explains each one and its default.

```python
import roc_pdf as pdf

doc = pdf.Document(language="en", title="Bounded", contents=[pdf.paragraph("A document from an untrusted source.")])
try:
    data = pdf.render(doc, max_json_bytes=1_000_000, max_memory_bytes=64 * 1024 * 1024, max_pages=50)
    with open("bounded.pdf", "wb") as out:
        out.write(data)
except pdf.PdfLimitError as error:
    print("too large:", error)
```

## Rendering JSON

The dataclasses are a mechanical image of a JSON request. To render a
request built or stored elsewhere, pass its text or UTF-8 bytes to
`render_json(json, *, resources=None, **limits)`; `request_json(document,
**options)` writes the request `render` would send. The
[JSON Schema](https://github.com/lukewilliamboswell/roc-pdf-bindings/blob/main/schema/roc-pdf.schema.json)
(Draft 2020-12) describes the request; its `#/$defs/Response` describes the
diagnostics a rejection carries. The module checks more than the schema can
say (integer text, decimal precision, duplicate keys, resources), so a
valid request can still be rejected. A general-purpose validator such as
`jsonschema` is slow on deeply nested documents, because it tries every
alternative of each union.

```python
import json

import roc_pdf as pdf

request = {
    "schema": 1,
    "options": {"profile": "accessible_archive"},
    "document": {"language": "en", "title": "From JSON", "contents": [{"type": "title", "text": "From JSON"}]},
}
with open("from-json.pdf", "wb") as out:
    out.write(pdf.render_json(json.dumps(request), max_json_bytes=65_536))
```

## Threads and processes

Each thread keeps its own instance of the module, created on its first
render, and a render releases the GIL while the module runs, so a thread
pool renders in parallel. Rendering a small document on an 8-core laptop,
4 threads gave 2.7 times the throughput of one and 8 threads 4 times.

```python
from concurrent.futures import ThreadPoolExecutor

import roc_pdf as pdf


def invoice(number: int) -> bytes:
    doc = pdf.Document(language="en", title=f"Invoice {number}", contents=[pdf.title(f"Invoice {number}")])
    return pdf.render(doc)


with ThreadPoolExecutor(max_workers=4) as pool:
    pdfs = list(pool.map(invoice, range(8)))
for number, data in enumerate(pdfs):
    with open(f"invoice-{number}.pdf", "wb") as out:
        out.write(data)
```

An instance holds about 20 MB of memory, and is replaced after a failed
render or one that leaves it above 128 MiB. Processes work too, such as a
`ProcessPoolExecutor` or several web workers: each compiles the module
once, from wasmtime's cache. `pdf.init()` compiles it ahead of the first
render; `pdf.init(compilation_cache=False)` or
`ROC_PDF_COMPILATION_CACHE=0` turns the cache off.

`pdf.versions()` reports this package's version, the roc-pdf release, the
Roc compiler that built the module and the module's SHA-256.

## Known limitations

- **Size.** The module is about 22.5 MB (the wheel 7.2 MB) because it
  carries roc-pdf's packaged font families and Unicode tables. Moving the
  packaged fonts out of the module is planned.
- **Facade coverage.** The wire format covers roc-pdf's flow documents.
  Fixed-page documents and form fields, the rendering report, and
  registering the packaged faces beside your own fonts are deferred;
  custom blocks and chunked output are out of scope. The
  [coverage list](https://github.com/lukewilliamboswell/roc-pdf-bindings/blob/main/shim/app/FACADE_COVERAGE.md)
  records each item.
- **Known roc-pdf defects.** Some invalid documents, such as an empty
  title block or extreme lengths, are reported as a `PdfInternalError`
  instead of a diagnostic, and a few crash the render with an internal
  error. Each is a roc-pdf 0.6.0 defect, listed with a reproducer in
  [`fuzz/known.json`](https://github.com/lukewilliamboswell/roc-pdf-bindings/blob/main/fuzz/known.json).

## Licence

UPL-1.0, as roc-pdf. The wheel's `licenses/` directory holds the licences
of everything compiled into the module, with a
[table](https://github.com/lukewilliamboswell/roc-pdf-bindings/blob/main/licenses/README.md)
of which component each covers.
