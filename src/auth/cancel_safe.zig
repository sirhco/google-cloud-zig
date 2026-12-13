//! Works around std problems with cancellation (seen with Zig 0.17.1 on macOS).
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
//! Io.Threaded also cannot connect on macOS when a signal arrives meanwhile. It
//! cancels tasks with signals, and one can arrive late, when its thread already
//! runs another task. Io.Threaded then calls connect again, which fails with
//! EISCONN whether or not the connection is established, and treats that as a
//! bug: a panic in Debug builds, otherwise error.Unexpected. netConnectIp below
//! replaces it there.
//!
//! Recheck this file on every Zig upgrade. It depends on std internals:
//! - which std functions drop a cancellation, and which Io functions reach them;
//! - that connect still mishandles signals on macOS, and that a batched write of
//!   no data waits until the file is writable without touching it;
//! - that std.http.Client, through Io.net.HostName.connect, awaits only tasks
//!   that are about to finish. "await" below cannot be cancelled, so if std
//!   starts awaiting a task that is still waiting for the network, time limits
//!   hang again.

const std = @import("std");
const builtin = @import("builtin");
const posix = std.posix;
const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;
const Io = std.Io;
const IpAddress = Io.net.IpAddress;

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
    if (builtin.os.tag.isDarwin()) vtable.netConnectIp = netConnectIp;
    break :vtable vtable;
};

/// Returns the caller's "io", with protection around file sizes and around the
/// memory that Io.Threaded itself allocates and frees for tasks. On macOS its
/// connections also survive signals.
///
/// Tasks started through it, such as the ones std.http.Client connects with,
/// ignore Io.Threaded's async_limit and count only against its
/// concurrent_limit. A low concurrent_limit can therefore run out sooner and
/// give error.ConcurrencyUnavailable.
///
/// Any other implementation, including one that wraps Io.Threaded, is returned
/// unchanged. If it loses cancellations when it reads file sizes or manages
/// the memory of tasks, calls can still outlast their time limits. If it
/// connects with Io.Threaded on macOS, signals can still break connections.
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

/// Connects without blocking, so that a signal cannot interrupt it, and then
/// waits for the result.
fn netConnectIp(userdata: ?*anyopaque, address: *const IpAddress, options: IpAddress.ConnectOptions) IpAddress.ConnectError!Io.net.Socket {
    if (options.mode != .stream or options.timeout != .none) return threaded.netConnectIp(userdata, address, options);
    const io: Io = .{ .userdata = userdata, .vtable = threaded };
    try io.checkCancel();

    const family = Io.Threaded.posixAddressFamily(address);
    const mode, const protocol = try Io.Threaded.posixSocketModeProtocol(family, options.mode, options.protocol);
    const fd = posix.system.socket(family, mode, protocol);
    switch (posix.errno(fd)) {
        .SUCCESS => {},
        .AFNOSUPPORT => return error.AddressFamilyUnsupported,
        .INVAL => return error.ProtocolUnsupportedBySystem,
        .MFILE => return error.ProcessFdQuotaExceeded,
        .NFILE => return error.SystemFdQuotaExceeded,
        .NOBUFS, .NOMEM => return error.SystemResources,
        .PROTONOSUPPORT => return error.ProtocolUnsupportedByAddressFamily,
        .PROTOTYPE => return error.SocketModeUnsupported,
        else => |err| return posix.unexpectedErrno(err),
    }
    errdefer Io.Threaded.closeFd(fd);
    _ = try fcntl(fd, posix.F.SETFD, posix.FD_CLOEXEC);
    const blocking = try fcntl(fd, posix.F.GETFL, 0);
    const nonblocking: u32 = @bitCast(posix.O{ .NONBLOCK = true });
    _ = try fcntl(fd, posix.F.SETFL, blocking | nonblocking);

    var storage: Io.Threaded.PosixAddress = undefined;
    var length = Io.Threaded.addressToPosix(address, &storage);
    switch (posix.errno(posix.system.connect(fd, &storage.any, length))) {
        .SUCCESS => {},
        .INPROGRESS, .INTR => {
            try waitUntilWritable(io, fd);
            var result: c_int = 0;
            var result_length: posix.socklen_t = @sizeOf(c_int);
            switch (posix.errno(posix.system.getsockopt(fd, posix.SOL.SOCKET, posix.SO.ERROR, &result, &result_length))) {
                .SUCCESS => {},
                else => |err| return posix.unexpectedErrno(err),
            }
            if (result != 0) return connectError(@fromBackingInt(@intCast(result)));
        },
        else => |err| return connectError(err),
    }

    // Io.Threaded expects sockets that block.
    _ = try fcntl(fd, posix.F.SETFL, blocking);
    length = @sizeOf(Io.Threaded.PosixAddress);
    switch (posix.errno(posix.system.getsockname(fd, &storage.any, &length))) {
        .SUCCESS => {},
        .NOBUFS => return error.SystemResources,
        else => |err| return posix.unexpectedErrno(err),
    }
    return .{ .handle = fd, .address = Io.Threaded.addressFromPosix(&storage) };
}

fn fcntl(fd: posix.fd_t, command: c_int, argument: usize) Io.UnexpectedError!usize {
    const result = posix.system.fcntl(fd, command, argument);
    return switch (posix.errno(result)) {
        .SUCCESS => @intCast(result),
        else => |err| posix.unexpectedErrno(err),
    };
}

fn connectError(err: posix.E) IpAddress.ConnectError {
    return switch (err) {
        .ADDRNOTAVAIL => error.AddressUnavailable,
        .AFNOSUPPORT => error.AddressFamilyUnsupported,
        .CONNREFUSED => error.ConnectionRefused,
        .CONNRESET => error.ConnectionResetByPeer,
        .HOSTUNREACH => error.HostUnreachable,
        .NETUNREACH => error.NetworkUnreachable,
        .TIMEDOUT => error.Timeout,
        .ACCES => error.AccessDenied,
        .NETDOWN => error.NetworkDown,
        .NOBUFS, .NOMEM => error.SystemResources,
        else => posix.unexpectedErrno(err),
    };
}

/// Waits until "fd" is writable or has failed. Io.Threaded polls for batched
/// operations in a way that can be cancelled, and then writes nothing.
pub fn waitUntilWritable(io: Io, fd: posix.fd_t) (error{SystemResources} || Io.Cancelable)!void {
    var storage: [1]Io.Operation.Storage = undefined;
    var batch: Io.Batch = .init(&storage);
    defer batch.cancel(io);
    _ = batch.add(.{ .file_write_streaming = .{
        .file = .{ .handle = fd, .flags = .{ .nonblocking = true } },
        .data = &.{""},
    } });
    // Without a limit, Io.Threaded skips the polling for a single operation.
    const limit: Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(3600), .clock = .awake } };
    while (true) return batch.awaitConcurrent(io, limit) catch |err| switch (err) {
        error.Timeout => continue,
        error.ConcurrencyUnavailable => error.SystemResources,
        error.Canceled => error.Canceled,
    };
}
