## A strict JSON (RFC 8259) parser that produces a value tree.
##
## Numbers keep their exact source text, objects keep their members in source
## order, and a duplicate key is an error. Every input ends in a value or an
## `Error` with the byte offset of the problem, never a crash: nesting depth,
## input size and the total number of values are bounded by `Limits`.
##
## The module is not named `Json` because that name is reserved for a Roc
## builtin type.
##
## This is the walking-skeleton parser. Work package 3 replaces its internals
## (duplicate-key detection is linear per key here, so an object with n keys
## costs O(n^2)) and keeps the `Value`, `Member`, `Limits`, `Error` and
## `parse` interface that `Decode.roc` and the generated `WireDecode.roc`
## consume.
JsonTree := [].{
	Value := [Array(List(Value)), Bool(Bool), Null, Number(Str), Object(List(Member)), String(Str)].{
		is_eq : _
	}

	Member := { key : Str, value : Value }.{
		is_eq : _
	}

	## `max_bytes` bounds the input size, `max_depth` the nesting of arrays
	## and objects, and `max_nodes` the total number of values.
	Limits := { max_bytes : U64, max_depth : U64, max_nodes : U64 }

	default_limits : Limits
	default_limits = { max_bytes: 16_777_216, max_depth: 64, max_nodes: 1_000_000 }

	Problem := [
		BytesLimit,
		DepthLimit,
		DuplicateKey(Str),
		InvalidEscape,
		InvalidNumber,
		InvalidUtf8,
		NodesLimit,
		TrailingContent,
		UnexpectedByte,
		UnexpectedEnd,
		UnescapedControl,
	].{
		is_eq : _
	}

	Error := { offset : U64, problem : Problem }.{
		is_eq : _
	}

	parse : List(U8), Limits -> Try(Value, Error)
	parse = |bytes, limits| {
		if bytes.len() > limits.max_bytes {
			return Err({ offset: 0, problem: BytesLimit })
		}
		start = skip_ws(bytes, 0)
		parsed = parse_value(bytes, start, { depth: 0, nodes: 0, limits })?
		end = skip_ws(bytes, parsed.pos)
		if end < bytes.len() {
			Err({ offset: end, problem: TrailingContent })
		} else {
			Ok(parsed.value)
		}
	}
}

State : { depth : U64, nodes : U64, limits : JsonTree.Limits }

Parsed(a) : { value : a, pos : U64, nodes : U64 }

byte_at : List(U8), U64 -> U8
byte_at = |bytes, index| match bytes.get(index) {
	Ok(byte) => byte
	Err(OutOfBounds) => 0
}

is_ws : U8 -> Bool
is_ws = |byte| byte == ' ' or byte == '\t' or byte == '\n' or byte == '\r'

skip_ws : List(U8), U64 -> U64
skip_ws = |bytes, start| {
	var $pos = start
	while $pos < bytes.len() and is_ws(byte_at(bytes, $pos)) {
		$pos = $pos + 1
	}
	$pos
}

fail : U64, JsonTree.Problem -> Try(a, JsonTree.Error)
fail = |offset, problem| Err({ offset, problem })

count_node : State, U64 -> Try(U64, JsonTree.Error)
count_node = |state, pos| {
	nodes = state.nodes + 1
	if nodes > state.limits.max_nodes {
		fail(pos, NodesLimit)
	} else {
		Ok(nodes)
	}
}

parse_value : List(U8), U64, State -> Try(Parsed(JsonTree.Value), JsonTree.Error)
parse_value = |bytes, pos, state| {
	if pos >= bytes.len() {
		return fail(pos, UnexpectedEnd)
	}
	nodes = count_node(state, pos)?
	byte = byte_at(bytes, pos)
	if byte == '{' {
		parse_object(bytes, pos, { ..state, nodes })
	} else if byte == '[' {
		parse_array(bytes, pos, { ..state, nodes })
	} else if byte == '"' {
		parsed = parse_string(bytes, pos)?
		Ok({ value: String(parsed.value), pos: parsed.pos, nodes })
	} else if byte == '-' or (byte >= '0' and byte <= '9') {
		end = scan_number(bytes, pos)?
		text = utf8_slice(bytes, pos, end)?
		Ok({ value: Number(text), pos: end, nodes })
	} else if keyword_at(bytes, pos, "true") {
		Ok({ value: Bool(True), pos: pos + 4, nodes })
	} else if keyword_at(bytes, pos, "false") {
		Ok({ value: Bool(False), pos: pos + 5, nodes })
	} else if keyword_at(bytes, pos, "null") {
		Ok({ value: Null, pos: pos + 4, nodes })
	} else {
		fail(pos, UnexpectedByte)
	}
}

keyword_at : List(U8), U64, Str -> Bool
keyword_at = |bytes, pos, keyword| {
	word = keyword.to_utf8()
	bytes.sublist({ start: pos, len: word.len() }) == word
}

enter : State, U64 -> Try(State, JsonTree.Error)
enter = |state, pos| {
	depth = state.depth + 1
	if depth > state.limits.max_depth {
		fail(pos, DepthLimit)
	} else {
		Ok({ ..state, depth })
	}
}

parse_array : List(U8), U64, State -> Try(Parsed(JsonTree.Value), JsonTree.Error)
parse_array = |bytes, open, outer| {
	inner = enter(outer, open)?
	var $items = []
	var $nodes = inner.nodes
	var $pos = skip_ws(bytes, open + 1)
	if byte_at(bytes, $pos) == ']' and $pos < bytes.len() {
		return Ok({ value: Array($items), pos: $pos + 1, nodes: $nodes })
	}
	while True {
		parsed = parse_value(bytes, $pos, { ..inner, nodes: $nodes })?
		$items = $items.append(parsed.value)
		$nodes = parsed.nodes
		$pos = skip_ws(bytes, parsed.pos)
		if $pos >= bytes.len() {
			return fail($pos, UnexpectedEnd)
		}
		byte = byte_at(bytes, $pos)
		if byte == ']' {
			return Ok({ value: Array($items), pos: $pos + 1, nodes: $nodes })
		}
		if byte != ',' {
			return fail($pos, UnexpectedByte)
		}
		$pos = skip_ws(bytes, $pos + 1)
	}
}

has_key : List(JsonTree.Member), Str -> Bool
has_key = |members, key| {
	for member in members {
		if member.key == key {
			return True
		}
	}
	False
}

parse_object : List(U8), U64, State -> Try(Parsed(JsonTree.Value), JsonTree.Error)
parse_object = |bytes, open, outer| {
	inner = enter(outer, open)?
	var $members = []
	var $nodes = inner.nodes
	var $pos = skip_ws(bytes, open + 1)
	if byte_at(bytes, $pos) == '}' and $pos < bytes.len() {
		return Ok({ value: Object($members), pos: $pos + 1, nodes: $nodes })
	}
	while True {
		if $pos >= bytes.len() {
			return fail($pos, UnexpectedEnd)
		}
		if byte_at(bytes, $pos) != '"' {
			return fail($pos, UnexpectedByte)
		}
		key_start = $pos
		key = parse_string(bytes, $pos)?
		if has_key($members, key.value) {
			return fail(key_start, DuplicateKey(key.value))
		}
		colon = skip_ws(bytes, key.pos)
		if colon >= bytes.len() {
			return fail(colon, UnexpectedEnd)
		}
		if byte_at(bytes, colon) != ':' {
			return fail(colon, UnexpectedByte)
		}
		parsed = parse_value(bytes, skip_ws(bytes, colon + 1), { ..inner, nodes: $nodes })?
		$members = $members.append({ key: key.value, value: parsed.value })
		$nodes = parsed.nodes
		$pos = skip_ws(bytes, parsed.pos)
		if $pos >= bytes.len() {
			return fail($pos, UnexpectedEnd)
		}
		byte = byte_at(bytes, $pos)
		if byte == '}' {
			return Ok({ value: Object($members), pos: $pos + 1, nodes: $nodes })
		}
		if byte != ',' {
			return fail($pos, UnexpectedByte)
		}
		$pos = skip_ws(bytes, $pos + 1)
	}
}

utf8_slice : List(U8), U64, U64 -> Try(Str, JsonTree.Error)
utf8_slice = |bytes, start, end| match Str.from_utf8(bytes.sublist({ start, len: end - start })) {
	Ok(text) => Ok(text)
	Err(BadUtf8({ index, problem: _ })) => fail(start + index, InvalidUtf8)
}

is_digit : U8 -> Bool
is_digit = |byte| byte >= '0' and byte <= '9'

skip_digits : List(U8), U64 -> U64
skip_digits = |bytes, start| {
	var $pos = start
	while $pos < bytes.len() and is_digit(byte_at(bytes, $pos)) {
		$pos = $pos + 1
	}
	$pos
}

## The end of the number that starts at `start`, following the RFC 8259
## grammar exactly: no leading zeros, no leading `+`, digits on both sides of
## a decimal point.
scan_number : List(U8), U64 -> Try(U64, JsonTree.Error)
scan_number = |bytes, start| {
	var $pos = start
	if byte_at(bytes, $pos) == '-' {
		$pos = $pos + 1
	}
	if $pos >= bytes.len() or !is_digit(byte_at(bytes, $pos)) {
		return fail($pos, InvalidNumber)
	}
	$pos = if byte_at(bytes, $pos) == '0' {
		$pos + 1
	} else {
		skip_digits(bytes, $pos)
	}
	if $pos < bytes.len() and byte_at(bytes, $pos) == '.' {
		digits = $pos + 1
		$pos = skip_digits(bytes, digits)
		if $pos == digits {
			return fail($pos, InvalidNumber)
		}
	}
	if $pos < bytes.len() and (byte_at(bytes, $pos) == 'e' or byte_at(bytes, $pos) == 'E') {
		$pos = $pos + 1
		if $pos < bytes.len() and (byte_at(bytes, $pos) == '+' or byte_at(bytes, $pos) == '-') {
			$pos = $pos + 1
		}
		digits = $pos
		$pos = skip_digits(bytes, digits)
		if $pos == digits {
			return fail($pos, InvalidNumber)
		}
	}
	Ok($pos)
}

hex_value : U8 -> Try(U32, [NotHex])
hex_value = |byte|
	if byte >= '0' and byte <= '9' {
		Ok((byte - '0').to_u32())
	} else if byte >= 'a' and byte <= 'f' {
		Ok((byte - 'a' + 10).to_u32())
	} else if byte >= 'A' and byte <= 'F' {
		Ok((byte - 'A' + 10).to_u32())
	} else {
		Err(NotHex)
	}

## The four hex digits of a `\u` escape whose `u` is at `pos - 1`.
hex4 : List(U8), U64 -> Try(U32, JsonTree.Error)
hex4 = |bytes, pos| {
	if pos + 4 > bytes.len() {
		return fail(pos, UnexpectedEnd)
	}
	var $value = 0
	var $index = 0
	while $index < 4 {
		digit = match hex_value(byte_at(bytes, pos + $index)) {
			Ok(value) => value
			Err(NotHex) => return fail(pos + $index, InvalidEscape)
		}
		$value = $value * 16 + digit
		$index = $index + 1
	}
	Ok($value)
}

append_scalar : List(U8), U32 -> List(U8)
append_scalar = |output, scalar|
	if scalar < 0x80 {
		output.append(scalar.to_u8_wrap())
	} else if scalar < 0x800 {
		output
			.append((0xC0 + scalar.shr_zf_wrap(6)).to_u8_wrap())
			.append((0x80 + scalar.bitwise_and(0x3F)).to_u8_wrap())
	} else if scalar < 0x10000 {
		output
			.append((0xE0 + scalar.shr_zf_wrap(12)).to_u8_wrap())
			.append((0x80 + scalar.shr_zf_wrap(6).bitwise_and(0x3F)).to_u8_wrap())
			.append((0x80 + scalar.bitwise_and(0x3F)).to_u8_wrap())
	} else {
		output
			.append((0xF0 + scalar.shr_zf_wrap(18)).to_u8_wrap())
			.append((0x80 + scalar.shr_zf_wrap(12).bitwise_and(0x3F)).to_u8_wrap())
			.append((0x80 + scalar.shr_zf_wrap(6).bitwise_and(0x3F)).to_u8_wrap())
			.append((0x80 + scalar.bitwise_and(0x3F)).to_u8_wrap())
	}

simple_escape : U8 -> Try(U8, [NotSimple])
simple_escape = |byte|
	if byte == '"' {
		Ok('"')
	} else if byte == '\\' {
		Ok('\\')
	} else if byte == '/' {
		Ok('/')
	} else if byte == 'b' {
		Ok(8)
	} else if byte == 'f' {
		Ok(12)
	} else if byte == 'n' {
		Ok('\n')
	} else if byte == 'r' {
		Ok('\r')
	} else if byte == 't' {
		Ok('\t')
	} else {
		Err(NotSimple)
	}

## The string whose opening quote is at `open`. A string without escapes is
## validated in place; one with escapes is decoded into a fresh buffer.
parse_string : List(U8), U64 -> Try(Parsed(Str), JsonTree.Error)
parse_string = |bytes, open| {
	start = open + 1
	var $pos = start
	while $pos < bytes.len() {
		byte = byte_at(bytes, $pos)
		if byte == '"' {
			text = utf8_slice(bytes, start, $pos)?
			return Ok({ value: text, pos: $pos + 1, nodes: 0 })
		}
		if byte == '\\' {
			return parse_escaped_string(bytes, start, $pos)
		}
		if byte < 0x20 {
			return fail($pos, UnescapedControl)
		}
		$pos = $pos + 1
	}
	fail($pos, UnexpectedEnd)
}

parse_escaped_string : List(U8), U64, U64 -> Try(Parsed(Str), JsonTree.Error)
parse_escaped_string = |bytes, start, first_escape| {
	var $buffer = List.with_capacity(first_escape - start + 16).append_sublist(bytes, { start, len: first_escape - start })
	var $pos = first_escape
	while $pos < bytes.len() {
		byte = byte_at(bytes, $pos)
		if byte == '"' {
			text = match Str.from_utf8($buffer) {
				Ok(decoded) => decoded
				Err(BadUtf8(_)) => return fail(start, InvalidUtf8)
			}
			return Ok({ value: text, pos: $pos + 1, nodes: 0 })
		}
		if byte < 0x20 {
			return fail($pos, UnescapedControl)
		}
		if byte != '\\' {
			$buffer = $buffer.append(byte)
			$pos = $pos + 1
		} else {
			if $pos + 1 >= bytes.len() {
				return fail($pos, UnexpectedEnd)
			}
			escape = byte_at(bytes, $pos + 1)
			if escape == 'u' {
				high = hex4(bytes, $pos + 2)?
				if high >= 0xDC00 and high <= 0xDFFF {
					return fail($pos, InvalidEscape)
				}
				if high >= 0xD800 and high <= 0xDBFF {
					if byte_at(bytes, $pos + 6) != '\\' or byte_at(bytes, $pos + 7) != 'u' {
						return fail($pos, InvalidEscape)
					}
					low = hex4(bytes, $pos + 8)?
					if low < 0xDC00 or low > 0xDFFF {
						return fail($pos + 6, InvalidEscape)
					}
					scalar = 0x10000 + (high - 0xD800) * 0x400 + (low - 0xDC00)
					$buffer = append_scalar($buffer, scalar)
					$pos = $pos + 12
				} else {
					$buffer = append_scalar($buffer, high)
					$pos = $pos + 6
				}
			} else {
				decoded = match simple_escape(escape) {
					Ok(value) => value
					Err(NotSimple) => return fail($pos, InvalidEscape)
				}
				$buffer = $buffer.append(decoded)
				$pos = $pos + 2
			}
		}
	}
	fail($pos, UnexpectedEnd)
}

parse_default : Str -> Try(JsonTree.Value, JsonTree.Error)
parse_default = |text| JsonTree.parse(text.to_utf8(), JsonTree.default_limits)

expect parse_default("  null ") == Ok(Null)
expect parse_default("[true,false]") == Ok(Array([Bool(True), Bool(False)]))
expect parse_default("-0.5e+3") == Ok(Number("-0.5e+3"))
expect parse_default("{\"a\":\"x\\u00e9\\ud83d\\ude00\"}") == Ok(Object([{ key: "a", value: String("xé😀") }]))
expect parse_default("{\"a\":1,\"a\":2}") == Err({ offset: 7, problem: DuplicateKey("a") })
expect parse_default("01") == Err({ offset: 1, problem: TrailingContent })
expect parse_default("[1,]") == Err({ offset: 3, problem: UnexpectedByte })
expect parse_default("\"a\nb\"") == Err({ offset: 2, problem: UnescapedControl })
expect JsonTree.parse("[[[]]]".to_utf8(), { ..JsonTree.default_limits, max_depth: 2 }) == Err({ offset: 2, problem: DepthLimit })
expect JsonTree.parse("[1,2]".to_utf8(), { ..JsonTree.default_limits, max_nodes: 2 }) == Err({ offset: 3, problem: NodesLimit })
expect JsonTree.parse("[]".to_utf8(), { ..JsonTree.default_limits, max_bytes: 1 }) == Err({ offset: 0, problem: BytesLimit })
