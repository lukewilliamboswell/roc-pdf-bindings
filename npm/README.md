# roc-pdf

Accessible, archival PDF 2.0 documents from JavaScript and TypeScript.
The package runs [roc-pdf](https://github.com/lukewilliamboswell/roc-pdf)
compiled to one WebAssembly module, and produces the same bytes native
roc-pdf does for the same document. It has no runtime dependencies and runs
on Node 20 and later, Deno, Bun and current browsers.

**Experimental.** The API and the document format follow roc-pdf, which is
pre-1.0; expect breaking changes between minor versions.

## Install

```sh
npm install roc-pdf
```

The package is an ES module with bundled TypeScript types, and it ships
`roc_pdf.wasm` (about 22 MB, 7 MB gzipped) beside its JavaScript.

## A first document

A document is plain data. The constructors (`title`, `paragraph`,
`heading`, `table`, `header`, `data`, `text`, `strong` and the rest) build
its blocks, inlines and cells. Wherever inline content is expected, a
string stands for a `text` inline, alone or in the list.

```ts
import { render, title, paragraph, heading, richParagraph, strong, table, header, data, type Document } from "roc-pdf";

const doc: Document = {
  language: "en-AU",
  title: "Tax invoice HF-2026-0417",
  contents: [
    title("Tax invoice HF-2026-0417"),
    richParagraph([strong("Harbour & Finch Pty Ltd"), " · ABN 00 123 456 789"]),
    heading({ level: 1, text: "Items" }),
    table({
      caption: { caption: "Items supplied" },
      columns: [
        { width: { share: 1 }, align: "start" },
        { width: "content", align: "end" },
      ],
      header_rows: [{ cells: [header({ scope: "column", inlines: "Item" }), header({ scope: "column", inlines: "Amount (AUD)" })] }],
      body_rows: [{ cells: [header({ scope: "row", inlines: "Standing desk frame" }), data({ inlines: "2,756.00" })] }],
    }),
    paragraph("Please pay by 14 October 2026."),
  ],
};

const pdf: Uint8Array = await render(doc, { profile: "accessible_archive" });
```

`render(document, options?)` loads the module on first use and returns the
PDF bytes. The options are roc-pdf's (`profile`, `page_size`, `theme`,
`fonts`, `compression` and its budgets), the [limits](#limits), and
`resources`.

Fonts, images and attached files are resources: bytes passed by name beside
the document, which names them in its `bytes` and `pixels` fields.

```ts
import { render, type Document } from "roc-pdf";

declare const doc: Document;
declare const invoiceXml: Uint8Array;

const pdf = await render(
  {
    ...doc,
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
  { profile: "accessible_archive_with_files", resources: { "invoice.xml": invoiceXml } },
);
```

Integers are numbers. A 64-bit field (such as `max_pages`) also takes a
`bigint`; a number that is not a safe integer, or one outside its field's
range, is a `RangeError` before anything renders.

`renderJson(json, resources?, limits?)` renders a request serialised
elsewhere, in the format of the
[JSON Schema](https://github.com/lukewilliamboswell/roc-pdf-bindings/blob/main/schema/roc-pdf.schema.json);
`encodeRequest` writes one from typed values. `versions()` reports the
roc-pdf release, the Roc compiler and the SHA-256 of the module.

## Errors

Every failure of a render is a `PdfError`:

| Class | When | Fields |
| --- | --- | --- |
| `PdfDiagnosticsError` | The request, a resource or the document was rejected | `error`, `diagnostics`, `truncated` |
| `PdfLimitError` | A limit or roc-pdf budget was exceeded, or the render ran out of memory | `diagnostics`, `truncated`, `trap` |
| `PdfInternalError` | A defect in roc-pdf or this package; please report it | `diagnostics`, `truncated`, `trap` |

Each diagnostic has a `code`, a `message`, and where known a `feature` and a
`path`, a JSON Pointer to the offending node of the request:

```ts
import { render, PdfDiagnosticsError, type Document } from "roc-pdf";

declare const doc: Document;

try {
  await render(doc);
} catch (error) {
  if (error instanceof PdfDiagnosticsError) {
    for (const diagnostic of error.diagnostics) console.error(diagnostic.path, diagnostic.message);
  } else {
    throw error;
  }
}
```

A value the package refuses before rendering, such as a bad limit or an
unsafe integer, is a `RangeError` or `TypeError`.

## Limits

Six limits bound every render, each with a finite default and an override
in the options: `max_json_bytes` (16 MiB), `max_json_depth` (128, at most
256), `max_json_items` (1,000,000), `max_resource_count` (1,024),
`max_resource_bytes` (256 MiB) and `max_memory_bytes` (1 GiB of live
memory). roc-pdf's own budgets (`max_pages`, `budgets`, `image_budgets` and
the rest) are options too. Lower them to bound untrusted input:

```ts
import { render, type Document } from "roc-pdf";

declare const untrusted: Document;

const pdf = await render(untrusted, { max_json_bytes: 1_000_000, max_memory_bytes: 64 * 1024 * 1024, max_pages: 50 });
```

## Workers

A render runs to completion on the thread that calls it. In a browser,
render in a Worker to keep the page responsive. After `await init()`,
`renderSync` renders without a promise:

```ts
// pdf-worker.ts, started with new Worker(new URL("./pdf-worker.ts", import.meta.url), { type: "module" })
import { init, renderSync, type Document } from "roc-pdf";

const ready = init();
self.onmessage = async (event: MessageEvent<Document>) => {
  await ready;
  const pdf = renderSync(event.data);
  postMessage(pdf, { transfer: [pdf.buffer] });
};
```

The package finds `roc_pdf.wasm` with `new URL("./roc_pdf.wasm",
import.meta.url)`, which bundlers such as Vite and webpack understand. To
load it from elsewhere, pass `init` a URL, a `Response`, the bytes or a
compiled `WebAssembly.Module`; runtimes that cannot compile WebAssembly at
run time take the precompiled module.

## Licence

UPL-1.0, as roc-pdf. The `licenses/` directory holds roc-pdf's licence and
those of the fonts and ICC profile compiled into the module.
