app [render] {
	pf: platform "../platform/main.roc",
	pdf: "https://github.com/lukewilliamboswell/roc-pdf/releases/download/0.5.0/GVRPsFRjhn7Z2vXnrWK9ietEkHGtjFP3b69R5ma792XY.tar.zst",
}

import pf.Abi
import pf.Wire
import pdf.Pdf
import Decode
import Diagnostics
import JsonTree
import ToDocument
import WireDecode

## The schema versions this module accepts.
supported_schema : U32
supported_schema = 1

render : List(U8), List(Abi.Resource) -> Abi.Outcome
render = |json, resources| match run(json, resources) {
	Ok(bytes) => Pdf(bytes)
	Err(response) => Rejected(Diagnostics.encode(response))
}

run : List(U8), List(Abi.Resource) -> Try(List(U8), Wire.Response)
run = |json, resources| {
	value = JsonTree.parse(json, JsonTree.default_limits).map_err(Diagnostics.parse_error)?
	check_schema(value)?
	request = WireDecode.request(value, "").map_err(Diagnostics.decode_error)?
	# No wire type references a resource yet, so every supplied resource is
	# unreferenced.
	match resources {
		[first, ..] => return Err(Diagnostics.resource_error("wire.unreferenced_resource", "resource \"${first.name}\" is not referenced by the document"))
		[] => {}
	}
	document = ToDocument.document(request.document)
	prepared = Pdf.prepare(document, ToDocument.options(request.options)).map_err(Diagnostics.pdf_error)?
	Pdf.to_bytes_prepared(prepared).map_err(Diagnostics.pdf_error)
}

## The schema version is checked before anything else is decoded, so a
## request written for another version reports that and nothing else.
check_schema : JsonTree.Value -> Try({}, Wire.Response)
check_schema = |value| {
	members = Decode.members(value, "").map_err(Diagnostics.decode_error)?
	schema = Decode.required(members, "", "schema", Decode.u32).map_err(Diagnostics.decode_error)?
	if schema == supported_schema {
		Ok({})
	} else {
		Err(Diagnostics.request_error("wire.unsupported_schema", "/schema", "schema ${schema.to_str()} is not supported; this module accepts schema ${supported_schema.to_str()}"))
	}
}
