## The wire types: the single definition of the request and response format.
##
## Every JSON document a wrapper sends, and every generated type in the
## JavaScript and Python packages, is a mechanical image of the types below
## (see docs/contributing.md and docs/wire-format.md). Change the format here, then run
## `scripts/regenerate.py`.
##
## This module imports nothing, holds only plain data, and declares every
## type as a nominal type inside `Wire` so the glue type table names it
## `Wire.<Name>`.
##
## The types mirror the `Pdf` facade of roc-pdf. Conventions, each applied
## everywhere:
##
## - A field or tag carries the facade's own name, so a package diagnostic
##   path such as `contents[2].inlines[1]` names wire fields.
## - A facade field with a default (`??`) is `[Set(T), Unset]`; `Unset`
##   keeps the facade's default.
## - A facade `List(U8)` field keeps its name and holds a `Str` key into the
##   request's resource table.
## - A `Layout.Unit` is a `Length`, written in whole points or millipoints as
##   the facade's `Layout.Unit.points` and `Layout.Unit.millipoints` are.
## - A face of the font registry is named by the `name` its `Font` entry
##   declares.
Wire := [].{
	## One render request. `schema` is the integer schema version.
	Request := { document : Document, options : Options, schema : U32 }

	## The rejection response body. A successful render returns PDF bytes,
	## which are not JSON and have no wire type.
	Response := { diagnostics : List(Diagnostic), error : ErrorKind, truncated : Bool }

	## `Internal` is a defect in roc-pdf or the bindings, not a problem with
	## the request: its diagnostics have code `internal_invariant`.
	ErrorKind := [Internal, InvalidDocument, InvalidRequest, InvalidResource, LimitExceeded, UnsupportedFeature]

	## One finding. Package diagnostics mirror roc-pdf's
	## `Conformance.Diagnostic`; `path` is a JSON Pointer into the request and
	## `offset` a byte offset into the request JSON, each present only when
	## known exactly.
	Diagnostic := {
		clause_references : List(Str),
		code : Str,
		details : List(Str),
		feature : [Set(Str), Unset],
		message : Str,
		offset : [Set(U64), Unset],
		path : [Set(Str), Unset],
		requirement_ids : List(Str),
		stage : [Set(ValidationStage), Unset],
	}

	ValidationStage := [AuthoringValidation, LoweredPlanValidation, ProfileValidation]

	# -----------------------------------------------------------------------
	# Geometry and color
	# -----------------------------------------------------------------------

	## A `Layout.Unit`: `Points(n)` is `Layout.Unit.points(n)` and
	## `Millipoints(n)` is `Layout.Unit.millipoints(n)` (a thousandth of a
	## point). JSON: `{ "points": 12 }` or `{ "millipoints": 12500 }`.
	Length := [Millipoints(I64), Points(I32)]

	Point := { x : Length, y : Length }

	Size := { height : Length, width : Length }

	## A rectangle by its bottom-left corner and its size, as `Layout.rect`
	## takes it.
	Rect := { height : Length, width : Length, x : Length, y : Length }

	## A `Color.SourceValue`, from `Color.srgb8`, `Color.srgb16`,
	## `Color.gray8` or `Color.gray16`.
	Color := [
		Gray16({ level : U16 }),
		Gray8({ level : U8 }),
		Srgb16({ blue : U16, green : U16, red : U16 }),
		Srgb8({ blue : U8, green : U8, red : U8 }),
	]

	## A solid stroke or rule: its color and width.
	Stroke := { color : Color, width : Length }

	## A solid fill, or none.
	Fill := [Fill(Color), NoFill]

	## Content alignment (`Pdf.Align`), also a drawing label's alignment.
	Align := [Center, End, Start]

	# -----------------------------------------------------------------------
	# Options
	# -----------------------------------------------------------------------

	## `Pdf.Options`. Omitted fields keep the facade defaults. `fonts` absent
	## is `BuiltIn`; present, it is the caller font registry, built in order.
	## `chunk_retention` is absent: the module returns one buffer.
	Options := {
		artifact_text_budgets : [Set(ArtifactTextBudgets), Unset],
		attachment_budgets : [Set(AttachmentBudgets), Unset],
		budgets : [Set(Budgets), Unset],
		compression : [Set(Compression), Unset],
		fonts : [Set(List(Font)), Unset],
		form_budgets : [Set(FormBudgets), Unset],
		image_budgets : [Set(ImageBudgets), Unset],
		max_pages : [Set(U64), Unset],
		metadata_budgets : [Set(MetadataBudgets), Unset],
		page_size : [Set(PageSize), Unset],
		profile : [Set(Profile), Unset],
		source_budgets : [Set(SourceBudgets), Unset],
		theme : [Set(Theme), Unset],
		wtpdf : [Set(WtpdfDeclaration), Unset],
	}

	Profile := [AccessibleArchive, AccessibleArchiveWithFiles, AccessibleForm, Archive, ArchiveWithFiles, Standard]

	WtpdfDeclaration := [DeclareAccessibility, NoWtpdfDeclaration]

	Compression := [Balanced, Fastest, Smallest]

	PageSize := [A4, A4Landscape, Custom(Size), Letter, LetterLandscape]

	## `Pdf.Budgets`.
	Budgets := {
		max_annotations : [Set(U64), Unset],
		max_bibliography_target_bytes : [Set(U64), Unset],
		max_container_depth : [Set(U64), Unset],
		max_content_bytes : [Set(U64), Unset],
		max_content_items : [Set(U64), Unset],
		max_contents_entries : [Set(U64), Unset],
		max_contents_requests : [Set(U64), Unset],
		max_contents_scan_blocks : [Set(U64), Unset],
		max_contents_title_overrides : [Set(U64), Unset],
		max_destination_name_bytes : [Set(U64), Unset],
		max_destinations : [Set(U64), Unset],
		max_drawing_group_depth : [Set(U64), Unset],
		max_flow_reference_layout_work : [Set(U64), Unset],
		max_flow_reference_passes : [Set(U64), Unset],
		max_flow_reference_state_units : [Set(U64), Unset],
		max_font_glyphs : [Set(U64), Unset],
		max_font_mapping_scalars : [Set(U64), Unset],
		max_font_mappings : [Set(U64), Unset],
		max_font_to_unicode_bytes : [Set(U64), Unset],
		max_index_entries : [Set(U64), Unset],
		max_index_locations : [Set(U64), Unset],
		max_index_targets_per_term : [Set(U64), Unset],
		max_index_term_bytes : [Set(U64), Unset],
		max_inline_depth : [Set(U64), Unset],
		max_link_quads : [Set(U64), Unset],
		max_list_depth : [Set(U64), Unset],
		max_objects : [Set(U64), Unset],
		max_outline_depth : [Set(U64), Unset],
		max_outline_entries : [Set(U64), Unset],
		max_outline_title_bytes : [Set(U64), Unset],
		max_page_label_prefix_bytes : [Set(U64), Unset],
		max_page_label_ranges : [Set(U64), Unset],
		max_paint_items : [Set(U64), Unset],
		max_payload_bytes : [Set(U64), Unset],
		max_reference_page_label_bytes : [Set(U64), Unset],
		max_semantic_depth : [Set(U64), Unset],
		max_source_script_runs : [Set(U64), Unset],
		max_table_grid_work : [Set(U64), Unset],
		max_table_key_bytes : [Set(U64), Unset],
		max_text_units : [Set(U64), Unset],
		max_uri_bytes : [Set(U64), Unset],
	}

	## `Pdf.MetadataBudgets`.
	MetadataBudgets := {
		max_language_bytes : [Set(U64), Unset],
		max_title_bytes : [Set(U64), Unset],
		max_xmp_bytes : [Set(U64), Unset],
	}

	## `Pdf.AttachmentBudgets`.
	AttachmentBudgets := {
		max_description_bytes : [Set(U64), Unset],
		max_file_bytes : [Set(U64), Unset],
		max_files : [Set(U64), Unset],
		max_media_type_bytes : [Set(U64), Unset],
		max_total_bytes : [Set(U64), Unset],
	}

	## `Pdf.FormBudgets`. Fields exist only on fixed pages, which the wire
	## does not cover yet; the budgets are carried so every facade limit
	## has an override.
	FormBudgets := {
		max_field_id_bytes : [Set(U64), Unset],
		max_field_label_bytes : [Set(U64), Unset],
		max_fields : [Set(U64), Unset],
	}

	## `Image.Budgets`.
	ImageBudgets := {
		max_decoded_bytes : [Set(U64), Unset],
		max_encoded_bytes : [Set(U64), Unset],
		max_height : [Set(U32), Unset],
		max_identity_comparison_bytes : [Set(U64), Unset],
		max_identity_hash_bytes : [Set(U64), Unset],
		max_markers : [Set(U64), Unset],
		max_resources : [Set(U64), Unset],
		max_width : [Set(U32), Unset],
	}

	## `Pdf.SourceBudgets`.
	SourceBudgets := {
		max_foregrounds : [Set(U64), Unset],
		max_input_bytes : [Set(U64), Unset],
		max_lines : [Set(U64), Unset],
		max_output_bytes : [Set(U64), Unset],
	}

	## `Pdf.ArtifactTextBudgets`.
	ArtifactTextBudgets := {
		max_attached_source_units : [Set(U64), Unset],
		max_attached_sources : [Set(U64), Unset],
		max_drawing_labels : [Set(U64), Unset],
		max_furniture_items : [Set(U64), Unset],
		max_furniture_pieces : [Set(U64), Unset],
		max_page_label_bytes : [Set(U64), Unset],
		max_source_hash_probes : [Set(U64), Unset],
		max_source_inputs : [Set(U64), Unset],
		max_source_script_runs : [Set(U64), Unset],
		max_source_table_slots : [Set(U64), Unset],
		max_text_units : [Set(U64), Unset],
	}

	# -----------------------------------------------------------------------
	# Fonts and theme
	# -----------------------------------------------------------------------

	## One face of the caller font registry (`Font.Registry`), named for the
	## theme to select. `BuiltIn` is `register_built_in`; `File` registers
	## the font bytes of resource `bytes`.
	Font := [
		BuiltIn({ limits : [Set(FontLimits), Unset], name : Str }),
		File({ bytes : Str, limits : [Set(FontLimits), Unset], name : Str, provision : ShapingProvision, scripts : List(Str) }),
	]

	## `Font.ValidationLimits`. The package exposes only its default and a
	## constructor taking all four, so the limits are given together or not
	## at all.
	FontLimits := { max_bytes : U64, max_cmap_mappings : U64, max_glyphs : U64, max_tables : U64 }

	ShapingProvision := [AdvancedRunsRequired, BuiltIn, PackagedCoverageOnly]

	FontFamily := [Mono, Sans, Serif]

	FontStyle := [Bold, BoldItalic, Italic, Regular]

	## `Font.FamilyFaces`: an absent style is `Unavailable`.
	FamilyFaces := {
		bold : [Set(Str), Unset],
		bold_italic : [Set(Str), Unset],
		italic : [Set(Str), Unset],
		regular : Str,
	}

	## `Theme`.
	Theme := {
		body : [Set(TextStyle), Unset],
		bullet_indent : [Set(Length), Unset],
		face : [Set(Str), Unset],
		family : [Set(FamilyChoice), Unset],
		font_selection : [Set(FontSelection), Unset],
		furniture : [Set(FurnitureStyle), Unset],
		headings : [Set(Headings), Unset],
		inline : [Set(InlineRoles), Unset],
		international_text : [Set(InternationalText), Unset],
		latin_shaping : [Set(LatinShaping), Unset],
		link : [Set(LinkStyle), Unset],
		page_margin : [Set(PageMargin), Unset],
		paragraph_spacing : [Set(Length), Unset],
		source_code : [Set(SourceDefault), Unset],
		table : [Set(TableStyle), Unset],
		title : [Set(TextStyle), Unset],
	}

	## `Theme.BodyStyle`, `Theme.TitleStyle` and `Theme.HeadingStyle`, which
	## share one shape; omitted fields keep the defaults of the style the
	## field holds.
	TextStyle := {
		color : [Set(Color), Unset],
		face : [Set(FaceChoice), Unset],
		leading : [Set(Length), Unset],
		size : [Set(Length), Unset],
	}

	FaceChoice := [Face(Str), ThemeFace]

	FamilyChoice := [BuiltIn(FontFamily), FromOptions, Registered(FamilyFaces)]

	## `Policy` names the ordered faces of a registry font policy.
	FontSelection := [Policy(List(Str)), StyleFaces]

	FurnitureStyle := [BodyStyle, Own(TextStyle)]

	## `Theme.Headings`: an absent level is `SameAsAll`.
	Headings := {
		all : [Set(TextStyle), Unset],
		h1 : [Set(TextStyle), Unset],
		h2 : [Set(TextStyle), Unset],
		h3 : [Set(TextStyle), Unset],
		h4 : [Set(TextStyle), Unset],
		h5 : [Set(TextStyle), Unset],
		h6 : [Set(TextStyle), Unset],
	}

	InlineRoles := {
		code : [Set(InlineStyle), Unset],
		emphasis : [Set(InlineStyle), Unset],
		quote : [Set(InlineStyle), Unset],
		strong : [Set(InlineStyle), Unset],
		strong_emphasis : [Set(StrongEmphasisStyle), Unset],
	}

	InlineStyle := {
		color : [Set(InlineColor), Unset],
		font : [Set(InlineFont), Unset],
		scale : [Set(InlineScale), Unset],
	}

	StrongEmphasisStyle := { font : [Set(InlineFont), Unset] }

	InlineColor := [Inherited, Themed(Color)]

	InlineFont := [Face(Str), Family(FamilySelection), Inherited]

	FamilySelection := [BuiltIn(FontFamily), Registered(FamilyFaces)]

	InlineScale := [Inherited, Percent(U64)]

	InternationalText := [ArabicLatin, HebrewLatin, HindiLatin, OrdinaryText, ThaiLatin(ThaiWords)]

	ThaiWords := { revision : Str, words : List(Str) }

	LatinShaping := [InterLatin, NominalGlyphs]

	LinkStyle := { color : [Set(InlineColor), Unset], underline : [Set(LinkUnderline), Unset] }

	LinkUnderline := [NoUnderline, Underline(Underline)]

	Underline := { offset : Length, thickness : Length }

	PageMargin := {
		bottom : [Set(Length), Unset],
		left : [Set(Length), Unset],
		right : [Set(Length), Unset],
		top : [Set(Length), Unset],
	}

	## `Font.SourceDefault`.
	SourceDefault := [BuiltIn(BuiltInFace), Face(Str)]

	BuiltInFace := { family : FontFamily, style : FontStyle }

	TableStyle := {
		body_fills : [Set(BodyFills), Unset],
		body_rule : [Set(TableRule), Unset],
		cell_padding : [Set(Length), Unset],
		column_rule : [Set(TableRule), Unset],
		footer_fill : [Set(Fill), Unset],
		frame : [Set(TableRule), Unset],
		header_color : [Set(InlineColor), Unset],
		header_fill : [Set(Fill), Unset],
		row_gap : [Set(Length), Unset],
		row_header_color : [Set(InlineColor), Unset],
		rule : [Set(TableRule), Unset],
	}

	BodyFills := { even : [Set(Fill), Unset], odd : [Set(Fill), Unset] }

	TableRule := [NoRule, Rule(Stroke)]

	## `Theme.Scope`, the inline colors of `Pdf.scoped`.
	ThemeScope := {
		code : [Set(InlineColor), Unset],
		emphasis : [Set(InlineColor), Unset],
		link : [Set(InlineColor), Unset],
		quote : [Set(InlineColor), Unset],
		strong : [Set(InlineColor), Unset],
		text : [Set(InlineColor), Unset],
	}

	# -----------------------------------------------------------------------
	# Document
	# -----------------------------------------------------------------------

	## `Pdf.DocumentProps`, plus the document-level associated files of
	## `Pdf.with_associated_files`. `templates` is the props field
	## `page_templates`, named as the package's diagnostic paths name it
	## (`templates.first.header`); absent is `NoTemplates`. Absent timestamps
	## are `Omitted`.
	Document := {
		associated_files : [Set(List(AssociatedFile)), Unset],
		contents : List(Block),
		created : [Set(Str), Unset],
		language : Str,
		modified : [Set(Str), Unset],
		outline : [Set(List(OutlineEntry)), Unset],
		page_labels : [Set(List(PageLabelRange)), Unset],
		templates : [Set(PageTemplates), Unset],
		title : Str,
	}

	## `Pdf.AssociatedFile`; `bytes` is a resource key.
	AssociatedFile := {
		bytes : Str,
		description : Str,
		filename : Str,
		media_type : Str,
		modified : Str,
		necessity : AttachmentNecessity,
		relationship : AttachmentRelationship,
	}

	AttachmentNecessity := [RequiredToUnderstand, Supplemental]

	AttachmentRelationship := [Alternative, Data, Source, Supplement]

	OutlineEntry := { depth : U64, destination : Str, open : Bool, title : Str }

	PageLabelRange := { prefix : Str, start_number : U64, start_page : U64, style : PageLabelStyle }

	PageLabelStyle := [DecimalArabic, LettersLower, LettersUpper, NoNumber, RomanLower, RomanUpper]

	PageTemplates := { continuation : PageTemplate, first : FirstPageTemplate }

	## `Pdf.FirstPageTemplateProps`: an absent region is `no_region`, an
	## absent lead `no_lead`.
	FirstPageTemplate := {
		footer : [Set(Region), Unset],
		gap : [Set(Length), Unset],
		header : [Set(Region), Unset],
		lead : [Set(LeadRegion), Unset],
	}

	## `Pdf.PageTemplateProps`.
	PageTemplate := {
		footer : [Set(Region), Unset],
		gap : [Set(Length), Unset],
		header : [Set(Region), Unset],
	}

	## `Pdf.RegionProps`: an absent backdrop is `NoBackdrop`.
	Region := {
		backdrop : [Set(Drawing), Unset],
		center : [Set(List(Furniture)), Unset],
		end : [Set(List(Furniture)), Unset],
		height : Length,
		slot_inset : [Set(Length), Unset],
		start : [Set(List(Furniture)), Unset],
	}

	LeadRegion := { contents : List(Block), height : Length }

	## `Pdf.furniture_image` and `Pdf.furniture_text`, with the package's
	## path segments (`end[0].inlines[0]`).
	Furniture := [FurnitureImage({ drawing : Drawing }), FurnitureText({ inlines : List(Inline) })]

	## `Pdf.PageScopeProps` templates: absent is `Inherit`.
	ScopeTemplates := { continuation : PageTemplate, opening : PageTemplate }

	# -----------------------------------------------------------------------
	# Blocks
	# -----------------------------------------------------------------------

	## One block, written as its fields plus `"type"`, the snake_case name of
	## the `Pdf` constructor it maps to; `PageBreak` is `"type"` alone.
	## `KeepWithNext` is `Pdf.keep_with_next(keep, block)`: `contents` holds
	## exactly that one block, as the package's diagnostic paths
	## (`contents[i].contents[0]`) do.
	Block := [
		AnchoredFigure({ alt : Str, anchor : List(Inline), caption : Str, drawing : Drawing }),
		Bibliography({ entries : List(BibliographyEntry) }),
		BulletList({ items : List(ListItem) }),
		Bullets({ items : List(Str) }),
		Callout({ contents : List(Block), fragmentation : [Set(Fragmentation), Unset], name : Str, padding : [Set(Length), Unset], panel : [Set(CalloutPanel), Unset] }),
		ContentsEntry({ gap : [Set(Length), Unset], indent : [Set(Length), Unset], leader : [Set(Leader), Unset], reference : PageReference, title : List(Inline) }),
		Decoration({ above : [Set(Length), Unset], below : [Set(Length), Unset], drawing : Drawing, layer : [Set(DecorationLayer), Unset] }),
		DestinationHeading({ level : U8, name : Str, text : Str }),
		DestinationParagraph({ name : Str, text : Str }),
		Division({ contents : List(Block) }),
		Figure({ alt : Str, caption : Caption, drawing : Drawing, fit : [Set(FigureFit), Unset] }),
		FootnoteDefinition({ body : Str, id : Str, label : Str }),
		GeneratedContents({ depth : [Set(U8), Unset], gap : [Set(Length), Unset], indent_step : [Set(Length), Unset], leader : [Set(Leader), Unset], numbering : [Set(PageReferenceNumbering), Unset], overrides : [Set(List(ContentsTitle)), Unset], page_width : [Set(Length), Unset], scope : [Set(ContentsScope), Unset] }),
		Heading({ level : U8, text : Str }),
		Index({ entries : List(IndexEntry), numbering : [Set(PageReferenceNumbering), Unset], page_width : [Set(Length), Unset] }),
		InternalLink({ destination : Str, text : Str }),
		KeepTogether({ contents : List(Block) }),
		KeepWithNext({ contents : List(Block), keep : Keep }),
		Link({ text : Str, uri : Str }),
		MultiColumn({ contents : List(Block), first : Length, gutter : Length, second : Length }),
		NumberedList({ items : List(ListItem), start : [Set(U64), Unset], style : [Set(NumberStyle), Unset] }),
		PageBreak,
		PageScope({ contents : List(Block), page_templates : [Set(ScopeTemplates), Unset], running_label : [Set(Str), Unset] }),
		Paragraph({ text : Str }),
		Part({ contents : List(Block) }),
		RichParagraph({ inlines : List(Inline) }),
		Scoped({ contents : List(Block), scope : ThemeScope }),
		Section({ contents : List(Block) }),
		SourceBlock({ background : [Set(Color), Unset], color : [Set(Color), Unset], face : [Set(SourceFace), Unset], foregrounds : [Set(List(SourceForeground)), Unset], fragmentation : [Set(Fragmentation), Unset], leading : [Set(Length), Unset], padding : [Set(Length), Unset], size : [Set(Length), Unset], tabs : [Set(SourceTabs), Unset], text : Str, wrap : [Set(SourceWrap), Unset] }),
		Spacer({ amount : Length }),
		Table(Table),
		Title({ text : Str }),
	]

	ListItem := { contents : List(Block) }

	NumberStyle := [Decimal, LowerAlpha, LowerRoman, UpperAlpha, UpperRoman]

	Keep := [Preferred, Required]

	Fragmentation := [Lines, Unsplittable]

	## `Pdf.CalloutPanel`.
	CalloutPanel := { border : Border, fill : Fill }

	Border := [Border(Stroke), NoBorder]

	Leader := [Dots, NoLeader]

	DecorationLayer := [Behind, Front]

	Caption := [Caption(Str), NoCaption]

	FigureFit := [Exact, ScaleToFit(ScaleToFit)]

	ScaleToFit := { minimum_percent : U8 }

	BibliographyEntry := { target : Str, text : Str }

	ContentsTitle := { target : Str, title : Str }

	ContentsScope := [Under(Str), WholeDocument]

	IndexEntry := { destinations : List(Str), term : Str }

	## `Font.SourceFace`.
	SourceFace := [BuiltIn(BuiltInFace), Face(Str), ThemeCode]

	## A half-open range of UTF-8 bytes of the source text and its color.
	SourceForeground := { color : Color, end : U64, start : U64 }

	SourceTabs := [ExpandTo(U16), RejectTabs]

	SourceWrap := [RejectLongToken, Wrap]

	# -----------------------------------------------------------------------
	# Inline content
	# -----------------------------------------------------------------------

	## Inline content, written as its fields plus `"type"`, the snake_case
	## name of the `Pdf` constructor it maps to: `{ "type": "text", "text":
	## "a" }`, `{ "type": "strong", "inlines": [...] }`, and `"type"` alone
	## for a payload-free inline (`{ "type": "line_break" }`). Every inline
	## that holds inline content holds it in `inlines`, the package's path
	## segment (`contents[2].inlines[1].inlines[0]`).
	Inline := [
		Citation(Citation),
		Code({ text : Str }),
		Emphasis({ inlines : List(Inline) }),
		Expansion(Expansion),
		FlowPageReference(FlowPageReference),
		FootnoteMarker(FootnoteMarker),
		InLanguage(InLanguage),
		InlineInternalLink(InlineInternalLink),
		InlineLink(InlineLink),
		LineBreak,
		PageLabel,
		PageNumber({ style : NumberStyle }),
		PageReference(PageReference),
		Quote({ inlines : List(Inline) }),
		ReservedWidth(ReservedWidth),
		RunningLabel,
		Strong({ inlines : List(Inline) }),
		Text(InlineText),
		TotalPages({ style : NumberStyle }),
	]

	## `Pdf.text`. A nominal record because the drawing command `Text` names
	## the anonymous payload record `Text`.
	InlineText := { text : Str }

	Citation := { target : Str, text : Str }

	Expansion := { expanded : Str, text : Str }

	FootnoteMarker := { id : Str, text : Str }

	InLanguage := { inlines : List(Inline), tag : Str }

	InlineInternalLink := { destination : Str, inlines : List(Inline) }

	InlineLink := { inlines : List(Inline), uri : Str }

	PageReferenceNumbering := [PageLabel, Physical]

	## `Pdf.PageReferenceProps`.
	PageReference := {
		align : [Set(Align), Unset],
		destination : Str,
		numbering : [Set(PageReferenceNumbering), Unset],
		width : Length,
	}

	FlowPageReference := { destination : Str, numbering : [Set(PageReferenceNumbering), Unset] }

	ReservedWidth := { align : Align, inlines : List(Inline), width : Length }

	# -----------------------------------------------------------------------
	# Tables
	# -----------------------------------------------------------------------

	## `Pdf.TableProps`.
	Table := {
		body_rows : List(Row),
		caption : Caption,
		columns : List(Column),
		footer_rows : [Set(List(Row)), Unset],
		header_rows : [Set(List(Row)), Unset],
		row_split : [Set(RowSplit), Unset],
	}

	RowSplit := [KeepRows, SplitRows, SplitSpans]

	Column := { align : Align, width : ColumnWidth }

	ColumnWidth := [Content, Fixed(Length), Share(U16)]

	Row := { cells : List(Cell) }

	## `Pdf.cell` and `Pdf.header_cell`, or with `layout` set,
	## `Pdf.cell_with` and `Pdf.header_cell_with`.
	Cell := [
		Data({ inlines : List(Inline), layout : [Set(CellProps), Unset] }),
		Header({ inlines : List(Inline), layout : [Set(CellProps), Unset], scope : Scope }),
	]

	Scope := [Both, Column, Row]

	## `Pdf.CellProps`. An absent `headers` is `FromScopes`, an absent `key`
	## `Unnamed`, an absent `fill` `NoCellFill`.
	CellProps := {
		align : [Set(CellAlign), Unset],
		column_span : [Set(U16), Unset],
		fill : [Set(Color), Unset],
		headers : [Set(List(Str)), Unset],
		key : [Set(Str), Unset],
		row_span : [Set(U16), Unset],
	}

	CellAlign := [Aligned(Align), FirstColumn]

	# -----------------------------------------------------------------------
	# Drawings and images
	# -----------------------------------------------------------------------

	## `Scene.Drawing`: its commands in drawing order, from
	## `Scene.Drawing.empty`.
	Drawing := { commands : List(DrawingCommand) }

	## One `Scene.Drawing` call. `Text` with a `role` is `text_in`.
	DrawingCommand := [
		Group({ drawing : Drawing, offset : Point }),
		Image({ image : ImageSource, placement : Rect }),
		Path({ segments : List(PathSegment), style : PathStyle }),
		Rectangle({ bounds : Rect, color : Color }),
		Text({ label : Label, role : [Set(InlineRole), Unset] }),
	]

	## `Scene.AuthorPathStyle`: absent paint is none.
	PathStyle := { fill : [Set(Color), Unset], stroke : [Set(Stroke), Unset] }

	PathSegment := [Close, CubicTo(CubicTo), LineTo(Point), MoveTo(Point), Rectangle(Rect)]

	CubicTo := { control_1 : Point, control_2 : Point, end : Point }

	## `Scene.Label`.
	Label := {
		align : [Set(Align), Unset],
		color : [Set(Color), Unset],
		origin : Point,
		size : Length,
		text : Str,
	}

	InlineRole := [Code, Emphasis, Quote, Strong]

	## `Image.Source`. `bytes`, `pixels` and the alpha plane's `bytes` are
	## resource keys.
	ImageSource := [
		Gray8(PackedImage),
		JpegSrgb(JpegImage),
		Rgb8(PackedImage),
	]

	## A packed 8-bit raster: `pixels` is a resource key.
	PackedImage := { alpha : [Set(AlphaPlane), Unset], dimensions : Dimensions, pixels : Str, row_stride : U64 }

	## Encoded sRGB JPEG bytes: `bytes` is a resource key.
	JpegImage := { bytes : Str, orientation : OrientationPolicy }

	AlphaPlane := { bytes : Str, row_stride : U64 }

	Dimensions := { height : U32, width : U32 }

	OrientationPolicy := [ApplyBeforePlacement, RequireDisplayReady]
}
