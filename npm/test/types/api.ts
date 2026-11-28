// Type-level tests of the published declarations, compiled by test/types.mjs
// under `strict` against the built package. Each `@ts-expect-error` must
// be an error, or the compilation fails.

import {
  data,
  encodeRequest,
  header,
  heading,
  init,
  lineBreak,
  pageBreak,
  paragraph,
  PdfDiagnosticsError,
  PdfError,
  PdfInternalError,
  PdfLimitError,
  render,
  renderJson,
  renderSync,
  strong,
  text,
  toInlines,
  versions,
  type Block,
  type Cell,
  type Diagnostic,
  type Document,
  type ErrorKind,
  type Inline,
  type Length,
  type Options,
  type RenderOptions,
  type Versions,
} from "roc-pdf";

const blocks: Block[] = [heading({ level: 1, text: "a" }), paragraph("b"), paragraph({ text: "c" }), pageBreak()];
const inlines: Inline[] = [text("a"), text({ text: "b" }), strong("c"), strong(["d", text("e")]), strong({ inlines: "f" }), lineBreak()];
const cells: Cell[] = [data({ inlines: "a" }), header({ scope: "row", inlines: [strong("b")] })];
const lengths: Length[] = [{ points: 12 }, { millipoints: 12500 }, { millipoints: 12500n }];
const doc: Document = { language: "en", title: "t", contents: blocks };
const expanded: readonly Inline[] = toInlines(["a", text("b")]);
void inlines;
void cells;
void lengths;
void expanded;

const options: RenderOptions = { profile: "archive", max_pages: 10n, max_json_depth: 200, resources: { a: new Uint8Array(1) } };
const facade: Options = { max_pages: 10 };
void facade;

const json: string = encodeRequest({ schema: 1, options: {}, document: doc });
const rendered: Promise<Uint8Array> = render(doc, options);
const renderedJson: Promise<Uint8Array> = renderJson(json, { a: new Uint8Array(1) }, { max_json_bytes: 1000 });
const loaded: Promise<void> = init(new Uint8Array(0));
const synchronous: Uint8Array = renderSync(doc);
const about: Versions = versions();
void rendered;
void renderedJson;
void loaded;
void synchronous;
void about;

function report(error: unknown): string {
  if (error instanceof PdfDiagnosticsError) {
    const kind: ErrorKind = error.error;
    const first: Diagnostic | undefined = error.diagnostics[0];
    return `${kind} ${first?.path ?? ""} ${String(error.truncated)}`;
  }
  if (error instanceof PdfLimitError) return error.trap ?? "response";
  if (error instanceof PdfInternalError) return error.trap ?? "response";
  if (error instanceof PdfError) return error.message;
  return "other";
}
void report;

// @ts-expect-error a U8 field takes a number, not a bigint
heading({ level: 1n, text: "a" });
// @ts-expect-error a required field is missing
heading({ level: 1 });
// @ts-expect-error a field the variant does not have
heading({ level: 1, text: "a", colour: "red" });
// @ts-expect-error no block has this tag
const unknownTag: Block = { type: "nope" };
// @ts-expect-error a list of blocks, not a string
const notInlines: Document = { language: "en", title: "t", contents: "x" };
// @ts-expect-error the enum has no such value
const badProfile: Options = { profile: "pdfa" };
// @ts-expect-error a Length is one key
const badLength: Length = { inches: 1 };
// @ts-expect-error a misspelled limit
render(doc, { max_json_dept: 3 });
// @ts-expect-error a resource is bytes
render(doc, { resources: { a: "bytes" } });
// @ts-expect-error renderJson takes limits, not facade options
renderJson(json, {}, { profile: "archive" });
void unknownTag;
void notInlines;
void badProfile;
void badLength;
