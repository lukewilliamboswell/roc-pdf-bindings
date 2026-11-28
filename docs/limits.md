# Limits

Every render runs under six limits. Each has a finite default and a caller
override, so a hostile or mistaken request ends in a clear error instead of
unbounded work or memory. roc-pdf's own limits (pages, fonts, images and the
rest) are separate. They are set through the request's `options` and keep the
facade's defaults.

The six limits are checked before roc-pdf sees the document. They are not
part of the request JSON, because the JSON parser has to be bounded before it
reads anything. A wrapper passes them beside the JSON. In the raw module ABI
they are the `u32` arguments of `rp_render`, and `0` selects the default.

| Limit | Bounds | Default | Exceeded |
| --- | --- | --- | --- |
| `max_json_bytes` | Size of the request JSON in bytes, checked before parsing | 16 MiB (16,777,216) | `limit_exceeded`, feature `wire.max_json_bytes` |
| `max_json_depth` | Nesting depth of arrays and objects in the JSON; an override is at most 256 | 128 | `limit_exceeded`, feature `wire.max_json_depth` |
| `max_json_items` | Items in any one JSON array, or members in any one object | 1,000,000 | `limit_exceeded`, feature `wire.max_json_items` |
| `max_resource_count` | Entries in the resource table | 1,024 | `limit_exceeded`, feature `wire.max_resource_count` |
| `max_resource_bytes` | Total bytes of all resources | 256 MiB (268,435,456) | `limit_exceeded`, feature `wire.max_resource_bytes` |
| `max_memory_bytes` | Live bytes the render holds on the module's heap at any moment, including the request JSON and the resources | 1 GiB (1,073,741,824) | The module traps |

The two resource limits are checked first, then the JSON limits while the
JSON is parsed, and the memory cap throughout. A `limit_exceeded` response
names the limit in its diagnostic's `feature`. Its `details` hold the limit's
name and value. A JSON limit also reports the byte `offset` and the JSON
Pointer `path` where parsing stopped.

## Why the defaults are what they are

- **`max_json_bytes`, 16 MiB.** A 200-row table is about 43 KB of JSON, so
  16 MiB holds documents of tens of thousands of rows. Beyond that, render
  time and memory, not the limit, become the practical constraint.
- **`max_json_depth`, 128.** roc-pdf's default budgets allow 16 nested
  containers, 4 nested lists and 8 nested inline levels inside a table cell,
  which is about 80 levels of JSON. 128 leaves room for that, and is half
  the ceiling the engines' stacks allow ([The stack](#the-stack)).
- **`max_json_items`, 1,000,000.** The parser builds each array and object
  as one list, so this bounds the largest single list the shim allocates
  from the JSON, a few tens of megabytes at most. It equals the
  facade's largest default count budget, `max_text_units`; a longer list of
  blocks, rows, cells or inlines cannot render under the facade's defaults.
  The size of the whole parsed value is bounded by `max_json_bytes` (one
  value takes at least two bytes of JSON) and by `max_memory_bytes`.
- **`max_resource_count`, 1,024.** This is far more fonts, images and
  attachments than a document uses. Each entry has a fixed cost before any
  byte is read.
- **`max_resource_bytes`, 256 MiB.** This holds four images at roc-pdf's
  64 MiB default for one encoded image.
- **`max_memory_bytes`, 1 GiB.** The resources stay live while the PDF that
  embeds them is built, so a render at the resource default holds them twice.
  Decoded images, the parsed JSON and layout come on top of that. The
  skeleton corpus document peaks at about 0.5 MB of live heap and a 200-row
  table at about 6.2 MB, so ordinary documents use a small fraction of the
  cap. The cap is a bound, not a reservation: memory grows only as a render
  needs it.

There is no limit on the length of one JSON string. A string is at most
`max_json_bytes` long, it is a view of the request rather than a copy unless
it has escapes, and the facade bounds the text it accepts with its own
budgets (`max_text_units`, `max_title_bytes`, `max_uri_bytes` and the rest),
so a separate limit would add an `rp_render` argument and bound nothing new.

## Overriding a limit

Raise a limit when a legitimate document exceeds it. Lower one to bound
renders of untrusted input more tightly than the defaults do. Every limit
accepts any value from 1 to 4,294,967,295, except `max_json_depth`, which
accepts 1 to 256 ([The stack](#the-stack)). A larger depth is refused, never
lowered: the raw module traps with a protocol error, and the wrappers reject
the value before calling it.

A memory-cap breach traps, because the allocator cannot return an error to
Roc code. The host records the trap as a memory-cap trap (`rp_last_trap`
returns 1; see [contributing.md](contributing.md#traps)), and the wrapper
discards the instance and reports the breach as a limit error.

## Memory

`max_memory_bytes` counts the bytes of every live Roc allocation, including
the request JSON and the resources. They are the render's arguments, live
from `rp_render` to its end, so excluding them would let a caller hold far
more than the cap. If they alone exceed the cap, `rp_render` traps before
any Roc code runs. The cap bounds live bytes, not the module's linear memory,
which also holds the 8 MiB stack and the static data (17.4 MB at start) and
which the allocator can grow somewhat past live bytes. Linear memory never
shrinks; the wrappers replace an instance whose memory has grown past a
threshold.

`wasm32` addresses at most 4 GiB, and the module's memory maximum is 8 MiB
below that, so the bindings cannot render anything that needs more. An
override of `max_memory_bytes` above about 3.5 GiB cannot be reached: the
render traps with the out-of-memory kind (`rp_last_trap` returns 2) when
linear memory cannot grow, which the wrappers also report as a limit error.
An embedder's own memory limit, such as a browser's, ends the same way.

## The stack

The module's shadow stack is 8 MiB, at the start of linear memory, so its
overflow traps. The engine's native stack is smaller and binds first. The
JSON parser keeps its nesting on an explicit stack, so nesting alone costs
almost no native stack: 253 nested arrays parse on an 8 KiB wasmtime stack.
The decoder and roc-pdf recurse once per level of the document they walk.
The smallest wasmtime stack each request at the ceiling needs, measured with
wasmtime 51:

| Request nested to `max_json_depth` 256 | arm64 | x86-64 |
| --- | --- | --- |
| 125 nested `strong` inlines in a `rich_paragraph` | 90 KiB | 93 KiB |
| 126 nested `section` blocks | 244 KiB | 382 KiB |

Both deep documents decode and end in roc-pdf's own depth budget
(`semantics.inline_depth`, `semantics.container_depth`) on the engines'
default stacks: wasmtime's `max_wasm_stack` of 512 KiB and Node's of about
1 MB. With `budgets.max_container_depth` and `max_semantic_depth` raised to
allow them, the 126 nested sections render, and `corpus/deep-nesting` checks
that they do from both runtimes on those default stacks. 256, the ceiling,
keeps the deepest request within three quarters of wasmtime's default stack
on x86-64 and under half on arm64.

Node 22 and later render the 126 nested sections in under 500 KB of V8
stack (`node --stack-size=500`), both before and after V8 recompiles the
module's hot functions with its optimizing compiler. Node 20's optimized
code takes more stack per call: once it is in use, at most 107 nested
sections (JSON depth 218) fit Node 20's default stack. The npm package
therefore needs Node 22 or later.

Engine options that add checks to WebAssembly code also take stack.
wasmtime's epoch interruption raises the 126 nested sections' need to
538 KiB on x86-64 (336 KiB on arm64), past the default; an embedder of the
raw module that enables it should raise `max_wasm_stack` to match, as
`fuzz/fuzz.py` does.

An exhausted engine stack still ends in a trap, never a wrong result, but
the host cannot tell it apart from other unexpected traps (`rp_last_trap`
returns 6), so the wrappers report it as an internal error. The wrappers
keep the engines' default stacks; a thread with a smaller stack than the
default lowers the depth that fits.
