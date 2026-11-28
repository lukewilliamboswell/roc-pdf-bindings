# Facade coverage

Every public item of the roc-pdf `Pdf` facade at the pinned release
(`pins.json`, `roc_pdf`), and the parts of `Theme`, `Font`, `Image`,
`Scene`, `Color`, `Layout` and `Metadata` that its props and options use.
Each is **covered** (a wire type and a mapping in `ToDocument.roc`),
**deferred** (in scope for the bindings, not mapped yet) or **excluded**
(out of scope for the bindings), with the reason. When the pin changes, add
every new public item here before the change lands.

Counts, by row: 77 covered, 4 deferred, 18 excluded.

## Document

| Item | Status | Wire |
| --- | --- | --- |
| `Pdf.document`, `DocumentProps` (`contents`, `language`, `title`, `created`, `modified`, `outline`, `page_labels`, `page_templates`) | covered | `Document` (`page_templates` is `templates`) |
| `Pdf.with_associated_files`, `AssociatedFile`, `AttachmentRelationship`, `AttachmentNecessity` | covered | `Document.associated_files`, `AssociatedFile` |
| `Metadata.TimestampInput` (`Explicit`, `Omitted`) | covered | `created`, `modified` absent is `Omitted` |
| `Document.OutlineEntry`, `PageLabelRange`, `PageLabelStyle` | covered | `OutlineEntry`, `PageLabelRange`, `PageLabelStyle` |
| `PageTemplates` (`Templates`, `NoTemplates`) | covered | `Document.templates`, `PageTemplates`; absent is `NoTemplates` |
| `Pdf.fixed_document`, `Pdf.fixed_page` and the page builder (`place`, `background`, `overlay`, `with_paint_order`, `finish`) | deferred | A second authoring mode with its own builder; follows the flow facade |
| `place_text_field`, `place_checkbox`, `TextFieldProps`, `InitialTextFieldValue`, `CheckboxProps`, `CheckboxState` | deferred | Fields exist only on fixed pages; `FormBudgets` and `AccessibleForm` are carried already |

## Blocks

| Item | Status | Wire `Block` tag |
| --- | --- | --- |
| `title` | covered | `Title` |
| `heading` | covered | `Heading` |
| `paragraph` | covered | `Paragraph` |
| `rich_paragraph` | covered | `RichParagraph` |
| `bullets` | covered | `Bullets` |
| `bullet_list`, `list_item`, `ListItem` | covered | `BulletList`, `ListItem` |
| `numbered_list`, `NumberedList`, `NumberStyle` | covered | `NumberedList`, `NumberStyle` |
| `page_break` | covered | `PageBreak` |
| `keep_together` | covered | `KeepTogether` |
| `keep_with_next`, `Keep` | covered | `KeepWithNext` (`contents` holds exactly one block) |
| `spacer` | covered | `Spacer` |
| `part`, `section`, `division` | covered | `Part`, `Section`, `Division` |
| `scoped`, `Theme.Scope` | covered | `Scoped`, `ThemeScope` |
| `figure`, `FigureProps`, `FigureFit` | covered | `Figure`, `FigureFit` |
| `anchored_figure` | covered | `AnchoredFigure` |
| `caption`, `no_caption` | covered | `Caption` |
| `decoration`, `DecorationProps`, `DecorationLayer` | covered | `Decoration`, `DecorationLayer` |
| `callout`, `Callout`, `CalloutPanel` | covered | `Callout`, `CalloutPanel`, `Border` |
| `source_block`, `SourceBlockProps`, `SourceTabs`, `SourceForeground`, `Font.SourceFace` | covered | `SourceBlock`, `SourceTabs`, `SourceForeground`, `SourceFace` |
| `contents_entry`, `ContentsEntryProps` | covered | `ContentsEntry` |
| `generated_contents`, `GeneratedContentsProps` | covered | `GeneratedContents`, `ContentsTitle`, `ContentsScope` |
| `bibliography`, `BibliographyEntry` | covered | `Bibliography` |
| `index`, `IndexProps` | covered | `Index`, `IndexEntry` |
| `table`, `TableProps`, `RowSplit` | covered | `Table` |
| `footnote_definition`, `FootnoteProps` | covered | `FootnoteDefinition` |
| `multi_column`, `ColumnProps` | covered | `MultiColumn` |
| `link`, `internal_link` | covered | `Link`, `InternalLink` |
| `destination_heading`, `destination_paragraph` | covered | `DestinationHeading`, `DestinationParagraph` |
| `page_scope`, `PageScopeProps` | covered | `PageScope`, `ScopeTemplates` |
| `custom_block`, `CustomBlock` | excluded | Advanced boundary: the caller measures the block itself |
| `measure_custom_content` | excluded | Advanced boundary, and a query rather than a document |
| `custom_layout` | excluded | Always rejects (`layout.custom`); reserves a feature name |
| `complex_table`, `footnote`, `side_content`, `generated_reference` | excluded | Always reject with a feature diagnostic; they reserve names and carry no content |

## Inline content

| Item | Status | Wire `Inline` tag |
| --- | --- | --- |
| `text`, `emphasis`, `strong`, `code`, `quote` | covered | `Text`, `Emphasis`, `Strong`, `Code`, `Quote` |
| `inline_link`, `inline_internal_link` | covered | `InlineLink`, `InlineInternalLink` |
| `in_language`, `expansion`, `line_break` | covered | `InLanguage`, `Expansion`, `LineBreak` |
| `citation`, `footnote_marker` | covered | `Citation`, `FootnoteMarker` |
| `page_reference`, `PageReferenceProps`, `PageReferenceNumbering` | covered | `PageReference`, `PageReferenceNumbering` |
| `flow_page_reference`, `FlowPageReferenceProps` | covered | `FlowPageReference` |
| `running_label`, `page_number`, `page_label`, `total_pages`, `reserved_width` | covered | `RunningLabel`, `PageNumber`, `PageLabel`, `TotalPages`, `ReservedWidth` |

## Tables

| Item | Status | Wire |
| --- | --- | --- |
| `row`, `Row` | covered | `Row` |
| `cell`, `header_cell`, `Cell`, `Scope` | covered | `Cell.Data`, `Cell.Header` without `layout` |
| `cell_with`, `header_cell_with`, `CellProps`, `HeaderCellProps`, `CellAlign`, `CellFill`, `CellKey`, `HeaderAssociations` | covered | `Cell` with `layout`, `CellProps`, `CellAlign` |
| `Column`, `Align`, `Document.ColumnWidth` | covered | `Column`, `Align`, `ColumnWidth` |
| `Document.Cell.spanning`, `aligned`, `shaded`, `row_spanning` | covered | The same facts as `CellProps` (`column_span`, `align`, `fill`, `row_span`) |

## Page templates and furniture

| Item | Status | Wire |
| --- | --- | --- |
| `first_page_template`, `FirstPageTemplateProps` | covered | `FirstPageTemplate` |
| `page_template`, `PageTemplateProps` | covered | `PageTemplate` |
| `region`, `RegionProps`, `Backdrop`, `no_region` | covered | `Region`; an absent region is `no_region` |
| `lead_region`, `no_lead`, `LeadRegion` | covered | `LeadRegion`; absent is `no_lead` |
| `furniture_text`, `furniture_image`, `Furniture` | covered | `Furniture.FurnitureText`, `Furniture.FurnitureImage` |

## Drawings, images and color

| Item | Status | Wire |
| --- | --- | --- |
| `Scene.Drawing.empty`, `path`, `image`, `group`, `text`, `text_in`, `rectangle` | covered | `Drawing`, `DrawingCommand` |
| `Scene.PathBuilder` (`move_to`, `line_to`, `cubic_to`, `rectangle`, `close`, `finish`), `Scene.PathSegment` | covered | `PathSegment`, `CubicTo`. Out-of-order segments currently fail as `internal` rather than an authoring error ([roc-pdf#124](https://github.com/lukewilliamboswell/roc-pdf/issues/124)) |
| `Scene.AuthorPathStyle`, `solid_fill`, `solid_stroke` | covered | `PathStyle` |
| `Scene.Label`, `LabelAlign`, `LabelFace` | covered | `Label`, `Align`, `InlineRole` |
| `Scene.AuthorGroupKind` (clip, opacity, soft mask) | excluded | No `Drawing` constructor produces them; the package reports them unavailable |
| `Scene.Drawing.command_count`, `commands` | excluded | Inspection of a drawing, not authoring |
| `Image.Source.jpeg_srgb`, `gray8`, `rgb8`, `AlphaPlane`, `Dimensions`, `OrientationPolicy` | covered | `ImageSource`, `PackedImage`, `JpegImage`, `AlphaPlane`, `Dimensions`, `OrientationPolicy` |
| `Image.Source.inspect`, `SourceView` | excluded | Inspection, not authoring |
| `Color.srgb8`, `srgb16`, `gray8`, `gray16`, `SourceValue` | covered | `Color`. roc-pdf 0.5.0 paints no gray source color: a `gray8` or `gray16` paint is `color.unsupported` (`unsupported_feature`) ([roc-pdf#128](https://github.com/lukewilliamboswell/roc-pdf/issues/128)) |
| ICC profiles | excluded | The facade takes no caller ICC profile; output uses the packaged sRGB profile |
| `Layout.Unit.points`, `millipoints`, `Layout.Point`, `Size`, `Rect`, `Layout.rect` | covered | `Length`, `Point`, `Size`, `Rect` |

## Fonts and theme

| Item | Status | Wire |
| --- | --- | --- |
| `Options.fonts`, `FontSource` (`BuiltIn`, `Registered`) | covered | `Options.fonts`; absent is `BuiltIn` |
| `Font.Registry.empty`, `register`, `Registration`, `ShapingProvision`, `Script` | covered | `Font.File` |
| `Font.Registry.register_built_in` | covered | `Font.BuiltIn` |
| `Font.ValidationLimits.default`, `make` | covered | `FontLimits`, all four together (the package exposes no partial override) |
| `Font.Registry.with_policy`, `Theme.FontSelection` | covered | `FontSelection.Policy` names the faces |
| `Font.Registry.register_packaged` | excluded | Takes a `KernelBuiltInFonts.Slot`, which the package does not expose |
| `Font.Registry.store`, `prepared_face`, `policy_faces`, `plan` | excluded | Advanced boundary |
| `RocFont.register`, `RocFont.theme`, `RocFont.Faces` | deferred | Registers the ten packaged faces beside caller fonts; needs a naming scheme for the faces it returns. `Theme.family: BuiltIn(...)` already selects the packaged families |
| `RocFont.licenses` | excluded | The packages ship the same licence texts as files, in `licenses/` |
| `Theme` (every field: `body`, `bullet_indent`, `face`, `family`, `font_selection`, `furniture`, `headings`, `inline`, `international_text`, `latin_shaping`, `link`, `page_margin`, `paragraph_spacing`, `source_code`, `table`, `title`) | covered | `Theme` |
| `BodyStyle`, `TitleStyle`, `HeadingStyle`, `FaceChoice`, `FamilyChoice`, `FurnitureStyle`, `Headings`, `LevelStyle` | covered | `TextStyle`, `FaceChoice`, `FamilyChoice`, `FurnitureStyle`, `Headings` |
| `InlineRoles`, `InlineStyle`, `StrongEmphasisStyle`, `InlineColor`, `InlineFont`, `InlineScale`, `Font.FamilySelection`, `Font.FamilyFaces` | covered | the same names, `FamilySelection`, `FamilyFaces` |
| `LinkStyle`, `LinkUnderline`, `PageMargin`, `TableStyle`, `BodyFills`, `TableRule`, `TableFill`, `Font.SourceDefault` | covered | the same names, `Fill`, `SourceDefault` |
| `Theme.body_style`, `title_style`, `heading_level_style` and the other resolved-style readers | excluded | Read a theme; not authoring |

## Options and output

| Item | Status | Wire |
| --- | --- | --- |
| `Options.profile`, `Profile` | covered | `Profile` |
| `Options.wtpdf`, `WtpdfDeclaration` | covered | `WtpdfDeclaration` |
| `Options.page_size`, `PageSize` | covered | `PageSize` |
| `Options.compression`, `Compression` | covered | `Compression` |
| `Options.max_pages` | covered | `max_pages` |
| `Options.budgets`, `Budgets` (all 41 limits) | covered | `Budgets` |
| `Options.metadata_budgets`, `attachment_budgets`, `form_budgets`, `image_budgets`, `source_budgets`, `artifact_text_budgets` | covered | the matching budget records |
| `Options.theme` | covered | `Theme` |
| `Options.chunk_retention`, `ChunkRetention` | excluded | Applies only to chunked output |
| `prepare`, `to_bytes_prepared`, `Prepared` | covered | The shim's render path |
| `to_bytes`, `to_bytes_with` | covered | Byte-identical to `prepare` then `to_bytes_prepared` |
| `to_chunks`, `to_chunks_with`, `to_chunks_prepared`, `next_chunk`, `Encode`, `ChunkStep` | excluded | Chunked output is a follow-up (`docs/design.md`, Roadmap) |
| `prepare_with_report`, `Report` and its records, `ReportProps`, `ReportBudget` | deferred | A second output beside the PDF; needs a response shape |
| `Error`, `Conformance.Diagnostic`, `DiagnosticBatch` | excluded | Output, mapped by `Diagnostics.roc`, not by the wire types |
| `Feature` | excluded | Carried inside diagnostics only |
| `claims_for_profile`, `Conformance.ClaimSet` | excluded | Conformance internals |
| `Conformance.ResourcePolicy` | excluded | Not part of `Pdf.Options`; an internal stage limit |
