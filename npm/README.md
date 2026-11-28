# roc-pdf

Accessible, archival PDF 2.0 documents from JavaScript and TypeScript. The
package runs [roc-pdf](https://github.com/lukewilliamboswell/roc-pdf)
compiled to one WebAssembly module, and produces the same bytes native
roc-pdf produces for the same document. It has no runtime dependencies and
runs on Node 20 and later, Deno, Bun and current browsers.

**Experimental.** The package is on `0.x`, as roc-pdf's facade is. The API
and the document format follow roc-pdf and may change in any minor release.

This guide covers, in order: [installing](#install), [a first
document](#a-first-document), [rich text](#rich-text), [tables](#tables),
[images, fonts and other resources](#images-fonts-and-other-resources),
[page templates and furniture](#page-templates-and-furniture), [profiles
and options](#profiles-and-options), [errors](#errors), [limits](#limits),
[the raw JSON](#rendering-json), [Workers](#workers-and-loading-the-module),
and [known limitations](#known-limitations). Every type and field is listed
in the [wire type reference](https://github.com/lukewilliamboswell/roc-pdf-bindings/blob/main/docs/reference.md).

## Install

The package is not on the npm registry yet. Install the tarball a release
or CI run builds (the `roc-pdf-npm` artifact), for example:

```sh
npm install ./roc-pdf-0.1.0.tgz
```

Once it is published, `npm install roc-pdf` will install the same package.
It is an ES module with bundled TypeScript types, and it carries
`roc_pdf.wasm` (about 22.5 MB, 7.2 MB packed) beside its JavaScript.

## A first document

A document is plain data: a language, a title and a list of blocks. The
constructor functions (`title`, `paragraph`, `heading`, `table` and the
rest) build blocks, inlines and cells.

Save this as `first.ts` in a project whose `package.json` has
`"type": "module"`, and run it with `node first.ts` (Node 22.18 and later
run TypeScript directly; with an older Node, compile it with `tsc` first):

```ts
import { writeFile } from "node:fs/promises";
import { heading, paragraph, render, title, type Document } from "roc-pdf";

const doc: Document = {
  language: "en-AU",
  title: "Hello from roc-pdf",
  contents: [
    title("Hello from roc-pdf"),
    heading({ level: 1, text: "Introduction" }),
    paragraph("This PDF was rendered by roc-pdf, compiled to WebAssembly."),
  ],
};

const pdf: Uint8Array = await render(doc, { profile: "accessible_archive" });
await writeFile("first.pdf", pdf);
```

`render(document, options?)` loads the module on first use and resolves to
the PDF bytes. The `accessible_archive` profile, also the default, makes a
tagged PDF/A-4 and PDF/UA-2 document; the [profiles](#profiles-and-options)
section lists the others.

## Rich text

A `paragraph` holds plain text. A `richParagraph` holds inline content:
`text`, `strong`, `emphasis`, `code`, `quote`, `inlineLink`, `lineBreak` and
the rest. Wherever inline content is expected, a string stands for a `text`
inline, alone or in the list.

```ts
import { writeFile } from "node:fs/promises";
import { bullets, code, emphasis, inlineLink, lineBreak, render, richParagraph, strong, title } from "roc-pdf";

const pdf = await render({
  language: "en",
  title: "Release notes",
  contents: [
    title("Release notes"),
    richParagraph([strong("Faster exports."), " Large tables now render ", emphasis("twice"), " as fast."]),
    richParagraph(["Call ", code("render()"), " as before.", lineBreak(), "See ", inlineLink({ uri: "https://example.com/changes", inlines: "the change log" }), "."]),
    bullets(["Tables", "Images", "Fonts"]),
  ],
});
await writeFile("rich-text.pdf", pdf);
```

## Tables

A table has columns (a width and an alignment each), optional header and
footer rows, body rows and a caption. A `header` cell names its scope; a
`data` cell is an ordinary cell. A cell's `layout` spans columns or rows,
aligns or fills it.

```ts
import { writeFile } from "node:fs/promises";
import { data, header, render, table, title } from "roc-pdf";

const pdf = await render({
  language: "en-AU",
  title: "Tax invoice HF-2026-0417",
  contents: [
    title("Tax invoice HF-2026-0417"),
    table({
      caption: { caption: "Items supplied" },
      columns: [
        { width: { share: 1 }, align: "start" },
        { width: "content", align: "end" },
      ],
      header_rows: [{ cells: [header({ scope: "column", inlines: "Item" }), header({ scope: "column", inlines: "Amount (AUD)" })] }],
      body_rows: [
        { cells: [header({ scope: "row", inlines: "Standing desk frame" }), data({ inlines: "2,756.00" })] },
        { cells: [header({ scope: "row", inlines: "Delivery" }), data({ inlines: "180.00" })] },
      ],
      footer_rows: [{ cells: [data({ inlines: "Total 2,936.00", layout: { column_span: 2, align: { aligned: "end" } } })] }],
    }),
  ],
});
await writeFile("table.pdf", pdf);
```

A column width is `"content"`, `{ share: n }` (a share of the remaining
width) or `{ fixed: length }`. A length is `{ points: n }` or
`{ millipoints: n }`; both are exact integers.

## Images, fonts and other resources

Images, fonts and attached files are resources: bytes passed by name in
the `resources` option. The document refers to them by that name in its
`bytes` and `pixels` fields. Every resource must be used, and every name
used must be supplied.

This example registers a TrueType font as the body face and places a JPEG
photograph in a figure. Put `photo.jpg`, a photograph in sRGB, and
`PublicSans-Regular.ttf` and `PublicSans-Bold.ttf` (or any TrueType font
with Latin coverage) beside `images.ts`, and run `node images.ts`:

```ts
import { readFile, writeFile } from "node:fs/promises";
import { figure, file, image, jpegSrgb, render, richParagraph, strong, title } from "roc-pdf";

const pdf = await render(
  {
    language: "en",
    title: "Drying yard",
    contents: [
      title("Drying yard"),
      richParagraph([strong("Public Sans"), " sets this text, from a font passed as a resource."]),
      figure({
        alt: "Timber boards stacked to air-dry under a roof.",
        caption: { caption: "Figure 1. The drying yard" },
        drawing: {
          commands: [
            image({
              image: jpegSrgb({ bytes: "photo.jpg", orientation: "require_display_ready" }),
              placement: { x: { points: 0 }, y: { points: 0 }, width: { points: 400 }, height: { points: 215 } },
            }),
          ],
        },
      }),
    ],
  },
  {
    fonts: [
      file({ name: "public-regular", bytes: "PublicSans-Regular.ttf", scripts: ["Latn"], provision: "built_in" }),
      file({ name: "public-bold", bytes: "PublicSans-Bold.ttf", scripts: ["Latn"], provision: "built_in" }),
    ],
    theme: { family: { registered: { regular: "public-regular", bold: "public-bold" } } },
    resources: {
      "photo.jpg": await readFile("photo.jpg"),
      "PublicSans-Regular.ttf": await readFile("PublicSans-Regular.ttf"),
      "PublicSans-Bold.ttf": await readFile("PublicSans-Bold.ttf"),
    },
  },
);
await writeFile("images.pdf", pdf);
```

- **Fonts.** `options.fonts` registers fonts in order: `file` for a font
  from resources, `builtIn` for one of the packaged faces. The theme then
  names faces by their `name`: `family` for a family, `face` for one face,
  and `font_selection` for an ordered fallback policy across scripts.
  Without `fonts`, the packaged Inter, Merriweather and Fira Code families
  are used (`theme.family: { built_in: "serif" }` picks one).
- **Images.** `jpegSrgb` takes a JPEG in sRGB, with an orientation policy
  for its Exif orientation. `rgb8` and `imageSourceGray8` take packed pixels with their dimensions and
  row stride, and an optional alpha plane, each a resource. An image is
  always part of a drawing, which a `figure`, an `anchoredFigure`, a
  `decoration` or page furniture places.
- **Attached files.** `associated_files` on the document embeds files such
  as machine-readable invoice data, under a `*_with_files` profile:

```ts
import { readFile, writeFile } from "node:fs/promises";
import { paragraph, render, title } from "roc-pdf";

const pdf = await render(
  {
    language: "en",
    title: "Invoice with data",
    contents: [title("Invoice with data"), paragraph("The line items are attached as XML.")],
    associated_files: [
      {
        bytes: "invoice.xml",
        filename: "invoice.xml",
        media_type: "application/xml",
        relationship: "data",
        necessity: "supplemental",
        modified: "2026-09-14T00:00:00Z",
        description: "Invoice line items",
      },
    ],
  },
  { profile: "accessible_archive_with_files", resources: { "invoice.xml": await readFile("invoice.xml") } },
);
await writeFile("attachment.pdf", pdf);
```

## Page templates and furniture

`templates` gives the first page and the continuation pages a header and a
footer region, each with a height and furniture at its `start`, `center`
and `end`. Furniture is text or a drawing; `pageNumber` and `totalPages`
fill in as each page is laid out, and `reservedWidth` keeps their width
fixed so the text does not move between pages.

```ts
import { writeFile } from "node:fs/promises";
import { furnitureText, pageBreak, pageNumber, paragraph, render, reservedWidth, totalPages, type Region } from "roc-pdf";

const footer: Region = {
  height: { points: 16 },
  end: [furnitureText([reservedWidth({ width: { points: 80 }, align: "end", inlines: ["Page ", pageNumber("decimal"), " of ", totalPages("decimal")] })])],
};

const pdf = await render({
  language: "en",
  title: "Operations manual",
  contents: [paragraph("The first page."), pageBreak(), paragraph("The second page.")],
  templates: {
    first: { footer },
    continuation: { header: { height: { points: 16 }, start: [furnitureText("Operations manual")] }, footer },
  },
});
await writeFile("templates.pdf", pdf);
```

Furniture is never wrapped, shrunk or clipped: a region too short for its
text, or a reserved width too narrow, is rejected with the
`layout.template_region_overflow` diagnostic at the region's path. The
theme's `furniture` sets furniture's own text style, and `page_margin` the
margins around the regions.

## Profiles and options

The options beside the document are roc-pdf's:

| Option | Values |
| --- | --- |
| `profile` | `accessible_archive` (the default: PDF/A-4 and PDF/UA-2), `accessible_archive_with_files` (adds PDF/A-4f attached files), `archive` (PDF/A-4), `archive_with_files` (PDF/A-4f), `standard` (plain PDF 2.0), `accessible_form` (for form fields, which the bindings do not carry yet) |
| `wtpdf` | `declare_accessibility` adds the WTPDF declaration to an accessible profile |
| `page_size` | `a4` (the default), `a4_landscape`, `letter`, `letter_landscape`, `{ custom: { width, height } }` |
| `theme` | Typography, colours, spacing, margins, table style and fonts; every field is optional |
| `fonts` | The font registry ([above](#images-fonts-and-other-resources)) |
| `compression` | `balanced` (the default), `fastest`, `smallest` |
| `max_pages` (1,024 by default), `budgets` and the other `*_budgets` | roc-pdf's work and size budgets ([limits](#limits)) |

```ts
import { writeFile } from "node:fs/promises";
import { paragraph, render, srgb8, title } from "roc-pdf";

const pdf = await render(
  { language: "en-US", title: "Letter", contents: [title("Letter"), paragraph("Set on a US letter page in the serif family.")] },
  {
    profile: "archive",
    page_size: "letter",
    compression: "smallest",
    theme: {
      family: { built_in: "serif" },
      title: { size: { points: 24 }, color: srgb8({ red: 24, green: 52, blue: 84 }) },
      page_margin: { top: { points: 54 }, bottom: { points: 54 } },
    },
  },
);
await writeFile("options.pdf", pdf);
```

A profile is checked as well as declared: a document that cannot meet
its profile is rejected with diagnostics rather than rendered.

## Errors

Every failure of a render is a `PdfError`:

| Class | When | Fields |
| --- | --- | --- |
| `PdfDiagnosticsError` | The request, a resource or the document was rejected | `error`, `diagnostics`, `truncated` |
| `PdfLimitError` | A limit or a roc-pdf budget was exceeded, or the render ran out of memory | `diagnostics`, `truncated`, `trap` |
| `PdfInternalError` | A defect in roc-pdf or this package, not in your document; please report it | `diagnostics`, `truncated`, `trap` |

`PdfDiagnosticsError.error` says what was rejected: `invalid_request` (the
JSON, or a field of the wrong shape), `invalid_resource` (a font, an image
or a missing or unused resource), `invalid_document` (a rule of the profile
or the facade) or `unsupported_feature`. A `PdfLimitError` with a `trap`
ran out of memory (`memory_cap` for `max_memory_bytes`); without one, a
diagnostic's `feature` names the limit.

Each diagnostic has a `code`, a `message`, a `feature` (such as
`wire.unknown_field` or `wire.missing_resource`) where known, and a `path`:
a [JSON Pointer](https://www.rfc-editor.org/rfc/rfc6901) to the offending
node of the request. `/document/contents/2/inlines/1` is the second inline
of the third block; `/options/theme` is the theme. A diagnostic without a
path concerns the document as a whole. `details` holds roc-pdf's own
evidence, and `clause_references` the clauses of the standard a rule comes
from.

```ts
import { PdfDiagnosticsError, render, richParagraph, strong } from "roc-pdf";

try {
  await render({ language: "en", title: "Empty", contents: [richParagraph(["Total: ", strong([])])] });
} catch (error) {
  if (!(error instanceof PdfDiagnosticsError)) throw error;
  for (const diagnostic of error.diagnostics) console.log(error.error, diagnostic.feature, diagnostic.path, diagnostic.message);
}
```

A value the package refuses before rendering is a standard `RangeError` or
`TypeError`, not a `PdfError`: a limit out of range, an integer that is not
a safe integer (a 64-bit field such as `max_pages` also takes a `bigint`),
a number that is not finite, or resources that are not `Uint8Array`s.

## Limits

Six limits bound every render, each with a finite default and an override
in the options: `max_json_bytes` (16 MiB), `max_json_depth` (128, at most
256), `max_json_items` (1,000,000), `max_resource_count` (1,024),
`max_resource_bytes` (256 MiB) and `max_memory_bytes` (1 GiB of live
memory). roc-pdf's own budgets (`max_pages`, `budgets`, `image_budgets` and
the rest) are options too. Lower them to bound untrusted input, or raise
them for a legitimately large document;
[limits.md](https://github.com/lukewilliamboswell/roc-pdf-bindings/blob/main/docs/limits.md)
explains each one and its default.

```ts
import { writeFile } from "node:fs/promises";
import { PdfLimitError, paragraph, render } from "roc-pdf";

try {
  const pdf = await render(
    { language: "en", title: "Bounded", contents: [paragraph("A document from an untrusted source.")] },
    { max_json_bytes: 1_000_000, max_memory_bytes: 64 * 1024 * 1024, max_pages: 50 },
  );
  await writeFile("bounded.pdf", pdf);
} catch (error) {
  if (!(error instanceof PdfLimitError)) throw error;
  console.log("too large:", error.message);
}
```

## Rendering JSON

The typed values are a mechanical image of a JSON request. To render a
request built or stored elsewhere, pass its text or UTF-8 bytes to
`renderJson(json, resources?, limits?)`. `encodeRequest` writes the request
`render` would send. The
[JSON Schema](https://github.com/lukewilliamboswell/roc-pdf-bindings/blob/main/schema/roc-pdf.schema.json)
(Draft 2020-12) describes the request; its `#/$defs/Response` describes the
diagnostics a rejection carries. A request validates against it before
it is sent, but the module checks more than the schema can say (integer
text, decimal precision, duplicate keys, resources), so a valid request can
still be rejected.

```ts
import { writeFile } from "node:fs/promises";
import { renderJson } from "roc-pdf";

const request = {
  schema: 1,
  options: { profile: "accessible_archive" },
  document: { language: "en", title: "From JSON", contents: [{ type: "title", text: "From JSON" }] },
};
await writeFile("from-json.pdf", await renderJson(JSON.stringify(request), {}, { max_json_bytes: 65_536 }));
```

## Workers and loading the module

A render runs to completion on the thread that calls it. In a browser,
render in a Worker to keep the page responsive. After `await init()`,
`renderSync` renders without a promise:

```ts no-run
// pdf-worker.ts, started with new Worker(new URL("./pdf-worker.ts", import.meta.url), { type: "module" })
import { init, renderSync, type Document } from "roc-pdf";

const ready = init();
self.onmessage = async (event: MessageEvent<Document>) => {
  await ready;
  const pdf = renderSync(event.data);
  postMessage(pdf, { transfer: [pdf.buffer] });
};
```

One instance of the module serves every render on a thread, and is
replaced after a failed render or one that leaves its memory above
128 MiB. Browsers refuse to instantiate a module this large synchronously on
the main thread, so on the main thread `renderSync` works only while an
instance is ready: after `await init()`, and until a render that fails or
grows past the threshold drops it. Call `await init()` again before the
next `renderSync`, or use `render`. Workers, Node, Deno and Bun have no such
restriction.

The package finds `roc_pdf.wasm` with `new URL("./roc_pdf.wasm",
import.meta.url)`, which bundlers such as Vite and webpack understand. To
load it from elsewhere, pass `init` a URL, a `Response`, the bytes or a
compiled `WebAssembly.Module`; runtimes that cannot compile WebAssembly at
run time take the precompiled module.

`versions()` reports this package's version, the roc-pdf release, the Roc
compiler that built the module and the module's SHA-256.

## Known limitations

- **Size.** The module is about 22.5 MB (7.2 MB packed) because it carries
  roc-pdf's packaged font families and Unicode tables. Moving the packaged
  fonts out of the module is planned.
- **Facade coverage.** The wire format covers roc-pdf's flow documents.
  Fixed-page documents and form fields, the rendering report, and
  registering the packaged faces beside your own fonts are deferred;
  custom blocks and chunked output are out of scope. The
  [coverage list](https://github.com/lukewilliamboswell/roc-pdf-bindings/blob/main/shim/app/FACADE_COVERAGE.md)
  records each item.
- **Main-thread `renderSync`.** In a browser, see [above](#workers-and-loading-the-module).
- **Known roc-pdf defects.** Some invalid documents, such as an empty
  title block or extreme lengths, are reported as a `PdfInternalError`
  instead of a diagnostic, and a few crash the render with an internal
  error. Each is a roc-pdf 0.6.0 defect, listed with a reproducer in
  [`fuzz/known.json`](https://github.com/lukewilliamboswell/roc-pdf-bindings/blob/main/fuzz/known.json).

## Licence

UPL-1.0, as roc-pdf. The `licenses/` directory holds the licences of
everything compiled into the module, with a
[table](https://github.com/lukewilliamboswell/roc-pdf-bindings/blob/main/licenses/README.md)
of which component each covers.
