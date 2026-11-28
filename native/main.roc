app [main!] {
	pf: platform "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst",
	pdf: "https://github.com/lukewilliamboswell/roc-pdf/releases/download/0.5.0/GVRPsFRjhn7Z2vXnrWK9ietEkHGtjFP3b69R5ma792XY.tar.zst",
}

import pf.Path
import pf.Stdout
import pdf.Pdf
import Skeleton

## Writes the native rendering of each reference document, built directly
## through the `Pdf` facade, to `<output dir>/<name>.pdf`. These files are the
## independent side of the byte-equality check: the same documents rendered
## from `corpus/<name>/request.json` through the WebAssembly module must
## match them exactly.
##
##     roc native/main.roc <output dir>
main! = |args| {
	output_dir = match args {
		[dir] => dir.to_str_try().map_err(|_| Usage("the output directory must be valid UTF-8"))?
		_ => return Err(Usage("usage: roc native/main.roc <output dir>"))
	}
	prepared = Pdf.prepare(Skeleton.document, Skeleton.options).map_err(|error| PdfFailed(error))?
	bytes = Pdf.to_bytes_prepared(prepared).map_err(|error| EmitFailed(error))?
	output = "${output_dir}/skeleton.pdf"
	Path.utf8(output).write_bytes!(bytes).map_err(|error| WriteFailed(error))?
	Stdout.line!("Wrote ${output}").map_err(|error| OutputFailed(error))?
	Ok({})
}
