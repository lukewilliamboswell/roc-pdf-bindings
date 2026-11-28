## A strict JSON (RFC 8259) parser that produces a value tree.
##
## Numbers keep their exact source text, objects keep their members in source
## order, and a duplicate key is an error. Input must be UTF-8 without a byte
## order mark, and a `\u` escape must not encode a lone surrogate. Every input
## ends in a value or an `Error` with the byte offset of the problem, never a
## crash: input size, nesting depth and the total number of values are
## bounded by `Limits`.
##
## Work is linear in the input size. Each byte is scanned a bounded number of
## times, and duplicate keys are found with a linear scan in objects of up to
## `small_object` members and with a hash set beyond that. `parse_measured`
## reports a deterministic work count, which the scaling tests below bound by
## a constant multiple of the input size.
##
## The module is not named `Json` because that name is reserved for a Roc
## builtin type.
JsonTree := [].{
	Value := [Array(List(Value)), Bool(Bool), Null, Number(Str), Object(List(Member)), String(Str)].{
		is_eq : _
	}

	Member := { key : Str, value : Value }.{
		is_eq : _
	}

	## `max_bytes` bounds the input size, `max_depth` the nesting of arrays
	## and objects, and `max_nodes` the total number of values. The defaults
	## live in `Limits.roc`.
	Limits := { max_bytes : U64, max_depth : U64, max_nodes : U64 }.{
		is_eq : _
	}

	Problem := [
		BytesLimit,
		DepthLimit,
		DuplicateKey(Str),
		InvalidEscape,
		InvalidNumber,
		InvalidUtf8,
		LoneSurrogate,
		NodesLimit,
		TrailingContent,
		UnexpectedByte,
		UnexpectedEnd,
		UnescapedControl,
	].{
		is_eq : _
	}

	## `offset` is the byte offset into the input where the problem starts,
	## and `path` the JSON Pointer (RFC 6901) of the innermost value being
	## parsed there: the member itself for a duplicate key, and `""` for the
	## whole input.
	Error := { offset : U64, path : Str, problem : Problem }.{
		is_eq : _
	}

	parse : List(U8), Limits -> Try(Value, Error)
	parse = |bytes, limits| {
		measured = JsonTree.parse_measured(bytes, limits)?
		Ok(measured.value)
	}

	## `parse`, also returning the parser's deterministic work count: one unit
	## per byte scanned, per value, per member and per key comparison or hash
	## set operation in the duplicate-key check.
	parse_measured : List(U8), Limits -> Try({ value : Value, work : U64 }, Error)
	parse_measured = |bytes, limits| {
		if bytes.len() > limits.max_bytes {
			return fail(0, BytesLimit)
		}
		start = skip_ws(bytes, 0)
		parsed = parse_value(bytes, start, { depth: 0, nodes: 0, work: start, limits })?
		end = skip_ws(bytes, parsed.pos)
		if end < bytes.len() {
			fail(end, TrailingContent)
		} else {
			Ok({ value: parsed.value, work: parsed.work + (end - parsed.pos) })
		}
	}
}

## Objects with at most this many members find duplicate keys by comparing
## each new key with the earlier ones; larger objects use a hash set, built
## once when the object reaches this size.
small_object : U64
small_object = 8

State : { depth : U64, nodes : U64, work : U64, limits : JsonTree.Limits }

Parsed(a) : { value : a, pos : U64, nodes : U64, work : U64 }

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
fail = |offset, problem| Err({ offset, path: "", problem })

## `error`, which arose inside the child `token` of the value being parsed.
## Paths are built only on the way out of a failed parse.
inside : JsonTree.Error, Str -> JsonTree.Error
inside = |error, token| { ..error, path: "/${token}${error.path}" }

## A member name as a JSON Pointer reference token: `~` as `~0`, `/` as `~1`.
pointer_token : Str -> Str
pointer_token = |key|
	if key.contains("~") or key.contains("/") {
		Str.join_with(Str.join_with(key.split_on("~"), "~0").split_on("/"), "~1")
	} else {
		key
	}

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
	work = state.work + 1
	byte = byte_at(bytes, pos)
	if byte == '{' {
		parse_object(bytes, pos, { ..state, nodes, work })
	} else if byte == '[' {
		parse_array(bytes, pos, { ..state, nodes, work })
	} else if byte == '"' {
		parsed = parse_string(bytes, pos)?
		Ok({ value: String(parsed.value), pos: parsed.pos, nodes, work: work + parsed.work })
	} else if byte == '-' or (byte >= '0' and byte <= '9') {
		end = scan_number(bytes, pos)?
		text = utf8_slice(bytes, pos, end)?
		Ok({ value: Number(text), pos: end, nodes, work: work + (end - pos) })
	} else if keyword_at(bytes, pos, "true") {
		Ok({ value: Bool(True), pos: pos + 4, nodes, work: work + 4 })
	} else if keyword_at(bytes, pos, "false") {
		Ok({ value: Bool(False), pos: pos + 5, nodes, work: work + 5 })
	} else if keyword_at(bytes, pos, "null") {
		Ok({ value: Null, pos: pos + 4, nodes, work: work + 4 })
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
	var $work = inner.work + ($pos - open)
	if byte_at(bytes, $pos) == ']' and $pos < bytes.len() {
		return Ok({ value: Array($items), pos: $pos + 1, nodes: $nodes, work: $work + 1 })
	}
	while True {
		position = $items.len()
		parsed = parse_value(bytes, $pos, { ..inner, nodes: $nodes, work: $work }).map_err(|error| inside(error, position.to_str()))?
		$items = $items.append(parsed.value)
		$nodes = parsed.nodes
		$pos = skip_ws(bytes, parsed.pos)
		$work = parsed.work + ($pos - parsed.pos) + 1
		if $pos >= bytes.len() {
			return fail($pos, UnexpectedEnd)
		}
		byte = byte_at(bytes, $pos)
		if byte == ']' {
			return Ok({ value: Array($items), pos: $pos + 1, nodes: $nodes, work: $work })
		}
		if byte != ',' {
			return fail($pos, UnexpectedByte)
		}
		after = skip_ws(bytes, $pos + 1)
		$work = $work + (after - $pos)
		$pos = after
	}
}

## Whether `key` is among the first `members`; used while an object is small.
has_key : List(JsonTree.Member), Str -> Bool
has_key = |members, key| {
	for member in members {
		if member.key == key {
			return True
		}
	}
	False
}

## The keys of `members` plus `key`, as a hash set.
key_set : List(JsonTree.Member), Str -> Set(Str)
key_set = |members, key| {
	var $keys = Set.with_capacity(2 * small_object)
	for member in members {
		$keys = $keys.insert(member.key)
	}
	$keys.insert(key)
}

## Records `key`, the object's member number `count` (counting from 0), in
## the key set once the object has outgrown the linear scan.
remember : Set(Str), List(JsonTree.Member), Str, U64 -> Set(Str)
remember = |keys, members, key, count|
	if count + 1 < small_object {
		keys
	} else if count + 1 == small_object {
		key_set(members, key)
	} else {
		keys.insert(key)
	}

## Whether `key` repeats one of the object's `count` earlier keys, and the work
## the check took.
is_duplicate : Set(Str), List(JsonTree.Member), Str, U64 -> Bool
is_duplicate = |keys, members, key, count|
	if count < small_object {
		has_key(members, key)
	} else {
		keys.contains(key)
	}

## The work of one duplicate-key check: one comparison per earlier member
## while the object is small, and one hash set operation after that, with
## one more per member when the set is built.
duplicate_work : U64 -> U64
duplicate_work = |count|
	if count < small_object {
		count + if count + 1 == small_object small_object else 0
	} else {
		2
	}

parse_object : List(U8), U64, State -> Try(Parsed(JsonTree.Value), JsonTree.Error)
parse_object = |bytes, open, outer| {
	inner = enter(outer, open)?
	var $members = []
	var $keys = Set.empty()
	var $nodes = inner.nodes
	var $pos = skip_ws(bytes, open + 1)
	var $work = inner.work + ($pos - open)
	if byte_at(bytes, $pos) == '}' and $pos < bytes.len() {
		return Ok({ value: Object($members), pos: $pos + 1, nodes: $nodes, work: $work + 1 })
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
		count = $members.len()
		if is_duplicate($keys, $members, key.value, count) {
			return Err({ offset: key_start, path: "/${pointer_token(key.value)}", problem: DuplicateKey(key.value) })
		}
		$keys = remember($keys, $members, key.value, count)
		colon = skip_ws(bytes, key.pos)
		if colon >= bytes.len() {
			return fail(colon, UnexpectedEnd)
		}
		if byte_at(bytes, colon) != ':' {
			return fail(colon, UnexpectedByte)
		}
		value_start = skip_ws(bytes, colon + 1)
		work = $work + key.work + duplicate_work(count) + (value_start - key.pos)
		name = key.value
		parsed = parse_value(bytes, value_start, { ..inner, nodes: $nodes, work }).map_err(|error| inside(error, pointer_token(name)))?
		$members = $members.append({ key: key.value, value: parsed.value })
		$nodes = parsed.nodes
		$pos = skip_ws(bytes, parsed.pos)
		$work = parsed.work + ($pos - parsed.pos) + 1
		if $pos >= bytes.len() {
			return fail($pos, UnexpectedEnd)
		}
		byte = byte_at(bytes, $pos)
		if byte == '}' {
			return Ok({ value: Object($members), pos: $pos + 1, nodes: $nodes, work: $work })
		}
		if byte != ',' {
			return fail($pos, UnexpectedByte)
		}
		after = skip_ws(bytes, $pos + 1)
		$work = $work + (after - $pos)
		$pos = after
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

## The four hex digits of a `\u` escape whose `u` is at `pos - 1`. The string
## is already known to end with a quote after `pos`, so a missing digit is an
## invalid escape rather than the end of input.
hex4 : List(U8), U64 -> Try(U32, JsonTree.Error)
hex4 = |bytes, pos| {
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

## The string whose opening quote is at `open`. The first pass finds the
## closing quote, rejects raw control characters and validates the raw bytes
## as UTF-8, so an error names the exact offending byte. A string without
## escapes is then a view of the input; one with escapes is decoded into a
## fresh buffer by a second pass.
parse_string : List(U8), U64 -> Try(Parsed(Str), JsonTree.Error)
parse_string = |bytes, open| {
	start = open + 1
	var $pos = start
	var $escaped = False
	while $pos < bytes.len() {
		byte = byte_at(bytes, $pos)
		if byte == '"' {
			raw = utf8_slice(bytes, start, $pos)?
			end = $pos
			work = end - start + 2
			if !$escaped {
				return Ok({ value: raw, pos: end + 1, nodes: 0, work })
			}
			text = decode_escapes(bytes, start, end)?
			return Ok({ value: text, pos: end + 1, nodes: 0, work: work + (end - start) })
		}
		if byte < 0x20 {
			return fail($pos, UnescapedControl)
		}
		if byte == '\\' {
			$escaped = True
			if $pos + 1 < bytes.len() and byte_at(bytes, $pos + 1) < 0x20 {
				return fail($pos + 1, UnescapedControl)
			}
			$pos = $pos + 2
		} else {
			$pos = $pos + 1
		}
	}
	fail(bytes.len(), UnexpectedEnd)
}

## Decodes the escapes of the string body `start` to `end` (exclusive), whose
## raw bytes are valid UTF-8 and whose escapes are known to stay inside it.
decode_escapes : List(U8), U64, U64 -> Try(Str, JsonTree.Error)
decode_escapes = |bytes, start, end| {
	var $buffer = List.with_capacity(end - start)
	var $pos = start
	while $pos < end {
		byte = byte_at(bytes, $pos)
		if byte != '\\' {
			$buffer = $buffer.append(byte)
			$pos = $pos + 1
		} else {
			escape = byte_at(bytes, $pos + 1)
			if escape == 'u' {
				high = hex4(bytes, $pos + 2)?
				if high >= 0xDC00 and high <= 0xDFFF {
					return fail($pos, LoneSurrogate)
				}
				if high >= 0xD800 and high <= 0xDBFF {
					if byte_at(bytes, $pos + 6) != '\\' or byte_at(bytes, $pos + 7) != 'u' {
						return fail($pos, LoneSurrogate)
					}
					low = hex4(bytes, $pos + 8)?
					if low < 0xDC00 or low > 0xDFFF {
						return fail($pos, LoneSurrogate)
					}
					$buffer = append_scalar($buffer, 0x10000 + (high - 0xD800) * 0x400 + (low - 0xDC00))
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
	# Unreachable: the raw bytes were valid UTF-8, an escape is ASCII, and a
	# decoded escape is a whole scalar value.
	Str.from_utf8($buffer).map_err(|_| { offset: start, path: "", problem: InvalidUtf8 })
}

test_limits : JsonTree.Limits
test_limits = { max_bytes: 1_000_000, max_depth: 64, max_nodes: 1_000_000 }

parse_text : Str -> Try(JsonTree.Value, JsonTree.Error)
parse_text = |text| JsonTree.parse(text.to_utf8(), test_limits)

problem_at : Str -> Try(U64, [Accepted])
problem_at = |text| match parse_text(text) {
	Ok(_) => Err(Accepted)
	Err(error) => Ok(error.offset)
}

expect parse_text("  null ") == Ok(Null)
expect parse_text("[true,false]") == Ok(Array([Bool(True), Bool(False)]))
expect parse_text("-0.5e+3") == Ok(Number("-0.5e+3"))
expect parse_text("123456789012345678901234567890") == Ok(Number("123456789012345678901234567890"))
expect parse_text("{\"a\":\"x\\u00e9\\ud83d\\ude00\"}") == Ok(Object([{ key: "a", value: String("xé😀") }]))
expect parse_text("\"\\\"\\\\\\/\\b\\f\\n\\r\\t\"") == Ok(String("\"\\/\u(8)\u(c)\n\r\t"))
expect parse_text("\"a\\u0000b\"") == Ok(String("a\u(0)b"))
expect parse_text("{\"b\":1,\"a\":2}") == Ok(Object([{ key: "b", value: Number("1") }, { key: "a", value: Number("2") }]))

# Errors carry the offset of the offending byte.
expect parse_text("{\"a\":1,\"a\":2}") == Err({ offset: 7, path: "/a", problem: DuplicateKey("a") })
expect parse_text("01") == Err({ offset: 1, path: "", problem: TrailingContent })
expect parse_text("[1,]") == Err({ offset: 3, path: "/1", problem: UnexpectedByte })
expect parse_text("\"a\nb\"") == Err({ offset: 2, path: "", problem: UnescapedControl })
expect parse_text("[\"ab\\x\"]") == Err({ offset: 4, path: "/0", problem: InvalidEscape })
expect parse_text("\"\\ud800\"") == Err({ offset: 1, path: "", problem: LoneSurrogate })
expect parse_text("\"\\udc00\\ud800\"") == Err({ offset: 1, path: "", problem: LoneSurrogate })
expect parse_text("\"x\\ud800\\u0041\"") == Err({ offset: 2, path: "", problem: LoneSurrogate })
expect parse_text("\"\\u12\"") == Err({ offset: 5, path: "", problem: InvalidEscape })
expect parse_text("[1.]") == Err({ offset: 3, path: "/0", problem: InvalidNumber })
expect parse_text("[\"abc") == Err({ offset: 5, path: "/0", problem: UnexpectedEnd })
expect parse_text("") == Err({ offset: 0, path: "", problem: UnexpectedEnd })
expect parse_text("{\"a\":[{\"b\":1,\"b\":2}]}") == Err({ offset: 13, path: "/a/0/b", problem: DuplicateKey("b") })
expect parse_text("{\"x/y\":{\"~\":1,\"~\":1}}") == Err({ offset: 14, path: "/x~1y/~0", problem: DuplicateKey("~") })
expect parse_text("{\"a\":{\"b\":tru}}") == Err({ offset: 10, path: "/a/b", problem: UnexpectedByte })
expect parse_text("tru") == Err({ offset: 0, path: "", problem: UnexpectedByte })

# Invalid UTF-8 is rejected at its byte, inside or outside a string, with or
# without escapes; so is a byte order mark.
expect JsonTree.parse([0x22, 0x61, 0xC3, 0x22], test_limits) == Err({ offset: 2, path: "", problem: InvalidUtf8 })
expect JsonTree.parse([0x22, 0x5C, 0x6E, 0xFF, 0x22], test_limits) == Err({ offset: 3, path: "", problem: InvalidUtf8 })
expect JsonTree.parse([0x22, 0xED, 0xA0, 0x80, 0x22], test_limits) == Err({ offset: 1, path: "", problem: InvalidUtf8 })
expect JsonTree.parse([0xEF, 0xBB, 0xBF, 0x7B, 0x7D], test_limits) == Err({ offset: 0, path: "", problem: UnexpectedByte })

# Duplicate keys are found on both sides of the switch to a hash set.
expect problem_at("{\"a\":0,\"b\":0,\"c\":0,\"d\":0,\"e\":0,\"f\":0,\"g\":0,\"a\":0}") == Ok(43)
expect problem_at("{\"a\":0,\"b\":0,\"c\":0,\"d\":0,\"e\":0,\"f\":0,\"g\":0,\"h\":0,\"a\":0}") == Ok(49)
expect problem_at("{\"a\":0,\"b\":0,\"c\":0,\"d\":0,\"e\":0,\"f\":0,\"g\":0,\"h\":0,\"i\":0,\"i\":0}") == Ok(55)
expect parse_text("{\"a\":{\"a\":1},\"b\":[{\"a\":1},{\"a\":2}]}").is_ok()

# Each limit rejects one past its bound and accepts its bound.
expect JsonTree.parse("[[[]]]".to_utf8(), { ..test_limits, max_depth: 2 }) == Err({ offset: 2, path: "/0/0", problem: DepthLimit })
expect JsonTree.parse("[[[]]]".to_utf8(), { ..test_limits, max_depth: 3 }).is_ok()
expect JsonTree.parse("[1,2]".to_utf8(), { ..test_limits, max_nodes: 2 }) == Err({ offset: 3, path: "/1", problem: NodesLimit })
expect JsonTree.parse("[1,2]".to_utf8(), { ..test_limits, max_nodes: 3 }).is_ok()
expect JsonTree.parse("[]".to_utf8(), { ..test_limits, max_bytes: 1 }) == Err({ offset: 0, path: "", problem: BytesLimit })
expect JsonTree.parse("[]".to_utf8(), { ..test_limits, max_bytes: 2 }).is_ok()

## Scaling evidence: for each input shape, an input 16 times larger costs at
## most 10% more work per byte than the small one, and work never exceeds four
## units per input byte. A quadratic duplicate-key check, or rescanning the
## input per value, would break both.
repeat_join : Str, Str, U64 -> Str
repeat_join = |item, separator, count| {
	var $parts = List.with_capacity(count)
	var $index = 0
	while $index < count {
		$parts = $parts.append(item)
		$index = $index + 1
	}
	Str.join_with($parts, separator)
}

wide_object : U64 -> Str
wide_object = |count| {
	var $parts = List.with_capacity(count)
	var $index = 0
	while $index < count {
		$parts = $parts.append("\"key${$index.to_str()}\":${$index.to_str()}")
		$index = $index + 1
	}
	"{${Str.join_with($parts, ",")}}"
}

nested_arrays : U64, U64 -> Str
nested_arrays = |depth, count| {
	inner = "${Str.repeat("[", depth)}1${Str.repeat("]", depth)}"
	"[${repeat_join(inner, ",", count)}]"
}

## A JSON document of `size` repetitions of one shape.
shape_input : [Wide, Array, Escaped, Plain, Nested, Records], U64 -> List(U8)
shape_input = |shape, size| {
	text = match shape {
		Wide => wide_object(size)
		Array => "[${repeat_join("12.5e-3", ",", size)}]"
		Escaped => "\"${Str.repeat("a\\n\\u00e9\\ud83d\\ude00", size)}\""
		Plain => "\"${Str.repeat("plain text é ", size)}\""
		Nested => nested_arrays(32, size)
		Records => "[${repeat_join("{\"type\":\"text\",\"a\":true,\"b\":null,\"c\":\"x\"}", ",", size)}]"
	}
	text.to_utf8()
}

work_of : List(U8) -> U64
work_of = |bytes| match JsonTree.parse_measured(bytes, test_limits) {
	Ok(measured) => measured.work
	Err(_) => 0
}

scales_linearly : [Wide, Array, Escaped, Plain, Nested, Records] -> Bool
scales_linearly = |shape| {
	small = shape_input(shape, 50)
	large = shape_input(shape, 800)
	small_work = work_of(small)
	large_work = work_of(large)
	small_work > 0 and 10 * large_work * small.len() <= 11 * small_work * large.len() and large_work <= 4 * large.len()
}

expect scales_linearly(Wide)
expect scales_linearly(Array)
expect scales_linearly(Escaped)
expect scales_linearly(Plain)
expect scales_linearly(Nested)
expect scales_linearly(Records)
