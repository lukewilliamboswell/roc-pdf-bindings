import JsonTree

## The runtime the generated `WireDecode.roc` is written against: shape
## checks over a `JsonTree.Value`, each reporting the first problem with its
## JSON Pointer path and a `wire.*` feature name.
##
## The glue spec decides which helper each wire type uses (see
## `glue/BindingsGlue.roc`); this module holds no knowledge of the wire
## types themselves.
Decode := [].{
	## `feature` is a stable `wire.*` name; `path` is a JSON Pointer into the
	## request (RFC 6901), the empty string for the whole document.
	Error := { feature : Str, message : Str, path : Str }.{
		is_eq : _
	}

	## The path of member `key` under `path`, escaping `~` and `/` as RFC 6901
	## requires.
	child : Str, Str -> Str
	child = |path, key| {
		escaped = if key.contains("~") or key.contains("/") {
			Str.join_with(Str.join_with(key.split_on("~"), "~0").split_on("/"), "~1")
		} else {
			key
		}
		"${path}/${escaped}"
	}

	index : Str, U64 -> Str
	index = |path, position| "${path}/${position.to_str()}"

	wrong_type : Str, Str -> Error
	wrong_type = |path, expected| { feature: "wire.wrong_type", message: "expected ${expected}", path }

	## The members of an object.
	members : JsonTree.Value, Str -> Try(List(JsonTree.Member), Error)
	members = |value, path| match value {
		Object(found) => Ok(found)
		_ => Err(Decode.wrong_type(path, "an object"))
	}

	## Checks that every key of an object is in `allowed`.
	only : List(JsonTree.Member), Str, List(Str) -> Try({}, Error)
	only = |found, path, allowed| {
		for member in found {
			if !allowed.contains(member.key) {
				return Err({ feature: "wire.unknown_field", message: "unknown field \"${member.key}\"", path: Decode.child(path, member.key) })
			}
		}
		Ok({})
	}

	lookup : List(JsonTree.Member), Str -> Try(JsonTree.Value, [Missing])
	lookup = |found, key| {
		for member in found {
			if member.key == key {
				return Ok(member.value)
			}
		}
		Err(Missing)
	}

	required : List(JsonTree.Member), Str, Str, (JsonTree.Value, Str -> Try(a, Error)) -> Try(a, Error)
	required = |found, path, key, decode| match Decode.lookup(found, key) {
		Ok(value) => decode(value, Decode.child(path, key))
		Err(Missing) => Err({ feature: "wire.missing_field", message: "missing required field \"${key}\"", path })
	}

	## A field of type `[Set(T), Unset]`: absent is `Unset`.
	optional : List(JsonTree.Member), Str, Str, (JsonTree.Value, Str -> Try(a, Error)) -> Try([Set(a), Unset], Error)
	optional = |found, path, key, decode| match Decode.lookup(found, key) {
		Ok(value) => Ok(Set(decode(value, Decode.child(path, key))?))
		Err(Missing) => Ok(Unset)
	}

	list : JsonTree.Value, Str, (JsonTree.Value, Str -> Try(a, Error)) -> Try(List(a), Error)
	list = |value, path, decode| match value {
		Array(items) => {
			var $decoded = List.with_capacity(items.len())
			var $position = 0
			for item in items {
				next = decode(item, Decode.index(path, $position))?
				$decoded = $decoded.append(next)
				$position = $position + 1
			}
			Ok($decoded)
		}
		_ => Err(Decode.wrong_type(path, "an array"))
	}

	str : JsonTree.Value, Str -> Try(Str, Error)
	str = |value, path| match value {
		String(text) => Ok(text)
		_ => Err(Decode.wrong_type(path, "a string"))
	}

	bool : JsonTree.Value, Str -> Try(Bool, Error)
	bool = |value, path| match value {
		Bool(flag) => Ok(flag)
		_ => Err(Decode.wrong_type(path, "a boolean"))
	}

	## The text of an integer: JSON number syntax without a fraction or an
	## exponent. A negative sign is left for the caller's range check.
	integer_text : JsonTree.Value, Str -> Try(Str, Error)
	integer_text = |value, path| match value {
		Number(text) =>
			if text.contains(".") or text.contains("e") or text.contains("E") {
				Err({ feature: "wire.wrong_type", message: "expected an integer, found ${text}", path })
			} else {
				Ok(text)
			}
		_ => Err(Decode.wrong_type(path, "an integer"))
	}

	out_of_range : Str, Str, Str -> Error
	out_of_range = |path, text, range| { feature: "wire.number_out_of_range", message: "${text} is outside ${range}", path }

	u8 : JsonTree.Value, Str -> Try(U8, Error)
	u8 = |value, path| {
		text = Decode.integer_text(value, path)?
		U8.from_str(text).map_err(|_| Decode.out_of_range(path, text, "0 to 255"))
	}

	u16 : JsonTree.Value, Str -> Try(U16, Error)
	u16 = |value, path| {
		text = Decode.integer_text(value, path)?
		U16.from_str(text).map_err(|_| Decode.out_of_range(path, text, "0 to 65535"))
	}

	u32 : JsonTree.Value, Str -> Try(U32, Error)
	u32 = |value, path| {
		text = Decode.integer_text(value, path)?
		U32.from_str(text).map_err(|_| Decode.out_of_range(path, text, "0 to 4294967295"))
	}

	u64 : JsonTree.Value, Str -> Try(U64, Error)
	u64 = |value, path| {
		text = Decode.integer_text(value, path)?
		U64.from_str(text).map_err(|_| Decode.out_of_range(path, text, "0 to 18446744073709551615"))
	}

	i8 : JsonTree.Value, Str -> Try(I8, Error)
	i8 = |value, path| {
		text = Decode.integer_text(value, path)?
		I8.from_str(text).map_err(|_| Decode.out_of_range(path, text, "-128 to 127"))
	}

	i16 : JsonTree.Value, Str -> Try(I16, Error)
	i16 = |value, path| {
		text = Decode.integer_text(value, path)?
		I16.from_str(text).map_err(|_| Decode.out_of_range(path, text, "-32768 to 32767"))
	}

	i32 : JsonTree.Value, Str -> Try(I32, Error)
	i32 = |value, path| {
		text = Decode.integer_text(value, path)?
		I32.from_str(text).map_err(|_| Decode.out_of_range(path, text, "-2147483648 to 2147483647"))
	}

	i64 : JsonTree.Value, Str -> Try(I64, Error)
	i64 = |value, path| {
		text = Decode.integer_text(value, path)?
		I64.from_str(text).map_err(|_| Decode.out_of_range(path, text, "-9223372036854775808 to 9223372036854775807"))
	}

	unknown_tag : Str, Str -> Error
	unknown_tag = |path, tag| { feature: "wire.unknown_tag", message: "unknown tag \"${tag}\"", path }

	## A payload-free tag, encoded as its snake_case name.
	enum_name : JsonTree.Value, Str -> Try(Str, Error)
	enum_name = |value, path| match value {
		String(name) => Ok(name)
		_ => Err(Decode.wrong_type(path, "a string tag"))
	}

	## The `type` field of a union whose tags carry records.
	type_name : List(JsonTree.Member), Str -> Try(Str, Error)
	type_name = |found, path| Decode.required(found, path, "type", Decode.str)

	## A tag of a union that mixes scalar payloads and payload-free tags: a
	## single-key object `{ "tag": payload }` or a bare string `"tag"`.
	Keyed : [Bare(Str), Keyed(Str, JsonTree.Value)]

	keyed : JsonTree.Value, Str -> Try(Keyed, Error)
	keyed = |value, path| match value {
		String(name) => Ok(Bare(name))
		Object(found) => match found {
			[member] => Ok(Keyed(member.key, member.value))
			_ => Err(Decode.wrong_type(path, "an object with exactly one key"))
		}
		_ => Err(Decode.wrong_type(path, "a string tag or an object with exactly one key"))
	}
}

expect Decode.child("/a", "b~/c") == "/a/b~0~1c"
expect Decode.u8(Number("255"), "/x") == Ok(255)
expect Decode.u8(Number("256"), "/x") == Err({ feature: "wire.number_out_of_range", message: "256 is outside 0 to 255", path: "/x" })
expect Decode.u8(Number("-1"), "/x").is_err()
expect Decode.u32(Number("1.0"), "/x").is_err()
expect Decode.only([{ key: "z", value: Null }], "", ["a"]) == Err({ feature: "wire.unknown_field", message: "unknown field \"z\"", path: "/z" })
expect Decode.required([], "/d", "title", Decode.str) == Err({ feature: "wire.missing_field", message: "missing required field \"title\"", path: "/d" })
expect Decode.list(Array([Number("1"), String("x")]), "/l", Decode.u16) == Err({ feature: "wire.wrong_type", message: "expected an integer", path: "/l/1" })
expect Decode.u8(Number("-0"), "/x") == Ok(0)
expect Decode.i8(Number("-128"), "/x") == Ok(-128)
