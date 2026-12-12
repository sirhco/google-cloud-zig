//! Keeps std from losing cancellation requests (seen with Zig 0.17.1 on macOS).
//!
//! Two std functions can consume a task's pending cancellation and drop the
//! error, after which the next read blocks for as long as the server likes:
//! - std.debug.captureCurrentStackTrace, which the default allocator of Debug
//!   builds calls in every allocation and free;
//! - Io.Writer.Allocating.sendFile, when it asks for the size of a file. On
//!   macOS std.http.Client reads the root certificates that way.
//! Both therefore run with cancellation protected: a request that arrives
//! meanwhile stays pending until the next operation that can block.
//!
//! Recheck this file on every Zig upgrade. It depends on std internals:
//! - which std functions drop a cancellation, and which Io functions reach them;
//! - that std.http.Client, through Io.net.HostName.connect, awaits only tasks
//!   that are about to finish. "await" below cannot be cancelled, so if std
//!   starts awaiting a task that is still waiting for the network, time limits
//!   hang again.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;
const Io = std.Io;

/// Wraps an allocator. Must not move while allocator() is in use.
pub const CancelSafeAllocator = struct {
    child: Allocator,
    io: Io,

    pub fn allocator(safe: *CancelSafeAllocator) Allocator {
        return .{ .ptr = safe, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    fn alloc(context: *anyopaque, len: usize, alignment: Alignment, ret_addr: usize) ?[*]u8 {
        const safe: *CancelSafeAllocator = @ptrCast(@alignCast(context));
        const previous = safe.io.swapCancelProtection(.blocked);
        defer _ = safe.io.swapCancelProtection(previous);
        return safe.child.rawAlloc(len, alignment, ret_addr);
    }

    fn resize(context: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ret_addr: usize) bool {
        const safe: *CancelSafeAllocator = @ptrCast(@alignCast(context));
        const previous = safe.io.swapCancelProtection(.blocked);
        defer _ = safe.io.swapCancelProtection(previous);
        return safe.child.rawResize(memory, alignment, new_len, ret_addr);
    }

    fn remap(context: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const safe: *CancelSafeAllocator = @ptrCast(@alignCast(context));
        const previous = safe.io.swapCancelProtection(.blocked);
        defer _ = safe.io.swapCancelProtection(previous);
        return safe.child.rawRemap(memory, alignment, new_len, ret_addr);
    }

    fn free(context: *anyopaque, memory: []u8, alignment: Alignment, ret_addr: usize) void {
        const safe: *CancelSafeAllocator = @ptrCast(@alignCast(context));
        const previous = safe.io.swapCancelProtection(.blocked);
        defer _ = safe.io.swapCancelProtection(previous);
        safe.child.rawFree(memory, alignment, ret_addr);
    }
};

const threaded = Io.Threaded.global_single_threaded.io().vtable;

const cancel_safe_threaded: Io.VTable = vtable: {
    var vtable = threaded.*;
    vtable.async = async;
    vtable.concurrent = concurrent;
    vtable.await = await;
    vtable.cancel = cancel;
    vtable.groupAsync = groupAsync;
    vtable.groupConcurrent = groupConcurrent;
    vtable.fileStat = fileStat;
    break :vtable vtable;
};

/// Returns the caller's "io", with protection around file sizes and around the
/// memory that Io.Threaded itself allocates and frees for tasks.
///
/// Tasks started through it, such as the ones std.http.Client connects with,
/// ignore Io.Threaded's async_limit and count only against its
/// concurrent_limit. A low concurrent_limit can therefore run out sooner and
/// give error.ConcurrencyUnavailable.
///
/// Any other implementation, including one that wraps Io.Threaded, is returned
/// unchanged. If it loses cancellations when it reads file sizes or manages
/// the memory of tasks, calls can still outlast their time limits.
pub fn cancelSafeIo(io: Io) Io {
    if (io.vtable != threaded) return io;
    return .{ .userdata = io.userdata, .vtable = &cancel_safe_threaded };
}

fn fileStat(userdata: ?*anyopaque, file: Io.File) Io.File.StatError!Io.File.Stat {
    const previous = threaded.swapCancelProtection(userdata, .blocked);
    defer _ = threaded.swapCancelProtection(userdata, previous);
    return threaded.fileStat(userdata, file);
}

/// Io.Threaded.async may run the task before returning. Protection must not
/// cover that, so this asks for a concurrent task and otherwise runs it here.
fn async(
    userdata: ?*anyopaque,
    result: []u8,
    result_alignment: Alignment,
    context: []const u8,
    context_alignment: Alignment,
    start: *const fn (context: *const anyopaque, result: *anyopaque) void,
) ?*Io.AnyFuture {
    return concurrent(userdata, result.len, result_alignment, context, context_alignment, start) catch {
        start(context.ptr, result.ptr);
        return null;
    };
}

fn concurrent(
    userdata: ?*anyopaque,
    result_len: usize,
    result_alignment: Alignment,
    context: []const u8,
    context_alignment: Alignment,
    start: *const fn (context: *const anyopaque, result: *anyopaque) void,
) Io.ConcurrentError!*Io.AnyFuture {
    const previous = threaded.swapCancelProtection(userdata, .blocked);
    defer _ = threaded.swapCancelProtection(userdata, previous);
    return threaded.concurrent(userdata, result_len, result_alignment, context, context_alignment, start);
}

/// The wait is protected too. That delays no cancellation only because
/// std.http.Client awaits nothing but tasks that are about to finish.
fn await(userdata: ?*anyopaque, future: *Io.AnyFuture, result: []u8, result_alignment: Alignment) void {
    const previous = threaded.swapCancelProtection(userdata, .blocked);
    defer _ = threaded.swapCancelProtection(userdata, previous);
    threaded.await(userdata, future, result, result_alignment);
}

fn cancel(userdata: ?*anyopaque, future: *Io.AnyFuture, result: []u8, result_alignment: Alignment) void {
    const previous = threaded.swapCancelProtection(userdata, .blocked);
    defer _ = threaded.swapCancelProtection(userdata, previous);
    threaded.cancel(userdata, future, result, result_alignment);
}

fn groupAsync(
    userdata: ?*anyopaque,
    group: *Io.Group,
    context: []const u8,
    context_alignment: Alignment,
    start: *const fn (context: *const anyopaque) void,
) void {
    groupConcurrent(userdata, group, context, context_alignment, start) catch start(context.ptr);
}

fn groupConcurrent(
    userdata: ?*anyopaque,
    group: *Io.Group,
    context: []const u8,
    context_alignment: Alignment,
    start: *const fn (context: *const anyopaque) void,
) Io.ConcurrentError!void {
    const previous = threaded.swapCancelProtection(userdata, .blocked);
    defer _ = threaded.swapCancelProtection(userdata, previous);
    return threaded.groupConcurrent(userdata, group, context, context_alignment, start);
}
