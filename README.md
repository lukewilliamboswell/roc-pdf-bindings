# roc-pdf-bindings

JavaScript and Python bindings for
[roc-pdf](https://github.com/lukewilliamboswell/roc-pdf), a pure Roc PDF
2.0 generator. Both packages run one WebAssembly module and produce the
same bytes native roc-pdf produces for the same document.

**Status: experimental, 0.x.** The packages follow roc-pdf's `0.x` facade
and may change in any minor release. They are not on npm or PyPI yet; each
release attaches the npm tarball and the Python wheel.

- **Guides:** [JavaScript and TypeScript](npm/README.md) (Node 22 and
  later, Deno, Bun, browsers) and [Python](python/README.md) (CPython 3.11
  and later).
- **Reference:** every [wire type](docs/reference.md), the
  [JSON Schema](schema/roc-pdf.schema.json), how the request maps onto
  roc-pdf ([wire-format.md](docs/wire-format.md)), and the
  [limits](docs/limits.md) every render runs under.
- **Releases:** [release notes](docs/releases/), starting with
  [0.1.0](docs/releases/0.1.0.md).
- **Contributing:** [contributing.md](docs/contributing.md) for the build,
  the layout and the tests, and [design.md](docs/design.md) for the
  decisions, versions and roadmap.
- **Licences:** UPL-1.0 ([LICENSE](LICENSE)); the components compiled into
  the module are listed in [licenses/](licenses/README.md).

```sh
python3 scripts/build.py      # dist/roc_pdf.wasm
python3 scripts/test.py       # every test suite
```
