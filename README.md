# roc-pdf-bindings

JavaScript and Python bindings for
[roc-pdf](https://github.com/lukewilliamboswell/roc-pdf), a pure Roc PDF 2.0
generator.

**Status: in development.** The corpus, five roc-pdf examples and documents
that cover every wire type, renders from Node and Python through the
WebAssembly module, byte-identical to native roc-pdf. The experimental
npm package is in [npm/](npm/README.md), tested on Node, Deno, Bun and
headless Chrome, and the experimental Python package is in
[python/](python/README.md), tested on CPython 3.11 to 3.15; neither is
published. Build and contributor notes are in
[docs/contributing.md](docs/contributing.md), and the limits every render
runs under in [docs/limits.md](docs/limits.md); the remaining design and work
plan is in [docs/plan.md](docs/plan.md), a temporary scaffold.

```sh
python3 scripts/build.py      # dist/roc_pdf.wasm
python3 scripts/test.py       # every test suite
```
