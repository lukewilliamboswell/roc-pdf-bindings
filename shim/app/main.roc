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
import Limits
import ToDocument
import WireDecode

## The schema versions this module accepts.
supported_schema : U32
supported_schema = 1

render : List(U8), List(Abi.Resource), Abi.Limits -> Abi.Outcome
render = |json, resources, limits| match run(json, resources, Limits.select(limits)) {
	Ok(bytes) => Pdf(bytes)
	Err(response) => Rejected(Diagnostics.encode(response))
}

run : List(U8), List(Abi.Resource), Limits.Selected -> Try(List(U8), Wire.Response)
run = |json, resources, limits| {
	check_resources(resources, limits)?
	value = JsonTree.parse(json, limits.json).map_err(|error| Diagnostics.parse_error(error, limits.json))?
	check_schema(value)?
	request = WireDecode.request(value, "").map_err(Diagnostics.decode_error)?
	# No wire type references a resource yet, so every supplied resource is
	# unreferenced.
	match resources {
		[first, ..] => return Err(Diagnostics.resource_error("wire.unreferenced_resource", "resource \"${first.name}\" is not referenced by the document"))
		[] => {}
	}
	document = ToDocument.document(request.document)
	prepared = Pdf.prepare(document, ToDocument.options(request.options)).map_err(|error| package_error(error, json, limits))?
	Pdf.to_bytes_prepared(prepared).map_err(|error| package_error(error, json, limits))
}

## The resource table's size is checked before the JSON is read.
check_resources : List(Abi.Resource), Limits.Selected -> Try({}, Wire.Response)
check_resources = |resources, limits| {
	count = resources.len()
	if count > limits.max_resource_count {
		return Err(Diagnostics.limit_error("max_resource_count", limits.max_resource_count, "the request has ${count.to_str()} resources; max_resource_count is ${limits.max_resource_count.to_str()}"))
	}
	var $total = 0
	for resource in resources {
		$total = $total + resource.bytes.len()
	}
	if $total > limits.max_resource_bytes {
		Err(Diagnostics.limit_error("max_resource_bytes", limits.max_resource_bytes, "the resources hold ${$total.to_str()} bytes; max_resource_bytes is ${limits.max_resource_bytes.to_str()}"))
	} else {
		Ok({})
	}
}

## A facade error, with its paths checked against the request. The request is
## parsed again here rather than kept alive through the render, so a
## successful render never holds the JSON tree; it parsed once, so it parses
## again.
package_error : Pdf.Error, List(U8), Limits.Selected -> Wire.Response
package_error = |error, json, limits| {
	request = match JsonTree.parse(json, limits.json) {
		Ok(value) => value
		Err(_) => Null
	}
	Diagnostics.pdf_error(error, request)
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
