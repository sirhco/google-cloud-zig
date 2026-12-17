//! Prints the smoke run's table and writes its report. Arguments: the report's
//! path, then for each module its key and the file holding its probe's output.
//! Exits with 1 if any module failed.

const std = @import("std");
const line_ = @import("line.zig");
const Kind = line_.Kind;
const Line = line_.Line;
const Allocator = std.mem.Allocator;

pub const Input = struct {
    key: []const u8,
    /// Null if the probe's output could not be read.
    text: ?[]const u8,
};

const Row = struct { key: []const u8, line: Line };

const kind_count = @backingInt(Kind.dry) + 1;

/// Writes one row per input to "table", then the count of each result, and the
/// details of every result other than PASS, NONE and DRY to "report". Returns
/// whether any result is FAIL.
pub fn summarize(arena: Allocator, inputs: []const Input, table: *std.Io.Writer, report: *std.Io.Writer) !bool {
    const rows = try arena.alloc(Row, inputs.len);
    for (inputs, rows) |input, *row| row.* = .{ .key = input.key, .line = parse(arena, input.text) };
    std.mem.sort(Row, rows, {}, lessThan);
    var counts: [kind_count]usize = @splat(0);
    for (rows) |row| {
        const l = row.line;
        counts[@backingInt(l.result)] += 1;
        try table.print("{s: <8}{s: <52}{s}", .{ label(l.result), row.key, l.method });
        if (l.reason.len > 0) try table.print("  ({s})", .{l.reason});
        if (l.result == .fail) try table.print("  {s}", .{firstLine(l.message)});
        if (l.result == .dry) try table.print("  {s}", .{l.url});
        try table.writeByte('\n');
        switch (l.result) {
            .pass, .none, .dry => {},
            else => try writeDetails(report, row.key, l),
        }
    }
    try table.writeByte('\n');
    for (0..kind_count) |i| try table.print("{s} {d}  ", .{ label(@fromBackingInt(@intCast(i))), counts[i] });
    try table.writeByte('\n');
    return counts[@backingInt(Kind.fail)] > 0;
}

fn parse(arena: Allocator, text: ?[]const u8) Line {
    const t = std.mem.trim(u8, text orelse return .{ .result = .fail, .message = "the probe's output could not be read" }, " \t\r\n");
    if (t.len == 0) return .{ .result = .fail, .message = "the probe printed nothing" };
    return std.json.parseFromSliceLeaky(Line, arena, t, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch
        .{ .result = .fail, .message = "the probe's output is not a result" };
}

fn lessThan(_: void, a: Row, b: Row) bool {
    if (a.line.result != b.line.result) return @backingInt(a.line.result) < @backingInt(b.line.result);
    return std.mem.order(u8, a.key, b.key) == .lt;
}

fn label(kind: Kind) []const u8 {
    return switch (kind) {
        .fail => "FAIL",
        .warn => "WARN",
        .skip => "SKIP",
        .reached => "REACHED",
        .pass => "PASS",
        .none => "NONE",
        .dry => "DRY",
    };
}

/// The first line of "text", at most 100 bytes of it.
fn firstLine(text: []const u8) []const u8 {
    const end = std.mem.findScalar(u8, text, '\n') orelse text.len;
    return text[0..@min(end, 100)];
}

fn writeDetails(report: *std.Io.Writer, key: []const u8, l: Line) !void {
    try report.print("== {s}: {s}\n", .{ key, label(l.result) });
    if (l.method.len > 0) try report.print("method: {s}\n", .{l.method});
    if (l.url.len > 0) try report.print("url: {s}\n", .{l.url});
    if (l.reason.len > 0) try report.print("reason: {s}\n", .{l.reason});
    if (l.http_status) |status| try report.print("http status: {d}\n", .{status});
    if (l.code.len > 0) try report.print("code: {s}\n", .{l.code});
    if (l.message.len > 0) try report.print("message: {s}\n", .{l.message});
    for (l.unknown) |field| try report.print("unknown field: {s}\n", .{field});
    try report.writeByte('\n');
}

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(arena);
    if (args.len < 2 or (args.len - 2) % 2 != 0) {
        std.debug.print("usage: smoke_runner <report> [<module key> <probe output>]...\n", .{});
        return 2;
    }
    const cwd = std.Io.Dir.cwd();
    const inputs = try arena.alloc(Input, (args.len - 2) / 2);
    for (inputs, 0..) |*input, i| input.* = .{
        .key = args[2 + 2 * i],
        .text = cwd.readFileAlloc(io, args[3 + 2 * i], arena, .limited(1 << 26)) catch null,
    };
    var report: std.Io.Writer.Allocating = .init(arena);
    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(io, &buffer);
    const failed = try summarize(arena, inputs, &stdout.interface, &report.writer);
    const report_path = args[1];
    if (std.fs.path.dirname(report_path)) |dir| try cwd.createDirPath(io, dir);
    try cwd.writeFile(io, .{ .sub_path = report_path, .data = report.written() });
    try stdout.interface.print("details: {s}\n", .{report_path});
    try stdout.interface.flush();
    return if (failed) 1 else 0;
}
