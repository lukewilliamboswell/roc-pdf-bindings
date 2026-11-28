import pdf.Color
import pdf.Document
import pdf.Pdf
import pdf.Theme

## roc-pdf 0.5.0 `examples/furniture-typography/main.roc`, whose theme,
## regions and document are top-level values of its app; they are copied
## here unchanged. It must describe the same document as
## `corpus/furniture-typography/request.json`.
FurnitureTypography :: [].{
	options : Pdf.Options
	options = { theme: theme }

	document : Document
	document = Pdf.document({ title: "Independent furniture typography", language: "en", contents: [Pdf.paragraph("Body text uses eleven points with fifteen-point leading."), Pdf.page_break, Pdf.paragraph("The running furniture repeats with its own typography.")], page_templates: Templates({ first: Pdf.first_page_template({ header, footer }), continuation: Pdf.page_template({ header, footer }) }) })
}

theme : Theme
theme = { body: { size: 11, leading: 15 }, furniture: Own({ size: 8, leading: 10, color: Color.srgb8({ red: 80, green: 80, blue: 80 }) }) }

header = Pdf.region({ height: 10, start: [Pdf.furniture_text([Pdf.text("Operations manual")])] })

footer = Pdf.region({ height: 10, end: [Pdf.furniture_text([Pdf.reserved_width({ width: 70, align: End, contents: [Pdf.text("Page "), Pdf.page_number(Decimal), Pdf.text(" of "), Pdf.total_pages(Decimal)] })])] })
