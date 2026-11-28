import pdf.Document
import pdf.Pdf

## A paragraph inside 126 nested sections, which puts
## `corpus/deep-nesting/request.json` at JSON depth 256, the
## `max_json_depth` ceiling, with the container and semantic depth budgets
## raised to let it render. It must describe the same document as that
## request, which renders with `corpus/deep-nesting/limits.json`.
DeepNesting :: [].{
	sections : U64
	sections = 126

	options : Pdf.Options
	options = { budgets: { max_container_depth: sections, max_semantic_depth: sections + 2 } }

	document : Document
	document = {
		var $block = Pdf.paragraph("Inside ${sections.to_str()} nested sections.")
		var $depth = 0
		while $depth < sections {
			$block = Pdf.section([$block])
			$depth = $depth + 1
		}
		Pdf.document({ title: "Deep nesting", language: "en", contents: [Pdf.title("Deep nesting"), $block] })
	}
}
