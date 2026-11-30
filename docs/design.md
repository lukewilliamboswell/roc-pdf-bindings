# Design

Why the bindings are built the way they are: the decisions that constrain
any change, the evidence behind them, the assumptions that are cheap to
revisit, how versions work, and what comes next. How each part works is in
[contributing.md](contributing.md).

## Architecture

A render passes through three layers inside one WebAssembly module, and
one Roc module of wire types defines everything a caller sees.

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
  roc-pdf package, unchanged                JSON Schema, reference
```

1. The caller builds a typed document tree with the generated constructors.
2. The wrapper serialises it to JSON, copies the JSON and each resource
   into module memory, and calls `rp_render`.
3. The Zig host hands the bytes to the Roc entrypoint as `List(U8)` values.
4. The shim parses the JSON under limits, decodes it into wire values and
   maps them to the `Pdf.*` constructors.
5. It calls `Pdf.prepare` and `Pdf.to_bytes_prepared` and returns the PDF,
   or the diagnostics as JSON.
6. The wrapper copies the result out and returns bytes or raises a typed
   error.

The module performs no I/O and imports nothing from its embedder; every
effect stays in the wrapper, matching roc-pdf's pure-output design.

## Decisions

Each of these constrains changes; reversing one is a design change, not a
refactor.

- **One artifact.** The same `roc_pdf.wasm` runs under Node, browsers,
  Deno, Bun and Python. There are no per-platform native libraries, so a
  release is one module wrapped twice.
- **JSON as the document description.** The typed Roc facade cannot cross
  a C boundary, so the wrappers serialise a document tree and Roc decodes
  it. Binary resources travel beside the JSON as a table of named byte
  buffers, never inside it.
- **`Wire.roc` is the single definition.** A custom `roc glue` spec
  generates the JSON Schema, the TypeScript types, the Python types, the
  Roc decoder and the type reference from it, and CI fails on any drift.
  Hand-written wrapper code is limited to loading the module, calling it
  and mapping errors.
- **Facade names and diagnostic paths.** Wire fields and tags carry the
  facade's names, and follow roc-pdf's diagnostic path segments where those
  differ, so a package diagnostic's path translates to a JSON Pointer by
  walking the request ([wire-format.md](wire-format.md)).
- **Defaults stay in roc-pdf.** An omitted field maps to the facade's own
  default, never to a copy of it, so a roc-pdf default change reaches the
  bindings unchanged.
- **Named constructor arguments.** The glue type table carries no source
  order (tags arrive sorted, fields in layout order), so constructors take
  named arguments; positional shorthand is only for one-field payloads.
- **Recursion through `List`, no `Box`.** The glue sees a union that holds
  itself through `List` as an ordinary list entry, so wire types need no
  boxes.
- **A glue-only platform.** `shim/platform/schema-root.roc` has one
  provided function of type `Wire.Request -> Wire.Response`, which puts
  every wire type in the type table; the shipping platform takes bytes.
- **Zero-copy request buffers.** `rp_alloc` allocates a Roc list with the
  generated `RocList.allocate` and returns its data pointer, so a filled
  buffer becomes a render argument without a copy.
- **Shim limits outside the request.** The six limits are `rp_render`
  arguments, because the parser must be bounded before it reads the JSON
  ([limits.md](limits.md)).
- **`--opt=speed`.** `--opt=size` does not build for `wasm32` with the
  pinned compiler: LLVM 21 and 22 crash in the WebAssembly backend
  ([roc-lang/roc#13579](https://github.com/roc-lang/roc/issues/13579)).
  Measured on a native arm64 build of the same shim, size mode cut code
  from 11.7 MB to between 2.9 and 4.7 MB but rendered 2.5 to 100 times
  slower, and the compressed library stayed near 7 MB because the
  embedded fonts dominate. Fonts, not the optimisation mode, are the size
  lever (see the roadmap).
- **Instance reuse.** Allocation and deallocation balance exactly over
  many renders, so wrappers keep one instance per thread and replace it
  only after a trap or past a 128 MiB memory threshold.
- **wasmtime only, in Python.** It compiles to native code, and its
  on-disk compilation cache makes the multi-second first compile a
  once-per-machine cost. There is no interpreter fallback, because a silent
  tenfold slowdown is worse than a clear install error.
- **A separate repository.** roc-pdf stays a pure Roc package with no
  native or Python dependency. Anything the bindings need from it is raised
  as a roc-pdf issue, never patched here.

## Evidence

The November 2026 experiments used Roc 0.1.0-RC2 and the original nightly
pin, Zig 0.17.1, Node 23.9 and wasmtime 41 and 51.

| Question | Finding |
| --- | --- |
| Does a custom glue spec see names? | Yes: nominal types arrive qualified (`Wire.Block`) with every field and tag name. |
| Is `[Set(T), Unset]` recognisable? | Yes, as a union named `SetOrUnset`, once per payload type. |
| What happens to structural types? | A record payload arrives as `__AnonStruct_<hash>`, a structural union with a synthetic name; so only anonymous record payloads are allowed. |
| Does roc-pdf run on `wasm32`? | Yes, byte-identical to a native build from Node and Python. |
| How large is the module? | About 22.5 MB raw and 7.2 MB packed. Most of it is data, mainly the packaged fonts and Unicode tables. |
| How much memory? | The skeleton peaks at about 0.5 MB of live heap and a 200-row table at about 6.2 MB; linear memory stays at its first-render size over 1,000 renders. |
| Is the stack enough? | The engines' native stacks bind before the 8 MiB shadow stack, which sets the `max_json_depth` ceiling of 256 ([limits.md](limits.md#the-stack)). |
| Do Python threads scale? | Yes: renders release the GIL, giving 2.7 times one thread's throughput on 4 threads and 4.0 times on 8. |
| Can diagnostics point into the request? | Yes: roc-pdf's authored paths translate to JSON Pointers by walking the request. |

The compiler update for roc-pdf 0.7.0 increased the WebAssembly data section
from about 8.4 MB to 16.2 MB. The module is now about 30.3 MB raw and 11 MB
packed.

## Assumptions

Each was made so work could proceed and is cheap to change:

- **Licence.** The bindings use UPL-1.0, as roc-pdf does.
- **Names.** `roc-pdf` on npm and PyPI, and `roc_pdf` as the Python import,
  are working names until publishing is approved.
- **Toolchain drift.** The Roc compiler and the glue input are pre-1.0.
  `pins.json` and the drift check turn any change into one deliberate
  update.
- **Facade drift.** roc-pdf is on `0.x`. `ToDocument.roc` failing to
  compile is the intended alarm for a facade change, and the schema
  version absorbs breaking changes.

## Versions

Three version numbers exist. Each package release bundles one exact
module, so they cannot be mismatched at run time.

| Version | Changes when | Visible as |
| --- | --- | --- |
| Schema version (integer) | A request that used to be valid stops being valid or changes meaning | The request's `schema` field |
| Module ABI version (integer) | An export is added, removed or changes signature or meaning | `rp_abi_version()` |
| Package version (semver, shared by npm and PyPI) | Any release | The registries, `versions()` |

- **Pre-1.0.** The packages stay on `0.x` while roc-pdf's facade does, and
  are labelled experimental.
- **One package version.** `npm/package.json` and `python/pyproject.toml`
  carry the same version; each package's build refuses a disagreement, and
  the release workflow refuses a tag that does not name it.
- **Traceability.** `versions()` reports the package version, the roc-pdf
  release, the Roc compiler and the module's SHA-256.
- **Updating roc-pdf.** Changing the pinned bundle is a normal change:
  update the pin, fix `ToDocument.roc` until it compiles, extend the wire
  types and `FACADE_COVERAGE.md` for new capabilities, regenerate, review
  the licences in `licenses/`, and refresh the expected hashes with an
  explanation of why the bytes changed.
- **Releases.** A `v<version>` tag runs `.github/workflows/release.yml`
  ([contributing.md](contributing.md#releases)). Release notes live in
  [releases/](releases/), describe user-visible changes and migration only,
  and link to roc-pdf's notes for changes in output.

## Roadmap

Follow-ups, roughly in priority order, each to become a GitHub issue when
picked up:

1. Publishing to npm and PyPI, once the owner approves: the release
   workflow's publish jobs are written and disabled.
2. A short pointer from roc-pdf's README to the published bindings.
3. Moving the packaged font families out of the module, as resources, to
   cut its size.
4. Chunked output over `Pdf.to_chunks`.
5. The deferred facade items: fixed-page documents and form fields, the
   rendering report and `RocFont.register`
   ([FACADE_COVERAGE.md](../shim/app/FACADE_COVERAGE.md)).
6. `Pdf.measure_custom_content` and custom blocks.
7. A command-line renderer built from the same shim, for other languages.
8. Widening the corpus to roc-pdf's whole example gallery.
9. A CI check that runs `roc bump` against the pinned roc-pdf on each pin
   update and fails if the public API grew without a matching
   `FACADE_COVERAGE.md` entry.
10. Scaling evidence: render a small and a large generated document of the
    same shape and record time and peak live bytes, to catch super-linear
    decoding or mapping.
