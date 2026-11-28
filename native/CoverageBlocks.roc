import pdf.Color
import pdf.Document
import pdf.Font
import pdf.Layout
import pdf.Pdf
import pdf.Scene
import pdf.Theme
import "../corpus/coverage-blocks/resources/PublicSans-Regular.ttf" as regular_bytes : List(U8)
import "../corpus/coverage-blocks/resources/PublicSans-Bold.ttf" as bold_bytes : List(U8)
import "../corpus/coverage-blocks/resources/PublicSans-Italic.ttf" as italic_bytes : List(U8)
import "../corpus/coverage-blocks/resources/notes.txt" as notes : List(U8)
import "../corpus/coverage-blocks/resources/source.csv" as source_csv : List(U8)
import "../corpus/coverage-blocks/resources/summary.html" as summary : List(U8)

## The corpus's own document for the wire types no roc-pdf example uses:
## every block, inline and cell form, every theme field, page templates
## with a lead region and a backdrop, page labels, an outline, associated
## files and a caller font registry. The options give every budget at the
## facade's default in the JSON; here they are left out, so the two agree
## only if the mapping keeps each value exactly. It must describe the same
## document as `corpus/coverage-blocks/request.json`.
CoverageBlocks :: [].{
	## The options, and the built-in face the document's first source block
	## names.
	options : {} -> Try({ options : Pdf.Options, built_in : Font.FaceId }, [Registration(Font.ResourceError)])
	options = |_| {
		latin : List(Font.Script)
		latin = ["Latn"]
		limits = Font.ValidationLimits.default
		built_in = Font.Registry.register_built_in(Font.Registry.empty, limits) ? Registration
		regular = built_in.registry.register({ bytes: regular_bytes, registration: { provision: BuiltIn, scripts: latin }, limits }) ? Registration
		bold = regular.registry.register({ bytes: bold_bytes, registration: { provision: BuiltIn, scripts: latin }, limits }) ? Registration
		italic = bold.registry.register({ bytes: italic_bytes, registration: { provision: BuiltIn, scripts: latin }, limits }) ? Registration
		faces : Font.FamilyFaces
		faces = { regular: regular.face, bold: Available(bold.face), italic: Available(italic.face), bold_italic: Unavailable }
		Ok({
			built_in: built_in.face,
			options: Pdf.Options.{
				profile: ArchiveWithFiles,
				compression: Fastest,
				page_size: Letter,
				fonts: Registered(italic.registry),
				theme: theme(built_in.face, regular.face, bold.face, faces),
			},
		})
	}

	document : Font.FaceId -> Document
	document = |built_in| Pdf.document({
		title: "Wire coverage",
		language: "en-AU",
		created: Explicit("2026-09-14T00:00:00Z"),
		modified: Explicit("2026-09-15T08:30:00Z"),
		outline: [
			{ depth: 0, destination: "intro", open: True, title: "Introduction" },
			{ depth: 1, destination: "details", open: False, title: "Details" },
		],
		page_labels: [
			{ prefix: "", start_number: 1, start_page: 0, style: RomanLower },
			{ prefix: "", start_number: 1, start_page: 1, style: DecimalArabic },
			{ prefix: "A-", start_number: 1, start_page: 2, style: LettersUpper },
			{ prefix: "", start_number: 1, start_page: 3, style: LettersLower },
			{ prefix: "", start_number: 4, start_page: 4, style: RomanUpper },
			{ prefix: "End", start_number: 1, start_page: 5, style: NoNumber },
		],
		page_templates: Templates({
			first: Pdf.first_page_template({
				header: Pdf.region({
					height: 20,
					slot_inset: 4,
					backdrop: Backdrop(Scene.Drawing.empty.rectangle({ bounds: Layout.rect({ x: 0, y: 0, width: 492, height: 20 }), color: mist })),
					center: [Pdf.furniture_text([Pdf.text("Wire coverage")])],
				}),
				footer: footer,
				gap: 8,
				lead: Pdf.lead_region(40, [Pdf.paragraph("Every wire type, tag and optional field, rendered.")]),
			}),
			continuation: Pdf.page_template({
				header: Pdf.region({ height: 14, start: [Pdf.furniture_text([Pdf.text("Wire coverage")])] }),
				footer: footer,
				gap: 6,
			}),
		}),
		contents: [
			Pdf.title("Wire coverage"),
			Pdf.destination_heading({ level: 1, name: "intro", text: "Introduction" }),
			Pdf.rich_paragraph([
				Pdf.text("This document cites "),
				Pdf.citation({ target: "ref-a", text: "[1]" }),
				Pdf.text(", expands "),
				Pdf.expansion({ text: "PDF", expanded: "Portable Document Format" }),
				Pdf.text("."),
				Pdf.line_break,
				Pdf.inline_link([Pdf.text("An external link")], "https://example.com/"),
				Pdf.text(" and "),
				Pdf.inline_internal_link([Pdf.text("an internal one")], "details"),
				Pdf.text(". Details are on page "),
				Pdf.flow_page_reference({ destination: "details", numbering: Physical }),
				Pdf.text(", labelled "),
				Pdf.flow_page_reference({ destination: "details" }),
				Pdf.text("."),
			]),
			Pdf.destination_heading({ level: 2, name: "background", text: "Background" }),
			Pdf.rich_paragraph([
				Pdf.text("Styles: "),
				Pdf.emphasis([Pdf.text("emphasis")]),
				Pdf.text(", "),
				Pdf.strong([Pdf.text("strong")]),
				Pdf.text(", "),
				Pdf.code("code"),
				Pdf.text(" and "),
				Pdf.quote([Pdf.text("a quotation")]),
				Pdf.text("."),
			]),
			Pdf.bullets(["First bullet", "Second bullet"]),
			Pdf.bullet_list([
				Pdf.list_item([Pdf.paragraph("A list item.")]),
				Pdf.list_item([Pdf.paragraph("A list item with a nested list."), Pdf.bullet_list([Pdf.list_item([Pdf.paragraph("Nested.")])])]),
			]),
			Pdf.numbered_list({ start: 3, style: LowerAlpha }, [Pdf.list_item([Pdf.paragraph("Third, lettered.")])]),
			Pdf.numbered_list({ style: UpperAlpha }, [Pdf.list_item([Pdf.paragraph("A, lettered.")])]),
			Pdf.numbered_list({ style: LowerRoman }, [Pdf.list_item([Pdf.paragraph("One, in roman.")])]),
			Pdf.numbered_list({ style: UpperRoman }, [Pdf.list_item([Pdf.paragraph("One, in capital roman.")])]),
			Pdf.numbered_list({}, [Pdf.list_item([Pdf.paragraph("Numbered by default.")])]),
			Pdf.page_break,
			Pdf.callout({ name: "Note", fragmentation: Lines, padding: 8, panel: { border: Border({ color: navy, width: 1 }), fill: Fill(mist) }, contents: [Pdf.paragraph("A callout with a border and a fill.")] }),
			Pdf.callout({ name: "Plain", fragmentation: Unsplittable, panel: { border: NoBorder, fill: Fill(Color.srgb8({ red: 254, green: 243, blue: 226 })) }, contents: [Pdf.paragraph("A callout with a fill and no border.")] }),
			Pdf.keep_together([Pdf.paragraph("Kept together."), Pdf.paragraph("With this.")]),
			Pdf.keep_with_next(Preferred, Pdf.heading(2, "Kept with the next block")),
			Pdf.paragraph("The next block."),
			Pdf.keep_with_next(Required, Pdf.heading(3, "Required keep")),
			Pdf.paragraph("After a required keep."),
			Pdf.spacer(12),
			Pdf.decoration({ layer: Behind, drawing: Scene.Drawing.empty.rectangle({ bounds: Layout.rect({ x: 0, y: 0, width: 492, height: 2 }), color: Color.srgb8({ red: 220, green: 226, blue: 233 }) }) }),
			Pdf.paragraph("After a decoration painted behind the flow."),
			Pdf.part([
				Pdf.heading(1, "A part"),
				Pdf.section([
					Pdf.heading(2, "A section"),
					Pdf.division([Pdf.heading(3, "A division"), Pdf.paragraph("Inside a division.")]),
				]),
			]),
			Pdf.heading(4, "Level four"),
			Pdf.heading(5, "Level five"),
			Pdf.heading(6, "Level six"),
			Pdf.scoped(
				{ text: Themed(Color.srgb8({ red: 60, green: 60, blue: 60 })), code: Themed(rust), emphasis: Themed(teal), link: Inherited, quote: Themed(navy), strong: Themed(navy) },
				[
					Pdf.rich_paragraph([
						Pdf.text("Scoped "),
						Pdf.strong([Pdf.text("strong")]),
						Pdf.text(", "),
						Pdf.emphasis([Pdf.text("emphasis")]),
						Pdf.text(", "),
						Pdf.code("code"),
						Pdf.text(", "),
						Pdf.quote([Pdf.text("quote")]),
						Pdf.text(" and "),
						Pdf.inline_link([Pdf.text("a link")], "https://example.com/scoped"),
						Pdf.text("."),
					]),
				],
			),
			Pdf.page_break,
			Pdf.source_block({
				text: "let total =\n\tsum(items)",
				background: Background(Color.srgb8({ red: 246, green: 248, blue: 250 })),
				color: Color.srgb8({ red: 51, green: 65, blue: 85 }),
				face: Face(built_in),
				foregrounds: [{ color: rust, start: 0, end: 3 }],
				fragmentation: Lines,
				leading: 13,
				padding: 6,
				size: 9,
				tabs: ExpandTo(4),
				wrap: Wrap,
			}),
			Pdf.source_block({ text: "no_tabs_here()", face: ThemeCode, tabs: RejectTabs, wrap: RejectLongToken, fragmentation: Unsplittable }),
			Pdf.source_block({ text: "built_in()", face: BuiltIn({ family: Mono, style: Bold }) }),
			Pdf.source_block({ text: "serif_italic()", face: BuiltIn({ family: Serif, style: Italic }) }),
			table(KeepRows, "Keep rows", True),
			table(SplitRows, "Split rows", False),
			table(SplitSpans, "Split spans", True),
			Pdf.page_break,
			Pdf.destination_paragraph({ name: "details", text: "The details paragraph is a destination." }),
			Pdf.internal_link({ destination: "intro", text: "Back to the introduction" }),
			Pdf.link({ text: "The roc-pdf repository", uri: "https://github.com/lukewilliamboswell/roc-pdf" }),
			Pdf.contents_entry({ title: [Pdf.text("Introduction")], reference: { destination: "intro", width: 30, align: End, numbering: PageLabel }, gap: 6, indent: 12, leader: Dots }),
			Pdf.contents_entry({ title: [Pdf.text("Details")], reference: { destination: "details", width: 30, numbering: Physical } }),
			Pdf.page_break,
			Pdf.generated_contents({ depth: 2, gap: 4, indent_step: 10, leader: NoLeader, numbering: Physical, overrides: [{ target: "intro", title: "Intro" }], page_width: 30, scope: WholeDocument }),
			Pdf.generated_contents({ scope: Under("intro"), leader: Dots, numbering: PageLabel }),
			Pdf.index({ entries: [{ term: "coverage", destinations: ["intro", "details"] }], numbering: PageLabel, page_width: 40 }),
			Pdf.index({ entries: [{ term: "details", destinations: ["details"] }], numbering: Physical }),
			Pdf.bibliography([{ target: "ref-a", text: "Reference A. A cited work." }]),
			Pdf.rich_paragraph([
				Pdf.text("See "),
				Pdf.page_reference({ destination: "intro", width: 24 }),
				Pdf.text(" and "),
				Pdf.page_reference({ destination: "details", width: 24, align: Start, numbering: Physical }),
				Pdf.text("."),
			]),
			Pdf.page_break,
			Pdf.page_scope(
				{
					running_label: Label("Appendix"),
					page_templates: Templates({
						opening: Pdf.page_template({ header: Pdf.region({ height: 14, start: [Pdf.furniture_text([Pdf.running_label])] }), gap: 4 }),
						continuation: Pdf.page_template({ header: Pdf.region({ height: 14, end: [Pdf.furniture_text([Pdf.running_label])] }), footer: footer }),
					}),
				},
				[Pdf.heading(1, "Appendix"), Pdf.paragraph("A page scope with its own templates and running label.")],
			),
			Pdf.page_scope({}, [Pdf.paragraph("A page scope with no templates.")]),
		],
	}).with_associated_files([
		{ bytes: notes, filename: "notes.txt", media_type: "text/plain", modified: "2026-09-14T00:00:00Z", description: "Plain-text notes.", relationship: Supplement, necessity: Supplemental },
		{ bytes: source_csv, filename: "source.csv", media_type: "text/csv", modified: "2026-09-14T00:00:00Z", description: "The figures as CSV.", relationship: Source, necessity: RequiredToUnderstand },
		{ bytes: summary, filename: "summary.html", media_type: "text/html", modified: "2026-09-14T00:00:00Z", description: "The summary as HTML.", relationship: Alternative, necessity: Supplemental },
	])
}

navy : Color.SourceValue
navy = Color.srgb8({ red: 24, green: 52, blue: 84 })

teal : Color.SourceValue
teal = Color.srgb8({ red: 0, green: 105, blue: 112 })

mist : Color.SourceValue
mist = Color.srgb8({ red: 238, green: 240, blue: 248 })

rust : Color.SourceValue
rust = Color.srgb8({ red: 158, green: 62, blue: 20 })

theme : Font.FaceId, Font.FaceId, Font.FaceId, Font.FamilyFaces -> Theme
theme = |built_in, regular, bold, faces| {
	face: regular,
	family: Registered(faces),
	body: { size: 10, leading: 14, color: Color.srgb8({ red: 33, green: 41, blue: 52 }) },
	title: { size: 22, leading: 28, color: navy, face: Face(bold) },
	headings: {
		all: { color: navy },
		h1: Own({ size: 16, leading: 20 }),
		h2: Own({ size: 14, leading: 18 }),
		h3: Own({ size: 13, leading: 17 }),
		h4: Own({ size: 12, leading: 16 }),
		h5: Own({ size: 11, leading: 15 }),
		h6: Own({ size: 10.5, leading: 14 }),
	},
	inline: {
		code: { color: Themed(rust), font: Face(built_in), scale: Percent(90) },
		strong: { font: Family(Registered(faces)) },
		quote: { font: Family(BuiltIn(Sans)) },
	},
	link: { color: Themed(teal), underline: Underline({ offset: 1.5, thickness: 0.5 }) },
	page_margin: { top: 54, bottom: 54, left: 60, right: 60 },
	paragraph_spacing: 6,
	bullet_indent: 14,
	source_code: Face(built_in),
	table: {
		body_fills: { even: Fill(mist) },
		cell_padding: 4,
		column_rule: Rule({ color: Color.srgb8({ red: 220, green: 226, blue: 233 }), width: 0.5 }),
		footer_fill: Fill(Color.srgb8({ red: 226, green: 238, blue: 242 })),
		frame: Rule({ color: navy, width: 1 }),
		header_fill: Fill(Color.srgb8({ red: 232, green: 245, blue: 246 })),
		row_gap: 2,
		row_header_color: Themed(navy),
		rule: Rule({ color: navy, width: 0.75 }),
	},
}

footer : Pdf.Region
footer = Pdf.region({
	height: 16,
	start: [Pdf.furniture_text([Pdf.page_label])],
	end: [Pdf.furniture_text([Pdf.reserved_width({ width: 90, align: End, contents: [Pdf.text("Page "), Pdf.page_number(UpperRoman), Pdf.text(" of "), Pdf.total_pages(LowerRoman)] })])],
})

table : Pdf.RowSplit, Str, Bool -> Document.Block
table = |split, caption, span| {
	thirty_one = Pdf.cell_with([Pdf.text("31")], { fill: CellFill(mist) })
	Pdf.table({
		caption: Pdf.caption(caption),
		row_split: split,
		columns: [{ width: Share(2), align: Start }, { width: Fixed(80), align: Center }, { width: Content, align: End }],
		header_rows: [
			Pdf.row([
				Pdf.header_cell(Both, []),
				Pdf.header_cell_with([Pdf.text("Q1")], { scope: Column, layout: { key: Named("q1") } }),
				Pdf.header_cell_with([Pdf.text("Q2")], { scope: Column, layout: { key: Named("q2"), align: Aligned(End) } }),
			]),
		],
		body_rows: [
			Pdf.row([
				Pdf.header_cell_with([Pdf.text("North")], { scope: Row, layout: { key: Named("north"), fill: CellFill(mist) } }),
				Pdf.cell_with([Pdf.text("12")], { headers: Explicit(["q1", "north"]), align: FirstColumn }),
				if (span) Pdf.cell_with([Pdf.text("31")], { row_span: 2, fill: CellFill(mist) }) else thirty_one,
			]),
			Pdf.row(if (span) [Pdf.header_cell(Row, [Pdf.text("South")]), Pdf.cell([Pdf.text("9")])] else [Pdf.header_cell(Row, [Pdf.text("South")]), Pdf.cell([Pdf.text("9")]), Pdf.cell([Pdf.text("31")])]),
		],
		footer_rows: [
			Pdf.row([Pdf.header_cell(Row, [Pdf.text("Total")]).spanning(2), Pdf.cell([Pdf.strong([Pdf.text("52")])])]),
		],
	})
}
