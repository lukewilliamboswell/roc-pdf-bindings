import pdf.Color
import pdf.Document
import pdf.Image
import pdf.Layout
import pdf.Pdf
import pdf.Scene
import "../corpus/images/resources/drying-yard.jpg" as photo : List(U8)
import "../corpus/images/resources/heat-map.rgb" as heat_pixels : List(U8)
import "../corpus/images/resources/heat-map.alpha" as heat_alpha : List(U8)
import "../corpus/images/resources/ramp.gray" as ramp_pixels : List(U8)
import "../corpus/images/resources/ramp.alpha" as ramp_alpha : List(U8)

## Every image source and drawing command. No roc-pdf example has a raster
## with an alpha plane, so this document is the corpus's own: the
## photograph and the heat map's colors and counts come from roc-pdf's
## `examples/business-report`, and the alpha planes and the gray ramp are
## generated (see `corpus/images/provenance.json`). It must describe the
## same document as `corpus/images/request.json`.
Images :: [].{
	options : Pdf.Options
	options = { profile: Standard, page_size: A4Landscape, compression: Smallest }

	document : Document
	document = Pdf.document({
		title: "Image sources",
		language: "en-AU",
		contents: [
			Pdf.title("Image sources"),
			Pdf.paragraph("A photograph, a packed RGB raster and a gray raster, each raster with an alpha plane, and a vector drawing."),
			Pdf.figure({
				drawing: Scene.Drawing.empty.image({ image: Image.Source.jpeg_srgb(photo, RequireDisplayReady), placement: Layout.rect({ x: 0, y: 0, width: 483, height: 260 }) }),
				alt: "Stacked Tasmanian oak boards air-drying under cover at the Moonah yard.",
				caption: Pdf.caption("Figure 1. Air drying at the Moonah yard"),
			}),
			Pdf.figure({
				drawing: Scene.Drawing.empty.image({
					image: Image.Source.rgb8({ pixels: heat_pixels, row_stride: 24, alpha: PackedAlpha({ bytes: heat_alpha, row_stride: 8 }), dimensions: { width: 8, height: 4 } }),
					placement: Layout.rect({ x: 0, y: 0, width: 900, height: 450 }),
				}),
				fit: ScaleToFit({ minimum_percent: 65 }),
				alt: "Zone A reaches 16 and 18 bins in the fourth and fifth hours. Zones B to D stay below 16 bins throughout.",
				caption: Pdf.caption("Figure 2. Hourly receiving load by zone"),
			}),
			Pdf.figure({
				drawing: Scene.Drawing.empty
					.rectangle({ bounds: Layout.rect({ x: 0, y: 0, width: 120, height: 120 }), color: Color.srgb8({ red: 230, green: 230, blue: 230 }) })
					.image({
						image: Image.Source.gray8({ pixels: ramp_pixels, row_stride: 4, alpha: PackedAlpha({ bytes: ramp_alpha, row_stride: 4 }), dimensions: { width: 4, height: 4 } }),
						placement: Layout.rect({ x: 12, y: 12, width: 96, height: 96 }),
					}),
				fit: Exact,
				alt: "A four by four gray ramp, lighter towards the top right, fading at its edges.",
				caption: Pdf.no_caption,
			}),
			Pdf.anchored_figure(
				[Pdf.text("The order flow:")],
				{ alt: "Receive an order, then dispatch it.", caption: "Figure 3. Order flow", drawing: flow },
			),
			Pdf.decoration({ above: 6, below: 4, drawing: rule, layer: Front }),
			Pdf.figure({
				drawing: Scene.Drawing.empty.image({ image: Image.Source.jpeg_srgb(photo, ApplyBeforePlacement), placement: Layout.rect({ x: 0, y: 0, width: 160, height: 86 }) }),
				alt: "The drying yard again, smaller.",
				caption: Pdf.caption("Figure 4. The same photograph, its orientation applied before placement"),
			}),
			Pdf.paragraph("The rule above is a decoration."),
		],
		page_templates: Templates({
			first: Pdf.first_page_template({ header: Pdf.region({ height: 16, start: [Pdf.furniture_image(mark)], end: [Pdf.furniture_text([Pdf.text("Image sources")])] }) }),
			continuation: Pdf.page_template({ header: Pdf.region({ height: 16, start: [Pdf.furniture_image(mark)] }) }),
		}),
	})
}

ink : Color.SourceValue
ink = Color.srgb16({ red: 6168, green: 13364, blue: 21588 })

mark : Scene.Drawing
mark = Scene.Drawing.empty.rectangle({ bounds: Layout.rect({ x: 0, y: 0, width: 16, height: 16 }), color: Color.srgb16({ red: 20000, green: 20000, blue: 20000 }) })

rule : Scene.Drawing
rule = Scene.Drawing.empty.rectangle({ bounds: Layout.rect({ x: 0, y: 0, width: 483, height: 1 }), color: ink })

flow : Scene.Drawing
flow = {
	box = Scene.Drawing.empty
		.path({
			path: Scene.PathBuilder.start.rectangle(Layout.rect({ x: 0, y: 0, width: 90, height: 30 })).finish(),
			style: { fill: AuthorSolidFill(Color.srgb8({ red: 235, green: 241, blue: 248 })), stroke: AuthorSolidStroke({ color: ink, width: 1 }) },
		})
	arrow = Scene.PathBuilder.start
		.move_to(Layout.point({ x: 92, y: 15 }))
		.line_to(Layout.point({ x: 120, y: 15 }))
		.cubic_to({ control_1: Layout.point({ x: 126, y: 15 }), control_2: Layout.point({ x: 128, y: 20 }), end: Layout.point({ x: 134, y: 22 }) })
		.line_to(Layout.point({ x: 134, y: 8 }))
		.close()
		.finish()
	Scene.Drawing.empty
		.group({ drawing: box, offset: Layout.point({ x: 1, y: 1 }) })
		.group({ drawing: box, offset: Layout.point({ x: 141, y: 1 }) })
		.path({ path: arrow, style: { fill: AuthorSolidFill(ink) } })
		.text({ origin: Layout.point({ x: 45, y: 11 }), size: 9, text: "Receive", align: Center })
		.text_in({ role: Strong, label: { origin: Layout.point({ x: 185, y: 11 }), size: 9, text: "Dispatch", align: Center, color: ink } })
		.text_in({ role: Emphasis, label: { origin: Layout.point({ x: 0, y: 36 }), size: 7, text: "in stock" } })
		.text_in({ role: Code, label: { origin: Layout.point({ x: 230, y: 36 }), size: 7, text: "R-1042", align: End } })
		.text_in({ role: Quote, label: { origin: Layout.point({ x: 115, y: 36 }), size: 7, text: "same day", align: Start, color: Color.srgb8({ red: 80, green: 80, blue: 80 }) } })
}
