import pf.Wire
import pdf.Conformance
import pdf.Pdf
import Decode
import JsonTree

## Rejections as `Wire.Response` values, and their JSON encoding.
##
## Walking-skeleton version: work package 3 adds the JSON Pointer
## translation of package diagnostic paths and the remaining `Pdf.Error`
## detail; the constructors and `encode` keep their signatures.
Diagnostics := [].{
	parse_error : JsonTree.Error -> Wire.Response
	parse_error = |error| {
		message = "invalid JSON at byte ${error.offset.to_str()}: ${parse_problem(error.problem)}"
		feature = match error.problem {
			BytesLimit | DepthLimit | NodesLimit => "wire.json_limit"
			_ => "wire.invalid_json"
		}
		kind = match error.problem {
			BytesLimit | DepthLimit | NodesLimit => LimitExceeded
			_ => InvalidRequest
		}
		single(kind, { code: "invalid_request", details: [], feature: Set(feature), message, path: Unset })
	}

	decode_error : Decode.Error -> Wire.Response
	decode_error = |error| single(InvalidRequest, { code: "invalid_request", details: [], feature: Set(error.feature), message: error.message, path: Set(error.path) })

	request_error : Str, Str, Str -> Wire.Response
	request_error = |feature, path, message| single(InvalidRequest, { code: "invalid_request", details: [], feature: Set(feature), message, path: Set(path) })

	resource_error : Str, Str -> Wire.Response
	resource_error = |feature, message| single(InvalidResource, { code: "invalid_resource", details: [], feature: Set(feature), message, path: Unset })

	pdf_error : Pdf.Error -> Wire.Response
	pdf_error = |error| match error {
		InvalidDocument(batch) => {
			diagnostics: batch.diagnostics.map(package_diagnostic),
			error: InvalidDocument,
			truncated: batch.truncation == Truncated,
		}
		_ => single(InvalidDocument, { code: "invalid_document", details: [], feature: Unset, message: Str.inspect(error), path: Unset })
	}

	## The response as compact JSON, fields in a fixed order.
	encode : Wire.Response -> List(U8)
	encode = |response| {
		var $out = List.with_capacity(256)
		$out = append_text($out, "{\"error\":")
		$out = append_string($out, error_kind(response.error))
		$out = append_text($out, ",\"truncated\":")
		$out = append_text($out, if response.truncated "true" else "false")
		$out = append_text($out, ",\"diagnostics\":[")
		var $first = True
		for diagnostic in response.diagnostics {
			if !$first {
				$out = $out.append(',')
			}
			$first = False
			$out = append_diagnostic($out, diagnostic)
		}
		append_text($out, "]}")
	}
}

single : Wire.ErrorKind, Wire.Diagnostic -> Wire.Response
single = |kind, diagnostic| { diagnostics: [diagnostic], error: kind, truncated: False }

parse_problem : JsonTree.Problem -> Str
parse_problem = |problem| match problem {
	BytesLimit => "the request is larger than max_json_bytes"
	DepthLimit => "nesting is deeper than max_json_depth"
	DuplicateKey(key) => "duplicate key \"${key}\""
	InvalidEscape => "invalid escape sequence"
	InvalidNumber => "invalid number"
	InvalidUtf8 => "invalid UTF-8"
	NodesLimit => "more values than max_json_nodes"
	TrailingContent => "content after the top-level value"
	UnexpectedByte => "unexpected character"
	UnexpectedEnd => "unexpected end of input"
	UnescapedControl => "unescaped control character in a string"
}

error_kind : Wire.ErrorKind -> Str
error_kind = |kind| match kind {
	InvalidDocument => "invalid_document"
	InvalidRequest => "invalid_request"
	InvalidResource => "invalid_resource"
	LimitExceeded => "limit_exceeded"
	UnsupportedFeature => "unsupported_feature"
}

diagnostic_code : Conformance.DiagnosticCode -> Str
diagnostic_code = |code| match code {
	BudgetExceeded => "budget_exceeded"
	DuplicateIdentity => "duplicate_identity"
	FeatureUnavailable => "feature_unavailable"
	FontCoverageMissing => "font_coverage_missing"
	FragmentCoverageInvalid => "fragment_coverage_invalid"
	IdentityOutOfRange => "identity_out_of_range"
	InvalidLanguage => "invalid_language"
	InvalidNamespace => "invalid_namespace"
	InvalidOwnership => "invalid_ownership"
	InvalidRelationship => "invalid_relationship"
	InvalidStructureAttribute => "invalid_structure_attribute"
	InternalInvariant => "internal_invariant"
	LayoutConstraintViolated => "layout_constraint_violated"
	LayoutCycle => "layout_cycle"
	ProfileRequirementViolated => "profile_requirement_violated"
}

package_diagnostic : Conformance.Diagnostic -> Wire.Diagnostic
package_diagnostic = |diagnostic| {
	code: diagnostic_code(diagnostic.code),
	details: diagnostic.details,
	feature: match diagnostic.feature {
		Feature(name) => Set(name)
		NoFeature => Unset
	},
	message: diagnostic.message,
	path: Unset,
}

append_diagnostic : List(U8), Wire.Diagnostic -> List(U8)
append_diagnostic = |out, diagnostic| {
	var $out = append_text(out, "{\"code\":")
	$out = append_string($out, diagnostic.code)
	$out = match diagnostic.feature {
		Set(feature) => append_string(append_text($out, ",\"feature\":"), feature)
		Unset => $out
	}
	$out = match diagnostic.path {
		Set(path) => append_string(append_text($out, ",\"path\":"), path)
		Unset => $out
	}
	$out = append_string(append_text($out, ",\"message\":"), diagnostic.message)
	$out = append_text($out, ",\"details\":[")
	var $first = True
	for detail in diagnostic.details {
		if !$first {
			$out = $out.append(',')
		}
		$first = False
		$out = append_string($out, detail)
	}
	append_text($out, "]}")
}

## Appends the UTF-8 bytes of `text` one at a time: `List.concat` sizes its
## result exactly, which would copy the accumulator on every call.
append_text : List(U8), Str -> List(U8)
append_text = |out, text| {
	var $out = out
	for byte in text.to_utf8() {
		$out = $out.append(byte)
	}
	$out
}

hex_digit : U8 -> U8
hex_digit = |value| if value < 10 '0' + value else 'a' + value - 10

## A JSON string literal: `"` and `\` escaped, control characters as `\u00XX`.
append_string : List(U8), Str -> List(U8)
append_string = |out, text| {
	var $out = out.append('"')
	for byte in text.to_utf8() {
		$out = if byte == '"' or byte == '\\' {
			$out.append('\\').append(byte)
		} else if byte < 0x20 {
			append_text($out, "\\u00").append(hex_digit(byte // 16)).append(hex_digit(byte % 16))
		} else {
			$out.append(byte)
		}
	}
	$out.append('"')
}

expect Str.from_utf8(append_string([], "a\"\\\n")) == Ok("\"a\\\"\\\\\\u000a\"")
expect Str.from_utf8(Diagnostics.encode(Diagnostics.request_error("wire.x", "/a", "m"))) == Ok("{\"error\":\"invalid_request\",\"truncated\":false,\"diagnostics\":[{\"code\":\"invalid_request\",\"feature\":\"wire.x\",\"path\":\"/a\",\"message\":\"m\",\"details\":[]}]}")
