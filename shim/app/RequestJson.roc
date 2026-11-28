import parser.JsonValue
import Decode

## The request JSON, parsed by roc-parser's `JsonValue` under the shim's
## three JSON limits.
##
## Parsing is strict RFC 8259, `JsonValue.parse_str`'s default: no comments,
## trailing commas or byte order mark, no lone surrogate in a `\u` escape,
## and a repeated member name is an error although RFC 8259 permits it.
## Numbers keep their exact source text and members their source order.
## The input must be UTF-8, which is checked before parsing.
##
## Every error carries the byte offset of the problem. A JSON error also
## carries the JSON Pointer of the innermost value being parsed there (the
## member itself for a duplicate key), which `pointer_at` reads from the
## input before the offset, only once parsing has failed.
RequestJson := [].{
	## `max_bytes` bounds the input size, `max_depth` the nesting of arrays
	## and objects, and `max_items` the items of one array or the members of
	## one object. The defaults live in `Limits.roc`.
	Limits := { max_bytes : U64, max_depth : U64, max_items : U64 }.{
		is_eq : _
	}

	## `InvalidJson` holds a description of the syntax problem.
	## `Unexpected` is a parser result the shim's options rule out, such as
	## a limit it does not set: a defect, not a problem with the request.
	Problem := [DuplicateKey(Str), InvalidJson(Str), InvalidUtf8, LimitExceeded([Bytes, Depth, Items]), Unexpected(Str)].{
		is_eq : _
	}

	## `offset` is the byte offset of the problem. `path` is the JSON
	## Pointer of the innermost value being parsed there, `""` for the whole
	## input; invalid UTF-8 has none, because it is found before the input is
	## read as JSON.
	Error := { offset : U64, path : [Set(Str), Unset], problem : Problem }.{
		is_eq : _
	}

	parse : List(U8), Limits -> Try(JsonValue, Error)
	parse = |bytes, limits| {
		if bytes.len() > limits.max_bytes {
			return Err({ offset: 0, path: Set(""), problem: LimitExceeded(Bytes) })
		}
		text = match Str.from_utf8(bytes) {
			Ok(valid) => valid
			Err(BadUtf8({ index, .. })) => return Err({ offset: index, path: Unset, problem: InvalidUtf8 })
		}
		JsonValue.parse_str(text, { max_bytes: limits.max_bytes, max_depth: limits.max_depth, max_items: limits.max_items })
			.map_err(|InvalidJsonValue(error)| located(text.to_utf8(), error))
	}

	## The JSON Pointer of the innermost value open at byte `offset` of
	## `bytes`, read from the bytes before it. Those must be the start of a
	## JSON document, as they are when the parser has failed at `offset`.
	pointer_at : List(U8), U64 -> Try(Str, [Unlocated])
	pointer_at = |bytes, offset| {
		var $frames : List(Frame)
		var $frames = List.with_capacity(16)
		var $pos = 0
		while $pos < offset {
			byte = bytes.get($pos) ?? 0
			if byte == '"' {
				end = string_end(bytes, $pos + 1)
				if end >= offset {
					break
				}
				awaiting = match $frames.last() {
					Ok(AwaitingKey) => True
					_ => False
				}
				if awaiting {
					key = decoded_key(bytes, $pos, end)?
					$frames = $frames.drop_last(1).append(AtKey(key))
				}
				$pos = end + 1
			} else {
				if byte == '[' {
					$frames = $frames.append(InArray(0))
				} else if byte == '{' {
					$frames = $frames.append(AwaitingKey)
				} else if byte == ']' or byte == '}' {
					$frames = $frames.drop_last(1)
				} else if byte == ',' {
					next = match $frames.last() {
						Ok(InArray(index)) => Ok(InArray(index + 1))
						Ok(_) => Ok(AwaitingKey)
						Err(_) => Err(Unlocated)
					}
					$frames = $frames.drop_last(1).append(next?)
				}
				$pos = $pos + 1
			}
		}
		var $path = ""
		for frame in $frames {
			$path = match frame {
				InArray(index) => Decode.index($path, index)
				AtKey(key) => Decode.child($path, key)
				AwaitingKey => $path
			}
		}
		Ok($path)
	}
}

## An open array and the index of its current item, or an open object before
## or after the name of its current member.
Frame : [AtKey(Str), AwaitingKey, InArray(U64)]

## The index of the `"` that ends the string whose content starts at `start`,
## or the input length if it does not end.
string_end : List(U8), U64 -> U64
string_end = |bytes, start| {
	var $pos = start
	while $pos < bytes.len() {
		byte = bytes.get($pos) ?? 0
		if byte == '"' {
			return $pos
		}
		$pos = if byte == '\\' $pos + 2 else $pos + 1
	}
	bytes.len()
}

## The member name of the string literal from the `"` at `start` to the `"`
## at `end`, with its escapes decoded.
decoded_key : List(U8), U64, U64 -> Try(Str, [Unlocated])
decoded_key = |bytes, start, end| {
	literal = Str.from_utf8(bytes.sublist({ start, len: end - start + 1 })).map_err(|_| Unlocated)?
	if !literal.contains("\\") {
		return Ok(literal.drop_prefix("\"").drop_suffix("\""))
	}
	match JsonValue.parse_str(literal, {}) {
		Ok(String(key)) => Ok(key)
		_ => Err(Unlocated)
	}
}

located : List(U8), JsonValue.Error -> RequestJson.Error
located = |bytes, error| {
	offset = match error.location {
		Text(position) => position.offset
		_ => return { offset: 0, path: Unset, problem: Unexpected("roc-parser reported a JSON error without a byte offset") }
	}
	problem = classify(error.problem)
	path = match RequestJson.pointer_at(bytes, offset) {
		Ok(open) =>
			match problem {
				DuplicateKey(key) => Set(Decode.child(open, key))
				_ => Set(open)
			}
		Err(Unlocated) => Unset
	}
	{ offset, path, problem }
}

classify : JsonValue.Problem -> RequestJson.Problem
classify = |problem| match problem {
	LimitExceeded({ resource, .. }) =>
		match resource {
			DocumentBytes => LimitExceeded(Bytes)
			Nesting => LimitExceeded(Depth)
			ArrayItems | ObjectMembers => LimitExceeded(Items)
			RecordBytes | StringBytes | NumberCharacters => Unexpected("roc-parser reported a limit the shim does not set")
		}
	DuplicateKey(key) | ConflictingDuplicateKey(key) => DuplicateKey(key)
	InvalidNumber(_) => InvalidJson("invalid number")
	IncompleteUtf8 | InvalidUtf8 => InvalidJson("invalid UTF-8")
	InvalidBom | BomNotAllowed => InvalidJson("a byte order mark is not allowed")
	ExpectedComment | CommentsNotAllowed | UnterminatedComment => InvalidJson("comments are not allowed")
	ExpectedArray => InvalidJson("expected an array")
	ExpectedArrayItem => InvalidJson("expected an array item")
	IncompleteArray => InvalidJson("unterminated array")
	MismatchedDelimiter => InvalidJson("mismatched closing bracket")
	TrailingComma => InvalidJson("trailing comma")
	ExpectedArrayDelimiter => InvalidJson("expected , or ] after an array item")
	ExpectedObjectDelimiter => InvalidJson("expected , or } after an object member")
	InvalidLiteral => InvalidJson("invalid literal; expected true, false or null")
	ExpectedValue => InvalidJson("expected a value")
	UnexpectedContent => InvalidJson("content after the top-level value")
	TopLevelRequired(_) => Unexpected("roc-parser required a top-level shape the shim does not ask for")
	ExpectedStringKey => InvalidJson("expected a string member name")
	ExpectedKeyColon => InvalidJson("expected : after a member name")
	UnterminatedString => InvalidJson("unterminated string")
	InvalidUnicodeEscape => InvalidJson("invalid \\u escape")
	UnpairedSurrogate => InvalidJson("a \\u escape encodes a lone surrogate")
	InvalidEscape => InvalidJson("invalid escape sequence")
	ControlCharacter(_) => InvalidJson("unescaped control character in a string")
	LeadingZero => InvalidJson("a number has a leading zero")
	ExpectedMinusDigit => InvalidJson("expected a digit after -")
	ExpectedFractionDigit => InvalidJson("expected a digit after the decimal point")
	ExpectedExponentDigit => InvalidJson("expected a digit in the exponent")
	NonInteroperableNumber(_) => Unexpected("roc-parser applied an I-JSON number check the shim does not ask for")
}

test_limits : RequestJson.Limits
test_limits = { max_bytes: 1_000_000, max_depth: 64, max_items: 1_000_000 }

parse_text : Str -> Try(JsonValue, RequestJson.Error)
parse_text = |text| RequestJson.parse(text.to_utf8(), test_limits)

## The offset, path and problem of a rejected input.
rejected : Str -> Try(RequestJson.Error, [Accepted])
rejected = |text| match parse_text(text) {
	Ok(_) => Err(Accepted)
	Err(error) => Ok(error)
}

expect parse_text("{\"b\":1,\"a\":[true,null,\"x\\u00e9\"]}") == Ok(Object([{ key: "b", value: Number("1") }, { key: "a", value: Array([Bool(True), Null, String("xé")]) }]))
expect parse_text("-0.5e+3") == Ok(Number("-0.5e+3"))
expect parse_text("123456789012345678901234567890") == Ok(Number("123456789012345678901234567890"))

# Each error has the byte offset and the pointer of the value being parsed.
expect rejected("{\"a\":1,\"a\":2}") == Ok({ offset: 7, path: Set("/a"), problem: DuplicateKey("a") })
expect rejected("{\"a\":[{\"b\":1,\"b\":2}]}") == Ok({ offset: 13, path: Set("/a/0/b"), problem: DuplicateKey("b") })
expect rejected("{\"x/y\":{\"~\":1,\"~\":1}}") == Ok({ offset: 14, path: Set("/x~1y/~0"), problem: DuplicateKey("~") })
expect rejected("{\"\\u0061\":{\"b\":tru}}") == Ok({ offset: 15, path: Set("/a/b"), problem: InvalidJson("invalid literal; expected true, false or null") })
expect rejected("[1,]") == Ok({ offset: 2, path: Set("/0"), problem: InvalidJson("trailing comma") })
expect rejected("[1.]").map_ok(|error| (error.path, error.problem)) == Ok((Set("/0"), InvalidJson("expected a digit after the decimal point")))
expect rejected("{\"a\":\"\\ud800\"}").map_ok(|error| (error.path, error.problem)) == Ok((Set("/a"), InvalidJson("a \\u escape encodes a lone surrogate")))
expect rejected("[\"ab\\x\"]").map_ok(|error| (error.path, error.problem)) == Ok((Set("/0"), InvalidJson("invalid escape sequence")))
expect rejected("{\"schema\":1,").map_ok(|error| error.path) == Ok(Set(""))
expect rejected("").map_ok(|error| (error.offset, error.path)) == Ok((0, Set("")))
expect rejected("01").map_ok(|error| error.path) == Ok(Set(""))
expect rejected("[1] x").map_ok(|error| error.problem) == Ok(InvalidJson("content after the top-level value"))
expect rejected("/* c */ 1").is_ok()
expect rejected("[1,2,]").is_ok()
expect rejected("\"a\nb\"").map_ok(|error| error.problem) == Ok(InvalidJson("unescaped control character in a string"))

# Invalid UTF-8 is found first, with its offset and no path.
expect RequestJson.parse([0x5B, 0x22, 0x61, 0xC3, 0x22, 0x5D], test_limits) == Err({ offset: 3, path: Unset, problem: InvalidUtf8 })
expect RequestJson.parse([0x22, 0xED, 0xA0, 0x80, 0x22], test_limits) == Err({ offset: 1, path: Unset, problem: InvalidUtf8 })
expect RequestJson.parse([0xEF, 0xBB, 0xBF, 0x7B, 0x7D], test_limits).map_err(|error| error.problem) == Err(InvalidJson("a byte order mark is not allowed"))

# Limits: exhaustion and success one above it.
expect RequestJson.parse("[[[]]]".to_utf8(), { ..test_limits, max_depth: 2 }) == Err({ offset: 2, path: Set("/0/0"), problem: LimitExceeded(Depth) })
expect RequestJson.parse("[[[]]]".to_utf8(), { ..test_limits, max_depth: 3 }).is_ok()
expect RequestJson.parse("[1,2,3]".to_utf8(), { ..test_limits, max_items: 2 }) == Err({ offset: 5, path: Set("/2"), problem: LimitExceeded(Items) })
expect RequestJson.parse("[1,2,3]".to_utf8(), { ..test_limits, max_items: 3 }).is_ok()
expect RequestJson.parse("{\"a\":{\"x\":1,\"y\":2}}".to_utf8(), { ..test_limits, max_items: 1 }).map_err(|error| (error.path, error.problem)) == Err((Set("/a"), LimitExceeded(Items)))
expect RequestJson.parse("[]".to_utf8(), { ..test_limits, max_bytes: 1 }) == Err({ offset: 0, path: Set(""), problem: LimitExceeded(Bytes) })
expect RequestJson.parse("[]".to_utf8(), { ..test_limits, max_bytes: 2 }).is_ok()

# The pointer of a position, with escaped member names decoded.
expect RequestJson.pointer_at("{\"a\":[1,{\"b\\\"c\":[".to_utf8(), 17) == Ok("/a/1/b\"c/0")
expect RequestJson.pointer_at("{\"a\":1,\"b\"".to_utf8(), 7) == Ok("")
expect RequestJson.pointer_at("{\"a\":{},\"b\":".to_utf8(), 12) == Ok("/b")
