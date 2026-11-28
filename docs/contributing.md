# Contributing

How the bindings are built, what each part owns, and the rules that keep the
generated API, the WebAssembly module and native roc-pdf in agreement. Why
they are built this way, the versioning rules and the roadmap are in
[design.md](design.md). The user guides are the package READMEs,
[npm/README.md](../npm/README.md) and [python/README.md](../python/README.md).

## Toolchain and pins

`pins.json` is the one record of every external version:

| Pin | Use |
| --- | --- |
| `roc.nightly`, `roc.commit` | The Roc compiler. Always the compiler pinned by the wrapped roc-pdf release (its `.roc-version`). |
| `roc.zig_glue` | The compiler's own `src/glue/src/ZigGlue.roc` at that commit, fetched by URL and SHA-256. The pinned nightly archive does not ship it. |
| `zig.version`, `zig.downloads` | Zig for the host, with the SHA-256 of each archive CI installs. |
| `roc_pdf` | The roc-pdf bundle URL, version and SHA-256. The URL's own name is Roc's content hash; the SHA-256 is checked by `scripts/build.py`. |
| `roc_parser` | The roc-parser bundle, whose `JsonValue` parses the request JSON; URL, version and SHA-256, checked the same way. |
| `basic_cli` | The platform of the native reference renderer. |
| `wasmtime` | The supported range of the Python `wasmtime` package. |
| `jsonschema` | The Python validator the `schema` and `python` test suites check the generated JSON Schema with. |
| `python_tools` | The exact `build`, `hatchling`, `mypy` and `pytest` that build the wheel and run the `pypkg` suite. |

The scripts use `$ROC` or `roc` on `PATH`, and `$ZIG` or `zig` on `PATH`, and
refuse a compiler whose version differs from the pin. The package URLs in
`shim/app/main.roc` and `native/main.roc` must equal the pinned ones.

Local setup:

```sh
export ROC=/path/to/roc_nightly-<platform>-<pinned date-sha>/roc
python3 -m venv .venv && .venv/bin/pip install "wasmtime>=51,<52" "jsonschema>=4.23,<5"
.venv/bin/pip install build==1.6.1 hatchling==1.33.0 mypy==2.4.1 pytest==9.2.0   # pypkg suite
```

## Commands

| Command | What it does |
| --- | --- |
| `python3 scripts/build.py` | From a clean checkout: checks the pins and generated files, compiles `shim/host/host.zig` to `shim/platform/targets/wasm32/host.wasm`, builds `dist/roc_pdf.wasm` (about two minutes) and writes its `.sha256`. |
| `python3 scripts/build.py --debug-host` | Builds the same app on a safety-checked host (Zig `-O safe`, whose `rp_reset` traps on a live allocation) into `build/debug/roc_pdf.wasm`, and the probe app `shim/probe/main.roc` into `build/debug/probe.wasm`. Never shipped. |
| `python3 scripts/regenerate.py` | Rewrites every generated file. `--check` fails, with a diff, if any is stale. Output is byte-stable. |
| `python3 scripts/test.py` | Runs every suite: `roc` (Roc tests, checks, drift), `native` (native renders against `corpus/*/expected.sha256`), `node` and `python` (the built module through the raw ABI), `schema` (the generated JSON Schema against the corpus), `coverage` ([mapping coverage](#mapping-coverage)), `fuzz` (the [short fuzz run](#fuzzing)), `host` (the raw ABI tests on the `--debug-host` build and the probe), `npm` (the npm package on Node, Deno, Bun and headless Chrome; [npm package](#npm-package)), and `pypkg` (the Python package; [Python package](#python-package)). `--suite NAME` selects one; `--npm-runtime NAME` selects the npm suite's runtimes; `--renders N` sets the reuse test's renders (default 1,000); `--update-hashes` rewrites the expected hashes from the native renderer; `--wheel PATH` makes `pypkg` test that wheel instead of building one. |
| `python3 scripts/wire_coverage.py [--list]` | The mapping coverage check alone; `--list` prints every union tag, enum value and optional field with the first case that uses it. |
| `.venv/bin/python fuzz/fuzz.py --module <wasm> --ci` | The short deterministic fuzz run; `--seconds N`, `--reproduce FILE` and `--minimize FILE` are in [Fuzzing](#fuzzing). |
| `python3 python/build_wheel.py [--module dist/roc_pdf.wasm] [--out build/python/dist]` | Builds the Python wheel around an already built module and checks its files. Needs `build` and `hatchling` from `python_tools`. |
| `python3 scripts/install_zig.py` | Downloads and verifies the pinned Zig (used by CI). |
| `node scripts/raw_render.mjs <wasm> <request.json> <out> [--limit name=value ...] [name=path \| name=zeros:N ...]` | Renders one request from Node with no wrapper. Exit 0: PDF, 3: diagnostics, 4: memory-cap trap, 5: any other trap (by `rp_last_trap`). |
| `.venv/bin/python scripts/raw_render.py <wasm> <request.json> <out> [...]` | The same from Python with wasmtime. |
| `node scripts/raw_abi.mjs --module <wasm> --skeleton corpus/skeleton [--renders N] [--probe <wasm>]` | The raw ABI test from Node ([Module ABI](#tests)); `.venv/bin/python scripts/raw_abi.py` takes the same arguments. |
| `npm ci && node scripts/build.mjs [--module <wasm>]` (in `npm/`) | Builds the npm package into `npm/dist` around an already built module ([npm package](#npm-package)); `npm pack` then writes the tarball. |
| `python3 scripts/fresh_install_check.py --tarball <tgz> --wheel <whl> [--record FILE]` | Installs the two packages in a clean scratch directory and follows the guides ([Releases](#releases)). |

Run the python, pypkg and schema suites with an interpreter that has the
packages above: `.venv/bin/python scripts/test.py --suite python --suite pypkg --suite schema`.

`roc build` and `roc check` can print errors and still exit 0 and write a
binary. The scripts read Roc's problem summary and fail on any error or
warning.

## Continuous integration

`.github/workflows/ci.yml`:

- `build` (Linux) installs the pinned Roc and Zig, runs `scripts/build.py`
  and `scripts/test.py --suite roc --suite schema`, and uploads
  `dist/roc_pdf.wasm` as the artifact `roc_pdf-wasm`. It then runs
  `scripts/build.py --debug-host` and `scripts/test.py --suite host`; the
  checked build is tested there and never uploaded.
- `native` (Linux) checks the corpus hashes against the native renderer.
- `node` and `python` (Linux, macOS, Windows; Python 3.11 and 3.14) download
  that artifact, render the corpus, rejection and limit cases, and run the
  raw ABI test. They never rebuild the module. The python jobs also validate every rejection response
  against the generated JSON Schema.
- `fuzz` (Linux) downloads the same artifact and runs the `coverage` and
  `fuzz` suites. On a failure it uploads the fuzzer's reproducers as the
  artifact `fuzz-findings`.
- `npm` (Linux, macOS, Windows; Node 22 and 24) and `npm-runtimes` (Linux;
  Deno, Bun and the runner's Google Chrome, headless) download the same
  artifact and run `scripts/test.py --suite npm` with one `--npm-runtime`
  each: they build the package around the module, type-check it, check the
  `npm pack` contents and run the package suite. The Deno and Bun versions
  are set in the workflow, as the Node and Python versions are.
- `npm-tarball` (Linux) builds the npm package around that artifact and
  uploads its `npm pack` tarball as `roc-pdf-npm`.
- `python-wheel` (Linux) builds the wheel around that artifact with
  `python/build_wheel.py` and uploads it as `roc_pdf-wheel`.
- `python-package` (Linux, macOS, Windows; every CPython that is not at end
  of life, 3.11 to 3.15) downloads the module and the wheel and runs
  `scripts/test.py --suite pypkg --wheel` on them. It never rebuilds either.

## Repository layout

| Path | Contents | Owner |
| --- | --- | --- |
| `shim/platform/main.roc` | Shipping platform: requires `render`, targets `wasm32`, lists the exports | hand-written |
| `shim/platform/Wire.roc` | Wire types, the single definition of the format | hand-written |
| `shim/platform/Abi.roc` | `Resource`, `Limits` and `Outcome`, the values that cross the host boundary | hand-written |
| `shim/platform/schema-root.roc` | Glue-only platform that makes every wire type reachable | hand-written |
| `shim/app/main.roc` | The render entrypoint: resource limits, parse, schema check, decode, map, prepare, emit | hand-written |
| `shim/app/Limits.roc` | The shim limits' defaults, and their selection from the `rp_render` arguments | hand-written |
| `shim/app/RequestJson.roc` | The request parsed by roc-parser's `JsonValue` under the JSON limits, with errors located by offset and JSON Pointer | hand-written |
| `shim/app/Decode.roc` | Runtime of the generated decoder: shape checks over `JsonValue` with JSON Pointer paths | hand-written |
| `shim/app/WireDecode.roc` | JSON value to wire values | GENERATED by `glue/BindingsGlue.roc` |
| `schema/roc-pdf.schema.json` | JSON Schema (Draft 2020-12) for the request and the response | GENERATED by `glue/BindingsGlue.roc` |
| `shim/app/ToDocument.roc` | Wire values to `Pdf.*` constructors; resource and face lookups ([wire-format.md](wire-format.md)) | hand-written |
| `shim/app/FACADE_COVERAGE.md` | Every public facade item: covered, deferred or excluded, and why | hand-written |
| `shim/app/Diagnostics.roc` | Rejections as `Wire.Response`, path translation, and their JSON encoding | hand-written |
| `shim/host/host.zig` | Exports, call protocol, trap kinds, counting allocator, memory cap | hand-written |
| `shim/probe/main.roc` | Probe app on the shipping platform for the host tests: `crash`, `dbg`, `expect`, allocation, resources | hand-written |
| `shim/host/roc_platform_abi.zig` | Roc ABI types and ownership helpers | GENERATED by the compiler's `ZigGlue.roc` |
| `glue/BindingsGlue.roc` | The bindings glue spec | hand-written |
| `native/` | Native reference renderer on basic-cli; builds each corpus document through the facade ([The corpus](#the-corpus)) | hand-written; `native/examples/*/*.roc` copied from roc-pdf |
| `python/pyproject.toml`, `python/README.md` | The Python package's metadata and its user README | hand-written |
| `python/src/roc_pdf/_generated.py` | Python types, encoders and constructors | GENERATED by `glue/BindingsGlue.roc` |
| `python/src/roc_pdf/_wire.py` | Runtime of the generated encoders: leaf and shape checks, the JSON writer | hand-written |
| `python/src/roc_pdf/_render.py`, `_errors.py`, `__init__.py` | Loading the module, instances, `render`, the exceptions | hand-written |
| `python/build_wheel.py` | Stages and builds the wheel around a built module, and checks its files | hand-written |
| `python/tests/` | The pytest suite `pypkg` runs against the installed wheel; `bench_threads.py` measures thread scaling | hand-written |
| `corpus/<name>/` | One document: `request.json`, optional `resources/` and `limits.json`, `expected.sha256`, `provenance.json`, and the licences of its resources | hand-written; hashes from `test.py --update-hashes` |
| `corpus/rejections.json` | Rejection cases: `request` (or `request_base64` for bytes that are not UTF-8), optional `resources` (name to base64), expected `error`, `feature`, `path` (absent: no path), optionally `offset`, and optionally a `schema` verdict | hand-written |
| `corpus/acceptances.json` | Requests written differently from `corpus/skeleton/request.json` (escapes, an exact U64) that must render its PDF exactly | hand-written |
| `corpus/limits.json` | Limit cases: a generated request, resources and limits, and the expected outcome | hand-written |
| `fuzz/fuzz.py` | The two fuzz targets, the reproducer format, `--reproduce` and `--minimize` | hand-written |
| `fuzz/known.json`, `fuzz/known/` | Known roc-pdf defects the fuzzer meets, each with a minimized reproducer | hand-written |
| `scripts/` | build, regenerate, test, toolchain helpers, raw harnesses (`raw_render.*` render one request, `raw_abi.*` test the ABI), `wire_coverage.py` (mapping coverage), `wire_schema.py` (the schema validators) | hand-written |
| `npm/src/generated/types.ts` | The npm package's wire types, constructors and request encoder | GENERATED by `glue/BindingsGlue.roc` |
| `npm/src/` (the rest) | The npm package's loader, render functions, options and resources, and errors | hand-written |
| `npm/scripts/build.mjs`, `npm/test/` | The package build, and its tests ([npm package](#npm-package)) | hand-written |
| `licenses/` | The licence or notice of every component compiled into the module, and `README.md` mapping each component to its file; both packages ship it ([Licences](#licences)) | copied from each component |
| `docs/reference.md` | The reference of every wire type | GENERATED by `glue/BindingsGlue.roc` |
| `docs/design.md`, `docs/releases/` | Design decisions, versions and roadmap; the release notes, one file per version | hand-written |
| `.github/workflows/release.yml`, `scripts/fresh_install_check.py` | The release workflow and its clean-install check ([Releases](#releases)) | hand-written |

Never edit a generated file. Change `Wire.roc` or the glue spec and run
`scripts/regenerate.py`.

Placement decisions:

- `schema-root.roc` lives beside `Wire.roc` because a platform can only
  expose modules from its own directory.
- A platform must `import` every module it lists in `exposes`, even one its
  own code does not use, or `roc check` reports it as not defined.
- The host is compiled with `zig build-obj` directly from `scripts/build.py`;
  there is no `build.zig`.

## Wire types

`Wire.roc` holds plain records and tag unions declared as nominal types
inside `Wire`. The glue spec enforces these rules and fails with the offending
type's name otherwise, never emitting a best guess:

- Allowed: records, tag unions, `Str`, `Bool`, `U8` to `U64`, `I8` to `I64`,
  `Dec`, and `List`. Recursion goes through `List`.
- Rejected: `Box`, functions, type parameters (a type with more than one
  shape, or an unresolved variable), floats, 128-bit integers, vectors, `{}`,
  nested or non-`Wire` nominal types, and any structural type other than the
  two forms below.
- A record written directly as a tag payload makes its union a tagged
  union (below), in which every other tag carries a record or nothing. The
  record is named after its tag, and that name must not be taken by a
  declaration or by another such payload.
- `[Set(T), Unset]` is allowed only as a record field type and makes the
  field optional in JSON. `T` is not itself `[Set(_), Unset]`.
- A union has at least one tag; a tag carries at most one payload; no two
  tags of a union have the same snake\_case name; a tag of a tagged union
  carries a record or nothing, never another single value (wrap it in a
  record such as `{ text : Str }`); and no record of a tagged union has a
  field named `type`.
- Field and tag order carry no meaning. The type table gives tags sorted by
  name and record fields in layout order; the spec sorts both by name.
- `Wire.roc` imports nothing.

## JSON format

The JSON is a mechanical image of the wire types:

| Wire type | JSON |
| --- | --- |
| Record | Object with the same field names; unknown fields are rejected |
| Field of type `[Set(T), Unset]` | May be omitted; never `null` |
| Union whose tags all lack payloads | The snake\_case tag name: `"accessible_archive"` |
| Tagged union: a tag carries an anonymous record (written in the tag), or every tag carries a record | An object with `"type": "<snake_case tag>"`, plus the fields of the tag's record if it has one: `{ "type": "text", "text": "a" }`, `{ "type": "page_break" }` |
| Any other union | A payload-free tag is its snake\_case name; a tag with one payload is `{ "<snake_case tag>": payload }`: `"a4"`, `{ "custom": { ... } }` |
| `List(T)` | Array |
| Integers | JSON integer text without a fraction or exponent, range-checked exactly (`-0` is 0) |
| `Dec` | Any JSON number text, converted exactly on its decimal digits, never through a float: at most 18 fractional digits (trailing zeros do not count) and within `Dec`'s range |

`schema` is checked before anything else is decoded; this module accepts
schema 1. Strict decoding rejects unknown fields, duplicate keys, wrong
types, missing required fields, unknown tags and out-of-range numbers, each
with a `wire.*` feature and a JSON Pointer `path`. After decoding,
`ToDocument.request` checks the resource table and maps the request to the
facade; its rules and failure modes are in [wire-format.md](wire-format.md).

Decoding stops at the first problem. Within an object the order is fixed:
the value is not an object; then, for a tagged union, a missing or
non-string `type`; then the first unknown key in source order;
then each field in name order, either missing or with a problem in its
value, found by the same rules recursively. Array items are decoded in
order. A number with more fractional digits than `Dec` holds is
`wire.number_out_of_range`. In a union that is neither tagged nor all
payload-free, a known tag in the wrong form (`"solid"` for a tag that
carries a payload, or `{"no_fill": 1}` for one that does not) is
`wire.wrong_type`; a name no tag has is `wire.unknown_tag`.

### The JSON parser

`RequestJson.parse` checks `max_json_bytes`, then that the input is UTF-8,
then parses it with roc-parser's `JsonValue.parse_str` under `max_json_depth`
and `max_json_items` ([limits.md](limits.md)). The parse is strict RFC 8259,
the parser's default: no byte order mark, comments or trailing commas; a
`\u` escape must not encode a lone surrogate; numbers keep their source
text; members keep their source order; and a repeated member name is an
error although RFC 8259 permits it.

Every error carries the byte offset. A JSON error also carries the JSON
Pointer of the innermost value being parsed (the member itself for a
duplicate key). roc-parser reports the offset only, so after a failed parse
`RequestJson.pointer_at` reads the pointer from the input before the
offset, which the parser has accepted. Invalid UTF-8 has an offset and no
pointer, because it is found before the input is read as JSON. A parser
result the shim's options rule out, such as a limit it does not set, is an
`internal` error with feature `wire.parser_invariant`.

The parser keeps its nesting on an explicit stack, so request depth costs no
native stack until the decoder walks the value. Parser scaling is
roc-parser's responsibility, with its own tests and fuzz targets for
quadratic behaviour; see its
[performance notes](https://github.com/lukewilliamboswell/roc-parser/blob/6.0.0/docs/json.adoc#json-performance)
and [benchmarks](https://github.com/lukewilliamboswell/roc-parser/blob/6.0.0/docs/benchmarks.adoc).
JSON conformance is roc-parser's responsibility too: its tests run
nst/JSONTestSuite's parsing cases with the decision for every
implementation-defined case recorded in its
[`scripts/json/suite.json`](https://github.com/lukewilliamboswell/roc-parser/blob/6.0.0/scripts/json/suite.json).
This repository tests what is its own code: the options it passes and the
diagnostics it builds. `corpus/rejections.json` has one case per strict-mode
choice (a comment, a trailing comma, a byte order mark, single quotes, a
leading zero, `NaN`, two top-level values), a duplicate key plain and
escaped, a lone surrogate, invalid UTF-8, nesting past the default depth and
past the ceiling, an empty body and whitespace only, each with its feature,
offset and path; `corpus/limits.json` covers the item and byte limits; and
`corpus/acceptances.json` checks that escapes decode and that number text
reaches the decoder exactly. Pinning a new roc-parser release is a normal
pin update that these cases check.

### Diagnostics

A rejection is a `Wire.Response`:
`{"error", "truncated", "diagnostics": [{"code", "feature"?, "stage"?, "path"?, "offset"?, "message", "details", "clause_references", "requirement_ids"}]}`.

- `error` is `invalid_request` (the JSON or its shape), `invalid_resource`,
  `invalid_document`, `unsupported_feature`, `limit_exceeded` or
  `internal`. `internal` is a defect in roc-pdf or the bindings, never a
  problem with the request: roc-pdf's `InternalGenerationFailure` (feature
  `pipeline.internal_generation_failure`), a batch holding any
  `internal_invariant` diagnostic, and a parser result the shim rules out.
  Its diagnostics have code `internal_invariant`. Otherwise a batch of
  package diagnostics is `limit_exceeded` when every diagnostic is
  `budget_exceeded`, `unsupported_feature` when every one is
  `feature_unavailable`, and `invalid_document` otherwise. Font resource
  errors are `invalid_resource`.
- A package diagnostic mirrors `Conformance.Diagnostic`: `code`, `feature`,
  `stage`, `message`, `details` (roc-pdf's authored paths),
  `clause_references` and `requirement_ids`. `truncated` mirrors the batch.
- Shim diagnostics have a `wire.*` feature and no `stage`. Decoder errors
  and JSON errors have a `path`; JSON errors and JSON limits also have the
  byte `offset`, and invalid UTF-8 has the `offset` alone. A shim limit's
  `details` are its name and value.
- `path` is a JSON Pointer into the request. For a package diagnostic it is
  `Diagnostics.pointer` of the first entry in `details`, resolved against the
  request JSON (parsed again on the error path, so a successful render never
  keeps the tree). `/document` is the root. Each dotted segment is a member
  name with an optional `[index]`. A name the current object has becomes a
  token. A name equal to the object's `"type"` names a tagged union's variant
  and is dropped, so `contents[0].table.body_rows[0].cells[0]` becomes
  `/document/contents/0/body_rows/0/cells/0` and
  `contents[2].inlines[1].inlines[0]` becomes
  `/document/contents/2/inlines/1/inlines/0`. An index must select an
  element. Anything else, including a pointer that would not resolve in the
  request, gives no `path`. `Diagnostics.roc` has one test per path form
  roc-pdf's tests assert. A form whose wire type does not exist yet has no
  path until it does.

## Glue spec

`glue/BindingsGlue.roc` is a Roc application on the compiler's built-in glue
platform. `scripts/regenerate.py` runs it as `roc glue glue/BindingsGlue.roc
<out dir> shim/platform/schema-root.roc`. `schema-root.roc` is a glue-only
platform, never built into a module, whose one provided function has type
`Wire.Request -> Wire.Response`: a type is in the table only if a platform
signature reaches it, and the shipping entrypoint takes bytes.

### What the type table holds

The spec implements `make_glue : List(Types) -> Try(List(File), Str)`. Each
row has a `TypeRepr` (the compiler's `src/glue/platform/TypeRepr.roc`): a
record with its name and fields, a tag union with its name and tags, `List`
or `Box` with an element type id, or a scalar. The spec reads only `repr`
and `shape_id` and ignores layout facts, apart from skipping fields marked
`is_padding`. What it relies on, observed on the pinned compiler:

- Nominal types arrive qualified, such as `Wire.Block`.
- A record written as a tag payload has `anonymous: True` and a name like
  `__AnonStruct_bb4c170b4eb0b433`. A structural union gets a synthetic name
  such as `EndOrStart`.
- `[Set(T), Unset]` arrives as a union named `SetOrUnset`, once per payload
  type.
- Rows that describe the same type share a `shape_id`.
- Tags arrive sorted by name and record fields in layout order.

The compiler's `src/glue/src/DebugGlue.roc` prints the table:
`roc glue <roc checkout>/src/glue/src/DebugGlue.roc out shim/platform/schema-root.roc`.

### The model

`build_model` reads the table once into a `Model` and applies every rule in
[Wire types](#wire-types) on the way, returning `Err` naming the type for
any break:

```roc
Model : { decls : List(Decl) }
Decl : [Record(RecordShape), Union(UnionShape)]
RecordShape : { fields : List(Field), name : Str }
UnionShape : { encoding : JsonEncoding, name : Str, tags : List(Tag) }
Field : { name : Str, optional : Bool, ty : Ty }
Tag : { json : Str, name : Str, payload : Payload }
Payload : [Fields(RecordShape), NoPayload, RecordRef(RecordShape), Value(Ty)]
JsonEncoding : [Enum, Keyed, Tagged]
Ty : { leaf : Leaf, lists : U64 }
Leaf : [Bool, Dec, Int(IntKind), Named(Str), Str]
IntKind : [I16, I32, I64, I8, U16, U32, U64, U8]
```

- `decls` holds every nominal wire type, sorted by name; fields and tags are
  sorted by name. A name is the Roc name without `Wire.`.
- `Field.optional` means the wire type was `[Set(T), Unset]`, and `ty` is `T`.
- `Ty` is a leaf inside `lists` levels of `List`. `Named` refers to a
  declaration in `decls`. `int_range : IntKind -> { max : Str, min : Str }`
  gives each integer kind's bounds as decimal text.
- `Tag.name` is the Roc tag and `Tag.json` its snake\_case JSON name.
- `Payload`: `Fields` is an anonymous record payload whose generated
  `RecordShape.name` is the tag name; `RecordRef` is a nominal record with
  its fields resolved; both occur only in `Tagged` unions. `Value` is any
  other single payload, including a nominal record in a `Keyed` union, and
  occurs only in `Keyed` unions. `NoPayload` occurs in all three.
- `JsonEncoding` is the union's row of the JSON format table: `Enum` (no tag
  has a payload); `Tagged` (some tag carries `Fields`, or every tag carries
  `Fields` or `RecordRef`; the other tags are `NoPayload`); or `Keyed`
  (otherwise; every tag is `NoPayload` or `Value`). A union with a `Fields`
  tag and a `Value` tag is an error naming the `Value` tag.
- An emitter for a language with tagged records gives a `Tagged` union one
  variant per tag: the record's fields plus the `type` discriminator, or the
  discriminator alone for `NoPayload`. A `Keyed` union is a string literal
  per `NoPayload` tag and a single-key object per `Value` tag. So a
  payload-free tag is a string in `Enum` and `Keyed` unions and an object in
  `Tagged` ones, and an emitter reads which from `encoding`, never from the
  tag.

### Emitters

Each generated file has one emitter, `emit_<file> : Model -> Try(Str, Str)`,
which returns the file's whole content. The contract:

- Read only the model. Never read `TypeRepr` rows, and never re-derive a
  rule: JSON names come from `Tag.json` and field names verbatim, optionality
  from `Field.optional`, union shapes from `JsonEncoding`, integer bounds from
  `int_range`.
- Walk `decls`, fields and tags in model order, so output is byte-stable.
- Use the shared helpers: `snake_case`, `compare_str` (byte order),
  `generated_header` and `generated_note` for the do-not-edit marker.
- Return `Err` naming the `Wire` type for anything the target language cannot
  express. Never emit a best guess.

To add an emitter: write `emit_<file>` beside the others, add its file to
the list `make_glue` returns and to `BINDINGS_FILES` in
`scripts/regenerate.py` (which fails if the two disagree), add top-level
`expect` tests on fixture tables (the `table`, `fx_record`, `fx_anon`,
`fx_union`, `fx_tag`, `fx_optional` and `fx_field_of` helpers build them),
then run `scripts/regenerate.py` and commit the output. `roc test
glue/BindingsGlue.roc` runs the spec's tests; the `roc` suite includes it.

Roc pitfalls met while writing the spec, on the pinned compiler:

- `{ name }` is a block that evaluates `name`, not a one-field record; write
  `{ name: name }`. Record shorthand works with two or more fields.
- A tag is not a function value: write `list.map(|x| Text(x))`, not
  `list.map(Text)`.
- A `TypeRepr` or `CallableSignature` tag in a fixture is written bare
  (`RocErasedCallable(Opaque)`); the annotation resolves it.
- `imports` and `module` are reserved words and cannot name a value or an
  argument.

### Generated files

**`shim/app/WireDecode.roc`** (`emit_wire_decode`). Per wire type `T`,
`decode_t : JsonValue, Str -> Try(Wire.T, Decode.Error)`, exposed as
`WireDecode.t`. Records also get `decode_t_fields`, which a `Tagged` union
reuses for a nominal record payload; a payload-free tag of a `Tagged` union
accepts `type` as its only key. The generated code calls only the
`Decode.*` helpers in `shim/app/Decode.roc`, one per leaf kind (`Decode.dec`
for `Dec`) and one per shape check.

**`schema/roc-pdf.schema.json`** (`emit_schema`). JSON Schema Draft
2020-12. The root is `{"$ref": "#/$defs/Request"}` and validates a request;
`#/$defs/Response` validates a rejection response. Every wire type is a
definition `$defs/<Name>`:

| Model | Schema |
| --- | --- |
| Record | `type: object`, `properties`, `required` (the fields that are not optional), `additionalProperties: false` |
| `Enum` union | `type: string` and `enum` of the JSON names |
| `Tagged` union | `oneOf` closed objects, each with `type: {const: <json name>}` first and the payload record's fields inlined; a payload-free tag's object has `type` alone |
| `Keyed` union | `oneOf`: `{const: <json name>}` for a payload-free tag, a closed single-key object for the others |
| `List(T)` | `type: array`, `items` |
| Integer | `type: integer` with `minimum` and `maximum` |
| `Dec` | `type: number` |
| `Str`, `Bool`, `Named` | `type: string`, `type: boolean`, `$ref: #/$defs/<Name>` |

A type table without `Wire.Request` is an error. One without `Wire.Response`
gets a fixed `Response`, `Diagnostic` and `ErrorKind` from the spec
(`fallback_response`); a table with one of those names but no
`Wire.Response` is an error.

**`npm/src/generated/types.ts`** (`emit_types_ts`). Three sections, each in
model order:

| Model | TypeScript |
| --- | --- |
| Record | `export interface`; an optional field is an optional property |
| `Enum` union | A union of string literals |
| `Tagged` union | A union discriminated on `type`: `{ type: "<json>"; ...fields }`, `({ type: "<json>" } & <Record>)` for a nominal record, `{ type: "<json>" }` for a payload-free tag |
| `Keyed` union | String literals for payload-free tags, `{ <json>: T }` for the others |
| `List(T)` | `readonly T[]` |
| Integer | `number`; `U64` and `I64` are `number \| bigint` |
| `Dec`, `Str`, `Bool` | `number`, `string`, `boolean` |

- **Constructors.** Every tag of every `Tagged` union gets a function, named
  in camelCase after the tag (`pageBreak`, `richParagraph`), that returns
  the union type. A tag name another tagged union shares is qualified with
  its union name (`drawingCommandText`, `imageSourceGray8`) unless its union
  is one of `ts_primary_unions` (`Block`, `Cell`, `Color`, `Inline`). A name
  in `ts_reserved` (JavaScript reserved words and the package's own exports)
  or one two constructors would share is an error. A constructor takes the
  payload's fields as one object; a single required field whose JSON value
  is never an object (a scalar, a list or an `Enum`) may also be passed
  alone (`title("x")`, `pageNumber("decimal")`). The result is the
  argument's own properties plus `type`, so an extra key reaches the module
  and is rejected there.
- **Inline content.** Where a constructor field is a `List(Inline)` it takes
  `InlineContent`, a string or a list of inlines and strings, and
  `toInlines` turns each string into `Inline`'s `text` variant. The spec
  requires `Inline` to be tagged with a `text` tag carrying exactly
  `{ text : Str }`, or has no such expansion when there is no `Inline`.
- **Encoder.** `encodeRequest(request)` writes JSON text, walking the value
  by wire type. It refuses, with a `RangeError` or `TypeError` naming the
  JSON Pointer, only what JSON text cannot carry exactly: an integer that is
  not a safe integer number, or a `bigint` outside a 64-bit field, or outside
  its kind's `int_range`; a number that is not finite; and anything that is
  not JSON data (`undefined` in a list, a function, an object that is not
  plain). A property whose value is `undefined` is absent. Everything else,
  including unknown keys, unknown tags and wrong types, is written as it is,
  for the module to diagnose with its own `wire.*` feature and path. `Dec`
  is written with JavaScript's shortest round-trip number text, which the
  decoder converts exactly.

The generated file compiles under `strict` and `noUncheckedIndexedAccess`
in the package's build.

The schema cannot express every decoder rule: integer text (JSON Schema
counts `1.0` as an integer; the decoder rejects it), `Dec` precision and
range, duplicate keys, the accepted schema version, and resources. The
`schema` suite in `scripts/test.py` validates the schema itself, checks that
every corpus request is valid and that an extra key in any of its objects is
not, and checks each rejection case against `SCHEMA_VERDICTS`, which records
per `wire.*` feature whether the schema rejects it, accepts it, or cannot
see it; a case may override that with a `"schema"` key.

**`python/src/roc_pdf/_generated.py`** (`emit_python`). The Python types,
their encoders and the constructor functions, over the hand-written
runtime `python/src/roc_pdf/_wire.py`:

| Model | Python |
| --- | --- |
| Record `R` | `@dataclass(frozen=True, kw_only=True, slots=True) class R`, one annotated field per wire field |
| Optional field | `T \| None = None`; `None` is left out of the JSON |
| `Enum` union `U` | `U = Literal[...]` of the JSON names |
| `Tagged` union `U`, tag `T` | A frozen, keyword-only dataclass `TU` whose class variable `type` is the JSON name: a `Fields` payload's fields, a `RecordRef` payload's record as its base class, or no fields. `U` is the union of the classes. |
| `Keyed` union `U`, tag `T` with a `Value` | `@dataclass(frozen=True, slots=True) class TU` with one positional field `value` and the class variable `key`. `U` is `Literal[...]` of the payload-free tags' names, joined with the classes. |
| `List(T)`, `List(Inline)` | `Sequence[T]`, refusing a string; `InlineContent` (`str \| Sequence[Inline \| str]`), where each string is one `text` inline |
| Integers, `Dec`, `Str`, `Bool`, `Named` | `int`, `int \| decimal.Decimal`, `str`, `bool`, the declaration's name |

Each type has an encoder `_enc_<Name>(value, path)` that checks the value
and returns its JSON: the class, each integer against `int_range` (a `bool`
is refused although Python counts it as an `int`), each literal, and a
union's variant by its exact class. Each class exposes its encoder as
`to_json()`. The path names the value for error messages
(`document.contents[2].level`): a wrong type is a `TypeError` and a value
out of range a `ValueError`, raised before the module is called. (The npm
encoder leaves wrong types to the module; Python checks them because its
dataclasses are not checked at construction.) Every tag of every `Tagged`
union gets a constructor function named as the npm package names it, in
snake_case (`py_constructors`): the tag's JSON name (`pdf.title("...")`,
`pdf.line_break()`), qualified with the union name when another tagged
union shares the tag and its own union is not one of `ts_primary_unions`
(`drawing_command_text`, `image_source_gray8`). A constructor takes its
field positionally when the payload has exactly one field and by keyword
otherwise. `OptionsArgs` is a `TypedDict` of `Options`' fields, the type of
`render`'s keyword arguments. The name lists the emitter reads
(`ts_primary_unions`, `py_inline_union` with `py_inline_text_tag`,
`py_kwargs_records`) are API choices, not wire rules.

Why these shapes:

- **`Literal`, not `enum.Enum`.** The wire value is the string, so callers
  write `profile="accessible_archive"` and the type checker checks it, as
  TypeScript's string unions do; an `Enum` would add an import and a
  conversion for every value and gain nothing at run time.
- **`None` for an omitted field, not a sentinel.** No wire type has a null,
  so `None` cannot be confused with a value, and it is what type checkers
  narrow and callers expect.
- **A class per tag, named `<Tag><Union>`.** Each value must know its tag,
  and two tags can carry the same record (`ImageSource`'s `Gray8` and
  `Rgb8` both carry `PackedImage`). `<Union><Tag>` would collide with
  declarations (`Inline.Text` against `InlineText`).
- **A nominal record payload is the base class.** `PageReferenceInline` is a
  `PageReference`. An encoder is chosen by the declared type, so as a
  contents entry's `reference` the same value is written without `type`,
  while a plain `PageReference` is not accepted as an `Inline`.

`emit_python` fails, naming the wire type, on a field that is a Python
keyword or `to_json`, on a generated name that is a keyword or a name the
module itself uses, and on two equal generated names. The output passes
`mypy --strict` (the `pypkg` suite checks it) and pyright's strict mode.

**`docs/reference.md`** (`emit_reference`). The Markdown reference of every
type the schema defines (`schema_decls`), in model order, which the guides
link to. A record is a table of its fields (name, type, required); an
`Enum` union lists its strings; a `Tagged` union has a subsection per tag
with its TypeScript and Python constructors (`ts_constructors`,
`py_constructors`) and Python class, a field table including `type`, and an
example; a `Keyed` union is a table of its tags with each payload, Python
class and example. Types read `string`, `boolean`, `decimal number`,
`integer <min> to <max>` (`int_range`), a link to a named type, or
`array of` one of those. Each example is minimal valid JSON: required
fields only, each a placeholder of its type (`"…"`, `0`, `false`, `[]`, or
the example of the named type, which for a union is its first payload-free
tag, else its first tag). Wire types recurse only through `List`, whose
example is `[]`, so examples are finite. It fails, naming the type, on a
named type the model does not declare.

## Module ABI

`roc_pdf.wasm` imports nothing. It exports `memory`, the compiler's stack
globals (`__stack_pointer`, `__stack_low`, `__stack_high`) and the functions
below, which are the whole interface: ABI version 4. A wrapper checks
`rp_abi_version()` once after loading and refuses any other value.

### Exports

Every argument and result is a `u32`. WebAssembly carries it as an `i32`, so
JavaScript reads a result with `>>> 0` and Python with `& 0xFFFFFFFF`, and
Python passes an argument above `2**31 - 1` as its two's complement.
Addresses above 2 GiB occur in ordinary use.

| Export | Behaviour |
| --- | --- |
| `rp_abi_version() -> u32` | 4. Callable at any time. The version changes when an export is added, removed or changes signature, or an argument changes meaning (ABI 4 replaced `max_json_nodes` with `max_json_items` in the same slot). |
| `rp_alloc(len) -> ptr` | Allocates a Roc `List(U8)` of `len` bytes through the generated `RocList.allocate` and returns its data address, for the caller to fill. 0 for `len == 0`, which needs no buffer. The buffer later becomes a render argument without a copy. |
| `rp_add_resource(name_ptr, name_len, ptr, len)` | Consumes two `rp_alloc` buffers (or `0, 0` for an empty one) as a resource for the next render: the name, which must be UTF-8 and not repeat another resource's, and the bytes. |
| `rp_render(json_ptr, json_len, max_json_bytes, max_json_depth, max_json_items, max_resource_count, max_resource_bytes, max_memory_bytes) -> status` | Consumes the JSON buffer (or `0, 0`) and the resources, and renders under the six limits ([limits.md](limits.md)), where 0 selects a limit's default. Returns 0 for a PDF and 1 for diagnostics JSON (a `Wire.Response`). |
| `rp_result_ptr() -> ptr`, `rp_result_len() -> len` | The result of the last render, valid until `rp_reset`. The pointer is 0 when the length is 0. |
| `rp_reset()` | Releases the result, any unconsumed buffers and any registered resources. Allowed with nothing to release. |
| `rp_last_trap() -> kind` | Why the instance trapped (below), or 0. Callable at any time, including after a trap. |
| `rp_heap_stat(which) -> u32` | `which` 0: live Roc allocations; 1: their bytes; 2: the most bytes live at once since the last `rp_reset`. Callable after a trap. |

The host passes the first five limits to Roc as an `Abi.Limits` record; their
defaults are defined once, in `shim/app/Limits.roc`. It enforces
`max_memory_bytes` itself, with its default (1 GiB) in `host.zig`, and refuses
a `max_json_depth` above 256 (see [limits.md](limits.md#the-stack)).

### Call protocol

One request is: `rp_alloc` and fill each buffer, `rp_add_resource` for each
resource, `rp_alloc` and fill the JSON, `rp_render`, copy the result out of
`memory` with `rp_result_ptr` and `rp_result_len`, then `rp_reset`. Re-read
`memory.buffer` (JavaScript) after every call that allocates, because memory
growth replaces it.

Each of these is a protocol violation and traps with kind 4:

- `rp_alloc`, `rp_add_resource` or `rp_render` while a result is held, that
  is, before the `rp_reset` that follows a render;
- `rp_result_ptr` or `rp_result_len` with no result;
- a pointer that is not the start of a pending `rp_alloc` buffer, a length
  that is not that buffer's, or one buffer passed twice;
- a resource name that is not UTF-8, or one already registered;
- `rp_render` while any `rp_alloc` buffer other than the JSON is unconsumed;
- `max_json_depth` above 256;
- `rp_heap_stat` with `which` above 2.

### Traps

Every failure that cannot be a diagnostics response is a WebAssembly trap:
a `WebAssembly.RuntimeError` in JavaScript (a `RangeError` when the engine's
own stack runs out) and a `wasmtime.Trap` in Python. Before trapping the host
records the kind, which `rp_last_trap` returns afterwards. The values are
part of the ABI:

| Kind | Name | Cause | A wrapper reports |
| --- | --- | --- | --- |
| 0 | `none` | No trap | |
| 1 | `memory_cap` | A Roc allocation, or the request buffers at the start of `rp_render`, would take live bytes past `max_memory_bytes` | A limit error for `max_memory_bytes` |
| 2 | `out_of_memory` | Linear memory could not grow while the render was below its cap: the 4 GiB `wasm32` ceiling or an embedder's own memory limit | A limit error naming memory |
| 3 | `roc_crashed` | A Roc `crash` or a Roc runtime error | An internal error |
| 4 | `protocol` | The caller broke the call protocol | An internal error (a wrapper defect) |
| 5 | `host_invariant` | An invalid deallocation, a Zig safety check, or (in a checked build) an allocation still live after `rp_reset` | An internal error |
| 6 | `unclassified` | A call trapped without the host raising it, such as an exhausted engine stack | An internal error |

The host tells kind 6 from success because every export that touches request
state marks itself as running and clears the mark on return; a mark still
set at the next call means the last call trapped. A wrapper never parses an
engine's trap message.

After a trap the instance is poisoned: every export except `rp_abi_version`,
`rp_last_trap` and `rp_heap_stat` traps again with the same kind. Its heap
may hold the abandoned render, so the wrapper drops the instance and creates
a new one for the next call.

A Roc `crash` reaches `roc_crashed`, which traps with kind 3. `dbg` and
failed expectations are discarded: the module has no output channel, and
`--opt=speed` compiles no expectations.

### Memory

The host defines Roc's allocator over `std.heap.wasm_allocator` and counts
every live Roc allocation in the bytes Roc asked for. `max_memory_bytes`
bounds those live bytes while `rp_render` runs, and the request buffers count
against it: they are the render's arguments and stay live for the whole
render, and the resources stay live while the PDF that embeds them is built.
Buffers allocated before `rp_render` are not capped as they are allocated,
since the cap is not known yet; `rp_render` traps with kind 1 before running
Roc if they already exceed it. The cap bounds live bytes, not linear memory,
which starts at 17.4 MB (the 8 MiB stack and the static data) and which the
allocator may grow past live bytes through fragmentation. The
host's own bookkeeping (pending buffers, the resource table and its names) is
not counted; it is proportional to the number of resources.

`rp_heap_stat` reports the count. After every `rp_reset` both live figures
are 0; a build with `scripts/build.py --debug-host` (Zig `-O safe`) asserts
this, trapping with kind 5. The shipped build does not, so a leak in Roc
code shows as a nonzero `rp_heap_stat(0)` instead of failing a render.

### Lifecycle for wrapper authors

- **Load.** Compile the module once per process and cache it. Instantiate
  with an empty import object. Check `rp_abi_version() == 4`.
- **Call.** Follow the call protocol above. Copy the result out before
  `rp_reset`; it is not valid afterwards.
- **Reuse.** Keep the instance for the next call: WebAssembly memory never
  shrinks, but freed memory is reused, and 1,000 renders of one instance hold
  linear memory at its size after the first render. After `rp_reset`, drop the
  instance instead if its memory has grown past a threshold, by default
  128 MiB (`memory.buffer.byteLength`; `memory.data_len(store)` in wasmtime),
  so one large render does not pin its memory for the life of the process.
- **Trap.** On any trap, read `rp_last_trap()`, drop the instance, and map
  the kind as the table above says. Both Node and wasmtime let the trapped
  instance be called again, which is how `rp_last_trap` is read.
- **Threads.** An instance is single-threaded and not reentrant. Use one
  instance per thread or worker.
- **Limits.** Validate each limit override in the wrapper (1 to 4,294,967,295,
  and at most 256 for `max_json_depth`) so a bad value is the caller's error
  and never a protocol trap.
- **Internal errors in diagnostics.** A response whose `error` is
  `internal` is a defect, not a problem with the document; report it as an
  internal error too. Match on `error`, never on diagnostic codes.

### Stack

The module's shadow stack is 8 MiB at the start of linear memory, set
explicitly by `scripts/build.py` (`--wasm-stack-size`). The layout is stack
first and the compiler keeps the memory maximum 8 MiB below 4 GiB, so a
shadow-stack overflow wraps below address 0 and traps. In practice the
engine's native stack runs out first. The parser does not recurse, but the
decoder and roc-pdf do, once per level of the document they walk;
[limits.md](limits.md#the-stack) gives the measurements and the
`max_json_depth` ceiling that follows from them.

### Tests

`scripts/raw_abi.mjs` and `scripts/raw_abi.py` test this section with no
wrapper, one per runtime, kept in step: a render, diagnostics, an empty
request, 101 resources, arrays and sections nested to the depth ceiling,
both memory-cap traps, each protocol violation (each on a fresh instance,
checking that the instance stays poisoned), an exhausted engine stack (the
ceiling-deep sections in Python, with a 64 KiB wasmtime stack) as kind 6,
and 1,000 renders of one instance with nothing live after any `rp_reset`
and linear memory unchanged from the tenth render to the last. The node and python suites run them on the shipped module.

`shim/probe/main.roc` is a small app on the same platform, built only by
`--debug-host`, that exercises what roc-pdf cannot be made to do on request:
a Roc `crash` (kind 3), `dbg` and a failed `expect` (discarded), a Roc
allocation past the cap (kind 1), and resource names and bytes arriving
intact. The host suite runs both harnesses on the checked build and the
probe.

Measured on an Apple Silicon laptop, Node 23.9 and wasmtime 51, for the
skeleton: linear memory 19,136,512 bytes after the first render and after the
1,000th, peak live heap 471,456 bytes, 0 live allocations after every
`rp_reset`, and about 2 ms per render in both runtimes. The checked build
gives the same figures.

## npm package

`npm/` is the `roc-pdf` npm package (a working name): an ES module with
bundled `.d.ts` types, no runtime dependencies, and `roc_pdf.wasm` inside
it. Its user guide is [`npm/README.md`](../npm/README.md). It targets
Node 22 and later, Deno, Bun and current browsers. Its version equals the
Python package's ([design.md](design.md#versions)); `scripts/build.mjs`
refuses a disagreement.

### Sources

| File | Contents |
| --- | --- |
| `src/generated/types.ts` | GENERATED ([Generated files](#generated-files)): the wire types, a constructor per tagged variant, `toInlines`, `encodeRequest` |
| `src/loader.ts` | `init`, compilation, the one instance and its replacement, `versions()` |
| `src/render.ts` | `render`, `renderSync`, `renderJson`; the limits, resources and options; the call protocol and the mapping of results to errors |
| `src/errors.ts` | `PdfError` and its subclasses |
| `src/metadata.d.ts` | The shape of `dist/metadata.js`, which the build writes |
| `src/index.ts` | The public exports: all of the above |

Hand-written code stays limited to the loader, the render functions,
options and resources, and the errors. Anything derived from the wire types
belongs in the emitter.

### API decisions

- **Options.** `render(document, options)` takes one options object: the
  facade options (`Wire.Options`, snake\_case as on the wire), the six
  limits ([limits.md](limits.md)) and `resources`. The wrapper takes out the
  limits and `resources` and sends the rest as the request's `options`, so
  a misspelt option is the module's `wire.unknown_field`. A type-level
  assertion in `render.ts` fails the build if a facade option ever takes a
  limit's name or `resources`. `renderJson(json, resources?, limits?)` takes
  only limits, and refuses an unknown limit name.
- **Wrapper validation** throws standard `RangeError` and `TypeError`, not a
  `PdfError`, because it is a programming error in the caller and the
  module is never called: a limit outside 1 to 4,294,967,295 (256 for
  `max_json_depth`) or not a number, resources that are not an object of
  `Uint8Array`, a resource name or JSON string with a lone surrogate (which
  `TextEncoder` would replace silently), and everything `encodeRequest`
  refuses.
- **Errors.** A diagnostics response maps by its `error`, never by
  diagnostic codes: `limit_exceeded` is `PdfLimitError`, `internal`
  `PdfInternalError`, and the rest `PdfDiagnosticsError` (with `.error`).
  Every `PdfError` has `.diagnostics` and `.truncated`. A trap maps by
  `rp_last_trap` as [Traps](#traps) says: `memory_cap` and `out_of_memory`
  are a `PdfLimitError` with `.trap`, every other kind a `PdfInternalError`
  with `.trap`; a call that threw without a recorded trap is a
  `PdfInternalError` with the error as its `cause`. A module whose
  `rp_abi_version()` is not 4 is a `PdfInternalError` when instantiated.
- **`versions()`** returns `rocPdf` and `roc` from `pins.json` and
  `wasmSha256`, all written into `dist/metadata.js` by the build, plus the
  `abi` and `schema` versions the package speaks.

### Loading and the instance

- `init(source?)` compiles once and instantiates, and resolves when an
  instance is ready. Without a source it loads
  `new URL("./roc_pdf.wasm", import.meta.url)`: a `file:` URL (Node, Deno,
  Bun) is read with `node:fs/promises`, imported through a variable so
  browser bundlers leave it alone; any other URL is fetched. A source may be
  a URL, a `Response` or a promise of one, bytes, or a `WebAssembly.Module`
  (for runtimes that cannot compile at run time). A `Response` with the
  `application/wasm` media type is compiled streaming, any other from its
  bytes. `render` calls `init` itself; `renderSync` throws until an `init`
  has resolved.
- One instance serves every render. After a render it is dropped if the
  call trapped or `memory.buffer.byteLength` exceeds 128 MiB
  (`MEMORY_THRESHOLD_BYTES`), and a replacement is instantiated in the
  background at once.
- Browsers refuse to instantiate a module over 8 MB synchronously on the
  main thread. So `renderSync`, which instantiates synchronously when no
  instance is ready, works on a browser main thread only once `init` has
  resolved since the last dropped instance; it says so in its error.
  Workers, Node, Deno and Bun instantiate synchronously.
- Every pointer is read with `>>> 0`, `memory.buffer` is read afresh after
  every call that can allocate, and the result is copied out before
  `rp_reset`.

### Build and packaging

`npm/scripts/build.mjs` compiles `src/` with `tsc` (`strict`,
`noUncheckedIndexedAccess`, `ES2022`, `NodeNext`) into `dist/`, copies the
module given by `--module` (default `../dist/roc_pdf.wasm`, checked against
its `.sha256` when present) to `dist/roc_pdf.wasm`, writes
`dist/metadata.js`, and copies `LICENSE` and `licenses/` into the package.
It never builds the module. TypeScript and `playwright-core` (for the
browser test) are the only dependencies, both dev dependencies, pinned in
the committed `package-lock.json`.

The published files are exactly: `dist/**/*.js` and `dist/**/*.d.ts` for
each module of `src/`, `dist/roc_pdf.wasm`, `README.md`, `LICENSE`,
`licenses/*` and `package.json`. The tarball is about 7.2 MB (22.7 MB
unpacked).

### Tests

`scripts/test.py --suite npm` runs, after the build:

- `npm/test/examples.mjs`: the README's `ts` examples, compiled with
  `tsc` and run on Node in a scratch directory beside the files they read
  (`EXAMPLE_FILES` in `npm/test/readme.mjs`, from `corpus/`); each must exit
  0, and one that names a `.pdf` must write a PDF. A `ts no-run` block (the
  Worker) is only type-checked.
- `npm/test/types.mjs`: the README's `ts` examples and
  `npm/test/types/api.ts` (including `@ts-expect-error` cases) compile under
  `strict` against the built declarations, importing `roc-pdf` by name.
- `npm/test/pack.mjs`: `npm pack --dry-run` lists exactly the published
  files above; then the packed tarball is installed into an empty project,
  which renders the skeleton through `import "roc-pdf"`.
- `npm/test/suite.mjs` on each runtime (`test/node.mjs` for Node, Deno and
  Bun; `test/browser.mjs` serves the repository and drives headless Chrome
  through `test/browser.html`): every `corpus/*/` entry, under its
  `limits.json`, through `renderJson` and through `render` of the parsed
  document, every
  acceptance, rejection and limit case mapped to its error class with its
  feature, path and offset, the skeleton built with the constructors,
  bigint and the wrapper's own validation, instance reuse over 25 renders
  with memory settled, replacement after a trap (asynchronous, synchronous
  after `init`, and on-demand synchronous outside a browser) and past the
  memory threshold, every kind of `init` source, and in the browser a
  Worker using `renderSync` as the README shows.

## Python package

`python/` is the `roc-pdf` distribution (import `roc_pdf`), version
the npm package's version (`build_wheel.py` refuses a disagreement), with
`python/README.md` as its user guide: a `py3-none-any` wheel whose only
runtime dependency is `wasmtime` in the range `pins.json` gives, for
CPython 3.11 and later. It supports the CPython versions that are not at
end of life; 3.10 reached it in October 2026, and `requires-python` refuses
it. wasmtime is the only runtime because it compiles to native code; there
is no interpreter-only fallback, since a silent tenfold slowdown is worse
than a clear install error on a platform wasmtime does not support.

### The wheel

`python/build_wheel.py` stages `python/` with the built module as
`roc_pdf/roc_pdf.wasm`, its build record `roc_pdf/_build_info.json` (the
package, roc-pdf and Roc versions and the module's SHA-256, which
`versions()` returns), and `LICENSE` and `licenses/` as the npm package
ships them, and builds the wheel with `python -m build --wheel
--no-isolation`. `check_wheel` then requires exactly these files, the
`py3-none-any` tag, `wasmtime` as the only `Requires-Dist`, and the bundled
module equal to the one given:

```text
roc_pdf/__init__.py  _build_info.json  _errors.py  _generated.py  _render.py  _wire.py  py.typed  roc_pdf.wasm
roc_pdf-<version>.dist-info/METADATA  RECORD  WHEEL  licenses/LICENSE
roc_pdf-<version>.dist-info/licenses/licenses/<every file of licenses/>
```

The wheel is about 7.2 MB, the deflated 22.5 MB module.

### Lifecycle

`_render.py` follows [Lifecycle for wrapper authors](#lifecycle-for-wrapper-authors):

- **Compile once.** The first render, or `init()`, compiles the module under
  a lock for the whole process. wasmtime's on-disk compilation cache is on in
  its default location unless `init(compilation_cache=False)` or
  `ROC_PDF_COMPILATION_CACHE=0`; `init` also takes the path of a wasmtime
  cache configuration file. A second `init` with a different setting is an
  error. On an Apple Silicon laptop with other builds running, compiling
  took 3.9 to 6.3 s without the cache and 0.17 to 0.18 s from it.
- **One instance per thread.** A `threading.local` holds each thread's store
  and instance, created on its first render, with `rp_abi_version` checked.
- **Drop and replace.** After any `wasmtime.Trap` the wrapper reads
  `rp_last_trap` and drops the instance; it also drops it after any other
  exception during the call protocol, since buffers may be pending, and
  after a render that leaves linear memory above `INSTANCE_MEMORY_THRESHOLD`
  (128 MiB).
- **Bytes.** Requests, resources and results are copied with `ctypes`
  (`memmove`, `string_at`) at the address `Memory.data_ptr` gives, because
  `Memory.write` copies its input twice. Arguments of 2³¹ or more are passed
  as their two's complement and results masked with `& 0xFFFFFFFF`.
- **Checks first.** Before any call the wrapper checks the document (the
  generated encoders), the option names, each limit (an `int`, not a
  `bool`, from 1 to 4,294,967,295 and at most 256 for `max_json_depth`), the
  resources (a mapping of `str` to `bytes`, `bytearray` or `memoryview`) and
  that the JSON text encodes as UTF-8.

Outcomes map to exceptions, all subclasses of `PdfError` with `.error`,
`.diagnostics` (the generated `Diagnostic` dataclass), `.truncated` and
`.trap`:

| Outcome | Exception |
| --- | --- |
| Diagnostics with `error` `invalid_request`, `invalid_resource`, `invalid_document` or `unsupported_feature` | `PdfDiagnosticsError` |
| Diagnostics with `error` `limit_exceeded`; trap `memory_cap` or `out_of_memory` | `PdfLimitError` |
| Diagnostics with `error` `internal`; any other trap; a response that is not a `Wire.Response` | `PdfInternalError` |

### Threads and the GIL

wasmtime-py calls wasmtime's C API through `ctypes`, which releases the GIL
for each call, so renders on different threads run in parallel.
`python/tests/bench_threads.py` measured, rendering the skeleton on an
8-core Apple Silicon laptop with wasmtime 51: 296 renders/s on one thread,
1.7 times that on 2 threads, 2.7 times on 4 and 4.0 times on 8. Threads are
the recommended way to render in parallel; each holds its own instance
(about 20 MB of linear memory, at most 128 MiB kept after a render).
Processes work too, each compiling once from the cache.

### Tests

The `pypkg` suite builds the wheel (or takes `--wheel`), installs it into a
scratch directory with `pip --no-deps --no-index --target`, runs `mypy
--strict` on the installed package, and runs `python/tests` with that
directory on `PYTHONPATH`; `conftest.py` refuses to run against
`python/src`. The tests compile the module with their own cache in
`build/python/wasmtime-cache`. They cover:

- every `corpus/*/` entry, under its `limits.json`, from its JSON and from the typed API
  (`tests/typed.py` builds the generated values from the request by reading
  their annotations, and `to_json` must reproduce the request exactly), so a
  new corpus entry is tested without a test change;
- every acceptance, rejection and limit case of `corpus/`, each mapped to its
  exception, feature, path and offset;
- instance reuse, replacement after a memory-cap trap, a protocol trap (the
  limit check bypassed), an interrupted call and the memory threshold, and
  four threads rendering at once on their own instances;
- the compilation cache on, off by option and by environment, warm faster
  than cold, each in a new process;
- the wrapper's checks, and limits at and above 2³¹;
- the public names, `versions()` against `pins.json` and the module, and the
  README's examples, which must run beside the files they read (the npm
  examples' `EXAMPLE_FILES`), write the PDFs they name, and pass `mypy
  --strict`, while a
  wrongly typed call must fail it.

## Testing

The central check is byte equality. `native/main.roc` builds each corpus
document directly through the `Pdf` facade, independently of the JSON, and
its SHA-256 is `expected.sha256`. Node and Python render `request.json`
through the module, and the npm package on Node, Deno, Bun and Chrome and
the Python package through its wheel, and each must produce the same bytes.

### The corpus

Each entry `corpus/<name>/` is one document. The wrapper packages read the
first four items, and the format is stable:

| File | Contents |
| --- | --- |
| `request.json` | The request. It validates against the generated schema. |
| `resources/` | The resource table: each file is one resource, named by its file name. It holds exactly what the request references; the node and python suites pass the whole directory, so an extra file fails as `wire.unreferenced_resource` and a missing one as `wire.missing_resource`. |
| `limits.json` | Optional: `rp_render` limits by name (`{ "max_json_depth": 256 }`); the others keep their defaults. |
| `expected.sha256` | The SHA-256 of the native rendering, written by `scripts/test.py --suite native --update-hashes`. |
| `provenance.json` | `source`; `native`, the construction in `native/`; for a roc-pdf example, `copied_from` (the example file and its SHA-256 at the pinned release) and `example_pdf_sha256` (the PDF roc-pdf commits for the example); and `files`, one record per resource: `path`, `from` (a roc-pdf path) or `generated` (how), `bytes`, `sha256`, `licence` and `licence_file`. |
| `*.txt`, `*.md` | The licences `provenance.json` names, beside `resources/` rather than in it. |

| Entry | What it covers | Source |
| --- | --- | --- |
| `skeleton` | A rich paragraph and a table with header, body and footer rows | The walking skeleton |
| `invoice-with-data` | Tables with spanning header cells, an associated XML file, `accessible_archive_with_files` | roc-pdf `examples/invoice-with-data` |
| `arabic-invoice` | A registered TrueType face from resources beside a built-in face, an ordered font policy, Arabic in `in_language`, theme colors and table style | roc-pdf `examples/arabic-invoice` |
| `font-families` | The three built-in families in every style, Inter Latin shaping, code and quote faces, a source block | roc-pdf `examples/font-families` |
| `furniture-typography` | Page templates, furniture text, `reserved_width`, page number and total pages | roc-pdf `examples/furniture-typography` |
| `pilot-findings` | Two-column flow, a custom page size, page margins | roc-pdf `examples/pilot-findings` |
| `images` | A JPEG under both orientation policies, an RGB and a gray raster each with an alpha plane, scale-to-fit and exact figures, an anchored figure, every drawing command and path segment, a decoration, furniture images | The corpus's own; the photograph and heat map are business-report's |
| `coverage-blocks` | Every other block, inline and cell form, every theme field, a lead region, a backdrop, page labels, an outline, three associated files, a registered family, every budget set to its default | The corpus's own |
| `coverage-flow` | Footnotes, WTPDF, an ordered policy over a caller Han face under two shaping provisions, the theme's other choices | The corpus's own; the Han face is ordered-han's |
| `options-archive` | The skeleton under `archive` on a landscape letter page | The corpus's own |
| `deep-nesting` | 126 nested sections, JSON depth 256, rendered with `max_json_depth` at the ceiling on both runtimes' default stacks | The corpus's own |

For a roc-pdf example, `native/` uses the example's own code. An example
that exposes its document as a module is a package under
`native/examples/<example>/`: its `package.roc` names the pinned roc-pdf
bundle, and the module is copied from the pinned release with only its
asset import paths changed to the corpus entry's `resources/`. An example
whose document is written inline in its app is copied into a module of its
own (`native/FontFamilies.roc`). Every example entry's `expected.sha256`
equals the PDF roc-pdf commits for that example (`example_pdf_sha256`). The
corpus's own documents are written twice, once as JSON and once in Roc.
Where the JSON states a default explicitly, such as every budget in
`coverage-blocks`, the Roc construction leaves it out, so the two agree only
if the mapping keeps the value exactly.

Several examples cannot be corpus entries yet: `thai-notice`,
`bilingual-invoice`, `business-report` and others use `custom_block`
(excluded), `remittance-advice` is a fixed-page document (deferred), and
`ordered-han` registers through `RocFont.register` (deferred). No example
uses a raster with an alpha plane, hence `images`.

To add an entry:

1. Write `corpus/<name>/request.json`. Put each resource it names in
   `resources/` under that name, and its licence beside `resources/`.
2. Build the same document in Roc: for a roc-pdf example, copy its module
   into a package under `native/examples/` as above, or its inline document
   into `native/<Name>.roc`; otherwise write the construction by hand
   without looking at the JSON's defaults. Add a `write!` line for `<name>`
   to `native/main.roc`.
3. Write `provenance.json`, with a record and SHA-256 for every resource.
4. Run `scripts/test.py --suite native --update-hashes`, then the node,
   python, schema and coverage suites. A hash that differs between native
   and the module is a mapping defect to fix, never a hash to update.

### Rejection, acceptance and limit cases

`corpus/rejections.json` holds 60 cases. Each `wire.*` and `font.*`
feature the parser, the decoder and `ToDocument.roc` can emit through the
module has at least one, asserting the feature and the JSON Pointer `path`
(or its absence): `wire.invalid_json` (each strict-mode choice), `duplicate_key`,
`max_json_depth`, `unsupported_schema`, `unknown_field`, `wrong_type`,
`missing_field`, `unknown_tag`, `number_out_of_range`, `missing_resource`
(for a drawing, a font, an associated file and an alpha plane),
`unreferenced_resource`, `unknown_face`, `duplicate_font_name`,
`font_policy`, `keep_with_next_contents`, `font.invalid_resource` and
`font.invalid_policy`. Two features cannot be reached through the module:
`wire.duplicate_resource`, because the host traps on a repeated resource
name before Roc runs, and `wire.parser_invariant`, which is a parser result
the shim's own options rule out. Package diagnostics cover every error kind:
path translation into tables, inlines and templates, a diagnostic with no
path (the theme, the profile, an anchored figure's drawing),
`unsupported_feature` (gray paint colors, international text without a
policy) and `internal` (two known roc-pdf defects; see
[Fuzzing](#fuzzing)).

`corpus/limits.json` holds 18 cases: for each of the six limits, a case
that exhausts the default and one that gets past it with an override, and
for the JSON limits and the memory cap one that exhausts a lower override.
`corpus/deep-nesting` is rejected by the default depth and renders at the
ceiling. A limit case's request is the skeleton (`"base": "skeleton"`,
optionally followed by whitespace), a corpus entry's (`"base": "corpus"`), or
a minimal document with a generated title; it expects a response, a trap, or
an entry's PDF (`"skeleton"`, `{ "pdf": "<entry>" }`). A Roc limit ends in
`limit_exceeded` and the memory cap in a trap. The node and python suites run
them through the raw harnesses, which take `--limit` and synthetic
`zeros:N` resources.

The schema suite, the python suite and the fuzzer validate with
`scripts/wire_schema.py`. The off-the-shelf `jsonschema` validator collects
every error of every `oneOf` alternative, and each `Block` variant that
holds `contents` recurses into it, so validating blocks nested n deep costs
about 9^n: `corpus/deep-nesting` never finishes. `wire_schema.Validator`
keeps the Draft 2020-12 verdicts and changes only how `oneOf` searches: the
generated alternatives differ by a string constant, a `type` constant or a
single key, so it checks the one alternative a value names, in one pass. A
Python wrapper that validates requests needs the same.

### Mapping coverage

The `coverage` suite (`scripts/wire_coverage.py`) reads every union tag,
enum value and optional field reachable from `#/$defs/Request` out of the
generated schema, never from a hand-written list, and walks each corpus
request, acceptance case and rejection case against the schema to find the
first that uses each one; it then checks that the rejection and limit cases
expect every `ErrorKind`. It also checks that each of the six limits has an
exhausting case and an override in `corpus/limits.json`, and that every
corpus entry has its provenance, licences and native construction. A new
tag or optional field in `Wire.roc` fails the suite until the corpus uses
it. All 433 items of the 110 request types are covered.

### Fuzzing

`fuzz/fuzz.py` drives the built module through the raw ABI from Python
with wasmtime. It compiles the module once and reuses one instance,
resetting it after every input and replacing it after a trap or once its
memory passes 128 MiB, as a wrapper does. Its timeout uses wasmtime's epoch
interruption, which makes every frame larger, so it raises `max_wasm_stack`
from the default 512 KiB by the same factor, to 720 KiB: a request fits the
fuzzer's stack when it fits the wrappers' default one
([limits.md](limits.md#the-stack)). Both targets are seeded from the
corpus requests, the acceptance cases and the rejection cases:

- `bytes` feeds arbitrary bytes to the parser and the decoder: seeds
  mutated by bit flips, byte changes, deletions, repeats, truncation,
  splices of two seeds and inserted JSON tokens, and random bytes.
- `render` feeds structurally valid requests to the full render: seeds with
  subtrees replaced by values generated from the schema, list items
  repeated or removed, and optional fields added. Every generated request
  is validated against the schema first, and every resource key it names is
  supplied from the corpus's resources.

The invariant is that every input ends in a PDF, a diagnostics response
that validates against `#/$defs/Response` (a `limit_exceeded` among them),
or a memory-cap trap, with nothing live after `rp_reset`. Any other trap, an
invalid response, a leak, a render past `--timeout` (60 s), or an `internal`
response whose feature `fuzz/known.json` does not list is a finding. Before
the targets, a run renders every corpus entry on its one instance and
checks its hash and that nothing is live after each reset, and renders
every reproducer in `fuzz/known/`, each of which must still end as it
records.

| Command | Run |
| --- | --- |
| `fuzz/fuzz.py --module <wasm> --ci` | The CI run (`scripts/test.py --suite fuzz`): seed `CI_SEED`, 30,000 `bytes` and 6,000 `render` inputs, about a minute on a laptop. Inputs are a function of the seed and the iteration, so every run is the same. |
| `fuzz/fuzz.py --module <wasm> --seconds 3600 --seed 7` | A long local run of both targets; `--target`, `--iterations`, `--timeout` and `--length-bound` adjust it. |
| `fuzz/fuzz.py --module <wasm> --reproduce FILE` | Renders one reproducer and prints its outcome and response. |
| `fuzz/fuzz.py --module <wasm> --minimize FILE` | Shrinks a reproducer to `FILE.min.json` with the same problem: list items and optional fields are removed and subtrees replaced by the smallest schema-valid values (bytes: chunks removed). |

A finding is written to `--findings` (default `build/fuzz/`, uploaded by CI
on failure) as a reproducer: `target`, `seed`, `iteration`, `problem`,
`outcome`, `request_base64`, `resources` (each `{ "path": <corpus file> }`
or `{ "base64": ... }`) and `limits`. To act on one, minimize it, then
render the minimized document natively through the facade: if the native
render behaves the same, the defect is roc-pdf's, so raise it there and
record the minimized reproducer in `fuzz/known/` and `fuzz/known.json`
(under `internal` by feature, or `traps`); otherwise fix the shim and turn
the reproducer into a rejection or corpus case.

`fuzz/known.json` lists the roc-pdf 0.5.0 defects the fuzzer meets, each
with its reproducer, all confirmed by a native render. Fourteen
authoring mistakes end in `internal` rather than an authoring diagnostic:
out-of-order path segments (roc-pdf#124), a path of one `move_to`, zero
body or heading leading, an extreme negative body leading, a zero
`bullet_indent`, a large negative paragraph spacing or page margin, a
negative fixed column width, a packed image `row_stride` near the U64
range, an unbreakable figure caption, a zero-height path rectangle, an
empty `link`, and a combining sequence in a zero-width furniture
`reserved_width`. Lengths near the I64 range crash roc-pdf with an
integer overflow (trap kind 3) in three places: a template `gap`, a link
underline `thickness` and a template backdrop rectangle's height. The CI
run therefore keeps generated lengths within a million points of zero
(`CI_LENGTH_BOUND`); a run without `--ci` does not. When a pin update
fixes one, its reproducer's outcome changes and the run fails until the
entry is removed.

Roc code follows roc-pdf's rules: current syntax, uniquely owned
accumulators (append byte by byte rather than `List.concat` into a growing
buffer), a finite default and an override for every limit, and no silent
fallback.

## Upstream sources

| What | Where |
| --- | --- |
| roc-pdf's facade, its options and its rules for Roc code | `package/Pdf.roc`, `AGENTS.md` and `docs/architecture.adoc` ("Public architectural boundary", "Pure output and chunked delivery") in roc-pdf |
| The diagnostic record and batch | `package/Conformance.roc` (`Diagnostic`, `DiagnosticBatch`) |
| The diagnostic path forms `Diagnostics.roc` translates | `package/Pdf.roc` (`leaf_path`, `column_block_path`, `fixed_page_path`) and the `rejects(...)` assertions under roc-pdf's `tests/` |
| The examples the corpus copies | roc-pdf's `examples/*/` |
| The glue contract, its input types and worked specs | `src/glue/README.md`, `src/glue/platform/*.roc` and `src/glue/src/*Glue.roc` in the Roc repository |
| A `wasm32` platform and host, and the target options | `test/wasm/platform/` and `src/compile/targets_config.zig` in the Roc repository |

Roc pitfalls met in this repository, beside those in [Emitters](#emitters):

- A value that does not depend on run-time input is evaluated at build
  time, so tests and benchmarks need run-time input.
- Use current syntax (`:=` nominal types, type modules, `var $x`, `match`,
  `Try`); `List.range` does not exist, so use a `while` loop.
- A hosted function of type `{} => Str` is called as `f!({})`.
- A nominal type compared with `==`, including in an `expect`, needs
  `.{ is_eq : _ }`.
- basic-cli's `main!` receives the arguments without the program name, as
  `OsStr`.

## Licences

`licenses/README.md` maps every component compiled into the module to its
licence file: roc-pdf and the assets it embeds (its built-in face, derived
from Inter, and the ICC sRGB profile), roc-font and its packaged Inter,
Merriweather and Fira Code faces, roc-deflate and the libdeflate code it
ports, roc-lang/unicode and the Unicode data behind its and roc-font's
tables, roc-parser, the Roc builtins (with simdutf's notice) and Zig's
standard library and compiler-rt. Both packages ship the whole directory:
`npm/test/pack.mjs` and `check_wheel` derive their exact file lists from
it. When a pin changes, read the new release's licence files (the Roc
package cache, `~/.cache/roc/packages/<hash>/`, holds the bundle; its
repository holds the notices) and update the directory in the same change.

## Releases

A `v<version>` tag runs `.github/workflows/release.yml`:

1. `build` checks that `npm/package.json` and `python/pyproject.toml` carry
   the tag's version and that `docs/releases/<version>.md` exists, builds
   the module once, runs the `roc` and `schema` suites, builds the npm
   tarball and the wheel around that one module, and uploads the artifact
   `roc-pdf-release`: the tarball, the wheel, `roc_pdf.wasm` and its
   `.sha256`, `roc-pdf.schema.json` and `SHA256SUMS`.
2. `npm`, `npm-runtimes` and `python` run the package suites on that
   module and wheel, on Linux, macOS and Windows; they never rebuild.
3. `fresh-install` runs `scripts/fresh_install_check.py` on the tarball and
   the wheel on each operating system, and uploads its record.
4. `draft-release` creates a draft GitHub release for the tag with the
   artifacts and the release notes.
5. `publish-npm` (with provenance) and `publish-pypi` (trusted publishing)
   are disabled: they run only on a manual run on a tag with its `publish`
   input checked, and only while the repository variable
   `PUBLISHING_APPROVED` is `true`. Publishing needs the owner's approval.

`scripts/fresh_install_check.py` works in a new directory outside the
repository: an empty npm project runs `npm install <tarball>`, and a new
virtual environment runs `pip install <wheel>` (wasmtime from PyPI). Each
then runs the first example of the "A first document" and "Images, fonts
and other resources" sections of the guide inside the installed package
(the npm README; the wheel's metadata), with only the photograph and fonts
the guide asks for copied in, and must write their PDFs. The two packages
must write the same bytes.

To cut a release: set the version in `npm/package.json` (and its
`package-lock.json`) and `python/pyproject.toml`, write
`docs/releases/<version>.md`, merge, and push the tag `v<version>`. To
check the artifacts locally first, build them as the workflow does
(`scripts/build.py`, `node scripts/build.mjs` and `npm pack` in `npm/`,
`python/build_wheel.py`) and run the fresh-install check on them.
