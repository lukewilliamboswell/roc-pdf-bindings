import pdf.Document
import pdf.Font
import pdf.Pdf
import "../corpus/coverage-flow/resources/ReceivingHan-Regular.ttf" as han_bytes : List(U8)

## The corpus's own document for what needs ordinary single-column flow
## (footnotes) and for the options coverage-blocks cannot also hold: WTPDF,
## an ordered font policy over a built-in face and two registrations of a
## caller face with other shaping provisions, and the theme's other
## family, link and source-code choices. The Han face is roc-pdf's
## `examples/ordered-han` subset. It must describe the same document as
## `corpus/coverage-flow/request.json`.
CoverageFlow :: [].{
	options : {} -> Try(Pdf.Options, [Policy(Font.PolicyError), Registration(Font.ResourceError)])
	options = |_| {
		limits = Font.ValidationLimits.default
		inter = Font.Registry.register_built_in(Font.Registry.empty, limits) ? Registration
		han = inter.registry.register({ bytes: han_bytes, registration: { provision: PackagedCoverageOnly, scripts: ["Hani"] }, limits }) ? Registration
		advanced = han.registry.register({ bytes: han_bytes, registration: { provision: AdvancedRunsRequired, scripts: ["Hani"] }, limits }) ? Registration
		selected = advanced.registry.with_policy([inter.face, han.face]) ? Policy
		Ok(
			Pdf.Options.{
				wtpdf: DeclareAccessibility,
				fonts: Registered(selected.registry),
				theme: {
					font_selection: Policy(selected.policy),
					link: { underline: NoUnderline },
					source_code: BuiltIn({ family: Serif, style: BoldItalic }),
				},
			},
		)
	}

	document : Document
	document = Pdf.document({
		title: "Flow coverage",
		language: "en-AU",
		contents: [
			Pdf.title("Flow coverage"),
			Pdf.rich_paragraph([
				Pdf.text("Ordinary flow carries footnotes"),
				Pdf.footnote_marker({ id: "fn-1", text: "1" }),
				Pdf.text(" and links without an underline: "),
				Pdf.inline_link([Pdf.text("example.com")], "https://example.com/"),
				Pdf.text("."),
			]),
			Pdf.paragraph("A closing paragraph."),
			Pdf.footnote_definition({ id: "fn-1", label: "1", body: "A footnote in ordinary single-column flow." }),
		],
	})
}
