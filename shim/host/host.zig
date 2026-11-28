//! The WebAssembly host of roc_pdf.wasm.
//!
//! It exports the module's ABI (see docs/contributing.md, "Module ABI"),
//! defines the Roc runtime symbols over a counting allocator, and imports
//! nothing from its embedder. Roc ABI types and ownership helpers come from
//! the generated `roc_platform_abi.zig`; nothing here restates them.
//!
//! Every failure that cannot be reported as a value ends in a WebAssembly
//! trap: a Roc `crash`, an allocation failure, a breach of the memory cap,
//! and a caller that breaks the call protocol (an unknown buffer pointer, a
//! length that does not match, a render while a result is still held).

const std = @import("std");
const builtin = @import("builtin");
const abi = @import("roc_platform_abi.zig");

/// Bumped whenever an export is added, removed or changes signature.
const abi_version: u32 = 2;

/// The default of `max_memory_bytes`, used when `rp_render` is passed 0:
/// 1 GiB of live Roc heap. The other limits' defaults are in Roc
/// (`shim/app/Limits.roc`).
const default_max_memory_bytes: u32 = 1024 * 1024 * 1024;

const backing = std.heap.wasm_allocator;

const Bytes = abi.RocListWith(u8, false);

// ---------------------------------------------------------------------------
// Counting allocator
// ---------------------------------------------------------------------------

/// Live Roc heap usage. `cap` bounds `live_bytes` while a render runs and is
/// unbounded otherwise; the caller's buffers count against it because they
/// become the render's arguments.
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
    if (alignment == 0 or !std.math.isPowerOfTwo(alignment)) @trap();
    const header = headerSize(alignment);
    const total = std.math.add(usize, length, header) catch @trap();
    const next_live = std.math.add(usize, heap.live_bytes, length) catch @trap();
    if (next_live > heap.cap) @trap();
    const base = backing.rawAlloc(total, std.mem.Alignment.fromByteUnits(alignment), @returnAddress()) orelse @trap();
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
    const base: [*]u8 = @ptrFromInt(@intFromPtr(ptr) - header);
    backing.rawFree(base[0 .. length + header], std.mem.Alignment.fromByteUnits(alignment), @returnAddress());
    heap.live_bytes -= length;
    heap.live_count -= 1;
}

export fn roc_alloc(length: usize, alignment: usize) callconv(.c) *anyopaque {
    return allocate(length, alignment);
}

export fn roc_dealloc(ptr: *anyopaque, alignment: usize) callconv(.c) void {
    free(ptr, alignment);
}

export fn roc_realloc(ptr: *anyopaque, new_length: usize, alignment: usize) callconv(.c) *anyopaque {
    const old_length = userLength(ptr);
    const new_ptr = allocate(new_length, alignment);
    const copied = @min(old_length, new_length);
    const dest: [*]u8 = @ptrCast(new_ptr);
    const src: [*]const u8 = @ptrCast(ptr);
    @memcpy(dest[0..copied], src[0..copied]);
    free(ptr, alignment);
    return new_ptr;
}

/// `dbg` output is discarded: the module has no output channel.
export fn roc_dbg(_: [*]const u8, _: usize) callconv(.c) void {}

/// Expectations are not compiled into an optimized build; if one fails in
/// another build it is discarded like `dbg`.
export fn roc_expect_failed(_: [*]const u8, _: usize) callconv(.c) void {}

export fn roc_crashed(_: [*]const u8, _: usize) callconv(.c) void {
    @trap();
}

pub const panic = std.debug.FullPanic(panicTrap);

fn panicTrap(_: []const u8, _: ?usize) noreturn {
    @trap();
}

// The generated helpers take a `RocHost`; route it to the same allocator.

fn hostAlloc(_: *abi.RocHost, length: usize, alignment: usize) callconv(.c) *anyopaque {
    return allocate(length, alignment);
}

fn hostDealloc(_: *abi.RocHost, ptr: *anyopaque, alignment: usize) callconv(.c) void {
    free(ptr, alignment);
}

fn hostRealloc(_: *abi.RocHost, ptr: *anyopaque, new_length: usize, alignment: usize) callconv(.c) *anyopaque {
    return roc_realloc(ptr, new_length, alignment);
}

fn hostDbg(_: *abi.RocHost, _: [*]const u8, _: usize) callconv(.c) void {}

fn hostExpectFailed(_: *abi.RocHost, _: [*]const u8, _: usize) callconv(.c) void {}

fn hostCrashed(_: *abi.RocHost, _: [*]const u8, _: usize) callconv(.c) void {
    @trap();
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

/// The last render's outcome, owned by the host until `rp_reset`.
var outcome: ?abi.AbiOutcome = null;

/// Removes and returns the pending buffer whose data starts at `ptr` and
/// holds exactly `len` bytes. Pointer 0 with length 0 is the empty list.
fn takeBuffer(ptr: u32, len: u32) Bytes {
    if (ptr == 0 and len == 0) return Bytes.empty();
    for (buffers.items, 0..) |buffer, index| {
        if (buffer.elements_ptr) |elements| {
            if (@intFromPtr(elements) == ptr) {
                if (buffer.length != len) @trap();
                return buffers.swapRemove(index);
            }
        }
    }
    @trap();
}

/// Reserves `len` bytes for the caller to fill and returns their address:
/// the data of a Roc `List(U8)` that later becomes a render argument without
/// a copy. Returns 0 for `len == 0`.
export fn rp_alloc(len: u32) u32 {
    if (len == 0) return 0;
    buffers.ensureUnusedCapacity(backing, 1) catch @trap();
    const list = Bytes.allocate(len, &roc_host);
    buffers.appendAssumeCapacity(list);
    return @intCast(@intFromPtr(list.elements_ptr.?));
}

/// Registers two filled `rp_alloc` buffers as a named resource for the next
/// render. The name must be UTF-8.
export fn rp_add_resource(name_ptr: u32, name_len: u32, ptr: u32, len: u32) void {
    const name_bytes = takeBuffer(name_ptr, name_len);
    const name_slice = name_bytes.items();
    if (!std.unicode.utf8ValidateSlice(name_slice)) @trap();
    const name = abi.RocStr.fromSlice(name_slice, &roc_host);
    name_bytes.decref(&roc_host);
    const bytes = takeBuffer(ptr, len);
    resources.ensureUnusedCapacity(backing, 1) catch @trap();
    resources.appendAssumeCapacity(.{ .bytes = bytes, .name = name });
}

/// Renders the request JSON in the `rp_alloc` buffer at `json_ptr`, with the
/// registered resources, under the six limits (see docs/limits.md). For each
/// limit 0 selects the module default. The first five are enforced in Roc;
/// Roc's live heap is kept at or below `max_memory_bytes` here, and a breach
/// traps. Returns 0 for a PDF and 1 for diagnostics JSON; either is then read
/// with `rp_result_ptr` and `rp_result_len`.
export fn rp_render(
    json_ptr: u32,
    json_len: u32,
    max_json_bytes: u32,
    max_json_depth: u32,
    max_json_nodes: u32,
    max_resource_count: u32,
    max_resource_bytes: u32,
    max_memory_bytes: u32,
) u32 {
    if (outcome != null) @trap();
    const json = takeBuffer(json_ptr, json_len);
    const resource_list = abi.RocList(abi.AbiResource).fromSlice(resources.items, &roc_host);
    resources.clearRetainingCapacity();
    const limits = abi.AbiLimits{
        .max_json_bytes = max_json_bytes,
        .max_json_depth = max_json_depth,
        .max_json_nodes = max_json_nodes,
        .max_resource_bytes = max_resource_bytes,
        .max_resource_count = max_resource_count,
    };
    heap.cap = if (max_memory_bytes == 0) default_max_memory_bytes else max_memory_bytes;
    const result = abi.roc_pdf_render(json, resource_list, limits);
    heap.cap = std.math.maxInt(usize);
    outcome = result;
    return switch (result.tag) {
        .@"Pdf" => 0,
        .@"Rejected" => 1,
    };
}

fn resultBytes() Bytes {
    const result = outcome orelse @trap();
    return switch (result.tag) {
        .@"Pdf" => result.payload_pdf(),
        .@"Rejected" => result.payload_rejected(),
    };
}

export fn rp_result_ptr() u32 {
    const bytes = resultBytes();
    const elements = bytes.elements_ptr orelse return 0;
    return @intCast(@intFromPtr(elements));
}

export fn rp_result_len() u32 {
    return @intCast(resultBytes().length);
}

/// Releases the result and every buffer and resource of the current request.
export fn rp_reset() void {
    if (outcome) |result| result.decref(&roc_host);
    outcome = null;
    for (buffers.items) |buffer| buffer.decref(&roc_host);
    buffers.clearRetainingCapacity();
    for (resources.items) |resource| resource.decref(&roc_host);
    resources.clearRetainingCapacity();
    if ((builtin.mode == .debug or builtin.mode == .safe) and heap.live_count != 0) @trap();
    heap.peak_bytes = heap.live_bytes;
}

export fn rp_abi_version() u32 {
    return abi_version;
}
