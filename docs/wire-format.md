# Wire format

How the request a caller sends maps onto the roc-pdf `Pdf` facade.
`shim/platform/Wire.roc` is the definition; the glue rules that turn it into
JSON are in [contributing.md](contributing.md#wire-types), and
`shim/app/ToDocument.roc` is the mapping. Which facade items the wire covers,
defers or excludes, and why, is recorded in
[`shim/app/FACADE_COVERAGE.md`](../shim/app/FACADE_COVERAGE.md).

## Design rules

- **Facade names, diagnostic paths.** Every field and tag carries the
  facade's own name: a `Block` tag is the `Pdf` constructor it maps to
  (`rich_paragraph`, `keep_with_next`), and a field is the props field
  (`body_rows`, `associated_files`). Where the package's diagnostic paths
  name a field differently, the wire follows the path, so that
  `Diagnostics.roc` can translate a path such as
  `templates.first.header.end[0].inlines[0]` by walking the request: the
  document's `page_templates` is `templates`, furniture items are
  `{ "type": "furniture_text", "inlines": [...] }`, and `keep_with_next` holds
  `contents`.
- **Defaults stay in the package.** A props field with a default (`??`) is
  `[Set(T), Unset]` on the wire, so it may be omitted. `ToDocument.roc` maps
  an omitted field to the facade's own default value (`Pdf.Options.default`,
  `Theme.default`, or a props record built with only its required fields),
  never to a copy of it. Facade tags that mean "none" (`NoTemplates`,
  `no_region`, `NoBackdrop`, `Unavailable`, `Unnamed`, `FromScopes`,
  `Omitted`) are an absent field.
- **Bytes are resource keys.** A facade `List(U8)` field keeps its name
  (`bytes`, `pixels`) and holds a `Str` key into the request's resource
  table. Every supplied resource must be referenced
  (`wire.unreferenced_resource`), named once (`wire.duplicate_resource`), and
  every key must be supplied (`wire.missing_resource`, with the key's JSON
  Pointer).
- **Lengths.** A `Layout.Unit` is a `Length`: `{ "points": 12 }` (an `I32`,
  `Layout.Unit.points`) or `{ "millipoints": 12500 }` (an `I64`,
  `Layout.Unit.millipoints`), the facade's two run-time constructors. Both
  are exact; nothing is rounded.
- **Colors** are `{ "type": "srgb8", "red": .., "green": .., "blue": .. }`,
  or `srgb16`, `gray8` (`level`), `gray16`, as `Color.srgb8` and the others.
- **Fonts.** `options.fonts` is the caller font registry, registered in
  order: `{ "type": "file", "name": .., "bytes": .., "scripts": ["Latn"],
  "provision": "built_in" }` or `{ "type": "built_in", "name": .. }`
  (`register_built_in`). The theme names faces by these `name`s
  (`wire.unknown_face` otherwise). Font validation limits are given all
  together or not at all, because the package exposes only
  `Font.ValidationLimits.default` and `make`. Absent `fonts` is `BuiltIn`.
- **Options** carry every facade limit: `max_pages`, `budgets`,
  `metadata_budgets`, `attachment_budgets`, `form_budgets`, `image_budgets`,
  `source_budgets` and `artifact_text_budgets`, each field optional.
  `chunk_retention` is absent because the module returns one buffer. The
  shim's own limits (JSON size, depth and nodes, resource count and bytes,
  live memory) are not in the request; they are `rp_render` arguments.

## Mapping failures

The mapping can fail only where the request names something it must supply,
and each failure is a diagnostic with a JSON Pointer, never a substitute:

| Feature | Error | Cause |
| --- | --- | --- |
| `wire.unreferenced_resource` | `invalid_resource` | A supplied resource no field names (no `path`) |
| `wire.duplicate_resource` | `invalid_resource` | Two resources with one name |
| `wire.missing_resource` | `invalid_resource` | A key with no resource, at the key's field |
| `wire.duplicate_font_name` | `invalid_request` | Two `options.fonts` entries with one `name` |
| `wire.unknown_face` | `invalid_request` | A face name not in `options.fonts` |
| `wire.font_policy` | `invalid_request` | `font_selection` is a policy but `options.fonts` is absent |
| `font.invalid_resource` | `invalid_resource` | The package rejected a font, at its `options.fonts` entry |
| `font.invalid_policy` | `invalid_resource` | The package rejected the font policy |
| `wire.keep_with_next_contents` | `invalid_request` | `keep_with_next.contents` does not hold exactly one block |
| `wire.page_break_placeholder` | `invalid_request` | `page_break.page_break` is not `true` |

## Shapes that differ from the facade

- **`keep_with_next`** takes `keep` and `contents`, a list that must hold
  exactly one block, because the package reports the kept block at
  `contents[i].contents[0]`.
- **`page_break`** is `{ "type": "page_break", "page_break": true }`. The glue
  spec cannot yet encode a payload-free tag in a union whose other tags
  carry records; when it can, the field goes away.
- **Cells.** `Pdf.cell` and `Pdf.header_cell` are `data` and `header` cells
  without `layout`; with `layout` (the `CellProps` record) they are
  `cell_with` and `header_cell_with`.
- **Drawing text.** A `text` command with a `role` is `Drawing.text_in`.
- **Theme text styles.** `Theme.BodyStyle`, `TitleStyle` and `HeadingStyle`
  share one wire type, `TextStyle`; an omitted field keeps the default of
  the style it fills.
- **Document templates** are `templates`, the package's path segment, not
  the props field `page_templates`; a page scope's templates keep
  `page_templates`, as the package's paths do.
- **Nested inline paths.** `Inline` is a keyed union (`{ "strong": [...] }`,
  `"line_break"`), so a package path below the first inline level, such as
  `contents[2].inlines[1].inlines[0]`, does not translate and the diagnostic
  has no `path` (its `details` keep the package path). Translating it needs
  inline containers as records with an `inlines` field, which needs the glue
  spec to allow payload-free tags (`line_break`, `page_label`,
  `running_label`) in a union of records; the same change removes the
  `page_break` placeholder.
