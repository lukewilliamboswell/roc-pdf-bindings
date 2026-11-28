import pdf.Document
import pdf.Pdf

## roc-pdf 0.6.0 `examples/font-families/main.roc`, whose document and
## options are written inline in its `main!`; they are copied here unchanged.
## It must describe the same document as `corpus/font-families/request.json`.
FontFamilies :: [].{
	options : Pdf.Options
	options = {
		theme: {
			family: BuiltIn(Sans),
			latin_shaping: InterLatin,
			inline: {
				code: { font: Family(BuiltIn(Mono)) },
				quote: { font: Family(BuiltIn(Serif)) },
			},
		},
	}

	document : Document
	document = Pdf.document({
		title: "Built-in font families",
		language: "en-AU",
		contents: [
			Pdf.title("Built-in font families"),
			Pdf.paragraph("Inter body text supports the Command shortcut ⌘K."),
			Pdf.heading(2, "Inter Regular shaping specimen"),
			Pdf.paragraph("AV"),
			Pdf.paragraph("Proposed -> Decided"),
			Pdf.paragraph("Proposed → Decided"),
			Pdf.rich_paragraph([
				Pdf.strong([Pdf.text("Genuine bold. ")]),
				Pdf.emphasis([Pdf.text("Genuine italic. ")]),
				Pdf.strong([Pdf.emphasis([Pdf.text("Genuine bold italic.")])]),
			]),
			Pdf.heading(2, "Explicit serif quotation"),
			Pdf.rich_paragraph([
				Pdf.quote([
					Pdf.text("Merriweather regular. "),
					Pdf.strong([Pdf.text("Serif bold. ")]),
					Pdf.emphasis([Pdf.text("Serif italic. ")]),
					Pdf.emphasis([Pdf.strong([Pdf.text("Serif bold italic.")])]),
				]),
			]),
			Pdf.heading(2, "Code uses its selected family"),
			Pdf.rich_paragraph([
				Pdf.code("Fira Code ⌘K"),
				Pdf.text(" and "),
				Pdf.strong([Pdf.code("genuine mono bold")]),
			]),
			Pdf.source_block({ face: BuiltIn({ family: Mono, style: Regular }), text: "shortcut = \"⌘K\"\nanswer = 42" }),
			Pdf.paragraph("Unavailable styles and characters reject before PDF bytes. Merriweather has no Command symbol; Fira Code has no genuine italic face."),
		],
	})
}
