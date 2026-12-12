//! Helpers for testing that time limits hold when an allocator loses cancellations.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const io = std.testing.io;

/// Loses cancellations as std.heap.SafeAllocator can when it records a stack
/// trace, but every time: each allocation and free takes 5 ms, and then drops
/// any request that arrived meanwhile. Only the shortest time limits in the
/// tests expire during the first one; the others expire later in the call.
pub const allocator: Allocator = .{ .ptr = undefined, .vtable = &.{
    .alloc = alloc,
    .resize = Allocator.noResize,
    .remap = Allocator.noRemap,
    .free = free,
} };

fn lose() void {
    const previous = io.swapCancelProtection(.blocked);
    io.sleep(.fromMilliseconds(5), .awake) catch unreachable;
    _ = io.swapCancelProtection(previous);
    io.checkCancel() catch {};
}

fn alloc(_: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
    lose();
    return std.heap.page_allocator.rawAlloc(len, alignment, ret_addr);
}

fn free(_: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
    lose();
    std.heap.page_allocator.rawFree(memory, alignment, ret_addr);
}

/// Ends calls that missed their time limit, so the test fails instead of hanging.
pub fn disconnectLate(listener: *Io.net.Server) void {
    io.sleep(.fromSeconds(15), .awake) catch return;
    while (listener.accept(io)) |stream| stream.close(io) else |_| {}
}
