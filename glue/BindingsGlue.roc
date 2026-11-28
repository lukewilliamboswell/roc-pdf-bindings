## The bindings glue spec. Run it over `shim/platform/schema-root.roc`:
##
##     roc glue glue/BindingsGlue.roc <out dir> shim/platform/schema-root.roc
##
## It reads the type table once into an intermediate `Model` (`build_model`)
## that fixes every mapping rule: which types exist, their generated names,
## which fields are optional, and how each union is encoded in JSON. Each
## generated file has its own emitter over that model and re-derives nothing.
## File names in the result are relative to the repository root.
##
## Only the Roc decoder emitter exists so far; the JSON Schema, TypeScript and
## Python emitters are added beside it.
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
	wire_decode = emit_wire_decode(model)?
	Ok([{ name: "shim/app/WireDecode.roc", content: wire_decode }])
}

# ---------------------------------------------------------------------------
# Intermediate model
# ---------------------------------------------------------------------------

## One type table row, reduced to what the mapping rules read. Layout facts
## are deliberately absent: the wire format does not depend on them.
Row : { repr : TypeRepr, shape_id : U64 }

IntKind : [I16, I32, I64, I8, U16, U32, U64, U8]

## A leaf type, possibly wrapped in `lists` levels of `List`.
Leaf : [Bool, Dec, Int(IntKind), Named(Str), Str]

Ty : { leaf : Leaf, lists : U64 }

## A record field. `optional` means the wire type was `[Set(T), Unset]` and
## `ty` is `T`; the field may be omitted from the JSON.
Field : { name : Str, optional : Bool, ty : Ty }

## A tag's payload: none; the fields of an anonymous record written as the
## payload (named after the tag); a nominal record; or any other single value.
Payload : [Fields(List(Field)), NoPayload, RecordRef(Str), Value(Ty)]

## How a union appears in JSON:
## - `Enum`: every tag is payload-free and is its snake_case name.
## - `Tagged`: every tag carries a record, written as that record's object
##   plus a `type` field holding the snake_case tag name.
## - `Keyed`: a payload-free tag is its snake_case name; a tag with one
##   payload is the single-key object `{ "<snake_case tag>": payload }`.
JsonEncoding : [Enum, Keyed, Tagged]

Tag : { json : Str, name : Str, payload : Payload }

Decl : [Record({ fields : List(Field), name : Str }), Union({ encoding : JsonEncoding, name : Str, tags : List(Tag) })]

## Declarations sorted by name, fields and tags sorted by name, so every
## emitter walks the same deterministic order.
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
	Ok({ decls: $decls.sort_with(|a, b| compare_str(decl_name(a), decl_name(b))) })
}

decl_name : Decl -> Str
decl_name = |decl| match decl {
	Record({ name, fields: _ }) => name
	Union({ name, encoding: _, tags: _ }) => name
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
	row = row_at(rows, type_id)?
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
	row = row_at(rows, type_id)?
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

RawPayload : [Fields(List(Field)), NoPayload, RecordRef(Str), Value(Ty)]

raw_payload : List(Row), TagVariant, Str -> Try(RawPayload, Str)
raw_payload = |rows, tag, context| match tag.payload {
	[] => Ok(NoPayload)
	[type_id] => {
		row = row_at(rows, type_id)?
		match row.repr {
			RocRecord(record) =>
				if record.anonymous {
					fields = record_fields(rows, record.fields, context)?
					Ok(Fields(fields))
				} else {
					name = nominal_name(record.name).map_err(|problem| "${context}: ${problem}")?
					Ok(RecordRef(name))
				}
			_ => {
				ty = ty_of(rows, type_id, context)?
				Ok(Value(ty))
			}
		}
	}
	_ => Err("${context}: a tag carries at most one payload; wrap several in a record")
}

union_decl : List(Row), Str, List(TagVariant) -> Try(Decl, Str)
union_decl = |rows, name, variants| {
	var $raw = []
	var $json_names = []
	for variant in variants {
		context = "Wire.${name}.${variant.name}"
		payload = raw_payload(rows, variant, context)?
		json = snake_case(variant.name)
		if $json_names.contains(json) {
			return Err("Wire.${name}: two tags have the JSON name \"${json}\"")
		}
		$json_names = $json_names.append(json)
		$raw = $raw.append({ json, name: variant.name, payload })
	}
	tags = $raw.sort_with(|a, b| compare_str(a.name, b.name))
	all_bare = tags.all(|tag| tag.payload == NoPayload)
	all_records = tags.all(
		|tag| match tag.payload {
			Fields(_) | RecordRef(_) => True
			_ => False
		},
	)
	any_anonymous = tags.any(
		|tag| match tag.payload {
			Fields(_) => True
			_ => False
		},
	)
	if all_bare {
		Ok(Union({ encoding: Enum, name, tags }))
	} else if all_records {
		for tag in tags {
			match tag.payload {
				Fields(fields) =>
					if fields.any(|field| field.name == "type") {
						return Err("Wire.${name}.${tag.name}: a field named type collides with the union's type field")
					}
				_ => {}
			}
		}
		Ok(Union({ encoding: Tagged, name, tags }))
	} else if any_anonymous {
		Err("Wire.${name}: a structural record payload is allowed only when every tag of the union carries a record")
	} else {
		keyed = tags.map(
			|tag| match tag.payload {
				RecordRef(record) => { ..tag, payload: Value({ leaf: Named(record), lists: 0 }) }
				_ => tag
			},
		)
		Ok(Union({ encoding: Keyed, name, tags: keyed }))
	}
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

## A decoder expression of type `JsonTree.Value, Str -> Try(T, Decode.Error)`.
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

find_record : Model, Str -> Try(List(Field), Str)
find_record = |model, name| {
	for decl in model.decls {
		match decl {
			Record(record) => if record.name == name return Ok(record.fields)
			_ => {}
		}
	}
	Err("Wire.${name} is not a record")
}

emit_record : Str, List(Field) -> List(Str)
emit_record = |name, fields| {
	fn_name = decoder_name(name)
	[
		"${fn_name} : JsonTree.Value, Str -> Try(Wire.${name}, Decode.Error)",
		"${fn_name} = |value, path| {",
		"\tmembers = Decode.members(value, path)?",
		"\tDecode.only(members, path, ${allowed_list(field_names(fields))})?",
		"\t${fn_name}_fields(members, path)",
		"}",
		"",
		"${fn_name}_fields : List(JsonTree.Member), Str -> Try(Wire.${name}, Decode.Error)",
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
		"${fn_name} : JsonTree.Value, Str -> Try(Wire.${name}, Decode.Error)",
		"${fn_name} = |value, path| {",
		"\tname = Decode.enum_name(value, path)?",
		"\tmatch name {",
	]
	.concat(arms)
	.concat(["\t\t_ => Err(Decode.unknown_tag(path, name))", "\t}", "}", ""])
}

emit_tagged : Model, Str, List(Tag) -> Try(List(Str), Str)
emit_tagged = |model, name, tags| {
	fn_name = decoder_name(name)
	var $lines = [
		"${fn_name} : JsonTree.Value, Str -> Try(Wire.${name}, Decode.Error)",
		"${fn_name} = |value, path| {",
		"\tmembers = Decode.members(value, path)?",
		"\ttag = Decode.type_name(members, path)?",
		"\tmatch tag {",
	]
	for tag in tags {
		arm = match tag.payload {
			Fields(fields) =>
				["\t\t${quote(tag.json)} => {", "\t\t\tDecode.only(members, path, ${allowed_list(field_names(fields).append("type"))})?"]
					.concat(field_bindings(fields, "\t\t\t"))
					.concat(["\t\t\tOk(${tag.name}(${record_literal(fields)}))", "\t\t}"])
			RecordRef(record) => {
				fields = find_record(model, record)?
				[
					"\t\t${quote(tag.json)} => {",
					"\t\t\tDecode.only(members, path, ${allowed_list(field_names(fields).append("type"))})?",
					"\t\t\tOk(${tag.name}(${decoder_name(record)}_fields(members, path)?))",
					"\t\t}",
				]
			}
			_ => return Err("Wire.${name}.${tag.name}: internal error, a tagged union tag without a record")
		}
		$lines = $lines.concat(arm)
	}
	Ok($lines.concat(["\t\t_ => Err(Decode.unknown_tag(Decode.child(path, \"type\"), tag))", "\t}", "}", ""]))
}

emit_keyed : Str, List(Tag) -> List(Str)
emit_keyed = |name, tags| {
	fn_name = decoder_name(name)
	arms = tags.map(
		|tag| match tag.payload {
			Value(ty) => "\tKeyed(${quote(tag.json)}, payload) => Ok(${tag.name}(${ty_decode_call(ty, "payload", "Decode.child(path, ${quote(tag.json)})")}?))"
			_ => "\tBare(${quote(tag.json)}) => Ok(${tag.name})"
		},
	)
	[
		"${fn_name} : JsonTree.Value, Str -> Try(Wire.${name}, Decode.Error)",
		"${fn_name} = |value, path| match Decode.keyed(value, path)? {",
	]
	.concat(arms)
	.concat(["\tBare(other) => Err(Decode.unknown_tag(path, other))", "\tKeyed(other, _) => Err(Decode.unknown_tag(path, other))", "}", ""])
}

emit_wire_decode : Model -> Try(Str, Str)
emit_wire_decode = |model| {
	var $exposed = []
	var $bodies = []
	for decl in model.decls {
		name = decl_name(decl)
		$exposed = $exposed.concat(
			[
				"\t${snake_case(name)} : JsonTree.Value, Str -> Try(Wire.${name}, Decode.Error)",
				"\t${snake_case(name)} = ${decoder_name(name)}",
				"",
			],
		)
		body = match decl {
			Record(record) => emit_record(record.name, record.fields)
			Union(union) =>
				match union.encoding {
					Enum => emit_enum(union.name, union.tags)
					Tagged => emit_tagged(model, union.name, union.tags)?
					Keyed => emit_keyed(union.name, union.tags)
				}
		}
		$bodies = $bodies.concat(body)
	}
	lines = [
		generated_header("#"),
		"import pf.Wire",
		"import Decode",
		"import JsonTree",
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
# Tests on a small fixture table
# ---------------------------------------------------------------------------

fixture_row : TypeRepr -> Row
fixture_row = |repr| { repr, shape_id: 0 }

expect snake_case("AccessibleArchiveWithFiles") == "accessible_archive_with_files"
expect snake_case("Text") == "text"
expect compare_str("body_rows", "caption") == Before
expect nominal_name("Wire.Block") == Ok("Block")
expect nominal_name("EndOrStart").is_err()
expect ty_decoder({ leaf: Named("Row"), lists: 2 }) == "|v1, p1| Decode.list(v1, p1, |v2, p2| Decode.list(v2, p2, decode_row))"

expect {
	rows = [
		{ repr: RocRecord({ anonymous: False, fields: [{ is_padding: False, name: "width", type_id: 1 }, { is_padding: False, name: "align", type_id: 2 }], name: "Wire.Column" }), shape_id: 0 },
		{ repr: RocU32, shape_id: 1 },
		{ repr: RocTagUnion({ name: "SetOrUnset", tags: [{ name: "Set", payload: [1] }, { name: "Unset", payload: [] }] }), shape_id: 2 },
	]
	build_model(rows) == Ok({ decls: [Record({ name: "Column", fields: [{ name: "align", optional: True, ty: { leaf: Int(U32), lists: 0 } }, { name: "width", optional: False, ty: { leaf: Int(U32), lists: 0 } }] })] })
}

expect {
	rows = [
		{ repr: RocTagUnion({ name: "Wire.Shape", tags: [{ name: "Box", payload: [1] }] }), shape_id: 0 },
		{ repr: RocBox(2), shape_id: 1 },
		fixture_row(RocStr),
	]
	build_model(rows).is_err()
}

expect {
	rows = [
		{ repr: RocRecord({ anonymous: False, fields: [{ is_padding: False, name: "align", type_id: 1 }], name: "Wire.Column" }), shape_id: 0 },
		{ repr: RocTagUnion({ name: "EndOrStart", tags: [{ name: "End", payload: [] }, { name: "Start", payload: [] }] }), shape_id: 1 },
	]
	build_model(rows) == Err("Wire.Column.align: EndOrStart is a structural or non-Wire type; declare it as a nominal type inside Wire")
}

expect {
	rows = [
		{ repr: RocTagUnion({ name: "Wire.Width", tags: [{ name: "Content", payload: [] }, { name: "Share", payload: [1] }] }), shape_id: 0 },
		{ repr: RocU16, shape_id: 1 },
	]
	build_model(rows) == Ok({ decls: [Union({ encoding: Keyed, name: "Width", tags: [{ json: "content", name: "Content", payload: NoPayload }, { json: "share", name: "Share", payload: Value({ leaf: Int(U16), lists: 0 }) }] })] })
}
