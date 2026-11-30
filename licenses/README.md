# Licences of the bundled components

The bindings themselves are under the Universal Permissive License 1.0 (the
package's `LICENSE`). The npm package and the Python wheel each ship
`roc_pdf.wasm`, one WebAssembly module, and the module holds compiled code
and data from the components below. This directory has each one's licence
or notice, and both packages ship it unchanged.

| Component | Version | What reaches the module | Licence | File |
| --- | --- | --- | --- | --- |
| [roc-pdf](https://github.com/lukewilliamboswell/roc-pdf) | 0.7.0 | The PDF generator | UPL-1.0 | `roc-pdf-LICENSE.txt` |
| RocPdfSans Regular, in roc-pdf | 0.7.0 | roc-pdf's built-in face, generated from Inter 4.1 | SIL Open Font License 1.1 | `Inter-OFL.txt` |
| ICC sRGB2014 profile, in roc-pdf | sRGB2014 (v2) | The profile embedded in every PDF, unmodified | ICC profile licence | `sRGB2014-ICC-LICENSE.txt` |
| [roc-font](https://github.com/lukewilliamboswell/roc-font) | 0.2.0 | Font parsing, subsetting and shaping, and its Unicode tables | UPL-1.0 | `roc-font-LICENSE.txt` |
| Inter, in roc-font | 4.1 | Four packaged faces, unmodified | SIL Open Font License 1.1 | `Inter-OFL.txt` |
| Merriweather, in roc-font | 4.009 | Four packaged faces, unmodified; "Merriweather" is a Reserved Font Name | SIL Open Font License 1.1 | `Merriweather-OFL.txt` |
| Fira Code, in roc-font | 6.2 | Two packaged faces, unmodified | SIL Open Font License 1.1 | `FiraCode-OFL.txt` |
| [roc-deflate](https://github.com/lukewilliamboswell/roc-deflate) | 0.4.0-rc4 | DEFLATE compression of PDF streams | Apache-2.0 | `roc-deflate-LICENSE.txt` |
| [libdeflate](https://github.com/ebiggers/libdeflate), ported by roc-deflate | | The compressor's algorithm and tables, ported to Roc | MIT | `libdeflate-COPYING.txt` |
| [roc-lang/unicode](https://github.com/roc-lang/unicode) | 4.4.0 (roc-pdf), 4.3.3 (roc-parser) | Segmentation, bidirectional and case tables | UPL-1.0 | `roc-lang-unicode-LICENSE.txt` |
| Unicode Character Database and CLDR data | | Tables generated from Unicode data, in roc-lang/unicode and roc-font | Unicode License v3 | `Unicode-LICENSE-V3.txt` |
| [roc-parser](https://github.com/lukewilliamboswell/roc-parser) | 6.0.0 | The JSON parser of the request | UPL-1.0 | `roc-parser-LICENSE.txt` |
| [Roc](https://github.com/roc-lang/roc) builtins and runtime | nightly-2026-11-27-f79ae91 | The standard library and its runtime support | UPL-1.0 | `roc-LICENSE.txt` |
| simdutf, in Roc's builtins | | The UTF-8 validation tables in `src/builtins/utf8.zig` | MIT (dual-licensed with Apache-2.0) | `simdutf-LICENSE.txt` |
| [Zig](https://ziglang.org) standard library and compiler-rt | 0.17.1 | The host's allocator and Roc's builtins, compiled by Zig with `-fcompiler-rt` | MIT | `zig-LICENSE.txt` |

Notes:

- Zig's compiler-rt includes routines ported from LLVM's compiler-rt, which
  is under Apache-2.0 with the LLVM exception; the exception waives the
  notice requirement for compiled code.
- Nothing else is shipped: the npm package has no runtime dependencies, and
  the Python package's one dependency, wasmtime, is installed separately
  under its own licence. The fonts in this repository's `corpus/` are test
  data and are in neither package.
- When a pin in `pins.json` changes, check the new release's licences and
  notices and update this table and its files in the same change.
