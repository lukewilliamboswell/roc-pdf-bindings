# roc-pdf-bindings

JavaScript and Python bindings for
[roc-pdf](https://github.com/lukewilliamboswell/roc-pdf), a pure Roc PDF 2.0
generator.

**Status: in development.** One document renders from Node and Python through
the WebAssembly module, byte-identical to native roc-pdf. The experimental
npm package is in [npm/](npm/README.md), tested on Node, Deno, Bun and
headless Chrome; it is not published, and the Python package does not exist
yet. Build and contributor notes are in
[docs/contributing.md](docs/contributing.md), and the limits every render
runs under in [docs/limits.md](docs/limits.md); the remaining design and work
plan is in [docs/plan.md](docs/plan.md), a temporary scaffold.

```sh
python3 scripts/build.py      # dist/roc_pdf.wasm
python3 scripts/test.py       # every test suite
```
