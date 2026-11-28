app [main!] {
	pf: platform "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst",
	pdf: "https://github.com/lukewilliamboswell/roc-pdf/releases/download/0.6.0/92FuzV6jfMirJt255b2HbswRf1xgAX7XFQQ6DdYosc5J.tar.zst",
	arabic_invoice: "examples/arabic-invoice/package.roc",
	invoice_with_data: "examples/invoice-with-data/package.roc",
	pilot_findings: "examples/pilot-findings/package.roc",
}

import pf.Path
import pf.Stdout
import pdf.Pdf
import arabic_invoice.Invoice as ArabicInvoice
import invoice_with_data.Invoice as DataInvoice
import pilot_findings.Pilot
import CoverageBlocks
import CoverageFlow
import DeepNesting
import FontFamilies
import FurnitureTypography
import Images
import Skeleton

## Writes the native rendering of each reference document, built directly
## through the `Pdf` facade, to `<output dir>/<name>.pdf`, where `<name>` is
## its `corpus/<name>` entry. These files are the independent side of the
## byte-equality check: the same documents rendered from
## `corpus/<name>/request.json` through the WebAssembly module must match
## them exactly.
##
## A roc-pdf example's own module is used where the example has one: each
## `examples/<example>/` directory here is a package holding that module,
## copied from the pinned roc-pdf release with only its asset import paths
## changed to the corpus entry's resources. An example whose document is
## written inline in its app is copied into a module of its own here.
##
##     roc native/main.roc <output dir>
main! = |args| {
	output_dir = match args {
		[dir] => dir.to_str_try().map_err(|_| Usage("the output directory must be valid UTF-8"))?
		_ => return Err(Usage("usage: roc native/main.roc <output dir>"))
	}
	write!(output_dir, "skeleton", Skeleton.document, Skeleton.options)?
	arabic_options = ArabicInvoice.options({}).map_err(|error| OptionsFailed(error))?
	write!(output_dir, "arabic-invoice", ArabicInvoice.document({}), arabic_options)?
	write!(output_dir, "font-families", FontFamilies.document, FontFamilies.options)?
	write!(output_dir, "furniture-typography", FurnitureTypography.document, FurnitureTypography.options)?
	write!(output_dir, "invoice-with-data", DataInvoice.document, { profile: AccessibleArchiveWithFiles })?
	write!(output_dir, "pilot-findings", Pilot.document(1), Pilot.options)?
	write!(output_dir, "images", Images.document, Images.options)?
	blocks = CoverageBlocks.options({}).map_err(|error| OptionsFailed(error))?
	write!(output_dir, "coverage-blocks", CoverageBlocks.document(blocks.built_in), blocks.options)?
	flow_options = CoverageFlow.options({}).map_err(|error| OptionsFailed(error))?
	write!(output_dir, "coverage-flow", CoverageFlow.document, flow_options)?
	write!(output_dir, "deep-nesting", DeepNesting.document, DeepNesting.options)?
	write!(output_dir, "options-archive", Skeleton.document, { profile: Archive, page_size: LetterLandscape })?
	Ok({})
}

## Renders one document as the shim does, `Pdf.prepare` then
## `Pdf.to_bytes_prepared`, and writes `<output dir>/<name>.pdf`.
write! = |output_dir, name, document, options| {
	prepared = Pdf.prepare(document, options).map_err(|error| PdfFailed(name, error))?
	bytes = Pdf.to_bytes_prepared(prepared).map_err(|error| EmitFailed(name, error))?
	output = "${output_dir}/${name}.pdf"
	Path.utf8(output).write_bytes!(bytes).map_err(|error| WriteFailed(error))?
	Stdout.line!("Wrote ${output}").map_err(|error| OutputFailed(error))
}
