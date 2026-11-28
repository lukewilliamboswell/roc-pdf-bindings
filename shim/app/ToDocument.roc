import pf.Wire
import pdf.Document
import pdf.Layout
import pdf.Pdf

## The mapping from wire values to the `Pdf` facade. Every wire variant is
## matched exhaustively, so a new variant does not compile until it is mapped
## here, and a new required facade field does not compile until the wire type
## carries it.
ToDocument := [].{
	document : Wire.Document -> Document
	document = |wire| Pdf.document({ contents: wire.contents.map(block), language: wire.language, title: wire.title })

	options : Wire.Options -> Pdf.Options
	options = |wire| match wire.profile {
		Set(chosen) => { ..Pdf.Options.default, profile: profile(chosen) }
		Unset => Pdf.Options.default
	}
}

profile : Wire.Profile -> Pdf.Profile
profile = |wire| match wire {
	AccessibleArchive => AccessibleArchive
	AccessibleArchiveWithFiles => AccessibleArchiveWithFiles
	AccessibleForm => AccessibleForm
	Archive => Archive
	ArchiveWithFiles => ArchiveWithFiles
	Standard => Standard
}

block : Wire.Block -> Document.Block
block = |wire| match wire {
	Title({ text }) => Pdf.title(text)
	Heading({ level, text }) => Pdf.heading(level, text)
	Paragraph({ inlines }) => Pdf.rich_paragraph(inlines.map(inline))
	Table(spec) => Pdf.table(table(spec))
}

inline : Wire.Inline -> Pdf.Inline
inline = |wire| match wire {
	Text(text) => Pdf.text(text)
	Strong(contents) => Pdf.strong(contents.map(inline))
}

table : Wire.Table -> Pdf.TableProps
table = |wire| {
	body_rows: wire.body_rows.map(row),
	caption: caption(wire.caption),
	columns: wire.columns.map(column),
	footer_rows: optional_rows(wire.footer_rows),
	header_rows: optional_rows(wire.header_rows),
}

optional_rows : [Set(List(Wire.Row)), Unset] -> List(Pdf.Row)
optional_rows = |wire| match wire {
	Set(rows) => rows.map(row)
	Unset => []
}

caption : Wire.Caption -> Document.Caption
caption = |wire| match wire {
	Caption(text) => Pdf.caption(text)
	NoCaption => Pdf.no_caption
}

column : Wire.Column -> Pdf.Column
column = |wire| {
	align: align(wire.align),
	width: match wire.width {
		Content => Content
		Fixed(points) => Fixed(Layout.Unit.points(points.to_i64()))
		Share(shares) => Share(shares)
	},
}

align : Wire.Align -> Pdf.Align
align = |wire| match wire {
	Center => Center
	End => End
	Start => Start
}

row : Wire.Row -> Pdf.Row
row = |wire| Pdf.row(wire.cells.map(cell))

cell : Wire.Cell -> Pdf.Cell
cell = |wire| match wire {
	Data({ inlines }) => Pdf.cell(inlines.map(inline))
	Header({ inlines, scope }) => Pdf.header_cell(header_scope(scope), inlines.map(inline))
}

header_scope : Wire.Scope -> Pdf.Scope
header_scope = |wire| match wire {
	Both => Both
	Column => Column
	Row => Row
}
