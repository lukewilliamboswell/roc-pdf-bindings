import pf.Wire
import pdf.Conformance
import pdf.Metadata
import pdf.Pdf
import Decode
import parser.JsonValue
import RequestJson

## Rejections as `Wire.Response` values, and their JSON encoding.
##
## Package diagnostics keep roc-pdf's authored paths in `details` and gain a
## JSON Pointer `path` translated from the first of them (see `pointer`).
Diagnostics := [].{
	## A request the JSON parser rejected, with the byte offset and, for a
	## JSON error, the JSON Pointer of the innermost value it was parsing. A
	## limit is `limit_exceeded` with feature `wire.<limit>`, a repeated key
	## is `wire.duplicate_key`, a parser result the shim's options rule out
	## is `internal`, and anything else, invalid UTF-8 included, is
	## `wire.invalid_json`.
	parse_error : RequestJson.Error, RequestJson.Limits -> Wire.Response
	parse_error = |error, limits| {
		at = "at byte ${error.offset.to_str()}"
		{ diagnostic, kind } = match error.problem {
			LimitExceeded(Bytes) => { diagnostic: limit_diagnostic("max_json_bytes", limits.max_bytes, "the request JSON is larger than max_json_bytes (${limits.max_bytes.to_str()} bytes)"), kind: LimitExceeded }
			LimitExceeded(Depth) => { diagnostic: limit_diagnostic("max_json_depth", limits.max_depth, "the request JSON nests deeper than max_json_depth (${limits.max_depth.to_str()}) ${at}"), kind: LimitExceeded }
			LimitExceeded(Items) => { diagnostic: limit_diagnostic("max_json_items", limits.max_items, "an array or object in the request JSON has more items than max_json_items (${limits.max_items.to_str()}) ${at}"), kind: LimitExceeded }
			DuplicateKey(key) => { diagnostic: shim_diagnostic("invalid_request", "wire.duplicate_key", "duplicate key \"${key}\" ${at}"), kind: InvalidRequest }
			InvalidUtf8 => { diagnostic: shim_diagnostic("invalid_request", "wire.invalid_json", "invalid JSON ${at}: invalid UTF-8"), kind: InvalidRequest }
			InvalidJson(problem) => { diagnostic: shim_diagnostic("invalid_request", "wire.invalid_json", "invalid JSON ${at}: ${problem}"), kind: InvalidRequest }
			Unexpected(problem) => { diagnostic: internal_diagnostic("wire.parser_invariant", "${problem} ${at}"), kind: Internal }
		}
		single(kind, { ..diagnostic, offset: Set(error.offset), path: error.path })
	}

	## A shim limit other than the JSON parser's, such as `max_resource_count`.
	limit_error : Str, U64, Str -> Wire.Response
	limit_error = |limit, value, message| single(LimitExceeded, limit_diagnostic(limit, value, message))

	decode_error : Decode.Error -> Wire.Response
	decode_error = |error| single(InvalidRequest, { ..shim_diagnostic("invalid_request", error.feature, error.message), path: Set(error.path) })

	request_error : Str, Str, Str -> Wire.Response
	request_error = |feature, path, message| single(InvalidRequest, { ..shim_diagnostic("invalid_request", feature, message), path: Set(path) })

	resource_error : Str, Str -> Wire.Response
	resource_error = |feature, message| single(InvalidResource, shim_diagnostic("invalid_resource", feature, message))

	## A facade error. `request` is the parsed request, against which each
	## translated path is checked.
	pdf_error : Pdf.Error, JsonValue -> Wire.Response
	pdf_error = |error, request| match error {
		InvalidDocument(batch) => {
			diagnostics: batch.diagnostics.map(|diagnostic| package_diagnostic(diagnostic, request)),
			error: batch_kind(batch.diagnostics),
			truncated: batch.truncation == Truncated,
		}
		InternalGenerationFailure => single(Internal, internal_diagnostic("pipeline.internal_generation_failure", "roc-pdf failed to generate the document"))
		InvalidFontResource(problem) => single(InvalidResource, shim_diagnostic("invalid_resource", "font.resource", "a font resource is invalid: ${Str.inspect(problem)}"))
		InvalidFontSelection(problems) => {
			diagnostics: problems.map(|problem| shim_diagnostic("invalid_document", "font.selection", "the document's text cannot be set in the selected fonts: ${Str.inspect(problem)}")),
			error: InvalidDocument,
			truncated: False,
		}
		InvalidMetadata(problem) => single(InvalidDocument, metadata_diagnostic(problem, request))
		InvalidNavigation(problem) => single(InvalidDocument, shim_diagnostic("invalid_document", "navigation", "the document's navigation is invalid: ${Str.inspect(problem)}"))
	}

	## The JSON Pointer of roc-pdf authored path `path`, such as
	## `contents[0].table.body_rows[0].cells[0]`, in the request `request`:
	## `/document/contents/0/body_rows/0/cells/0`.
	##
	## Each dotted segment is a field name with an optional `[index]`. A field
	## the current JSON object has becomes a pointer token; a segment that
	## instead equals the object's `"type"` names the variant of a tagged
	## union and is dropped; an index must select an element of the current
	## array. Any other path, including one whose segment both names a field
	## and the variant, is `Untranslatable` and the diagnostic has no `path`.
	pointer : Str, JsonValue -> Try(Str, [Untranslatable])
	pointer = |path, request| {
		var $node = member(request, "document")?
		var $tokens = List.with_capacity(16)
		$tokens = $tokens.append("/document")
		for segment in path.split_on(".") {
			parsed = parse_segment(segment)?
			field = member($node, parsed.name)
			variant = type_name($node) == Ok(parsed.name)
			if variant {
				if field.is_ok() or parsed.index != NoIndex {
					return Err(Untranslatable)
				}
			} else {
				$node = field?
				$tokens = $tokens.append("/${parsed.name}")
			}
			match parsed.index {
				Index(position) => {
					$node = element($node, position)?
					$tokens = $tokens.append("/${position.to_str()}")
				}
				NoIndex => {}
			}
		}
		Ok(Str.join_with($tokens, ""))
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

## A diagnostic of the shim itself: no stage, clauses or requirements.
shim_diagnostic : Str, Str, Str -> Wire.Diagnostic
shim_diagnostic = |code, feature, message| {
	clause_references: [],
	code,
	details: [],
	feature: Set(feature),
	message,
	offset: Unset,
	path: Unset,
	requirement_ids: [],
	stage: Unset,
}

## Shim limit `limit` was exceeded; the feature is `wire.<limit>` and
## `details` holds the limit's name and value.
limit_diagnostic : Str, U64, Str -> Wire.Diagnostic
limit_diagnostic = |limit, value, message| { ..shim_diagnostic("budget_exceeded", "wire.${limit}", message), details: [limit, value.to_str()] }

## A defect in roc-pdf or the bindings rather than a problem with the
## request: code `internal_invariant`, error `internal`.
internal_diagnostic : Str, Str -> Wire.Diagnostic
internal_diagnostic = |feature, message| shim_diagnostic("internal_invariant", feature, "${message}; this is a defect in roc-pdf or the bindings, please report it")

error_kind : Wire.ErrorKind -> Str
error_kind = |kind| match kind {
	Internal => "internal"
	InvalidDocument => "invalid_document"
	InvalidRequest => "invalid_request"
	InvalidResource => "invalid_resource"
	LimitExceeded => "limit_exceeded"
	UnsupportedFeature => "unsupported_feature"
}

## A batch with any `internal_invariant` diagnostic is `internal`; one whose
## every diagnostic is a budget is `limit_exceeded`, one whose every
## diagnostic is an unavailable feature is `unsupported_feature`, and any
## other batch is `invalid_document`.
batch_kind : List(Conformance.Diagnostic) -> Wire.ErrorKind
batch_kind = |diagnostics| {
	var $budgets = True
	var $features = True
	var $internal = False
	for diagnostic in diagnostics {
		budget = diagnostic.code == BudgetExceeded
		feature = diagnostic.code == FeatureUnavailable
		internal = diagnostic.code == InternalInvariant
		$budgets = $budgets and budget
		$features = $features and feature
		$internal = $internal or internal
	}
	if diagnostics.is_empty() {
		InvalidDocument
	} else if $internal {
		Internal
	} else if $budgets {
		LimitExceeded
	} else if $features {
		UnsupportedFeature
	} else {
		InvalidDocument
	}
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

validation_stage : Conformance.ValidationStage -> Wire.ValidationStage
validation_stage = |stage| match stage {
	AuthoringValidation => AuthoringValidation
	LoweredPlanValidation => LoweredPlanValidation
	ProfileValidation => ProfileValidation
}

stage_name : Wire.ValidationStage -> Str
stage_name = |stage| match stage {
	AuthoringValidation => "authoring_validation"
	LoweredPlanValidation => "lowered_plan_validation"
	ProfileValidation => "profile_validation"
}

package_diagnostic : Conformance.Diagnostic, JsonValue -> Wire.Diagnostic
package_diagnostic = |diagnostic, request| {
	clause_references: diagnostic.clause_references,
	code: diagnostic_code(diagnostic.code),
	details: diagnostic.details,
	feature: match diagnostic.feature {
		Feature(name) => Set(name)
		NoFeature => Unset
	},
	message: diagnostic.message,
	offset: Unset,
	path: match diagnostic.details {
		[first, ..] => translated(first, request)
		[] => Unset
	},
	requirement_ids: diagnostic.requirement_ids,
	stage: Set(validation_stage(diagnostic.stage)),
}

translated : Str, JsonValue -> [Set(Str), Unset]
translated = |path, request| match Diagnostics.pointer(path, request) {
	Ok(found) => Set(found)
	Err(Untranslatable) => Unset
}

## A metadata problem names the document's `title` or `language`.
metadata_diagnostic : Metadata.Error, JsonValue -> Wire.Diagnostic
metadata_diagnostic = |problem, request| {
	{ feature, field, message } = match problem {
		EmptyLanguage => { feature: "metadata.language", field: Set("language"), message: "the document language is empty" }
		EmptyTitle => { feature: "metadata.title", field: Set("title"), message: "the document title is empty" }
		InvalidTimestamp(_) => { feature: "metadata.timestamp", field: Unset, message: "a document timestamp is not of the form YYYY-MM-DDThh:mm:ssZ" }
		InvalidTitleScalar({ offset }) => { feature: "metadata.title", field: Set("title"), message: "the document title has a character XML cannot represent at byte ${offset.to_str()}" }
		LanguageNotCanonicalCase({ offset }) => { feature: "metadata.language", field: Set("language"), message: "the document language is not in canonical case at byte ${offset.to_str()}" }
		LanguageTooLong({ attempted, limit }) => { feature: "metadata.language", field: Set("language"), message: "the document language is ${attempted.to_str()} bytes; the limit is ${limit.to_str()}" }
		MalformedLanguageTag({ offset }) => { feature: "metadata.language", field: Set("language"), message: "the document language is not a well-formed language tag at byte ${offset.to_str()}" }
		TitleTooLong({ attempted, limit }) => { feature: "metadata.title", field: Set("title"), message: "the document title is ${attempted.to_str()} bytes; the limit is ${limit.to_str()}" }
		UnsupportedLanguageForm({ offset }) => { feature: "metadata.language", field: Set("language"), message: "the document language uses an unsupported tag form at byte ${offset.to_str()}" }
	}
	base = shim_diagnostic("invalid_document", feature, message)
	match field {
		Set(name) => { ..base, details: [name], path: translated(name, request) }
		Unset => base
	}
}

## One segment of an authored path: `name` or `name[index]`, where a name is
## lower-case ASCII letters, digits and underscores.
parse_segment : Str -> Try({ index : [Index(U64), NoIndex], name : Str }, [Untranslatable])
parse_segment = |segment| {
	bytes = segment.to_utf8()
	var $length = 0
	while $length < bytes.len() and is_name_byte(bytes.get($length) ?? 0) {
		$length = $length + 1
	}
	if $length == 0 {
		return Err(Untranslatable)
	}
	name = Str.from_utf8(bytes.sublist({ start: 0, len: $length })).map_err(|_| Untranslatable)?
	if $length == bytes.len() {
		return Ok({ index: NoIndex, name })
	}
	digits = bytes.sublist({ start: $length + 1, len: bytes.len() - $length - 2 })
	if bytes.get($length) != Ok('[') or bytes.last() != Ok(']') or digits.is_empty() or !digits.all(|byte| byte >= '0' and byte <= '9') {
		return Err(Untranslatable)
	}
	text = Str.from_utf8(digits).map_err(|_| Untranslatable)?
	position = U64.from_str(text).map_err(|_| Untranslatable)?
	Ok({ index: Index(position), name })
}

is_name_byte : U8 -> Bool
is_name_byte = |byte| (byte >= 'a' and byte <= 'z') or (byte >= '0' and byte <= '9') or byte == '_'

member : JsonValue, Str -> Try(JsonValue, [Untranslatable])
member = |value, key| match value {
	Object(members) => {
		for found in members {
			if found.key == key {
				return Ok(found.value)
			}
		}
		Err(Untranslatable)
	}
	_ => Err(Untranslatable)
}

type_name : JsonValue -> Try(Str, [Untranslatable])
type_name = |value| match member(value, "type") {
	Ok(String(name)) => Ok(name)
	_ => Err(Untranslatable)
}

element : JsonValue, U64 -> Try(JsonValue, [Untranslatable])
element = |value, position| match value {
	Array(items) => items.get(position).map_err(|_| Untranslatable)
	_ => Err(Untranslatable)
}

append_diagnostic : List(U8), Wire.Diagnostic -> List(U8)
append_diagnostic = |out, diagnostic| {
	var $out = append_text(out, "{\"code\":")
	$out = append_string($out, diagnostic.code)
	$out = match diagnostic.feature {
		Set(feature) => append_string(append_text($out, ",\"feature\":"), feature)
		Unset => $out
	}
	$out = match diagnostic.stage {
		Set(stage) => append_string(append_text($out, ",\"stage\":"), stage_name(stage))
		Unset => $out
	}
	$out = match diagnostic.path {
		Set(path) => append_string(append_text($out, ",\"path\":"), path)
		Unset => $out
	}
	$out = match diagnostic.offset {
		Set(offset) => append_text(append_text($out, ",\"offset\":"), offset.to_str())
		Unset => $out
	}
	$out = append_string(append_text($out, ",\"message\":"), diagnostic.message)
	$out = append_strings(append_text($out, ",\"details\":"), diagnostic.details)
	$out = append_strings(append_text($out, ",\"clause_references\":"), diagnostic.clause_references)
	$out = append_strings(append_text($out, ",\"requirement_ids\":"), diagnostic.requirement_ids)
	$out.append('}')
}

append_strings : List(U8), List(Str) -> List(U8)
append_strings = |out, items| {
	var $out = out.append('[')
	var $first = True
	for item in items {
		if !$first {
			$out = $out.append(',')
		}
		$first = False
		$out = append_string($out, item)
	}
	$out.append(']')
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
expect Str.from_utf8(Diagnostics.encode(Diagnostics.request_error("wire.x", "/a", "m"))) == Ok("{\"error\":\"invalid_request\",\"truncated\":false,\"diagnostics\":[{\"code\":\"invalid_request\",\"feature\":\"wire.x\",\"path\":\"/a\",\"message\":\"m\",\"details\":[],\"clause_references\":[],\"requirement_ids\":[]}]}")
expect Str.from_utf8(Diagnostics.encode(Diagnostics.parse_error({ offset: 3, path: Set("/a/0"), problem: LimitExceeded(Depth) }, { max_bytes: 9, max_depth: 2, max_items: 9 }))) == Ok("{\"error\":\"limit_exceeded\",\"truncated\":false,\"diagnostics\":[{\"code\":\"budget_exceeded\",\"feature\":\"wire.max_json_depth\",\"path\":\"/a/0\",\"offset\":3,\"message\":\"the request JSON nests deeper than max_json_depth (2) at byte 3\",\"details\":[\"max_json_depth\",\"2\"],\"clause_references\":[],\"requirement_ids\":[]}]}")
expect Diagnostics.parse_error({ offset: 5, path: Set("/a"), problem: DuplicateKey("a") }, { max_bytes: 9, max_depth: 2, max_items: 9 }).diagnostics.map(|d| (d.feature, d.offset, d.path)) == [(Set("wire.duplicate_key"), Set(5), Set("/a"))]
expect Diagnostics.parse_error({ offset: 1, path: Set(""), problem: InvalidJson("expected a value") }, { max_bytes: 9, max_depth: 2, max_items: 9 }).diagnostics.map(|d| d.feature) == [Set("wire.invalid_json")]
expect Diagnostics.parse_error({ offset: 2, path: Unset, problem: InvalidUtf8 }, { max_bytes: 9, max_depth: 2, max_items: 9 }).diagnostics.map(|d| (d.feature, d.offset, d.path)) == [(Set("wire.invalid_json"), Set(2), Unset)]
expect Diagnostics.parse_error({ offset: 4, path: Set("/a"), problem: LimitExceeded(Items) }, { max_bytes: 9, max_depth: 2, max_items: 3 }).diagnostics.map(|d| (d.feature, d.details)) == [(Set("wire.max_json_items"), ["max_json_items", "3"])]
expect {
	response = Diagnostics.parse_error({ offset: 0, path: Unset, problem: Unexpected("x") }, { max_bytes: 9, max_depth: 2, max_items: 9 })
	error_kind(response.error) == "internal" and response.diagnostics.map(|d| d.code) == ["internal_invariant"]
}
expect error_kind(Diagnostics.pdf_error(InternalGenerationFailure, Null).error) == "internal"

## Path translation, one case per path form that roc-pdf's tests assert. The
## request holds one of each shape the current wire types can express; forms
## naming wire types that do not exist yet must translate to nothing.
path_request : JsonValue
path_request = {
	text = |value| Object([{ key: "type", value: String("text") }, { key: "text", value: String(value) }])
	strong = Object([{ key: "type", value: String("strong") }, { key: "inlines", value: Array([text("b"), Object([{ key: "type", value: String("line_break") }])]) }])
	paragraph = Object([{ key: "type", value: String("rich_paragraph") }, { key: "inlines", value: Array([text("a"), strong]) }])
	cell = Object([{ key: "type", value: String("data") }, { key: "inlines", value: Array([text("c")]) }])
	row = Object([{ key: "cells", value: Array([cell, cell]) }])
	table = Object([
		{ key: "type", value: String("table") },
		{ key: "caption", value: Object([{ key: "caption", value: String("t") }]) },
		{ key: "columns", value: Array([]) },
		{ key: "header_rows", value: Array([row]) },
		{ key: "body_rows", value: Array([row, row]) },
	])
	title = Object([{ key: "type", value: String("title") }, { key: "text", value: String("t") }])
	document = Object([
		{ key: "language", value: String("en") },
		{ key: "title", value: String("t") },
		{ key: "contents", value: Array([title, table, paragraph]) },
	])
	Object([{ key: "schema", value: Number("1") }, { key: "options", value: Object([]) }, { key: "document", value: document }])
}

translates : Str -> Try(Str, [Untranslatable])
translates = |path| Diagnostics.pointer(path, path_request)

# contents[n]: a top-level block.
expect translates("contents[2]") == Ok("/document/contents/2")
# contents[n].inlines[n]: an inline of a paragraph.
expect translates("contents[2].inlines[1]") == Ok("/document/contents/2/inlines/1")
# contents[n].table.body_rows[n]: a body row; `table` names the variant.
expect translates("contents[1].table.body_rows[1]") == Ok("/document/contents/1/body_rows/1")
# contents[n].table.body_rows[n].cells[n]: a body cell.
expect translates("contents[1].table.body_rows[0].cells[1]") == Ok("/document/contents/1/body_rows/0/cells/1")
# contents[n].table.header_rows[n].cells[n]: a header cell.
expect translates("contents[1].table.header_rows[0].cells[0]") == Ok("/document/contents/1/header_rows/0/cells/0")
# contents[n].caption: a table's caption.
expect translates("contents[1].caption") == Ok("/document/contents/1/caption")
# Metadata fields, which `metadata_diagnostic` names.
expect translates("title") == Ok("/document/title")
expect translates("language") == Ok("/document/language")
# contents[n].inlines[n].inlines[n]: a nested inline, inside the `inlines`
# of a `strong`.
expect translates("contents[2].inlines[1].inlines[0]") == Ok("/document/contents/2/inlines/1/inlines/0")
expect translates("contents[2].inlines[1].inlines[1]") == Ok("/document/contents/2/inlines/1/inlines/1")
expect translates("contents[2].inlines[1].inlines[2]") == Err(Untranslatable)
# Forms of facade features the wire types do not cover yet translate to
# nothing until they do: groups, lists, entries, figures, fixed pages,
# templates and associated files.
expect translates("contents[1].contents[1]") == Err(Untranslatable)
expect translates("contents[0].contents[0].contents[0]") == Err(Untranslatable)
expect translates("contents[1].items[0].contents[1]") == Err(Untranslatable)
expect translates("contents[0].entries[0].destinations[1]") == Err(Untranslatable)
expect translates("contents[0].figure.caption") == Err(Untranslatable)
expect translates("contents[0].drawing.commands[8]") == Err(Untranslatable)
expect translates("pages[0].placements[1].field.id") == Err(Untranslatable)
expect translates("pages[0].paint_order[1]") == Err(Untranslatable)
expect translates("templates.first.header.start[0].inlines[1]") == Err(Untranslatable)
expect translates("templates.first.lead.contents[1]") == Err(Untranslatable)
expect translates("associated_files[0].filename") == Err(Untranslatable)
# An index past the end, an index on an object, a variant with an index,
# and text that is not a path all translate to nothing.
expect translates("contents[3]") == Err(Untranslatable)
expect translates("contents[1].caption[0]") == Err(Untranslatable)
expect translates("contents[1].table[0].body_rows[0]") == Err(Untranslatable)
expect translates("contents[0].table") == Err(Untranslatable)
expect translates("") == Err(Untranslatable)
expect translates("contents[01x]") == Err(Untranslatable)
expect translates("Contents[0]") == Err(Untranslatable)
expect translates("contents[]") == Err(Untranslatable)
