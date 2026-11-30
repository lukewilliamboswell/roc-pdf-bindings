//! The WebAssembly host of roc_pdf.wasm.
//!
//! It exports the module's ABI (see docs/contributing.md, "Module ABI"),
//! defines the Roc runtime symbols over a counting allocator, and imports
//! nothing from its embedder. Roc ABI types and ownership helpers come from
//! the generated `roc_platform_abi.zig`; nothing here restates them.
//!
//! Every failure that cannot be reported as a value ends in a WebAssembly
//! trap, and the host records why before it traps (`rp_last_trap`). After a
//! trap the instance is poisoned: every export that reads or changes request
//! state traps again, so a caller cannot carry on from a half-finished call.

const std = @import("std");
const builtin = @import("builtin");
const abi = @import("roc_platform_abi.zig");

/// Bumped whenever an export is added, removed or changes signature, or an
/// argument changes meaning (4: `max_json_items` replaced `max_json_nodes`).
const abi_version: u32 = 4;

/// The default of `max_memory_bytes`, used when `rp_render` is passed 0:
/// 1 GiB of live Roc heap. The other limits' defaults are in Roc
/// (`shim/app/Limits.roc`).
const default_max_memory_bytes: u32 = 1024 * 1024 * 1024;

/// The largest `max_json_depth` a caller may pass. The parser does not
/// recurse, but the decoder and roc-pdf do, once per level of the document:
/// sections nested to depth 256 take 382 KiB of the engine's native stack
/// on x86-64, three quarters of wasmtime's default 512 KiB (docs/limits.md). A larger
/// override is refused with a protocol trap, never lowered.
const max_json_depth_ceiling: u32 = 256;

/// Safety-checked builds (`scripts/build.py --debug-host`) also assert that
/// `rp_reset` leaves no Roc allocation live.
const checked = builtin.mode == .debug or builtin.mode == .safe;

const backing = std.heap.wasm_allocator;

const Bytes = abi.RocListWith(u8, false);

// ---------------------------------------------------------------------------
// Traps
// ---------------------------------------------------------------------------

/// Why the module trapped, as `rp_last_trap` reports it. The values are part
/// of the ABI.
const TrapKind = enum(u32) {
    /// No trap.
    none = 0,
    /// A Roc allocation would have taken live bytes past `max_memory_bytes`.
    memory_cap = 1,
    /// Linear memory could not grow (the 4 GiB `wasm32` ceiling or an
    /// embedder limit) while the render was below its cap.
    out_of_memory = 2,
    /// Roc code crashed: a `crash`, or a Roc runtime error.
    roc_crashed = 3,
    /// The caller broke the call protocol (see docs/contributing.md).
    protocol = 4,
    /// The host's own invariant failed: a live allocation after `rp_reset`
    /// in a checked build, an invalid deallocation, or a Zig safety check.
    host_invariant = 5,
    /// A call trapped without the host raising it, such as an exhausted
    /// engine stack or a WebAssembly `unreachable` in Roc code.
    unclassified = 6,
};

var trap_kind: TrapKind = .none;

/// Set while an export runs. Still set at the next call means the last call
/// trapped, whether or not the host raised the trap.
var in_call = false;

fn fail(kind: TrapKind) noreturn {
    if (trap_kind == .none) trap_kind = kind;
    @trap();
}

fn currentTrap() TrapKind {
    if (trap_kind == .none and in_call) return .unclassified;
    return trap_kind;
}

/// Starts an export that touches request state. Traps again if any earlier
/// call trapped.
fn enter() void {
    trap_kind = currentTrap();
    if (trap_kind != .none) @trap();
    in_call = true;
}

fn leave() void {
    in_call = false;
}

// ---------------------------------------------------------------------------
// Counting allocator
// ---------------------------------------------------------------------------

/// Live Roc heap usage, in the bytes Roc asked for. `cap` bounds
/// `live_bytes` while a render runs and is unbounded otherwise; the request
/// buffers count against it because they are live for the whole render. The
/// host's own bookkeeping (the lists below) is not counted.
const Heap = struct {
    live_bytes: usize = 0,
    live_count: usize = 0,
    peak_bytes: usize = 0,
    cap: usize = std.math.maxInt(usize),
};

var heap: Heap = .{};

/// Every allocation is preceded by a header of `max(alignment, 8)` bytes
/// whose last word records the user length, because `roc_dealloc` is not
/// given one.
fn headerSize(alignment: usize) usize {
    return @max(alignment, 2 * @sizeOf(usize));
}

fn allocate(length: usize, alignment: usize) *anyopaque {
    if (alignment == 0 or !std.math.isPowerOfTwo(alignment)) fail(.host_invariant);
    const next_live = std.math.add(usize, heap.live_bytes, length) catch fail(.memory_cap);
    if (next_live > heap.cap) fail(.memory_cap);
    const header = headerSize(alignment);
    const total = std.math.add(usize, length, header) catch fail(.out_of_memory);
    const base = backing.rawAlloc(total, std.mem.Alignment.fromByteUnits(alignment), @returnAddress()) orelse fail(.out_of_memory);
    const user = base + header;
    const length_slot: *usize = @ptrFromInt(@intFromPtr(user) - @sizeOf(usize));
    length_slot.* = length;
    heap.live_bytes = next_live;
    heap.live_count += 1;
    heap.peak_bytes = @max(heap.peak_bytes, heap.live_bytes);
    return @ptrCast(user);
}

fn userLength(ptr: *anyopaque) usize {
    const length_slot: *const usize = @ptrFromInt(@intFromPtr(ptr) - @sizeOf(usize));
    return length_slot.*;
}

fn free(ptr: *anyopaque, alignment: usize) void {
    const header = headerSize(alignment);
    const length = userLength(ptr);
    if (heap.live_count == 0 or length > heap.live_bytes) fail(.host_invariant);
    const base: [*]u8 = @ptrFromInt(@intFromPtr(ptr) - header);
    backing.rawFree(base[0 .. length + header], std.mem.Alignment.fromByteUnits(alignment), @returnAddress());
    heap.live_bytes -= length;
    heap.live_count -= 1;
}

fn reallocate(ptr: *anyopaque, new_length: usize, alignment: usize) *anyopaque {
    const old_length = userLength(ptr);
    const new_ptr = allocate(new_length, alignment);
    const copied = @min(old_length, new_length);
    const dest: [*]u8 = @ptrCast(new_ptr);
    const src: [*]const u8 = @ptrCast(ptr);
    @memcpy(dest[0..copied], src[0..copied]);
    free(ptr, alignment);
    return new_ptr;
}

export fn roc_alloc(length: usize, alignment: usize) callconv(.c) *anyopaque {
    return allocate(length, alignment);
}

export fn roc_dealloc(ptr: *anyopaque, alignment: usize) callconv(.c) void {
    free(ptr, alignment);
}

export fn roc_realloc(ptr: *anyopaque, new_length: usize, alignment: usize) callconv(.c) *anyopaque {
    return reallocate(ptr, new_length, alignment);
}

/// `dbg` output is discarded: the module has no output channel.
export fn roc_dbg(_: [*]const u8, _: usize) callconv(.c) void {}

/// The `--opt=speed` build compiles no expectations; any that reaches the
/// host is discarded like `dbg`.
export fn roc_expect_failed(_: [*]const u8, _: usize) callconv(.c) void {}

export fn roc_crashed(_: [*]const u8, _: usize) callconv(.c) void {
    fail(.roc_crashed);
}

pub const panic = std.debug.FullPanic(panicTrap);

fn panicTrap(_: []const u8, _: ?usize) noreturn {
    fail(.host_invariant);
}

// The generated helpers take a `RocHost`; route it to the same allocator.

fn hostAlloc(_: *abi.RocHost, length: usize, alignment: usize) callconv(.c) *anyopaque {
    return allocate(length, alignment);
}

fn hostDealloc(_: *abi.RocHost, ptr: *anyopaque, alignment: usize) callconv(.c) void {
    free(ptr, alignment);
}

fn hostRealloc(_: *abi.RocHost, ptr: *anyopaque, new_length: usize, alignment: usize) callconv(.c) *anyopaque {
    return reallocate(ptr, new_length, alignment);
}

fn hostDbg(_: *abi.RocHost, _: [*]const u8, _: usize) callconv(.c) void {}

fn hostExpectFailed(_: *abi.RocHost, _: [*]const u8, _: usize) callconv(.c) void {}

fn hostCrashed(_: *abi.RocHost, _: [*]const u8, _: usize) callconv(.c) void {
    fail(.roc_crashed);
}

var host_env: u8 = 0;

var roc_host = abi.RocHost{
    .env = @ptrCast(&host_env),
    .roc_alloc = &hostAlloc,
    .roc_dealloc = &hostDealloc,
    .roc_realloc = &hostRealloc,
    .roc_dbg = &hostDbg,
    .roc_expect_failed = &hostExpectFailed,
    .roc_crashed = &hostCrashed,
};

// ---------------------------------------------------------------------------
// Request state
// ---------------------------------------------------------------------------

/// Buffers handed out by `rp_alloc` and not yet consumed by
/// `rp_add_resource` or `rp_render`.
var buffers: std.ArrayList(Bytes) = .empty;

/// Resources registered for the next render, owned by the host until then.
var resources: std.ArrayList(abi.AbiResource) = .empty;

/// The names in `resources`, as host-owned copies, to refuse a repeat.
var resource_names: std.StringHashMapUnmanaged(void) = .empty;

/// The last render's outcome, owned by the host until `rp_reset`.
var outcome: ?abi.AbiOutcome = null;

/// `RocList.allocate` adds its header to the length unchecked, so a length
/// within a header of the address space is refused first. No such buffer
/// could be allocated anyway.
const max_buffer_len: usize = std.math.maxInt(usize) - 64;

/// Removes and returns the pending buffer whose data starts at `ptr` and
/// holds exactly `len` bytes. Pointer 0 with length 0 is the empty list.
fn takeBuffer(ptr: u32, len: u32) Bytes {
    if (ptr == 0 and len == 0) return Bytes.empty();
    for (buffers.items, 0..) |buffer, index| {
        if (buffer.elements_ptr) |elements| {
            if (@intFromPtr(elements) == ptr) {
                if (buffer.length != len) fail(.protocol);
                return buffers.swapRemove(index);
            }
        }
    }
    fail(.protocol);
}

fn clearResourceNames() void {
    var keys = resource_names.keyIterator();
    while (keys.next()) |key| backing.free(key.*);
    resource_names.clearRetainingCapacity();
}

/// Reserves `len` bytes for the caller to fill and returns their address:
/// the data of a Roc `List(U8)` that later becomes a render argument without
/// a copy. Returns 0 for `len == 0`.
export fn rp_alloc(len: u32) u32 {
    enter();
    defer leave();
    if (outcome != null) fail(.protocol);
    if (len == 0) return 0;
    if (len > max_buffer_len) fail(.out_of_memory);
    buffers.ensureUnusedCapacity(backing, 1) catch fail(.out_of_memory);
    const list = Bytes.allocate(len, &roc_host);
    buffers.appendAssumeCapacity(list);
    return @intCast(@intFromPtr(list.elements_ptr.?));
}

/// Registers two filled `rp_alloc` buffers as a named resource for the next
/// render. The name must be UTF-8 and differ from every other resource's.
export fn rp_add_resource(name_ptr: u32, name_len: u32, ptr: u32, len: u32) void {
    enter();
    defer leave();
    if (outcome != null) fail(.protocol);
    const name_bytes = takeBuffer(name_ptr, name_len);
    const bytes = takeBuffer(ptr, len);
    const name_slice = name_bytes.items();
    if (!std.unicode.utf8ValidateSlice(name_slice)) fail(.protocol);
    resource_names.ensureUnusedCapacity(backing, 1) catch fail(.out_of_memory);
    resources.ensureUnusedCapacity(backing, 1) catch fail(.out_of_memory);
    const key = backing.dupe(u8, name_slice) catch fail(.out_of_memory);
    if (resource_names.getOrPutAssumeCapacity(key).found_existing) fail(.protocol);
    const name = abi.RocStr.fromSlice(name_slice, &roc_host);
    name_bytes.decref(&roc_host);
    resources.appendAssumeCapacity(.{ .bytes = bytes, .name = name });
}

/// Renders the request JSON in the `rp_alloc` buffer at `json_ptr`, with the
/// registered resources, under the six limits (see docs/limits.md). For each
/// limit 0 selects the module default. The first five are enforced in Roc;
/// Roc's live heap, the request included, is kept at or below
/// `max_memory_bytes` here, and a breach traps. Returns 0 for a PDF and 1 for
/// diagnostics JSON; either is then read with `rp_result_ptr` and
/// `rp_result_len`.
export fn rp_render(
    json_ptr: u32,
    json_len: u32,
    max_json_bytes: u32,
    max_json_depth: u32,
    max_json_items: u32,
    max_resource_count: u32,
    max_resource_bytes: u32,
    max_memory_bytes: u32,
) u32 {
    enter();
    defer leave();
    if (outcome != null) fail(.protocol);
    if (max_json_depth > max_json_depth_ceiling) fail(.protocol);
    const json = takeBuffer(json_ptr, json_len);
    if (buffers.items.len != 0) fail(.protocol);
    heap.cap = if (max_memory_bytes == 0) default_max_memory_bytes else max_memory_bytes;
    if (heap.live_bytes > heap.cap) fail(.memory_cap);
    const resource_list = abi.RocList(abi.AbiResource).fromSlice(resources.items, &roc_host);
    resources.clearRetainingCapacity();
    clearResourceNames();
    const limits = abi.AbiLimits{
        .max_json_bytes = max_json_bytes,
        .max_json_depth = max_json_depth,
        .max_json_items = max_json_items,
        .max_resource_bytes = max_resource_bytes,
        .max_resource_count = max_resource_count,
    };
    const result = abi.roc_pdf_render(json, resource_list, limits);
    heap.cap = std.math.maxInt(usize);
    outcome = result;
    return switch (result.tag) {
        .@"Pdf" => 0,
        .@"Rejected" => 1,
    };
}

fn resultBytes() Bytes {
    const result = outcome orelse fail(.protocol);
    return switch (result.tag) {
        .@"Pdf" => result.payload_pdf(),
        .@"Rejected" => result.payload_rejected(),
    };
}

/// The address of the last render's result, valid until `rp_reset`; 0 for an
/// empty result.
export fn rp_result_ptr() u32 {
    enter();
    defer leave();
    const elements = resultBytes().elements_ptr orelse return 0;
    return @intCast(@intFromPtr(elements));
}

export fn rp_result_len() u32 {
    enter();
    defer leave();
    return @intCast(resultBytes().length);
}

/// Releases the result and every buffer and resource of the current request.
/// Calling it with nothing to release is allowed.
export fn rp_reset() void {
    enter();
    defer leave();
    if (outcome) |result| result.decref(&roc_host);
    outcome = null;
    for (buffers.items) |buffer| buffer.decref(&roc_host);
    buffers.clearRetainingCapacity();
    for (resources.items) |resource| resource.decref(&roc_host);
    resources.clearRetainingCapacity();
    clearResourceNames();
    if (checked and heap.live_count != 0) fail(.host_invariant);
    heap.peak_bytes = heap.live_bytes;
}

export fn rp_abi_version() u32 {
    return abi_version;
}

/// Why the module trapped (`TrapKind`), or 0. Callable at any time, including
/// after a trap, which is what it is for.
export fn rp_last_trap() u32 {
    return @intFromEnum(currentTrap());
}

/// One heap figure: 0, the live Roc allocations; 1, their bytes; 2, the most
/// bytes live at once since the last `rp_reset`. Callable after a trap. Any
/// other `which` is a protocol trap.
export fn rp_heap_stat(which: u32) u32 {
    return switch (which) {
        0 => @intCast(heap.live_count),
        1 => @intCast(heap.live_bytes),
        2 => @intCast(heap.peak_bytes),
        else => fail(.protocol),
    };
}
