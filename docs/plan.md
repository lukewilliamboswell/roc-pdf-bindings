# roc-pdf bindings: WASM module, glue-generated API, npm and Python packages

> **Temporary scaffold.** This plan exists to get the bindings built. It is not
> project documentation and must not outlive the work.
>
> - As each work package lands, move what stays true into its permanent home:
>   user-facing behaviour into the user guide, contributor rules and design
>   decisions into the contributor docs, and delete the matching plan section
>   in the same change.
> - When WP9 is done, delete this file and remove the pointers to it from
>   `README.md` and `AGENTS.md`.
> - If the plan and the code disagree while work is in progress, fix the plan
>   in the same change. Do not leave it stale.

Written 2026-11-28. Start with [Handoff notes](#handoff-notes) at the end for
the toolchain, source locations and the commands behind the evidence.

## Summary

We will ship roc-pdf to JavaScript and Python users as one WebAssembly module wrapped by two thin, idiomatic packages. The module is a Roc application on a small purpose-built platform with a Zig host. Callers describe a document as JSON plus a table of binary resources and get back PDF bytes or structured diagnostics.

Decisions already taken:

- **One artifact, not a platform matrix.** The same `roc_pdf.wasm` runs under Node, browsers and Python. There are no per-OS native libraries.
- **JSON document description.** The typed Roc facade cannot cross a C boundary, so the wrappers serialise a document tree and Roc decodes it.
- **Roc wire types are the single definition.** A wire-type module in the shim mirrors the `Pdf` facade. A custom `roc glue` spec generates the JSON Schema, the TypeScript types, the Python types and the Roc JSON decoder from it.
- **npm and PyPI first.** A Rust crate is out of scope. Publishing to the registries is also out of scope and follows once this work is approved.
- **A separate repository.** roc-pdf stays a pure Roc package with no native or Python production dependency, as `docs/architecture.adoc` requires.

This plan is written for implementing agents. Each work package near the end names its outputs and acceptance checks. The design questions that could have blocked the work were settled by experiment, and the last section records the evidence.

## Goals and non-goals

The finished work lets a JavaScript or Python developer produce the same PDF bytes that the Roc facade produces for the same document, with the same diagnostics, without installing Roc.

Goals:

- Cover the high-level `Pdf` facade: document properties, blocks, inline content, tables, page templates and furniture, images, fonts, associated files, profiles and options.
- Byte-identical output to native roc-pdf for the same document and options, on every runtime.
- Structured diagnostics that point at the offending node of the caller's document.
- Every work, memory and size limit has a finite default and a caller override, following the roc-pdf rule.
- One generated schema, with TypeScript and Python types that cannot drift from it.
- No runtime dependencies in the npm package. One runtime dependency (`wasmtime`) in the Python package.

Publishing to npm and PyPI is not in scope. It is a follow-up once this work is approved, and this work ends with release-ready packages built in CI. Other non-goals:

- PDF reading, editing, merging or any capability roc-pdf itself excludes.
- The advanced integration boundary (`PreparedDocument`, scenes, custom layout engines).
- Chunked streaming output. This work returns one buffer; streaming is a follow-up work package.
- A Rust crate, a C header for native embedding, or native per-platform libraries.
- Numeric performance targets. As in roc-pdf, evidence exists to catch super-linear blow-ups, not to hit a latency number.
- Any change to roc-pdf's public API. If the bindings need something the package lacks, raise an issue on roc-pdf and resolve it there.

## Architecture

A render call passes through three layers inside one WebAssembly module, and one Roc module of wire types defines everything the caller sees.

```text
At run time                               At build time

Your application                          Wire types (Wire.roc)
  | typed document tree                     |
  v                                         v
Wrapper package (npm, PyPI)  <- - - - -   Custom roc glue spec
  | JSON + resources in, PDF out  types     | generates
  v                                         v
roc_pdf.wasm                              Generated files, committed
  Zig host                                  TypeScript and Python types
  Roc shim app  <- - - - - - - - - - - -    Roc JSON decoder
  roc-pdf package, unchanged                JSON Schema
```

A render call runs in this order:

1. The caller builds a typed document tree with the wrapper's generated constructors.
2. The wrapper serialises the tree to JSON, copies the JSON and each resource into module memory, and calls `rp_render`.
3. The Zig host hands the bytes to the Roc entrypoint as `List(U8)` values.
4. The Roc shim parses the JSON under limits, decodes it into wire values, and maps those to the real `Pdf.*` constructors.
5. The shim calls `Pdf.prepare` and `Pdf.to_bytes_prepared` and returns PDF bytes, or the diagnostics encoded as JSON.
6. The wrapper copies the result out and returns bytes or raises a typed error.

The module performs no I/O and imports nothing from its embedder. All effects stay in the wrapper, which matches the package's pure-output design.

## Repository layout

WP0 and WP1 built the repository: its layout, `pins.json`, the scripts and CI
are described in [contributing.md](contributing.md). Still to come:

```text
  schema/roc-pdf.schema.json   (GENERATED, WP4)
  npm/                         package.json, src/, src/generated/ (GENERATED), test/ (WP7)
  python/                      pyproject.toml, src/roc_pdf/, _generated.py (GENERATED), tests/ (WP8)
  fuzz/                        decoder fuzz targets (WP6)
```

Rules still to implement:

- **One built module.** Both packages copy the exact `dist/roc_pdf.wasm` from the CI `build` job, and its SHA-256 is recorded in each package's metadata.
- **roc-pdf documentation.** After the bindings are published, add one short pointer from the roc-pdf README to the bindings. No architecture change is needed, because the package boundary is untouched.

## Wire types

`Wire.roc` is a hand-written module of plain records and tag unions that mirrors the `Pdf` facade, and it is the only place the document format is defined.

The package's own types cannot serve this role. The facade is a set of functions, and `Document.Block`, `Pdf.Cell` and `Pdf.Inline` are opaque. Their backing types (`DocumentCell`, `DocumentBlock`) are the internal representation, which must not become a public schema.

A sketch of the shape, to be completed against the facade:

```roc
Wire := [].{
    Request := { schema : U32, options : Options, document : Document }

    Document := {
        language : Str,
        title : Str,
        contents : List(Block),
        associated_files : [Set(List(AssociatedFile)), Unset],
    }

    Block := [
        Title({ text : Str }),
        Heading({ level : U8, text : Str }),
        Paragraph({ inlines : List(Inline) }),
        Table(Table),
    ]

    ColumnWidth := [Share(U16), Fixed(U32)]
}
```

The rules the glue spec enforces are in [contributing.md](contributing.md#wire-types). Three more apply as WP2 completes the types:

- **Field names follow roc-pdf's diagnostic paths.** Where the package reports `contents[2].inlines[1]` or `body_rows[0].cells[0]`, the wire fields are `contents`, `inlines`, `body_rows` and `cells`.
- **Bytes are references.** A field named for a resource holds a `Str` key into the request's resource table, never `List(U8)`.
- **Numbers.** Lengths follow the facade's unit types. `U64` is allowed because roc-pdf's limits are `U64`; the Roc decoder parses integer text exactly, and the wrappers reject a number that is not a safe integer in their language.

The WP0 `Wire.roc` covers title, heading, rich paragraph (`Text`, `Strong`) and table; `ColumnWidth.Fixed` is whole points mapped through `Layout.Unit.points`. WP2 replaces it with the full facade.

`ToDocument.roc` is the hand-written mapping from wire values to the facade. It walks a `Wire.Request` and calls `Pdf.document`, `Pdf.table`, `Pdf.header_cell` and the rest. Two properties make it the safety net:

- If roc-pdf adds a required field to a props record, `ToDocument.roc` stops compiling until the wire type follows.
- A `match` over `Wire.Block` is exhaustive, so a new wire variant cannot be forgotten in the mapping.

One gap remains: a new `Pdf.*` constructor in roc-pdf does not break the build until someone adds its wire variant. CI runs `roc bump` against the pinned roc-pdf version on each pin update and fails if the public API grew without a matching entry in a facade coverage list kept beside `ToDocument.roc`.

## JSON format

The encoding rules and strictness checks implemented so far are in [contributing.md](contributing.md#json-format). A request looks like this:

```json
{
  "schema": 1,
  "options": { "profile": "accessible_archive_with_files" },
  "document": {
    "language": "en-AU",
    "title": "Tax invoice HF-2026-0417",
    "contents": [
      { "type": "title", "text": "Tax invoice HF-2026-0417" },
      { "type": "heading", "level": 1, "text": "Payment" }
    ],
    "associated_files": [
      { "resource": "invoice.xml", "filename": "invoice.xml",
        "media_type": "application/xml", "relationship": "data",
        "necessity": "supplemental" }
    ]
  }
}
```

The JSON stays strict: a list of inline content is always an array. The wrappers accept a bare string and expand it before serialising.

**Resources.** Fonts, images, ICC profiles and associated files travel as raw bytes in a table keyed by name, passed beside the JSON. A reference to a missing key, or a key nobody references, is a diagnostic.

**Options and limits.** `options` mirrors the facade's options record, including every limit roc-pdf exposes. The shim adds its own limits for the work it performs before the package sees the document:

| Limit | Bounds | Enforced by |
| --- | --- | --- |
| `max_json_bytes` | Size of the request JSON | Roc parser, before parsing |
| `max_json_depth` | Nesting depth of the JSON | Roc parser |
| `max_json_nodes` | Total JSON values | Roc parser |
| `max_resource_count` | Entries in the resource table | Roc shim |
| `max_resource_bytes` | Total resource bytes | Roc shim |
| `max_memory_bytes` | Live bytes allocated by Roc during the call | Zig host allocator |

Work package 2 chooses each default and records what it bounds in the user guide. Each needs one test that exhausts it and one that succeeds with an override.

Open design point for WP2, WP3 and WP5: the three JSON limits cannot be overridden from inside `options`, because the parser must enforce them before it has read `options`. Pass them outside the JSON instead, as `rp_render` arguments or a small fixed-layout limits buffer, which is an ABI change. `JsonTree.parse` already takes a `Limits` record; `main.roc` passes `JsonTree.default_limits` for now.

**Diagnostics.** A rejected request returns JSON, never free text:

```json
{
  "error": "invalid_document",
  "truncated": false,
  "diagnostics": [
    { "code": "layout_constraint_violated",
      "feature": "layout.unbreakable_token",
      "stage": "...",
      "path": "/document/contents/0/body_rows/0/cells/0",
      "message": "...",
      "details": ["contents[0].table.body_rows[0].cells[0]"],
      "clause_references": [],
      "requirement_ids": [] }
  ]
}
```

- `error` is one of `invalid_request` (the JSON or its shape), `invalid_document`, `unsupported_feature`, `invalid_resource`, or `limit_exceeded`. The middle three mirror `Pdf.Error`.
- Each diagnostic mirrors roc-pdf's `Conformance.Diagnostic` record: `code`, `feature`, `stage`, `message`, `details`, `clause_references` and `requirement_ids`. `truncated` mirrors the batch's truncation flag.
- Decoding failures use the same shape with `wire.*` feature names.
- `path` is a JSON Pointer into the request. Decoder errors always have one. For package diagnostics, `Diagnostics.roc` translates the authored path roc-pdf reports, such as `contents[0].table.body_rows[0].cells[0]`, by prefixing `/document` and dropping segments that name a variant. The original stays in `details`.
- The translator has one test per path form that roc-pdf's own tests assert. A path it cannot translate yields a diagnostic without `path`, never a guessed one.

**Versioning.** `schema` is an integer. A module accepts exactly the schema versions it was built for and rejects the rest. Adding an optional field or a new tag does not bump it; removing or changing the meaning of anything does.

## Glue spec

`glue/BindingsGlue.roc` is a Roc application on the compiler's built-in glue platform that turns the type table for `Wire.roc` into four generated files.

What a glue spec receives, confirmed by reading `src/glue` in the Roc compiler checkout on 2026-11-28:

- The spec implements `make_glue : List(Types) -> Try(List(File), Str)` and returns files as name and content pairs.
- The input is a type table. Each entry has a `TypeRepr`: `RocRecord` with a name and named fields, `RocTagUnion` with a name and named tags with payload type ids, `RocList` and `RocBox` with an element type id, and the scalars.
- Field names, tag names and type names are present. Layout facts are also present and this spec ignores them, apart from skipping fields marked `is_padding`.
- A type is in the table only if it is reachable from a signature in the platform's `provides` or `hosted` entries.
- Rows that describe the same type share a `shape_id`. The spec emits one declaration per shape.
- Run it with `roc glue <spec> <output dir> <platform main.roc>`; `scripts/regenerate.py` does. The compiler ships `CGlue.roc`, `ZigGlue.roc` and `RustGlue.roc` as worked examples of walking the table.

Naming facts the spec must handle, observed by running `DebugGlue.roc` over a sample `Wire.roc`:

- Nominal types carry their qualified name, such as `Wire.Block`. Strip the `Wire.` prefix for generated names.
- A record written as a tag payload has `anonymous: True` and a name like `__AnonStruct_bb4c170b4eb0b433`. Name it after the tag that carries it.
- The optional-field union arrives named `SetOrUnset`, once per payload type, each with its own `shape_id`.
- Tags arrive sorted by name, but record fields arrive in layout order (by alignment, then name), not sorted. The spec sorts both by name, and the JSON Schema and generated types list them in that order.

Reachability drives one design choice. The shipping platform's entrypoint takes bytes, so the wire types do not appear in it. `shim/platform/schema-root.roc` is a second, glue-only platform file that is never built into a module. It provides one function whose signature is `Wire.Request -> Wire.Response`, which makes every wire type reachable.

Generated files:

| File | Contents | Consumed by |
| --- | --- | --- |
| `schema/roc-pdf.schema.json` | JSON Schema for the request and the response | Users, editors, tests |
| `shim/app/WireDecode.roc` | Roc functions from a parsed JSON value to each wire type, tracking the JSON Pointer path and returning `wire.*` diagnostics | The shim app |
| `npm/src/generated/types.ts` | A TypeScript type per wire type and a constructor function per block, inline and cell variant | The npm package |
| `python/src/roc_pdf/_generated.py` | A frozen keyword-only dataclass per record, an enum or union per tag union, and `to_json` | The Python package |

Requirements on the spec:

- **One traversal, four emitters.** `build_model` in `glue/BindingsGlue.roc` is the one intermediate model (see [contributing.md](contributing.md#glue-spec)), and the decoder emitter exists. Add the schema, TypeScript and Python emitters beside it, and add each new file to `BINDINGS_FILES` in `scripts/regenerate.py`.
- **Deterministic output.** Emit types in a stable order derived from the table so regeneration is byte-stable.
- **Fail loudly.** A wire type that breaks a rule from the wire-types section (a function, a `Box`, a type parameter, a float or a 128-bit integer) makes the spec return `Err` with the type name. It never emits a best guess. `U64` and `I64` are allowed.
- **Tested as Roc.** The spec has top-level `expect` tests on a small fixture table, run with `roc test`.

The constructor functions give the idiomatic feel in each language. Hand-written code in the wrappers stays limited to loading the module, calling it, and mapping errors.

## WASM module

The platform, the exports and the WP0 host are described in [contributing.md](contributing.md#module-abi). What WP5 adds:

- **Memory cap semantics.** Decide whether request buffers count against `max_memory_bytes` (today they do), and how a wrapper tells a cap trap from any other trap, for example by reading a host-owned "last trap reason" export after the trap.
- **Limits outside the JSON.** See the open design point in the JSON format section.
- **Leak assertion.** `rp_reset` traps on live allocations only in a debug or safe host build; add such a build to the test harness.

**Instance lifecycle, owned by the wrappers.**

1. Compile the module once per process and cache it.
2. Create an instance, render, copy the result out, call `rp_reset`.
3. Reuse the instance for the next call unless its linear memory has grown past a reuse threshold, because WebAssembly memory never shrinks. Past the threshold, drop the instance and create a new one.
4. After any trap, drop the instance. Report a memory-cap trap as `limit_exceeded` and any other trap as an internal error that asks the user to file a bug.

**Build facts.** `--opt=speed` renders about eight times faster than `--opt=size` at the same module size. The WP0 module is 19,490,859 bytes and builds in about two minutes. The 4 GB address space of `wasm32` is an accepted ceiling; document it as a limit of the bindings.

## npm package

The npm package is an ES module with bundled types, no runtime dependencies, and the `.wasm` file shipped inside it.

```ts
import { render, document, title, paragraph, table, row, cell, headerCell } from "roc-pdf";

const doc = document({
  language: "en-AU",
  title: "Tax invoice HF-2026-0417",
  contents: [
    title("Tax invoice HF-2026-0417"),
    paragraph("Harbour & Finch Pty Ltd"),
  ],
});

const pdf: Uint8Array = await render(doc, {
  profile: "accessible_archive",
  resources: { "invoice.xml": xmlBytes },
});
```

API surface:

- `render(document, options?) => Promise<Uint8Array>` loads the module on first use.
- `init(source?)` loads the module explicitly, optionally from a caller-supplied URL, `Response` or `WebAssembly.Module`. After it resolves, `renderSync` is available.
- `renderJson(json, resources?, options?)` accepts a request the caller serialised, for users who generate the JSON elsewhere.
- Errors are `PdfDiagnosticsError` (with `.error` and `.diagnostics`), `PdfLimitError`, and `PdfInternalError`.
- Constructor names are the camelCase form of the wire tag names, generated. Strings are accepted wherever a list of inline content is expected.

Packaging requirements:

- **Targets.** Node 20 and later, current evergreen browsers, Deno and Bun. Each is a CI job that renders the corpus and compares hashes.
- **Loading.** Node reads the file beside the module. Browsers and bundlers resolve it with `new URL("./roc_pdf.wasm", import.meta.url)`. Runtimes that forbid compiling bytes at run time, such as some edge workers, pass a precompiled module to `init`.
- **Blocking.** A render blocks the thread it runs on. The user guide recommends a Worker in browsers and shows the few lines needed; the package does not spawn one itself.
- **Types.** `src/generated/types.ts` is generated. The hand-written files are the loader, `render`, and the error classes.
- **Tests.** Corpus hash equality, each error class, each limit with and without an override, instance reuse and replacement after a trap, and a type-level test that the examples compile under `strict`.
- **Name.** Confirm that `roc-pdf` is the working name. Checking availability on npm belongs to the publishing follow-up.

## Python package

The Python package is a pure-Python wheel that carries the `.wasm` file and runs it with `wasmtime`.

```python
import roc_pdf as pdf

doc = pdf.Document(
    language="en-AU",
    title="Tax invoice HF-2026-0417",
    contents=[
        pdf.title("Tax invoice HF-2026-0417"),
        pdf.paragraph("Harbour & Finch Pty Ltd"),
    ],
)

data: bytes = pdf.render(
    doc,
    profile="accessible_archive",
    resources={"invoice.xml": xml_bytes},
)
```

API surface:

- `render(document, *, resources=None, **options) -> bytes`.
- `render_json(json, *, resources=None, **options) -> bytes` for callers who build the JSON themselves.
- Exceptions: `PdfDiagnosticsError` (with `.error` and `.diagnostics`, each a small dataclass), `PdfLimitError`, `PdfInternalError`, all under `PdfError`.
- Generated dataclasses are frozen, keyword-only and fully annotated, and the package ships `py.typed`.

Packaging requirements:

- **One wheel.** Tag it `py3-none-any`. The only platform-specific code is `wasmtime`, which publishes its own wheels.
- **Runtime.** Use `wasmtime` because it compiles to native code. Do not offer an interpreter-only runtime as a fallback; a silent tenfold slowdown is worse than a clear install error on an unsupported platform.
- **Cold start.** wasmtime took 1.5 s to compile the 20 MB module on an Apple Silicon laptop, where Node took about 10 ms. Enable wasmtime's on-disk compilation cache by default, with an option to disable it.
- **Concurrency.** A wasmtime store is not shared across threads. Keep one instance per thread, created lazily. Check whether the wasmtime call releases the GIL and document the result; if it does not, recommend processes for parallel rendering.
- **Versions.** Support the CPython versions that are not end-of-life at release time.
- **Tests.** The same corpus and the same cases as the npm package, run on Linux, macOS and Windows.
- **Name.** Confirm that `roc-pdf` is the working name. Checking availability on PyPI belongs to the publishing follow-up.

## Testing and evidence

The central check is byte equality: for every corpus document, the module's output must equal what native roc-pdf produces for the same document and options.

- **Corpus.** Each entry under `corpus/` holds `request.json`, a `resources/` directory, and `expected.sha256`. Start with five roc-pdf examples that together cover tables, images, fonts, associated files and a non-Latin script, then grow toward the full example gallery.
- **Where expected hashes come from.** `native/main.roc` builds each document through the facade directly, and `scripts/test.py --suite native --update-hashes` writes the hash. For roc-pdf examples, import the example's own Roc module (such as `examples/invoice-with-data/Invoice.roc`) rather than retyping it. The JSON is therefore checked against an independent construction of the document, not against itself.
- **Cross-runtime equality.** Node, a headless browser, Deno, Bun, and Python on three operating systems each render the corpus and compare against the same hash files.
- **Rejection tests.** One case per `wire.*` code: unknown field, duplicate key, wrong type, missing required field, unknown tag, number out of range, unsupported schema, missing resource, unreferenced resource. Each asserts the code and the JSON Pointer path.
- **Limits.** For each limit in the JSON format section, one test exhausts the default and one succeeds with an override.
- **Fuzzing.** A fuzz target feeds arbitrary bytes to the JSON parser and decoder, and a second feeds structurally valid requests to the full render. The invariant is that every input ends in a PDF, a diagnostics response or a limit, never a crash. Seed it from the corpus.
- **Mapping coverage.** A test asserts that every tag of every wire union appears in at least one corpus document or rejection test.
- **Generation drift.** CI regenerates the four files and fails on any diff.
- **Scaling.** Render a small and a large generated document of the same shape and record JSON parse work and peak live bytes. The purpose is to catch super-linear decoding, not to meet a number.
- **Memory hygiene.** After `rp_reset` the host reports zero live allocations for every corpus document.

Independent validators such as veraPDF stay optional local tools, as they are in roc-pdf. Byte equality with the package means its conformance evidence carries over without repeating it here.

## Release and versioning

Three version numbers exist, and each wrapper release bundles one exact module, so they can never be mismatched at run time.

| Version | Changes when | Visible as |
| --- | --- | --- |
| Schema version (integer) | A request that used to be valid stops being valid or changes meaning | The `schema` field |
| Module ABI version (integer) | An export is added, removed or changes signature | `rp_abi_version()` |
| Package version (semver, shared by npm and PyPI) | Any release | The registries |

- **Pre-1.0.** Stay on `0.x` while roc-pdf's facade is on `0.x`, and label the bindings experimental in both READMEs.
- **Traceability.** Each package exposes the roc-pdf version, the Roc compiler version and the module's SHA-256 through a `versions()` call.
- **Updating roc-pdf.** Changing the pinned bundle is a normal change: update the pin, fix `ToDocument.roc` until it compiles, extend the wire types for new capabilities, regenerate, and refresh the expected hashes with an explanation of why bytes changed.
- **Publishing.** Out of scope for this work. CI builds the module once and produces the npm tarball and the Python wheel from it as downloadable artifacts. Registry publishing, with npm provenance and PyPI trusted publishing, is the follow-up.
- **Release notes.** Describe user-visible changes and migration only, and link to the roc-pdf release notes for changes in output.
- **Licences.** Ship the roc-pdf licence and the licences of any fonts or ICC profiles embedded in the module inside both packages.

## Work packages

Ten packages. WP0 (walking skeleton) and WP1 (repository and build) are done; their results are described in [contributing.md](contributing.md).

| WP | Outcome | Depends on | Can run beside |
| --- | --- | --- | --- |
| 2 | Facade inventory, complete wire types, `ToDocument.roc`, limits |  | 3, 4 |
| 3 | Bounded JSON parser and diagnostics encoding |  | 2, 4 |
| 4 | Glue spec: schema emitter, complete decoder emitter, spec tests |  | 2, 3 |
| 5 | Zig host: full ABI, memory cap, lifecycle | 2, 3, 4 |  |
| 6 | Corpus, native hash generator, fuzz targets | 5 | 7, 8 |
| 7 | TypeScript emitter and npm package | 5 | 6, 8 |
| 8 | Python emitter and Python package | 5 | 6, 7 |
| 9 | User guide and release-ready package artifacts | 6, 7, 8 |  |

Every agent reads this document, roc-pdf's `AGENTS.md` and `docs/architecture.adoc`, and the Roc compiler's `src/glue/README.md` before starting. Roc code follows the same rules as roc-pdf: current syntax, uniquely owned accumulators, finite limits with overrides, no silent fallback.

### WP2: wire types and mapping

Files owned: `shim/platform/Wire.roc`, `shim/app/ToDocument.roc`, the coverage list, and the matching documents in `native/` and `corpus/`. Regenerate after changing `Wire.roc`; WP4 owns the emitters.

- Inventory every public item of the `Pdf` facade and its options from the pinned roc-pdf sources and manual. Record each as covered, deferred or excluded, with a reason, in a coverage list beside `ToDocument.roc`.
- Write `Wire.roc` under the wire-type rules and `ToDocument.roc` over it.
- Define the shim limits, choose defaults, and thread the facade's own limits through `options`.
- Done when `roc check` passes, the coverage list has no unexplained gap, and `roc test` covers each mapping function with at least one `expect`.

### WP3: JSON parser and diagnostics

Files owned: `shim/app/JsonTree.roc` and `shim/app/Diagnostics.roc`. Keep `JsonTree.Value`, `Member`, `Limits`, `Error` and `parse`, which the decoder depends on, and the `Diagnostics` functions `main.roc` calls. The WP0 parser is strict and bounded but checks duplicate keys in O(n²) per object, and `pdf_error` does not yet translate package paths to JSON Pointers.

- Implement or vendor a pure Roc JSON parser that produces a value tree with byte offsets, enforces the three JSON limits, rejects duplicate keys and invalid UTF-8, and keeps number text exact.
- Implement `Diagnostics.roc`, which encodes decoder errors and `Pdf.Error` values as the response JSON.
- Done when the parser passes a standard JSON conformance suite for accept and reject cases, and scaling evidence shows linear work in input size.

### WP4: glue spec, schema and decoder

Files owned: `glue/BindingsGlue.roc`, `shim/app/Decode.roc` and `BINDINGS_FILES` in `scripts/regenerate.py`. The model, the decoder emitter and a few fixture `expect` tests exist.

- Add the JSON Schema emitter (`schema/roc-pdf.schema.json`) and complete the decoder: `Dec` (no `Decode.dec` exists yet, so a `Dec` wire field fails to compile, loudly) and `expect` tests on a fixture table for every rule.
- The generated decoder reports the first error per object with its JSON Pointer, and checks every rule in the strictness paragraph.
- Done when the generated decoder compiles, round-trips the WP0 documents, the generated schema validates the same documents in an off-the-shelf validator, and the spec's `expect` tests pass.

### WP5: host

Files owned: `shim/host/host.zig` and the module ABI section of `docs/contributing.md`. The seven exports, the counting allocator, the cap and zero-copy input exist; the WASM module section lists what remains.

- Implement the seven exports, the counting allocator and memory cap, zero-copy input through the generated list allocator, and the debug-build leak assertion.
- Done when a raw WebAssembly test harness, using no wrapper, renders a document, receives diagnostics for a bad one, hits the memory cap as a trap, and reuses an instance for 1,000 renders with stable memory.

### WP6: corpus and fuzzing

- Extend `native/main.roc` and `corpus/` to the first five roc-pdf examples, then grow `corpus/rejections.json` and add the limit cases shared by both wrappers.
- Add the two fuzz targets and a short CI fuzz run.
- Done when the corpus passes against the raw harness and the mapping-coverage test passes.

### WP7: npm package

- Add the TypeScript emitter to the glue spec, then the loader, `render`, `renderSync`, `renderJson`, `init` and the error classes.
- Done when the corpus, rejection and limit tests pass on Node, a headless browser, Deno and Bun, and `npm pack` output contains only the intended files.

### WP8: Python package

- Add the Python emitter to the glue spec, then the loader, `render`, `render_json`, the exceptions, per-thread instances and the compilation cache.
- Done when the same tests pass on Linux, macOS and Windows across the supported CPython versions, and a type checker accepts the examples in strict mode.

### WP9: documentation and release readiness

- Write a task-oriented user guide per language: install, first document, tables, images and fonts, profiles, errors, limits, running in a worker or across processes.
- Include the JSON Schema and a generated reference of every type in the documentation.
- Set up tag-driven publishing and cut `0.1.0` of both packages.
- Done when a fresh machine can follow each guide to a rendered PDF using only packages installed from the CI artifacts. Nothing is published.

### After this work

First, once approved, publishing to npm and PyPI. Then, in rough priority order: moving the packaged font families out of the module to cut its size, chunked output over `Pdf.to_chunks`, `Pdf.measure_custom_content` and custom blocks, a command-line renderer built from the same shim for other languages, and widening the corpus to the whole example gallery.

## Evidence behind the design

Every question that could have changed the design was settled on 2026-11-28 by experiment or by reading the sources, using the installed Roc compiler (0.1.0-RC2), Zig 0.17.1, Node 23.9 and wasmtime 41.

| Question | Finding | Decision |
| --- | --- | --- |
| Does a custom glue spec see names, or only layouts? | Ran the compiler's `DebugGlue.roc` over a sample `Wire.roc`. Nominal types arrive as `Wire.Block`, `Wire.Table`, with every field and tag name | Generate all four files from the type table |
| Does a union that contains itself through `List` need a `Box`? | No. `Wire.Block` holding `List(List(Block))` and `Wire.Inline` holding `List(Inline)` both appear as ordinary list entries pointing back at the union | Recursion through `List`; `Box` stays banned in wire types |
| Is the `[Set(T), Unset]` convention recognisable? | Yes. It arrives as a union named `SetOrUnset` with both tag names, for `U16`, `U32` and enum payloads alike | Keep the convention |
| What happens to structural types? | A record written as a tag payload arrives as `__AnonStruct_<hash>` with `anonymous: True`. A structural union such as `[Start, End]` gets the synthetic name `EndOrStart` | Allow anonymous records only as tag payloads; require every other type to be nominal |
| Is source order available? | No. Tags arrive sorted by name and fields in layout order, neither in declaration order | Generated constructors take named arguments; positional shorthand only for single-field payloads |
| Can a glue-only platform make the wire types reachable? | Yes. A platform with `targets: {}` and one provided function of type `Wire.Request -> Wire.Response` put all 11 nominal wire types in the table | Keep `glue/schema-root.roc` separate from the shipping platform |
| Can the host hand Roc a caller-filled buffer without copying? | The compiler's ZigGlue output includes `RocList(T).allocate(length, roc_host)` | `rp_alloc` allocates a Roc list and returns its data pointer |
| Does roc-pdf build to `wasm32` and run? | Yes, on the compiler's own `test/wasm/platform` host. A 200-row tagged table under the accessible archive profile rendered a 43 KB PDF in Node | Proceed; use that host as the starting point |
| Which optimisation mode? | `--opt=speed` renders the document in 30 to 67 ms warm and 166 ms on the first call. `--opt=size` takes about 525 ms and is not smaller | Build with `--opt=speed`. The build takes about 2 minutes |
| How large is the module? | 19.9 MB raw, 7.0 MB gzipped, 5.0 MB with Brotli. Code is 3.4 MB; 16.4 MB is data, mostly the packaged font families and Unicode tables | Accept for this work. Moving packaged fonts out of the module into resources is the size lever, listed as follow-up |
| How much memory, and does it leak? | Linear memory peaked at 28 MB for that document. Allocations and deallocations balanced exactly (100,908 each) over six renders in one instance | Reuse instances; default `max_memory_bytes` is chosen in WP2 against the corpus |
| Is Python cold start acceptable? | `wasmtime compile` took 1.5 s wall time for the module. Node compiled it in about 10 ms | wasmtime's on-disk compilation cache is on by default |
| Is the default stack enough? | The 8 MB default handled the test document | Keep the default, set it explicitly, and add a deep-nesting corpus case bounded by `max_json_depth` |
| Can package diagnostics point into the caller's JSON? | Yes. roc-pdf diagnostics carry authored paths in `details`, such as `contents[2].inlines[1]` and `contents[0].table.body_rows[0].cells[0]`, plus a code, feature, stage and clause references | Wire field names reuse the package's path segment names, and the shim translates each path to a JSON Pointer |

WP0 repeated the end-to-end path on the pinned nightly and confirmed byte equality with a native build from Node and Python.

Assumptions made so work can proceed, each cheap to change:

- **Licence.** The bindings repository uses UPL-1.0, the same as roc-pdf.
- **Names.** `roc-pdf` on npm and `roc_pdf` as the Python import name are working names until the publishing follow-up.
- **Toolchain drift.** The Roc compiler and the glue input schema are pre-1.0. The pins file and the generation drift check turn any change into one deliberate update.
- **Facade drift.** roc-pdf is on `0.x`. `ToDocument.roc` failing to compile is the intended alarm, and the schema version absorbs breaking changes.

## Handoff notes

Everything an implementing agent needs that is not in the sections above.

### State of this repository

WP0 and WP1 are done. `corpus/skeleton` renders from Node and Python through
the glue-generated decoder, byte-identical to the native facade build.
Toolchain, commands and CI are in [contributing.md](contributing.md). The
toolchain table below describes the evidence runs only; `pins.json` is the
pin.

### Sources to read

| What | Where |
| --- | --- |
| roc-pdf package, at release 0.5.0 | `github.com/lukewilliamboswell/roc-pdf`, directory `package/` |
| roc-pdf rules for Roc code | `AGENTS.md` in that repository |
| roc-pdf architecture and facade contract | `docs/architecture.adoc`, sections "Public architectural boundary" and "Pure output and chunked delivery" |
| Facade functions and options | `package/Pdf.roc` |
| Diagnostic record, batch and resource limits | `package/Conformance.roc` (`Diagnostic`, `DiagnosticBatch`, `ResourcePolicy`) |
| Diagnostic path forms to translate | `package/Pdf.roc` (`leaf_path`, `column_block_path`, `fixed_page_path`) and the `rejects(...)` assertions under `tests/` |
| Example documents for the corpus | `examples/*/`; several expose the document as a Roc package module, for example `examples/invoice-with-data/Invoice.roc` |
| Glue contract | `src/glue/README.md` in `github.com/roc-lang/roc` |
| Glue input types | `src/glue/platform/*.roc` (`TypeRepr`, `RecordRepr`, `TagUnionRepr`, `TypeTable`) |
| Worked glue specs | `src/glue/src/ZigGlue.roc`, `CGlue.roc`, `RustGlue.roc`, `DebugGlue.roc` |
| A working `wasm32` platform and host | `test/wasm/platform/` in the Roc repository |
| `wasm32` target options (`exports`, `maximum_memory`, `initial_memory`) | `src/compile/targets_config.zig` in the Roc repository |

The Roc compiler checkout used was at commit `3ff191391f` (2026-11-19).

### Recipe: inspect the type table for wire types

```sh
roc glue $ROC_SRC/src/glue/src/DebugGlue.roc out shim/platform/schema-root.roc   # prints the type table
```

A structural record outside a tag payload arrives as `__AnonStruct_<hash>`
with `anonymous: True`, and a structural union such as `[Start, End]` as
`EndOrStart`; the spec rejects both.

### Things that will trip you up

- **Compile-time evaluation.** Any Roc value that does not depend on run-time
  input is evaluated at build time. Tests and benchmarks need run-time input.
- **Roc syntax.** roc-pdf and this repository use current Roc syntax (`:=`
  nominal types, type modules, `var $x`, `match`, `Try`). Do not rewrite it to
  older forms. `List.range` does not exist; use a `while` loop.
- **Hosted calls take `{}`.** A hosted function of type `{} => Str` is called
  as `f!({})`.
- **Accumulators.** Follow roc-pdf's `AGENTS.md` rules on uniquely owned
  accumulators in the JSON parser and decoder; violating them turns linear work
  into quadratic copying.
- **Generated files.** Never edit `WireDecode.roc`, `roc_platform_abi.zig`,
  `types.ts`, `_generated.py` or the schema by hand. Change `Wire.roc` or the
  glue spec and run `scripts/regenerate.py`.
- **`roc build` succeeds with errors.** It prints problems, exits 0 and
  writes a binary that crashes at the faulty code. The scripts fail on Roc's
  problem summary instead.
- **Derived equality.** A nominal type compared with `==`, including in an
  `expect`, needs `.{ is_eq : _ }`.
- **basic-cli arguments.** `main!` receives the arguments without the
  program name, as `OsStr`.

### Order of work

WP2, WP3 and WP4 can run in parallel now, and after WP5 so can WP6, WP7 and
WP8. Publishing to npm and PyPI is not part of this
work and needs the owner's approval.
