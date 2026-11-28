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
## Emitters: the Roc decoder (`emit_wire_decode`) and the JSON Schema
## (`emit_schema`). The TypeScript and Python emitters are added beside them.
## The Python types and encoders: `emit_python`.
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
	python = emit_python(model)?
	Ok(
		[
			{ name: "schema/roc-pdf.schema.json", content: schema },
			{ name: "shim/app/WireDecode.roc", content: wire_decode },
			{ name: "python/src/roc_pdf/_generated.py", content: python },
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

## The response in the plan's diagnostics shape, used only when the type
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
# The tags of `py_constructor_unions` get a constructor function named by
# the tag's JSON name. Where a list of `py_inline_union` is expected, a
# string is also accepted, as one `py_inline_text_tag` inline.

## The unions whose tags get a constructor function each.
py_constructor_unions : List(Str)
py_constructor_unions = ["Block", "Cell", "Inline"]

## Where a list of this union is expected, the Python API also takes a
## string: the one inline of tag `py_inline_text_tag`, whose record has one
## `Str` field.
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
py_int_name = |kind| match kind {
	I8 => "i8"
	I16 => "i16"
	I32 => "i32"
	I64 => "i64"
	U8 => "u8"
	U16 => "u16"
	U32 => "u32"
	U64 => "u64"
}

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

py_constructor : UnionShape, Tag, Bool -> List(Str)
py_constructor = |union, tag, inline| {
	name = py_variant(union, tag)
	fields = py_tag_fields(tag)
	written = if fields.is_empty() "`{\"type\": ${quote(tag.json)}}`" else "`{\"type\": ${quote(tag.json)}, ...}`"
	signature = match fields {
		[] => ["def ${tag.json}() -> ${name}:"]
		[field] => ["def ${tag.json}(${py_param(field, inline)}) -> ${name}:"]
		_ =>
			["def ${tag.json}(", "    *,"]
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

## The constructor functions' names, and the unions they come from. A union
## of `py_constructor_unions` must be a `Tagged` union.
py_constructor_names : Model -> Try(List(PyName), Str)
py_constructor_names = |model| {
	var $names = []
	for decl in model.decls {
		match decl {
			Union(union) =>
				if py_constructor_unions.contains(union.name) {
					if union.encoding != Tagged {
						return Err("Wire.${union.name}: constructor functions are generated only for a tagged union")
					}
					for tag in union.tags {
						$names = $names.append({ name: tag.json, owner: "Wire.${union.name}.${tag.name}" })
					}
				}
			Record(_) => {}
		}
	}
	Ok($names)
}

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
	constructor_names = py_constructor_names(model)?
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

	constructor_unions = unions.keep_if(|union| py_constructor_unions.contains(union.name))
	public = type_names.concat(constructor_names).map(|entry| entry.name).sort_with(compare_str)

	inline_lines = match shorthand {
		Shorthand(text) => {
			alias = ["InlineContent: TypeAlias = str | Sequence[${py_inline_union}]", ""]
			encoder = [
				py_encoder_def("InlineContent", "JsonValue"),
				"    if isinstance(value, str):",
				"        return [_enc_${py_inline_union}(${text.class_name}(${text.field}=value), f\"{path}[0]\")]",
				"    return _w.list_(value, path, _enc_${py_inline_union})",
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
		.concat(constructor_unions.join_map(|union| union.tags.join_map(|tag| py_constructor(union, tag, inline))))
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
	py_constructor(union, title, False).take_first(1) == ["def title(text: str) -> TitleBlock:"]
	and py_constructor(union, strong, True).take_first(1) == ["def strong(inlines: InlineContent) -> StrongBlock:"]
	and py_constructor(union, { json: "page_break", name: "PageBreak", payload: NoPayload }, False).take_first(3) == ["def page_break() -> PageBreakBlock:", "    \"\"\"`PageBreakBlock`, one `Block`: `{\"type\": \"page_break\"}`.\"\"\"", "    return PageBreakBlock()"]
	and py_constructor(union, heading, False).take_first(5) == ["def heading(", "    *,", "    level: int | None = None,", "    text: str,", ") -> HeadingBlock:"]
	and py_constructor(union, heading, False).contains("    return HeadingBlock(level=level, text=text)")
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
			and text.contains("InlineContent: TypeAlias = str | Sequence[Inline]\n")
			and text.contains("        return [_enc_Inline(TextInline(text=value), f\"{path}[0]\")]\n")
			and text.contains("def strong(inlines: InlineContent) -> StrongInline:\n")
			and !text.contains("import decimal")
			and text.ends_with("    return _w.list_(value, path, _enc_Inline)\n")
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
expect py_emitted([fx_union("Wire.Block", [fx_tag("Start", []), fx_tag("End", [])])]) == Err("Wire.Block: constructor functions are generated only for a tagged union")
expect py_emitted([fx_union("Wire.Inline", [fx_tag("Strong", [1])]), fx_anon([])]) == Err("Wire.Inline: the string shorthand for inline content needs a tagged union with a tag Text carrying a record of one Str field")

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
