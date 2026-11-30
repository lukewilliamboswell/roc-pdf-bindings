# roc-pdf-bindings

JavaScript and Python bindings for
[roc-pdf](https://github.com/lukewilliamboswell/roc-pdf), a pure Roc PDF
2.0 generator. Both packages run one WebAssembly module and produce the
same bytes native roc-pdf produces for the same document.

**Status: experimental, 0.x.** The packages follow roc-pdf's `0.x` facade
and may change in any minor release.

## Install

Download the npm tarball or Python wheel from the
[latest GitHub release](https://github.com/lukewilliamboswell/roc-pdf-bindings/releases/latest).
Both packages include the WebAssembly renderer and can be installed without
Roc or Zig.

```sh
# JavaScript and TypeScript
npm install ./roc-pdf-0.1.0.tgz

# Python
python -m pip install ./roc_pdf-0.1.0-py3-none-any.whl
```

Use the filename you downloaded. The JavaScript package has no runtime
dependencies. For Python, pip installs `wasmtime` as a dependency.

## Documentation

- **Guides:** [JavaScript and TypeScript](npm/README.md) (Node 20 and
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
