import pdf.Document
import pdf.Pdf

## The walking-skeleton document, built directly through the facade. It must
## describe the same document as `corpus/skeleton/request.json`.
Skeleton :: [].{
	options : Pdf.Options
	options = { profile: AccessibleArchive }

	document : Document
	document = Pdf.document({
		contents: [
			Pdf.title("Tax invoice HF-2026-0417"),
			Pdf.rich_paragraph([Pdf.strong([Pdf.text("Harbour & Finch Pty Ltd")]), Pdf.text(" · ABN 00 123 456 789")]),
			Pdf.heading(1, "Items"),
			Pdf.table({
				caption: Pdf.caption("Items supplied under purchase order PO 88213"),
				columns: [{ width: Share(1), align: Start }, { width: Fixed(90), align: End }, { width: Content, align: End }],
				header_rows: [
					Pdf.row([Pdf.header_cell(Column, [Pdf.text("Item")]), Pdf.header_cell(Column, [Pdf.text("Quantity")]), Pdf.header_cell(Column, [Pdf.text("Amount (AUD)")])]),
				],
				body_rows: [
					Pdf.row([Pdf.header_cell(Row, [Pdf.text("Standing desk frame")]), Pdf.cell([Pdf.text("4 × 689.00")]), Pdf.cell([Pdf.text("2,756.00")])]),
					Pdf.row([Pdf.header_cell(Row, [Pdf.text("Metropolitan delivery")]), Pdf.cell([Pdf.text("1 × 180.00")]), Pdf.cell([Pdf.strong([Pdf.text("180.00")])])]),
				],
				footer_rows: [
					Pdf.row([Pdf.header_cell(Row, [Pdf.text("Total due (AUD)")]), Pdf.cell([]), Pdf.cell([Pdf.text("2,936.00")])]),
				],
			}),
			Pdf.heading(2, "Payment"),
			Pdf.rich_paragraph([Pdf.text("Please pay by 14 October 2026.")]),
		],
		language: "en-AU",
		title: "Tax invoice HF-2026-0417",
	})
}
