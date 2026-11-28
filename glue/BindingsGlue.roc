## The bindings glue spec. Run it over `shim/platform/schema-root.roc`:
##
##     roc glue glue/BindingsGlue.roc <out dir> shim/platform/schema-root.roc
##
## It reads the type table once into an intermediate `Model` (`build_model`)
## that fixes every mapping rule: which types exist, their generated names,
## which fields are optional, the scalar and list kinds, integer ranges, and
## how each union is encoded in JSON. Each generated file has its own emitter
## over that model and re-derives nothing. File names in the result are
## relative to the repository root.
##
## Emitters: the Roc decoder (`emit_wire_decode`), the JSON Schema
## (`emit_schema`) and the TypeScript types, constructors and encoder of the
## npm package (`emit_types_ts`), the Python types, constructors and
## encoders of the Python package (`emit_python`), and the Markdown reference
## of every wire type (`emit_reference`).
app [make_glue] { pf: platform glue }

import pf.Types
import pf.File
import pf.TypeInfo
import pf.TypeRepr
import pf.RecordField
import pf.TagVariant

make_glue : List(Types) -> Try(List(File), Str)
make_glue = |types_list| {
	rows = match types_list {
		[types] => types.types.map(|info| { repr: info.repr, shape_id: info.shape_id })
		_ => return Err("BindingsGlue expects the type table of exactly one platform, shim/platform/schema-root.roc")
	}
	model = build_model(rows)?
	schema = emit_schema(model)?
	wire_decode = emit_wire_decode(model)?
	types_ts = emit_types_ts(model)?
	python = emit_python(model)?
	reference = emit_reference(model)?
	Ok(
		[
			{ name: "schema/roc-pdf.schema.json", content: schema },
			{ name: "shim/app/WireDecode.roc", content: wire_decode },
			{ name: "npm/src/generated/types.ts", content: types_ts },
			{ name: "python/src/roc_pdf/_generated.py", content: python },
			{ name: "docs/reference.md", content: reference },
		],
	)
}

# ---------------------------------------------------------------------------
# Intermediate model
# ---------------------------------------------------------------------------

## One type table row, reduced to what the mapping rules read. Layout facts
## are deliberately absent: the wire format does not depend on them.
Row : { repr : TypeRepr, shape_id : U64 }

## The integer kinds a wire type may use. `int_range` gives each one's bounds.
IntKind : [I16, I32, I64, I8, U16, U32, U64, U8]

## A leaf type. `Named` is the generated name of a declaration in the model
## (a nominal record or union); `Dec` is a JSON number.
Leaf : [Bool, Dec, Int(IntKind), Named(Str), Str]

## A leaf wrapped in `lists` levels of `List` (JSON arrays).
Ty : { leaf : Leaf, lists : U64 }

## A record field. `optional` means the wire type was `[Set(T), Unset]` and
## `ty` is `T`: the field may be omitted from the JSON, and is never `null`.
Field : { name : Str, optional : Bool, ty : Ty }

## A record: its generated name and its fields, sorted by name.
RecordShape : { fields : List(Field), name : Str }

## A tag's payload:
## - `NoPayload`.
## - `Fields(record)`: an anonymous record written as the payload. Its
##   generated `record.name` is the tag name, unique across the model.
##   Occurs only in `Tagged` unions.
## - `RecordRef(record)`: a nominal record, with its fields resolved so an
##   emitter can inline them. Occurs only in `Tagged` unions.
## - `Value(ty)`: any other single value, including a nominal record in a
##   `Keyed` union. Occurs only in `Keyed` unions.
Payload : [Fields(RecordShape), NoPayload, RecordRef(RecordShape), Value(Ty)]

## How a union appears in JSON:
## - `Enum`: every tag is payload-free and is its snake_case name.
## - `Tagged`: at least one tag carries an anonymous record (`Fields`), or
##   every tag carries a record. Every tag is an object with a `type` field
##   holding its snake_case name: a record tag (`Fields` or `RecordRef`) adds
##   that record's fields, a payload-free tag (`NoPayload`) is
##   `{ "type": "<snake_case tag>" }` alone. No tag carries a `Value`, and
##   no payload record has a field named `type`.
## - `Keyed`: a payload-free tag (`NoPayload`) is its snake_case name; a tag
##   with one payload (`Value`) is the single-key object
##   `{ "<snake_case tag>": payload }`.
JsonEncoding : [Enum, Keyed, Tagged]

## `name` is the Roc tag name; `json` its snake_case JSON name, unique within
## the union.
Tag : { json : Str, name : Str, payload : Payload }

UnionShape : { encoding : JsonEncoding, name : Str, tags : List(Tag) }

Decl : [Record(RecordShape), Union(UnionShape)]

## Every nominal wire type, as declarations sorted by name, with fields and
## tags sorted by name, so every emitter walks the same deterministic order.
## Generated names are the Roc names with the `Wire.` prefix removed. Every
## declaration name and anonymous payload record name is distinct.
Model : { decls : List(Decl) }

wire_prefix : Str
wire_prefix = "Wire."

build_model : List(Row) -> Try(Model, Str)
build_model = |rows| {
	var $decls = []
	var $seen_shapes = []
	var $seen_names = []
	for row in rows {
		match row.repr {
			RocRecord(record) =>
				if !record.anonymous {
					name = nominal_name(record.name)?
					if !$seen_shapes.contains(row.shape_id) {
						if $seen_names.contains(name) {
							return Err("Wire.${name} has more than one shape; wire types take no type parameters")
						}
						fields = record_fields(rows, record.fields, "Wire.${name}")?
						$decls = $decls.append(Record({ fields, name }))
						$seen_shapes = $seen_shapes.append(row.shape_id)
						$seen_names = $seen_names.append(name)
					}
				}
			RocTagUnion(union) =>
				if union.name != "SetOrUnset" {
					name = nominal_name(union.name)?
					if !$seen_shapes.contains(row.shape_id) {
						if $seen_names.contains(name) {
							return Err("Wire.${name} has more than one shape; wire types take no type parameters")
						}
						decl = union_decl(rows, name, union.tags)?
						$decls = $decls.append(decl)
						$seen_shapes = $seen_shapes.append(row.shape_id)
						$seen_names = $seen_names.append(name)
					}
				}
			_ => {}
		}
	}
	decls = $decls.sort_with(|a, b| compare_str(decl_name(a), decl_name(b)))
	check_payload_names(decls)?
	Ok({ decls: decls })
}

decl_name : Decl -> Str
decl_name = |decl| match decl {
	Record(record) => record.name
	Union(union) => union.name
}

## Anonymous payload records are named after their tag; that name must not
## be taken by a declaration or by another payload record.
check_payload_names : List(Decl) -> Try({}, Str)
check_payload_names = |decls| {
	var $taken = decls.map(|decl| { name: decl_name(decl), owner: "Wire.${decl_name(decl)}" })
	for decl in decls {
		match decl {
			Union(union) =>
				for tag in union.tags {
					match tag.payload {
						Fields(record) => {
							owner = "Wire.${union.name}.${tag.name}"
							match $taken.find_first(|entry| entry.name == record.name) {
								Ok(other) => return Err("${owner}: its record payload is named ${record.name}, which ${other.owner} also uses; rename the tag or declare the payload as a nominal record")
								Err(NotFound) => {}
							}
							$taken = $taken.append({ name: record.name, owner })
						}
						_ => {}
					}
				}
			Record(_) => {}
		}
	}
	Ok({})
}

## The generated name of a nominal wire type. Anything not declared inside
## `Wire` is a structural type with a synthetic name, which the rules forbid.
nominal_name : Str -> Try(Str, Str)
nominal_name = |qualified|
	if qualified.starts_with(wire_prefix) {
		match qualified.drop_prefix(wire_prefix) {
			"" => Err("a wire type has an empty name")
			name => if name.contains(".") Err("${qualified} is nested; declare wire types directly inside Wire") else Ok(name)
		}
	} else {
		Err("${qualified} is a structural or non-Wire type; declare it as a nominal type inside Wire")
	}

row_at : List(Row), U64 -> Try(Row, Str)
row_at = |rows, id| rows.get(id).map_err(|_| "type id ${id.to_str()} is outside the type table")

record_fields : List(Row), List(RecordField), Str -> Try(List(Field), Str)
record_fields = |rows, raw_fields, owner| {
	var $fields = []
	for raw in raw_fields {
		if !raw.is_padding {
			field = field_of(rows, raw.name, raw.type_id, "${owner}.${raw.name}")?
			$fields = $fields.append(field)
		}
	}
	Ok($fields.sort_with(|a, b| compare_str(a.name, b.name)))
}

field_of : List(Row), Str, U64, Str -> Try(Field, Str)
field_of = |rows, name, type_id, context| {
	row = row_at(rows, type_id).map_err(|problem| "${context}: ${problem}")?
	match row.repr {
		RocTagUnion(union) =>
			if union.name == "SetOrUnset" {
				payload = optional_payload(union.tags, context)?
				ty = ty_of(rows, payload, context)?
				Ok({ name, optional: True, ty })
			} else {
				ty = ty_of(rows, type_id, context)?
				Ok({ name, optional: False, ty })
			}
		_ => {
			ty = ty_of(rows, type_id, context)?
			Ok({ name, optional: False, ty })
		}
	}
}

optional_payload : List(TagVariant), Str -> Try(U64, Str)
optional_payload = |tags, context| match tags {
	[set, unset] if set.name == "Set" and unset.name == "Unset" and unset.payload.is_empty() =>
		match set.payload {
			[payload] => Ok(payload)
			_ => Err("${context}: Set must carry exactly one payload")
		}
	_ => Err("${context}: an optional field must have type [Set(T), Unset]")
}

ty_of : List(Row), U64, Str -> Try(Ty, Str)
ty_of = |rows, type_id, context| {
	row = row_at(rows, type_id).map_err(|problem| "${context}: ${problem}")?
	scalar = |leaf| Ok({ leaf, lists: 0 })
	match row.repr {
		RocList(element) => {
			inner = ty_of(rows, element, context)?
			Ok({ ..inner, lists: inner.lists + 1 })
		}
		RocStr => scalar(Str)
		RocBool => scalar(Bool)
		RocDec => scalar(Dec)
		RocU8 => scalar(Int(U8))
		RocU16 => scalar(Int(U16))
		RocU32 => scalar(Int(U32))
		RocU64 => scalar(Int(U64))
		RocI8 => scalar(Int(I8))
		RocI16 => scalar(Int(I16))
		RocI32 => scalar(Int(I32))
		RocI64 => scalar(Int(I64))
		RocRecord(record) =>
			if record.anonymous {
				Err("${context}: a structural record is allowed only as a tag payload; declare it as a nominal type inside Wire")
			} else {
				name = nominal_name(record.name).map_err(|problem| "${context}: ${problem}")?
				scalar(Named(name))
			}
		RocTagUnion(union) =>
			if union.name == "SetOrUnset" {
				Err("${context}: [Set(T), Unset] is allowed only as the type of a record field")
			} else {
				name = nominal_name(union.name).map_err(|problem| "${context}: ${problem}")?
				scalar(Named(name))
			}
		RocBox(_) => Err("${context}: Box is not allowed in wire types; recurse through List")
		RocErasedCallable(_) => Err("${context}: functions are not allowed in wire types")
		RocUnknown(name) => Err("${context}: unresolved type ${name}; wire types take no type parameters")
		RocUnit => Err("${context}: the unit type {} is not allowed in wire types")
		RocF32 | RocF64 => Err("${context}: floating-point numbers are not allowed in wire types; use Dec")
		RocI128 | RocU128 => Err("${context}: 128-bit integers are not allowed in wire types")
		_ => Err("${context}: vector types are not allowed in wire types")
	}
}

tag_payload : List(Row), TagVariant, Str -> Try(Payload, Str)
tag_payload = |rows, tag, context| match tag.payload {
	[] => Ok(NoPayload)
	[type_id] => {
		row = row_at(rows, type_id).map_err(|problem| "${context}: ${problem}")?
		match row.repr {
			RocRecord(record) =>
				if record.anonymous {
					fields = record_fields(rows, record.fields, context)?
					Ok(Fields({ fields, name: tag.name }))
				} else {
					name = nominal_name(record.name).map_err(|problem| "${context}: ${problem}")?
					fields = record_fields(rows, record.fields, "Wire.${name}")?
					Ok(RecordRef({ fields, name }))
				}
			_ => {
				ty = ty_of(rows, type_id, context)?
				Ok(Value(ty))
			}
		}
	}
	_ => Err("${context}: a tag carries at most one payload; wrap several in a record")
}

is_record_payload : Payload -> Bool
is_record_payload = |payload| match payload {
	Fields(_) | RecordRef(_) => True
	_ => False
}

is_anonymous_record : Payload -> Bool
is_anonymous_record = |payload| match payload {
	Fields(_) => True
	_ => False
}

union_decl : List(Row), Str, List(TagVariant) -> Try(Decl, Str)
union_decl = |rows, name, variants| {
	if variants.is_empty() {
		return Err("Wire.${name} has no tags")
	}
	var $raw = []
	var $json_names = []
	for variant in variants {
		context = "Wire.${name}.${variant.name}"
		payload = tag_payload(rows, variant, context)?
		json = snake_case(variant.name)
		if $json_names.contains(json) {
			return Err("Wire.${name}: two tags have the JSON name \"${json}\"")
		}
		$json_names = $json_names.append(json)
		$raw = $raw.append({ json, name: variant.name, payload })
	}
	tags = $raw.sort_with(|a, b| compare_str(a.name, b.name))
	if tags.all(|tag| tag.payload == NoPayload) {
		Ok(Union({ encoding: Enum, name, tags }))
	} else if tags.any(|tag| is_anonymous_record(tag.payload)) or tags.all(|tag| is_record_payload(tag.payload)) {
		for tag in tags {
			fields = match tag.payload {
				Fields(record) | RecordRef(record) => record.fields
				NoPayload => []
				Value(_) => return Err("Wire.${name}.${tag.name}: a tag of a union whose tags carry records must carry a record or nothing; wrap its payload in a record such as { value : T }")
			}
			if fields.any(|field| field.name == "type") {
				return Err("Wire.${name}.${tag.name}: a field named type collides with the union's type field")
			}
		}
		Ok(Union({ encoding: Tagged, name, tags }))
	} else {
		keyed = tags.map(
			|tag| match tag.payload {
				RecordRef(record) => { ..tag, payload: Value({ leaf: Named(record.name), lists: 0 }) }
				_ => tag
			},
		)
		Ok(Union({ encoding: Keyed, name, tags: keyed }))
	}
}

## The inclusive bounds of an integer kind, as decimal text.
int_range : IntKind -> { max : Str, min : Str }
int_range = |kind| match kind {
	U8 => { min: "0", max: "255" }
	U16 => { min: "0", max: "65535" }
	U32 => { min: "0", max: "4294967295" }
	U64 => { min: "0", max: "18446744073709551615" }
	I8 => { min: "-128", max: "127" }
	I16 => { min: "-32768", max: "32767" }
	I32 => { min: "-2147483648", max: "2147483647" }
	I64 => { min: "-9223372036854775808", max: "9223372036854775807" }
}

# ---------------------------------------------------------------------------
# Shared naming helpers
# ---------------------------------------------------------------------------

is_upper : U8 -> Bool
is_upper = |byte| byte >= 'A' and byte <= 'Z'

## `AccessibleArchiveWithFiles` -> `accessible_archive_with_files`.
snake_case : Str -> Str
snake_case = |name| {
	bytes = name.to_utf8()
	var $out = List.with_capacity(bytes.len() * 2)
	var $index = 0
	for byte in bytes {
		if is_upper(byte) {
			if $index > 0 {
				$out = $out.append('_')
			}
			$out = $out.append(byte + 32)
		} else {
			$out = $out.append(byte)
		}
		$index = $index + 1
	}
	Str.from_utf8_lossy($out)
}

compare_str : Str, Str -> [Before, Same, After]
compare_str = |a, b| {
	left = a.to_utf8()
	right = b.to_utf8()
	var $index = 0
	while $index < left.len() and $index < right.len() {
		x = left.get($index) ?? 0
		y = right.get($index) ?? 0
		if x < y {
			return Before
		}
		if x > y {
			return After
		}
		$index = $index + 1
	}
	if left.len() < right.len() {
		Before
	} else if left.len() > right.len() {
		After
	} else {
		Same
	}
}

quote : Str -> Str
quote = |text| "\"${text}\""

generated_note : Str
generated_note = "GENERATED by glue/BindingsGlue.roc from shim/platform/Wire.roc. Do not edit; run scripts/regenerate.py."

# ---------------------------------------------------------------------------
# Emitter: schema/roc-pdf.schema.json
# ---------------------------------------------------------------------------

## A JSON value to print. `Num` holds number text verbatim.
JsonOut := [Arr(List(JsonOut)), Bool(Bool), Num(Str), Obj(List({ key : Str, value : JsonOut })), Text(Str)]

kv : Str, JsonOut -> { key : Str, value : JsonOut }
kv = |key, value| { key, value }

## A JSON string literal: `"` and `\` escaped, control characters as `\u00XX`.
json_string : Str -> Str
json_string = |text| {
	bytes = text.to_utf8()
	hex = "0123456789abcdef".to_utf8()
	var $out = List.with_capacity(bytes.len() + 2)
	$out = $out.append('"')
	for byte in bytes {
		if byte == '"' or byte == '\\' {
			$out = $out.append('\\').append(byte)
		} else if byte < 0x20 {
			$out = $out.append('\\').append('u').append('0').append('0')
			$out = $out.append(hex.get((byte // 16).to_u64()) ?? '0').append(hex.get((byte % 16).to_u64()) ?? '0')
		} else {
			$out = $out.append(byte)
		}
	}
	Str.from_utf8_lossy($out.append('"'))
}

is_scalar : JsonOut -> Bool
is_scalar = |value| match value {
	Arr(_) | Obj(_) => False
	_ => True
}

## Two-space indentation; an array of scalars stays on one line.
render_json : JsonOut, Str -> Str
render_json = |value, indent| match value {
	Text(text) => json_string(text)
	Num(text) => text
	Bool(flag) => if flag "true" else "false"
	Arr(items) =>
		if items.is_empty() {
			"[]"
		} else if items.all(is_scalar) {
			"[${Str.join_with(items.map(|item| render_json(item, indent)), ", ")}]"
		} else {
			inner = "${indent}  "
			"[\n${Str.join_with(items.map(|item| "${inner}${render_json(item, inner)}"), ",\n")}\n${indent}]"
		}
	Obj(members) =>
		if members.is_empty() {
			"{}"
		} else {
			inner = "${indent}  "
			"{\n${Str.join_with(members.map(|member| "${inner}${json_string(member.key)}: ${render_json(member.value, inner)}"), ",\n")}\n${indent}}"
		}
}

json_type : Str -> { key : Str, value : JsonOut }
json_type = |name| kv("type", Text(name))

leaf_schema : Leaf -> JsonOut
leaf_schema = |leaf| match leaf {
	Str => Obj([json_type("string")])
	Bool => Obj([json_type("boolean")])
	Dec => Obj([json_type("number")])
	Int(kind) => {
		range = int_range(kind)
		Obj([json_type("integer"), kv("minimum", Num(range.min)), kv("maximum", Num(range.max))])
	}
	Named(name) => Obj([kv("$ref", Text("#/$defs/${name}"))])
}

ty_schema : Ty -> JsonOut
ty_schema = |ty| {
	var $schema = leaf_schema(ty.leaf)
	var $depth = ty.lists
	while $depth > 0 {
		$schema = Obj([json_type("array"), kv("items", $schema)])
		$depth = $depth - 1
	}
	$schema
}

## A closed object: `leading` properties first (the `type` of a tagged
## union), then the fields; optional fields are not required.
object_schema : List({ key : Str, value : JsonOut }), List(Str), List(Field) -> JsonOut
object_schema = |leading, leading_required, fields| {
	properties = leading.concat(fields.map(|field| kv(field.name, ty_schema(field.ty))))
	required = leading_required.concat(fields.keep_if(|field| !field.optional).map(|field| field.name))
	required_member = if required.is_empty() [] else [kv("required", Arr(required.map(|name| Text(name))))]
	Obj(
		[json_type("object"), kv("properties", Obj(properties))]
			.concat(required_member)
			.append(kv("additionalProperties", Bool(False))),
	)
}

tag_schema : UnionShape, Tag -> JsonOut
tag_schema = |union, tag| match union.encoding {
	Enum => Obj([kv("const", Text(tag.json))])
	Tagged =>
		match tag.payload {
			Fields(record) | RecordRef(record) => object_schema([kv("type", Obj([kv("const", Text(tag.json))]))], ["type"], record.fields)
			_ => object_schema([kv("type", Obj([kv("const", Text(tag.json))]))], ["type"], [])
		}
	Keyed =>
		match tag.payload {
			Value(ty) => object_schema([], [], [{ name: tag.json, optional: False, ty }])
			_ => Obj([kv("const", Text(tag.json))])
		}
}

decl_schema : Decl -> JsonOut
decl_schema = |decl| match decl {
	Record(record) => object_schema([], [], record.fields)
	Union(union) =>
		match union.encoding {
			Enum => Obj([json_type("string"), kv("enum", Arr(union.tags.map(|tag| Text(tag.json))))])
			_ => Obj([kv("oneOf", Arr(union.tags.map(|tag| tag_schema(union, tag))))])
		}
}

## The response in the diagnostics shape of contributing.md, used only when the type
## table has no `Wire.Response`.
fallback_response : List(Decl)
fallback_response = {
	str = { leaf: Str, lists: 0 }
	strs = { leaf: Str, lists: 1 }
	required = |name, ty| { name, optional: False, ty }
	[
		Record(
			{
				name: "Diagnostic",
				fields: [
					required("clause_references", strs),
					required("code", str),
					required("details", strs),
					required("feature", str),
					required("message", str),
					{ name: "path", optional: True, ty: str },
					required("requirement_ids", strs),
					required("stage", str),
				],
			},
		),
		Union(
			{
				encoding: Enum,
				name: "ErrorKind",
				tags: ["Internal", "InvalidDocument", "InvalidRequest", "InvalidResource", "LimitExceeded", "UnsupportedFeature"].map(|tag| { json: snake_case(tag), name: tag, payload: NoPayload }),
			},
		),
		Record(
			{
				name: "Response",
				fields: [
					required("diagnostics", { leaf: Named("Diagnostic"), lists: 1 }),
					required("error", { leaf: Named("ErrorKind"), lists: 0 }),
					required("truncated", { leaf: Bool, lists: 0 }),
				],
			},
		),
	]
}

## The declarations the schema describes: the model, plus the fixed response
## when the type table lacks one.
schema_decls : Model -> Try(List(Decl), Str)
schema_decls = |model| {
	names = model.decls.map(decl_name)
	if !names.contains("Request") {
		return Err("the type table has no Wire.Request, the root of the request schema")
	}
	if names.contains("Response") {
		Ok(model.decls)
	} else {
		for decl in fallback_response {
			if names.contains(decl_name(decl)) {
				return Err("Wire.${decl_name(decl)} exists but Wire.Response does not; declare Wire.Response or rename it")
			}
		}
		Ok(model.decls.concat(fallback_response).sort_with(|a, b| compare_str(decl_name(a), decl_name(b))))
	}
}

## Draft 2020-12. The root validates a request; `#/$defs/Response` validates
## a rejection response. Every wire type is a definition under `$defs`.
emit_schema : Model -> Try(Str, Str)
emit_schema = |model| {
	decls = schema_decls(model)?
	root = Obj(
		[
			kv("$schema", Text("https://json-schema.org/draft/2020-12/schema")),
			kv("$comment", Text(generated_note)),
			kv("title", Text("roc-pdf render request")),
			kv("description", Text("A render request for the roc-pdf WebAssembly module. A rejection response validates against #/$defs/Response.")),
			kv("$ref", Text("#/$defs/Request")),
			kv("$defs", Obj(decls.map(|decl| kv(decl_name(decl), decl_schema(decl))))),
		],
	)
	Ok("${render_json(root, "")}\n")
}

# ---------------------------------------------------------------------------
# Emitter: shim/app/WireDecode.roc
# ---------------------------------------------------------------------------

generated_header : Str -> Str
generated_header = |comment| "${comment} GENERATED by glue/BindingsGlue.roc from shim/platform/Wire.roc.\n${comment} Do not edit; run scripts/regenerate.py.\n"

decoder_name : Str -> Str
decoder_name = |type_name| "decode_${snake_case(type_name)}"

int_decoder : IntKind -> Str
int_decoder = |kind| match kind {
	U8 => "Decode.u8"
	U16 => "Decode.u16"
	U32 => "Decode.u32"
	U64 => "Decode.u64"
	I8 => "Decode.i8"
	I16 => "Decode.i16"
	I32 => "Decode.i32"
	I64 => "Decode.i64"
}

leaf_decoder : Leaf -> Str
leaf_decoder = |leaf| match leaf {
	Str => "Decode.str"
	Bool => "Decode.bool"
	Dec => "Decode.dec"
	Int(kind) => int_decoder(kind)
	Named(name) => decoder_name(name)
}

## A decoder expression of type `JsonValue, Str -> Try(T, Decode.Error)`.
ty_decoder : Ty -> Str
ty_decoder = |ty| {
	var $expr = leaf_decoder(ty.leaf)
	var $depth = ty.lists
	while $depth > 0 {
		v = "v${$depth.to_str()}"
		p = "p${$depth.to_str()}"
		$expr = "|${v}, ${p}| Decode.list(${v}, ${p}, ${$expr})"
		$depth = $depth - 1
	}
	$expr
}

## A call decoding `value` at `path` as `ty`.
ty_decode_call : Ty, Str, Str -> Str
ty_decode_call = |ty, value, path|
	if ty.lists == 0 {
		"${leaf_decoder(ty.leaf)}(${value}, ${path})"
	} else {
		"Decode.list(${value}, ${path}, ${ty_decoder({ ..ty, lists: ty.lists - 1 })})"
	}

## Statements binding `f_<field>` for each field from `members` at `path`.
field_bindings : List(Field), Str -> List(Str)
field_bindings = |fields, indent| fields.map(
	|field| {
		helper = if field.optional "Decode.optional" else "Decode.required"
		"${indent}f_${field.name} = ${helper}(members, path, ${quote(field.name)}, ${ty_decoder(field.ty)})?"
	},
)

record_literal : List(Field) -> Str
record_literal = |fields| {
	parts = fields.map(|field| "${field.name}: f_${field.name}")
	if parts.is_empty() "{}" else "{ ${Str.join_with(parts, ", ")} }"
}

allowed_list : List(Str) -> Str
allowed_list = |names| "[${Str.join_with(names.sort_with(compare_str).map(quote), ", ")}]"

field_names : List(Field) -> List(Str)
field_names = |fields| fields.map(|field| field.name)

emit_record : Str, List(Field) -> List(Str)
emit_record = |name, fields| {
	fn_name = decoder_name(name)
	[
		"${fn_name} : JsonValue, Str -> Try(Wire.${name}, Decode.Error)",
		"${fn_name} = |value, path| {",
		"\tmembers = Decode.members(value, path)?",
		"\tDecode.only(members, path, ${allowed_list(field_names(fields))})?",
		"\t${fn_name}_fields(members, path)",
		"}",
		"",
		"${fn_name}_fields : List(Decode.Member), Str -> Try(Wire.${name}, Decode.Error)",
		"${fn_name}_fields = |members, path| {",
	]
	.concat(field_bindings(fields, "\t"))
	.concat(["\tOk(${record_literal(fields)})", "}", ""])
}

emit_enum : Str, List(Tag) -> List(Str)
emit_enum = |name, tags| {
	fn_name = decoder_name(name)
	arms = tags.map(|tag| "\t\t${quote(tag.json)} => Ok(${tag.name})")
	[
		"${fn_name} : JsonValue, Str -> Try(Wire.${name}, Decode.Error)",
		"${fn_name} = |value, path| {",
		"\tname = Decode.enum_name(value, path)?",
		"\tmatch name {",
	]
	.concat(arms)
	.concat(["\t\t_ => Err(Decode.unknown_tag(path, name))", "\t}", "}", ""])
}

emit_tagged : Str, List(Tag) -> Try(List(Str), Str)
emit_tagged = |name, tags| {
	fn_name = decoder_name(name)
	var $lines = [
		"${fn_name} : JsonValue, Str -> Try(Wire.${name}, Decode.Error)",
		"${fn_name} = |value, path| {",
		"\tmembers = Decode.members(value, path)?",
		"\ttag = Decode.type_name(members, path)?",
		"\tmatch tag {",
	]
	for tag in tags {
		arm = match tag.payload {
			Fields(record) =>
				["\t\t${quote(tag.json)} => {", "\t\t\tDecode.only(members, path, ${allowed_list(field_names(record.fields).append("type"))})?"]
					.concat(field_bindings(record.fields, "\t\t\t"))
					.concat(["\t\t\tOk(${tag.name}(${record_literal(record.fields)}))", "\t\t}"])
			RecordRef(record) =>
				[
					"\t\t${quote(tag.json)} => {",
					"\t\t\tDecode.only(members, path, ${allowed_list(field_names(record.fields).append("type"))})?",
					"\t\t\tOk(${tag.name}(${decoder_name(record.name)}_fields(members, path)?))",
					"\t\t}",
				]
			NoPayload =>
				[
					"\t\t${quote(tag.json)} => {",
					"\t\t\tDecode.only(members, path, [\"type\"])?",
					"\t\t\tOk(${tag.name})",
					"\t\t}",
				]
			Value(_) => return Err("Wire.${name}.${tag.name}: internal error, a tagged union tag with a value payload")
		}
		$lines = $lines.concat(arm)
	}
	Ok($lines.concat(["\t\t_ => Err(Decode.unknown_tag(Decode.child(path, \"type\"), tag))", "\t}", "}", ""]))
}

emit_keyed : Str, List(Tag) -> List(Str)
emit_keyed = |name, tags| {
	fn_name = decoder_name(name)
	# A known tag in the other form is a wrong type, not an unknown tag.
	arms = tags.join_map(
		|tag| match tag.payload {
			Value(ty) => [
				"\tKeyed(${quote(tag.json)}, payload) => Ok(${tag.name}(${ty_decode_call(ty, "payload", "Decode.child(path, ${quote(tag.json)})")}?))",
				"\tBare(${quote(tag.json)}) => Err(Decode.wrong_type(path, ${quote("an object with the single key \\\"${tag.json}\\\"")}))",
			]
			_ => [
				"\tBare(${quote(tag.json)}) => Ok(${tag.name})",
				"\tKeyed(${quote(tag.json)}, _) => Err(Decode.wrong_type(path, ${quote("the string \\\"${tag.json}\\\"")}))",
			]
		},
	)
	[
		"${fn_name} : JsonValue, Str -> Try(Wire.${name}, Decode.Error)",
		"${fn_name} = |value, path| match Decode.keyed(value, path)? {",
	]
	.concat(arms)
	.concat(["\tBare(other) => Err(Decode.unknown_tag(path, other))", "\tKeyed(other, _) => Err(Decode.unknown_tag(path, other))", "}", ""])
}

decl_decoder : Decl -> Try(List(Str), Str)
decl_decoder = |decl| match decl {
	Record(record) => Ok(emit_record(record.name, record.fields))
	Union(union) =>
		match union.encoding {
			Enum => Ok(emit_enum(union.name, union.tags))
			Tagged => emit_tagged(union.name, union.tags)
			Keyed => Ok(emit_keyed(union.name, union.tags))
		}
}

emit_wire_decode : Model -> Try(Str, Str)
emit_wire_decode = |model| {
	var $exposed = []
	var $bodies = []
	for decl in model.decls {
		name = decl_name(decl)
		$exposed = $exposed.concat(
			[
				"\t${snake_case(name)} : JsonValue, Str -> Try(Wire.${name}, Decode.Error)",
				"\t${snake_case(name)} = ${decoder_name(name)}",
				"",
			],
		)
		body = decl_decoder(decl)?
		$bodies = $bodies.concat(body)
	}
	lines = [
		generated_header("#"),
		"import pf.Wire",
		"import Decode",
		"import parser.JsonValue",
		"",
		"## A decoder per wire type, from a parsed JSON value and the JSON Pointer",
		"## of that value (\"\" for the request root) to the wire value, or the first",
		"## problem found as a `Decode.Error`.",
		"WireDecode := [].{",
	]
		.concat($exposed.drop_last(1))
		.concat(["}", ""])
		.concat($bodies)
	Ok(Str.join_with(lines, "\n"))
}

# ---------------------------------------------------------------------------
# Emitter: npm/src/generated/types.ts
# ---------------------------------------------------------------------------
#
# Three sections, each in model order:
#
# - Types: an interface per record, a string literal union per `Enum`, a
#   discriminated union on `type` per `Tagged` union, and string literals and
#   single-key objects per `Keyed` union. Integers are `number`, and `U64`
#   and `I64` are `number | bigint`; lists are `readonly` arrays.
# - Constructors: a function per tag of every `Tagged` union, named in
#   camelCase after the tag (`ts_constructors`). It takes the payload's
#   fields as one object, or, for a single required field whose JSON value is
#   never an object, that value alone. Where a payload field is a list of
#   `Inline`, it also takes a string, alone or as an item of the list, which
#   becomes one `text` inline.
# - Encoder: `encodeRequest` writes a `Request` as JSON text, walking the
#   value by wire type. It checks only what JSON text cannot carry exactly:
#   an integer must be a safe integer or a `bigint` (in a 64-bit field) within
#   its kind's range, a number must be finite, and an object must be a plain
#   object. Everything else, including unknown keys and wrong types, is
#   written as it is for the module to diagnose with its JSON Pointer.

## The union whose `List` a string may stand for, and the JSON name of the tag
## the string becomes.
ts_inline_union : Str
ts_inline_union = "Inline"

ts_inline_text : Str
ts_inline_text = "text"

## Unions whose constructors keep the bare camelCase tag name when another
## tagged union has a tag of the same name. The other union's constructor is
## then qualified with its union name: `Inline.Text` is `text`, and
## `DrawingCommand.Text` is `drawingCommandText`.
ts_primary_unions : List(Str)
ts_primary_unions = ["Block", "Cell", "Color", "Inline"]

## Names a constructor may not take: JavaScript reserved words, and the names
## exported beside the constructors by this file and by the npm package.
ts_reserved : List(Str)
ts_reserved = [
	"arguments",
	"await",
	"break",
	"case",
	"catch",
	"class",
	"const",
	"continue",
	"debugger",
	"default",
	"delete",
	"do",
	"else",
	"encodeRequest",
	"enum",
	"eval",
	"export",
	"extends",
	"false",
	"finally",
	"for",
	"function",
	"if",
	"implements",
	"import",
	"in",
	"init",
	"instanceof",
	"interface",
	"let",
	"new",
	"null",
	"package",
	"private",
	"protected",
	"public",
	"render",
	"renderJson",
	"renderSync",
	"return",
	"static",
	"super",
	"switch",
	"this",
	"throw",
	"toInlines",
	"true",
	"try",
	"typeof",
	"var",
	"versions",
	"void",
	"while",
	"with",
	"yield",
]

## `PageBreak` -> `pageBreak`.
lower_first : Str -> Str
lower_first = |name| {
	bytes = name.to_utf8()
	match bytes {
		[first, ..] if is_upper(first) => Str.from_utf8_lossy([first + 32].concat(bytes.drop_first(1)))
		_ => name
	}
}

int_name : IntKind -> Str
int_name = |kind| match kind {
	U8 => "U8"
	U16 => "U16"
	U32 => "U32"
	U64 => "U64"
	I8 => "I8"
	I16 => "I16"
	I32 => "I32"
	I64 => "I64"
}

## A 64-bit kind, which may hold integers a JavaScript number cannot.
is_wide_int : IntKind -> Bool
is_wide_int = |kind| match kind {
	U64 | I64 => True
	_ => False
}

ts_leaf : Leaf -> Str
ts_leaf = |leaf| match leaf {
	Str => "string"
	Bool => "boolean"
	Dec => "number"
	Int(kind) => if is_wide_int(kind) "number | bigint" else "number"
	Named(name) => name
}

is_inline_list : Ty -> Bool
is_inline_list = |ty| ty.lists == 1 and ty.leaf == Named(ts_inline_union)

## The TypeScript type of `ty`. `inline_content` is the type a list of
## `Inline` takes (`InlineContent` in constructor arguments), or "" for
## `readonly Inline[]`.
ts_ty : Ty, Str -> Str
ts_ty = |ty, inline_content|
	if inline_content != "" and is_inline_list(ty) {
		inline_content
	} else {
		var $out = ts_leaf(ty.leaf)
		var $depth = ty.lists
		while $depth > 0 {
			element = if $out.contains(" ") "(${$out})" else $out
			$out = "readonly ${element}[]"
			$depth = $depth - 1
		}
		$out
	}

ts_field : Field, Str -> Str
ts_field = |field, inline_content| {
	mark = if field.optional "?" else ""
	"${field.name}${mark}: ${ts_ty(field.ty, inline_content)}"
}

ts_object : List(Str) -> Str
ts_object = |members| if members.is_empty() "{}" else "{ ${Str.join_with(members, "; ")} }"

## `export type <name> =` and one `| <variant>` line per variant.
ts_union_lines : Str, List(Str) -> List(Str)
ts_union_lines = |name, variants| {
	last = variants.len() - 1
	["export type ${name} ="].concat(variants.map_with_index(|variant, index| if index == last "  | ${variant};" else "  | ${variant}"))
}

ts_tagged_variant : Str, Tag -> Try(Str, Str)
ts_tagged_variant = |union_name, tag| {
	discriminator = "type: ${quote(tag.json)}"
	match tag.payload {
		Fields(record) => Ok(ts_object([discriminator].concat(record.fields.map(|field| ts_field(field, "")))))
		RecordRef(record) => Ok("(${ts_object([discriminator])} & ${record.name})")
		NoPayload => Ok(ts_object([discriminator]))
		Value(_) => Err("Wire.${union_name}.${tag.name}: internal error, a tagged union tag with a value payload")
	}
}

ts_keyed_variant : Str, Tag -> Try(Str, Str)
ts_keyed_variant = |union_name, tag| match tag.payload {
	Value(ty) => Ok(ts_object(["${tag.json}: ${ts_ty(ty, "")}"]))
	NoPayload => Ok(quote(tag.json))
	_ => Err("Wire.${union_name}.${tag.name}: internal error, a keyed union tag with a record payload")
}

ts_decl_type : Decl -> Try(List(Str), Str)
ts_decl_type = |decl| match decl {
	Record(record) =>
		if record.fields.is_empty() {
			Ok(["export interface ${record.name} {}"])
		} else {
			Ok(["export interface ${record.name} {"].concat(record.fields.map(|field| "  ${ts_field(field, "")};")).append("}"))
		}
	Union(union) =>
		match union.encoding {
			Enum => Ok(["export type ${union.name} = ${Str.join_with(union.tags.map(|tag| quote(tag.json)), " | ")};"])
			Tagged => {
				var $variants = []
				for tag in union.tags {
					$variants = $variants.append(ts_tagged_variant(union.name, tag)?)
				}
				Ok(ts_union_lines(union.name, $variants))
			}
			Keyed => {
				var $variants = []
				for tag in union.tags {
					$variants = $variants.append(ts_keyed_variant(union.name, tag)?)
				}
				Ok(ts_union_lines(union.name, $variants))
			}
		}
}

## One constructor: the generated function `name` builds `tag` of `union`.
TsCtor : { name : Str, tag : Tag, union : Str }

## A constructor per tag of every `Tagged` union, in model order. A tag's
## constructor is its camelCase name, unless a tag of another tagged union
## has the same name and its own union is not one of `ts_primary_unions`;
## then it is the camelCase union name followed by the tag name. A name that
## is reserved, or that two constructors would share, is an error.
ts_constructors : List(Decl) -> Try(List(TsCtor), Str)
ts_constructors = |decls| {
	var $unions = []
	for decl in decls {
		match decl {
			Union(union) => if union.encoding == Tagged { $unions = $unions.append(union) }
			Record(_) => {}
		}
	}
	unions = $unions
	var $ctors = []
	for union in unions {
		for tag in union.tags {
			base = lower_first(tag.name)
			shared = unions.any(|other| other.name != union.name and other.tags.any(|other_tag| lower_first(other_tag.name) == base))
			name = if shared and !ts_primary_unions.contains(union.name) lower_first("${union.name}${tag.name}") else base
			owner = "Wire.${union.name}.${tag.name}"
			if ts_reserved.contains(name) {
				return Err("${owner}: its TypeScript constructor would be named ${name}, which is reserved; rename the tag")
			}
			match $ctors.find_first(|ctor| ctor.name == name) {
				Ok(other) => return Err("${owner}: its TypeScript constructor ${name} is also the constructor of Wire.${other.union}.${other.tag.name}; rename one of the tags")
				Err(NotFound) => {}
			}
			$ctors = $ctors.append({ name, tag, union: union.name })
		}
	}
	Ok($ctors)
}

## The constructor a string in place of inline content expands to, or "" when
## the model has no `Inline` union. The `Inline` union must be tagged and
## have a `text` tag carrying exactly `{ text : Str }`.
ts_inline_text_ctor : List(Decl), List(TsCtor) -> Try(Str, Str)
ts_inline_text_ctor = |decls, ctors| {
	problem = "Wire.${ts_inline_union}: a string in place of inline content becomes its ${ts_inline_text} tag, so the union must be tagged and that tag must carry exactly { text : Str }"
	if !decls.any(|decl| decl_name(decl) == ts_inline_union) {
		return Ok("")
	}
	match ctors.find_first(|ctor| ctor.union == ts_inline_union and ctor.tag.json == ts_inline_text) {
		Ok(ctor) =>
			match ctor.tag.payload {
				Fields(record) | RecordRef(record) =>
					if record.fields == [{ name: "text", optional: False, ty: { leaf: Str, lists: 0 } }] Ok(ctor.name) else Err(problem)
				_ => Err(problem)
			}
		Err(NotFound) => Err(problem)
	}
}

## A single field may be passed alone when its JSON value is never an object,
## so the value cannot be mistaken for the fields object.
ts_positional : Ty, List(Decl) -> Bool
ts_positional = |ty, decls|
	if ty.lists > 0 {
		True
	} else {
		match ty.leaf {
			Named(name) =>
				decls.any(
					|decl| match decl {
						Union(union) => union.name == name and union.encoding == Enum
						Record(_) => False
					},
				)
			_ => True
		}
	}

## The constructor function. `inline_content` is as for `ts_ty`.
ts_constructor : TsCtor, List(Decl), Str -> List(Str)
ts_constructor = |ctor, decls, inline_content| {
	json = quote(ctor.tag.json)
	doc = "/** The `${ctor.tag.json}` variant of {@link ${ctor.union}}. */"
	payload = match ctor.tag.payload {
		Fields(record) => { fields: record.fields, named: "" }
		RecordRef(record) => { fields: record.fields, named: record.name }
		_ => { fields: [], named: "" }
	}
	if payload.fields.is_empty() {
		[doc, "export function ${ctor.name}(): ${ctor.union} {", "  return { type: ${json} };", "}", ""]
	} else {
		expands = if inline_content == "" [] else payload.fields.keep_if(|field| is_inline_list(field.ty))
		arg_type = if payload.named != "" and expands.is_empty() payload.named else ts_object(payload.fields.map(|field| ts_field(field, inline_content)))
		head = match payload.fields {
			[only] if !only.optional and ts_positional(only.ty, decls) =>
				[
					doc,
					"export function ${ctor.name}(args: ${arg_type} | ${ts_ty(only.ty, inline_content)}): ${ctor.union} {",
					"  const a = (__isNamed(args) ? args : { ${only.name}: args }) as ${arg_type};",
				]
			_ => [doc, "export function ${ctor.name}(a: ${arg_type}): ${ctor.union} {"]
		}
		expansions = expands.map(
			|field|
				if field.optional {
					", ${field.name}: a.${field.name} === undefined ? undefined : toInlines(a.${field.name})"
				} else {
					", ${field.name}: toInlines(a.${field.name})"
				},
		)
		head.concat(["  return { ...a, type: ${json}${Str.join_with(expansions, "")} };", "}", ""])
	}
}

## The encoder of a value of type `ty`: `(value, pointer) => JSON text`.
ts_encoder : Ty -> Str
ts_encoder = |ty| {
	var $expr = match ty.leaf {
		Str | Bool | Dec => "__any"
		Int(kind) => "__${snake_case(int_name(kind))}"
		Named(name) => "__enc_${name}"
	}
	var $depth = ty.lists
	while $depth > 0 {
		$expr = "(v: unknown, p: string) => __list(v, p, ${$expr})"
		$depth = $depth - 1
	}
	$expr
}

## `<head> { "<key>": <encoder>, ... };`, one entry per line.
ts_table : Str, List(Str) -> List(Str)
ts_table = |head, entries|
	if entries.is_empty() {
		["${head} = {};"]
	} else {
		["${head} = {"].concat(entries.map(|entry| "  ${entry},")).append("};")
	}

ts_field_entries : List(Field) -> List(Str)
ts_field_entries = |fields| fields.map(|field| "${quote(field.name)}: ${ts_encoder(field.ty)}")

ts_inline_table : List(Field) -> Str
ts_inline_table = |fields| if fields.is_empty() "{}" else "{ ${Str.join_with(ts_field_entries(fields), ", ")} }"

ts_encoder_function : Str, Str -> List(Str)
ts_encoder_function = |name, body| ["function __enc_${name}(v: unknown, p: string): string {", "  return ${body};", "}", ""]

ts_decl_encoder : Decl -> List(Str)
ts_decl_encoder = |decl| match decl {
	Record(record) =>
		ts_encoder_function(record.name, "__record(v, p, __fields_${record.name})")
			.concat(ts_table("const __fields_${record.name}: __Fields", ts_field_entries(record.fields)))
			.append("")
	Union(union) =>
		match union.encoding {
			Enum => ts_encoder_function(union.name, "__any(v, p)")
			Tagged => {
				entries = union.tags.map(
					|tag| match tag.payload {
						Fields(record) | RecordRef(record) => "${quote(tag.json)}: ${ts_inline_table(record.fields)}"
						_ => "${quote(tag.json)}: {}"
					},
				)
				ts_encoder_function(union.name, "__tagged(v, p, __tags_${union.name})")
					.concat(ts_table("const __tags_${union.name}: __Tags", entries))
					.append("")
			}
			# A keyed union's objects are records whose keys are its tags.
			Keyed => {
				entries = union.tags.keep_oks(
					|tag| match tag.payload {
						Value(ty) => Ok("${quote(tag.json)}: ${ts_encoder(ty)}")
						_ => Err(NoValue)
					},
				)
				ts_encoder_function(union.name, "__record(v, p, __fields_${union.name})")
					.concat(ts_table("const __fields_${union.name}: __Fields", entries))
					.append("")
			}
		}
}

## The integer encoder of each kind, with its bounds from `int_range`.
ts_int_encoders : List(Str)
ts_int_encoders = [I16, I32, I64, I8, U16, U32, U64, U8].join_map(
	|kind| {
		range = int_range(kind)
		wide = if is_wide_int(kind) "true" else "false"
		[
			"function __${snake_case(int_name(kind))}(v: unknown, p: string): string {",
			"  return __int(v, p, ${quote(int_name(kind))}, ${range.min}n, ${range.max}n, ${wide});",
			"}",
			"",
		]
	},
)

## The encoder's fixed runtime, which the per-type encoders call.
ts_encoder_runtime : List(Str)
ts_encoder_runtime = [
	"type __Enc = (v: unknown, p: string) => string;",
	"type __Fields = { readonly [key: string]: __Enc };",
	"type __Tags = { readonly [tag: string]: __Fields };",
	"",
	"function __at(p: string): string {",
	"  return \"roc-pdf: \" + (p === \"\" ? \"the request\" : p);",
	"}",
	"",
	"function __child(p: string, key: string | number): string {",
	"  return p + \"/\" + String(key).split(\"~\").join(\"~0\").split(\"/\").join(\"~1\");",
	"}",
	"",
	"function __has(table: object, key: string): boolean {",
	"  return Object.prototype.hasOwnProperty.call(table, key);",
	"}",
	"",
	"/** An object that is not an array: the fields form of a constructor's argument. */",
	"function __isNamed(v: unknown): boolean {",
	"  return typeof v === \"object\" && v !== null && !Array.isArray(v);",
	"}",
	"",
	"/** Any JSON value, with no wire type to check it against. */",
	"function __any(v: unknown, p: string): string {",
	"  if (Array.isArray(v)) return __list(v, p, __any);",
	"  if (__isNamed(v)) return __record(v, p, {});",
	"  switch (typeof v) {",
	"    case \"string\":",
	"      return JSON.stringify(v);",
	"    case \"boolean\":",
	"      return v ? \"true\" : \"false\";",
	"    case \"number\":",
	"      if (!Number.isFinite(v)) throw new RangeError(__at(p) + \": \" + String(v) + \" is not a JSON number\");",
	"      return JSON.stringify(v);",
	"    case \"bigint\":",
	"      return v.toString();",
	"    default:",
	"      throw new TypeError(__at(p) + \": \" + (v === null ? \"null\" : \"a value of type \" + typeof v) + \" cannot be written to the request\");",
	"  }",
	"}",
	"",
	"/** An object: each key's value by its encoder in `fields`, or as any JSON value. A key whose value is `undefined` is absent. */",
	"function __record(v: unknown, p: string, fields: __Fields): string {",
	"  if (!__isNamed(v)) return __any(v, p);",
	"  const proto: unknown = Object.getPrototypeOf(v);",
	"  if (proto !== Object.prototype && proto !== null) throw new TypeError(__at(p) + \": expected a plain object\");",
	"  const members = v as { readonly [key: string]: unknown };",
	"  const parts: string[] = [];",
	"  for (const key of Object.keys(members)) {",
	"    const value = members[key];",
	"    if (value === undefined) continue;",
	"    const encode: __Enc = __has(fields, key) ? fields[key]! : __any;",
	"    parts.push(JSON.stringify(key) + \":\" + encode(value, __child(p, key)));",
	"  }",
	"  return \"{\" + parts.join(\",\") + \"}\";",
	"}",
	"",
	"function __list(v: unknown, p: string, item: __Enc): string {",
	"  if (!Array.isArray(v)) return __any(v, p);",
	"  const parts: string[] = [];",
	"  for (let index = 0; index < v.length; index++) parts.push(item(v[index], __child(p, index)));",
	"  return \"[\" + parts.join(\",\") + \"]\";",
	"}",
	"",
	"/** A tagged union: the fields of the variant `type` names. */",
	"function __tagged(v: unknown, p: string, tags: __Tags): string {",
	"  if (__isNamed(v)) {",
	"    const tag = (v as { readonly type?: unknown }).type;",
	"    if (typeof tag === \"string\" && __has(tags, tag)) return __record(v, p, tags[tag]!);",
	"  }",
	"  return __any(v, p);",
	"}",
	"",
	"/** An integer of the kind `kind`: a safe integer number, or a bigint where `wide`, within `min` to `max`. */",
	"function __int(v: unknown, p: string, kind: string, min: bigint, max: bigint, wide: boolean): string {",
	"  let n: bigint;",
	"  if (typeof v === \"number\") {",
	"    if (!Number.isInteger(v)) throw new RangeError(__at(p) + \": \" + String(v) + \" is not an integer\");",
	"    if (!Number.isSafeInteger(v)) throw new RangeError(__at(p) + \": \" + String(v) + \" is not a safe integer\" + (wide ? \"; pass a bigint\" : \"\"));",
	"    n = BigInt(v);",
	"  } else if (typeof v === \"bigint\") {",
	"    if (!wide) throw new TypeError(__at(p) + \": a \" + kind + \" is a number, not a bigint\");",
	"    n = v;",
	"  } else {",
	"    return __any(v, p);",
	"  }",
	"  if (n < min || n > max) throw new RangeError(__at(p) + \": \" + n.toString() + \" is outside the range of \" + kind + \", \" + min.toString() + \" to \" + max.toString());",
	"  return n.toString();",
	"}",
	"",
]

emit_types_ts : Model -> Try(Str, Str)
emit_types_ts = |model| {
	decls = model.decls
	if !decls.any(|decl| decl_name(decl) == "Request") {
		return Err("the type table has no Wire.Request, which encodeRequest writes")
	}
	ctors = ts_constructors(decls)?
	text_ctor = ts_inline_text_ctor(decls, ctors)?
	inline_content = if text_ctor == "" "" else "InlineContent"

	var $types = []
	for decl in decls {
		lines = ts_decl_type(decl)?
		$types = $types.concat(lines).append("")
	}
	inline_lines =
		if text_ctor == "" {
			[]
		} else {
			[
				"/** Inline content in a constructor argument: a string, alone or in the list, is one `${ts_inline_text}` inline. */",
				"export type InlineContent = string | readonly (${ts_inline_union} | string)[];",
				"",
				"/** Inline content as a list of inlines, each string a `${ts_inline_text}` inline. */",
				"export function toInlines(content: InlineContent): readonly ${ts_inline_union}[] {",
				"  if (typeof content === \"string\") return [${text_ctor}(content)];",
				"  return content.map((item) => (typeof item === \"string\" ? ${text_ctor}(item) : item));",
				"}",
				"",
			]
		}
	var $constructors = []
	for ctor in ctors {
		$constructors = $constructors.concat(ts_constructor(ctor, decls, inline_content))
	}
	var $encoders = []
	for decl in decls {
		$encoders = $encoders.concat(ts_decl_encoder(decl))
	}
	lines = [generated_header("//"), "// Wire types", ""]
		.concat($types)
		.concat(["// Constructors", ""])
		.concat(inline_lines)
		.concat($constructors)
		.concat(["// Encoder", ""])
		.concat(ts_encoder_runtime)
		.concat(ts_int_encoders)
		.concat($encoders)
		.concat(
			[
				"/**",
				" * The request as JSON text. Throws a `RangeError` for a number JSON or the",
				" * field's integer kind cannot hold exactly, and a `TypeError` for a value",
				" * that is not JSON data.",
				" */",
				"export function encodeRequest(request: Request): string {",
				"  return __enc_Request(request, \"\");",
				"}",
				"",
			],
		)
	Ok(Str.join_with(lines, "\n"))
}

# ---------------------------------------------------------------------------
# Emitter: python/src/roc_pdf/_generated.py
# ---------------------------------------------------------------------------
#
# Python types and their JSON encoding, over the runtime helpers in
# python/src/roc_pdf/_wire.py. Per declaration:
#
# - Record `R`: a frozen, keyword-only dataclass `R`.
# - `Enum` union `U`: `U = Literal[...]` of the JSON names.
# - `Tagged` union `U`: per tag `T` a frozen, keyword-only dataclass `TU`
#   whose class variable `type` is the JSON name. A `Fields` payload's
#   fields are its fields, a `RecordRef` payload's record is its base class,
#   and a `NoPayload` tag has no fields. `U` is the union of those classes.
# - `Keyed` union `U`: per tag `T` with a `Value` payload a frozen dataclass
#   `TU` with the one field `value` (positional) and the class variable
#   `key`; `U` is the union of those classes and a `Literal` of the JSON
#   names of the payload-free tags.
#
# Every type has an encoder `_enc_<Name>(value, path)` that checks the value
# (its class, integer ranges, a bool where an int belongs) and returns its
# wire JSON; each class exposes its own as `to_json()`. An optional field
# defaults to `None`, which no wire value is, and is omitted from the JSON.
# Every tag of a `Tagged` union gets a constructor function, named as the
# npm package names it but in snake_case (`py_constructor_names`). Where a
# list of `py_inline_union` is expected, a string is also accepted, alone or
# as an item of the list, as one `py_inline_text_tag` inline.

## Where a list of this union is expected, the Python API also takes a
## string, alone or as an item: the inline of tag `py_inline_text_tag`,
## whose record has one `Str` field.
py_inline_union : Str
py_inline_union = "Inline"

py_inline_text_tag : Str
py_inline_text_tag = "Text"

## Records that also get a `TypedDict` of their fields, `<Name>Args`, for
## keyword arguments (the options of `render`).
py_kwargs_records : List(Str)
py_kwargs_records = ["Options"]

py_keywords : List(Str)
py_keywords = [
	"False",
	"None",
	"True",
	"and",
	"as",
	"assert",
	"async",
	"await",
	"break",
	"class",
	"continue",
	"def",
	"del",
	"elif",
	"else",
	"except",
	"finally",
	"for",
	"from",
	"global",
	"if",
	"import",
	"in",
	"is",
	"lambda",
	"nonlocal",
	"not",
	"or",
	"pass",
	"raise",
	"return",
	"try",
	"while",
	"with",
	"yield",
]

## Module-level names the generated code itself uses, which no generated
## class, alias or function may take.
py_reserved : List(Str)
py_reserved = [
	"Callable",
	"ClassVar",
	"Literal",
	"Mapping",
	"Required",
	"Sequence",
	"TypeAlias",
	"TypedDict",
	"annotations",
	"bool",
	"dataclass",
	"decimal",
	"dict",
	"frozenset",
	"int",
	"isinstance",
	"list",
	"object",
	"str",
	"type",
]

## The class of tag `tag` of a `Tagged` or `Keyed` union.
py_variant : UnionShape, Tag -> Str
py_variant = |union, tag| "${tag.name}${union.name}"

## Whether a tag of `union` has a class: every tag of a `Tagged` union, and
## the tags of a `Keyed` union that carry a value.
py_has_class : UnionShape, Tag -> Bool
py_has_class = |union, tag| match union.encoding {
	Tagged => True
	Keyed => tag.payload != NoPayload
	Enum => False
}

## The record fields of a `Tagged` union's tag.
py_tag_fields : Tag -> List(Field)
py_tag_fields = |tag| match tag.payload {
	Fields(record) | RecordRef(record) => record.fields
	_ => []
}

py_int_name : IntKind -> Str
py_int_name = |kind| snake_case(int_name(kind))

py_leaf_type : Leaf -> Str
py_leaf_type = |leaf| match leaf {
	Str => "str"
	Bool => "bool"
	Dec => "int | decimal.Decimal"
	Int(_) => "int"
	Named(name) => name
}

py_leaf_encoder : Leaf -> Str
py_leaf_encoder = |leaf| match leaf {
	Str => "_w.str_"
	Bool => "_w.bool_"
	Dec => "_w.dec"
	Int(kind) => "_enc_${py_int_name(kind)}"
	Named(name) => "_enc_${name}"
}

## The innermost Python type of `ty`, its encoder, and the list levels
## around it. With the inline shorthand (`inline`), `List(Inline)` is the
## innermost type `InlineContent`.
py_base : Ty, Bool -> { encoder : Str, lists : U64, text : Str }
py_base = |ty, inline|
	if inline and ty.lists > 0 and ty.leaf == Named(py_inline_union) {
		{ encoder: "_enc_InlineContent", lists: ty.lists - 1, text: "InlineContent" }
	} else {
		{ encoder: py_leaf_encoder(ty.leaf), lists: ty.lists, text: py_leaf_type(ty.leaf) }
	}

## The annotation of a value of type `ty`.
py_type : Ty, Bool -> Str
py_type = |ty, inline| {
	base = py_base(ty, inline)
	var $text = base.text
	var $depth = base.lists
	while $depth > 0 {
		$text = "Sequence[${$text}]"
		$depth = $depth - 1
	}
	$text
}

## An encoder of type `Callable[[object, str], JsonValue]` for `ty`.
py_encoder : Ty, Bool -> Str
py_encoder = |ty, inline| {
	base = py_base(ty, inline)
	var $expr = base.encoder
	var $depth = base.lists
	while $depth > 0 {
		$expr = "_w.list_of(${$expr})"
		$depth = $depth - 1
	}
	$expr
}

## A call encoding the Python expression `value`, at the error path `path`
## (a Python `str` expression), as `ty`.
py_encode_call : Ty, Bool, Str, Str -> Str
py_encode_call = |ty, inline, value, path| {
	base = py_base(ty, inline)
	if base.lists == 0 {
		"${base.encoder}(${value}, ${path})"
	} else {
		"_w.list_(${value}, ${path}, ${py_encoder({ ..ty, lists: ty.lists - 1 }, inline)})"
	}
}

py_param : Field, Bool -> Str
py_param = |field, inline|
	if field.optional {
		"${field.name}: ${py_type(field.ty, inline)} | None = None"
	} else {
		"${field.name}: ${py_type(field.ty, inline)}"
	}

## A dataclass. `base` is "" or the base class; `class_vars` are lines.
PyClass : { base : Str, class_vars : List(Str), doc : Str, fields : List(Field), keyword_only : Bool, name : Str }

py_class : PyClass, Bool -> List(Str)
py_class = |shape, inline| {
	decorator = if shape.keyword_only "@dataclass(frozen=True, kw_only=True, slots=True)" else "@dataclass(frozen=True, slots=True)"
	header = if shape.base == "" "class ${shape.name}:" else "class ${shape.name}(${shape.base}):"
	members = shape.class_vars.concat(shape.fields.map(|field| "    ${py_param(field, inline)}"))
	member_lines = if members.is_empty() [] else [""].concat(members)
	[decorator, header, "    \"\"\"${shape.doc}\"\"\""]
		.concat(member_lines)
		.concat(
			[
				"",
				"    def to_json(self) -> JsonValue:",
				"        \"\"\"This value as wire JSON, checked.\"\"\"",
				"        return _enc_${shape.name}(self, \"\")",
				"",
				"",
			],
		)
}

py_type_var : Str, Tag -> Str
py_type_var = |name, tag| "    ${name}: ClassVar[Literal[${quote(tag.json)}]] = ${quote(tag.json)}"

py_variant_classes : UnionShape, Bool -> List(Str)
py_variant_classes = |union, inline| union.tags.join_map(
	|tag| {
		name = py_variant(union, tag)
		owner = "`Wire.${union.name}.${tag.name}`"
		written = "`{\"type\": ${quote(tag.json)}, ...}`"
		match union.encoding {
			Tagged =>
				match tag.payload {
					Fields(record) => py_class({ base: "", class_vars: [py_type_var("type", tag)], doc: "${owner}, written ${written}.", fields: record.fields, keyword_only: True, name }, inline)
					RecordRef(record) => py_class({ base: record.name, class_vars: [py_type_var("type", tag)], doc: "${owner}: a `${record.name}` written ${written}.", fields: [], keyword_only: True, name }, inline)
					_ => py_class({ base: "", class_vars: [py_type_var("type", tag)], doc: "${owner}, written `{\"type\": ${quote(tag.json)}}`.", fields: [], keyword_only: True, name }, inline)
				}
			Keyed =>
				match tag.payload {
					Value(ty) => py_class({ base: "", class_vars: [py_type_var("key", tag)], doc: "${owner}, written `{${quote(tag.json)}: value}`.", fields: [{ name: "value", optional: False, ty }], keyword_only: False, name }, inline)
					_ => []
				}
			Enum => []
		}
	},
)

py_literal : List(Tag) -> Str
py_literal = |tags| "Literal[${Str.join_with(tags.map(|tag| quote(tag.json)), ", ")}]"

py_alias : UnionShape -> List(Str)
py_alias = |union| {
	members = match union.encoding {
		Enum => [py_literal(union.tags)]
		Tagged => union.tags.map(|tag| py_variant(union, tag))
		Keyed => {
			bare = union.tags.keep_if(|tag| tag.payload == NoPayload)
			classes = union.tags.keep_if(|tag| tag.payload != NoPayload).map(|tag| py_variant(union, tag))
			if bare.is_empty() classes else [py_literal(bare)].concat(classes)
		}
	}
	match members {
		[one] => ["${union.name}: TypeAlias = ${one}", ""]
		_ =>
			["${union.name}: TypeAlias = ("]
				.concat(members.map_with_index(|member, index| if index == 0 "    ${member}" else "    | ${member}"))
				.concat([")", ""])
	}
}

py_encoder_def : Str, Str -> Str
py_encoder_def = |name, result| "def _enc_${name}(value: object, path: str) -> ${result}:"

## The encoder of class `name` as a JSON object: the members `first` (Python
## text, the `type` of a tagged variant) and then `fields`.
py_object_encoder : Str, Str, List(Field), Bool -> List(Str)
py_object_encoder = |name, first, fields, inline|
	if fields.is_empty() {
		[py_encoder_def(name, "dict[str, JsonValue]"), "    _w.instance(value, ${name}, path)", "    return {${first}}", "", ""]
	} else {
		statements = fields.join_map(
			|field| {
				call = py_encode_call(field.ty, inline, "v.${field.name}", "f\"{path}.${field.name}\"")
				if field.optional {
					["    if v.${field.name} is not None:", "        out[${quote(field.name)}] = ${call}"]
				} else {
					["    out[${quote(field.name)}] = ${call}"]
				}
			},
		)
		[py_encoder_def(name, "dict[str, JsonValue]"), "    v = _w.instance(value, ${name}, path)", "    out: dict[str, JsonValue] = {${first}}"]
			.concat(statements)
			.concat(["    return out", "", ""])
	}

py_variant_encoder : UnionShape, Tag, Bool -> List(Str)
py_variant_encoder = |union, tag, inline| {
	name = py_variant(union, tag)
	type_member = "${quote("type")}: ${quote(tag.json)}"
	match tag.payload {
		Fields(record) => py_object_encoder(name, type_member, record.fields, inline)
		RecordRef(record) => [
			py_encoder_def(name, "dict[str, JsonValue]"),
			"    out: dict[str, JsonValue] = {${type_member}}",
			"    out.update(_enc_${record.name}(_w.instance(value, ${name}, path), path))",
			"    return out",
			"",
			"",
		]
		NoPayload => py_object_encoder(name, type_member, [], inline)
		Value(ty) => [
			py_encoder_def(name, "dict[str, JsonValue]"),
			"    v = _w.instance(value, ${name}, path)",
			"    return {${quote(tag.json)}: ${py_encode_call(ty, inline, "v.value", "f\"{path}.value\"")}}",
			"",
			"",
		]
	}
}

py_decl_encoders : Decl, Bool -> List(Str)
py_decl_encoders = |decl, inline| match decl {
	Record(record) => py_object_encoder(record.name, "", record.fields, inline)
	Union(union) => {
		names = union.tags.keep_if(|tag| union.encoding != Tagged and tag.payload == NoPayload)
		names_lines = if names.is_empty() [] else ["_${union.name}_names: frozenset[str] = frozenset({${Str.join_with(names.map(|tag| quote(tag.json)), ", ")}})", "", ""]
		literal_call = "_w.literal(value, path, _${union.name}_names, ${quote(union.name)})"
		match union.encoding {
			Enum => names_lines.concat([py_encoder_def(union.name, "str"), "    return ${literal_call}", "", ""])
			_ => {
				classes = union.tags.keep_if(|tag| py_has_class(union, tag))
				table = ["_${union.name}_variants: Mapping[type[object], Callable[[object, str], JsonValue]] = {"]
					.concat(classes.map(|tag| "    ${py_variant(union, tag)}: _enc_${py_variant(union, tag)},"))
					.concat(["}", "", ""])
				bare_check = if names.is_empty() [] else ["    if isinstance(value, str):", "        return ${literal_call}"]
				dispatch = [py_encoder_def(union.name, "JsonValue")]
					.concat(bare_check)
					.concat(["    return _w.variant(value, path, _${union.name}_variants, ${quote(union.name)})", "", ""])
				classes.join_map(|tag| py_variant_encoder(union, tag, inline)).concat(names_lines).concat(table).concat(dispatch)
			}
		}
	}
}

py_constructor : PyCtor, Bool -> List(Str)
py_constructor = |ctor, inline| {
	tag = ctor.tag
	union = ctor.union
	function = ctor.name
	name = py_variant(union, tag)
	fields = py_tag_fields(tag)
	written = if fields.is_empty() "`{\"type\": ${quote(tag.json)}}`" else "`{\"type\": ${quote(tag.json)}, ...}`"
	signature = match fields {
		[] => ["def ${function}() -> ${name}:"]
		[field] => ["def ${function}(${py_param(field, inline)}) -> ${name}:"]
		_ =>
			["def ${function}(", "    *,"]
				.concat(fields.map(|field| "    ${py_param(field, inline)},"))
				.concat([") -> ${name}:"])
	}
	signature.concat(
		[
			"    \"\"\"`${name}`, one `${union.name}`: ${written}.\"\"\"",
			"    return ${name}(${Str.join_with(fields.map(|field| "${field.name}=${field.name}"), ", ")})",
			"",
			"",
		],
	)
}

py_kwargs_class : RecordShape, Bool -> List(Str)
py_kwargs_class = |record, inline| {
	fields = record.fields.map(
		|field| {
			text = py_type(field.ty, inline)
			if field.optional "    ${field.name}: ${text}" else "    ${field.name}: Required[${text}]"
		},
	)
	["class ${record.name}Args(TypedDict, total=False):", "    \"\"\"The fields of `${record.name}`, as keyword arguments.\"\"\""]
		.concat(if fields.is_empty() [] else [""].concat(fields))
		.concat(["", ""])
}

## The string shorthand for inline content: the class and the field of the
## `py_inline_text_tag` inline, or none when the model has no
## `py_inline_union`.
PyShorthand : [NoShorthand, Shorthand({ class_name : Str, field : Str })]

py_shorthand : Model -> Try(PyShorthand, Str)
py_shorthand = |model| {
	problem = "Wire.${py_inline_union}: the string shorthand for inline content needs a tagged union with a tag ${py_inline_text_tag} carrying a record of one Str field"
	for decl in model.decls {
		match decl {
			Union(union) =>
				if union.name == py_inline_union {
					if union.encoding != Tagged {
						return Err(problem)
					}
					match union.tags.find_first(|tag| tag.name == py_inline_text_tag) {
						Ok(tag) =>
							match py_tag_fields(tag) {
								[field] if field.ty == { leaf: Str, lists: 0 } and !field.optional => return Ok(Shorthand({ class_name: py_variant(union, tag), field: field.name }))
								_ => return Err(problem)
							}
						Err(NotFound) => return Err(problem)
					}
				}
			Record(_) => {}
		}
	}
	Ok(NoShorthand)
}

PyName : { name : Str, owner : Str }

## Every module-level class and alias name, with the wire type it comes from.
py_type_names : Model, Bool -> List(PyName)
py_type_names = |model, inline| {
	var $names = [{ name: "JsonValue", owner: "the JSON value type" }]
	if inline {
		$names = $names.append({ name: "InlineContent", owner: "the inline content shorthand" })
	}
	for decl in model.decls {
		match decl {
			Record(record) => {
				$names = $names.append({ name: record.name, owner: "Wire.${record.name}" })
				if py_kwargs_records.contains(record.name) {
					$names = $names.append({ name: "${record.name}Args", owner: "the keyword arguments of Wire.${record.name}" })
				}
			}
			Union(union) => {
				$names = $names.append({ name: union.name, owner: "Wire.${union.name}" })
				for tag in union.tags {
					if py_has_class(union, tag) {
						$names = $names.append({ name: py_variant(union, tag), owner: "Wire.${union.name}.${tag.name}" })
					}
				}
			}
		}
	}
	$names
}

## One constructor function: `name` builds `tag` of `union`.
PyCtor : { name : Str, tag : Tag, union : UnionShape }

## A constructor per tag of every `Tagged` union, in model order, named as
## the npm package names it (`ts_constructors`), in snake_case: the tag's
## JSON name, unless a tag of another tagged union has the same name and
## this union is not one of `ts_primary_unions`; then the snake_case union
## name and tag name (`DrawingCommand.Text` is `drawing_command_text`).
## `py_check_names` rejects a name two constructors share.
py_constructors : Model -> List(PyCtor)
py_constructors = |model| {
	unions = model.decls.join_map(
		|decl| match decl {
			Union(union) => if union.encoding == Tagged [union] else []
			Record(_) => []
		},
	)
	unions.join_map(
		|union| union.tags.map(
			|tag| {
				shared = unions.any(|other| other.name != union.name and other.tags.any(|other_tag| other_tag.json == tag.json))
				name = if shared and !ts_primary_unions.contains(union.name) snake_case("${union.name}${tag.name}") else tag.json
				{ name, tag, union }
			},
		),
	)
}

py_constructor_names : List(PyCtor) -> List(PyName)
py_constructor_names = |ctors| ctors.map(|ctor| { name: ctor.name, owner: "Wire.${ctor.union.name}.${ctor.tag.name}" })

## No two names are equal, and none is a Python keyword or a name the module
## uses itself.
py_check_names : List(PyName) -> Try({}, Str)
py_check_names = |names| {
	var $seen = []
	for entry in names {
		if py_keywords.contains(entry.name) or py_reserved.contains(entry.name) {
			return Err("${entry.owner}: its Python name ${entry.name} is a Python keyword or a name the generated module uses")
		}
		match $seen.find_first(|other| other.name == entry.name) {
			Ok(other) => return Err("${entry.owner}: its Python name ${entry.name} is also the Python name of ${other.owner}")
			Err(NotFound) => {}
		}
		$seen = $seen.append(entry)
	}
	Ok({})
}

## A field becomes a dataclass field and a keyword argument, so it cannot be
## a Python keyword or the method `to_json`.
py_check_fields : Str, List(Field) -> Try({}, Str)
py_check_fields = |owner, fields| {
	for field in fields {
		if py_keywords.contains(field.name) or field.name == "to_json" {
			return Err("${owner}.${field.name}: a Python field cannot be named ${field.name}")
		}
	}
	Ok({})
}

## Every type in the model.
py_all_tys : Model -> List(Ty)
py_all_tys = |model| model.decls.join_map(
	|decl| match decl {
		Record(record) => record.fields.map(|field| field.ty)
		Union(union) =>
			union.tags.join_map(
				|tag| match tag.payload {
					Fields(record) | RecordRef(record) => record.fields.map(|field| field.ty)
					Value(ty) => [ty]
					NoPayload => []
				},
			)
	},
)

py_import_line : Str, List(Str) -> List(Str)
py_import_line = |source, names| if names.is_empty() [] else ["from ${source} import ${Str.join_with(names, ", ")}"]

py_int_encoder : IntKind -> List(Str)
py_int_encoder = |kind| {
	range = int_range(kind)
	[py_encoder_def(py_int_name(kind), "int"), "    return _w.int_(value, path, ${range.min}, ${range.max})", "", ""]
}

## Aliases are separated by one blank line; the block ends with two.
py_blank_after : List(Str) -> List(Str)
py_blank_after = |lines| if lines.is_empty() [] else lines.append("")

## `lines` without its trailing empty lines.
py_trim_end : List(Str) -> List(Str)
py_trim_end = |lines| {
	var $count = lines.len()
	while $count > 0 and (lines.get($count - 1) ?? "x") == "" {
		$count = $count - 1
	}
	lines.take_first($count)
}

emit_python : Model -> Try(Str, Str)
emit_python = |model| {
	shorthand = py_shorthand(model)?
	inline = shorthand != NoShorthand
	type_names = py_type_names(model, inline)
	ctors = py_constructors(model)
	constructor_names = py_constructor_names(ctors)
	py_check_names(type_names.concat(constructor_names))?
	for decl in model.decls {
		match decl {
			Record(record) => py_check_fields("Wire.${record.name}", record.fields)?
			Union(union) =>
				for tag in union.tags {
					py_check_fields("Wire.${union.name}.${tag.name}", py_tag_fields(tag))?
				}
		}
	}

	records = model.decls.join_map(
		|decl| match decl {
			Record(record) => [record]
			Union(_) => []
		},
	)
	unions = model.decls.join_map(
		|decl| match decl {
			Union(union) => [union]
			Record(_) => []
		},
	)
	tys = py_all_tys(model)
	ints = [I8, I16, I32, I64, U8, U16, U32, U64].keep_if(|kind| tys.any(|ty| ty.leaf == Int(kind)))
	has_classes = !records.is_empty() or unions.any(|union| union.encoding != Enum)
	has_variants = unions.any(|union| union.encoding != Enum)
	kwargs = model.decls.join_map(
		|decl| match decl {
			Record(record) => if py_kwargs_records.contains(record.name) [record] else []
			Union(_) => []
		},
	)

	abc_names = (if has_variants ["Callable", "Mapping"] else []).concat(if inline or tys.any(|ty| ty.lists > 0) ["Sequence"] else [])
	typing_names = (if has_variants ["ClassVar"] else [])
		.concat(if unions.is_empty() [] else ["Literal"])
		.concat(if kwargs.any(|record| record.fields.any(|field| !field.optional)) ["Required"] else [])
		.concat(if unions.is_empty() and !inline [] else ["TypeAlias"])
		.concat(if kwargs.is_empty() [] else ["TypedDict"])
	import_lines = ["from __future__ import annotations", ""]
		.concat(if tys.any(|ty| ty.leaf == Dec) ["import decimal"] else [])
		.concat(py_import_line("collections.abc", abc_names))
		.concat(if has_classes ["from dataclasses import dataclass"] else [])
		.concat(py_import_line("typing", typing_names))
		.concat(["", "from . import _wire as _w", "from ._wire import JsonValue", "", ""])

	public = type_names.concat(constructor_names).map(|entry| entry.name).sort_with(compare_str)

	inline_lines = match shorthand {
		Shorthand(text) => {
			alias = ["InlineContent: TypeAlias = str | Sequence[${py_inline_union} | str]", ""]
			encoder = [
				py_encoder_def("InlineItem", "JsonValue"),
				"    if isinstance(value, str):",
				"        return _enc_${py_inline_union}(${text.class_name}(${text.field}=value), path)",
				"    return _enc_${py_inline_union}(value, path)",
				"",
				"",
				py_encoder_def("InlineContent", "JsonValue"),
				"    if isinstance(value, str):",
				"        return [_enc_InlineItem(value, f\"{path}[0]\")]",
				"    return _w.list_(value, path, _enc_InlineItem)",
				"",
				"",
			]
			{ alias, encoder }
		}
		NoShorthand => { alias: [], encoder: [] }
	}

	lines = [
		generated_header("#"),
		"\"\"\"The wire types of shim/platform/Wire.roc as Python types, and their JSON.",
		"",
		"A record or a variant of a tagged union is a frozen, keyword-only dataclass;",
		"an optional field defaults to None and is omitted from the JSON. A union of",
		"payload-free tags is a Literal of its JSON names. `to_json()` checks a value,",
		"including integer ranges, and returns its wire JSON.",
		"\"\"\"",
		"",
	]
		.concat(import_lines)
		.concat(["__all__ = ["])
		.concat(public.map(|name| "    ${quote(name)},"))
		.concat(["]", "", ""])
		.concat(records.join_map(|record| py_class({ base: "", class_vars: [], doc: "`Wire.${record.name}`.", fields: record.fields, keyword_only: True, name: record.name }, inline)))
		.concat(unions.join_map(|union| py_variant_classes(union, inline)))
		.concat(py_blank_after(unions.join_map(py_alias).concat(inline_lines.alias)))
		.concat(kwargs.join_map(|record| py_kwargs_class(record, inline)))
		.concat(ctors.join_map(|ctor| py_constructor(ctor, inline)))
		.concat(ints.join_map(py_int_encoder))
		.concat(model.decls.join_map(|decl| py_decl_encoders(decl, inline)))
		.concat(inline_lines.encoder)
	Ok("${Str.join_with(py_trim_end(lines), "\n")}\n")
}

# Python emitter tests, on the fixture helpers of the tests section below.

## `emit_python` over a fixture table.
py_emitted : List(TypeRepr) -> Try(Str, Str)
py_emitted = |reprs| emit_python(build_model(table(reprs))?)

expect py_type({ leaf: Named("Inline"), lists: 2 }, True) == "Sequence[InlineContent]"
expect py_type({ leaf: Named("Inline"), lists: 1 }, False) == "Sequence[Inline]"
expect py_type({ leaf: Dec, lists: 1 }, False) == "Sequence[int | decimal.Decimal]"
expect py_encode_call({ leaf: Int(U8), lists: 0 }, False, "v.level", "p") == "_enc_u8(v.level, p)"
expect py_encode_call({ leaf: Named("Row"), lists: 2 }, False, "v.rows", "p") == "_w.list_(v.rows, p, _w.list_of(_enc_Row))"
expect py_encode_call({ leaf: Named("Inline"), lists: 1 }, True, "v.inlines", "p") == "_enc_InlineContent(v.inlines, p)"
expect py_encode_call({ leaf: Named("Inline"), lists: 2 }, True, "v.x", "p") == "_w.list_(v.x, p, _enc_InlineContent)"

# A record: a frozen, keyword-only dataclass whose optional fields default
# to None, and an encoder that omits them.
expect {
	fields = [{ name: "align", optional: True, ty: scalar_ty(Named("Align")) }, { name: "width", optional: False, ty: scalar_ty(Int(U16)) }]
	py_class({ base: "", class_vars: [], doc: "`Wire.Column`.", fields, keyword_only: True, name: "Column" }, False).concat(py_object_encoder("Column", "", fields, False))
	== [
		"@dataclass(frozen=True, kw_only=True, slots=True)",
		"class Column:",
		"    \"\"\"`Wire.Column`.\"\"\"",
		"",
		"    align: Align | None = None",
		"    width: int",
		"",
		"    def to_json(self) -> JsonValue:",
		"        \"\"\"This value as wire JSON, checked.\"\"\"",
		"        return _enc_Column(self, \"\")",
		"",
		"",
		"def _enc_Column(value: object, path: str) -> dict[str, JsonValue]:",
		"    v = _w.instance(value, Column, path)",
		"    out: dict[str, JsonValue] = {}",
		"    if v.align is not None:",
		"        out[\"align\"] = _enc_Align(v.align, f\"{path}.align\")",
		"    out[\"width\"] = _enc_u16(v.width, f\"{path}.width\")",
		"    return out",
		"",
		"",
	]
}

# A tagged union: a class per tag (an anonymous record's fields, a nominal
# record as the base class, nothing), each with its `type`, dispatched by
# class.
expect {
	model = build_model(table([fx_union("Wire.Block", [fx_tag("Title", [1]), fx_tag("Table", [3]), fx_tag("PageBreak", [])]), fx_anon([fx_field("text", 2)]), RocStr, fx_record("Wire.Table", [fx_field("caption", 2)])]))
	match model {
		Ok({ decls: [Union(union), _] }) => {
			classes = py_variant_classes(union, False)
			encoders = py_decl_encoders(Union(union), False)
			classes.contains("class TableBlock(Table):")
			and classes.contains("class TitleBlock:")
			and classes.contains("class PageBreakBlock:")
			and classes.contains("    type: ClassVar[Literal[\"page_break\"]] = \"page_break\"")
			and classes.contains("    text: str")
			and encoders.contains("    out.update(_enc_Table(_w.instance(value, TableBlock, path), path))")
			and encoders.contains("    out: dict[str, JsonValue] = {\"type\": \"title\"}")
			and encoders.contains("    return {\"type\": \"page_break\"}")
			and encoders.contains("    TitleBlock: _enc_TitleBlock,")
			and encoders.contains("    return _w.variant(value, path, _Block_variants, \"Block\")")
			and py_alias(union) == ["Block: TypeAlias = (", "    PageBreakBlock", "    | TableBlock", "    | TitleBlock", ")", ""]
		}
		_ => False
	}
}

# A keyed union: a positional `value` class per tag with a payload, the
# payload-free tags as a Literal.
expect {
	match build_model(table([fx_union("Wire.Width", [fx_tag("Share", [1]), fx_tag("Content", [])]), RocU16])) {
		Ok({ decls: [Union(union)] }) => {
			encoders = py_decl_encoders(Union(union), False)
			py_alias(union) == ["Width: TypeAlias = (", "    Literal[\"content\"]", "    | ShareWidth", ")", ""]
			and py_variant_classes(union, False).contains("@dataclass(frozen=True, slots=True)")
			and py_variant_classes(union, False).contains("    key: ClassVar[Literal[\"share\"]] = \"share\"")
			and encoders.contains("    return {\"share\": _enc_u16(v.value, f\"{path}.value\")}")
			and encoders.contains("_Width_names: frozenset[str] = frozenset({\"content\"})")
			and encoders.contains("    if isinstance(value, str):")
		}
		_ => False
	}
}

expect {
	match build_model(table([fx_union("Wire.Align", [fx_tag("Start", []), fx_tag("End", [])])])) {
		Ok({ decls: [Union(union)] }) =>
			py_alias(union) == ["Align: TypeAlias = Literal[\"end\", \"start\"]", ""]
			and py_decl_encoders(Union(union), False).contains("    return _w.literal(value, path, _Align_names, \"Align\")")
		_ => False
	}
}

# Constructors: positional for one field, keyword-only for more, none for a
# payload-free tag; inline lists take a string.
expect {
	union = { encoding: Tagged, name: "Block", tags: [] }
	title = { json: "title", name: "Title", payload: Fields({ name: "Title", fields: [{ name: "text", optional: False, ty: scalar_ty(Str) }] }) }
	strong = { json: "strong", name: "Strong", payload: Fields({ name: "Strong", fields: [{ name: "inlines", optional: False, ty: { leaf: Named("Inline"), lists: 1 } }] }) }
	heading = { json: "heading", name: "Heading", payload: Fields({ name: "Heading", fields: [{ name: "level", optional: True, ty: scalar_ty(Int(U8)) }, { name: "text", optional: False, ty: scalar_ty(Str) }] }) }
	ctor = |tag| { name: tag.json, tag, union }
	py_constructor(ctor(title), False).take_first(1) == ["def title(text: str) -> TitleBlock:"]
	and py_constructor(ctor(strong), True).take_first(1) == ["def strong(inlines: InlineContent) -> StrongBlock:"]
	and py_constructor(ctor({ json: "page_break", name: "PageBreak", payload: NoPayload }), False).take_first(3) == ["def page_break() -> PageBreakBlock:", "    \"\"\"`PageBreakBlock`, one `Block`: `{\"type\": \"page_break\"}`.\"\"\"", "    return PageBreakBlock()"]
	and py_constructor(ctor(heading), False).take_first(5) == ["def heading(", "    *,", "    level: int | None = None,", "    text: str,", ") -> HeadingBlock:"]
	and py_constructor(ctor(heading), False).contains("    return HeadingBlock(level=level, text=text)")
}

# Constructor names follow the npm package's: a tag name two tagged unions
# share stays plain in a union of `ts_primary_unions` and is qualified by
# the union name in any other.
expect {
	rows = table([fx_union("Wire.Inline", [fx_tag("Text", [1])]), fx_record("Wire.InlineText", []), fx_union("Wire.DrawingCommand", [fx_tag("Text", [3]), fx_tag("Group", [4])]), fx_anon([]), fx_anon([])])
	match build_model(rows) {
		Ok(model) => py_constructors(model).map(|ctor| ctor.name) == ["group", "drawing_command_text", "text"]
		Err(_) => False
	}
}

# The whole file: header, conditional imports, __all__, and the string
# shorthand for inline content.
expect {
	inline = [fx_union("Wire.Inline", [fx_tag("Text", [1]), fx_tag("Strong", [3])]), fx_record("Wire.InlineText", [fx_field("text", 2)]), RocStr, fx_anon([fx_field("inlines", 4)]), RocList(0)]
	match py_emitted(inline) {
		Ok(text) =>
			text.starts_with("# GENERATED by glue/BindingsGlue.roc from shim/platform/Wire.roc.\n# Do not edit; run scripts/regenerate.py.\n\n\"\"\"")
			and text.contains("\nfrom __future__ import annotations\n\nfrom collections.abc import Callable, Mapping, Sequence\nfrom dataclasses import dataclass\nfrom typing import ClassVar, Literal, TypeAlias\n\nfrom . import _wire as _w\nfrom ._wire import JsonValue\n")
			and text.contains("__all__ = [\n    \"Inline\",\n    \"InlineContent\",\n    \"InlineText\",\n    \"JsonValue\",\n    \"StrongInline\",\n    \"TextInline\",\n    \"strong\",\n    \"text\",\n]\n")
			and text.contains("InlineContent: TypeAlias = str | Sequence[Inline | str]\n")
			and text.contains("        return _enc_Inline(TextInline(text=value), path)\n")
			and text.contains("        return [_enc_InlineItem(value, f\"{path}[0]\")]\n")
			and text.contains("def strong(inlines: InlineContent) -> StrongInline:\n")
			and !text.contains("import decimal")
			and text.ends_with("    return _w.list_(value, path, _enc_InlineItem)\n")
		Err(_) => False
	}
}

expect {
	match py_emitted([fx_record("Wire.R", [fx_field("d", 1), fx_field("n", 2)]), RocDec, RocI64]) {
		Ok(text) => text.contains("\nimport decimal\n") and text.contains("    d: int | decimal.Decimal\n") and text.contains("    return _w.int_(value, path, -9223372036854775808, 9223372036854775807)\n") and !text.contains("_enc_u8")
		Err(_) => False
	}
}

# Names Python cannot take fail, naming the wire type.
expect py_emitted([fx_record("Wire.R", [fx_field("from", 1)]), RocStr]) == Err("Wire.R.from: a Python field cannot be named from")
expect py_emitted([fx_record("Wire.R", [fx_field("to_json", 1)]), RocStr]) == Err("Wire.R.to_json: a Python field cannot be named to_json")
expect py_emitted([fx_record("Wire.Literal", [])]) == Err("Wire.Literal: its Python name Literal is a Python keyword or a name the generated module uses")
expect py_emitted([fx_record("Wire.JsonValue", [])]) == Err("Wire.JsonValue: its Python name JsonValue is also the Python name of the JSON value type")
expect py_emitted([fx_union("Wire.Width", [fx_tag("Share", [1])]), RocU16, fx_record("Wire.ShareWidth", [])]) == Err("Wire.Width.Share: its Python name ShareWidth is also the Python name of Wire.ShareWidth")
expect py_emitted([fx_union("Wire.Block", [fx_tag("Import", [1])]), fx_anon([])]) == Err("Wire.Block.Import: its Python name import is a Python keyword or a name the generated module uses")
expect {
	# Only tagged unions get constructors.
	match py_emitted([fx_union("Wire.Block", [fx_tag("Start", []), fx_tag("End", [])])]) {
		Ok(text) => !text.contains("\ndef start(")
		Err(_) => False
	}
}
expect py_emitted([fx_union("Wire.Inline", [fx_tag("Strong", [1])]), fx_anon([])]) == Err("Wire.Inline: the string shorthand for inline content needs a tagged union with a tag Text carrying a record of one Str field")

# ---------------------------------------------------------------------------
# Emitter: docs/reference.md
# ---------------------------------------------------------------------------
#
# A Markdown reference of every wire type, in model order, from the same
# declarations as the schema (`schema_decls`):
#
# - Record: a table of its fields (name, type, required) and an example.
# - `Enum` union: its JSON strings.
# - `Tagged` union: per tag a subsection with the TypeScript and Python
#   constructors, a table of the fields including `type`, and an example.
# - `Keyed` union: a table of its tags, each with its payload and an example.
#
# A type is `string`, `boolean`, `decimal number`, `integer <min> to <max>`
# (from `int_range`), a link to a named type's section, or `array of` one of
# those. An example is minimal JSON: the required fields only, each with a
# placeholder of its type (`"…"`, `0`, `false`, `[]`, or the example of the
# named type, which for a union is its first payload-free tag, else its
# first tag). Wire types recurse only through `List`, whose example is
# `[]`, so examples are finite.

## A GitHub heading anchor of a type name: the name in lower case.
md_anchor : Str -> Str
md_anchor = |name| {
	bytes = name.to_utf8()
	var $out = List.with_capacity(bytes.len())
	for byte in bytes {
		$out = $out.append(if is_upper(byte) byte + 32 else byte)
	}
	Str.from_utf8_lossy($out)
}

md_link : Str -> Str
md_link = |name| "[`${name}`](#${md_anchor(name)})"

md_leaf : Leaf -> Str
md_leaf = |leaf| match leaf {
	Str => "string"
	Bool => "boolean"
	Dec => "decimal number"
	Int(kind) => {
		range = int_range(kind)
		"integer ${range.min} to ${range.max}"
	}
	Named(name) => md_link(name)
}

md_ty : Ty -> Str
md_ty = |ty| {
	var $text = md_leaf(ty.leaf)
	var $depth = ty.lists
	while $depth > 0 {
		$text = "array of ${$text}"
		$depth = $depth - 1
	}
	$text
}

md_find : List(Decl), Str -> Try(Decl, Str)
md_find = |decls, name| match decls.find_first(|decl| decl_name(decl) == name) {
	Ok(decl) => Ok(decl)
	Err(NotFound) => Err("Wire.${name} is referenced but not declared")
}

## The minimal example of a value of type `ty`.
md_example_ty : List(Decl), Ty -> Try(Str, Str)
md_example_ty = |decls, ty| {
	if ty.lists > 0 {
		return Ok("[]")
	}
	match ty.leaf {
		Str => Ok("\"…\"")
		Bool => Ok("false")
		Dec => Ok("0")
		Int(_) => Ok("0")
		Named(name) => md_example_decl(decls, md_find(decls, name)?)
	}
}

## An object of `leading` members, then each required field's example.
md_example_object : List(Decl), List(Str), List(Field) -> Try(Str, Str)
md_example_object = |decls, leading, fields| {
	var $members = leading
	for field in fields {
		if !field.optional {
			value = md_example_ty(decls, field.ty)?
			$members = $members.append("${json_string(field.name)}: ${value}")
		}
	}
	if $members.is_empty() Ok("{}") else Ok("{ ${Str.join_with($members, ", ")} }")
}

md_tag_fields : Tag -> List(Field)
md_tag_fields = |tag| match tag.payload {
	Fields(record) | RecordRef(record) => record.fields
	_ => []
}

md_example_tag : List(Decl), UnionShape, Tag -> Try(Str, Str)
md_example_tag = |decls, union, tag| match union.encoding {
	Enum => Ok(json_string(tag.json))
	Tagged => md_example_object(decls, ["\"type\": ${json_string(tag.json)}"], md_tag_fields(tag))
	Keyed =>
		match tag.payload {
			Value(ty) => {
				value = md_example_ty(decls, ty)?
				Ok("{ ${json_string(tag.json)}: ${value} }")
			}
			_ => Ok(json_string(tag.json))
		}
}

md_example_decl : List(Decl), Decl -> Try(Str, Str)
md_example_decl = |decls, decl| match decl {
	Record(record) => md_example_object(decls, [], record.fields)
	Union(union) => {
		chosen = match union.tags.find_first(|tag| tag.payload == NoPayload) {
			Ok(tag) => Ok(tag)
			Err(NotFound) => union.tags.get(0)
		}
		match chosen {
			Ok(tag) => md_example_tag(decls, union, tag)
			Err(_) => Err("Wire.${union.name} has no tags")
		}
	}
}

md_field_table : List(Str), List(Field) -> List(Str)
md_field_table = |leading, fields| {
	rows = fields.map(
		|field| {
			required = if field.optional "no" else "yes"
			"| `${field.name}` | ${md_ty(field.ty)} | ${required} |"
		},
	)
	["| Field | Type | Required |", "| --- | --- | --- |"].concat(leading).concat(rows)
}

md_record : List(Decl), RecordShape -> Try(List(Str), Str)
md_record = |decls, record| {
	example = md_example_object(decls, [], record.fields)?
	body =
		if record.fields.is_empty() {
			["An object with no fields.", ""]
		} else {
			["An object.", ""].concat(md_field_table([], record.fields)).append("")
		}
	Ok(body.append("Example: `${example}`"))
}

md_quoted_json : Str -> Str
md_quoted_json = |json| "`${json_string(json)}`"

md_tagged : List(Decl), UnionShape, List(TsCtor), List(PyCtor) -> Try(List(Str), Str)
md_tagged = |decls, union, ts_ctors, py_ctors| {
	var $lines = ["An object whose `type` names the variant.", ""]
	for tag in union.tags {
		example = md_example_tag(decls, union, tag)?
		ts_name = match ts_ctors.find_first(|ctor| ctor.union == union.name and ctor.tag.name == tag.name) {
			Ok(ctor) => ctor.name
			Err(NotFound) => return Err("Wire.${union.name}.${tag.name} has no TypeScript constructor")
		}
		py_name = match py_ctors.find_first(|ctor| ctor.union.name == union.name and ctor.tag.name == tag.name) {
			Ok(ctor) => ctor.name
			Err(NotFound) => return Err("Wire.${union.name}.${tag.name} has no Python constructor")
		}
		$lines = $lines.append("### ${union.name}: `${tag.json}`").append("")
		$lines = $lines.append("TypeScript `${ts_name}()`; Python `${py_name}()`, class `${py_variant(union, tag)}`.").append("")
		match tag.payload {
			RecordRef(record) => {
				$lines = $lines.append("The fields of ${md_link(record.name)}, and `type`.").append("")
			}
			_ => {}
		}
		type_row = "| `type` | ${md_quoted_json(tag.json)} | yes |"
		$lines = $lines.concat(md_field_table([type_row], md_tag_fields(tag))).append("")
		$lines = $lines.append("Example: `${example}`").append("")
	}
	Ok($lines.drop_last(1))
}

md_keyed : List(Decl), UnionShape -> Try(List(Str), Str)
md_keyed = |decls, union| {
	var $rows = []
	for tag in union.tags {
		example = md_example_tag(decls, union, tag)?
		row = match tag.payload {
			Value(ty) => "| `${tag.json}` | ${md_ty(ty)} | `${py_variant(union, tag)}(value)` | `${example}` |"
			_ => "| `${tag.json}` | none | the string | `${example}` |"
		}
		$rows = $rows.append(row)
	}
	Ok(
		["A string for a variant without a payload, or an object with one member, named after the variant, holding its payload.", "", "| Variant | Payload | Python | Example |", "| --- | --- | --- | --- |"]
			.concat($rows),
	)
}

md_decl : List(Decl), List(TsCtor), List(PyCtor), Decl -> Try(List(Str), Str)
md_decl = |decls, ts_ctors, py_ctors, decl| {
	body = match decl {
		Record(record) => md_record(decls, record)?
		Union(union) =>
			match union.encoding {
				Enum => ["A string, one of ${Str.join_with(union.tags.map(|tag| md_quoted_json(tag.json)), ", ")}."]
				Tagged => md_tagged(decls, union, ts_ctors, py_ctors)?
				Keyed => md_keyed(decls, union)?
			}
	}
	Ok(["## ${decl_name(decl)}", ""].concat(body).append(""))
}

md_preamble : List(Str)
md_preamble = [
	"<!-- ${generated_note} -->",
	"",
	"# Wire type reference",
	"",
	"Every type of the render request and of the rejection response, generated",
	"from the module's wire types, in name order. A request is a",
	"[`Request`](#request), and a rejection response a [`Response`](#response).",
	"The [JSON Schema](../schema/roc-pdf.schema.json) is generated from the same",
	"types, and the TypeScript and Python types carry the same names.",
	"",
	"- A required field must be present. An optional one may be left out, and is",
	"  never `null`. A field the type does not list is rejected.",
	"- An integer is JSON integer text, with no fraction or exponent, in the",
	"  range given.",
	"- A decimal number is any JSON number, read exactly as decimal text: at most",
	"  18 digits after the point.",
	"- An array of `Inline` also takes a string in the TypeScript and Python",
	"  constructors, which becomes one `text` inline.",
	"- Each example is minimal: the required fields only, with placeholder values",
	"  (`\"…\"`, `0`, `false`, `[]`).",
	"",
]

emit_reference : Model -> Try(Str, Str)
emit_reference = |model| {
	decls = schema_decls(model)?
	ts_ctors = ts_constructors(decls)?
	py_ctors = py_constructors({ decls: decls })
	var $lines = md_preamble
	for decl in decls {
		section = md_decl(decls, ts_ctors, py_ctors, decl)?
		$lines = $lines.concat(section)
	}
	Ok("${Str.join_with($lines.drop_last(1), "\n")}\n")
}

# ---------------------------------------------------------------------------
# Tests on small fixture tables
# ---------------------------------------------------------------------------

## A fixture table: row `i` has shape id `i`.
table : List(TypeRepr) -> List(Row)
table = |reprs| reprs.map_with_index(|repr, index| { repr, shape_id: index })

fx_field : Str, U64 -> RecordField
fx_field = |name, type_id| { is_padding: False, name, type_id }

fx_record : Str, List(RecordField) -> TypeRepr
fx_record = |name, fields| RocRecord({ anonymous: False, fields, name })

fx_anon : List(RecordField) -> TypeRepr
fx_anon = |fields| RocRecord({ anonymous: True, fields, name: "__AnonStruct_bb4c170b4eb0b433" })

fx_union : Str, List(TagVariant) -> TypeRepr
fx_union = |name, tags| RocTagUnion({ name, tags })

fx_tag : Str, List(U64) -> TagVariant
fx_tag = |name, payload| { name, payload }

## `[Set(<id>), Unset]`.
fx_optional : U64 -> TypeRepr
fx_optional = |id| fx_union("SetOrUnset", [fx_tag("Set", [id]), fx_tag("Unset", [])])

## A record `Wire.R` with one field `f` of the type at row 1.
fx_field_of : TypeRepr -> Try(Model, Str)
fx_field_of = |repr| build_model(table([fx_record("Wire.R", [fx_field("f", 1)]), repr]))

scalar_ty : Leaf -> Ty
scalar_ty = |leaf| { leaf, lists: 0 }

rendered_decl_schema : Try(Model, Str) -> Str
rendered_decl_schema = |model| match model {
	Ok({ decls: [decl, ..] }) => render_json(decl_schema(decl), "")
	_ => "no model"
}

# Naming helpers.
expect snake_case("AccessibleArchiveWithFiles") == "accessible_archive_with_files"
expect snake_case("Text") == "text"
expect compare_str("body_rows", "caption") == Before
expect nominal_name("Wire.Block") == Ok("Block")
expect nominal_name("EndOrStart").is_err()
expect nominal_name("Wire.Block.Inner") == Err("Wire.Block.Inner is nested; declare wire types directly inside Wire")
expect json_string("a\"b\\c\n") == "\"a\\\"b\\\\c\\u000a\""
expect int_range(I64) == { min: "-9223372036854775808", max: "9223372036854775807" }

# Records: fields sorted by name, padding skipped, optionality, scalar kinds.
expect {
	rows = table(
		[
			fx_record("Wire.Column", [fx_field("width", 1), fx_field("align", 2), { is_padding: True, name: "_pad", type_id: 1 }]),
			RocU32,
			fx_optional(1),
		],
	)
	build_model(rows) == Ok({ decls: [Record({ name: "Column", fields: [{ name: "align", optional: True, ty: scalar_ty(Int(U32)) }, { name: "width", optional: False, ty: scalar_ty(Int(U32)) }] })] })
}

expect fx_field_of(RocDec) == Ok({ decls: [Record({ name: "R", fields: [{ name: "f", optional: False, ty: scalar_ty(Dec) }] })] })
expect fx_field_of(RocList(2)) == Err("Wire.R.f: type id 2 is outside the type table")

expect {
	rows = table([fx_record("Wire.R", [fx_field("f", 1)]), RocList(2), RocList(3), RocI64])
	build_model(rows) == Ok({ decls: [Record({ name: "R", fields: [{ name: "f", optional: False, ty: { leaf: Int(I64), lists: 2 } }] })] })
}

# An optional field whose payload is a nominal union.
expect {
	rows = table([fx_record("Wire.R", [fx_field("f", 1)]), fx_optional(2), fx_union("Wire.Align", [fx_tag("Start", []), fx_tag("End", [])])])
	build_model(rows)
	== Ok(
		{
			decls: [
				Union({ encoding: Enum, name: "Align", tags: [{ json: "end", name: "End", payload: NoPayload }, { json: "start", name: "Start", payload: NoPayload }] }),
				Record({ name: "R", fields: [{ name: "f", optional: True, ty: scalar_ty(Named("Align")) }] }),
			],
		},
	)
}

# Rows sharing a shape id are one declaration.
expect {
	rows = [{ repr: RocRecord({ anonymous: False, fields: [], name: "Wire.Empty" }), shape_id: 0 }, { repr: RocRecord({ anonymous: False, fields: [], name: "Wire.Empty" }), shape_id: 0 }]
	build_model(rows) == Ok({ decls: [Record({ name: "Empty", fields: [] })] })
}

# Fail loudly, naming the type.
expect fx_field_of(RocBox(0)) == Err("Wire.R.f: Box is not allowed in wire types; recurse through List")
expect fx_field_of(RocErasedCallable(Opaque)) == Err("Wire.R.f: functions are not allowed in wire types")
expect fx_field_of(RocUnknown("a")) == Err("Wire.R.f: unresolved type a; wire types take no type parameters")
expect fx_field_of(RocF64) == Err("Wire.R.f: floating-point numbers are not allowed in wire types; use Dec")
expect fx_field_of(RocF32) == Err("Wire.R.f: floating-point numbers are not allowed in wire types; use Dec")
expect fx_field_of(RocI128) == Err("Wire.R.f: 128-bit integers are not allowed in wire types")
expect fx_field_of(RocU128) == Err("Wire.R.f: 128-bit integers are not allowed in wire types")
expect fx_field_of(RocUnit) == Err("Wire.R.f: the unit type {} is not allowed in wire types")
expect fx_field_of(RocU8x16) == Err("Wire.R.f: vector types are not allowed in wire types")
expect fx_field_of(fx_anon([])) == Err("Wire.R.f: a structural record is allowed only as a tag payload; declare it as a nominal type inside Wire")
expect fx_field_of(fx_union("EndOrStart", [fx_tag("End", []), fx_tag("Start", [])])) == Err("Wire.R.f: EndOrStart is a structural or non-Wire type; declare it as a nominal type inside Wire")
expect fx_field_of(fx_record("Other.Thing", [])) == Err("Wire.R.f: Other.Thing is a structural or non-Wire type; declare it as a nominal type inside Wire")
expect fx_field_of(fx_union("SetOrUnset", [fx_tag("Set", [0, 0]), fx_tag("Unset", [])])) == Err("Wire.R.f: Set must carry exactly one payload")

expect {
	rows = table([fx_record("Wire.R", [fx_field("f", 1)]), RocList(2), fx_optional(3), RocStr])
	build_model(rows) == Err("Wire.R.f: [Set(T), Unset] is allowed only as the type of a record field")
}

expect {
	rows = table([fx_record("Wire.R", [fx_field("f", 1)]), fx_optional(2), fx_optional(3), RocStr])
	build_model(rows) == Err("Wire.R.f: [Set(T), Unset] is allowed only as the type of a record field")
}

expect {
	rows = table([fx_union("Wire.Shape", [fx_tag("Boxed", [1])]), RocBox(2), RocStr])
	build_model(rows) == Err("Wire.Shape.Boxed: Box is not allowed in wire types; recurse through List")
}

expect {
	rows = [{ repr: fx_record("Wire.Wrap", [fx_field("x", 2)]), shape_id: 0 }, { repr: fx_record("Wire.Wrap", [fx_field("x", 3)]), shape_id: 1 }, { repr: RocStr, shape_id: 2 }, { repr: RocU8, shape_id: 3 }]
	build_model(rows) == Err("Wire.Wrap has more than one shape; wire types take no type parameters")
}

expect build_model(table([fx_record("Wire.", [])])) == Err("a wire type has an empty name")
expect build_model(table([fx_union("Wire.Never", [])])) == Err("Wire.Never has no tags")

# Union encodings.
expect {
	rows = table([fx_union("Wire.Width", [fx_tag("Share", [1]), fx_tag("Content", [])]), RocU16])
	build_model(rows) == Ok({ decls: [Union({ encoding: Keyed, name: "Width", tags: [{ json: "content", name: "Content", payload: NoPayload }, { json: "share", name: "Share", payload: Value(scalar_ty(Int(U16))) }] })] })
}

expect {
	# A Tagged union mixing an anonymous payload (named after its tag) and a
	# nominal record (fields resolved).
	rows = table(
		[
			fx_union("Wire.Block", [fx_tag("Title", [1]), fx_tag("Table", [3])]),
			fx_anon([fx_field("text", 2)]),
			RocStr,
			fx_record("Wire.Table", [fx_field("caption", 2)]),
		],
	)
	caption = [{ name: "caption", optional: False, ty: scalar_ty(Str) }]
	build_model(rows)
	== Ok(
		{
			decls: [
				Union(
					{
						encoding: Tagged,
						name: "Block",
						tags: [
							{ json: "table", name: "Table", payload: RecordRef({ name: "Table", fields: caption }) },
							{ json: "title", name: "Title", payload: Fields({ name: "Title", fields: [{ name: "text", optional: False, ty: scalar_ty(Str) }] }) },
						],
					},
				),
				Record({ name: "Table", fields: caption }),
			],
		},
	)
}

expect {
	# A nominal record in a Keyed union is a plain value.
	rows = table([fx_union("Wire.Fill", [fx_tag("Solid", [1]), fx_tag("NoFill", [])]), fx_record("Wire.Color", [])])
	match build_model(rows) {
		Ok({ decls: [_, Union(union)] }) => union.tags == [{ json: "no_fill", name: "NoFill", payload: NoPayload }, { json: "solid", name: "Solid", payload: Value(scalar_ty(Named("Color"))) }]
		_ => False
	}
}

# A payload-free tag beside an anonymous record payload: Tagged, and the
# payload-free tag is an object holding only `type`.
expect {
	rows = table([fx_union("Wire.Block", [fx_tag("Title", [1]), fx_tag("PageBreak", [])]), fx_anon([fx_field("text", 2)]), RocStr])
	build_model(rows)
	== Ok(
		{
			decls: [
				Union(
					{
						encoding: Tagged,
						name: "Block",
						tags: [
							{ json: "page_break", name: "PageBreak", payload: NoPayload },
							{ json: "title", name: "Title", payload: Fields({ name: "Title", fields: [{ name: "text", optional: False, ty: scalar_ty(Str) }] }) },
						],
					},
				),
			],
		},
	)
}

# A union of payload-free tags and nominal records only stays Keyed: a
# nominal record there is a value (`"a4"`, `{ "custom": { ... } }`).
expect {
	rows = table([fx_union("Wire.PageSize", [fx_tag("A4", []), fx_tag("Custom", [1])]), fx_record("Wire.Size", [])])
	match build_model(rows) {
		Ok({ decls: [Union(union), _] }) => union.encoding == Keyed and union.tags == [{ json: "a4", name: "A4", payload: NoPayload }, { json: "custom", name: "Custom", payload: Value(scalar_ty(Named("Size"))) }]
		_ => False
	}
}

# A Tagged union admits no tag with a single non-record payload: the JSON
# would need a key for it, so the spec refuses rather than invent one.
expect {
	rows = table([fx_union("Wire.Inline", [fx_tag("Strong", [1]), fx_tag("Text", [2])]), fx_anon([]), RocStr])
	build_model(rows) == Err("Wire.Inline.Text: a tag of a union whose tags carry records must carry a record or nothing; wrap its payload in a record such as { value : T }")
}

expect {
	rows = table([fx_union("Wire.Inline", [fx_tag("Strong", [1]), fx_tag("PageNumber", [2]), fx_tag("LineBreak", [])]), fx_anon([]), fx_union("Wire.NumberStyle", [fx_tag("Decimal", [])])])
	build_model(rows) == Err("Wire.Inline.PageNumber: a tag of a union whose tags carry records must carry a record or nothing; wrap its payload in a record such as { value : T }")
}

expect {
	rows = table([fx_union("Wire.Pair", [fx_tag("Two", [1, 1])]), RocStr])
	build_model(rows) == Err("Wire.Pair.Two: a tag carries at most one payload; wrap several in a record")
}

expect {
	rows = table([fx_union("Wire.Clash", [fx_tag("AB", []), fx_tag("A_b", [])])])
	build_model(rows) == Err("Wire.Clash: two tags have the JSON name \"a_b\"")
}

expect {
	rows = table([fx_union("Wire.Block", [fx_tag("Title", [1])]), fx_anon([fx_field("type", 2)]), RocStr])
	build_model(rows) == Err("Wire.Block.Title: a field named type collides with the union's type field")
}

expect {
	rows = table([fx_union("Wire.Block", [fx_tag("Table", [1])]), fx_record("Wire.Table", [fx_field("type", 2)]), RocStr])
	build_model(rows) == Err("Wire.Block.Table: a field named type collides with the union's type field")
}

expect {
	rows = table([fx_union("Wire.Block", [fx_tag("Title", [2])]), fx_union("Wire.Furniture", [fx_tag("Title", [2])]), fx_anon([])])
	build_model(rows) == Err("Wire.Furniture.Title: its record payload is named Title, which Wire.Block.Title also uses; rename the tag or declare the payload as a nominal record")
}

expect {
	rows = table([fx_union("Wire.Cell", [fx_tag("Header", [2])]), fx_record("Wire.Header", []), fx_anon([])])
	build_model(rows) == Err("Wire.Cell.Header: its record payload is named Header, which Wire.Header also uses; rename the tag or declare the payload as a nominal record")
}

# Decoder emitter.
expect ty_decoder({ leaf: Named("Row"), lists: 2 }) == "|v1, p1| Decode.list(v1, p1, |v2, p2| Decode.list(v2, p2, decode_row))"
expect ty_decode_call({ leaf: Dec, lists: 0 }, "payload", "p") == "Decode.dec(payload, p)"

expect {
	fields = [{ name: "amount", optional: False, ty: scalar_ty(Dec) }, { name: "note", optional: True, ty: { leaf: Str, lists: 1 } }]
	Str.join_with(emit_record("Line", fields), "\n")
	== Str.join_with(
		[
			"decode_line : JsonValue, Str -> Try(Wire.Line, Decode.Error)",
			"decode_line = |value, path| {",
			"\tmembers = Decode.members(value, path)?",
			"\tDecode.only(members, path, [\"amount\", \"note\"])?",
			"\tdecode_line_fields(members, path)",
			"}",
			"",
			"decode_line_fields : List(Decode.Member), Str -> Try(Wire.Line, Decode.Error)",
			"decode_line_fields = |members, path| {",
			"\tf_amount = Decode.required(members, path, \"amount\", Decode.dec)?",
			"\tf_note = Decode.optional(members, path, \"note\", |v1, p1| Decode.list(v1, p1, Decode.str))?",
			"\tOk({ amount: f_amount, note: f_note })",
			"}",
			"",
		],
		"\n",
	)
}

expect {
	tags = [{ json: "content", name: "Content", payload: NoPayload }, { json: "share", name: "Share", payload: Value(scalar_ty(Int(U16))) }]
	emit_keyed("Width", tags)
	== [
		"decode_width : JsonValue, Str -> Try(Wire.Width, Decode.Error)",
		"decode_width = |value, path| match Decode.keyed(value, path)? {",
		"\tBare(\"content\") => Ok(Content)",
		"\tKeyed(\"content\", _) => Err(Decode.wrong_type(path, \"the string \\\"content\\\"\"))",
		"\tKeyed(\"share\", payload) => Ok(Share(Decode.u16(payload, Decode.child(path, \"share\"))?))",
		"\tBare(\"share\") => Err(Decode.wrong_type(path, \"an object with the single key \\\"share\\\"\"))",
		"\tBare(other) => Err(Decode.unknown_tag(path, other))",
		"\tKeyed(other, _) => Err(Decode.unknown_tag(path, other))",
		"}",
		"",
	]
}

expect {
	tags = [{ json: "title", name: "Title", payload: Fields({ name: "Title", fields: [{ name: "text", optional: False, ty: scalar_ty(Str) }] }) }]
	match emit_tagged("Block", tags) {
		Ok(lines) => lines.contains("\t\t\tDecode.only(members, path, [\"text\", \"type\"])?") and lines.contains("\t\t_ => Err(Decode.unknown_tag(Decode.child(path, \"type\"), tag))")
		Err(_) => False
	}
}

# A payload-free tag of a Tagged union decodes from an object with only `type`.
expect {
	tags = [{ json: "page_break", name: "PageBreak", payload: NoPayload }]
	emit_tagged("Block", tags)
	== Ok(
		[
			"decode_block : JsonValue, Str -> Try(Wire.Block, Decode.Error)",
			"decode_block = |value, path| {",
			"\tmembers = Decode.members(value, path)?",
			"\ttag = Decode.type_name(members, path)?",
			"\tmatch tag {",
			"\t\t\"page_break\" => {",
			"\t\t\tDecode.only(members, path, [\"type\"])?",
			"\t\t\tOk(PageBreak)",
			"\t\t}",
			"\t\t_ => Err(Decode.unknown_tag(Decode.child(path, \"type\"), tag))",
			"\t}",
			"}",
			"",
		],
	)
}

expect emit_tagged("Block", [{ json: "text", name: "Text", payload: Value(scalar_ty(Str)) }]).is_err()

# Schema emitter.
expect rendered_decl_schema(fx_field_of(RocU8)) == "{\n  \"type\": \"object\",\n  \"properties\": {\n    \"f\": {\n      \"type\": \"integer\",\n      \"minimum\": 0,\n      \"maximum\": 255\n    }\n  },\n  \"required\": [\"f\"],\n  \"additionalProperties\": false\n}"
expect rendered_decl_schema(fx_field_of(RocDec)).contains("\"f\": {\n      \"type\": \"number\"\n    }")
expect {
	# An optional field is not required; with no required field there is no
	# `required` keyword.
	model = build_model(table([fx_record("Wire.R", [fx_field("f", 1)]), fx_optional(2), RocStr]))
	rendered_decl_schema(model) == "{\n  \"type\": \"object\",\n  \"properties\": {\n    \"f\": {\n      \"type\": \"string\"\n    }\n  },\n  \"additionalProperties\": false\n}"
}

expect {
	model = build_model(table([fx_record("Wire.R", [fx_field("f", 1)]), RocList(2), fx_record("Wire.Row", [])]))
	rendered_decl_schema(model).contains("\"f\": {\n      \"type\": \"array\",\n      \"items\": {\n        \"$ref\": \"#/$defs/Row\"\n      }\n    }")
}

expect {
	model = build_model(table([fx_union("Wire.Align", [fx_tag("Start", []), fx_tag("End", [])])]))
	rendered_decl_schema(model) == "{\n  \"type\": \"string\",\n  \"enum\": [\"end\", \"start\"]\n}"
}

expect {
	model = build_model(table([fx_union("Wire.Width", [fx_tag("Share", [1]), fx_tag("Content", [])]), RocU16]))
	rendered_decl_schema(model)
	== Str.join_with(
		[
			"{",
			"  \"oneOf\": [",
			"    {",
			"      \"const\": \"content\"",
			"    },",
			"    {",
			"      \"type\": \"object\",",
			"      \"properties\": {",
			"        \"share\": {",
			"          \"type\": \"integer\",",
			"          \"minimum\": 0,",
			"          \"maximum\": 65535",
			"        }",
			"      },",
			"      \"required\": [\"share\"],",
			"      \"additionalProperties\": false",
			"    }",
			"  ]",
			"}",
		],
		"\n",
	)
}

expect {
	model = build_model(table([fx_union("Wire.Block", [fx_tag("Title", [1])]), fx_anon([fx_field("text", 2), fx_field("level", 3)]), RocStr, fx_optional(4), RocI8]))
	rendered_decl_schema(model)
	== Str.join_with(
		[
			"{",
			"  \"oneOf\": [",
			"    {",
			"      \"type\": \"object\",",
			"      \"properties\": {",
			"        \"type\": {",
			"          \"const\": \"title\"",
			"        },",
			"        \"level\": {",
			"          \"type\": \"integer\",",
			"          \"minimum\": -128,",
			"          \"maximum\": 127",
			"        },",
			"        \"text\": {",
			"          \"type\": \"string\"",
			"        }",
			"      },",
			"      \"required\": [\"type\", \"text\"],",
			"      \"additionalProperties\": false",
			"    }",
			"  ]",
			"}",
		],
		"\n",
	)
}

expect {
	model = build_model(table([fx_union("Wire.Block", [fx_tag("Title", [1]), fx_tag("PageBreak", [])]), fx_anon([])]))
	rendered_decl_schema(model)
	== Str.join_with(
		[
			"{",
			"  \"oneOf\": [",
			"    {",
			"      \"type\": \"object\",",
			"      \"properties\": {",
			"        \"type\": {",
			"          \"const\": \"page_break\"",
			"        }",
			"      },",
			"      \"required\": [\"type\"],",
			"      \"additionalProperties\": false",
			"    },",
			"    {",
			"      \"type\": \"object\",",
			"      \"properties\": {",
			"        \"type\": {",
			"          \"const\": \"title\"",
			"        }",
			"      },",
			"      \"required\": [\"type\"],",
			"      \"additionalProperties\": false",
			"    }",
			"  ]",
			"}",
		],
		"\n",
	)
}

expect {
	# The request is the root; without Wire.Response the fixed response
	# definitions are added.
	match build_model(table([fx_record("Wire.Request", [])])) {
		Ok(model) =>
			match emit_schema(model) {
				Ok(schema) =>
					schema.starts_with("{\n  \"$schema\": \"https://json-schema.org/draft/2020-12/schema\",")
					and schema.contains("\"$ref\": \"#/$defs/Request\",")
					and schema.contains("    \"Response\": {")
					and schema.contains("\"required\": [\"clause_references\", \"code\", \"details\", \"feature\", \"message\", \"requirement_ids\", \"stage\"]")
					and schema.contains("\"enum\": [\"internal\", \"invalid_document\", \"invalid_request\", \"invalid_resource\", \"limit_exceeded\", \"unsupported_feature\"]")
					and schema.ends_with("}\n")
				Err(_) => False
			}
		Err(_) => False
	}
}

expect {
	match build_model(table([fx_record("Wire.Request", []), fx_record("Wire.Response", [])])) {
		Ok(model) =>
			match emit_schema(model) {
				Ok(schema) => !schema.contains("ErrorKind") and schema.contains("    \"Response\": {")
				Err(_) => False
			}
		Err(_) => False
	}
}

expect {
	match build_model(table([fx_record("Wire.Request", []), fx_record("Wire.Diagnostic", [])])) {
		Ok(model) => emit_schema(model) == Err("Wire.Diagnostic exists but Wire.Response does not; declare Wire.Response or rename it")
		Err(_) => False
	}
}

expect emit_schema({ decls: [] }) == Err("the type table has no Wire.Request, the root of the request schema")

# TypeScript emitter.

## A required field.
fx_req : Str, Ty -> Field
fx_req = |name, ty| { name, optional: False, ty }

## A tagged union of the given tags, each a `Fields` record named after its tag.
fx_tagged : Str, List({ fields : List(Field), name : Str }) -> Decl
fx_tagged = |name, tags| Union({ encoding: Tagged, name, tags: tags.map(|tag| { json: snake_case(tag.name), name: tag.name, payload: Fields({ fields: tag.fields, name: tag.name }) }) })

## The `Inline` union with a `Text(InlineText)` tag, as Wire.roc has it.
fx_inline : List(Tag) -> Decl
fx_inline = |others| {
	text = { json: "text", name: "Text", payload: RecordRef({ fields: [fx_req("text", scalar_ty(Str))], name: "InlineText" }) }
	Union({ encoding: Tagged, name: "Inline", tags: others.append(text) })
}

inline_list : Ty
inline_list = { leaf: Named("Inline"), lists: 1 }

ctor_names : Try(List(TsCtor), Str) -> Try(List(Str), Str)
ctor_names = |ctors| match ctors {
	Ok(list) => Ok(list.map(|ctor| "${ctor.union}.${ctor.tag.name}=${ctor.name}"))
	Err(problem) => Err(problem)
}

expect lower_first("PageBreak") == "pageBreak"
expect lower_first("A4") == "a4"
expect lower_first("") == ""

expect ts_ty({ leaf: Int(U64), lists: 0 }, "") == "number | bigint"
expect ts_ty({ leaf: Int(U8), lists: 2 }, "") == "readonly (readonly number[])[]"
expect ts_ty({ leaf: Int(I64), lists: 1 }, "") == "readonly (number | bigint)[]"
expect ts_ty(inline_list, "InlineContent") == "InlineContent"
expect ts_ty(inline_list, "") == "readonly Inline[]"
expect ts_ty({ leaf: Named("Inline"), lists: 2 }, "InlineContent") == "readonly (readonly Inline[])[]"
expect ts_field({ name: "level", optional: True, ty: scalar_ty(Dec) }, "") == "level?: number"

# One type per wire type: records, enums, keyed and tagged unions.
expect {
	model = build_model(table([fx_record("Wire.Column", [fx_field("width", 1), fx_field("note", 2)]), RocU32, fx_optional(3), RocStr]))
	match model {
		Ok({ decls: [decl] }) => ts_decl_type(decl) == Ok(["export interface Column {", "  note?: string;", "  width: number;", "}"])
		_ => False
	}
}

expect {
	model = build_model(table([fx_union("Wire.Align", [fx_tag("Start", []), fx_tag("End", [])])]))
	match model {
		Ok({ decls: [decl] }) => ts_decl_type(decl) == Ok(["export type Align = \"end\" | \"start\";"])
		_ => False
	}
}

expect {
	model = build_model(table([fx_union("Wire.Width", [fx_tag("Share", [1]), fx_tag("Content", []), fx_tag("Exact", [2])]), RocU16, RocI64]))
	match model {
		Ok({ decls: [decl] }) => ts_decl_type(decl) == Ok(["export type Width =", "  | \"content\"", "  | { exact: number | bigint }", "  | { share: number };"])
		_ => False
	}
}

expect {
	rows = table([fx_union("Wire.Block", [fx_tag("Title", [1]), fx_tag("PageBreak", []), fx_tag("Table", [3])]), fx_anon([fx_field("text", 2)]), RocStr, fx_record("Wire.Table", [fx_field("caption", 2)])])
	match build_model(rows) {
		Ok({ decls: [decl, _] }) =>
			ts_decl_type(decl)
			== Ok(
				[
					"export type Block =",
					"  | { type: \"page_break\" }",
					"  | ({ type: \"table\" } & Table)",
					"  | { type: \"title\"; text: string };",
				],
			)
		_ => False
	}
}

# Constructor names: camelCase tags, qualified only where a tag name is
# shared and the union is not primary.
expect {
	decls = [
		fx_tagged("DrawingCommand", [{ name: "Text", fields: [fx_req("label", scalar_ty(Str))] }]),
		fx_tagged("Image", [{ name: "Gray8", fields: [] }, { name: "Jpeg", fields: [] }]),
		fx_inline([]),
		fx_tagged("Shade", [{ name: "Gray8", fields: [] }]),
	]
	ctor_names(ts_constructors(decls)) == Ok(["DrawingCommand.Text=drawingCommandText", "Image.Gray8=imageGray8", "Image.Jpeg=jpeg", "Inline.Text=text", "Shade.Gray8=shadeGray8"])
}

expect ts_constructors([fx_tagged("Thing", [{ name: "Default", fields: [] }])]) == Err("Wire.Thing.Default: its TypeScript constructor would be named default, which is reserved; rename the tag")

expect {
	decls = [fx_tagged("Block", [{ name: "Code", fields: [] }]), fx_tagged("Inline", [{ name: "Code", fields: [] }])]
	ts_constructors(decls) == Err("Wire.Inline.Code: its TypeScript constructor code is also the constructor of Wire.Block.Code; rename one of the tags")
}

# A string stands for inline content only through Inline's text tag.
expect {
	decls = [fx_inline([])]
	match ts_constructors(decls) {
		Ok(ctors) => ts_inline_text_ctor(decls, ctors) == Ok("text")
		Err(_) => False
	}
}

expect ts_inline_text_ctor([], []) == Ok("")

expect {
	decls = [fx_tagged("Inline", [{ name: "Text", fields: [fx_req("value", scalar_ty(Str))] }])]
	match ts_constructors(decls) {
		Ok(ctors) => ts_inline_text_ctor(decls, ctors).is_err()
		Err(_) => False
	}
}

# Constructor bodies.
ctor_of : Str, Tag -> TsCtor
ctor_of = |union, tag| { name: lower_first(tag.name), tag, union }

expect {
	tag = { json: "heading", name: "Heading", payload: Fields({ fields: [fx_req("level", scalar_ty(Int(U8))), fx_req("text", scalar_ty(Str))], name: "Heading" }) }
	ts_constructor(ctor_of("Block", tag), [], "InlineContent")
	== [
		"/** The `heading` variant of {@link Block}. */",
		"export function heading(a: { level: number; text: string }): Block {",
		"  return { ...a, type: \"heading\" };",
		"}",
		"",
	]
}

expect {
	tag = { json: "title", name: "Title", payload: Fields({ fields: [fx_req("text", scalar_ty(Str))], name: "Title" }) }
	ts_constructor(ctor_of("Block", tag), [], "InlineContent")
	== [
		"/** The `title` variant of {@link Block}. */",
		"export function title(args: { text: string } | string): Block {",
		"  const a = (__isNamed(args) ? args : { text: args }) as { text: string };",
		"  return { ...a, type: \"title\" };",
		"}",
		"",
	]
}

expect {
	tag = { json: "strong", name: "Strong", payload: Fields({ fields: [fx_req("inlines", inline_list)], name: "Strong" }) }
	ts_constructor(ctor_of("Inline", tag), [], "InlineContent")
	== [
		"/** The `strong` variant of {@link Inline}. */",
		"export function strong(args: { inlines: InlineContent } | InlineContent): Inline {",
		"  const a = (__isNamed(args) ? args : { inlines: args }) as { inlines: InlineContent };",
		"  return { ...a, type: \"strong\", inlines: toInlines(a.inlines) };",
		"}",
		"",
	]
}

expect {
	# A nominal record payload keeps its name unless a field expands; an
	# optional inline field expands only when present.
	link = { json: "link", name: "Link", payload: RecordRef({ fields: [{ name: "inlines", optional: True, ty: inline_list }, fx_req("uri", scalar_ty(Str))], name: "InlineLink" }) }
	table_tag = { json: "table", name: "Table", payload: RecordRef({ fields: [fx_req("caption", scalar_ty(Str)), fx_req("rows", { leaf: Int(U8), lists: 1 })], name: "Table" }) }
	ts_constructor(ctor_of("Inline", link), [], "InlineContent")
	== [
		"/** The `link` variant of {@link Inline}. */",
		"export function link(a: { inlines?: InlineContent; uri: string }): Inline {",
		"  return { ...a, type: \"link\", inlines: a.inlines === undefined ? undefined : toInlines(a.inlines) };",
		"}",
		"",
	]
	and ts_constructor(ctor_of("Block", table_tag), [], "InlineContent").contains("export function table(a: Table): Block {")
}

expect {
	# No shorthand for a single field whose value may be an object: a record,
	# or a keyed union; an enum value is a string, so it may stand alone.
	style = Union({ encoding: Enum, name: "NumberStyle", tags: [{ json: "decimal", name: "Decimal", payload: NoPayload }] })
	length = Union({ encoding: Keyed, name: "Length", tags: [{ json: "points", name: "Points", payload: Value(scalar_ty(Int(I32))) }] })
	spacer = { json: "spacer", name: "Spacer", payload: Fields({ fields: [fx_req("amount", scalar_ty(Named("Length")))], name: "Spacer" }) }
	page_number = { json: "page_number", name: "PageNumber", payload: Fields({ fields: [fx_req("style", scalar_ty(Named("NumberStyle")))], name: "PageNumber" }) }
	ts_constructor(ctor_of("Block", spacer), [style, length], "").contains("export function spacer(a: { amount: Length }): Block {")
	and ts_constructor(ctor_of("Inline", page_number), [style, length], "").contains("export function pageNumber(args: { style: NumberStyle } | NumberStyle): Inline {")
}

expect {
	tag = { json: "page_break", name: "PageBreak", payload: NoPayload }
	ts_constructor(ctor_of("Block", tag), [], "") == ["/** The `page_break` variant of {@link Block}. */", "export function pageBreak(): Block {", "  return { type: \"page_break\" };", "}", ""]
}

# Encoders.
expect ts_encoder({ leaf: Int(U16), lists: 0 }) == "__u16"
expect ts_encoder({ leaf: Named("Row"), lists: 2 }) == "(v: unknown, p: string) => __list(v, p, (v: unknown, p: string) => __list(v, p, __enc_Row))"

expect {
	model = build_model(table([fx_union("Wire.Width", [fx_tag("Share", [1]), fx_tag("Content", [])]), RocU16]))
	match model {
		Ok({ decls: [decl] }) =>
			ts_decl_encoder(decl)
			== [
				"function __enc_Width(v: unknown, p: string): string {",
				"  return __record(v, p, __fields_Width);",
				"}",
				"",
				"const __fields_Width: __Fields = {",
				"  \"share\": __u16,",
				"};",
				"",
			]
		_ => False
	}
}

expect {
	rows = table([fx_union("Wire.Block", [fx_tag("Title", [1]), fx_tag("PageBreak", [])]), fx_anon([fx_field("text", 2)]), RocStr])
	match build_model(rows) {
		Ok({ decls: [decl] }) =>
			ts_decl_encoder(decl)
			== [
				"function __enc_Block(v: unknown, p: string): string {",
				"  return __tagged(v, p, __tags_Block);",
				"}",
				"",
				"const __tags_Block: __Tags = {",
				"  \"page_break\": {},",
				"  \"title\": { \"text\": __any },",
				"};",
				"",
			]
		_ => False
	}
}

expect ts_int_encoders.contains("  return __int(v, p, \"U64\", 0n, 18446744073709551615n, true);")
expect ts_int_encoders.contains("  return __int(v, p, \"I8\", -128n, 127n, false);")

# The whole file.
expect emit_types_ts({ decls: [] }) == Err("the type table has no Wire.Request, which encodeRequest writes")

expect {
	match build_model(table([fx_record("Wire.Request", [fx_field("schema", 1)]), RocU32])) {
		Ok(model) =>
			match emit_types_ts(model) {
				Ok(ts) =>
					ts.starts_with("// GENERATED by glue/BindingsGlue.roc from shim/platform/Wire.roc.\n// Do not edit; run scripts/regenerate.py.\n")
					and ts.contains("export interface Request {\n  schema: number;\n}\n")
					and ts.contains("const __fields_Request: __Fields = {\n  \"schema\": __u32,\n};\n")
					and ts.contains("export function encodeRequest(request: Request): string {\n  return __enc_Request(request, \"\");\n}\n")
					and !ts.contains("InlineContent")
				Err(_) => False
			}
		Err(_) => False
	}
}

# Reference emitter.
expect md_anchor("PageBreak") == "pagebreak"
expect md_ty({ leaf: Int(U8), lists: 2 }) == "array of array of integer 0 to 255"
expect md_ty({ leaf: Named("Row"), lists: 1 }) == "array of [`Row`](#row)"
expect md_ty(scalar_ty(Dec)) == "decimal number"
expect emit_reference({ decls: [] }) == Err("the type table has no Wire.Request, the root of the request schema")
expect md_example_ty([], scalar_ty(Named("Missing"))) == Err("Wire.Missing is referenced but not declared")

expect {
	# A required field of a union type takes the union's first payload-free
	# tag as its example; optional fields are left out; lists are empty.
	record = Record({ name: "R", fields: [fx_req("a", scalar_ty(Named("Width"))), { name: "b", optional: True, ty: scalar_ty(Str) }, fx_req("c", { leaf: Bool, lists: 1 })] })
	width = Union({ encoding: Keyed, name: "Width", tags: [{ json: "share", name: "Share", payload: Value(scalar_ty(Int(U16))) }, { json: "content", name: "Content", payload: NoPayload }] })
	md_example_decl([record, width], record) == Ok("{ \"a\": \"content\", \"c\": [] }")
}

expect {
	model = build_model(
		table(
			[
				fx_record("Wire.Request", [fx_field("contents", 1), fx_field("level", 4), fx_field("width", 5)]),
				RocList(2),
				fx_union("Wire.Block", [fx_tag("Title", [3]), fx_tag("PageBreak", [])]),
				fx_anon([fx_field("text", 6)]),
				fx_optional(7),
				fx_union("Wire.Width", [fx_tag("Share", [8]), fx_tag("Content", [])]),
				RocStr,
				RocU8,
				RocU16,
			],
		),
	)
	match model {
		Ok(m) =>
			match emit_reference(m) {
				Ok(md) =>
					md.starts_with("<!-- GENERATED by glue/BindingsGlue.roc from shim/platform/Wire.roc. Do not edit; run scripts/regenerate.py. -->\n\n# Wire type reference\n")
					and md.contains("## Block\n\nAn object whose `type` names the variant.\n\n### Block: `page_break`\n\nTypeScript `pageBreak()`; Python `page_break()`, class `PageBreakBlock`.\n\n| Field | Type | Required |\n| --- | --- | --- |\n| `type` | `\"page_break\"` | yes |\n\nExample: `{ \"type\": \"page_break\" }`\n\n### Block: `title`\n")
					and md.contains("| `type` | `\"title\"` | yes |\n| `text` | string | yes |\n\nExample: `{ \"type\": \"title\", \"text\": \"…\" }`\n")
					and md.contains("## Request\n\nAn object.\n\n| Field | Type | Required |\n| --- | --- | --- |\n| `contents` | array of [`Block`](#block) | yes |\n| `level` | integer 0 to 255 | no |\n| `width` | [`Width`](#width) | yes |\n\nExample: `{ \"contents\": [], \"width\": \"content\" }`\n")
					and md.contains("| `content` | none | the string | `\"content\"` |\n| `share` | integer 0 to 65535 | `ShareWidth(value)` | `{ \"share\": 0 }` |\n")
					and md.contains("## ErrorKind\n\nA string, one of `\"internal\"`, ")
					and md.ends_with("|\n")
				Err(_) => False
			}
		Err(_) => False
	}
}
