# Secret Manager End-to-End Slice Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use orchestration:sdd (recommended), orchestration:sdd-slim (mechanical low-risk work), or orchestration:exec-plan (separate session) to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Build a generated Zig client for Google Secret Manager that calls the real API using the local `gcloud` login or a metadata server.

**Architecture:** A Zig generator reads `protoc` descriptor sets and writes thin client code. That code calls a hand-written runtime in three layers: `gax` (transport, errors, retries), `auth` (credentials) and `wkt` (well-known types and a reflection-based ProtoJSON codec). Transport is REST/JSON over `std.http.Client`.

**Tech Stack:** Zig 0.17.1 standard library, `protoc` 36.0 (regeneration only), GitHub Actions.

**Spec:** `docs/orchestration/specs/2026-12-12-secret-manager-slice-design.md`

## Global Constraints

- Zig version: exactly 0.17.1; `minimum_zig_version = "0.17.1"` in `build.zig.zon`; CI uses 0.17.1.
- Package name `google_cloud`, version `0.1.0`.
- No third-party Zig packages and no libc requirement. The only `build.zig.zon` dependency is googleapis, marked `lazy` and requested only when the `-Dregenerate` build option is set.
- googleapis pinned to commit `b958589b4265234f5052c120077ca729f9e372e7`.
- `protoc` 36.0, needed only to regenerate client code or golden-test descriptor sets; library users and `zig build test` need only Zig.
- Supported platforms: Linux and macOS, on x86_64 and aarch64.
- Module names: `google_cloud_wkt`, `google_cloud_gax`, `google_cloud_auth`, `google_cloud_secretmanager_v1`, `google_iam_v1`, `google_rpc`, `google_type`.
- Dependency direction: generated → gax → auth → wkt. No module imports one to its left. Generated modules may import other generated modules without cycles.
- Generated files live only under `src/generated/`, start with a "generated, do not edit" header, and note that they derive from googleapis under Apache-2.0. `LICENSE-APACHE` holds that license text.
- Tokens, credential file contents, and request or response bodies are never logged or placed in diagnostics. The only exceptions, allowed in diagnostics but never logged by the library, are the parsed `error.message` and `error.details` of a failed RPC, the token endpoint's `error` and `error_description`, and the `type` value of a credential file.
- Libraries never create threads or an `Io` instance; callers supply `std.Io` and `std.mem.Allocator`.

## Spec Coverage

| Requirement | Task(s) |
|---|---|
| R1: `generate -Dregenerate` is reproducible; nothing else fetches googleapis | Tasks 8, 10, 12 |
| R2: only reachable messages, one module per package | Tasks 9, 10 |
| R3: unsupported protos are rejected by name | Task 9 |
| R4: proto comments become doc comments | Task 9 |
| R5: one method per RPC (17) | Task 10 |
| R6: `Response(T)` with one `deinit`; `void` for `Empty` | Tasks 7, 10 |
| R7: pagers by page and by item | Tasks 7, 10 |
| R8: one client used from several tasks | Task 7 |
| R9: ProtoJSON rules | Tasks 1, 2 |
| R10: unknown fields ignored, unknown enum values kept | Tasks 2, 10 |
| R11: first matching HTTP binding, else `error.InvalidRequest` | Tasks 6, 7, 10 |
| R12: canonical errors and diagnostics | Tasks 5, 7 |
| R13: one total time limit, 60s by default | Tasks 7, 8, 10 |
| R14: retry defaults and overrides | Tasks 5, 7, 8, 10 |
| R15: cancellation | Task 7 |
| R16: redirects not followed | Task 7 |
| R17: ADC lookup order | Task 4 |
| R18: token cache and refresh | Task 3 |
| R19: quota project header | Tasks 3, 4, 7 |
| R20: `http://` endpoints refused unless allowed | Task 7 |
| R21: offline `zig build test` | Tasks 3, 8, 12 |
| R22: live test | Task 11 |
| R23: CI | Task 12 |

## Notes for Implementers

- Run every command from the repository root. Check that `zig version` prints `0.17.1` before starting.
- Zig 0.17.1's standard library differs from most published examples. When unsure, read the source under the `std_dir` that `zig env` prints.
- Copy the code blocks exactly. They were compiled and run in this order on macOS (aarch64) before the plan was written.
- For `build.zig` and `build.zig.zon`, steps give replacements. Each "Replace" text occurs exactly once in the file at that point.
- Zig leaves cached suites out of its totals, so compare the line for the named suite, not the total at the top. A suite may print `cached` if nothing it depends on has changed since it last passed.
- Do not add tool or co-author trailers to commit messages. Do not push.

---

### Task 1: Package scaffold and well-known types

**Implements:** R9 (string forms)

**Files:**
- Create: `.gitignore`
- Create: `build.zig.zon`
- Create: `build.zig`
- Create: `src/wkt/root.zig`
- Test: `src/wkt/types_test.zig`
- Create: `src/wkt/types.zig`

**Interfaces:**
- Consumes: nothing
- Produces:
  - Module `google_cloud_wkt` with `Timestamp{seconds: i64, nanos: i32}`, `Duration{seconds: i64, nanos: i32}` (and `Duration.fromSeconds(i64)`), `FieldMask{paths: []const []const u8}`, `Empty{}`, `Any{json: []const u8}`, and `Map(V)` with `entries: []const Entry{key, value}`, `get(key) ?V` and the marker `ProtoMapValue`.
  - `Timestamp.parse(text)`, `Duration.parse(text)` and `FieldMask.parse(arena, text)`, which return `ParseError = error{InvalidProtoJson, OutOfMemory}`. Each type also has `format(w)` for `{f}`.
  - In `build.zig`: the `test` step and `addTest(b, step, name, module)`.

- [ ] **Step 1: Write the build files and the failing test**

`.gitignore`:

```text
.zig-cache/
zig-out/
zig-pkg/
```

`build.zig.zon`:

```zig
.{
    .name = .google_cloud,
    .version = "0.1.0",
    .fingerprint = 0xabb11fdb32e3edc3,
    .minimum_zig_version = "0.17.1",
    .dependencies = .{},
    .paths = .{
        "build.zig",
        "build.zig.zon",
        "src",
        "LICENSE",
        "LICENSE-APACHE",
    },
}
```

`build.zig`:

```zig
const std = @import("std");

pub fn build(b: *std.Build) !void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const wkt = b.addModule("google_cloud_wkt", .{
        .root_source_file = b.path("src/wkt/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    const test_step = b.step("test", "Run all offline tests");
    addTest(b, test_step, "wkt", wkt);
}

fn addTest(b: *std.Build, step: *std.Build.Step, name: []const u8, module: *std.Build.Module) void {
    const compile = b.addTest(.{ .name = name, .root_module = module });
    step.dependOn(&b.addRunArtifact(compile).step);
}
```

`src/wkt/root.zig`:

```zig
//! Protobuf well-known types and the ProtoJSON codec shared by every client.

const types = @import("types.zig");

pub const Any = types.Any;
pub const Duration = types.Duration;
pub const Empty = types.Empty;
pub const FieldMask = types.FieldMask;
pub const Map = types.Map;
pub const Timestamp = types.Timestamp;

test {
    _ = @import("types_test.zig");
}
```

`src/wkt/types_test.zig`:

```zig
const std = @import("std");
const testing = std.testing;
const types = @import("types.zig");
const Duration = types.Duration;
const FieldMask = types.FieldMask;
const Timestamp = types.Timestamp;

test "Timestamp formats as RFC 3339 with 0, 3, 6 or 9 fractional digits" {
    try testing.expectFmt("1970-01-01T00:00:00Z", "{f}", .{Timestamp{}});
    try testing.expectFmt("2024-02-29T12:34:56.500Z", "{f}", .{Timestamp{ .seconds = 1709210096, .nanos = 500_000_000 }});
    try testing.expectFmt("1970-01-01T00:00:00.000001Z", "{f}", .{Timestamp{ .nanos = 1_000 }});
    try testing.expectFmt("1969-12-31T23:59:59.000000001Z", "{f}", .{Timestamp{ .seconds = -1, .nanos = 1 }});
    try testing.expectFmt("0001-01-01T00:00:00Z", "{f}", .{Timestamp{ .seconds = -62135596800 }});
    try testing.expectFmt("9999-12-31T23:59:59Z", "{f}", .{Timestamp{ .seconds = 253402300799 }});
}

test "Timestamp parses offsets and fractions" {
    try testing.expectEqual(Timestamp{ .seconds = 1709210096, .nanos = 500_000_000 }, try Timestamp.parse("2024-02-29T12:34:56.5Z"));
    try testing.expectEqual(Timestamp{ .seconds = 1709210096 }, try Timestamp.parse("2024-02-29T14:34:56+02:00"));
    try testing.expectEqual(Timestamp{ .seconds = 1709210096 }, try Timestamp.parse("2024-02-29T07:04:56-05:30"));
    try testing.expectEqual(Timestamp{ .seconds = -62135596800 }, try Timestamp.parse("0001-01-01T00:00:00Z"));
}

test "Timestamp rejects malformed text" {
    const bad = [_][]const u8{
        "",                        "2024-02-30T00:00:00Z", "2023-02-29T00:00:00Z",            "2024-13-01T00:00:00Z",
        "2024-01-01T24:00:00Z",    "2024-01-01 00:00:00Z", "2024-01-01T00:00:00",             "2024-01-01T00:00:00.Z",
        "2024-01-01T00:00:00+2:0", "0000-01-01T00:00:00Z", "2024-01-01T00:00:00.1234567890Z",
    };
    for (bad) |text| try testing.expectError(error.InvalidProtoJson, Timestamp.parse(text));
}

test "Duration formats and parses decimal seconds" {
    const cases = [_]struct { Duration, []const u8 }{
        .{ .{}, "0s" },
        .{ .{ .seconds = 3600 }, "3600s" },
        .{ .{ .seconds = 1, .nanos = 500_000_000 }, "1.500s" },
        .{ .{ .seconds = -1, .nanos = -500_000_000 }, "-1.500s" },
        .{ .{ .nanos = -1 }, "-0.000000001s" },
    };
    for (cases) |case| {
        try testing.expectFmt(case[1], "{f}", .{case[0]});
        try testing.expectEqual(case[0], try Duration.parse(case[1]));
    }
    for ([_][]const u8{ "", "s", "1", "1.s", "--1s", "1h", "315576000001s" }) |text| {
        try testing.expectError(error.InvalidProtoJson, Duration.parse(text));
    }
}

test "FieldMask converts between snake_case and lowerCamelCase" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const mask: FieldMask = .{ .paths = &.{ "labels", "version_aliases", "rotation.next_rotation_time" } };
    try testing.expectFmt("labels,versionAliases,rotation.nextRotationTime", "{f}", .{mask});
    const parsed = try FieldMask.parse(arena_state.allocator(), "labels,versionAliases,rotation.nextRotationTime");
    try testing.expectEqual(mask.paths.len, parsed.paths.len);
    for (mask.paths, parsed.paths) |a, b| try testing.expectEqualStrings(a, b);
    try testing.expectError(error.InvalidProtoJson, FieldMask.parse(arena_state.allocator(), "version_aliases"));
}

test "Map.get returns the last duplicate" {
    const map: types.Map(i64) = .{ .entries = &.{
        .{ .key = "a", .value = 1 }, .{ .key = "b", .value = 2 }, .{ .key = "a", .value = 3 },
    } };
    try testing.expectEqual(3, map.get("a"));
    try testing.expectEqual(null, map.get("c"));
}
```

- [ ] **Step 2: Run the tests to verify they fail**

Run:

```bash
zig build test
```

Expected: FAIL, and the output contains `types.zig`.

- [ ] **Step 3: Implement the types**

`src/wkt/types.zig`:

```zig
//! Hand-written Zig versions of the protobuf well-known types.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;

pub const ParseError = error{InvalidProtoJson} || Allocator.Error;

/// google.protobuf.Empty
pub const Empty = struct {};

/// google.protobuf.Any, kept as the text of its JSON object. The text is sent
/// as it is, so it must be valid JSON.
pub const Any = struct {
    json: []const u8 = "{}",
};

/// A protobuf map with string keys. Build one with a struct literal:
/// ".{ .entries = &.{.{ .key = "env", .value = "prod" }} }".
pub fn Map(comptime V: type) type {
    return struct {
        entries: []const Entry = &.{},

        pub const Entry = struct { key: []const u8, value: V };
        pub const ProtoMapValue = V;

        /// Returns the value for "key". If the key is repeated, the last one wins.
        pub fn get(map: @This(), key: []const u8) ?V {
            var i = map.entries.len;
            while (i > 0) {
                i -= 1;
                if (std.mem.eql(u8, map.entries[i].key, key)) return map.entries[i].value;
            }
            return null;
        }
    };
}

/// google.protobuf.Timestamp: seconds and nanoseconds since the Unix epoch.
pub const Timestamp = struct {
    seconds: i64 = 0,
    nanos: i32 = 0,

    const min_seconds = -62135596800; // 0001-01-01T00:00:00Z
    const max_seconds = 253402300799; // 9999-12-31T23:59:59Z

    pub fn isValid(t: Timestamp) bool {
        return t.seconds >= min_seconds and t.seconds <= max_seconds and t.nanos >= 0 and t.nanos <= 999_999_999;
    }

    /// Writes RFC 3339 in UTC with 0, 3, 6 or 9 fractional digits.
    pub fn format(t: Timestamp, w: *Writer) Writer.Error!void {
        const seconds = std.math.clamp(t.seconds, min_seconds, max_seconds);
        const days = @divFloor(seconds, std.time.s_per_day);
        const in_day: u32 = @intCast(@mod(seconds, std.time.s_per_day));
        const date = civilFromDays(days);
        try w.print("{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}", .{
            date.year, date.month, date.day, in_day / 3600, in_day / 60 % 60, in_day % 60,
        });
        try writeFraction(w, @intCast(std.math.clamp(t.nanos, 0, 999_999_999)));
        try w.writeByte('Z');
    }

    pub fn parse(text: []const u8) ParseError!Timestamp {
        if (text.len < "0001-01-01T00:00:00Z".len) return error.InvalidProtoJson;
        if (text[4] != '-' or text[7] != '-' or text[13] != ':' or text[16] != ':' or
            (text[10] != 'T' and text[10] != 't')) return error.InvalidProtoJson;
        const year = try digits(text[0..4]);
        const month = try digits(text[5..7]);
        const day = try digits(text[8..10]);
        const hour = try digits(text[11..13]);
        const minute = try digits(text[14..16]);
        const second = try digits(text[17..19]);
        if (year < 1 or month < 1 or month > 12 or day < 1 or day > daysInMonth(year, month) or
            hour > 23 or minute > 59 or second > 59) return error.InvalidProtoJson;

        var rest = text[19..];
        var nanos: i32 = 0;
        if (rest[0] == '.') {
            const end = std.mem.findNonePos(u8, rest, 1, "0123456789") orelse return error.InvalidProtoJson;
            nanos = try parseFraction(rest[1..end]);
            rest = rest[end..];
        }
        const offset_seconds: i64 = if (rest.len == 1 and (rest[0] == 'Z' or rest[0] == 'z')) 0 else offset: {
            if (rest.len != 6 or rest[3] != ':' or (rest[0] != '+' and rest[0] != '-')) return error.InvalidProtoJson;
            const off_hour = try digits(rest[1..3]);
            const off_minute = try digits(rest[4..6]);
            if (off_hour > 23 or off_minute > 59) return error.InvalidProtoJson;
            const magnitude: i64 = off_hour * 3600 + off_minute * 60;
            break :offset if (rest[0] == '-') -magnitude else magnitude;
        };
        const seconds = daysFromCivil(year, month, day) * std.time.s_per_day +
            hour * 3600 + minute * 60 + second - offset_seconds;
        if (seconds < min_seconds or seconds > max_seconds) return error.InvalidProtoJson;
        return .{ .seconds = seconds, .nanos = nanos };
    }
};

/// google.protobuf.Duration. Both fields share the same sign.
pub const Duration = struct {
    seconds: i64 = 0,
    nanos: i32 = 0,

    const max_seconds = 315_576_000_000;

    pub fn fromSeconds(seconds: i64) Duration {
        return .{ .seconds = seconds };
    }

    pub fn isValid(d: Duration) bool {
        const same_sign = (d.seconds <= 0 or d.nanos >= 0) and (d.seconds >= 0 or d.nanos <= 0);
        return same_sign and @abs(d.seconds) <= max_seconds and @abs(d.nanos) <= 999_999_999;
    }

    /// Writes decimal seconds ending in "s", such as "3600s" or "-1.500s".
    pub fn format(d: Duration, w: *Writer) Writer.Error!void {
        if (d.seconds < 0 or d.nanos < 0) try w.writeByte('-');
        try w.print("{d}", .{@abs(d.seconds)});
        try writeFraction(w, @min(@abs(d.nanos), 999_999_999));
        try w.writeByte('s');
    }

    pub fn parse(text: []const u8) ParseError!Duration {
        if (text.len < 2 or text[text.len - 1] != 's') return error.InvalidProtoJson;
        const negative = text[0] == '-';
        const body = text[@intFromBool(negative) .. text.len - 1];
        const dot = std.mem.findScalar(u8, body, '.');
        const seconds = try digits(body[0 .. dot orelse body.len]);
        const nanos = if (dot) |i| try parseFraction(body[i + 1 ..]) else 0;
        if (seconds > max_seconds) return error.InvalidProtoJson;
        return if (negative) .{ .seconds = -seconds, .nanos = -nanos } else .{ .seconds = seconds, .nanos = nanos };
    }
};

/// google.protobuf.FieldMask. Paths use proto field names, such as "version_aliases".
pub const FieldMask = struct {
    paths: []const []const u8 = &.{},

    /// Returns whether every path survives the conversion to lowerCamelCase.
    pub fn isValid(m: FieldMask) bool {
        for (m.paths) |path| {
            if (path.len == 0) return false;
            if (std.mem.eql(u8, path, "*")) continue;
            for (path, 0..) |c, i| switch (c) {
                'a'...'z', '0'...'9', '.' => {},
                '_' => if (i + 1 == path.len or !std.ascii.isLower(path[i + 1])) return false,
                else => return false,
            };
        }
        return true;
    }

    /// Writes comma-separated lowerCamelCase paths.
    pub fn format(m: FieldMask, w: *Writer) Writer.Error!void {
        for (m.paths, 0..) |path, i| {
            if (i > 0) try w.writeByte(',');
            var upper_next = false;
            for (path) |c| {
                if (c == '_') {
                    upper_next = true;
                } else {
                    try w.writeByte(if (upper_next) std.ascii.toUpper(c) else c);
                    upper_next = false;
                }
            }
        }
    }

    pub fn parse(arena: Allocator, text: []const u8) ParseError!FieldMask {
        if (text.len == 0) return .{};
        var paths: std.ArrayList([]const u8) = .empty;
        var it = std.mem.splitScalar(u8, text, ',');
        while (it.next()) |camel| {
            var path: std.ArrayList(u8) = .empty;
            for (camel) |c| {
                if (c == '_') return error.InvalidProtoJson;
                if (std.ascii.isUpper(c)) try path.append(arena, '_');
                try path.append(arena, std.ascii.toLower(c));
            }
            try paths.append(arena, path.items);
        }
        return .{ .paths = paths.items };
    }
};

fn digits(text: []const u8) error{InvalidProtoJson}!i64 {
    if (text.len == 0) return error.InvalidProtoJson;
    for (text) |c| if (!std.ascii.isDigit(c)) return error.InvalidProtoJson;
    return std.fmt.parseInt(i64, text, 10) catch error.InvalidProtoJson;
}

fn parseFraction(text: []const u8) error{InvalidProtoJson}!i32 {
    if (text.len > 9) return error.InvalidProtoJson;
    var nanos = try digits(text);
    for (text.len..9) |_| nanos *= 10;
    return @intCast(nanos);
}

fn writeFraction(w: *Writer, nanos: u32) Writer.Error!void {
    if (nanos == 0) return;
    if (nanos % 1_000_000 == 0) return w.print(".{d:0>3}", .{nanos / 1_000_000});
    if (nanos % 1_000 == 0) return w.print(".{d:0>6}", .{nanos / 1_000});
    return w.print(".{d:0>9}", .{nanos});
}

fn daysInMonth(year: i64, month: i64) i64 {
    return switch (month) {
        4, 6, 9, 11 => 30,
        2 => if (@mod(year, 4) == 0 and (@mod(year, 100) != 0 or @mod(year, 400) == 0)) 29 else 28,
        else => 31,
    };
}

/// Days since 1970-01-01 in the proleptic Gregorian calendar. Years are
/// counted from March so that leap days fall at the end of a year.
fn daysFromCivil(year: i64, month: i64, day: i64) i64 {
    const y = if (month <= 2) year - 1 else year;
    const era = @divFloor(y, 400);
    const year_of_era = y - era * 400;
    const month_from_march = @mod(month + 9, 12);
    const day_of_year = @divFloor(153 * month_from_march + 2, 5) + day - 1;
    const day_of_era = year_of_era * 365 + @divFloor(year_of_era, 4) - @divFloor(year_of_era, 100) + day_of_year;
    return era * 146097 + day_of_era - 719468;
}

const Civil = struct { year: u32, month: u32, day: u32 };

/// Inverse of daysFromCivil.
fn civilFromDays(days: i64) Civil {
    const z = days + 719468;
    const era = @divFloor(z, 146097);
    const day_of_era = z - era * 146097;
    const year_of_era = @divFloor(day_of_era - @divFloor(day_of_era, 1460) +
        @divFloor(day_of_era, 36524) - @divFloor(day_of_era, 146096), 365);
    const day_of_year = day_of_era - (365 * year_of_era + @divFloor(year_of_era, 4) - @divFloor(year_of_era, 100));
    const month_from_march = @divFloor(5 * day_of_year + 2, 153);
    const day = day_of_year - @divFloor(153 * month_from_march + 2, 5) + 1;
    const month = if (month_from_march < 10) month_from_march + 3 else month_from_march - 9;
    const year = year_of_era + era * 400 + @intFromBool(month <= 2);
    return .{ .year = @intCast(year), .month = @intCast(month), .day = @intCast(day) };
}
```

- [ ] **Step 4: Run the tests to verify they pass**

Run:

```bash
zig build test --summary all
```

Expected: PASS, and the output contains `run test wkt 7 pass`.

- [ ] **Step 5: Commit**

```bash
git add .gitignore build.zig build.zig.zon src
git commit -m "Add package scaffold and protobuf well-known types"
```

### Task 2: ProtoJSON codec

**Implements:** R9, R10

**Files:**
- Test: `src/wkt/json_test.zig`
- Modify: `src/wkt/root.zig` — public declarations and the `test` block (whole file shown)
- Create: `src/wkt/json.zig`

**Interfaces:**
- Consumes: the types from Task 1 (`@import("types.zig")`)
- Produces:
  - `wkt.Meta{bytes: []const []const u8, json_names: []const JsonName{field, json}}`; a message declares `pub const proto_meta: wkt.Meta` when it needs one.
  - `wkt.json.encodeAlloc(gpa, message) ![]u8`, `wkt.json.encodeExcludingAlloc(gpa, message, exclude: []const []const u8) ![]u8`, and `wkt.json.decode(T, arena, text) DecodeError!T` where `DecodeError = error{InvalidProtoJson, OutOfMemory}`.
  - For Task 6: `findInvalid(message) ?[]const u8`, which names a field JSON cannot represent, and the comptime helpers `jsonName(T, name)`, `isBytes(T, name)`, `isUnset(value)`, `isMap(T)`, `isStringLike(T)` and `isOneof(T)`.

- [ ] **Step 1: Write the failing test**

`src/wkt/json_test.zig`:

```zig
const std = @import("std");
const testing = std.testing;
const json = @import("json.zig");
const types = @import("types.zig");

const Color = enum(i32) { color_unspecified = 0, red = 1, blue = 2, _ };

const Child = struct { name: []const u8 = "", parent: ?*const Child = null };

const Sample = struct {
    text: []const u8 = "",
    data: []const u8 = "",
    chunks: []const []const u8 = &.{},
    small_int: i32 = 0,
    big_int: i64 = 0,
    big_uint: u64 = 0,
    maybe_int: ?i64 = null,
    ratio: f64 = 0,
    flag: bool = false,
    color: Color = .color_unspecified,
    colors: []const Color = &.{},
    child: ?Child = null,
    children: []const Child = &.{},
    labels: types.Map([]const u8) = .{},
    aliases: types.Map(i64) = .{},
    blobs: types.Map([]const u8) = .{},
    create_time: ?types.Timestamp = null,
    ttl: ?types.Duration = null,
    mask: ?types.FieldMask = null,
    details: []const types.Any = &.{},
    choice: ?ChoiceOneof = null,
    renamed: []const u8 = "",

    pub const ChoiceOneof = union(enum) {
        pick_text: []const u8,
        pick_data: []const u8,
        pick_child: Child,

        pub const proto_meta: json.Meta = .{ .bytes = &.{"pick_data"} };
    };

    pub const proto_meta: json.Meta = .{
        .bytes = &.{ "data", "chunks", "blobs" },
        .json_names = &.{.{ .field = "renamed", .json = "customName" }},
    };
};

fn expectEncoded(expected: []const u8, message: Sample) !void {
    const text = try json.encodeAlloc(testing.allocator, message);
    defer testing.allocator.free(text);
    try testing.expectEqualStrings(expected, text);
}

const Decoded = struct {
    arena: std.heap.ArenaAllocator,
    value: Sample,

    fn init(text: []const u8) !Decoded {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        errdefer arena.deinit();
        const value = try json.decode(Sample, arena.allocator(), text);
        return .{ .arena = arena, .value = value };
    }

    fn deinit(d: *Decoded) void {
        d.arena.deinit();
    }
};

fn expectInvalid(text: []const u8) !void {
    try testing.expectError(error.InvalidProtoJson, Decoded.init(text));
}

/// Encodes to exactly "text", and "text" decodes to a message that encodes the same way.
fn expectRoundTrip(text: []const u8, message: Sample) !void {
    try expectEncoded(text, message);
    var decoded = try Decoded.init(text);
    defer decoded.deinit();
    try expectEncoded(text, decoded.value);
}

test "defaults and nulls are omitted, and null reads as the default" {
    try expectEncoded("{}", .{});
    var decoded = try Decoded.init(
        \\{"text":null,"bigInt":null,"child":null,"colors":null,"choice":null,"pickText":null}
    );
    defer decoded.deinit();
    try expectEncoded("{}", decoded.value);
}

test "an explicitly set optional zero is kept" {
    try expectRoundTrip(
        \\{"maybeInt":"0"}
    , .{ .maybe_int = 0 });
}

test "names are lowerCamelCase or overridden, and proto names are accepted" {
    try expectRoundTrip(
        \\{"smallInt":7,"customName":"x"}
    , .{ .small_int = 7, .renamed = "x" });
    var decoded = try Decoded.init(
        \\{"small_int":7,"renamed":"x"}
    );
    defer decoded.deinit();
    try testing.expectEqual(7, decoded.value.small_int);
    try testing.expectEqualStrings("x", decoded.value.renamed);
}

test "64-bit integers are strings, and both notations are accepted" {
    try expectRoundTrip(
        \\{"bigInt":"-9223372036854775808","bigUint":"18446744073709551615"}
    , .{ .big_int = std.math.minInt(i64), .big_uint = std.math.maxInt(u64) });
    var decoded = try Decoded.init(
        \\{"smallInt":"12","bigInt":34,"maybeInt":1e3,"bigUint":5.0}
    );
    defer decoded.deinit();
    try testing.expectEqual(12, decoded.value.small_int);
    try testing.expectEqual(34, decoded.value.big_int);
    try testing.expectEqual(1000, decoded.value.maybe_int);
    try testing.expectEqual(5, decoded.value.big_uint);
}

test "bad integers are rejected" {
    try expectInvalid("{\"smallInt\":2147483648}");
    try expectInvalid("{\"bigUint\":\"-1\"}");
    try expectInvalid("{\"smallInt\":1.5}");
    try expectInvalid("{\"smallInt\":\"abc\"}");
    try expectInvalid("{\"smallInt\":true}");
    try expectInvalid("{\"smallInt\":\"1_0\"}");
}

test "bytes are base64, and every alphabet and padding is accepted" {
    try expectRoundTrip(
        \\{"data":"+/8=","chunks":["AQ=="],"blobs":{"k":"Ag=="}}
    , .{ .data = "\xfb\xff", .chunks = &.{"\x01"}, .blobs = .{ .entries = &.{.{ .key = "k", .value = "\x02" }} } });
    for ([_][]const u8{ "+/8=", "+/8", "-_8=", "-_8" }) |text| {
        var buffer: [64]u8 = undefined;
        var decoded = try Decoded.init(try std.fmt.bufPrint(&buffer, "{{\"data\":\"{s}\"}}", .{text}));
        defer decoded.deinit();
        try testing.expectEqualStrings("\xfb\xff", decoded.value.data);
    }
    try expectInvalid("{\"data\":\"*\"}");
}

test "floats support non-finite values" {
    try expectEncoded("{\"ratio\":\"Infinity\"}", .{ .ratio = std.math.inf(f64) });
    try expectEncoded("{\"ratio\":\"-Infinity\"}", .{ .ratio = -std.math.inf(f64) });
    try expectEncoded("{\"ratio\":\"NaN\"}", .{ .ratio = std.math.nan(f64) });
    try expectRoundTrip("{\"ratio\":1.5}", .{ .ratio = 1.5 });
    var decoded = try Decoded.init("{\"ratio\":\"NaN\"}");
    defer decoded.deinit();
    try testing.expect(std.math.isNan(decoded.value.ratio));
    try expectInvalid("{\"ratio\":\"nan\"}");
}

test "enums are integers, unknown integers survive, unknown names read as zero" {
    try expectRoundTrip("{\"color\":9999,\"colors\":[1,2]}", .{ .color = @fromBackingInt(9999), .colors = &.{ .red, .blue } });
    var decoded = try Decoded.init("{\"color\":\"BLUE\",\"colors\":[\"NOT_A_COLOR\"]}");
    defer decoded.deinit();
    try testing.expectEqual(Color.blue, decoded.value.color);
    try testing.expectEqual(Color.color_unspecified, decoded.value.colors[0]);
}

test "messages, recursive messages, repeated messages and maps" {
    const leaf: Child = .{ .name = "leaf" };
    try expectRoundTrip(
        \\{"child":{"name":"a","parent":{"name":"leaf"}},"children":[{},{"name":"b"}],"labels":{"env":"prod"},"aliases":{"v1":"1"}}
    , .{
        .child = .{ .name = "a", .parent = &leaf },
        .children = &.{ .{}, .{ .name = "b" } },
        .labels = .{ .entries = &.{.{ .key = "env", .value = "prod" }} },
        .aliases = .{ .entries = &.{.{ .key = "v1", .value = 1 }} },
    });
}

test "well-known types" {
    try expectRoundTrip(
        \\{"createTime":"1970-01-01T00:00:01Z","ttl":"3600s","mask":"labels,versionAliases","details":[{"@type":"t","n":1}]}
    , .{
        .create_time = .{ .seconds = 1 },
        .ttl = .{ .seconds = 3600 },
        .mask = .{ .paths = &.{ "labels", "version_aliases" } },
        .details = &.{.{ .json = "{\"@type\":\"t\",\"n\":1}" }},
    });
    try expectInvalid("{\"createTime\":\"yesterday\"}");
}

test "oneof members are written flat, and setting two is an error" {
    try expectRoundTrip("{\"pickText\":\"\"}", .{ .choice = .{ .pick_text = "" } });
    try expectRoundTrip("{\"pickData\":\"AQ==\"}", .{ .choice = .{ .pick_data = "\x01" } });
    try expectRoundTrip("{\"pickChild\":{\"name\":\"c\"}}", .{ .choice = .{ .pick_child = .{ .name = "c" } } });
    try expectInvalid("{\"pickText\":\"a\",\"pickData\":\"AQ==\"}");
}

test "unknown fields are ignored, and wrong shapes are errors" {
    var decoded = try Decoded.init("{\"text\":\"a\",\"brandNew\":{\"x\":[1,2]},\"pickFuture\":{}}");
    defer decoded.deinit();
    try testing.expectEqualStrings("a", decoded.value.text);
    for ([_][]const u8{ "", "[]", "{", "{\"text\":1}", "{\"children\":{}}", "{\"labels\":[]}", "{\"flag\":\"true\"}" }) |text| {
        try expectInvalid(text);
    }
}

test "strings are escaped" {
    try expectRoundTrip("{\"text\":\"a\\\"b\\n\"}", .{ .text = "a\"b\n" });
}

test "encodeExcludingAlloc omits top-level fields" {
    const text = try json.encodeExcludingAlloc(testing.allocator, Sample{ .text = "a", .small_int = 1 }, &.{"text"});
    defer testing.allocator.free(text);
    try testing.expectEqualStrings("{\"smallInt\":1}", text);
}

test "values that JSON cannot represent are found at any depth" {
    const bad_child: Child = .{ .name = "\xff" };
    const cases = [_]struct { Sample, ?[]const u8 }{
        .{ .{}, null },
        .{ .{ .data = "\xff", .text = "\u{e9}", .choice = .{ .pick_data = "\xff" } }, null },
        .{ .{ .text = "\xff" }, "text" },
        .{ .{ .choice = .{ .pick_text = "\xff" } }, "pick_text" },
        .{ .{ .child = .{ .parent = &bad_child } }, "name" },
        .{ .{ .children = &.{bad_child} }, "name" },
        .{ .{ .labels = .{ .entries = &.{.{ .key = "\xff", .value = "" }} } }, "labels" },
        .{ .{ .labels = .{ .entries = &.{.{ .key = "k", .value = "\xff" }} } }, "labels" },
        .{ .{ .create_time = .{ .nanos = -5 } }, "create_time" },
        .{ .{ .create_time = .{ .seconds = 253402300800 } }, "create_time" },
        .{ .{ .ttl = .{ .seconds = -1, .nanos = -5 } }, null },
        .{ .{ .ttl = .{ .seconds = 1, .nanos = -5 } }, "ttl" },
        .{ .{ .mask = .{ .paths = &.{ "a.b_c", "*" } } }, null },
        .{ .{ .mask = .{ .paths = &.{"a\"b"} } }, "mask" },
        .{ .{ .mask = .{ .paths = &.{"camelCase"} } }, "mask" },
        .{ .{ .mask = .{ .paths = &.{"a_1"} } }, "mask" },
    };
    for (cases) |case| try testing.expectEqualDeep(case[1], json.findInvalid(case[0]));
}
```

`src/wkt/root.zig` (replace the whole file):

```zig
//! Protobuf well-known types and the ProtoJSON codec shared by every client.

const types = @import("types.zig");

pub const Any = types.Any;
pub const Duration = types.Duration;
pub const Empty = types.Empty;
pub const FieldMask = types.FieldMask;
pub const Map = types.Map;
pub const Timestamp = types.Timestamp;

pub const json = @import("json.zig");
pub const Meta = json.Meta;

test {
    _ = @import("types_test.zig");
    _ = @import("json_test.zig");
}
```

- [ ] **Step 2: Run the tests to verify they fail**

Run:

```bash
zig build test
```

Expected: FAIL, and the output contains `json.zig`.

- [ ] **Step 3: Implement the codec**

`src/wkt/json.zig`:

```zig
//! ProtoJSON encoding and decoding for generated messages, driven by comptime
//! reflection plus the small "proto_meta" declaration each message may carry.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Stringify = std.json.Stringify;
const Value = std.json.Value;
const types = @import("types.zig");

/// Facts about a message that its Zig field types cannot express. Generated
/// messages declare "pub const proto_meta: wkt.Meta" when they need one.
pub const Meta = struct {
    /// Fields of proto type "bytes". Other []const u8 fields are strings.
    bytes: []const []const u8 = &.{},
    /// Fields whose JSON name is not the lowerCamelCase form of their name.
    json_names: []const JsonName = &.{},

    pub const JsonName = struct { field: []const u8, json: []const u8 };
};

pub const DecodeError = types.ParseError;

/// Encodes "message" as ProtoJSON. The caller owns the result.
pub fn encodeAlloc(gpa: Allocator, message: anytype) Allocator.Error![]u8 {
    return encodeExcludingAlloc(gpa, message, &.{});
}

/// Like encodeAlloc, but omits the named top-level proto fields.
pub fn encodeExcludingAlloc(gpa: Allocator, message: anytype, exclude: []const []const u8) Allocator.Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var jw: Stringify = .{ .writer = &out.writer };
    writeMessage(&jw, message, exclude) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

/// Decodes ProtoJSON text into a T. All memory comes from "arena".
pub fn decode(comptime T: type, arena: Allocator, text: []const u8) DecodeError!T {
    const value = std.json.parseFromSliceLeaky(Value, arena, text, .{
        .parse_numbers = false,
        .duplicate_field_behavior = .use_last,
        .allocate = .alloc_always,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidProtoJson,
    };
    return readValue(T, arena, value, false);
}

/// Returns the JSON name of proto field "name" in T.
pub fn jsonName(comptime T: type, comptime name: []const u8) []const u8 {
    return comptime found: {
        for (metaOf(T).json_names) |entry| {
            if (std.mem.eql(u8, entry.field, name)) break :found entry.json;
        }
        break :found lowerCamel(name);
    };
}

/// Returns whether field "name" of T has proto type "bytes".
pub fn isBytes(comptime T: type, comptime name: []const u8) bool {
    return comptime for (metaOf(T).bytes) |entry| {
        if (std.mem.eql(u8, entry, name)) break true;
    } else false;
}

/// Returns whether ProtoJSON omits this field value.
pub fn isUnset(value: anytype) bool {
    const T = @TypeOf(value);
    return switch (@typeInfo(T)) {
        .optional => value == null,
        .int, .float => value == 0,
        .bool => !value,
        .@"enum" => @backingInt(value) == 0,
        .pointer => value.len == 0,
        .@"struct" => if (comptime isMap(T)) value.entries.len == 0 else @compileError("message fields must be optional: " ++ @typeName(T)),
        else => @compileError("unsupported field type " ++ @typeName(T)),
    };
}

pub fn isMap(comptime T: type) bool {
    return @typeInfo(T) == .@"struct" and @hasDecl(T, "ProtoMapValue");
}

/// Returns whether T is a well-known type written as a single JSON string.
pub fn isStringLike(comptime T: type) bool {
    return T == types.Timestamp or T == types.Duration or T == types.FieldMask;
}

/// Returns whether T is an optional tagged union, which represents a oneof.
pub fn isOneof(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .optional => |info| @typeInfo(info.child) == .@"union",
        else => false,
    };
}

/// Returns the name of the first field, at any depth, whose value ProtoJSON
/// cannot represent, such as a string that is not UTF-8.
pub fn findInvalid(message: anytype) ?[]const u8 {
    const T = @TypeOf(message);
    const info = @typeInfo(T).@"struct";
    inline for (info.field_names, info.field_types) |name, F| {
        const field = @field(message, name);
        if (comptime isOneof(F)) {
            if (field) |u| switch (u) {
                inline else => |payload, tag| {
                    const bytes = comptime isBytes(@TypeOf(u), @tagName(tag));
                    if (findInvalidValue(payload, @tagName(tag), bytes)) |invalid| return invalid;
                },
            };
        } else if (@typeInfo(F) == .optional) {
            if (field) |value| if (findInvalidValue(value, name, comptime isBytes(T, name))) |invalid| return invalid;
        } else {
            if (findInvalidValue(field, name, comptime isBytes(T, name))) |invalid| return invalid;
        }
    }
    return null;
}

fn findInvalidValue(value: anytype, name: []const u8, comptime bytes: bool) ?[]const u8 {
    const T = @TypeOf(value);
    switch (@typeInfo(T)) {
        .pointer => |info| {
            if (info.size == .one) return findInvalid(value.*);
            if (T == []const u8) return if (bytes or std.unicode.utf8ValidateSlice(value)) null else name;
            for (value) |item| if (findInvalidValue(item, name, bytes)) |invalid| return invalid;
            return null;
        },
        .@"struct" => {
            if (comptime isMap(T)) {
                for (value.entries) |entry| {
                    if (!std.unicode.utf8ValidateSlice(entry.key)) return name;
                    if (findInvalidValue(entry.value, name, bytes)) |invalid| return invalid;
                }
                return null;
            }
            if (comptime isStringLike(T)) return if (value.isValid()) null else name;
            return if (T == types.Any) null else findInvalid(value);
        },
        else => return null,
    }
}

fn metaOf(comptime T: type) Meta {
    return if (@hasDecl(T, "proto_meta")) T.proto_meta else .{};
}

fn lowerCamel(comptime name: []const u8) []const u8 {
    comptime var out: []const u8 = "";
    comptime var upper_next = false;
    inline for (name) |c| {
        if (c == '_') {
            upper_next = true;
        } else {
            out = out ++ &[_]u8{if (upper_next) std.ascii.toUpper(c) else c};
            upper_next = false;
        }
    }
    return out;
}

// Encoding

fn writeMessage(jw: *Stringify, message: anytype, exclude: []const []const u8) Stringify.Error!void {
    const T = @TypeOf(message);
    try jw.beginObject();
    const info = @typeInfo(T).@"struct";
    inline for (info.field_names, info.field_types) |name, F| {
        const field = @field(message, name);
        if (comptime isOneof(F)) {
            if (field) |u| switch (u) {
                inline else => |payload, tag| {
                    const member = @tagName(tag);
                    const U = @TypeOf(u);
                    if (!contains(exclude, member)) {
                        try jw.objectField(jsonName(U, member));
                        try writeValue(jw, payload, comptime isBytes(U, member));
                    }
                },
            };
        } else if (!isUnset(field) and !contains(exclude, name)) {
            try jw.objectField(jsonName(T, name));
            try writeValue(jw, if (@typeInfo(F) == .optional) field.? else field, comptime isBytes(T, name));
        }
    }
    try jw.endObject();
}

fn writeValue(jw: *Stringify, value: anytype, comptime bytes: bool) Stringify.Error!void {
    const T = @TypeOf(value);
    switch (@typeInfo(T)) {
        .int => |info| if (info.bits == 64) try jw.print("\"{d}\"", .{value}) else try jw.write(value),
        .float => {
            if (std.math.isNan(value)) return jw.write("NaN");
            if (std.math.isInf(value)) return jw.write(if (value > 0) "Infinity" else "-Infinity");
            try jw.write(value);
        },
        .bool => try jw.write(value),
        .@"enum" => try jw.write(@as(i32, @backingInt(value))),
        .pointer => |info| switch (info.size) {
            .one => try writeMessage(jw, value.*, &.{}),
            .slice => if (T != []const u8) {
                try jw.beginArray();
                for (value) |item| try writeValue(jw, item, bytes);
                try jw.endArray();
            } else if (bytes) {
                try jw.beginWriteRaw();
                try jw.writer.writeByte('"');
                try std.base64.standard.Encoder.encodeWriter(jw.writer, value);
                try jw.writer.writeByte('"');
                jw.endWriteRaw();
            } else try jw.write(value),
            else => comptime unreachable,
        },
        .@"struct" => if (comptime isMap(T)) {
            try jw.beginObject();
            for (value.entries) |entry| {
                try jw.objectField(entry.key);
                try writeValue(jw, entry.value, bytes);
            }
            try jw.endObject();
        } else if (comptime isStringLike(T)) {
            try jw.print("\"{f}\"", .{value});
        } else if (T == types.Any) {
            try jw.print("{s}", .{value.json});
        } else try writeMessage(jw, value, &.{}),
        else => @compileError("unsupported field type " ++ @typeName(T)),
    }
}

fn contains(names: []const []const u8, name: []const u8) bool {
    for (names) |candidate| if (std.mem.eql(u8, candidate, name)) return true;
    return false;
}

// Decoding

fn readMessage(comptime T: type, arena: Allocator, value: Value) DecodeError!T {
    if (value != .object) return error.InvalidProtoJson;
    const object = value.object;
    var message: T = .{};
    const info = @typeInfo(T).@"struct";
    inline for (info.field_names, info.field_types) |name, F| {
        if (comptime isOneof(F)) {
            const U = @typeInfo(F).optional.child;
            const members = @typeInfo(U).@"union";
            inline for (members.field_names, members.field_types) |member, M| {
                if (lookup(object, comptime jsonName(U, member), member)) |found| {
                    if (@field(message, name) != null) return error.InvalidProtoJson;
                    @field(message, name) = @unionInit(U, member, try readValue(M, arena, found, comptime isBytes(U, member)));
                }
            }
        } else if (lookup(object, comptime jsonName(T, name), name)) |found| {
            const V = if (@typeInfo(F) == .optional) @typeInfo(F).optional.child else F;
            @field(message, name) = try readValue(V, arena, found, comptime isBytes(T, name));
        }
    }
    return message;
}

fn lookup(object: std.json.ObjectMap, json_name: []const u8, proto_name: []const u8) ?Value {
    const found = object.get(json_name) orelse object.get(proto_name) orelse return null;
    return if (found == .null) null else found;
}

fn readValue(comptime T: type, arena: Allocator, value: Value, comptime bytes: bool) DecodeError!T {
    switch (@typeInfo(T)) {
        .int => return readInt(T, value),
        .float => return readFloat(T, value),
        .bool => return if (value == .bool) value.bool else error.InvalidProtoJson,
        .@"enum" => return readEnum(T, value),
        .pointer => |info| switch (info.size) {
            .one => {
                const child = try arena.create(info.child);
                child.* = try readMessage(info.child, arena, value);
                return child;
            },
            .slice => {
                if (T == []const u8) {
                    if (value != .string) return error.InvalidProtoJson;
                    return if (bytes) readBytes(arena, value.string) else value.string;
                }
                if (value != .array) return error.InvalidProtoJson;
                const items = try arena.alloc(info.child, value.array.items.len);
                for (items, value.array.items) |*item, element| item.* = try readValue(info.child, arena, element, bytes);
                return items;
            },
            else => comptime unreachable,
        },
        .@"struct" => {
            if (comptime isMap(T)) {
                if (value != .object) return error.InvalidProtoJson;
                const entries = try arena.alloc(T.Entry, value.object.count());
                for (entries, value.object.keys(), value.object.values()) |*entry, key, element| {
                    entry.* = .{ .key = key, .value = try readValue(T.ProtoMapValue, arena, element, bytes) };
                }
                return .{ .entries = entries };
            }
            if (comptime isStringLike(T)) {
                if (value != .string) return error.InvalidProtoJson;
                return if (T == types.FieldMask) types.FieldMask.parse(arena, value.string) else T.parse(value.string);
            }
            if (T == types.Any) {
                if (value != .object) return error.InvalidProtoJson;
                return .{ .json = try Stringify.valueAlloc(arena, value, .{}) };
            }
            return readMessage(T, arena, value);
        },
        else => @compileError("unsupported field type " ++ @typeName(T)),
    }
}

fn numberText(value: Value) ?[]const u8 {
    return switch (value) {
        .number_string, .string => |text| text,
        else => null,
    };
}

fn readInt(comptime T: type, value: Value) DecodeError!T {
    const text = numberText(value) orelse return error.InvalidProtoJson;
    if (std.mem.findAny(u8, text, "_+ ") == null) {
        if (std.fmt.parseInt(T, text, 10)) |parsed| return parsed else |err| switch (err) {
            error.Overflow => return error.InvalidProtoJson,
            error.InvalidCharacter => {},
        }
    }
    // ProtoJSON also allows integral values in float notation, such as 1.0 or 1e3.
    const float = try readFloat(f64, value);
    const limit = 9007199254740992; // 2^53: every integer up to here is exact.
    if (float != @trunc(float) or @abs(float) > limit) return error.InvalidProtoJson;
    return std.math.cast(T, @as(i64, @intFromFloat(float))) orelse error.InvalidProtoJson;
}

fn readFloat(comptime T: type, value: Value) DecodeError!T {
    const text = numberText(value) orelse return error.InvalidProtoJson;
    if (std.mem.eql(u8, text, "NaN")) return std.math.nan(T);
    if (std.mem.eql(u8, text, "Infinity")) return std.math.inf(T);
    if (std.mem.eql(u8, text, "-Infinity")) return -std.math.inf(T);
    if (std.mem.findNone(u8, text, "0123456789+-.eE") != null) return error.InvalidProtoJson;
    const parsed = std.fmt.parseFloat(T, text) catch return error.InvalidProtoJson;
    return if (std.math.isFinite(parsed)) parsed else error.InvalidProtoJson;
}

fn readEnum(comptime T: type, value: Value) DecodeError!T {
    if (value == .string) {
        const info = @typeInfo(T).@"enum";
        inline for (info.field_names) |name| {
            if (std.ascii.eqlIgnoreCase(name, value.string)) return @field(T, name);
        }
        return @fromBackingInt(0);
    }
    return @fromBackingInt(try readInt(i32, value));
}

fn readBytes(arena: Allocator, text: []const u8) DecodeError![]const u8 {
    const unpadded = std.mem.trimEnd(u8, text, "=");
    const standard = try arena.dupe(u8, unpadded);
    for (standard) |*c| c.* = switch (c.*) {
        '-' => '+',
        '_' => '/',
        else => c.*,
    };
    const decoder = std.base64.standard_no_pad.Decoder;
    const size = decoder.calcSizeForSlice(standard) catch return error.InvalidProtoJson;
    const out = try arena.alloc(u8, size);
    decoder.decode(out, standard) catch return error.InvalidProtoJson;
    return out;
}
```

- [ ] **Step 4: Run the tests to verify they pass**

Run:

```bash
zig build test --summary all
```

Expected: PASS, and the output contains `run test wkt 22 pass`.

- [ ] **Step 5: Commit**

```bash
git add src/wkt
git commit -m "Add comptime ProtoJSON codec"
```

### Task 3: Fake server, token cache and user login

**Implements:** R18, R19 (header and file value), R21 (test server)

**Files:**
- Create: `tests/support/fake_server.zig`
- Test: `tests/token_test.zig`
- Create: `src/auth/root.zig`
- Modify: `build.zig` — `build`: add the `auth` module, `test_imports` and the test loop
- Create: `src/auth/credentials.zig`
- Create: `src/auth/timeout.zig`
- Create: `src/auth/http.zig`
- Create: `src/auth/TokenCache.zig`
- Create: `src/auth/token_request.zig`
- Create: `src/auth/AuthorizedUser.zig`

**Interfaces:**
- Consumes: `addTest` and `test_step` in `build.zig` from Task 1
- Produces:
  - Test module `fake_server`: `FakeServer.create(gpa, io, context: ?*anyopaque, handler: Handler) !*FakeServer`, `destroy()`, `host()`, `url(path)`, `requestCount()`, `request(index) Recorded` and `disconnected: Io.Event`. `Handler = *const fn (?*anyopaque, Allocator, usize, Recorded) anyerror!Reply`. `Reply{status, body, headers, hang}`. `Recorded{method, target, headers, body}` with `header(name) ?[]const u8`.
  - Module `google_cloud_auth`: `Credentials{context, vtable, allows_insecure_endpoint}` with `getHeaders(arena, ?*Diagnostics) Error![]const std.http.Header`; `anonymous`; `Diagnostics` with `message()` and `set(fmt, args)`; `Error`; `TokenCache{gpa, io, now}` with `get(arena, Source, ?*Diagnostics)`; `AuthorizedUser.init(gpa, io, Options)`, `credentials()` and `deinit()`.
  - `auth.internal.http.send(client: *std.http.Client, arena, Request) Error!Response`, with errors `RequestFailed`, `OutOfMemory` and `Canceled`. `Response.body` is null when the body exceeds `Request.max_response_bytes`.
  - `auth.internal.callWithTimeout(io, timeout: Io.Timeout, function, args)`, which returns the function's result or `error.Timeout`, `error.ConcurrencyUnavailable` or `error.Canceled`.
  - `token_request.zig`: `requestToken(client, arena, http.Request, ?*Diagnostics) Error!TokenCache.Token`.

- [ ] **Step 1: Write the fake server, the failing test and the build wiring**

`tests/support/fake_server.zig`:

```zig
//! A scripted HTTP/1.1 server on loopback for tests.

const std = @import("std");
const http = std.http;
const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const Reply = struct {
    status: http.Status = .ok,
    body: []const u8 = "{}",
    headers: []const http.Header = &.{},
    /// Never answer; wait for the client to disconnect instead.
    hang: bool = false,
};

pub const Recorded = struct {
    method: http.Method,
    target: []const u8,
    headers: []const http.Header,
    body: []const u8,

    pub fn header(r: Recorded, name: []const u8) ?[]const u8 {
        for (r.headers) |h| if (std.ascii.eqlIgnoreCase(h.name, name)) return h.value;
        return null;
    }
};

/// Called with the zero-based index of each request, in arrival order.
/// Calls are serialized. Memory from "arena" lives until the server is destroyed.
pub const Handler = *const fn (context: ?*anyopaque, arena: Allocator, index: usize, request: Recorded) anyerror!Reply;

pub const FakeServer = struct {
    gpa: Allocator,
    io: Io,
    arena: std.heap.ArenaAllocator,
    listener: Io.net.Server,
    tasks: Io.Group = .init,
    mutex: Io.Mutex = .init,
    context: ?*anyopaque,
    handler: Handler,
    requests: std.ArrayList(Recorded) = .empty,
    /// Set when a client disconnects from a hanging request.
    disconnected: Io.Event = .unset,

    pub fn create(gpa: Allocator, io: Io, context: ?*anyopaque, handler: Handler) !*FakeServer {
        const server = try gpa.create(FakeServer);
        errdefer gpa.destroy(server);
        const address: Io.net.IpAddress = try .parse("127.0.0.1", 0);
        server.* = .{
            .gpa = gpa,
            .io = io,
            .arena = .init(gpa),
            .listener = try address.listen(io, .{}),
            .context = context,
            .handler = handler,
        };
        errdefer server.listener.deinit(io);
        try server.tasks.concurrent(io, acceptLoop, .{server});
        return server;
    }

    pub fn destroy(server: *FakeServer) void {
        server.tasks.cancel(server.io);
        server.listener.deinit(server.io);
        server.arena.deinit();
        server.gpa.destroy(server);
    }

    /// Returns "127.0.0.1:<port>", allocated from the server's arena.
    pub fn host(server: *FakeServer) ![]const u8 {
        server.mutex.lockUncancelable(server.io);
        defer server.mutex.unlock(server.io);
        return std.fmt.allocPrint(server.arena.allocator(), "127.0.0.1:{d}", .{server.listener.socket.address.getPort()});
    }

    /// Returns "http://127.0.0.1:<port>" followed by "path".
    pub fn url(server: *FakeServer, path: []const u8) ![]const u8 {
        const authority = try server.host();
        server.mutex.lockUncancelable(server.io);
        defer server.mutex.unlock(server.io);
        return std.fmt.allocPrint(server.arena.allocator(), "http://{s}{s}", .{ authority, path });
    }

    pub fn requestCount(server: *FakeServer) usize {
        server.mutex.lockUncancelable(server.io);
        defer server.mutex.unlock(server.io);
        return server.requests.items.len;
    }

    pub fn request(server: *FakeServer, index: usize) Recorded {
        server.mutex.lockUncancelable(server.io);
        defer server.mutex.unlock(server.io);
        return server.requests.items[index];
    }

    fn acceptLoop(server: *FakeServer) Io.Cancelable!void {
        while (true) {
            const stream = server.listener.accept(server.io) catch |err| switch (err) {
                error.Canceled => |e| return e,
                else => return,
            };
            server.tasks.concurrent(server.io, serve, .{ server, stream }) catch {
                stream.close(server.io);
                return;
            };
        }
    }

    fn serve(server: *FakeServer, stream: Io.net.Stream) Io.Cancelable!void {
        defer stream.close(server.io);
        var read_buffer: [16 * 1024]u8 = undefined;
        var write_buffer: [4 * 1024]u8 = undefined;
        var reader = stream.reader(server.io, &read_buffer);
        var writer = stream.writer(server.io, &write_buffer);
        var connection: http.Server = .init(&reader.interface, &writer.interface);
        while (true) {
            var incoming = connection.receiveHead() catch return;
            const reply = server.handle(&incoming) catch return;
            if (reply.hang) {
                // Returns once the client closes the connection.
                _ = reader.interface.discardRemaining() catch {};
                server.disconnected.set(server.io);
                return;
            }
            incoming.respond(reply.body, .{ .status = reply.status, .extra_headers = reply.headers }) catch return;
        }
    }

    fn handle(server: *FakeServer, incoming: *http.Server.Request) !Reply {
        // Reading the body invalidates the header memory, so copy headers first.
        var scratch: std.heap.ArenaAllocator = .init(server.gpa);
        defer scratch.deinit();
        var headers: std.ArrayList(http.Header) = .empty;
        var it = incoming.iterateHeaders();
        while (it.next()) |h| {
            try headers.append(scratch.allocator(), .{
                .name = try scratch.allocator().dupe(u8, h.name),
                .value = try scratch.allocator().dupe(u8, h.value),
            });
        }
        const method = incoming.head.method;
        const target = try scratch.allocator().dupe(u8, incoming.head.target);
        var body_buffer: [1024]u8 = undefined;
        const body = if (method.requestHasBody())
            try incoming.readerExpectNone(&body_buffer).allocRemaining(scratch.allocator(), .unlimited)
        else
            "";

        try server.mutex.lock(server.io);
        defer server.mutex.unlock(server.io);
        const arena = server.arena.allocator();
        for (headers.items) |*h| h.* = .{ .name = try arena.dupe(u8, h.name), .value = try arena.dupe(u8, h.value) };
        const recorded: Recorded = .{
            .method = method,
            .target = try arena.dupe(u8, target),
            .headers = try arena.dupe(http.Header, headers.items),
            .body = try arena.dupe(u8, body),
        };
        const index = server.requests.items.len;
        try server.requests.append(arena, recorded);
        return server.handler(server.context, arena, index, recorded);
    }
};
```

`tests/token_test.zig`:

```zig
const std = @import("std");
const auth = @import("google_cloud_auth");
const fake = @import("fake_server");
const testing = std.testing;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const gpa = testing.allocator;
const io = testing.io;

fn alwaysToken(_: ?*anyopaque, _: Allocator, _: usize, _: fake.Recorded) anyerror!fake.Reply {
    return .{ .body = "{\"access_token\":\"token-1\",\"expires_in\":3600,\"token_type\":\"Bearer\"}" };
}

test "AuthorizedUser exchanges its refresh token and sends bearer headers" {
    const server = try fake.FakeServer.create(gpa, io, null, alwaysToken);
    defer server.destroy();
    var user = try auth.AuthorizedUser.init(gpa, io, .{
        .client_id = "id",
        .client_secret = "s&cret",
        .refresh_token = "r/1",
        .quota_project = "quota",
        .token_url = try server.url("/token"),
    });
    defer user.deinit();
    try testing.expect(!user.credentials().allows_insecure_endpoint);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const headers = try user.credentials().getHeaders(arena.allocator(), null);
    try testing.expectEqual(2, headers.len);
    try testing.expectEqualStrings("Bearer token-1", headers[0].value);
    try testing.expectEqualStrings("x-goog-user-project", headers[1].name);
    try testing.expectEqualStrings("quota", headers[1].value);

    const request = server.request(0);
    try testing.expectEqual(.POST, request.method);
    try testing.expectEqualStrings("application/x-www-form-urlencoded", request.header("content-type").?);
    try testing.expectEqualStrings("grant_type=refresh_token&client_id=id&client_secret=s%26cret&refresh_token=r%2F1", request.body);

    _ = try user.credentials().getHeaders(arena.allocator(), null);
    try testing.expectEqual(1, server.requestCount());
}

test "token server failures are classified and explained without leaking the body" {
    const cases = [_]struct { fake.Reply, auth.Error, []const u8 }{
        .{
            .{ .status = .bad_request, .body = "{\"error\":\"invalid_grant\",\"error_description\":\"expired\",\"hidden\":\"SECRET\"}" },
            error.TokenRefreshRejected,
            "invalid_grant expired",
        },
        .{ .{ .status = .internal_server_error, .body = "SECRET" }, error.TokenRefreshFailed, "HTTP 500" },
        .{ .{ .body = "{\"SECRET\":1}" }, error.TokenRefreshFailed, "malformed" },
    };
    for (cases) |case| {
        var reply = case[0];
        const server = try fake.FakeServer.create(gpa, io, &reply, struct {
            fn handle(context: ?*anyopaque, _: Allocator, _: usize, _: fake.Recorded) anyerror!fake.Reply {
                const r: *fake.Reply = @ptrCast(@alignCast(context.?));
                return r.*;
            }
        }.handle);
        defer server.destroy();
        var user = try auth.AuthorizedUser.init(gpa, io, .{
            .client_id = "id",
            .client_secret = "s",
            .refresh_token = "r",
            .token_url = try server.url("/token"),
        });
        defer user.deinit();
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        var diagnostics: auth.Diagnostics = .{};
        try testing.expectError(case[1], user.credentials().getHeaders(arena.allocator(), &diagnostics));
        try testing.expect(std.mem.find(u8, diagnostics.message(), case[2]) != null);
        try testing.expect(std.mem.find(u8, diagnostics.message(), "SECRET") == null);
    }
}

/// A token source that counts calls and can be told to fail.
const CountingSource = struct {
    calls: std.atomic.Value(u32) = .init(0),
    fail: bool = false,

    fn source(s: *CountingSource) auth.TokenCache.Source {
        return .{ .context = s, .fetch = fetch };
    }

    fn fetch(context: *anyopaque, arena: Allocator, _: ?*auth.Diagnostics) auth.Error!auth.TokenCache.Token {
        const s: *CountingSource = @ptrCast(@alignCast(context));
        const n = s.calls.fetchAdd(1, .monotonic) + 1;
        try io.sleep(.fromMilliseconds(20), .awake);
        if (s.fail) return error.TokenRefreshFailed;
        return .{ .access_token = try std.fmt.allocPrint(arena, "t{d}", .{n}), .expires_in = 3600 };
    }
};

var fake_now: Io.Timestamp = .zero;

fn readFakeNow(_: Io) Io.Timestamp {
    return fake_now;
}

test "TokenCache reuses, refreshes at the margin, and survives a failed refresh" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    fake_now = .zero;
    var cache: auth.TokenCache = .{ .gpa = gpa, .io = io, .now = readFakeNow };
    defer cache.deinit();
    var source: CountingSource = .{};

    try testing.expectEqualStrings("t1", try cache.get(a, source.source(), null));
    fake_now = fake_now.addDuration(.fromSeconds(3600 - 225));
    try testing.expectEqualStrings("t1", try cache.get(a, source.source(), null));
    fake_now = fake_now.addDuration(.fromSeconds(1));
    try testing.expectEqualStrings("t2", try cache.get(a, source.source(), null));

    source.fail = true;
    fake_now = fake_now.addDuration(.fromSeconds(3600 - 1));
    try testing.expectEqualStrings("t2", try cache.get(a, source.source(), null));
    fake_now = fake_now.addDuration(.fromSeconds(1));
    try testing.expectError(error.TokenRefreshFailed, cache.get(a, source.source(), null));
    try testing.expectEqual(4, source.calls.load(.monotonic));
}

test "TokenCache makes one request for 16 concurrent callers" {
    var cache: auth.TokenCache = .{ .gpa = gpa, .io = io };
    defer cache.deinit();
    var source: CountingSource = .{};
    var failures: std.atomic.Value(u32) = .init(0);
    var group: Io.Group = .init;
    defer group.cancel(io);
    for (0..16) |_| {
        try group.concurrent(io, struct {
            fn run(c: *auth.TokenCache, s: *CountingSource, failed: *std.atomic.Value(u32)) Io.Cancelable!void {
                var arena: std.heap.ArenaAllocator = .init(gpa);
                defer arena.deinit();
                const token = c.get(arena.allocator(), s.source(), null) catch "";
                if (!std.mem.eql(u8, token, "t1")) _ = failed.fetchAdd(1, .monotonic);
            }
        }.run, .{ &cache, &source, &failures });
    }
    try group.await(io);
    try testing.expectEqual(0, failures.load(.monotonic));
    try testing.expectEqual(1, source.calls.load(.monotonic));
}

test "anonymous credentials send nothing" {
    try testing.expectEqual(0, (try auth.anonymous.getHeaders(gpa, null)).len);
    try testing.expect(auth.anonymous.allows_insecure_endpoint);
}

fn expiringThenHang(_: ?*anyopaque, _: Allocator, index: usize, _: fake.Recorded) anyerror!fake.Reply {
    if (index > 0) return .{ .hang = true };
    return .{ .body = "{\"access_token\":\"token-1\",\"expires_in\":200}" };
}

test "cancelling a refresh is not mistaken for a failed refresh" {
    const server = try fake.FakeServer.create(gpa, io, null, expiringThenHang);
    defer server.destroy();
    var user = try auth.AuthorizedUser.init(gpa, io, .{
        .client_id = "id",
        .client_secret = "s",
        .refresh_token = "r",
        .token_url = try server.url("/token"),
    });
    defer user.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    // This token is valid, but close enough to expiry that the next call refreshes it.
    _ = try user.credentials().getHeaders(arena.allocator(), null);
    var future = try io.concurrent(auth.Credentials.getHeaders, .{ user.credentials(), arena.allocator(), null });
    while (server.requestCount() < 2) try io.sleep(.fromMilliseconds(5), .awake);
    try testing.expectError(error.Canceled, future.cancel(io));
}

fn slow(reached_end: *bool) void {
    io.sleep(.fromSeconds(60), .awake) catch return;
    reached_end.* = true;
}

fn quick(value: u32) u32 {
    return value + 1;
}

test "callWithTimeout returns results, and cancels calls that take too long" {
    const limit: Io.Timeout = .{ .duration = .{ .raw = .fromMilliseconds(50), .clock = .awake } };
    try testing.expectEqual(42, try auth.internal.callWithTimeout(io, limit, quick, .{41}));
    var reached_end = false;
    const start = Io.Clock.awake.now(io);
    try testing.expectError(error.Timeout, auth.internal.callWithTimeout(io, limit, slow, .{&reached_end}));
    try testing.expect(start.durationTo(Io.Clock.awake.now(io)).toSeconds() < 5);
    try testing.expect(!reached_end);
}
```

`src/auth/root.zig`:

```zig
//! Credentials for Google Cloud clients.

const credentials = @import("credentials.zig");

pub const AuthorizedUser = @import("AuthorizedUser.zig");
pub const Credentials = credentials.Credentials;
pub const Diagnostics = credentials.Diagnostics;
pub const Error = credentials.Error;
pub const TokenCache = @import("TokenCache.zig");
pub const anonymous = credentials.anonymous;

/// Shared with the gax module. Not part of the public API.
pub const internal = struct {
    pub const http = @import("http.zig");
    pub const callWithTimeout = @import("timeout.zig").callWithTimeout;
};
```

In `build.zig`, replace:

```zig
        .optimize = optimize,
    });

    const test_step
```

with:

```zig
        .optimize = optimize,
    });
    const auth = b.addModule("google_cloud_auth", .{
        .root_source_file = b.path("src/auth/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    const test_imports = [_]std.Build.Module.Import{
        .{ .name = "google_cloud_auth", .module = auth },
        .{ .name = "fake_server", .module = b.createModule(.{
            .root_source_file = b.path("tests/support/fake_server.zig"),
            .target = target,
            .optimize = optimize,
        }) },
    };

    const test_step
```

In `build.zig`, replace:

```zig
    addTest(b, test_step, "wkt", wkt);
```

with:

```zig
    addTest(b, test_step, "wkt", wkt);
    for ([_][]const u8{"token"}) |name| {
        addTest(b, test_step, name, b.createModule(.{
            .root_source_file = b.path(b.fmt("tests/{s}_test.zig", .{name})),
            .target = target,
            .optimize = optimize,
            .imports = &test_imports,
        }));
    }
```

- [ ] **Step 2: Run the tests to verify they fail**

Run:

```bash
zig build test
```

Expected: FAIL, and the output contains `credentials.zig`.

- [ ] **Step 3: Implement credentials, HTTP, time limits, the token cache and user login**

`src/auth/credentials.zig`:

```zig
const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Error = error{
    /// No credentials were found.
    CredentialsUnavailable,
    /// The credential file has a type this library does not support.
    UnsupportedCredentialType,
    /// The credential file is missing, unreadable or malformed.
    InvalidCredentials,
    /// The token server refused to issue a token.
    TokenRefreshRejected,
    /// The token server could not be reached or failed.
    TokenRefreshFailed,
    /// The Io implementation cannot run the concurrent task a time limit needs.
    ConcurrencyUnavailable,
    OutOfMemory,
    Canceled,
};

/// Receives a human-readable explanation when an auth operation fails.
pub const Diagnostics = struct {
    buffer: [1024]u8 = undefined,
    len: usize = 0,

    pub fn message(d: *const Diagnostics) []const u8 {
        return d.buffer[0..d.len];
    }

    /// Replaces the message, truncating it if it is too long.
    pub fn set(d: *Diagnostics, comptime fmt: []const u8, args: anytype) void {
        var w: std.Io.Writer = .fixed(&d.buffer);
        w.print(fmt, args) catch {};
        d.len = w.buffered().len;
    }
};

pub fn report(diagnostics: ?*Diagnostics, comptime fmt: []const u8, args: anytype) void {
    if (diagnostics) |d| d.set(fmt, args);
}

/// Supplies the HTTP headers that authenticate a request.
pub const Credentials = struct {
    context: *anyopaque,
    vtable: *const VTable,
    /// Whether these credentials may be used with an "http://" endpoint. Only
    /// credentials that reveal nothing secret should set this.
    allows_insecure_endpoint: bool = false,

    pub const VTable = struct {
        getHeaders: *const fn (context: *anyopaque, arena: Allocator, diagnostics: ?*Diagnostics) Error![]const std.http.Header,
    };

    /// Returns headers allocated from "arena". May perform a token request.
    pub fn getHeaders(c: Credentials, arena: Allocator, diagnostics: ?*Diagnostics) Error![]const std.http.Header {
        return c.vtable.getHeaders(c.context, arena, diagnostics);
    }
};

/// Sends no authentication. Useful for emulators and tests.
pub const anonymous: Credentials = .{
    .context = undefined,
    .vtable = &.{ .getHeaders = noHeaders },
    .allows_insecure_endpoint = true,
};

fn noHeaders(_: *anyopaque, _: Allocator, _: ?*Diagnostics) Error![]const std.http.Header {
    return &.{};
}

/// Builds the headers for a bearer token and an optional quota project.
pub fn bearerHeaders(arena: Allocator, token: []const u8, quota_project: ?[]const u8) Allocator.Error![]const std.http.Header {
    var headers: std.ArrayList(std.http.Header) = try .initCapacity(arena, 2);
    headers.appendAssumeCapacity(.{ .name = "Authorization", .value = try std.mem.concat(arena, u8, &.{ "Bearer ", token }) });
    if (quota_project) |project| {
        headers.appendAssumeCapacity(.{ .name = "x-goog-user-project", .value = try arena.dupe(u8, project) });
    }
    return headers.items;
}
```

`src/auth/timeout.zig`:

```zig
const std = @import("std");
const Io = std.Io;

pub const TimeoutError = error{ Timeout, ConcurrencyUnavailable, Canceled };

/// Calls "function" with "args" and returns its result, or error.Timeout if it
/// does not finish in time. On every return path the call has ended: if it was
/// still running it is cancelled and waited for, and its result is discarded.
pub fn callWithTimeout(
    io: Io,
    timeout: Io.Timeout,
    function: anytype,
    args: std.meta.ArgsTuple(@TypeOf(function)),
) TimeoutError!@typeInfo(@TypeOf(function)).@"fn".return_type.? {
    const Outcome = union(enum) {
        finished: @typeInfo(@TypeOf(function)).@"fn".return_type.?,
        expired: Io.Cancelable!void,
    };
    var buffer: [2]Outcome = undefined;
    var select: Io.Select(Outcome) = .init(io, &buffer);
    defer select.cancelDiscard();
    try select.concurrent(.finished, function, args);
    try select.concurrent(.expired, Io.Timeout.sleep, .{ timeout, io });
    return switch (try select.await()) {
        .finished => |result| result,
        .expired => error.Timeout,
    };
}
```

`src/auth/http.zig`:

```zig
//! One HTTP request and its full response, over std.http.Client.

const std = @import("std");
const builtin = @import("builtin");
const http = std.http;
const Allocator = std.mem.Allocator;

pub const user_agent = "google-cloud-zig/0.1.0 zig/" ++ builtin.zig_version_string;

pub const Request = struct {
    method: http.Method,
    url: []const u8,
    headers: []const http.Header = &.{},
    content_type: []const u8 = "application/json",
    body: ?[]u8 = null,
    max_response_bytes: usize,
};

pub const Response = struct {
    status: http.Status,
    /// Null when the body is larger than max_response_bytes.
    body: ?[]const u8,
    /// Whether the response carried "Metadata-Flavor: Google".
    from_metadata_server: bool,
};

pub const Error = error{
    /// The connection, TLS session or HTTP exchange failed.
    RequestFailed,
    OutOfMemory,
    Canceled,
};

/// Sends "request" and reads the whole response into "arena". Redirects are
/// returned to the caller, not followed.
pub fn send(client: *http.Client, arena: Allocator, request: Request) Error!Response {
    const uri = std.Uri.parse(request.url) catch return error.RequestFailed;
    var req = client.request(request.method, uri, .{
        .redirect_behavior = .unhandled,
        .headers = .{
            .user_agent = .{ .override = user_agent },
            .accept_encoding = .{ .override = "identity" },
            .content_type = if (request.body != null) .{ .override = request.content_type } else .omit,
        },
        .extra_headers = request.headers,
    }) catch |err| return mapError(err);
    defer req.deinit();

    if (request.body) |body| {
        req.sendBodyComplete(body) catch |err| return mapRequestError(&req, err);
    } else {
        req.sendBodiless() catch |err| return mapRequestError(&req, err);
    }
    var response = req.receiveHead(&.{}) catch |err| return mapRequestError(&req, err);

    const status = response.head.status;
    var from_metadata_server = false;
    var headers = response.head.iterateHeaders();
    while (headers.next()) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, "metadata-flavor") and std.mem.eql(u8, header.value, "Google")) {
            from_metadata_server = true;
        }
    }
    // Reading the body invalidates response.head.
    var transfer_buffer: [4096]u8 = undefined;
    const body: ?[]const u8 = response.reader(&transfer_buffer).allocRemaining(arena, .limited(request.max_response_bytes)) catch |err| switch (err) {
        error.StreamTooLong => null,
        else => |e| return mapRequestError(&req, e),
    };
    return .{ .status = status, .body = body, .from_metadata_server = from_metadata_server };
}

/// std.http reports a cancelled read or write as ReadFailed or WriteFailed and
/// keeps the cause in the connection. Missing it would let work continue after
/// a time limit or cancellation.
fn mapRequestError(req: *const http.Client.Request, err: anyerror) Error {
    if (req.connection) |connection| {
        if (connection.stream_reader.err) |cause| if (cause == error.Canceled) return error.Canceled;
        if (connection.stream_writer.err) |cause| if (cause == error.Canceled) return error.Canceled;
    }
    return mapError(err);
}

fn mapError(err: anyerror) Error {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Canceled => error.Canceled,
        else => error.RequestFailed,
    };
}
```

`src/auth/TokenCache.zig`:

```zig
//! Caches one access token and refreshes it shortly before it expires.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const credentials = @import("credentials.zig");
const Diagnostics = credentials.Diagnostics;
const Error = credentials.Error;
const TokenCache = @This();

/// Tokens with less validity than this are refreshed before use.
pub const refresh_margin: Io.Duration = .fromSeconds(225);

gpa: Allocator,
io: Io,
/// Reads the clock. Replaced in tests.
now: *const fn (Io) Io.Timestamp = bootNow,
/// Held during a refresh, so concurrent callers wait for it and reuse its result.
mutex: Io.Mutex = .init,
token: ?[]u8 = null,
expires_at: Io.Timestamp = .zero,

pub const Token = struct { access_token: []const u8, expires_in: i64 };

/// Requests a new token, allocated from "arena".
pub const Source = struct {
    context: *anyopaque,
    fetch: *const fn (context: *anyopaque, arena: Allocator, diagnostics: ?*Diagnostics) Error!Token,
};

pub fn deinit(cache: *TokenCache) void {
    if (cache.token) |token| cache.gpa.free(token);
    cache.* = undefined;
}

/// Returns a valid access token, copied into "arena".
pub fn get(cache: *TokenCache, arena: Allocator, source: Source, diagnostics: ?*Diagnostics) Error![]const u8 {
    try cache.mutex.lock(cache.io);
    defer cache.mutex.unlock(cache.io);

    // Measured before the request, so network delay never extends the token's life.
    const started = cache.now(cache.io);
    const remaining = if (cache.token != null) started.durationTo(cache.expires_at) else Io.Duration.zero;
    if (remaining.nanoseconds < refresh_margin.nanoseconds) {
        if (source.fetch(source.context, arena, diagnostics)) |fresh| {
            const copy = try cache.gpa.dupe(u8, fresh.access_token);
            if (cache.token) |old| cache.gpa.free(old);
            cache.token = copy;
            cache.expires_at = started.addDuration(.fromSeconds(fresh.expires_in));
        } else |err| {
            const still_valid = remaining.nanoseconds > 0;
            if (!still_valid or err == error.Canceled or err == error.OutOfMemory) return err;
        }
    }
    return arena.dupe(u8, cache.token.?);
}

fn bootNow(io: Io) Io.Timestamp {
    return Io.Clock.boot.now(io);
}
```

`src/auth/token_request.zig`:

```zig
const std = @import("std");
const http = @import("http.zig");
const Allocator = std.mem.Allocator;
const auth = @import("credentials.zig");
const Diagnostics = auth.Diagnostics;
const Error = auth.Error;
const TokenCache = @import("TokenCache.zig");

/// Sends a token request and reads an OAuth 2.0 token response.
pub fn requestToken(client: *std.http.Client, arena: Allocator, request: http.Request, diagnostics: ?*Diagnostics) Error!TokenCache.Token {
    const response = http.send(client, arena, request) catch |err| switch (err) {
        error.OutOfMemory, error.Canceled => |e| return e,
        error.RequestFailed => {
            auth.report(diagnostics, "could not reach the token server", .{});
            return error.TokenRefreshFailed;
        },
    };
    const parse_options: std.json.ParseOptions = .{ .ignore_unknown_fields = true, .allocate = .alloc_always };
    const body = response.body orelse "";
    if (response.status != .ok) {
        const Failure = struct { @"error": []const u8 = "", error_description: []const u8 = "" };
        const failure: Failure = std.json.parseFromSliceLeaky(Failure, arena, body, parse_options) catch .{};
        auth.report(diagnostics, "the token server returned HTTP {d}: {s} {s}", .{
            @backingInt(response.status), failure.@"error", failure.error_description,
        });
        return if (response.status.class() == .client_error) error.TokenRefreshRejected else error.TokenRefreshFailed;
    }
    return std.json.parseFromSliceLeaky(TokenCache.Token, arena, body, parse_options) catch {
        auth.report(diagnostics, "the token server sent a malformed response", .{});
        return error.TokenRefreshFailed;
    };
}
```

`src/auth/AuthorizedUser.zig`:

```zig
//! Credentials created by "gcloud auth application-default login".

const std = @import("std");
const Allocator = std.mem.Allocator;
const auth = @import("credentials.zig");
const Credentials = auth.Credentials;
const Diagnostics = auth.Diagnostics;
const Error = auth.Error;
const TokenCache = @import("TokenCache.zig");
const requestToken = @import("token_request.zig").requestToken;
const AuthorizedUser = @This();

pub const default_token_url = "https://oauth2.googleapis.com/token";

arena: std.heap.ArenaAllocator,
options: Options,
http_client: std.http.Client,
cache: TokenCache,

pub const Options = struct {
    client_id: []const u8,
    client_secret: []const u8,
    refresh_token: []const u8,
    quota_project: ?[]const u8 = null,
    /// Internal: replaced in tests.
    token_url: []const u8 = default_token_url,
};

/// Copies every option. The result must not move once credentials() is called.
pub fn init(gpa: Allocator, io: std.Io, options: Options) Allocator.Error!AuthorizedUser {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();
    const copy: Options = .{
        .client_id = try a.dupe(u8, options.client_id),
        .client_secret = try a.dupe(u8, options.client_secret),
        .refresh_token = try a.dupe(u8, options.refresh_token),
        .quota_project = if (options.quota_project) |project| try a.dupe(u8, project) else null,
        .token_url = try a.dupe(u8, options.token_url),
    };
    return .{
        .arena = arena,
        .options = copy,
        .http_client = .{ .allocator = gpa, .io = io },
        .cache = .{ .gpa = gpa, .io = io },
    };
}

pub fn deinit(user: *AuthorizedUser) void {
    user.cache.deinit();
    user.http_client.deinit();
    user.arena.deinit();
    user.* = undefined;
}

pub fn credentials(user: *AuthorizedUser) Credentials {
    return .{ .context = user, .vtable = &.{ .getHeaders = getHeaders } };
}

fn getHeaders(context: *anyopaque, arena: Allocator, diagnostics: ?*Diagnostics) Error![]const std.http.Header {
    const user: *AuthorizedUser = @ptrCast(@alignCast(context));
    const token = try user.cache.get(arena, .{ .context = user, .fetch = fetch }, diagnostics);
    return auth.bearerHeaders(arena, token, user.options.quota_project);
}

fn fetch(context: *anyopaque, arena: Allocator, diagnostics: ?*Diagnostics) Error!TokenCache.Token {
    const user: *AuthorizedUser = @ptrCast(@alignCast(context));
    var form: std.Io.Writer.Allocating = .init(arena);
    writeForm(&form.writer, &.{
        .{ "grant_type", "refresh_token" },
        .{ "client_id", user.options.client_id },
        .{ "client_secret", user.options.client_secret },
        .{ "refresh_token", user.options.refresh_token },
    }) catch return error.OutOfMemory;
    return requestToken(&user.http_client, arena, .{
        .method = .POST,
        .url = user.options.token_url,
        .content_type = "application/x-www-form-urlencoded",
        .body = form.written(),
        .max_response_bytes = 1024 * 1024,
    }, diagnostics);
}

fn writeForm(w: *std.Io.Writer, fields: []const [2][]const u8) std.Io.Writer.Error!void {
    for (fields, 0..) |field, i| {
        if (i > 0) try w.writeByte('&');
        try w.print("{s}=", .{field[0]});
        try std.Uri.Component.percentEncode(w, field[1], isUnreserved);
    }
}

fn isUnreserved(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '-' or c == '.' or c == '_' or c == '~';
}
```

- [ ] **Step 4: Run the tests to verify they pass**

Run:

```bash
zig build test --summary all
```

Expected: PASS, and the output contains `run test token 7 pass`.

- [ ] **Step 5: Commit**

```bash
git add build.zig src/auth tests
git commit -m "Add user-login credentials with a token cache"
```

### Task 4: Metadata server and Application Default Credentials

**Implements:** R17, R19 (environment override)

**Files:**
- Test: `tests/adc_test.zig`
- Modify: `src/auth/root.zig` — public declarations and the `test` block (whole file shown)
- Modify: `build.zig` — the test loop in `build`
- Create: `src/auth/MetadataServer.zig`
- Create: `src/auth/ApplicationDefault.zig`

**Interfaces:**
- Consumes: everything Task 3 produces
- Produces:
  - `auth.MetadataServer.init(gpa, io, .{ .host, .quota_project })`, `probe(limit: Io.Duration) Error!bool`, `credentials()` and `deinit()`.
  - `auth.ApplicationDefault.init(gpa, io, environ_map: *const std.process.Environ.Map, Options) Error!ApplicationDefault`, with `Options{diagnostics: ?*Diagnostics = null, token_url, probe_limit}`; `credentials() Credentials`; `deinit()`; and `source: union(enum){authorized_user, metadata_server}`.

- [ ] **Step 1: Write the failing test**

`tests/adc_test.zig`:

```zig
const std = @import("std");
const auth = @import("google_cloud_auth");
const fake = @import("fake_server");
const testing = std.testing;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const gpa = testing.allocator;
const io = testing.io;

const user_file =
    \\{"type":"authorized_user","client_id":"id","client_secret":"s&cret","refresh_token":"r/1","quota_project_id":"file-project"}
;
const token_reply: fake.Reply = .{ .body =
    \\{"access_token":"token-1","expires_in":3600,"token_type":"Bearer"}
};

fn alwaysToken(_: ?*anyopaque, _: Allocator, _: usize, _: fake.Recorded) anyerror!fake.Reply {
    return token_reply;
}

/// An environment map plus a temporary directory used as CLOUDSDK_CONFIG.
const Fixture = struct {
    env: std.process.Environ.Map,
    tmp: testing.TmpDir,
    dir: [:0]u8,
    diagnostics: auth.Diagnostics = .{},

    fn init() !Fixture {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const dir = try tmp.dir.realPathFileAlloc(io, ".", gpa);
        errdefer gpa.free(dir);
        var env: std.process.Environ.Map = .init(gpa);
        errdefer env.deinit();
        try env.put("CLOUDSDK_CONFIG", dir);
        // Nothing listens on this port, so the metadata probe fails quickly.
        try env.put("GCE_METADATA_HOST", "127.0.0.1:1");
        return .{ .env = env, .tmp = tmp, .dir = dir };
    }

    fn deinit(f: *Fixture) void {
        f.env.deinit();
        gpa.free(f.dir);
        f.tmp.cleanup();
    }

    fn writeFile(f: *Fixture, name: []const u8, data: []const u8) !void {
        try f.tmp.dir.writeFile(io, .{ .sub_path = name, .data = data });
    }

    /// Points GOOGLE_APPLICATION_CREDENTIALS at "name" in the temporary directory.
    fn selectFile(f: *Fixture, name: []const u8) !void {
        const path = try std.fs.path.join(gpa, &.{ f.dir, name });
        defer gpa.free(path);
        try f.env.put("GOOGLE_APPLICATION_CREDENTIALS", path);
    }

    fn lookup(f: *Fixture, token_url: []const u8) auth.Error!auth.ApplicationDefault {
        return .init(gpa, io, &f.env, .{ .diagnostics = &f.diagnostics, .token_url = token_url, .probe_limit = .fromMilliseconds(500) });
    }

    fn expectFailure(f: *Fixture, expected: auth.Error, message_part: []const u8) !void {
        try testing.expectError(expected, f.lookup("http://127.0.0.1:1/token"));
        try testing.expect(std.mem.find(u8, f.diagnostics.message(), message_part) != null);
    }
};

fn expectHeader(headers: []const std.http.Header, name: []const u8, expected: ?[]const u8) !void {
    for (headers) |h| if (std.ascii.eqlIgnoreCase(h.name, name)) {
        return testing.expectEqualStrings(expected orelse return error.UnexpectedHeader, h.value);
    };
    if (expected != null) return error.MissingHeader;
}

const well_known = "application_default_credentials.json";

test "ADC prefers GOOGLE_APPLICATION_CREDENTIALS over the well-known file" {
    var f = try Fixture.init();
    defer f.deinit();
    const server = try fake.FakeServer.create(gpa, io, null, alwaysToken);
    defer server.destroy();
    try f.writeFile(well_known, "not json");
    try f.writeFile("explicit.json", user_file);
    try f.selectFile("explicit.json");

    var adc = try f.lookup(try server.url("/token"));
    defer adc.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const headers = try adc.credentials().getHeaders(arena.allocator(), null);
    try expectHeader(headers, "Authorization", "Bearer token-1");
    try expectHeader(headers, "x-goog-user-project", "file-project");

    const request = server.request(0);
    try testing.expectEqual(.POST, request.method);
    try testing.expectEqualStrings("application/x-www-form-urlencoded", request.header("content-type").?);
    try testing.expectEqualStrings("grant_type=refresh_token&client_id=id&client_secret=s%26cret&refresh_token=r%2F1", request.body);
}

test "ADC uses the well-known file, treating an empty variable as unset" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.env.put("GOOGLE_APPLICATION_CREDENTIALS", "");
    try f.writeFile(well_known, user_file);
    var adc = try f.lookup("http://127.0.0.1:1/token");
    defer adc.deinit();
    try testing.expect(adc.source == .authorized_user);
    try testing.expect(!adc.credentials().allows_insecure_endpoint);
}

test "ADC finds the well-known file under HOME" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.env.put("CLOUDSDK_CONFIG", "");
    try f.env.put("HOME", f.dir);
    try f.tmp.dir.createDirPath(io, ".config/gcloud");
    try f.writeFile(".config/gcloud/" ++ well_known, user_file);
    var adc = try f.lookup("http://127.0.0.1:1/token");
    defer adc.deinit();
    try testing.expect(adc.source == .authorized_user);
}

test "ADC never falls through from a bad file" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.writeFile(well_known, user_file);

    try f.selectFile("missing.json");
    try f.expectFailure(error.InvalidCredentials, "missing.json");

    try f.writeFile("broken.json", "{");
    try f.selectFile("broken.json");
    try f.expectFailure(error.InvalidCredentials, "broken.json");

    try f.writeFile("incomplete.json", "{\"type\":\"authorized_user\",\"client_id\":\"id\",\"client_secret\":\"s\"}");
    try f.selectFile("incomplete.json");
    try f.expectFailure(error.InvalidCredentials, "refresh_token is missing");

    try f.writeFile("key.json", "{\"type\":\"service_account\",\"private_key\":\"SECRET\"}");
    try f.selectFile("key.json");
    try f.expectFailure(error.UnsupportedCredentialType, "service_account");
    try testing.expect(std.mem.find(u8, f.diagnostics.message(), "SECRET") == null);

    try f.env.put("GOOGLE_APPLICATION_CREDENTIALS", "");
    try f.writeFile(well_known, "[]");
    try f.expectFailure(error.InvalidCredentials, well_known);
}

test "ADC reports that nothing was found" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.expectFailure(error.CredentialsUnavailable, "gcloud auth application-default login");
}

fn metadataHandler(_: ?*anyopaque, _: Allocator, _: usize, _: fake.Recorded) anyerror!fake.Reply {
    return .{ .body = token_reply.body, .headers = &.{.{ .name = "Metadata-Flavor", .value = "Google" }} };
}

test "ADC uses the metadata server when there is no file" {
    var f = try Fixture.init();
    defer f.deinit();
    const server = try fake.FakeServer.create(gpa, io, null, metadataHandler);
    defer server.destroy();
    try f.env.put("GCE_METADATA_HOST", try server.host());
    var adc = try f.lookup("unused");
    defer adc.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const headers = try adc.credentials().getHeaders(arena.allocator(), null);
    try expectHeader(headers, "Authorization", "Bearer token-1");
    try expectHeader(headers, "x-goog-user-project", null);
    const request = server.request(1);
    try testing.expectEqualStrings("/computeMetadata/v1/instance/service-accounts/default/token", request.target);
    try testing.expectEqualStrings("Google", request.header("metadata-flavor").?);
}

test "ADC ignores a server without the metadata header, and one that hangs" {
    var f = try Fixture.init();
    defer f.deinit();
    const impostor = try fake.FakeServer.create(gpa, io, null, alwaysToken);
    defer impostor.destroy();
    try f.env.put("GCE_METADATA_HOST", try impostor.host());
    try f.expectFailure(error.CredentialsUnavailable, "no credentials found");

    const silent = try fake.FakeServer.create(gpa, io, null, struct {
        fn handle(_: ?*anyopaque, _: Allocator, _: usize, _: fake.Recorded) anyerror!fake.Reply {
            return .{ .hang = true };
        }
    }.handle);
    defer silent.destroy();
    try f.env.put("GCE_METADATA_HOST", try silent.host());
    try f.expectFailure(error.CredentialsUnavailable, "no credentials found");
}

test "GOOGLE_CLOUD_QUOTA_PROJECT overrides the file" {
    var f = try Fixture.init();
    defer f.deinit();
    const server = try fake.FakeServer.create(gpa, io, null, alwaysToken);
    defer server.destroy();
    try f.writeFile(well_known, user_file);
    try f.env.put("GOOGLE_CLOUD_QUOTA_PROJECT", "env-project");
    var adc = try f.lookup(try server.url("/token"));
    defer adc.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    try expectHeader(try adc.credentials().getHeaders(arena.allocator(), null), "x-goog-user-project", "env-project");
}
```

`src/auth/root.zig` (replace the whole file):

```zig
//! Credentials for Google Cloud clients.

const credentials = @import("credentials.zig");

pub const ApplicationDefault = @import("ApplicationDefault.zig");
pub const AuthorizedUser = @import("AuthorizedUser.zig");
pub const Credentials = credentials.Credentials;
pub const Diagnostics = credentials.Diagnostics;
pub const Error = credentials.Error;
pub const MetadataServer = @import("MetadataServer.zig");
pub const TokenCache = @import("TokenCache.zig");
pub const anonymous = credentials.anonymous;

/// Shared with the gax module. Not part of the public API.
pub const internal = struct {
    pub const http = @import("http.zig");
    pub const callWithTimeout = @import("timeout.zig").callWithTimeout;
};
```

In `build.zig`, replace:

```zig
[_][]const u8{"token"}
```

with:

```zig
[_][]const u8{ "token", "adc" }
```

- [ ] **Step 2: Run the tests to verify they fail**

Run:

```bash
zig build test
```

Expected: FAIL, and the output contains `ApplicationDefault.zig`.

- [ ] **Step 3: Implement the metadata server and the lookup**

`src/auth/MetadataServer.zig`:

```zig
//! Credentials of the service account attached to a GCE, GKE or Cloud Run workload.

const std = @import("std");
const http = @import("http.zig");
const Allocator = std.mem.Allocator;
const auth = @import("credentials.zig");
const Credentials = auth.Credentials;
const Diagnostics = auth.Diagnostics;
const Error = auth.Error;
const TokenCache = @import("TokenCache.zig");
const requestToken = @import("token_request.zig").requestToken;
const callWithTimeout = @import("timeout.zig").callWithTimeout;
const MetadataServer = @This();

pub const default_host = "metadata.google.internal";
const token_path = "/computeMetadata/v1/instance/service-accounts/default/token";
const flavor: std.http.Header = .{ .name = "Metadata-Flavor", .value = "Google" };

arena: std.heap.ArenaAllocator,
options: Options,
http_client: std.http.Client,
cache: TokenCache,

pub const Options = struct {
    /// Host name or address, with an optional ":port".
    host: []const u8 = default_host,
    quota_project: ?[]const u8 = null,
};

/// Copies every option. The result must not move once credentials() is called.
pub fn init(gpa: Allocator, io: std.Io, options: Options) Allocator.Error!MetadataServer {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    const copy: Options = .{
        .host = try arena.allocator().dupe(u8, options.host),
        .quota_project = if (options.quota_project) |project| try arena.allocator().dupe(u8, project) else null,
    };
    return .{
        .arena = arena,
        .options = copy,
        .http_client = .{ .allocator = gpa, .io = io },
        .cache = .{ .gpa = gpa, .io = io },
    };
}

pub fn deinit(server: *MetadataServer) void {
    server.cache.deinit();
    server.http_client.deinit();
    server.arena.deinit();
    server.* = undefined;
}

pub fn credentials(server: *MetadataServer) Credentials {
    return .{ .context = server, .vtable = &.{ .getHeaders = getHeaders } };
}

/// Returns whether a metadata server answers at the configured host within "limit".
pub fn probe(server: *MetadataServer, limit: std.Io.Duration) Error!bool {
    const timeout: std.Io.Timeout = .{ .duration = .{ .raw = limit, .clock = .awake } };
    return callWithTimeout(server.http_client.io, timeout, probeOnce, .{server}) catch |err| switch (err) {
        error.Timeout => false,
        error.ConcurrencyUnavailable, error.Canceled => |e| e,
    };
}

fn probeOnce(server: *MetadataServer) bool {
    var arena: std.heap.ArenaAllocator = .init(server.http_client.allocator);
    defer arena.deinit();
    const url = std.fmt.allocPrint(arena.allocator(), "http://{s}/", .{server.options.host}) catch return false;
    const response = http.send(&server.http_client, arena.allocator(), .{
        .method = .GET,
        .url = url,
        .headers = &.{flavor},
        .max_response_bytes = 1024 * 1024,
    }) catch return false;
    return response.from_metadata_server;
}

fn getHeaders(context: *anyopaque, arena: Allocator, diagnostics: ?*Diagnostics) Error![]const std.http.Header {
    const server: *MetadataServer = @ptrCast(@alignCast(context));
    const token = try server.cache.get(arena, .{ .context = server, .fetch = fetch }, diagnostics);
    return auth.bearerHeaders(arena, token, server.options.quota_project);
}

fn fetch(context: *anyopaque, arena: Allocator, diagnostics: ?*Diagnostics) Error!TokenCache.Token {
    const server: *MetadataServer = @ptrCast(@alignCast(context));
    return requestToken(&server.http_client, arena, .{
        .method = .GET,
        .url = try std.fmt.allocPrint(arena, "http://{s}{s}", .{ server.options.host, token_path }),
        .headers = &.{flavor},
        .max_response_bytes = 1024 * 1024,
    }, diagnostics);
}
```

`src/auth/ApplicationDefault.zig`:

```zig
//! Application Default Credentials: finds credentials in the environment.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const auth = @import("credentials.zig");
const AuthorizedUser = @import("AuthorizedUser.zig");
const MetadataServer = @import("MetadataServer.zig");
const ApplicationDefault = @This();

gpa: Allocator,
source: Source,

/// The credential that was found. Heap-allocated so its address is stable.
pub const Source = union(enum) {
    authorized_user: *AuthorizedUser,
    metadata_server: *MetadataServer,
};

pub const Options = struct {
    /// Receives an explanation when init fails.
    diagnostics: ?*auth.Diagnostics = null,
    /// Internal: replaced in tests.
    token_url: []const u8 = AuthorizedUser.default_token_url,
    /// Internal: replaced in tests.
    probe_limit: Io.Duration = .fromSeconds(3),
};

/// Looks for credentials in this order:
/// 1. the file named by GOOGLE_APPLICATION_CREDENTIALS;
/// 2. the file written by "gcloud auth application-default login";
/// 3. the metadata server.
pub fn init(gpa: Allocator, io: Io, environ_map: *const std.process.Environ.Map, options: Options) auth.Error!ApplicationDefault {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const quota_project = nonEmpty(environ_map, "GOOGLE_CLOUD_QUOTA_PROJECT");

    if (nonEmpty(environ_map, "GOOGLE_APPLICATION_CREDENTIALS")) |path| {
        const text = readFile(arena, io, path) catch |err| switch (err) {
            error.OutOfMemory, error.Canceled => |e| return e,
            else => return invalidFile(options.diagnostics, path, "it cannot be read"),
        };
        return fromFile(gpa, io, arena, path, text, quota_project, options);
    }

    if (try wellKnownPath(arena, environ_map)) |path| {
        if (readFile(arena, io, path)) |text| {
            return fromFile(gpa, io, arena, path, text, quota_project, options);
        } else |err| switch (err) {
            error.FileNotFound => {},
            error.OutOfMemory, error.Canceled => |e| return e,
            else => return invalidFile(options.diagnostics, path, "it cannot be read"),
        }
    }

    const server = try gpa.create(MetadataServer);
    errdefer gpa.destroy(server);
    server.* = try .init(gpa, io, .{
        .host = nonEmpty(environ_map, "GCE_METADATA_HOST") orelse MetadataServer.default_host,
        .quota_project = quota_project,
    });
    errdefer server.deinit();
    if (!try server.probe(options.probe_limit)) {
        auth.report(options.diagnostics, "no credentials found; run \"gcloud auth application-default login\"", .{});
        return error.CredentialsUnavailable;
    }
    return .{ .gpa = gpa, .source = .{ .metadata_server = server } };
}

pub fn deinit(adc: *ApplicationDefault) void {
    switch (adc.source) {
        inline else => |source| {
            source.deinit();
            adc.gpa.destroy(source);
        },
    }
    adc.* = undefined;
}

/// Valid until deinit.
pub fn credentials(adc: ApplicationDefault) auth.Credentials {
    return switch (adc.source) {
        inline else => |source| source.credentials(),
    };
}

fn fromFile(
    gpa: Allocator,
    io: Io,
    arena: Allocator,
    path: []const u8,
    text: []const u8,
    quota_project: ?[]const u8,
    options: Options,
) auth.Error!ApplicationDefault {
    const File = struct {
        type: []const u8,
        client_id: ?[]const u8 = null,
        client_secret: ?[]const u8 = null,
        refresh_token: ?[]const u8 = null,
        quota_project_id: ?[]const u8 = null,
    };
    const file = std.json.parseFromSliceLeaky(File, arena, text, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        else => return invalidFile(options.diagnostics, path, "it is not a credential file"),
    };
    if (!std.mem.eql(u8, file.type, "authorized_user")) {
        auth.report(options.diagnostics, "credentials of type \"{s}\" in {s} are not supported yet", .{ file.type, path });
        return error.UnsupportedCredentialType;
    }
    const user = try gpa.create(AuthorizedUser);
    errdefer gpa.destroy(user);
    user.* = try .init(gpa, io, .{
        .client_id = file.client_id orelse return invalidFile(options.diagnostics, path, "client_id is missing"),
        .client_secret = file.client_secret orelse return invalidFile(options.diagnostics, path, "client_secret is missing"),
        .refresh_token = file.refresh_token orelse return invalidFile(options.diagnostics, path, "refresh_token is missing"),
        .quota_project = quota_project orelse file.quota_project_id,
        .token_url = options.token_url,
    });
    return .{ .gpa = gpa, .source = .{ .authorized_user = user } };
}

fn invalidFile(diagnostics: ?*auth.Diagnostics, path: []const u8, reason: []const u8) auth.Error {
    auth.report(diagnostics, "cannot use credentials from {s}: {s}", .{ path, reason });
    return error.InvalidCredentials;
}

fn readFile(arena: Allocator, io: Io, path: []const u8) ![]u8 {
    return Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(1024 * 1024));
}

fn wellKnownPath(arena: Allocator, environ_map: *const std.process.Environ.Map) Allocator.Error!?[]const u8 {
    const name = "application_default_credentials.json";
    if (nonEmpty(environ_map, "CLOUDSDK_CONFIG")) |dir| return try std.fs.path.join(arena, &.{ dir, name });
    if (nonEmpty(environ_map, "HOME")) |home| return try std.fs.path.join(arena, &.{ home, ".config", "gcloud", name });
    return null;
}

fn nonEmpty(environ_map: *const std.process.Environ.Map, name: []const u8) ?[]const u8 {
    const value = environ_map.get(name) orelse return null;
    return if (value.len == 0) null else value;
}
```

- [ ] **Step 4: Run the tests to verify they pass**

Run:

```bash
zig build test --summary all
```

Expected: PASS, and the output contains `run test adc 8 pass`.

- [ ] **Step 5: Commit**

```bash
git add build.zig src/auth tests
git commit -m "Add Application Default Credentials"
```

### Task 5: Errors, options and retry policy

**Implements:** R12 (codes and diagnostics), R14 (policy)

**Files:**
- Test: `src/gax/errors_test.zig`
- Test: `src/gax/options_test.zig`
- Create: `src/gax/root.zig`
- Modify: `build.zig` — `build`: add the `gax` module; `test_imports`
- Create: `src/gax/errors.zig`
- Create: `src/gax/options.zig`

**Interfaces:**
- Consumes: `wkt.json.decode` and `wkt.Any` from Tasks 1 and 2; `auth.Credentials` from Task 3
- Produces:
  - Module `google_cloud_gax`: `Error`; `Code` with `toError()`, `fromName(name) ?Code` and `fromHttpStatus(u16)`; `Diagnostics.init(gpa)`, `deinit()`, `reset()`, `clear(http_status: ?u16)` and `record(Failure)`, with fields `http_status: ?u16`, `message`, `details: []const wkt.Any` and `attempts: u32`.
  - `errors.Failure{code, http_status, message, details}` with `fromResponse(arena, status: u16, body)`.
  - `RetryPolicy{max_attempts, initial_backoff, max_backoff, multiplier, retryable}` with `none`, `allows(Code)` and `backoff(attempt: u32, fraction: f64) Io.Duration`.
  - `CallOptions{timeout, retry, diagnostics}`, `ClientOptions{gpa, io, credentials, endpoint, timeout, retry}`, `Method{name, http_method, bindings: []const Binding{path, body}, timeout, retry}` where `Body = union(enum){none, all, field: []const u8}`, and `Response(T){value, arena}` with `deinit()`.

- [ ] **Step 1: Write the failing tests and the build wiring**

`src/gax/errors_test.zig`:

```zig
const std = @import("std");
const testing = std.testing;
const errors = @import("errors.zig");
const Code = errors.Code;

test "every canonical code has a name and an error" {
    const cases = [_]struct { []const u8, errors.Error }{
        .{ "CANCELLED", error.RpcCancelled },
        .{ "UNKNOWN", error.Unknown },
        .{ "INVALID_ARGUMENT", error.InvalidArgument },
        .{ "DEADLINE_EXCEEDED", error.DeadlineExceeded },
        .{ "NOT_FOUND", error.NotFound },
        .{ "ALREADY_EXISTS", error.AlreadyExists },
        .{ "PERMISSION_DENIED", error.PermissionDenied },
        .{ "RESOURCE_EXHAUSTED", error.ResourceExhausted },
        .{ "FAILED_PRECONDITION", error.FailedPrecondition },
        .{ "ABORTED", error.Aborted },
        .{ "OUT_OF_RANGE", error.OutOfRange },
        .{ "UNIMPLEMENTED", error.Unimplemented },
        .{ "INTERNAL", error.Internal },
        .{ "UNAVAILABLE", error.Unavailable },
        .{ "DATA_LOSS", error.DataLoss },
        .{ "UNAUTHENTICATED", error.Unauthenticated },
    };
    try testing.expectEqual(@typeInfo(Code).@"enum".field_names.len, cases.len);
    for (cases) |case| try testing.expectEqual(case[1], Code.fromName(case[0]).?.toError());
    try testing.expectEqual(null, Code.fromName("OK"));
}

test "HTTP statuses map to codes" {
    const cases = [_]struct { u16, Code }{
        .{ 302, .unknown },           .{ 400, .invalid_argument },   .{ 401, .unauthenticated },
        .{ 403, .permission_denied }, .{ 404, .not_found },          .{ 409, .aborted },
        .{ 418, .unknown },           .{ 429, .resource_exhausted }, .{ 499, .cancelled },
        .{ 500, .internal },          .{ 501, .unimplemented },      .{ 502, .unavailable },
        .{ 503, .unavailable },       .{ 504, .deadline_exceeded },
    };
    for (cases) |case| try testing.expectEqual(case[1], Code.fromHttpStatus(case[0]));
}

test "Failure prefers the named status and falls back to the HTTP status" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const named = errors.Failure.fromResponse(arena.allocator(), 409,
        \\{"error":{"code":409,"message":"exists","status":"ALREADY_EXISTS","details":[{"@type":"t"}]}}
    );
    try testing.expectEqual(Code.already_exists, named.code);
    try testing.expectEqualStrings("exists", named.message);
    try testing.expectEqualStrings("{\"@type\":\"t\"}", named.details[0].json);
    for ([_][]const u8{ "<html>", "{}", "{\"error\":{\"status\":\"NEW_CODE\"}}" }) |body| {
        try testing.expectEqual(Code.unavailable, errors.Failure.fromResponse(arena.allocator(), 503, body).code);
    }
}

test "Diagnostics owns its memory and keeps the attempt count" {
    var diagnostics: errors.Diagnostics = .init(testing.allocator);
    defer diagnostics.deinit();
    diagnostics.attempts = 3;
    diagnostics.record(.{ .code = .not_found, .http_status = 404, .message = "gone", .details = &.{.{ .json = "{}" }} });
    try testing.expectEqual(404, diagnostics.http_status);
    try testing.expectEqualStrings("gone", diagnostics.message);
    try testing.expectEqual(1, diagnostics.details.len);
    try testing.expectEqual(3, diagnostics.attempts);
    diagnostics.reset();
    try testing.expectEqual(0, diagnostics.attempts);
    try testing.expectEqualStrings("", diagnostics.message);
}
```

`src/gax/options_test.zig`:

```zig
const std = @import("std");
const testing = std.testing;
const RetryPolicy = @import("options.zig").RetryPolicy;

test "backoff grows by the multiplier, is capped, and scales with the random fraction" {
    const policy: RetryPolicy = .{
        .max_attempts = 5,
        .initial_backoff = .fromSeconds(2),
        .max_backoff = .fromSeconds(10),
        .multiplier = 2.0,
    };
    try testing.expectEqual(0, policy.backoff(1, 0).toMilliseconds());
    try testing.expectEqual(1000, policy.backoff(1, 0.5).toMilliseconds());
    try testing.expectEqual(2000, policy.backoff(2, 0.5).toMilliseconds());
    try testing.expectEqual(4000, policy.backoff(3, 0.5).toMilliseconds());
    try testing.expectEqual(5000, policy.backoff(4, 0.5).toMilliseconds());
    try testing.expectEqual(5000, policy.backoff(1000, 0.5).toMilliseconds());
}

test "only listed codes are retryable" {
    const policy: RetryPolicy = .{ .max_attempts = 2, .retryable = &.{.unavailable} };
    try testing.expect(policy.allows(.unavailable));
    try testing.expect(!policy.allows(.internal));
    try testing.expect(!RetryPolicy.none.allows(.unavailable));
}
```

`src/gax/root.zig`:

```zig
//! Runtime shared by all generated clients: options, errors, retries and transport.

const errors = @import("errors.zig");
const options = @import("options.zig");

pub const Error = errors.Error;
pub const Code = errors.Code;
pub const Diagnostics = errors.Diagnostics;

pub const CallOptions = options.CallOptions;
pub const ClientOptions = options.ClientOptions;
pub const Method = options.Method;
pub const Response = options.Response;
pub const RetryPolicy = options.RetryPolicy;

test {
    _ = @import("errors_test.zig");
    _ = @import("options_test.zig");
}
```

In `build.zig`, replace:

```zig

    const test_imports = 
```

with:

```zig
    const gax = b.addModule("google_cloud_gax", .{
        .root_source_file = b.path("src/gax/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "google_cloud_auth", .module = auth },
            .{ .name = "google_cloud_wkt", .module = wkt },
        },
    });

    const test_imports = 
```

In `build.zig`, replace:

```zig
        .{ .name = "google_cloud_auth", .module = auth },
        .{ .name = "fake_server"
```

with:

```zig
        .{ .name = "google_cloud_auth", .module = auth },
        .{ .name = "google_cloud_gax", .module = gax },
        .{ .name = "fake_server"
```

In `build.zig`, replace:

```zig
    addTest(b, test_step, "wkt", wkt);
```

with:

```zig
    addTest(b, test_step, "wkt", wkt);
    addTest(b, test_step, "gax", gax);
```

- [ ] **Step 2: Run the tests to verify they fail**

Run:

```bash
zig build test
```

Expected: FAIL, and the output contains `errors.zig`.

- [ ] **Step 3: Implement errors and options**

`src/gax/errors.zig`:

```zig
const std = @import("std");
const wkt = @import("google_cloud_wkt");
const Allocator = std.mem.Allocator;

/// Everything a client call can return.
pub const Error = error{
    // Canonical status codes.
    InvalidArgument,
    DeadlineExceeded,
    NotFound,
    AlreadyExists,
    PermissionDenied,
    ResourceExhausted,
    FailedPrecondition,
    Aborted,
    OutOfRange,
    Unimplemented,
    Internal,
    Unavailable,
    DataLoss,
    Unauthenticated,
    Unknown,
    /// The service reported CANCELLED. Compare Canceled, which means that the
    /// calling task was cancelled.
    RpcCancelled,

    /// The request matches no URL or holds a value JSON cannot represent;
    /// nothing was sent.
    InvalidRequest,
    /// The service sent a success response that could not be decoded.
    InvalidResponse,
    ResponseTooLarge,
    /// The Io implementation cannot run the concurrent task a time limit needs.
    ConcurrencyUnavailable,
    OutOfMemory,
    Canceled,
};

/// Canonical status codes other than OK.
pub const Code = enum {
    cancelled,
    unknown,
    invalid_argument,
    deadline_exceeded,
    not_found,
    already_exists,
    permission_denied,
    resource_exhausted,
    failed_precondition,
    aborted,
    out_of_range,
    unimplemented,
    internal,
    unavailable,
    data_loss,
    unauthenticated,

    pub fn toError(code: Code) Error {
        return switch (code) {
            .cancelled => error.RpcCancelled,
            .unknown => error.Unknown,
            .invalid_argument => error.InvalidArgument,
            .deadline_exceeded => error.DeadlineExceeded,
            .not_found => error.NotFound,
            .already_exists => error.AlreadyExists,
            .permission_denied => error.PermissionDenied,
            .resource_exhausted => error.ResourceExhausted,
            .failed_precondition => error.FailedPrecondition,
            .aborted => error.Aborted,
            .out_of_range => error.OutOfRange,
            .unimplemented => error.Unimplemented,
            .internal => error.Internal,
            .unavailable => error.Unavailable,
            .data_loss => error.DataLoss,
            .unauthenticated => error.Unauthenticated,
        };
    }

    /// Parses a name such as "NOT_FOUND".
    pub fn fromName(name: []const u8) ?Code {
        inline for (@typeInfo(Code).@"enum".field_names) |field| {
            if (std.ascii.eqlIgnoreCase(field, name)) return @field(Code, field);
        }
        return null;
    }

    /// The code for a response that does not name one.
    pub fn fromHttpStatus(status: u16) Code {
        return switch (status) {
            400 => .invalid_argument,
            401 => .unauthenticated,
            403 => .permission_denied,
            404 => .not_found,
            409 => .aborted,
            429 => .resource_exhausted,
            499 => .cancelled,
            500 => .internal,
            501 => .unimplemented,
            502, 503 => .unavailable,
            504 => .deadline_exceeded,
            else => .unknown,
        };
    }
};

/// Why one attempt failed.
pub const Failure = struct {
    code: Code,
    http_status: ?u16 = null,
    message: []const u8 = "",
    details: []const wkt.Any = &.{},

    /// Reads the JSON error envelope that Google APIs send, if there is one.
    pub fn fromResponse(arena: Allocator, status: u16, body: []const u8) Failure {
        const fallback: Failure = .{ .code = .fromHttpStatus(status), .http_status = status };
        const envelope = wkt.json.decode(Envelope, arena, body) catch return fallback;
        const status_info = envelope.@"error" orelse return fallback;
        return .{
            .code = Code.fromName(status_info.status) orelse fallback.code,
            .http_status = status,
            .message = status_info.message,
            .details = status_info.details,
        };
    }

    const Envelope = struct { @"error": ?StatusInfo = null };
    const StatusInfo = struct {
        status: []const u8 = "",
        message: []const u8 = "",
        details: []const wkt.Any = &.{},
    };
};

/// Receives details about a failed call through CallOptions.diagnostics. Reset
/// at the start of every call that uses it. Do not share one between
/// concurrent calls.
pub const Diagnostics = struct {
    arena: std.heap.ArenaAllocator,
    /// Null when no response was received.
    http_status: ?u16 = null,
    message: []const u8 = "",
    /// The service's structured error details, such as google.rpc.ErrorInfo.
    details: []const wkt.Any = &.{},
    /// How many times the request was attempted.
    attempts: u32 = 0,

    pub fn init(gpa: Allocator) Diagnostics {
        return .{ .arena = .init(gpa) };
    }

    pub fn deinit(d: *Diagnostics) void {
        d.arena.deinit();
        d.* = undefined;
    }

    pub fn reset(d: *Diagnostics) void {
        _ = d.arena.reset(.retain_capacity);
        d.* = .{ .arena = d.arena };
    }

    /// Forgets an earlier attempt's failure, but keeps the attempt count.
    pub fn clear(d: *Diagnostics, http_status: ?u16) void {
        const attempts = d.attempts;
        d.reset();
        d.attempts = attempts;
        d.http_status = http_status;
    }

    /// Copies "failure". Details are dropped if memory runs out.
    pub fn record(d: *Diagnostics, failure: Failure) void {
        d.clear(failure.http_status);
        const arena = d.arena.allocator();
        d.message = arena.dupe(u8, failure.message) catch return;
        const details = arena.alloc(wkt.Any, failure.details.len) catch return;
        for (details, failure.details) |*copy, detail| copy.* = .{ .json = arena.dupe(u8, detail.json) catch return };
        d.details = details;
    }
};
```

`src/gax/options.zig`:

```zig
const std = @import("std");
const auth = @import("google_cloud_auth");
const errors = @import("errors.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;

/// When and how to repeat a failed call.
///
/// A server may close an idle connection just as it is reused. That surfaces
/// as error.Unavailable, so callers who want it hidden should allow retries on
/// "unavailable" for calls that are safe to repeat.
pub const RetryPolicy = struct {
    /// Includes the first attempt; 1 disables retries.
    max_attempts: u32 = 1,
    initial_backoff: Io.Duration = .fromSeconds(1),
    max_backoff: Io.Duration = .fromSeconds(60),
    multiplier: f64 = 2.0,
    retryable: []const errors.Code = &.{},

    pub const none: RetryPolicy = .{};

    pub fn allows(policy: RetryPolicy, code: errors.Code) bool {
        return std.mem.findScalar(errors.Code, policy.retryable, code) != null;
    }

    /// The wait after attempt number "attempt" (from 1). "fraction" is random in [0, 1).
    pub fn backoff(policy: RetryPolicy, attempt: u32, fraction: f64) Io.Duration {
        const initial: f64 = @floatFromInt(policy.initial_backoff.nanoseconds);
        const max: f64 = @floatFromInt(policy.max_backoff.nanoseconds);
        const exponent: f64 = @floatFromInt(attempt - 1);
        const cap = @min(max, initial * std.math.pow(f64, policy.multiplier, exponent));
        return .fromNanoseconds(@intFromFloat(cap * fraction));
    }
};

/// Settings for one call. Null fields use the client's setting, or else the
/// method's default.
pub const CallOptions = struct {
    /// Limits the whole call: authentication, every attempt, and backoff.
    timeout: ?Io.Duration = null,
    retry: ?RetryPolicy = null,
    diagnostics: ?*errors.Diagnostics = null,
};

pub const ClientOptions = struct {
    gpa: Allocator,
    io: Io,
    /// Borrowed; whatever is behind it must outlive the client.
    credentials: auth.Credentials,
    /// Such as "https://secretmanager.googleapis.com", which is the default for
    /// Secret Manager. An "http://" endpoint needs anonymous credentials.
    endpoint: ?[]const u8 = null,
    timeout: ?Io.Duration = null,
    retry: ?RetryPolicy = null,
};

/// Describes one RPC. Generated code declares one per method.
pub const Method = struct {
    name: []const u8,
    http_method: std.http.Method,
    bindings: []const Binding,
    timeout: Io.Duration,
    retry: RetryPolicy = .none,

    pub const Binding = struct {
        /// A google.api.http path template, such as "/v1/{name=projects/*/secrets/*}:enable".
        path: []const u8,
        body: Body = .none,
    };

    pub const Body = union(enum) {
        /// There is no body.
        none,
        /// Every field that is not in the path.
        all,
        /// The named field.
        field: []const u8,
    };
};

/// A decoded response that owns its memory.
pub fn Response(comptime T: type) type {
    return struct {
        value: T,
        arena: std.heap.ArenaAllocator,

        /// Frees everything reachable from "value".
        pub fn deinit(r: *@This()) void {
            r.arena.deinit();
            r.* = undefined;
        }
    };
}
```

- [ ] **Step 4: Run the tests to verify they pass**

Run:

```bash
zig build test --summary all
```

Expected: PASS, and the output contains `run test gax 7 pass`.

- [ ] **Step 5: Commit**

```bash
git add build.zig src/gax
git commit -m "Add gax errors, options and retry policy"
```

### Task 6: URL binding

**Implements:** R11

**Files:**
- Test: `src/gax/binding_test.zig`
- Modify: `src/gax/root.zig` — public declarations and the `test` block (whole file shown)
- Create: `src/gax/binding.zig`

**Interfaces:**
- Consumes: `Method` from Task 5; `wkt.json.findInvalid` and the comptime helpers from Task 2
- Produces:
  - `binding.bind(arena, comptime method: Method, endpoint: []const u8, request) Allocator.Error!Result`, where `Result = union(enum){ bound: Bound{url: []const u8, body: ?[]u8}, invalid: []const u8 }`.

- [ ] **Step 1: Write the failing test**

`src/gax/binding_test.zig`:

```zig
const std = @import("std");
const wkt = @import("google_cloud_wkt");
const testing = std.testing;
const bind = @import("binding.zig").bind;
const Method = @import("options.zig").Method;

const Color = enum(i32) { none = 0, red = 1, _ };
const Thing = struct { name: []const u8 = "", labels: wkt.Map([]const u8) = .{} };
const Nested = struct { version: i32 = 0, tags: []const []const u8 = &.{} };
const Request = struct {
    name: []const u8 = "",
    thing: ?Thing = null,
    page_size: i32 = 0,
    filter: []const u8 = "",
    data: []const u8 = "",
    color: Color = .none,
    deep: bool = false,
    options: ?Nested = null,
    update_mask: ?wkt.FieldMask = null,
    since: ?wkt.Timestamp = null,
    things: []const Thing = &.{},
    choice: ?ChoiceOneof = null,

    pub const ChoiceOneof = union(enum) { pick_a: i64, pick_b: []const u8 };
    pub const proto_meta: wkt.Meta = .{ .bytes = &.{"data"} };
};

const alt = "%24alt=json%3Benum-encoding%3Dint";

fn method(comptime bindings: []const Method.Binding) Method {
    return .{ .name = "DoThing", .http_method = .GET, .bindings = bindings, .timeout = .fromSeconds(60) };
}

fn expectBound(comptime m: Method, request: Request, url: []const u8, body: ?[]const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const result = try bind(arena.allocator(), m, "https://x", request);
    if (result == .invalid) {
        std.debug.print("{s}\n", .{result.invalid});
        return error.UnexpectedInvalid;
    }
    try testing.expectEqualStrings(url, result.bound.url);
    if (body) |expected| try testing.expectEqualStrings(expected, result.bound.body.?) else try testing.expectEqual(null, result.bound.body);
}

fn expectInvalid(comptime m: Method, request: Request, message_part: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const result = try bind(arena.allocator(), m, "https://x", request);
    try testing.expect(std.mem.find(u8, result.invalid, message_part) != null);
}

const get = method(&.{
    .{ .path = "/v1/{name=projects/*/things/*}:go" },
    .{ .path = "/v1/{name=projects/*/locations/*/things/*}:go" },
});

test "the first matching binding is used" {
    try expectBound(get, .{ .name = "projects/p/things/t" }, "https://x/v1/projects/p/things/t:go?" ++ alt, null);
    try expectBound(get, .{ .name = "projects/p/locations/l/things/t" }, "https://x/v1/projects/p/locations/l/things/t:go?" ++ alt, null);
}

test "a name that matches no binding is invalid, and the message names the field" {
    for ([_][]const u8{
        "",                     "projects/p",           "projects//things/t", "projects/p/things/t/", "/projects/p/things/t",
        "projects/p/things/..", "projects/../things/t", "projects/p/other/t",
    }) |name| try expectInvalid(get, .{ .name = name }, "name like \"projects/*/things/*\"");
}

test "path values are percent-encoded" {
    try expectBound(get, .{ .name = "projects/p q/things/a?b#c%" }, "https://x/v1/projects/p%20q/things/a%3Fb%23c%25:go?" ++ alt, null);
}

test "remaining fields become query parameters" {
    try expectBound(get, .{
        .name = "projects/p/things/t",
        .page_size = 5,
        .filter = "a=b&c",
        .data = "\xfb\xff",
        .color = .red,
        .deep = true,
        .options = .{ .version = 3, .tags = &.{ "x", "y z" } },
        .update_mask = .{ .paths = &.{ "labels", "page_size" } },
        .since = .{ .seconds = 0 },
        .choice = .{ .pick_a = 7 },
    }, "https://x/v1/projects/p/things/t:go?pageSize=5&filter=a%3Db%26c&data=%2B%2F8%3D&color=1&deep=true" ++
        "&options.version=3&options.tags=x&options.tags=y%20z&updateMask=labels%2CpageSize" ++
        "&since=1970-01-01T00%3A00%3A00Z&pickA=7&" ++ alt, null);
}

test "repeated messages cannot be query parameters" {
    try expectInvalid(get, .{ .name = "projects/p/things/t", .things = &.{.{}} }, "query parameter");
}

test "body * holds every field outside the path" {
    const m = comptime method(&.{.{ .path = "/v1/{name=projects/*}:go", .body = .all }});
    try expectBound(m, .{ .name = "projects/p", .page_size = 5 }, "https://x/v1/projects/p:go?" ++ alt, "{\"pageSize\":5}");
    try expectBound(m, .{ .name = "projects/p" }, "https://x/v1/projects/p:go?" ++ alt, "{}");
}

test "a named body keeps nested path fields, and the rest go in the query" {
    const m = comptime method(&.{.{ .path = "/v1/{thing.name=things/*}", .body = .{ .field = "thing" } }});
    try expectBound(m, .{
        .thing = .{ .name = "things/t", .labels = .{ .entries = &.{.{ .key = "a", .value = "b" }} } },
        .update_mask = .{ .paths = &.{ "labels", "topics" } },
    }, "https://x/v1/things/t?updateMask=labels%2Ctopics&" ++ alt, "{\"name\":\"things/t\",\"labels\":{\"a\":\"b\"}}");
    try expectInvalid(m, .{}, "thing.name like \"things/*\"");
}

test "values that JSON cannot represent are refused" {
    try expectInvalid(get, .{ .name = "projects/p/things/t", .filter = "\xff" }, "field filter holds a value");
    try expectInvalid(get, .{ .name = "projects/p/things/t", .since = .{ .nanos = -5 } }, "field since holds a value");
}
```

`src/gax/root.zig` (replace the whole file):

```zig
//! Runtime shared by all generated clients: options, errors, retries and transport.

const errors = @import("errors.zig");
const options = @import("options.zig");

pub const Error = errors.Error;
pub const Code = errors.Code;
pub const Diagnostics = errors.Diagnostics;

pub const CallOptions = options.CallOptions;
pub const ClientOptions = options.ClientOptions;
pub const Method = options.Method;
pub const Response = options.Response;
pub const RetryPolicy = options.RetryPolicy;

test {
    _ = @import("errors_test.zig");
    _ = @import("options_test.zig");
    _ = @import("binding_test.zig");
}
```

- [ ] **Step 2: Run the tests to verify they fail**

Run:

```bash
zig build test
```

Expected: FAIL, and the output contains `binding.zig`.

- [ ] **Step 3: Implement binding**

`src/gax/binding.zig`:

```zig
//! Turns a request message into a URL and body, following google.api.http.

const std = @import("std");
const wkt = @import("google_cloud_wkt");
const Method = @import("options.zig").Method;
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;

/// Asks the service to send enums as integers: "$alt=json;enum-encoding=int".
const system_parameters = "%24alt=json%3Benum-encoding%3Dint";

pub const Bound = struct { url: []const u8, body: ?[]u8 };

pub const Result = union(enum) {
    bound: Bound,
    /// No binding fits; the text explains why.
    invalid: []const u8,
};

/// Uses the first binding whose path variables all match "request".
pub fn bind(arena: Allocator, comptime method: Method, endpoint: []const u8, request: anytype) Allocator.Error!Result {
    if (wkt.json.findInvalid(request)) |field| {
        return .{ .invalid = try std.fmt.allocPrint(arena, "field {s} holds a value that JSON cannot represent", .{field}) };
    }
    inline for (method.bindings) |binding| {
        const segments = comptime parsePath(binding.path);
        if (pathMatches(segments, request)) {
            return bindTo(arena, binding, segments, endpoint, request) catch |err| switch (err) {
                error.WriteFailed => error.OutOfMemory,
                error.UnsupportedQueryField => .{ .invalid = "a repeated message or map field cannot be sent as a query parameter" },
            };
        }
    }
    return .{ .invalid = comptime describeMismatch(method) };
}

/// Part of a path template.
const Segment = union(enum) {
    literal: []const u8,
    variable: Variable,

    const Variable = struct { field: []const u8, pattern: []const u8 };
};

fn parsePath(comptime path: []const u8) []const Segment {
    var segments: []const Segment = &.{};
    var rest = path;
    while (std.mem.findScalar(u8, rest, '{')) |open| {
        const close = std.mem.findScalarPos(u8, rest, open, '}') orelse @compileError("unclosed variable in " ++ path);
        const inside = rest[open + 1 .. close];
        const equals = std.mem.findScalar(u8, inside, '=');
        const pattern = if (equals) |i| inside[i + 1 ..] else "*";
        if (std.mem.find(u8, pattern, "**") != null) @compileError("unsupported pattern ** in " ++ path);
        if (open > 0) segments = segments ++ &[_]Segment{.{ .literal = rest[0..open] }};
        segments = segments ++ &[_]Segment{.{ .variable = .{ .field = inside[0 .. equals orelse inside.len], .pattern = pattern } }};
        rest = rest[close + 1 ..];
    }
    if (rest.len > 0) segments = segments ++ &[_]Segment{.{ .literal = rest }};
    return segments;
}

fn describeMismatch(comptime method: Method) []const u8 {
    var text: []const u8 = "the request matches no URL of " ++ method.name ++ "; expected ";
    for (method.bindings, 0..) |binding, i| {
        if (i > 0) text = text ++ " or ";
        var first = true;
        for (parsePath(binding.path)) |segment| switch (segment) {
            .literal => {},
            .variable => |variable| {
                text = text ++ (if (first) "" else " and ") ++ variable.field ++ " like \"" ++ variable.pattern ++ "\"";
                first = false;
            },
        };
    }
    return text;
}

fn pathMatches(comptime segments: []const Segment, request: anytype) bool {
    inline for (segments) |segment| switch (segment) {
        .literal => {},
        .variable => |variable| {
            const value = stringField(request, variable.field) orelse return false;
            if (!matches(variable.pattern, value)) return false;
        },
    };
    return true;
}

/// Reads a dotted string field, or null if a message on the way is unset.
fn stringField(message: anytype, comptime path: []const u8) ?[]const u8 {
    const dot = comptime std.mem.findScalar(u8, path, '.');
    const field = @field(message, path[0 .. dot orelse path.len]);
    if (dot) |i| return stringField(field orelse return null, path[i + 1 ..]);
    return field;
}

fn matches(pattern: []const u8, value: []const u8) bool {
    var patterns = std.mem.splitScalar(u8, pattern, '/');
    var values = std.mem.splitScalar(u8, value, '/');
    while (patterns.next()) |expected| {
        const actual = values.next() orelse return false;
        if (actual.len == 0) return false;
        // "." and ".." could be normalized away by a proxy, changing the resource.
        if (std.mem.eql(u8, actual, ".") or std.mem.eql(u8, actual, "..")) return false;
        if (!std.mem.eql(u8, expected, "*") and !std.mem.eql(u8, expected, actual)) return false;
    }
    return values.next() == null;
}

const BindError = Writer.Error || error{UnsupportedQueryField};

fn bindTo(
    arena: Allocator,
    comptime binding: Method.Binding,
    comptime segments: []const Segment,
    endpoint: []const u8,
    request: anytype,
) BindError!Result {
    var url: Writer.Allocating = .init(arena);
    const w = &url.writer;
    try w.writeAll(endpoint);
    const Request = @TypeOf(request);
    comptime var path_fields: []const []const u8 = &.{};
    comptime var path_parameters: []const []const u8 = &.{};
    inline for (segments) |segment| switch (segment) {
        .literal => |text| try w.writeAll(text),
        .variable => |variable| {
            path_fields = path_fields ++ &[_][]const u8{variable.field};
            path_parameters = path_parameters ++ &[_][]const u8{comptime jsonPath(Request, variable.field)};
            try std.Uri.Component.percentEncode(w, stringField(request, variable.field).?, isPathChar);
        },
    };
    try w.writeByte('?');
    const body: ?[]u8 = switch (binding.body) {
        .none => none: {
            try writeQuery(w, request, "", path_parameters);
            break :none null;
        },
        .all => wkt.json.encodeExcludingAlloc(arena, request, path_fields) catch return error.WriteFailed,
        .field => |name| field: {
            try writeQuery(w, request, "", path_parameters ++ &[_][]const u8{comptime jsonPath(Request, name)});
            const value = @field(request, name) orelse break :field arena.dupe(u8, "{}") catch return error.WriteFailed;
            break :field wkt.json.encodeAlloc(arena, value) catch return error.WriteFailed;
        },
    };
    try w.writeAll(system_parameters);
    return .{ .bound = .{ .url = url.written(), .body = body } };
}

/// The query parameter name of a dotted proto field path.
fn jsonPath(comptime T: type, comptime path: []const u8) []const u8 {
    const dot = std.mem.findScalar(u8, path, '.') orelse return wkt.json.jsonName(T, path);
    const head = path[0..dot];
    const Child = @typeInfo(@FieldType(T, head)).optional.child;
    return wkt.json.jsonName(T, head) ++ "." ++ jsonPath(Child, path[dot + 1 ..]);
}

/// Writes every set field as "name=value&", except those in "exclude", which
/// holds complete parameter names.
fn writeQuery(w: *Writer, message: anytype, prefix: []const u8, exclude: []const []const u8) BindError!void {
    const T = @TypeOf(message);
    const info = @typeInfo(T).@"struct";
    inline for (info.field_names, info.field_types) |name, F| {
        const field = @field(message, name);
        if (comptime wkt.json.isOneof(F)) {
            if (field) |u| switch (u) {
                inline else => |payload, tag| try writeParameter(w, @TypeOf(u), @tagName(tag), payload, prefix, exclude),
            };
        } else if (!wkt.json.isUnset(field)) {
            try writeParameter(w, T, name, if (@typeInfo(F) == .optional) field.? else field, prefix, exclude);
        }
    }
}

fn writeParameter(
    w: *Writer,
    comptime Parent: type,
    comptime name: []const u8,
    value: anytype,
    prefix: []const u8,
    exclude: []const []const u8,
) BindError!void {
    const T = @TypeOf(value);
    const json_name = comptime wkt.json.jsonName(Parent, name);
    for (exclude) |path| {
        if (path.len == prefix.len + json_name.len and std.mem.startsWith(u8, path, prefix) and
            std.mem.endsWith(u8, path, json_name)) return;
    }
    const bytes = comptime wkt.json.isBytes(Parent, name);
    if (comptime isMessage(T)) {
        const nested = if (@typeInfo(T) == .pointer) value.* else value;
        var buffer: [512]u8 = undefined;
        const nested_prefix = std.fmt.bufPrint(&buffer, "{s}{s}.", .{ prefix, json_name }) catch return error.UnsupportedQueryField;
        return writeQuery(w, nested, nested_prefix, exclude);
    }
    if (comptime @typeInfo(T) == .pointer and T != []const u8) {
        for (value) |item| {
            if (comptime isMessage(@TypeOf(item))) return error.UnsupportedQueryField;
            try writePair(w, prefix, json_name, item, bytes);
        }
        return;
    }
    if (comptime wkt.json.isMap(T)) return error.UnsupportedQueryField;
    try writePair(w, prefix, json_name, value, bytes);
}

fn isMessage(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .@"struct" => !wkt.json.isStringLike(T) and !wkt.json.isMap(T),
        .pointer => |info| info.size == .one,
        else => false,
    };
}

fn writePair(w: *Writer, prefix: []const u8, name: []const u8, value: anytype, comptime bytes: bool) Writer.Error!void {
    try w.print("{s}{s}=", .{ prefix, name });
    const T = @TypeOf(value);
    switch (@typeInfo(T)) {
        .int, .float => try w.print("{d}", .{value}),
        .bool => try w.print("{}", .{value}),
        .@"enum" => try w.print("{d}", .{@backingInt(value)}),
        .pointer => if (bytes) {
            var rest = value;
            while (rest.len > 0) {
                const chunk = rest[0..@min(rest.len, 3)];
                var buffer: [4]u8 = undefined;
                try std.Uri.Component.percentEncode(w, std.base64.standard.Encoder.encode(&buffer, chunk), isUnreserved);
                rest = rest[chunk.len..];
            }
        } else try std.Uri.Component.percentEncode(w, value, isUnreserved),
        .@"struct" => if (comptime wkt.json.isStringLike(T)) {
            var buffer: [64]u8 = undefined;
            var encoder: QueryEncoder = .{ .out = w, .writer = .{ .buffer = &buffer, .vtable = &.{ .drain = QueryEncoder.drain } } };
            try encoder.writer.print("{f}", .{value});
            try encoder.writer.flush();
        } else comptime unreachable,
        else => comptime unreachable,
    }
    try w.writeByte('&');
}

/// A writer that percent-encodes everything it forwards to "out".
const QueryEncoder = struct {
    out: *Writer,
    writer: Writer,

    fn drain(w: *Writer, data: []const []const u8, splat: usize) Writer.Error!usize {
        const encoder: *QueryEncoder = @fieldParentPtr("writer", w);
        try std.Uri.Component.percentEncode(encoder.out, w.buffered(), isUnreserved);
        w.end = 0;
        var written: usize = 0;
        for (data, 0..) |part, i| {
            const times = if (i == data.len - 1) splat else 1;
            for (0..times) |_| try std.Uri.Component.percentEncode(encoder.out, part, isUnreserved);
            written += part.len * times;
        }
        return written;
    }
};

fn isUnreserved(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '-' or c == '.' or c == '_' or c == '~';
}

fn isPathChar(c: u8) bool {
    return isUnreserved(c) or c == '/';
}
```

- [ ] **Step 4: Run the tests to verify they pass**

Run:

```bash
zig build test --summary all
```

Expected: PASS, and the output contains `run test gax 15 pass`.

- [ ] **Step 5: Commit**

```bash
git add src/gax
git commit -m "Add google.api.http URL binding"
```

### Task 7: Transport and pager

**Implements:** R6, R7 (pager; tested in Task 10), R8, R11 (nothing is sent), R12, R13, R14, R15, R16, R19 (forwarding), R20

**Files:**
- Test: `tests/transport_test.zig`
- Modify: `src/gax/root.zig` — public declarations and the `test` block (whole file shown)
- Modify: `build.zig` — the test loop in `build`
- Create: `src/gax/Transport.zig`
- Create: `src/gax/pager.zig`

**Interfaces:**
- Consumes: Tasks 2, 3, 5 and 6: `wkt.json.decode`, `auth.internal.http.send`, `auth.internal.callWithTimeout`, `bind`, `Failure`, `RetryPolicy`
- Produces:
  - `gax.Transport.init(ClientOptions, default_endpoint: []const u8) InitError!Transport` and `deinit()`, where `InitError = error{InsecureEndpoint, InvalidEndpoint, OutOfMemory}` (also `gax.InitError`).
  - `transport.call(T, comptime method, request, CallOptions) Error!Response(T)` and `transport.callEmpty(comptime method, request, CallOptions) Error!void`.
  - `gax.Pager(Request, Page, comptime method, comptime items_field)` with `init(*Transport, Request, CallOptions)`, `nextPage() Error!?Response(Page)`, `nextItem() Error!?*const Item` and `deinit()`.

- [ ] **Step 1: Write the failing test**

`tests/transport_test.zig`:

```zig
const std = @import("std");
const auth = @import("google_cloud_auth");
const gax = @import("google_cloud_gax");
const fake = @import("fake_server");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const gpa = testing.allocator;
const io = testing.io;

const Request = struct { name: []const u8 = "" };
const Reply = struct { name: []const u8 = "" };

const get: gax.Method = .{
    .name = "Get",
    .http_method = .GET,
    .bindings = &.{.{ .path = "/v1/{name=things/*}" }},
    .timeout = .fromSeconds(60),
};
const request: Request = .{ .name = "things/t" };

const fast_retry: gax.RetryPolicy = .{
    .max_attempts = 3,
    .initial_backoff = .fromMilliseconds(1),
    .max_backoff = .fromMilliseconds(2),
    .retryable = &.{.unavailable},
};

/// A server that always gives the same reply, and a transport pointed at it.
const Fixture = struct {
    reply: *fake.Reply,
    server: *fake.FakeServer,
    transport: gax.Transport,
    diagnostics: gax.Diagnostics,

    const Overrides = struct {
        credentials: auth.Credentials = auth.anonymous,
        timeout: ?Io.Duration = null,
        retry: ?gax.RetryPolicy = null,
    };

    fn init(reply: fake.Reply, overrides: Overrides) !Fixture {
        const stored = try gpa.create(fake.Reply);
        errdefer gpa.destroy(stored);
        stored.* = reply;
        const server = try fake.FakeServer.create(gpa, io, stored, sameReply);
        errdefer server.destroy();
        return .{
            .reply = stored,
            .server = server,
            .transport = try .init(.{
                .gpa = gpa,
                .io = io,
                .credentials = overrides.credentials,
                .endpoint = try server.url("/"),
                .timeout = overrides.timeout,
                .retry = overrides.retry,
            }, "https://unused.example.com"),
            .diagnostics = .init(gpa),
        };
    }

    fn deinit(f: *Fixture) void {
        f.diagnostics.deinit();
        f.transport.deinit();
        f.server.destroy();
        gpa.destroy(f.reply);
    }

    fn sameReply(context: ?*anyopaque, _: Allocator, _: usize, _: fake.Recorded) anyerror!fake.Reply {
        const reply: *fake.Reply = @ptrCast(@alignCast(context.?));
        return reply.*;
    }

    fn call(f: *Fixture, options: gax.CallOptions) gax.Error!gax.Response(Reply) {
        var with_diagnostics = options;
        with_diagnostics.diagnostics = &f.diagnostics;
        return f.transport.call(Reply, get, request, with_diagnostics);
    }
};

test "a response owns its memory, and standard headers are sent" {
    var f = try Fixture.init(.{ .body = "{\"name\":\"things/t\",\"future\":1}" }, .{});
    defer f.deinit();
    var response = try f.call(.{});
    defer response.deinit();
    try testing.expectEqualStrings("things/t", response.value.name);
    try testing.expectEqual(1, f.diagnostics.attempts);
    try testing.expectEqual(200, f.diagnostics.http_status);
    const sent = f.server.request(0);
    try testing.expectEqualStrings("/v1/things/t?%24alt=json%3Benum-encoding%3Dint", sent.target);
    try testing.expect(std.mem.startsWith(u8, sent.header("user-agent").?, "google-cloud-zig/0.1.0 zig/"));
    try testing.expectEqualStrings("identity", sent.header("accept-encoding").?);
    try testing.expectEqual(null, sent.header("authorization"));
    try testing.expectEqual(null, sent.header("content-type"));
}

test "failed calls return the canonical error and fill in the diagnostics" {
    var f = try Fixture.init(.{
        .status = .not_found,
        .body = "{\"error\":{\"code\":404,\"message\":\"no such thing\",\"status\":\"NOT_FOUND\",\"details\":[{\"@type\":\"t\",\"reason\":\"R\"}]}}",
    }, .{});
    defer f.deinit();
    try testing.expectError(error.NotFound, f.call(.{}));
    try testing.expectEqual(404, f.diagnostics.http_status);
    try testing.expectEqualStrings("no such thing", f.diagnostics.message);
    try testing.expectEqualStrings("{\"@type\":\"t\",\"reason\":\"R\"}", f.diagnostics.details[0].json);
    try testing.expectEqual(1, f.diagnostics.attempts);
}

test "a response that is not ProtoJSON is error.InvalidResponse" {
    var f = try Fixture.init(.{ .body = "{\"name\":1}" }, .{});
    defer f.deinit();
    try testing.expectError(error.InvalidResponse, f.call(.{}));
    try testing.expectEqual(200, f.diagnostics.http_status);
}

test "a response of 64 MiB is accepted, and a larger one is error.ResponseTooLarge" {
    const body = try gpa.alloc(u8, 64 * 1024 * 1024 + 1);
    defer gpa.free(body);
    @memset(body, ' ');
    body[0] = '{';
    body[1] = '}';
    var f = try Fixture.init(.{ .body = body[0 .. body.len - 1] }, .{});
    defer f.deinit();
    var response = try f.call(.{});
    response.deinit();
    f.reply.body = body;
    try testing.expectError(error.ResponseTooLarge, f.call(.{}));
    try testing.expectEqual(200, f.diagnostics.http_status);
    try testing.expect(f.diagnostics.message.len > 0);
}

test "a time limit during a token refresh ends the call without sending the RPC" {
    const tokens = try fake.FakeServer.create(gpa, io, null, struct {
        fn handle(_: ?*anyopaque, _: Allocator, index: usize, _: fake.Recorded) anyerror!fake.Reply {
            if (index > 0) return .{ .hang = true };
            return .{ .body = "{\"access_token\":\"t\",\"expires_in\":200}" };
        }
    }.handle);
    defer tokens.destroy();
    var user = try auth.AuthorizedUser.init(gpa, io, .{
        .client_id = "id",
        .client_secret = "s",
        .refresh_token = "r",
        .token_url = try tokens.url("/token"),
    });
    defer user.deinit();
    var credentials = user.credentials();
    credentials.allows_insecure_endpoint = true;
    var f = try Fixture.init(.{}, .{ .credentials = credentials });
    defer f.deinit();
    var response = try f.call(.{});
    response.deinit();
    try testing.expectError(error.DeadlineExceeded, f.call(.{ .timeout = .fromMilliseconds(200) }));
    try testing.expectEqual(2, tokens.requestCount());
    try testing.expectEqual(1, f.server.requestCount());
}

test "an unmatched name is error.InvalidRequest and sends nothing" {
    var f = try Fixture.init(.{}, .{});
    defer f.deinit();
    try testing.expectError(error.InvalidRequest, f.transport.call(Reply, get, Request{ .name = "bad" }, .{ .diagnostics = &f.diagnostics }));
    try testing.expect(std.mem.find(u8, f.diagnostics.message, "name like \"things/*\"") != null);
    try testing.expectEqual(0, f.server.requestCount());
}

test "retries happen only when the policy allows the code, and per-call policies win" {
    var f = try Fixture.init(.{ .status = .service_unavailable }, .{ .retry = fast_retry });
    defer f.deinit();
    try testing.expectError(error.Unavailable, f.call(.{}));
    try testing.expectEqual(3, f.diagnostics.attempts);
    try testing.expectEqual(3, f.server.requestCount());

    try testing.expectError(error.Unavailable, f.call(.{ .retry = .none }));
    try testing.expectEqual(1, f.diagnostics.attempts);

    f.reply.status = .internal_server_error;
    try testing.expectError(error.Internal, f.call(.{}));
    try testing.expectEqual(1, f.diagnostics.attempts);
}

test "a method without a policy is tried once" {
    var f = try Fixture.init(.{ .status = .service_unavailable }, .{});
    defer f.deinit();
    try testing.expectError(error.Unavailable, f.call(.{}));
    try testing.expectEqual(1, f.server.requestCount());
}

test "a retry that would start after the deadline is not attempted" {
    var f = try Fixture.init(.{ .status = .service_unavailable }, .{});
    defer f.deinit();
    var slow = fast_retry;
    slow.initial_backoff = .fromSeconds(1_000_000_000);
    slow.max_backoff = slow.initial_backoff;
    try testing.expectError(error.Unavailable, f.call(.{ .retry = slow }));
    try testing.expectEqual(1, f.diagnostics.attempts);
}

test "a server that never answers gives error.DeadlineExceeded promptly" {
    var f = try Fixture.init(.{ .hang = true }, .{ .timeout = .fromSeconds(60) });
    defer f.deinit();
    const start = Io.Clock.awake.now(io);
    try testing.expectError(error.DeadlineExceeded, f.call(.{ .timeout = .fromMilliseconds(200) }));
    const elapsed = start.durationTo(Io.Clock.awake.now(io));
    try testing.expect(elapsed.toMilliseconds() >= 200);
    try testing.expect(elapsed.toMilliseconds() < 2000);
    try testing.expectEqual(null, f.diagnostics.http_status);
}

test "cancelling the caller stops the request" {
    var f = try Fixture.init(.{ .hang = true }, .{});
    defer f.deinit();
    var future = try io.concurrent(Fixture.call, .{ &f, .{} });
    while (f.server.requestCount() == 0) try io.sleep(.fromMilliseconds(5), .awake);
    try testing.expectError(error.Canceled, future.cancel(io));
    try f.server.disconnected.waitTimeout(io, .{ .duration = .{ .raw = .fromSeconds(2), .clock = .awake } });
}

test "redirects are not followed" {
    const target = try fake.FakeServer.create(gpa, io, null, struct {
        fn handle(_: ?*anyopaque, _: Allocator, _: usize, _: fake.Recorded) anyerror!fake.Reply {
            return .{};
        }
    }.handle);
    defer target.destroy();
    var f = try Fixture.init(.{
        .status = .found,
        .headers = &.{.{ .name = "Location", .value = try target.url("/stolen") }},
    }, .{});
    defer f.deinit();
    try testing.expectError(error.Unknown, f.call(.{}));
    try testing.expectEqual(302, f.diagnostics.http_status);
    try testing.expectEqual(0, target.requestCount());
}

test "one transport serves 16 concurrent calls" {
    var f = try Fixture.init(.{ .body = "{\"name\":\"n\"}" }, .{});
    defer f.deinit();
    var succeeded: std.atomic.Value(u32) = .init(0);
    var group: Io.Group = .init;
    defer group.cancel(io);
    for (0..16) |_| {
        try group.concurrent(io, struct {
            fn run(transport: *gax.Transport, count: *std.atomic.Value(u32)) Io.Cancelable!void {
                var response = transport.call(Reply, get, request, .{}) catch return;
                defer response.deinit();
                _ = count.fetchAdd(1, .monotonic);
            }
        }.run, .{ &f.transport, &succeeded });
    }
    try group.await(io);
    try testing.expectEqual(16, succeeded.load(.monotonic));
}

fn fixedHeaders(_: *anyopaque, _: Allocator, _: ?*auth.Diagnostics) auth.Error![]const std.http.Header {
    return &.{
        .{ .name = "Authorization", .value = "Bearer t" },
        .{ .name = "x-goog-user-project", .value = "quota" },
    };
}

test "credential headers are forwarded" {
    var f = try Fixture.init(.{}, .{ .credentials = .{
        .context = undefined,
        .vtable = &.{ .getHeaders = fixedHeaders },
        .allows_insecure_endpoint = true,
    } });
    defer f.deinit();
    var response = try f.call(.{});
    response.deinit();
    try testing.expectEqualStrings("Bearer t", f.server.request(0).header("authorization").?);
    try testing.expectEqualStrings("quota", f.server.request(0).header("x-goog-user-project").?);
}

fn rejected(_: *anyopaque, _: Allocator, diagnostics: ?*auth.Diagnostics) auth.Error![]const std.http.Header {
    diagnostics.?.set("login expired", .{});
    return error.TokenRefreshRejected;
}

fn unreachableServer(_: *anyopaque, _: Allocator, _: ?*auth.Diagnostics) auth.Error![]const std.http.Header {
    return error.TokenRefreshFailed;
}

test "auth failures become Unauthenticated or Unavailable" {
    var f = try Fixture.init(.{}, .{ .credentials = .{
        .context = undefined,
        .vtable = &.{ .getHeaders = rejected },
        .allows_insecure_endpoint = true,
    } });
    defer f.deinit();
    try testing.expectError(error.Unauthenticated, f.call(.{}));
    try testing.expectEqualStrings("login expired", f.diagnostics.message);
    f.transport.credentials.vtable = &.{ .getHeaders = unreachableServer };
    try testing.expectError(error.Unavailable, f.call(.{}));
    try testing.expectEqual(0, f.server.requestCount());
}

test "http endpoints need credentials that allow them" {
    const secret: auth.Credentials = .{ .context = undefined, .vtable = &.{ .getHeaders = fixedHeaders } };
    const cases = [_]struct { []const u8, auth.Credentials, ?gax.InitError }{
        .{ "http://localhost:1", secret, error.InsecureEndpoint },
        .{ "HTTP://localhost:1", secret, error.InsecureEndpoint },
        .{ "http://localhost:1", auth.anonymous, null },
        .{ "https://example.com/", secret, null },
        .{ "ftp://example.com", secret, error.InvalidEndpoint },
        .{ "example.com", secret, error.InvalidEndpoint },
    };
    for (cases) |case| {
        const options: gax.ClientOptions = .{ .gpa = gpa, .io = io, .credentials = case[1], .endpoint = case[0] };
        if (case[2]) |expected| {
            try testing.expectError(expected, gax.Transport.init(options, "https://unused.example.com"));
        } else {
            var transport = try gax.Transport.init(options, "https://unused.example.com");
            transport.deinit();
        }
    }
}
```

`src/gax/root.zig` (replace the whole file):

```zig
//! Runtime shared by all generated clients: options, errors, retries and transport.

const errors = @import("errors.zig");
const options = @import("options.zig");

pub const Error = errors.Error;
pub const Code = errors.Code;
pub const Diagnostics = errors.Diagnostics;

pub const CallOptions = options.CallOptions;
pub const ClientOptions = options.ClientOptions;
pub const Method = options.Method;
pub const Response = options.Response;
pub const RetryPolicy = options.RetryPolicy;

pub const InitError = Transport.InitError;
pub const Pager = @import("pager.zig").Pager;
pub const Transport = @import("Transport.zig");

test {
    _ = @import("errors_test.zig");
    _ = @import("options_test.zig");
    _ = @import("binding_test.zig");
}
```

In `build.zig`, replace:

```zig
[_][]const u8{ "token", "adc" }
```

with:

```zig
[_][]const u8{ "token", "adc", "transport" }
```

- [ ] **Step 2: Run the tests to verify they fail**

Run:

```bash
zig build test
```

Expected: FAIL, and the output contains `Transport.zig`.

- [ ] **Step 3: Implement the transport and pager**

`src/gax/Transport.zig`:

```zig
//! Sends RPCs as HTTP/JSON requests, with a total time limit and retries.

const std = @import("std");
const auth = @import("google_cloud_auth");
const wkt = @import("google_cloud_wkt");
const bind = @import("binding.zig").bind;
const errors = @import("errors.zig");
const options_ = @import("options.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Error = errors.Error;
const Failure = errors.Failure;
const CallOptions = options_.CallOptions;
const Method = options_.Method;
const Response = options_.Response;
const Transport = @This();

const max_response_bytes = 64 * 1024 * 1024;

gpa: Allocator,
credentials: auth.Credentials,
endpoint: []u8,
timeout: ?Io.Duration,
retry: ?options_.RetryPolicy,
http_client: std.http.Client,

pub const InitError = error{
    /// An "http://" endpoint was combined with credentials that must stay secret.
    InsecureEndpoint,
    /// The endpoint is not an http:// or https:// URL.
    InvalidEndpoint,
    OutOfMemory,
};

/// The result must not move after the first call.
pub fn init(options: options_.ClientOptions, default_endpoint: []const u8) InitError!Transport {
    const endpoint = std.mem.trimEnd(u8, options.endpoint orelse default_endpoint, "/");
    const uri = std.Uri.parse(endpoint) catch return error.InvalidEndpoint;
    if (uri.host == null) return error.InvalidEndpoint;
    if (std.ascii.eqlIgnoreCase(uri.scheme, "http")) {
        if (!options.credentials.allows_insecure_endpoint) return error.InsecureEndpoint;
    } else if (!std.ascii.eqlIgnoreCase(uri.scheme, "https")) {
        return error.InvalidEndpoint;
    }
    return .{
        .gpa = options.gpa,
        .credentials = options.credentials,
        .endpoint = try options.gpa.dupe(u8, endpoint),
        .timeout = options.timeout,
        .retry = options.retry,
        .http_client = .{ .allocator = options.gpa, .io = options.io },
    };
}

pub fn deinit(t: *Transport) void {
    t.http_client.deinit();
    t.gpa.free(t.endpoint);
    t.* = undefined;
}

/// Performs an RPC and decodes its response. Safe to call concurrently.
pub fn call(t: *Transport, comptime T: type, comptime method: Method, request: anytype, options: CallOptions) Error!Response(T) {
    var arena: std.heap.ArenaAllocator = .init(t.gpa);
    errdefer arena.deinit();
    const success = try t.execute(arena.allocator(), method, request, options);
    const value = wkt.json.decode(T, arena.allocator(), success.body) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        error.InvalidProtoJson => {
            if (options.diagnostics) |d| d.record(.{
                .code = .internal,
                .http_status = success.http_status,
                .message = "the response is not valid ProtoJSON for " ++ method.name,
            });
            return error.InvalidResponse;
        },
    };
    return .{ .value = value, .arena = arena };
}

/// Performs an RPC whose response is google.protobuf.Empty.
pub fn callEmpty(t: *Transport, comptime method: Method, request: anytype, options: CallOptions) Error!void {
    var arena: std.heap.ArenaAllocator = .init(t.gpa);
    defer arena.deinit();
    _ = try t.execute(arena.allocator(), method, request, options);
}

/// A 2xx response.
const Success = struct { http_status: u16, body: []const u8 };

const Outcome = union(enum) {
    success: Success,
    failure: Failure,
    /// The HTTP status of a response with an oversized body.
    too_large: u16,
    /// A local problem that no retry can fix.
    fatal: Error,
};

fn execute(t: *Transport, arena: Allocator, comptime method: Method, request: anytype, options: CallOptions) Error!Success {
    const io = t.http_client.io;
    const timeout = options.timeout orelse t.timeout orelse method.timeout;
    const retry = options.retry orelse t.retry orelse method.retry;
    const deadline: Io.Clock.Timestamp = .fromNow(io, .{ .raw = timeout, .clock = .awake });
    if (options.diagnostics) |d| d.reset();

    const bound = switch (try bind(arena, method, t.endpoint, request)) {
        .bound => |bound| bound,
        .invalid => |message| {
            if (options.diagnostics) |d| d.record(.{ .code = .invalid_argument, .message = message });
            return error.InvalidRequest;
        },
    };

    var attempt: u32 = 1;
    while (true) : (attempt += 1) {
        if (options.diagnostics) |d| d.attempts = attempt;
        const outcome = auth.internal.callWithTimeout(io, .{ .deadline = deadline }, send, .{
            t, arena, method.http_method, bound.url, bound.body,
        }) catch |err| switch (err) {
            error.Timeout => {
                if (options.diagnostics) |d| d.record(.{ .code = .deadline_exceeded, .message = "the call exceeded its time limit" });
                return error.DeadlineExceeded;
            },
            error.ConcurrencyUnavailable, error.Canceled => |e| return e,
        };
        const failure = switch (outcome) {
            .success => |success| {
                if (options.diagnostics) |d| d.clear(success.http_status);
                return success;
            },
            .too_large => |http_status| {
                if (options.diagnostics) |d| d.record(.{ .code = .internal, .http_status = http_status, .message = "the response is larger than 64 MiB" });
                return error.ResponseTooLarge;
            },
            .fatal => |err| return err,
            .failure => |failure| failure,
        };
        if (options.diagnostics) |d| d.record(failure);
        if (attempt >= retry.max_attempts or !retry.allows(failure.code)) return failure.code.toError();
        const wait = retry.backoff(attempt, randomFraction(io));
        if (wait.nanoseconds >= deadline.durationFromNow(io).raw.nanoseconds) return failure.code.toError();
        try io.sleep(wait, .awake);
    }
}

/// Makes one attempt. Results are allocated from "arena".
fn send(t: *Transport, arena: Allocator, http_method: std.http.Method, url: []const u8, body: ?[]u8) Outcome {
    var diagnostics: auth.Diagnostics = .{};
    const headers = t.credentials.getHeaders(arena, &diagnostics) catch |err| switch (err) {
        error.OutOfMemory, error.Canceled, error.ConcurrencyUnavailable => |e| return .{ .fatal = e },
        else => |e| return .{ .failure = .{
            .code = if (e == error.TokenRefreshFailed) .unavailable else .unauthenticated,
            .message = arena.dupe(u8, diagnostics.message()) catch "",
        } },
    };
    const response = auth.internal.http.send(&t.http_client, arena, .{
        .method = http_method,
        .url = url,
        .headers = headers,
        .body = body,
        .max_response_bytes = max_response_bytes,
    }) catch |err| switch (err) {
        error.RequestFailed => return .{ .failure = .{ .code = .unavailable, .message = "the connection failed" } },
        error.OutOfMemory, error.Canceled => |e| return .{ .fatal = e },
    };
    const http_status: u16 = @backingInt(response.status);
    const response_body = response.body orelse return .{ .too_large = http_status };
    if (response.status.class() == .success) return .{ .success = .{ .http_status = http_status, .body = response_body } };
    return .{ .failure = .fromResponse(arena, http_status, response_body) };
}

/// Returns a random number in [0, 1).
fn randomFraction(io: Io) f64 {
    var bytes: [4]u8 = undefined;
    io.random(&bytes);
    return @as(f64, @floatFromInt(std.mem.readInt(u32, &bytes, .little))) / (1 << 32);
}
```

`src/gax/pager.zig`:

```zig
const std = @import("std");
const errors = @import("errors.zig");
const options_ = @import("options.zig");
const Transport = @import("Transport.zig");
const Error = errors.Error;

/// Walks through the pages of a List method. Use either nextPage or nextItem,
/// not both. Memory behind the request is borrowed until deinit.
pub fn Pager(
    comptime Request: type,
    comptime Page: type,
    comptime method: options_.Method,
    /// The repeated field of Page that holds the items.
    comptime items_field: []const u8,
) type {
    return struct {
        transport: *Transport,
        request: Request,
        options: options_.CallOptions,
        /// Owned copy of the token for the next page.
        token: ?[]u8 = null,
        finished: bool = false,
        style: enum { undecided, pages, items } = .undecided,
        page: ?options_.Response(Page) = null,
        index: usize = 0,

        const Self = @This();
        pub const Item = @typeInfo(@FieldType(Page, items_field)).pointer.child;

        pub fn init(transport: *Transport, request: Request, options: options_.CallOptions) Self {
            return .{ .transport = transport, .request = request, .options = options };
        }

        pub fn deinit(pager: *Self) void {
            if (pager.page) |*page| page.deinit();
            if (pager.token) |token| pager.transport.gpa.free(token);
            pager.* = undefined;
        }

        /// Returns the next page, which the caller must deinit, or null at the end.
        pub fn nextPage(pager: *Self) Error!?options_.Response(Page) {
            std.debug.assert(pager.style != .items);
            pager.style = .pages;
            return pager.fetch();
        }

        /// Returns the next item, or null at the end. The item is valid until
        /// the next call or deinit.
        pub fn nextItem(pager: *Self) Error!?*const Item {
            std.debug.assert(pager.style != .pages);
            pager.style = .items;
            while (true) {
                if (pager.page) |*page| {
                    const items = @field(page.value, items_field);
                    if (pager.index < items.len) {
                        defer pager.index += 1;
                        return &items[pager.index];
                    }
                }
                const next = try pager.fetch() orelse return null;
                if (pager.page) |*page| page.deinit();
                pager.page = next;
                pager.index = 0;
            }
        }

        fn fetch(pager: *Self) Error!?options_.Response(Page) {
            if (pager.finished) return null;
            var page = try pager.transport.call(Page, method, pager.request, pager.options);
            errdefer page.deinit();
            const gpa = pager.transport.gpa;
            const token: ?[]u8 = if (page.value.next_page_token.len > 0) try gpa.dupe(u8, page.value.next_page_token) else null;
            if (pager.token) |old| gpa.free(old);
            pager.token = token;
            pager.request.page_token = token orelse "";
            pager.finished = token == null;
            return page;
        }
    };
}
```

- [ ] **Step 4: Run the tests to verify they pass**

Run:

```bash
zig build test --summary all
```

Expected: PASS, and the output contains `run test transport 16 pass`.

- [ ] **Step 5: Commit**

```bash
git add build.zig src/gax tests
git commit -m "Add HTTP transport with deadlines, retries and paging"
```

### Task 8: Golden protos and the descriptor reader

**Implements:** R1 (the `-Dregenerate` gate), R13 and R14 (reading the service config), R21 (offline golden inputs)

**Files:**
- Create: `tests/golden/shared.proto`
- Create: `tests/golden/library.proto`
- Create: `tests/golden/reject_streaming.proto`
- Create: `tests/golden/reject_operation.proto`
- Create: `tests/golden/reject_no_http.proto`
- Create: `tests/golden/reject_map_key.proto`
- Create: `tests/golden/reject_struct.proto`
- Create: `tests/golden/reject_proto2.proto`
- Create: `tests/golden/legacy.proto`
- Create: `tests/golden/reject_proto2_message.proto`
- Modify: `build.zig.zon` — `.dependencies`
- Modify: `build.zig` — `build`; add `reject_cases` and `addProtoc`
- Test: `tests/descriptor_test.zig`
- Test: `tools/generator/wire_test.zig`
- Test: `tools/generator/service_config_test.zig`
- Create: `tools/generator/root.zig`
- Create: `tools/generator/wire.zig`
- Create: `tools/generator/descriptor.zig`
- Create: `tools/generator/service_config.zig`
- Create (by running the build step): `tests/golden/library.binpb` and `tests/golden/reject_{streaming,operation,no_http,map_key,struct,proto2,proto2_message}.binpb`

**Interfaces:**
- Consumes: `build.zig` from Task 7
- Produces:
  - Module `generator` (root `tools/generator/root.zig`), exposing `descriptor`.
  - `descriptor.decode(arena, bytes) DecodeError![]const File`, plus `File`, `Message`, `Oneof`, `Field` (with `Type`), `Enum`, `Service`, `Method` and `Binding`.
  - `service_config.ServiceConfig.parse(arena, text)` and `lookup(service, method) !Settings{timeout_ms: i64, retry: ?Retry}`.
  - Committed `tests/golden/*.binpb` files; in `build.zig`, `reject_cases`, `regenerate`, `googleapis`, `addProtoc(b, include_dirs, protos, output) LazyPath`, `generator_library` and the `golden-descriptors` step.

**Before you start:** This task needs network access and `protoc` 36.0 on `PATH` (check with `protoc --version`). The download is about 170 MB unpacked. Do not run a bare `zig fetch <url>` for googleapis: the archive it caches unpacks to a different hash, and later builds then fail with "hash mismatch". If that happens, delete `p/N-V-__8AAIunKg*.tar.gz` from the global cache directory that `zig env` prints.

- [ ] **Step 1: Write the golden protos**

`tests/golden/shared.proto`:

```protobuf
syntax = "proto3";

package golden.shared;

// How important something is.
enum Priority {
  // Not set.
  PRIORITY_UNSPECIFIED = 0;
  HIGH = 1;
  // The old name of HIGH.
  URGENT = 1;

  option allow_alias = true;
}

// Never used by the service, so it must not be generated.
message Unused {
  string name = 1;
}
```

`tests/golden/library.proto`:

```protobuf
syntax = "proto3";

package golden.library.v1;

import "google/api/annotations.proto";
import "google/api/client.proto";
import "google/protobuf/empty.proto";
import "google/protobuf/field_mask.proto";
import "google/protobuf/timestamp.proto";
import "shared.proto";

// Manages books.
//
// A second paragraph.
service Library {
  option (google.api.default_host) = "library.example.com";

  // Lists books.
  rpc ListBooks(ListBooksRequest) returns (ListBooksResponse) {
    option (google.api.http) = {
      get: "/v1/{parent=shelves/*}/books"
      additional_bindings { get: "/v1/{parent=rooms/*/shelves/*}/books" }
    };
  }

  // Updates a book.
  rpc UpdateBook(UpdateBookRequest) returns (Book) {
    option (google.api.http) = {
      patch: "/v1/{book.name=shelves/*/books/*}"
      body: "book"
    };
  }

  rpc DeleteBook(DeleteBookRequest) returns (google.protobuf.Empty) {
    option (google.api.http) = {
      delete: "/v1/{name=shelves/*/books/*}"
    };
  }
}

// A book.
message Book {
  // Where the book is in its life.
  enum State {
    STATE_UNSPECIFIED = 0;
    // On the shelf.
    AVAILABLE = 1;
  }

  // A chapter.
  message Chapter {
    string title = 1;
    // Chapters inside this one.
    repeated Chapter children = 2;
  }

  // The resource name.
  string name = 1;
  State state = 2;
  golden.shared.Priority priority = 3;
  bytes cover = 4;
  optional int64 pages = 5;
  // Named after a Zig keyword.
  string error = 6;
  string isbn = 7 [json_name = "ISBN"];
  map<string, string> labels = 8;
  map<string, bytes> scans = 9;
  repeated Chapter chapters = 10;
  Book sequel = 11;
  google.protobuf.Timestamp publish_time = 12;
  double rating = 13;

  // How the book can be obtained.
  oneof access {
    // A link.
    string url = 14;
    bytes file = 15;
    Book bundle = 16;
  }
}

message ListBooksRequest {
  string parent = 1;
  int32 page_size = 2;
  string page_token = 3;
}

message ListBooksResponse {
  repeated Book books = 1;
  string next_page_token = 2;
}

message UpdateBookRequest {
  Book book = 1;
  google.protobuf.FieldMask update_mask = 2;
}

message DeleteBookRequest {
  string name = 1;
}

// Never used by the service, so it must not be generated.
message Orphan {
  string name = 1;
}
```

`tests/golden/reject_streaming.proto`:

```protobuf
syntax = "proto3";

package golden.reject.v1;

import "google/api/annotations.proto";

service Service {
  rpc Watch(Request) returns (stream Reply) {
    option (google.api.http) = {
      get: "/v1/{name=things/*}"
    };
  }
}

message Request {
  string name = 1;
}

message Reply {}
```

`tests/golden/reject_operation.proto`:

```protobuf
syntax = "proto3";

package golden.reject.v1;

import "google/api/annotations.proto";
import "google/longrunning/operations.proto";

service Service {
  rpc Start(Request) returns (google.longrunning.Operation) {
    option (google.api.http) = {
      get: "/v1/{name=things/*}"
    };
  }
}

message Request {
  string name = 1;
}

message Reply {}
```

`tests/golden/reject_no_http.proto`:

```protobuf
syntax = "proto3";

package golden.reject.v1;

service Service {
  rpc Get(Request) returns (Reply);
}

message Request {
  string name = 1;
}

message Reply {}
```

`tests/golden/reject_map_key.proto`:

```protobuf
syntax = "proto3";

package golden.reject.v1;

import "google/api/annotations.proto";

service Service {
  rpc Get(Request) returns (Reply) {
    option (google.api.http) = {
      get: "/v1/{name=things/*}"
    };
  }
}

message Request {
  string name = 1;
  map<int32, string> by_id = 2;
}

message Reply {}
```

`tests/golden/reject_struct.proto`:

```protobuf
syntax = "proto3";

package golden.reject.v1;

import "google/api/annotations.proto";
import "google/protobuf/struct.proto";

service Service {
  rpc Get(Request) returns (Reply) {
    option (google.api.http) = {
      get: "/v1/{name=things/*}"
    };
  }
}

message Request {
  string name = 1;
  google.protobuf.Struct extra = 2;
}

message Reply {}
```

`tests/golden/reject_proto2.proto`:

```protobuf
syntax = "proto2";

package golden.reject.v1;

import "google/api/annotations.proto";

service Service {
  rpc Get(Request) returns (Reply) {
    option (google.api.http) = {
      get: "/v1/{name=things/*}"
    };
  }
}

message Request {
  optional string name = 1;
}

message Reply {}
```

`tests/golden/legacy.proto`:

```protobuf
syntax = "proto2";

package golden.legacy.v1;

message Legacy {
  optional string name = 1;
}
```

`tests/golden/reject_proto2_message.proto`:

```protobuf
syntax = "proto3";

package golden.reject.v1;

import "google/api/annotations.proto";
import "legacy.proto";

service Service {
  rpc Get(Request) returns (Reply) {
    option (google.api.http) = {
      get: "/v1/{name=things/*}"
    };
  }
}

message Request {
  string name = 1;
}

message Reply {
  golden.legacy.v1.Legacy legacy = 1;
}
```

- [ ] **Step 2: Add the dependency and the golden-descriptors step**

In `build.zig.zon`, replace:

```zig
    .dependencies = .{},
```

with:

```zig
    .dependencies = .{
        // Fetched only when -Dregenerate is set; see build.zig.
        .googleapis = .{
            .url = "https://github.com/googleapis/googleapis/archive/b958589b4265234f5052c120077ca729f9e372e7.tar.gz",
            .hash = "N-V-__8AAIunKgUdBiGCQlGRxWjvMm1Z_0Suxem2yjoyxOIN",
            .lazy = true,
        },
    },
```

In `build.zig`, replace:

```zig
const std = @import("std");
```

with:

```zig
const std = @import("std");

/// Protos in tests/golden/ that the generator must refuse, and part of the message.
const RejectCase = struct { name: []const u8, message: []const u8 };

const reject_cases = [_]RejectCase{
    .{ .name = "reject_streaming", .message = "golden.reject.v1.Service.Watch: streaming methods are not supported" },
    .{ .name = "reject_operation", .message = "golden.reject.v1.Service.Start: long-running operations are not supported" },
    .{ .name = "reject_no_http", .message = "golden.reject.v1.Service.Get: the method has no google.api.http rule" },
    .{ .name = "reject_map_key", .message = "golden.reject.v1.Request.by_id: only maps with string keys are supported" },
    .{ .name = "reject_struct", .message = "golden.reject.v1.Request.extra: google.protobuf.Struct is not supported" },
    .{ .name = "reject_proto2", .message = "reject_proto2.proto: only proto3 files are supported" },
    .{ .name = "reject_proto2_message", .message = "legacy.proto: only proto3 files are supported" },
};
```

In `build.zig`, replace:

```zig
    const optimize = b.standardOptimizeOption(.{});
```

with:

```zig
    const optimize = b.standardOptimizeOption(.{});
    const regenerate = b.option(bool, "regenerate", "Fetch googleapis (about 170 MB) and allow the generate steps") orelse false;
```

In `build.zig`, replace:

```zig
            .imports = &test_imports,
        }));
    }
}
```

with:

```zig
            .imports = &test_imports,
        }));
    }

    const golden_step = b.step("golden-descriptors", "Rebuild tests/golden/*.binpb (needs -Dregenerate)");
    if (!regenerate) {
        golden_step.dependOn(&b.addFail("run: zig build golden-descriptors -Dregenerate (downloads about 170 MB)").step);
        return;
    }
    // Zig resolves this while configuring, whichever step was requested, so it
    // must stay behind the option.
    const googleapis = (try b.dependencyLazy("googleapis", .{})).path(".");

    const update_golden = b.addUpdateSourceFiles();
    const includes = [_]std.Build.LazyPath{ b.path("tests/golden"), googleapis };
    const library = addProtoc(b, &includes, &.{ "shared.proto", "library.proto" }, "library.binpb");
    update_golden.addCopyFileToSource(library, "tests/golden/library.binpb");
    for (reject_cases) |case| {
        const name = b.fmt("{s}.binpb", .{case.name});
        const set = addProtoc(b, &includes, &.{b.fmt("{s}.proto", .{case.name})}, name);
        update_golden.addCopyFileToSource(set, b.fmt("tests/golden/{s}", .{name}));
    }
    golden_step.dependOn(&update_golden.step);
}
```

In `build.zig`, replace:

```zig
    step.dependOn(&b.addRunArtifact(compile).step);
}
```

with:

```zig
    step.dependOn(&b.addRunArtifact(compile).step);
}

/// Compiles protos to a descriptor set with comments and imports included.
fn addProtoc(
    b: *std.Build,
    include_dirs: []const std.Build.LazyPath,
    protos: []const []const u8,
    output: []const u8,
) std.Build.LazyPath {
    const run = b.addSystemCommand(&.{ "protoc", "--include_imports", "--include_source_info" });
    for (include_dirs) |dir| run.addPrefixedDirectoryArg("-I", dir);
    const result = run.addPrefixedOutputFileArg("--descriptor_set_out=", output);
    run.addArgs(protos);
    return result;
}
```

- [ ] **Step 3: Check that the step refuses to run without the option**

Run:

```bash
zig build golden-descriptors
```

Expected: FAIL, and the output contains `run: zig build golden-descriptors -Dregenerate`.

- [ ] **Step 4: Compile the descriptor sets**

Run:

```bash
zig build golden-descriptors -Dregenerate && ls tests/golden/*.binpb
```

Expected: PASS, and the output contains `tests/golden/reject_struct.binpb`.

- [ ] **Step 5: Write the failing tests**

`tests/descriptor_test.zig`:

```zig
const std = @import("std");
const descriptor = @import("generator").descriptor;
const testing = std.testing;

fn findFile(files: []const descriptor.File, name: []const u8) !descriptor.File {
    for (files) |file| if (std.mem.eql(u8, file.name, name)) return file;
    return error.FileNotFound;
}

test "decodes messages, fields, comments and options" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const files = try descriptor.decode(arena.allocator(), @embedFile("golden/library.binpb"));
    const file = try findFile(files, "library.proto");
    try testing.expectEqualStrings("golden.library.v1", file.package);
    try testing.expectEqualStrings("proto3", file.syntax);

    const book = file.messages[0];
    try testing.expectEqualStrings("Book", book.name);
    try testing.expectEqualStrings(" A book.\n", book.comment);
    try testing.expectEqualStrings("access", book.oneofs[0].name);
    try testing.expectEqualStrings(" How the book can be obtained.\n", book.oneofs[0].comment);
    try testing.expectEqualStrings(" On the shelf.\n", book.enums[0].values[1].comment);
    try testing.expectEqualStrings(" A chapter.\n", book.messages[0].comment);

    for (book.fields) |field| {
        if (std.mem.eql(u8, field.name, "pages")) {
            try testing.expect(field.optional);
            try testing.expectEqual(null, field.oneof_index);
            try testing.expectEqual(.int64, field.type);
        } else if (std.mem.eql(u8, field.name, "isbn")) {
            try testing.expectEqualStrings("ISBN", field.json_name);
        } else if (std.mem.eql(u8, field.name, "bundle")) {
            try testing.expectEqual(0, field.oneof_index);
            try testing.expectEqualStrings(".golden.library.v1.Book", field.type_name);
        } else if (std.mem.eql(u8, field.name, "chapters")) {
            try testing.expect(field.repeated);
        }
    }
    var map_entries: usize = 0;
    for (book.messages) |nested| map_entries += @intFromBool(nested.is_map_entry);
    try testing.expectEqual(2, map_entries);
}

test "decodes services, hosts and HTTP rules" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const files = try descriptor.decode(arena.allocator(), @embedFile("golden/library.binpb"));
    const service = (try findFile(files, "library.proto")).services[0];
    try testing.expectEqualStrings("library.example.com", service.default_host);
    try testing.expectEqualStrings(" Manages books.\n\n A second paragraph.\n", service.comment);
    const list = service.methods[0];
    try testing.expectEqualStrings(".golden.library.v1.ListBooksRequest", list.input);
    try testing.expectEqual(2, list.bindings.len);
    try testing.expectEqualStrings("GET", list.bindings[1].verb);
    try testing.expectEqualStrings("/v1/{parent=rooms/*/shelves/*}/books", list.bindings[1].path);
    const update = service.methods[1];
    try testing.expectEqualStrings("PATCH", update.bindings[0].verb);
    try testing.expectEqualStrings("book", update.bindings[0].body);
    try testing.expect(!update.streaming);
}

test "detects streaming methods and proto2 files" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const streaming = try descriptor.decode(arena.allocator(), @embedFile("golden/reject_streaming.binpb"));
    try testing.expect((try findFile(streaming, "reject_streaming.proto")).services[0].methods[0].streaming);
    const proto2 = try descriptor.decode(arena.allocator(), @embedFile("golden/reject_proto2.binpb"));
    try testing.expectEqualStrings("proto2", (try findFile(proto2, "reject_proto2.proto")).syntax);
}
```

`tools/generator/wire_test.zig`:

```zig
const std = @import("std");
const Reader = @import("wire.zig").Reader;

test "reads every wire type" {
    var r: Reader = .init("\x08\x96\x01" ++ "\x12\x02hi" ++ "\x1d\x01\x00\x00\x00" ++ "\x21\x02\x00\x00\x00\x00\x00\x00\x00");
    try std.testing.expectEqual(150, (try r.next()).?.value.varint);
    try std.testing.expectEqualStrings("hi", (try r.next()).?.value.bytes);
    try std.testing.expectEqual(1, (try r.next()).?.value.fixed32);
    const last = (try r.next()).?;
    try std.testing.expectEqual(4, last.number);
    try std.testing.expectEqual(2, last.value.fixed64);
    try std.testing.expectEqual(null, try r.next());
}

test "reads negative int32 values" {
    var r: Reader = .init("\x08\xff\xff\xff\xff\xff\xff\xff\xff\xff\x01");
    try std.testing.expectEqual(-1, try (try r.next()).?.int());
}

test "rejects truncated and malformed input" {
    for ([_][]const u8{ "\x08", "\x08\x80", "\x12\x05hi", "\x0b", "\x08\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\x01" }) |bytes| {
        var r: Reader = .init(bytes);
        try std.testing.expectError(error.InvalidProtobuf, r.next());
    }
}
```

`tools/generator/service_config_test.zig`:

```zig
const std = @import("std");
const service_config = @import("service_config.zig");
const ServiceConfig = service_config.ServiceConfig;
const Settings = service_config.Settings;

test "the most specific entry wins" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const config: ServiceConfig = try .parse(arena.allocator(),
        \\{"methodConfig":[
        \\  {"name":[{"service":"s","method":"M"}],"timeout":"0.5s","retryPolicy":{"maxAttempts":5,
        \\   "initialBackoff":"2s","maxBackoff":"60s","backoffMultiplier":2.0,"retryableStatusCodes":["UNAVAILABLE"]}},
        \\  {"name":[{"service":"s"}],"timeout":"30s"},
        \\  {"name":[{}],"timeout":"10s"}
        \\]}
    );
    const method = try config.lookup("s", "M");
    try std.testing.expectEqual(500, method.timeout_ms);
    try std.testing.expectEqual(2000, method.retry.?.initial_backoff_ms);
    try std.testing.expectEqualStrings("UNAVAILABLE", method.retry.?.codes[0]);
    try std.testing.expectEqual(30_000, (try config.lookup("s", "Other")).timeout_ms);
    try std.testing.expectEqual(null, (try config.lookup("s", "Other")).retry);
    try std.testing.expectEqual(10_000, (try config.lookup("t", "M")).timeout_ms);
}

test "a method without an entry gets 60 seconds and no retries" {
    const config: ServiceConfig = .{ .json = .{} };
    try std.testing.expectEqual(Settings{}, try config.lookup("s", "M"));
}

test "malformed durations are rejected" {
    for ([_][]const u8{ "", "60", "xs", "-1s", "nans" }) |text| {
        try std.testing.expectError(error.InvalidServiceConfig, service_config.parseMilliseconds(text));
    }
}
```

`tools/generator/root.zig`:

```zig
//! The generator's parts, for tests. The program itself is main.zig.

pub const descriptor = @import("descriptor.zig");

test {
    _ = @import("wire_test.zig");
    _ = @import("service_config_test.zig");
}
```

In `build.zig`, replace:

```zig
            .imports = &test_imports,
        }));
    }
```

with:

```zig
            .imports = &test_imports,
        }));
    }

    const generator_library = b.createModule(.{
        .root_source_file = b.path("tools/generator/root.zig"),
        .target = b.graph.host,
    });
    addTest(b, test_step, "generator", generator_library);
    for ([_][]const u8{"descriptor"}) |name| {
        addTest(b, test_step, name, b.createModule(.{
            .root_source_file = b.path(b.fmt("tests/{s}_test.zig", .{name})),
            .target = b.graph.host,
            .imports = &.{.{ .name = "generator", .module = generator_library }},
        }));
    }
```

- [ ] **Step 6: Run the tests to verify they fail**

Run:

```bash
zig build test
```

Expected: FAIL, and the output contains `descriptor.zig`.

- [ ] **Step 7: Implement the readers**

`tools/generator/wire.zig`:

```zig
//! Reads the protobuf binary format, one field at a time.

const std = @import("std");

pub const Error = error{InvalidProtobuf};

pub const Field = struct {
    number: u32,
    value: Value,

    pub const Value = union(enum) {
        varint: u64,
        fixed64: u64,
        bytes: []const u8,
        fixed32: u32,
    };

    /// A varint as a bool, or false for other wire types.
    pub fn boolean(f: Field) bool {
        return f.value == .varint and f.value.varint != 0;
    }

    pub fn int(f: Field) Error!i32 {
        if (f.value != .varint) return error.InvalidProtobuf;
        return @truncate(@as(i64, @bitCast(f.value.varint)));
    }

    pub fn string(f: Field) Error![]const u8 {
        return if (f.value == .bytes) f.value.bytes else error.InvalidProtobuf;
    }
};

pub const Reader = struct {
    rest: []const u8,

    pub fn init(bytes: []const u8) Reader {
        return .{ .rest = bytes };
    }

    /// Returns the next field, or null at the end.
    pub fn next(r: *Reader) Error!?Field {
        if (r.rest.len == 0) return null;
        const tag = try r.varint();
        const number = std.math.cast(u29, tag >> 3) orelse return error.InvalidProtobuf;
        const value: Field.Value = switch (@as(u3, @truncate(tag))) {
            0 => .{ .varint = try r.varint() },
            1 => .{ .fixed64 = std.mem.readInt(u64, (try r.take(8))[0..8], .little) },
            2 => .{ .bytes = try r.take(std.math.cast(usize, try r.varint()) orelse return error.InvalidProtobuf) },
            5 => .{ .fixed32 = std.mem.readInt(u32, (try r.take(4))[0..4], .little) },
            else => return error.InvalidProtobuf,
        };
        return .{ .number = number, .value = value };
    }

    pub fn varint(r: *Reader) Error!u64 {
        var result: u64 = 0;
        var shift: u7 = 0;
        while (shift < 64) : (shift += 7) {
            const byte = (try r.take(1))[0];
            result |= @as(u64, byte & 0x7f) << @intCast(shift);
            if (byte & 0x80 == 0) return result;
        }
        return error.InvalidProtobuf;
    }

    fn take(r: *Reader, len: usize) Error![]const u8 {
        if (len > r.rest.len) return error.InvalidProtobuf;
        defer r.rest = r.rest[len..];
        return r.rest[0..len];
    }
};
```

`tools/generator/descriptor.zig`:

```zig
//! The parts of google/protobuf/descriptor.proto and google/api/http.proto that
//! the generator uses, decoded from a binary FileDescriptorSet.

const std = @import("std");
const wire = @import("wire.zig");
const Allocator = std.mem.Allocator;

pub const DecodeError = wire.Error || Allocator.Error;

pub const File = struct {
    name: []const u8 = "",
    package: []const u8 = "",
    syntax: []const u8 = "proto2",
    messages: []const Message = &.{},
    enums: []const Enum = &.{},
    services: []const Service = &.{},
};

pub const Message = struct {
    name: []const u8 = "",
    comment: []const u8 = "",
    fields: []const Field = &.{},
    messages: []const Message = &.{},
    enums: []const Enum = &.{},
    oneofs: []const Oneof = &.{},
    is_map_entry: bool = false,
};

pub const Oneof = struct { name: []const u8 = "", comment: []const u8 = "" };

pub const Field = struct {
    name: []const u8 = "",
    comment: []const u8 = "",
    number: i32 = 0,
    repeated: bool = false,
    type: Type = .unknown,
    /// Fully qualified, such as ".google.rpc.Status"; empty for scalars.
    type_name: []const u8 = "",
    /// Null for fields marked "optional", whose oneof is synthetic.
    oneof_index: ?usize = null,
    optional: bool = false,
    json_name: []const u8 = "",

    pub const Type = enum(i32) {
        unknown = 0,
        double = 1,
        float = 2,
        int64 = 3,
        uint64 = 4,
        int32 = 5,
        fixed64 = 6,
        fixed32 = 7,
        bool = 8,
        string = 9,
        group = 10,
        message = 11,
        bytes = 12,
        uint32 = 13,
        @"enum" = 14,
        sfixed32 = 15,
        sfixed64 = 16,
        sint32 = 17,
        sint64 = 18,
        _,
    };
};

pub const Enum = struct {
    name: []const u8 = "",
    comment: []const u8 = "",
    values: []const Value = &.{},

    pub const Value = struct { name: []const u8 = "", comment: []const u8 = "", number: i32 = 0 };
};

pub const Service = struct {
    name: []const u8 = "",
    comment: []const u8 = "",
    /// From google.api.default_host.
    default_host: []const u8 = "",
    methods: []const Method = &.{},
};

pub const Method = struct {
    name: []const u8 = "",
    comment: []const u8 = "",
    input: []const u8 = "",
    output: []const u8 = "",
    streaming: bool = false,
    /// The google.api.http rule followed by its additional bindings.
    bindings: []const Binding = &.{},
};

pub const Binding = struct {
    /// "GET", "PUT", "POST", "DELETE" or "PATCH"; empty for custom verbs.
    verb: []const u8 = "",
    path: []const u8 = "",
    body: []const u8 = "",
};

/// Decodes a FileDescriptorSet. The result refers to "bytes".
pub fn decode(arena: Allocator, bytes: []const u8) DecodeError![]const File {
    var files: std.ArrayList(File) = .empty;
    var r: wire.Reader = .init(bytes);
    while (try r.next()) |f| if (f.number == 1) try files.append(arena, try decodeFile(arena, try f.string()));
    return files.items;
}

/// Comments by source path, such as "4.0.2.1" for the second field of the first message.
const Comments = std.StringHashMapUnmanaged([]const u8);

const Context = struct {
    arena: Allocator,
    comments: *const Comments,

    fn comment(c: Context, path: []const u8) []const u8 {
        return c.comments.get(path) orelse "";
    }

    fn child(c: Context, path: []const u8, number: u32, index: usize) Allocator.Error![]const u8 {
        const separator = if (path.len == 0) "" else ".";
        return std.fmt.allocPrint(c.arena, "{s}{s}{d}.{d}", .{ path, separator, number, index });
    }
};

fn decodeFile(arena: Allocator, bytes: []const u8) DecodeError!File {
    // Comments come last in the file but are needed first.
    var comments: Comments = .empty;
    var scan: wire.Reader = .init(bytes);
    while (try scan.next()) |f| if (f.number == 9) try decodeComments(arena, &comments, try f.string());
    const c: Context = .{ .arena = arena, .comments = &comments };

    var file: File = .{};
    var messages: std.ArrayList(Message) = .empty;
    var enums: std.ArrayList(Enum) = .empty;
    var services: std.ArrayList(Service) = .empty;
    var r: wire.Reader = .init(bytes);
    while (try r.next()) |f| switch (f.number) {
        1 => file.name = try f.string(),
        2 => file.package = try f.string(),
        4 => try messages.append(arena, try decodeMessage(c, try f.string(), try c.child("", 4, messages.items.len))),
        5 => try enums.append(arena, try decodeEnum(c, try f.string(), try c.child("", 5, enums.items.len))),
        6 => try services.append(arena, try decodeService(c, try f.string(), try c.child("", 6, services.items.len))),
        12 => file.syntax = try f.string(),
        else => {},
    };
    file.messages = messages.items;
    file.enums = enums.items;
    file.services = services.items;
    return file;
}

fn decodeComments(arena: Allocator, comments: *Comments, bytes: []const u8) DecodeError!void {
    var r: wire.Reader = .init(bytes);
    while (try r.next()) |f| {
        if (f.number != 1) continue;
        var path: std.ArrayList(u8) = .empty;
        var leading: []const u8 = "";
        var trailing: []const u8 = "";
        var location: wire.Reader = .init(try f.string());
        while (try location.next()) |part| switch (part.number) {
            1 => {
                var packed_path: wire.Reader = .init(try part.string());
                while (packed_path.rest.len > 0) {
                    if (path.items.len > 0) try path.append(arena, '.');
                    try path.print(arena, "{d}", .{try packed_path.varint()});
                }
            },
            3 => leading = try part.string(),
            4 => trailing = try part.string(),
            else => {},
        };
        const text = if (leading.len > 0) leading else trailing;
        if (text.len > 0) try comments.put(arena, path.items, text);
    }
}

fn decodeMessage(c: Context, bytes: []const u8, path: []const u8) DecodeError!Message {
    var message: Message = .{ .comment = c.comment(path) };
    var fields: std.ArrayList(Field) = .empty;
    var messages: std.ArrayList(Message) = .empty;
    var enums: std.ArrayList(Enum) = .empty;
    var oneofs: std.ArrayList(Oneof) = .empty;
    var r: wire.Reader = .init(bytes);
    while (try r.next()) |f| switch (f.number) {
        1 => message.name = try f.string(),
        2 => try fields.append(c.arena, try decodeField(c, try f.string(), try c.child(path, 2, fields.items.len))),
        3 => try messages.append(c.arena, try decodeMessage(c, try f.string(), try c.child(path, 3, messages.items.len))),
        4 => try enums.append(c.arena, try decodeEnum(c, try f.string(), try c.child(path, 4, enums.items.len))),
        7 => {
            var options: wire.Reader = .init(try f.string());
            while (try options.next()) |option| if (option.number == 7) {
                message.is_map_entry = option.boolean();
            };
        },
        8 => {
            var oneof: Oneof = .{ .comment = c.comment(try c.child(path, 8, oneofs.items.len)) };
            var parts: wire.Reader = .init(try f.string());
            while (try parts.next()) |part| if (part.number == 1) {
                oneof.name = try part.string();
            };
            try oneofs.append(c.arena, oneof);
        },
        else => {},
    };
    message.fields = fields.items;
    message.messages = messages.items;
    message.enums = enums.items;
    message.oneofs = oneofs.items;
    return message;
}

fn decodeField(c: Context, bytes: []const u8, path: []const u8) DecodeError!Field {
    var field: Field = .{ .comment = c.comment(path) };
    var r: wire.Reader = .init(bytes);
    while (try r.next()) |f| switch (f.number) {
        1 => field.name = try f.string(),
        3 => field.number = try f.int(),
        4 => field.repeated = try f.int() == 3,
        5 => field.type = @fromBackingInt(try f.int()),
        6 => field.type_name = try f.string(),
        9 => field.oneof_index = std.math.cast(usize, try f.int()) orelse return error.InvalidProtobuf,
        10 => field.json_name = try f.string(),
        17 => field.optional = f.boolean(),
        else => {},
    };
    if (field.optional) field.oneof_index = null;
    return field;
}

fn decodeEnum(c: Context, bytes: []const u8, path: []const u8) DecodeError!Enum {
    var result: Enum = .{ .comment = c.comment(path) };
    var values: std.ArrayList(Enum.Value) = .empty;
    var r: wire.Reader = .init(bytes);
    while (try r.next()) |f| switch (f.number) {
        1 => result.name = try f.string(),
        2 => {
            var value: Enum.Value = .{ .comment = c.comment(try c.child(path, 2, values.items.len)) };
            var parts: wire.Reader = .init(try f.string());
            while (try parts.next()) |part| switch (part.number) {
                1 => value.name = try part.string(),
                2 => value.number = try part.int(),
                else => {},
            };
            try values.append(c.arena, value);
        },
        else => {},
    };
    result.values = values.items;
    return result;
}

fn decodeService(c: Context, bytes: []const u8, path: []const u8) DecodeError!Service {
    var service: Service = .{ .comment = c.comment(path) };
    var methods: std.ArrayList(Method) = .empty;
    var r: wire.Reader = .init(bytes);
    while (try r.next()) |f| switch (f.number) {
        1 => service.name = try f.string(),
        2 => try methods.append(c.arena, try decodeMethod(c, try f.string(), try c.child(path, 2, methods.items.len))),
        3 => {
            var options: wire.Reader = .init(try f.string());
            // google.api.default_host
            while (try options.next()) |option| if (option.number == 1049) {
                service.default_host = try option.string();
            };
        },
        else => {},
    };
    service.methods = methods.items;
    return service;
}

fn decodeMethod(c: Context, bytes: []const u8, path: []const u8) DecodeError!Method {
    var method: Method = .{ .comment = c.comment(path) };
    var bindings: std.ArrayList(Binding) = .empty;
    var r: wire.Reader = .init(bytes);
    while (try r.next()) |f| switch (f.number) {
        1 => method.name = try f.string(),
        2 => method.input = try f.string(),
        3 => method.output = try f.string(),
        4 => {
            var options: wire.Reader = .init(try f.string());
            // google.api.http
            while (try options.next()) |option| if (option.number == 72295728) {
                try decodeHttpRule(c.arena, try option.string(), &bindings);
            };
        },
        5, 6 => method.streaming = method.streaming or f.boolean(),
        else => {},
    };
    method.bindings = bindings.items;
    return method;
}

fn decodeHttpRule(arena: Allocator, bytes: []const u8, bindings: *std.ArrayList(Binding)) DecodeError!void {
    const index = bindings.items.len;
    try bindings.append(arena, .{});
    var r: wire.Reader = .init(bytes);
    while (try r.next()) |f| {
        const verb: []const u8 = switch (f.number) {
            2 => "GET",
            3 => "PUT",
            4 => "POST",
            5 => "DELETE",
            6 => "PATCH",
            7 => {
                bindings.items[index].body = try f.string();
                continue;
            },
            11 => {
                try decodeHttpRule(arena, try f.string(), bindings);
                continue;
            },
            else => continue,
        };
        bindings.items[index].verb = verb;
        bindings.items[index].path = try f.string();
    }
}
```

`tools/generator/service_config.zig`:

```zig
//! Reads the gRPC service config JSON files published with googleapis.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Retry = struct {
    max_attempts: u32,
    initial_backoff_ms: i64,
    max_backoff_ms: i64,
    multiplier: f64,
    /// Canonical names, such as "UNAVAILABLE".
    codes: []const []const u8,
};

pub const Settings = struct {
    timeout_ms: i64 = 60_000,
    retry: ?Retry = null,
};

const Json = struct {
    methodConfig: []const struct {
        name: []const struct { service: []const u8 = "", method: []const u8 = "" } = &.{},
        timeout: ?[]const u8 = null,
        retryPolicy: ?struct {
            maxAttempts: u32,
            initialBackoff: []const u8,
            maxBackoff: []const u8,
            backoffMultiplier: f64,
            retryableStatusCodes: []const []const u8,
        } = null,
    } = &.{},
};

pub const ServiceConfig = struct {
    json: Json,

    pub fn parse(arena: Allocator, text: []const u8) error{ InvalidServiceConfig, OutOfMemory }!ServiceConfig {
        const json = std.json.parseFromSliceLeaky(Json, arena, text, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            else => return error.InvalidServiceConfig,
        };
        return .{ .json = json };
    }

    /// Returns the settings of a method. An entry for the method beats one for
    /// the whole service, which beats the default entry.
    pub fn lookup(config: ServiceConfig, service: []const u8, method: []const u8) error{InvalidServiceConfig}!Settings {
        var best: u2 = 0;
        var settings: Settings = .{};
        for (config.json.methodConfig) |entry| for (entry.name) |name| {
            const rank: u2 = if (std.mem.eql(u8, name.service, service) and std.mem.eql(u8, name.method, method))
                3
            else if (std.mem.eql(u8, name.service, service) and name.method.len == 0)
                2
            else if (name.service.len == 0)
                1
            else
                0;
            if (rank <= best) continue;
            best = rank;
            settings = .{};
            if (entry.timeout) |timeout| settings.timeout_ms = try parseMilliseconds(timeout);
            if (entry.retryPolicy) |policy| settings.retry = .{
                .max_attempts = policy.maxAttempts,
                .initial_backoff_ms = try parseMilliseconds(policy.initialBackoff),
                .max_backoff_ms = try parseMilliseconds(policy.maxBackoff),
                .multiplier = policy.backoffMultiplier,
                .codes = policy.retryableStatusCodes,
            };
        };
        return settings;
    }
};

/// Parses a duration such as "60s" or "0.1s".
pub fn parseMilliseconds(text: []const u8) error{InvalidServiceConfig}!i64 {
    if (!std.mem.endsWith(u8, text, "s")) return error.InvalidServiceConfig;
    const seconds = std.fmt.parseFloat(f64, text[0 .. text.len - 1]) catch return error.InvalidServiceConfig;
    if (!(seconds >= 0 and seconds < 1e9)) return error.InvalidServiceConfig;
    return @intFromFloat(@round(seconds * 1000));
}
```

- [ ] **Step 8: Run the tests to verify they pass**

Run:

```bash
zig build test --summary all
```

Expected: PASS, and the output contains `run test descriptor 3 pass`.

- [ ] **Step 9: Commit**

```bash
git add build.zig build.zig.zon tools tests
git commit -m "Add descriptor reader and golden protos"
```

### Task 9: Code generator

**Implements:** R2, R3, R4

**Files:**
- Create: `tests/golden/library_config.json`
- Create: `tests/golden/reject_config.json`
- Create: `tests/golden/library.zon`
- Create: `tests/golden/reject.zon`
- Create: `tests/golden/expected/golden/shared.zig`
- Create: `tests/golden/expected/golden/library/v1.zig`
- Test: `tests/golden_test.zig`
- Modify: `tools/generator/root.zig` — public declarations and the `test` block (whole file shown)
- Modify: `build.zig` — `build`: add the `generator` executable and the rejection runs
- Create: `tools/generator/model.zig`
- Create: `tools/generator/writer.zig`
- Create: `tools/generator/generate.zig`
- Create: `tools/generator/main.zig`

**Interfaces:**
- Consumes: `descriptor` and `service_config` from Task 8; `reject_cases` and `generator_library` in `build.zig`
- Produces:
  - `generator.generate(arena, descriptor_set: []const u8, services: []const Service, problem: *[]const u8) error{Rejected, OutOfMemory}![]const File{path, source}` and `generator.Service{name, module, config}`.
  - The program `generator <descriptor set> <services.zon> <service config root> <output directory>`, which exits 1 and prints `error: <element>: <reason>` when it rejects its input. In `build.zig` it is the `generator` executable.
  - Generated services have `init(gax.ClientOptions)`, `deinit()`, one function per RPC, `<method>Pager` functions, and `methods.<snake_case>: gax.Method`.

- [ ] **Step 1: Write the expected output and the failing tests**

`tests/golden/library_config.json`:

```json
{
  "methodConfig": [
    {
      "name": [{"service": "golden.library.v1.Library"}],
      "timeout": "30s"
    },
    {
      "name": [{"service": "golden.library.v1.Library", "method": "ListBooks"}],
      "timeout": "60s",
      "retryPolicy": {
        "maxAttempts": 5,
        "initialBackoff": "0.1s",
        "maxBackoff": "60s",
        "backoffMultiplier": 1.3,
        "retryableStatusCodes": ["UNAVAILABLE", "DEADLINE_EXCEEDED"]
      }
    }
  ]
}
```

`tests/golden/reject_config.json`:

```json
{}
```

`tests/golden/library.zon`:

```zig
.{
    .services = .{
        .{
            .proto_files = .{},
            .service = "golden.library.v1.Library",
            .service_config = "library_config.json",
            .module = "golden_library_v1",
        },
    },
}
```

`tests/golden/reject.zon`:

```zig
.{
    .services = .{
        .{
            .proto_files = .{},
            .service = "golden.reject.v1.Service",
            .service_config = "reject_config.json",
            .module = "golden_reject_v1",
        },
    },
}
```

`tests/golden/expected/golden/shared.zig`:

```zig
// Generated by tools/generator. DO NOT EDIT.
//
// Derived from these googleapis files, licensed under the Apache License 2.0
// (see LICENSE-APACHE):
//   shared.proto

const _root = @This();
const wkt = @import("google_cloud_wkt");

/// How important something is.
pub const Priority = enum(i32) {
    /// Not set.
    priority_unspecified = 0,
    high = 1,
    _,

    /// The old name of HIGH.
    pub const urgent: @This() = .high;
};
```

`tests/golden/expected/golden/library/v1.zig`:

```zig
// Generated by tools/generator. DO NOT EDIT.
//
// Derived from these googleapis files, licensed under the Apache License 2.0
// (see LICENSE-APACHE):
//   library.proto

const _root = @This();
const wkt = @import("google_cloud_wkt");
const gax = @import("google_cloud_gax");
const golden_shared = @import("golden_shared");

/// Manages books.
///
/// A second paragraph.
pub const Library = struct {
    transport: gax.Transport,

    pub const default_endpoint = "https://library.example.com";

    /// The client must not move after its first call.
    pub fn init(options: gax.ClientOptions) gax.InitError!Library {
        return .{ .transport = try .init(options, default_endpoint) };
    }

    pub fn deinit(client: *Library) void {
        client.transport.deinit();
    }

    /// Lists books.
    pub fn listBooks(client: *Library, request: _root.ListBooksRequest, options: gax.CallOptions) gax.Error!gax.Response(_root.ListBooksResponse) {
        return client.transport.call(_root.ListBooksResponse, methods.list_books, request, options);
    }

    pub const ListBooksPager = gax.Pager(_root.ListBooksRequest, _root.ListBooksResponse, methods.list_books, "books");

    /// Like listBooks, but fetches every page as it is needed.
    pub fn listBooksPager(client: *Library, request: _root.ListBooksRequest, options: gax.CallOptions) ListBooksPager {
        return .init(&client.transport, request, options);
    }

    /// Updates a book.
    pub fn updateBook(client: *Library, request: _root.UpdateBookRequest, options: gax.CallOptions) gax.Error!gax.Response(_root.Book) {
        return client.transport.call(_root.Book, methods.update_book, request, options);
    }

    pub fn deleteBook(client: *Library, request: _root.DeleteBookRequest, options: gax.CallOptions) gax.Error!void {
        return client.transport.callEmpty(methods.delete_book, request, options);
    }

    /// The HTTP mapping and default settings of each method.
    pub const methods = struct {
        pub const list_books: gax.Method = .{
            .name = "ListBooks",
            .http_method = .GET,
            .bindings = &.{
                .{ .path = "/v1/{parent=shelves/*}/books" },
                .{ .path = "/v1/{parent=rooms/*/shelves/*}/books" },
            },
            .timeout = .fromMilliseconds(60000),
            .retry = .{
                .max_attempts = 5,
                .initial_backoff = .fromMilliseconds(100),
                .max_backoff = .fromMilliseconds(60000),
                .multiplier = 1.3,
                .retryable = &.{ .unavailable, .deadline_exceeded },
            },
        };
        pub const update_book: gax.Method = .{
            .name = "UpdateBook",
            .http_method = .PATCH,
            .bindings = &.{
                .{ .path = "/v1/{book.name=shelves/*/books/*}", .body = .{ .field = "book" } },
            },
            .timeout = .fromMilliseconds(30000),
        };
        pub const delete_book: gax.Method = .{
            .name = "DeleteBook",
            .http_method = .DELETE,
            .bindings = &.{
                .{ .path = "/v1/{name=shelves/*/books/*}" },
            },
            .timeout = .fromMilliseconds(30000),
        };
    };
};

/// A book.
pub const Book = struct {
    /// The resource name.
    name: []const u8 = "",
    state: _root.Book.State = .state_unspecified,
    priority: golden_shared.Priority = .priority_unspecified,
    cover: []const u8 = "",
    pages: ?i64 = null,
    /// Named after a Zig keyword.
    @"error": []const u8 = "",
    isbn: []const u8 = "",
    labels: wkt.Map([]const u8) = .{},
    scans: wkt.Map([]const u8) = .{},
    chapters: []const _root.Book.Chapter = &.{},
    sequel: ?*const _root.Book = null,
    publish_time: ?wkt.Timestamp = null,
    rating: f64 = 0,
    /// How the book can be obtained.
    access: ?AccessOneof = null,

    pub const AccessOneof = union(enum) {
        /// A link.
        url: []const u8,
        file: []const u8,
        bundle: *const _root.Book,

        pub const proto_meta: wkt.Meta = .{
            .bytes = &.{
                "file",
            },
        };
    };
    /// A chapter.
    pub const Chapter = struct {
        title: []const u8 = "",
        /// Chapters inside this one.
        children: []const _root.Book.Chapter = &.{},
    };

    /// Where the book is in its life.
    pub const State = enum(i32) {
        state_unspecified = 0,
        /// On the shelf.
        available = 1,
        _,
    };

    pub const proto_meta: wkt.Meta = .{
        .bytes = &.{
            "cover",
            "scans",
        },
        .json_names = &.{
            .{ .field = "isbn", .json = "ISBN" },
        },
    };
};

pub const ListBooksRequest = struct {
    parent: []const u8 = "",
    page_size: i32 = 0,
    page_token: []const u8 = "",
};

pub const ListBooksResponse = struct {
    books: []const _root.Book = &.{},
    next_page_token: []const u8 = "",
};

pub const UpdateBookRequest = struct {
    book: ?_root.Book = null,
    update_mask: ?wkt.FieldMask = null,
};

pub const DeleteBookRequest = struct {
    name: []const u8 = "",
};
```

`tests/golden_test.zig`:

```zig
const std = @import("std");
const generator = @import("generator");
const testing = std.testing;

const service: generator.Service = .{
    .name = "golden.library.v1.Library",
    .module = "golden_library_v1",
    .config = @embedFile("golden/library_config.json"),
};

test "the library descriptor set generates the expected files" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var problem: []const u8 = "";
    const files = try generator.generate(arena.allocator(), @embedFile("golden/library.binpb"), &.{service}, &problem);
    try testing.expectEqual(2, files.len);
    for (files) |file| {
        const expected = if (std.mem.eql(u8, file.path, "golden/library/v1.zig"))
            @embedFile("golden/expected/golden/library/v1.zig")
        else if (std.mem.eql(u8, file.path, "golden/shared.zig"))
            @embedFile("golden/expected/golden/shared.zig")
        else
            return error.UnexpectedFile;
        try testing.expectEqualStrings(expected, file.source);
    }
}

fn expectRejected(descriptor_set: []const u8, requested: generator.Service, expected: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var problem: []const u8 = "";
    try testing.expectError(error.Rejected, generator.generate(arena.allocator(), descriptor_set, &.{requested}, &problem));
    try testing.expectEqualStrings(expected, problem);
}

test "bad inputs are explained" {
    const library = @embedFile("golden/library.binpb");
    var requested = service;
    requested.name = "golden.library.v1.Missing";
    try expectRejected(library, requested, "golden.library.v1.Missing: service not found");
    requested = service;
    requested.module = "wrong";
    try expectRejected(library, requested, "golden.library.v1.Library: belongs to module golden_library_v1, not wrong");
    requested = service;
    requested.config = "[";
    try expectRejected(library, requested, "golden.library.v1.Library: the gRPC service config is malformed");
    try expectRejected("\x0a\xff", service, "the descriptor set is malformed");
}
```

`tools/generator/root.zig` (replace the whole file):

```zig
//! The generator's parts, for tests. The program itself is main.zig.

pub const descriptor = @import("descriptor.zig");
pub const generate = @import("generate.zig").generate;
pub const Service = @import("generate.zig").Service;

test {
    _ = @import("wire_test.zig");
    _ = @import("service_config_test.zig");
}
```

In `build.zig`, replace:

```zig
    for ([_][]const u8{"descriptor"}) |name| {
```

with:

```zig
    for ([_][]const u8{ "descriptor", "golden" }) |name| {
```

In `build.zig`, replace:

```zig

    const golden_step = 
```

with:

```zig
    // The generator never imports src/generated/, so it builds while that is missing.
    const generator = b.addExecutable(.{
        .name = "generator",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/generator/main.zig"),
            .target = b.graph.host,
        }),
    });
    for (reject_cases) |case| {
        const run = b.addRunArtifact(generator);
        run.addFileArg(b.path(b.fmt("tests/golden/{s}.binpb", .{case.name})));
        run.addFileArg(b.path("tests/golden/reject.zon"));
        run.addDirectoryArg(b.path("tests/golden"));
        _ = run.addOutputDirectoryArg("unused");
        run.expectExitCode(1);
        run.expectStdErrMatch(case.message);
        test_step.dependOn(&run.step);
    }

    const golden_step = 
```

- [ ] **Step 2: Run the tests to verify they fail**

Run:

```bash
zig build test
```

Expected: FAIL, and the output contains `generate.zig`.

- [ ] **Step 3: Implement the model, the writer and the program**

`tools/generator/model.zig`:

```zig
//! Resolves names, finds the types each service needs, and rejects input the
//! generator cannot handle.

const std = @import("std");
const descriptor = @import("descriptor.zig");
const Allocator = std.mem.Allocator;

pub const Error = error{Rejected} || Allocator.Error;

/// A message or enum together with where it was declared.
pub const Type = struct {
    /// Fully qualified with a leading dot, such as ".google.iam.v1.Policy".
    full_name: []const u8,
    /// Within its package, such as "Replication.UserManaged".
    local_name: []const u8,
    file: *const descriptor.File,
    parent: ?*Type,
    kind: union(enum) { message: *const descriptor.Message, @"enum": *const descriptor.Enum },
    reachable: bool = false,
};

pub const Service = struct {
    /// Without a leading dot.
    full_name: []const u8,
    file: *const descriptor.File,
    descriptor: *const descriptor.Service,
};

pub const Pagination = struct { items_field: []const u8 };

pub const Model = struct {
    arena: Allocator,
    files: []const descriptor.File,
    types: std.StringArrayHashMapUnmanaged(*Type) = .empty,
    /// Explains error.Rejected.
    problem: []const u8 = "",

    pub fn init(arena: Allocator, files: []const descriptor.File) Error!Model {
        var m: Model = .{ .arena = arena, .files = files };
        for (files) |*file| {
            const prefix = if (file.package.len == 0) "" else try std.fmt.allocPrint(arena, ".{s}", .{file.package});
            for (file.messages) |*message| try m.addMessage(file, null, prefix, message);
            for (file.enums) |*e| try m.addType(file, null, prefix, e.name, .{ .@"enum" = e });
        }
        return m;
    }

    fn addMessage(m: *Model, file: *const descriptor.File, parent: ?*Type, prefix: []const u8, message: *const descriptor.Message) Error!void {
        try m.addType(file, parent, prefix, message.name, .{ .message = message });
        const self = m.types.values()[m.types.count() - 1];
        for (message.messages) |*nested| try m.addMessage(file, self, self.full_name, nested);
        for (message.enums) |*e| try m.addType(file, self, self.full_name, e.name, .{ .@"enum" = e });
    }

    fn addType(
        m: *Model,
        file: *const descriptor.File,
        parent: ?*Type,
        prefix: []const u8,
        name: []const u8,
        kind: @FieldType(Type, "kind"),
    ) Error!void {
        const t = try m.arena.create(Type);
        t.* = .{
            .full_name = try std.fmt.allocPrint(m.arena, "{s}.{s}", .{ prefix, name }),
            .local_name = if (parent) |p| try std.fmt.allocPrint(m.arena, "{s}.{s}", .{ p.local_name, name }) else name,
            .file = file,
            .parent = parent,
            .kind = kind,
        };
        try m.types.put(m.arena, t.full_name, t);
    }

    /// Records why the input cannot be used. "element" is a proto element or file.
    pub fn reject(m: *Model, element: []const u8, reason: []const u8) Error {
        m.problem = try std.fmt.allocPrint(m.arena, "{s}: {s}", .{ element, reason });
        return error.Rejected;
    }

    pub fn findService(m: *Model, full_name: []const u8) Error!Service {
        for (m.files) |*file| for (file.services) |*service| {
            const candidate = try std.fmt.allocPrint(m.arena, "{s}.{s}", .{ file.package, service.name });
            if (std.mem.eql(u8, candidate, full_name)) return .{ .full_name = candidate, .file = file, .descriptor = service };
        };
        return m.reject(full_name, "service not found");
    }

    /// Checks "service" and marks every type its methods use as reachable.
    pub fn addService(m: *Model, service: Service) Error!void {
        try m.requireProto3(service.file);
        for (service.descriptor.methods) |method| {
            const name = try std.fmt.allocPrint(m.arena, "{s}.{s}", .{ service.full_name, method.name });
            if (method.streaming) return m.reject(name, "streaming methods are not supported");
            if (std.mem.eql(u8, method.output, ".google.longrunning.Operation")) {
                return m.reject(name, "long-running operations are not supported");
            }
            if (method.bindings.len == 0) return m.reject(name, "the method has no google.api.http rule");
            for (method.bindings) |binding| {
                if (binding.verb.len == 0) return m.reject(name, "custom HTTP verbs are not supported");
            }
            try m.markReachable(name, method.input);
            try m.markReachable(name, method.output);
        }
    }

    fn requireProto3(m: *Model, file: *const descriptor.File) Error!void {
        if (!std.mem.eql(u8, file.syntax, "proto3")) return m.reject(file.name, "only proto3 files are supported");
    }

    fn markReachable(m: *Model, used_by: []const u8, type_name: []const u8) Error!void {
        if (wellKnown(type_name) != null) return;
        if (std.mem.startsWith(u8, type_name, ".google.protobuf.")) {
            return m.reject(used_by, try std.fmt.allocPrint(m.arena, "{s} is not supported", .{type_name[1..]}));
        }
        const t = m.types.get(type_name) orelse return m.reject(used_by, "refers to a missing type");
        if (t.reachable) return;
        t.reachable = true;
        try m.requireProto3(t.file);
        // A nested type is declared inside its parent, so the parent is needed too.
        if (t.parent) |parent| try m.markReachable(used_by, parent.full_name);
        if (t.kind != .message) return;
        for (t.kind.message.fields) |field| {
            const name = try std.fmt.allocPrint(m.arena, "{s}.{s}", .{ t.full_name[1..], field.name });
            switch (field.type) {
                .message => if (m.mapEntry(field)) |entry| {
                    if (entry.fields[0].type != .string) return m.reject(name, "only maps with string keys are supported");
                    const value = entry.fields[1];
                    if (value.type_name.len > 0) try m.markReachable(name, value.type_name);
                } else try m.markReachable(name, field.type_name),
                .@"enum" => try m.markReachable(name, field.type_name),
                .group, .unknown, _ => return m.reject(name, "the field type is not supported"),
                else => {},
            }
        }
    }

    /// Returns the synthetic entry message if "field" is a map.
    pub fn mapEntry(m: *const Model, field: descriptor.Field) ?*const descriptor.Message {
        if (field.type != .message or !field.repeated) return null;
        const t = m.types.get(field.type_name) orelse return null;
        return if (t.kind == .message and t.kind.message.is_map_entry) t.kind.message else null;
    }

    /// Returns whether a singular field of type "field_type" inside "container"
    /// would make the Zig struct contain itself.
    pub fn isRecursive(m: *const Model, container: *const Type, field_type: []const u8) Allocator.Error!bool {
        var visited: std.StringHashMapUnmanaged(void) = .empty;
        return m.reaches(&visited, field_type, container.full_name);
    }

    fn reaches(m: *const Model, visited: *std.StringHashMapUnmanaged(void), from: []const u8, target: []const u8) Allocator.Error!bool {
        if (std.mem.eql(u8, from, target)) return true;
        if ((try visited.getOrPut(m.arena, from)).found_existing) return false;
        const t = m.types.get(from) orelse return false;
        if (t.kind != .message or wellKnown(from) != null) return false;
        for (t.kind.message.fields) |field| {
            if (field.type == .message and !field.repeated and try m.reaches(visited, field.type_name, target)) return true;
        }
        return false;
    }

    /// Returns how to page through "method", or null if it is not a List method.
    pub fn pagination(m: *const Model, method: descriptor.Method) ?Pagination {
        const request = m.messageNamed(method.input) orelse return null;
        const response = m.messageNamed(method.output) orelse return null;
        if (!hasField(request, "page_size", .int32) or !hasField(request, "page_token", .string) or
            !hasField(response, "next_page_token", .string)) return null;
        var items: ?descriptor.Field = null;
        for (response.fields) |field| {
            if (field.type != .message or !field.repeated or m.mapEntry(field) != null) continue;
            if (items == null or field.number < items.?.number) items = field;
        }
        return .{ .items_field = (items orelse return null).name };
    }

    fn messageNamed(m: *const Model, name: []const u8) ?*const descriptor.Message {
        const t = m.types.get(name) orelse return null;
        return if (t.kind == .message) t.kind.message else null;
    }
};

fn hasField(message: *const descriptor.Message, name: []const u8, field_type: descriptor.Field.Type) bool {
    for (message.fields) |field| {
        if (std.mem.eql(u8, field.name, name)) return field.type == field_type and !field.repeated;
    }
    return false;
}

/// Returns the name in the wkt module of a supported well-known type.
pub fn wellKnown(type_name: []const u8) ?[]const u8 {
    const prefix = ".google.protobuf.";
    if (!std.mem.startsWith(u8, type_name, prefix)) return null;
    for ([_][]const u8{ "Any", "Duration", "Empty", "FieldMask", "Timestamp" }) |name| {
        if (std.mem.eql(u8, type_name[prefix.len..], name)) return name;
    }
    return null;
}
```

`tools/generator/writer.zig`:

```zig
//! Prints the Zig module of one proto package.

const std = @import("std");
const descriptor = @import("descriptor.zig");
const model = @import("model.zig");
const Settings = @import("service_config.zig").Settings;
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;

pub const ServiceInput = struct {
    service: model.Service,
    /// One entry per method, in order.
    settings: []const Settings,
};

const Error = Writer.Error || Allocator.Error;

/// Turns "google.cloud.secretmanager.v1" into "google_cloud_secretmanager_v1".
pub fn moduleName(arena: Allocator, package: []const u8) Allocator.Error![]const u8 {
    const name = try arena.dupe(u8, package);
    std.mem.replaceScalar(u8, name, '.', '_');
    return name;
}

/// Returns formatted Zig source for "package".
pub fn writePackage(m: *const model.Model, package: []const u8, services: []const ServiceInput) (error{InvalidOutput} || Allocator.Error)![]const u8 {
    var body: Writer.Allocating = .init(m.arena);
    var p: Printer = .{ .m = m, .package = package, .w = &body.writer };
    p.writeBody(services) catch return error.OutOfMemory;

    var out: Writer.Allocating = .init(m.arena);
    p.w = &out.writer;
    p.writeHeader(services.len > 0) catch return error.OutOfMemory;
    out.writer.writeAll(body.written()) catch return error.OutOfMemory;

    const source = try out.toOwnedSliceSentinel(0);
    var tree = try std.zig.Ast.parse(m.arena, source, .{});
    if (tree.errors.len > 0) return error.InvalidOutput;
    return tree.renderAlloc(m.arena);
}

const Printer = struct {
    m: *const model.Model,
    package: []const u8,
    w: *Writer,
    /// Packages referred to by the body.
    imports: std.StringArrayHashMapUnmanaged(void) = .empty,

    fn writeHeader(p: *Printer, has_services: bool) Error!void {
        try p.w.writeAll("// Generated by tools/generator. DO NOT EDIT.\n//\n// Derived from these googleapis files, licensed under the Apache License 2.0\n// (see LICENSE-APACHE):\n");
        for (p.m.files) |file| {
            if (std.mem.eql(u8, file.package, p.package)) try p.w.print("//   {s}\n", .{file.name});
        }
        try p.w.writeAll("\nconst _root = @This();\nconst wkt = @import(\"google_cloud_wkt\");\n");
        if (has_services) try p.w.writeAll("const gax = @import(\"google_cloud_gax\");\n");
        const Sorter = struct {
            names: []const []const u8,
            pub fn lessThan(s: @This(), a: usize, b: usize) bool {
                return std.mem.lessThan(u8, s.names[a], s.names[b]);
            }
        };
        p.imports.sort(Sorter{ .names = p.imports.keys() });
        for (p.imports.keys()) |package| {
            const name = try moduleName(p.m.arena, package);
            try p.w.print("const {s} = @import(\"{s}\");\n", .{ name, name });
        }
        try p.w.writeByte('\n');
    }

    fn writeBody(p: *Printer, services: []const ServiceInput) Error!void {
        for (services) |input| try p.writeService(input);
        for (p.m.files) |*file| {
            if (!std.mem.eql(u8, file.package, p.package)) continue;
            try p.writeTypes(file, null);
        }
    }

    /// Declares the reachable types of "file" directly inside "parent".
    fn writeTypes(p: *Printer, file: *const descriptor.File, parent: ?*const model.Type) Error!void {
        for (p.m.types.values()) |t| {
            if (t.file != file or t.parent != parent or !t.reachable) continue;
            switch (t.kind) {
                .message => |message| try p.writeMessage(t, message),
                .@"enum" => |e| try p.writeEnum(e),
            }
        }
    }

    fn writeMessage(p: *Printer, t: *const model.Type, message: *const descriptor.Message) Error!void {
        try p.writeComment(message.comment);
        try p.w.print("pub const {f} = struct {{\n", .{std.zig.fmtId(message.name)});
        var oneofs_written: std.AutoArrayHashMapUnmanaged(usize, void) = .empty;
        for (message.fields) |field| {
            if (field.oneof_index) |index| {
                if ((try oneofs_written.getOrPut(p.m.arena, index)).found_existing) continue;
                const oneof = message.oneofs[index];
                try p.writeComment(oneof.comment);
                try p.w.print("{f}: ?{s} = null,\n", .{ std.zig.fmtIdPU(oneof.name), try p.oneofTypeName(oneof.name) });
                continue;
            }
            try p.writeComment(field.comment);
            try p.w.print("{f}: ", .{std.zig.fmtIdPU(field.name)});
            try p.writeFieldType(t, field);
            try p.w.writeAll(",\n");
        }
        for (oneofs_written.keys()) |index| try p.writeOneof(t, message, index);
        try p.writeTypes(t.file, t);
        try p.writeMeta(message, null);
        try p.w.writeAll("};\n\n");
    }

    fn writeOneof(p: *Printer, t: *const model.Type, message: *const descriptor.Message, index: usize) Error!void {
        try p.w.print("\npub const {s} = union(enum) {{\n", .{try p.oneofTypeName(message.oneofs[index].name)});
        for (message.fields) |field| {
            if (field.oneof_index != index) continue;
            try p.writeComment(field.comment);
            try p.w.print("{f}: ", .{std.zig.fmtIdPU(field.name)});
            if (field.type == .message and try p.m.isRecursive(t, field.type_name)) try p.w.writeAll("*const ");
            try p.writeElementType(field);
            try p.w.writeAll(",\n");
        }
        try p.writeMeta(message, index);
        try p.w.writeAll("};\n");
    }

    /// Declares proto_meta for a message, or for one of its oneofs, if needed.
    fn writeMeta(p: *Printer, message: *const descriptor.Message, oneof_index: ?usize) Error!void {
        var bytes: Writer.Allocating = .init(p.m.arena);
        var names: Writer.Allocating = .init(p.m.arena);
        for (message.fields) |field| {
            if (field.oneof_index != oneof_index) continue;
            const element = if (p.m.mapEntry(field)) |entry| entry.fields[1].type else field.type;
            if (element == .bytes) try bytes.writer.print("\"{f}\",", .{std.zig.fmtString(field.name)});
            if (!std.mem.eql(u8, field.json_name, try lowerCamel(p.m.arena, field.name))) {
                try names.writer.print(".{{ .field = \"{f}\", .json = \"{f}\" }},", .{
                    std.zig.fmtString(field.name), std.zig.fmtString(field.json_name),
                });
            }
        }
        if (bytes.written().len == 0 and names.written().len == 0) return;
        try p.w.writeAll("\npub const proto_meta: wkt.Meta = .{");
        if (bytes.written().len > 0) try p.w.print(".bytes = &.{{{s}}},", .{bytes.written()});
        if (names.written().len > 0) try p.w.print(".json_names = &.{{{s}}},", .{names.written()});
        try p.w.writeAll("};\n");
    }

    fn writeFieldType(p: *Printer, t: *const model.Type, field: descriptor.Field) Error!void {
        if (p.m.mapEntry(field)) |entry| {
            try p.w.writeAll("wkt.Map(");
            try p.writeElementType(entry.fields[1]);
            return p.w.writeAll(") = .{}");
        }
        if (field.repeated) {
            try p.w.writeAll("[]const ");
            try p.writeElementType(field);
            return p.w.writeAll(" = &.{}");
        }
        if (field.type == .message or field.optional) {
            try p.w.writeByte('?');
            if (field.type == .message and try p.m.isRecursive(t, field.type_name)) try p.w.writeAll("*const ");
            try p.writeElementType(field);
            return p.w.writeAll(" = null");
        }
        try p.writeElementType(field);
        switch (field.type) {
            .string, .bytes => try p.w.writeAll(" = \"\""),
            .bool => try p.w.writeAll(" = false"),
            .@"enum" => {
                const e = p.m.types.get(field.type_name).?.kind.@"enum";
                // proto3 requires the first value to be zero.
                try p.w.print(" = .{f}", .{std.zig.fmtIdPU(try lower(p.m.arena, e.values[0].name))});
            },
            else => try p.w.writeAll(" = 0"),
        }
    }

    fn writeElementType(p: *Printer, field: descriptor.Field) Error!void {
        try p.w.writeAll(switch (field.type) {
            .double => "f64",
            .float => "f32",
            .int64, .sint64, .sfixed64 => "i64",
            .uint64, .fixed64 => "u64",
            .int32, .sint32, .sfixed32 => "i32",
            .uint32, .fixed32 => "u32",
            .bool => "bool",
            .string, .bytes => "[]const u8",
            .message, .@"enum" => return p.writeTypeReference(field.type_name),
            .group, .unknown, _ => unreachable, // Rejected by the model.
        });
    }

    fn writeTypeReference(p: *Printer, type_name: []const u8) Error!void {
        if (model.wellKnown(type_name)) |name| return p.w.print("wkt.{s}", .{name});
        const t = p.m.types.get(type_name).?;
        if (std.mem.eql(u8, t.file.package, p.package)) {
            try p.w.writeAll("_root");
        } else {
            try p.imports.put(p.m.arena, t.file.package, {});
            try p.w.writeAll(try moduleName(p.m.arena, t.file.package));
        }
        var parts = std.mem.splitScalar(u8, t.local_name, '.');
        while (parts.next()) |part| try p.w.print(".{f}", .{std.zig.fmtId(part)});
    }

    fn writeEnum(p: *Printer, e: *const descriptor.Enum) Error!void {
        try p.writeComment(e.comment);
        try p.w.print("pub const {f} = enum(i32) {{\n", .{std.zig.fmtId(e.name)});
        for (e.values, 0..) |value, i| {
            if (firstWithNumber(e, value.number) != i) continue;
            try p.writeComment(value.comment);
            try p.w.print("{f} = {d},\n", .{ std.zig.fmtIdPU(try lower(p.m.arena, value.name)), value.number });
        }
        try p.w.writeAll("_,\n");
        // Values that share a number (allow_alias) become declarations.
        for (e.values, 0..) |value, i| {
            const first = firstWithNumber(e, value.number);
            if (first == i) continue;
            try p.w.writeByte('\n');
            try p.writeComment(value.comment);
            try p.w.print("pub const {f}: @This() = .{f};\n", .{
                std.zig.fmtId(try lower(p.m.arena, value.name)),
                std.zig.fmtIdPU(try lower(p.m.arena, e.values[first].name)),
            });
        }
        try p.w.writeAll("};\n\n");
    }

    fn writeService(p: *Printer, input: ServiceInput) Error!void {
        const service = input.service.descriptor;
        const name = service.name;
        try p.writeComment(service.comment);
        try p.w.print(
            \\pub const {s} = struct {{
            \\    transport: gax.Transport,
            \\
            \\    pub const default_endpoint = "https://{s}";
            \\
            \\    /// The client must not move after its first call.
            \\    pub fn init(options: gax.ClientOptions) gax.InitError!{s} {{
            \\        return .{{ .transport = try .init(options, default_endpoint) }};
            \\    }}
            \\
            \\    pub fn deinit(client: *{s}) void {{
            \\        client.transport.deinit();
            \\    }}
            \\
        , .{ name, service.default_host, name, name });
        for (service.methods) |method| try p.writeMethod(name, method);
        try p.w.writeAll("\n/// The HTTP mapping and default settings of each method.\npub const methods = struct {\n");
        for (service.methods, input.settings) |method, settings| try p.writeMethodConstant(method, settings);
        try p.w.writeAll("};\n};\n\n");
    }

    fn writeMethod(p: *Printer, service: []const u8, method: descriptor.Method) Error!void {
        const function = try lowerFirst(p.m.arena, method.name);
        const constant = try snake(p.m.arena, method.name);
        const empty = std.mem.eql(u8, method.output, ".google.protobuf.Empty");
        try p.w.writeByte('\n');
        try p.writeComment(method.comment);
        try p.w.print("pub fn {f}(client: *{s}, request: ", .{ std.zig.fmtId(function), service });
        try p.writeTypeReference(method.input);
        try p.w.writeAll(", options: gax.CallOptions) gax.Error!");
        if (empty) {
            try p.w.print("void {{\nreturn client.transport.callEmpty(methods.{f}, request, options);\n}}\n", .{std.zig.fmtId(constant)});
        } else {
            try p.w.writeAll("gax.Response(");
            try p.writeTypeReference(method.output);
            try p.w.writeAll(") {\nreturn client.transport.call(");
            try p.writeTypeReference(method.output);
            try p.w.print(", methods.{f}, request, options);\n}}\n", .{std.zig.fmtId(constant)});
        }

        const paging = p.m.pagination(method) orelse return;
        try p.w.print("\npub const {s}Pager = gax.Pager(", .{method.name});
        try p.writeTypeReference(method.input);
        try p.w.writeAll(", ");
        try p.writeTypeReference(method.output);
        try p.w.print(", methods.{f}, \"{f}\");\n", .{ std.zig.fmtId(constant), std.zig.fmtString(paging.items_field) });
        try p.w.print("\n/// Like {s}, but fetches every page as it is needed.\npub fn {s}Pager(client: *{s}, request: ", .{ function, function, service });
        try p.writeTypeReference(method.input);
        try p.w.print(", options: gax.CallOptions) {s}Pager {{\nreturn .init(&client.transport, request, options);\n}}\n", .{method.name});
    }

    fn writeMethodConstant(p: *Printer, method: descriptor.Method, settings: Settings) Error!void {
        try p.w.print("pub const {f}: gax.Method = .{{\n.name = \"{s}\",\n.http_method = .{s},\n.bindings = &.{{\n", .{
            std.zig.fmtId(try snake(p.m.arena, method.name)), method.name, method.bindings[0].verb,
        });
        for (method.bindings) |binding| {
            try p.w.print(".{{ .path = \"{f}\"", .{std.zig.fmtString(binding.path)});
            if (std.mem.eql(u8, binding.body, "*")) {
                try p.w.writeAll(", .body = .all");
            } else if (binding.body.len > 0) {
                try p.w.print(", .body = .{{ .field = \"{f}\" }}", .{std.zig.fmtString(binding.body)});
            }
            try p.w.writeAll(" },\n");
        }
        try p.w.print("}},\n.timeout = .fromMilliseconds({d}),\n", .{settings.timeout_ms});
        if (settings.retry) |retry| {
            try p.w.print(
                \\.retry = .{{
                \\    .max_attempts = {d},
                \\    .initial_backoff = .fromMilliseconds({d}),
                \\    .max_backoff = .fromMilliseconds({d}),
                \\    .multiplier = {d},
                \\    .retryable = &.{{
            , .{ retry.max_attempts, retry.initial_backoff_ms, retry.max_backoff_ms, retry.multiplier });
            for (retry.codes, 0..) |code, i| {
                try p.w.print("{s}.{f}", .{ if (i == 0) " " else ", ", std.zig.fmtId(try lower(p.m.arena, code)) });
            }
            try p.w.writeAll(" },\n},\n");
        }
        try p.w.writeAll("};\n");
    }

    fn writeComment(p: *Printer, comment: []const u8) Error!void {
        if (comment.len == 0) return;
        var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, comment, " \n"), '\n');
        while (lines.next()) |line| {
            try p.w.writeAll("///");
            for (std.mem.trimEnd(u8, line, " \t\r")) |c| {
                if (c == '\t') try p.w.writeAll("    ") else try p.w.writeByte(c);
            }
            try p.w.writeByte('\n');
        }
    }

    /// Turns "expiration" into "ExpirationOneof".
    fn oneofTypeName(p: *Printer, name: []const u8) Allocator.Error![]const u8 {
        const camel = try lowerCamel(p.m.arena, name);
        return std.fmt.allocPrint(p.m.arena, "{c}{s}Oneof", .{ std.ascii.toUpper(camel[0]), camel[1..] });
    }
};

fn firstWithNumber(e: *const descriptor.Enum, number: i32) usize {
    for (e.values, 0..) |value, i| if (value.number == number) return i;
    unreachable;
}

fn lower(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    return std.ascii.allocLowerString(arena, text);
}

fn lowerFirst(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    const copy = try arena.dupe(u8, text);
    copy[0] = std.ascii.toLower(copy[0]);
    return copy;
}

/// Turns "ListSecrets" into "list_secrets".
fn snake(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (text, 0..) |c, i| {
        if (std.ascii.isUpper(c) and i > 0) try out.append(arena, '_');
        try out.append(arena, std.ascii.toLower(c));
    }
    return out.items;
}

/// The JSON name protobuf gives a field by default.
fn lowerCamel(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var upper_next = false;
    for (text) |c| {
        if (c == '_') {
            upper_next = true;
        } else {
            try out.append(arena, if (upper_next) std.ascii.toUpper(c) else c);
            upper_next = false;
        }
    }
    return out.items;
}
```

`tools/generator/generate.zig`:

```zig
//! The generator as a library: descriptor set in, Zig files out.

const std = @import("std");
const descriptor = @import("descriptor.zig");
const model = @import("model.zig");
const service_config = @import("service_config.zig");
const writer = @import("writer.zig");
const Allocator = std.mem.Allocator;

pub const Service = struct {
    /// Such as "google.cloud.secretmanager.v1.SecretManagerService".
    name: []const u8,
    /// The module expected to hold the service; a mismatch is an error.
    module: []const u8,
    /// The text of its gRPC service config.
    config: []const u8,
};

pub const File = struct {
    /// Such as "google/cloud/secretmanager/v1.zig".
    path: []const u8,
    source: []const u8,
};

pub const Error = error{Rejected} || Allocator.Error;

/// Returns one file per package that holds a needed type. On error.Rejected,
/// "problem" names the offending proto element.
pub fn generate(arena: Allocator, descriptor_set: []const u8, services: []const Service, problem: *[]const u8) Error![]const File {
    const files = descriptor.decode(arena, descriptor_set) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        error.InvalidProtobuf => {
            problem.* = "the descriptor set is malformed";
            return error.Rejected;
        },
    };
    var m: model.Model = try .init(arena, files);
    errdefer problem.* = m.problem;

    const inputs = try arena.alloc(writer.ServiceInput, services.len);
    for (inputs, services) |*input, requested| {
        const service = try m.findService(requested.name);
        const module = try writer.moduleName(arena, service.file.package);
        if (!std.mem.eql(u8, module, requested.module)) {
            return m.reject(requested.name, try std.fmt.allocPrint(arena, "belongs to module {s}, not {s}", .{ module, requested.module }));
        }
        try m.addService(service);
        input.* = .{ .service = service, .settings = try methodSettings(&m, service, requested.config) };
    }

    var packages: std.StringArrayHashMapUnmanaged(void) = .empty;
    for (inputs) |input| try packages.put(arena, input.service.file.package, {});
    for (m.types.values()) |t| if (t.reachable) try packages.put(arena, t.file.package, {});

    const outputs = try arena.alloc(File, packages.count());
    for (outputs, packages.keys()) |*output, package| {
        var in_package: std.ArrayList(writer.ServiceInput) = .empty;
        for (inputs) |input| {
            if (std.mem.eql(u8, input.service.file.package, package)) try in_package.append(arena, input);
        }
        const path = try std.fmt.allocPrint(arena, "{s}.zig", .{package});
        std.mem.replaceScalar(u8, path[0..package.len], '.', '/');
        output.* = .{
            .path = path,
            .source = writer.writePackage(&m, package, in_package.items) catch |err| switch (err) {
                error.OutOfMemory => |e| return e,
                error.InvalidOutput => return m.reject(package, "the generated code does not parse"),
            },
        };
    }
    return outputs;
}

fn methodSettings(m: *model.Model, service: model.Service, text: []const u8) Error![]const service_config.Settings {
    const config = service_config.ServiceConfig.parse(m.arena, text) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        error.InvalidServiceConfig => return m.reject(service.full_name, "the gRPC service config is malformed"),
    };
    const settings = try m.arena.alloc(service_config.Settings, service.descriptor.methods.len);
    for (settings, service.descriptor.methods) |*s, method| {
        s.* = config.lookup(service.full_name, method.name) catch
            return m.reject(service.full_name, "the gRPC service config has a malformed duration");
    }
    return settings;
}
```

`tools/generator/main.zig`:

```zig
//! Usage: generator <descriptor set> <services.zon> <service config root> <output directory>

const std = @import("std");
const generate = @import("generate.zig");
const Io = std.Io;

/// The contents of services.zon.
const Config = struct {
    services: []const struct {
        /// Passed to protoc by build.zig; not used here.
        proto_files: []const []const u8,
        service: []const u8,
        /// Relative to the service config root.
        service_config: []const u8,
        module: []const u8,
    },
};

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 5) {
        std.debug.print("usage: generator <descriptor set> <services.zon> <service config root> <output directory>\n", .{});
        return 2;
    }
    const cwd = Io.Dir.cwd();
    const descriptor_set = try cwd.readFileAlloc(io, args[1], arena, .unlimited);
    const config_text = try cwd.readFileAllocOptions(io, args[2], arena, .unlimited, .of(u8), 0);
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    const config = std.zon.parse.fromSlice(Config, .{
        .gpa = init.gpa,
        .arena = arena,
        .source = config_text,
        .diagnostics = &diagnostics,
    }) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        error.ParseZon => {
            std.debug.print("error: {s} is not a valid services.zon file\n", .{args[2]});
            return 1;
        },
    };

    const services = try arena.alloc(generate.Service, config.services.len);
    for (services, config.services) |*service, entry| {
        const path = try std.fs.path.join(arena, &.{ args[3], entry.service_config });
        service.* = .{
            .name = entry.service,
            .module = entry.module,
            .config = try cwd.readFileAlloc(io, path, arena, .unlimited),
        };
    }

    var problem: []const u8 = "";
    const files = generate.generate(arena, descriptor_set, services, &problem) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        error.Rejected => {
            std.debug.print("error: {s}\n", .{problem});
            return 1;
        },
    };
    for (files) |file| {
        const path = try std.fs.path.join(arena, &.{ args[4], file.path });
        try cwd.createDirPath(io, std.fs.path.dirname(path).?);
        try cwd.writeFile(io, .{ .sub_path = path, .data = file.source });
    }
    return 0;
}
```

- [ ] **Step 4: Run the tests to verify they pass**

Run:

```bash
zig build test --summary all
```

Expected: PASS, and the output contains `run test golden 2 pass`.

- [ ] **Step 5: Commit**

```bash
git add build.zig tools tests
git commit -m "Add the Zig client generator"
```

### Task 10: Generate and test the Secret Manager client

**Implements:** R1, R2, R5, R6, R7, R10, R11, R13, R14

**Files:**
- Test: `tests/secret_manager_test.zig`
- Create: `tools/generator/services.zon`
- Modify: `build.zig` — `build`; add `generated_modules` and `proto_files`
- Create (by running the generator): `src/generated/google/cloud/secretmanager/v1.zig`, `src/generated/google/iam/v1.zig`, `src/generated/google/rpc.zig`, `src/generated/google/type.zig`
- Create (copied from googleapis): `LICENSE-APACHE`

**Interfaces:**
- Consumes: the `generator` executable, `addProtoc`, `regenerate` and `googleapis` from Tasks 8 and 9; `gax` from Task 7
- Produces:
  - Modules `google_cloud_secretmanager_v1` (with `SecretManagerService` and its messages), `google_iam_v1`, `google_rpc` and `google_type`.
  - The `generate` build step, which needs `-Dregenerate`.

- [ ] **Step 1: Write the failing test and the build wiring**

`tests/secret_manager_test.zig`:

```zig
const std = @import("std");
const auth = @import("google_cloud_auth");
const gax = @import("google_cloud_gax");
const iam = @import("google_iam_v1");
const secretmanager = @import("google_cloud_secretmanager_v1");
const fake = @import("fake_server");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const gpa = testing.allocator;
const io = testing.io;
const Client = secretmanager.SecretManagerService;

const alt = "%24alt=json%3Benum-encoding%3Dint";

fn connect(server: *fake.FakeServer) !Client {
    return .init(.{ .gpa = gpa, .io = io, .credentials = auth.anonymous, .endpoint = try server.url("") });
}

fn emptyReply(_: ?*anyopaque, _: Allocator, _: usize, _: fake.Recorded) anyerror!fake.Reply {
    return .{};
}

/// Calls a method, frees the response, and checks what the server received.
fn check(
    client: *Client,
    server: *fake.FakeServer,
    comptime method: []const u8,
    request: anytype,
    http_method: std.http.Method,
    target: []const u8,
    body: []const u8,
) !void {
    const index = server.requestCount();
    const result = try @field(Client, method)(client, request, .{});
    if (@TypeOf(result) != void) {
        var response = result;
        response.deinit();
    }
    const sent = server.request(index);
    errdefer std.debug.print("method {s} sent {s}\n", .{ method, sent.target });
    try testing.expectEqual(http_method, sent.method);
    try testing.expectEqualStrings(target, sent.target);
    try testing.expectEqualStrings(body, sent.body);
    if (body.len > 0) try testing.expectEqualStrings("application/json", sent.header("content-type").?);
}

test "all 17 methods send the documented request" {
    const server = try fake.FakeServer.create(gpa, io, null, emptyReply);
    defer server.destroy();
    var client = try connect(server);
    defer client.deinit();
    const secret = "projects/p/secrets/s";
    const version = secret ++ "/versions/1";

    try check(&client, server, "listSecrets", secretmanager.ListSecretsRequest{ .parent = "projects/p", .page_size = 5, .filter = "labels.a=b" }, .GET, "/v1/projects/p/secrets?pageSize=5&filter=labels.a%3Db&" ++ alt, "");
    try check(&client, server, "createSecret", secretmanager.CreateSecretRequest{
        .parent = "projects/p",
        .secret_id = "s",
        .secret = .{ .replication = .{ .replication = .{ .automatic = .{} } }, .expiration = .{ .ttl = .{ .seconds = 60 } } },
    }, .POST, "/v1/projects/p/secrets?secretId=s&" ++ alt, "{\"replication\":{\"automatic\":{}},\"ttl\":\"60s\"}");
    try check(&client, server, "addSecretVersion", secretmanager.AddSecretVersionRequest{
        .parent = secret,
        .payload = .{ .data = "hi", .data_crc32c = 7 },
    }, .POST, "/v1/" ++ secret ++ ":addVersion?" ++ alt, "{\"payload\":{\"data\":\"aGk=\",\"dataCrc32c\":\"7\"}}");
    try check(&client, server, "getSecret", secretmanager.GetSecretRequest{ .name = secret }, .GET, "/v1/" ++ secret ++ "?" ++ alt, "");
    try check(&client, server, "updateSecret", secretmanager.UpdateSecretRequest{
        .secret = .{ .name = secret, .labels = .{ .entries = &.{.{ .key = "a", .value = "b" }} } },
        .update_mask = .{ .paths = &.{ "labels", "topics" } },
    }, .PATCH, "/v1/" ++ secret ++ "?updateMask=labels%2Ctopics&" ++ alt, "{\"name\":\"" ++ secret ++ "\",\"labels\":{\"a\":\"b\"}}");
    try check(&client, server, "deleteSecret", secretmanager.DeleteSecretRequest{ .name = secret, .etag = "\"e\"" }, .DELETE, "/v1/" ++ secret ++ "?etag=%22e%22&" ++ alt, "");
    try check(&client, server, "listSecretVersions", secretmanager.ListSecretVersionsRequest{ .parent = secret }, .GET, "/v1/" ++ secret ++ "/versions?" ++ alt, "");
    try check(&client, server, "getSecretVersion", secretmanager.GetSecretVersionRequest{ .name = secret ++ "/versions/latest" }, .GET, "/v1/" ++ secret ++ "/versions/latest?" ++ alt, "");
    try check(&client, server, "accessSecretVersion", secretmanager.AccessSecretVersionRequest{ .name = version }, .GET, "/v1/" ++ version ++ ":access?" ++ alt, "");
    try check(&client, server, "disableSecretVersion", secretmanager.DisableSecretVersionRequest{ .name = version }, .POST, "/v1/" ++ version ++ ":disable?" ++ alt, "{}");
    try check(&client, server, "enableSecretVersion", secretmanager.EnableSecretVersionRequest{ .name = version, .etag = "e" }, .POST, "/v1/" ++ version ++ ":enable?" ++ alt, "{\"etag\":\"e\"}");
    try check(&client, server, "destroySecretVersion", secretmanager.DestroySecretVersionRequest{ .name = version }, .POST, "/v1/" ++ version ++ ":destroy?" ++ alt, "{}");
    try check(&client, server, "setIamPolicy", iam.SetIamPolicyRequest{
        .resource = secret,
        .policy = .{ .version = 3, .etag = "\x01", .bindings = &.{.{ .role = "roles/viewer", .members = &.{"user:a@example.com"} }} },
    }, .POST, "/v1/" ++ secret ++ ":setIamPolicy?" ++ alt, "{\"policy\":{\"version\":3,\"bindings\":[{\"role\":\"roles/viewer\",\"members\":[\"user:a@example.com\"]}],\"etag\":\"AQ==\"}}");
    try check(&client, server, "getIamPolicy", iam.GetIamPolicyRequest{ .resource = secret, .options = .{ .requested_policy_version = 3 } }, .GET, "/v1/" ++ secret ++ ":getIamPolicy?options.requestedPolicyVersion=3&" ++ alt, "");
    try check(&client, server, "testIamPermissions", iam.TestIamPermissionsRequest{ .resource = secret, .permissions = &.{"secretmanager.secrets.get"} }, .POST, "/v1/" ++ secret ++ ":testIamPermissions?" ++ alt, "{\"permissions\":[\"secretmanager.secrets.get\"]}");
    try check(&client, server, "enableManagedRotation", secretmanager.EnableManagedRotationRequest{
        .parent = secret,
        .credential = .{ .cloud_sql_single_user_credentials = .{ .instance_id = "i", .username = "u" } },
    }, .POST, "/v1/" ++ secret ++ ":enableManagedRotation?" ++ alt, "{\"cloudSqlSingleUserCredentials\":{\"instanceId\":\"i\",\"username\":\"u\"}}");
    try check(&client, server, "rotateSecret", secretmanager.RotateSecretRequest{ .parent = secret }, .POST, "/v1/" ++ secret ++ ":rotateSecret?" ++ alt, "{}");
    try testing.expectEqual(17, server.requestCount());
}

test "regional names use the regional URL" {
    const server = try fake.FakeServer.create(gpa, io, null, emptyReply);
    defer server.destroy();
    var client = try connect(server);
    defer client.deinit();
    const name = "projects/p/locations/us-east1/secrets/s";
    try check(&client, server, "getSecret", secretmanager.GetSecretRequest{ .name = name }, .GET, "/v1/" ++ name ++ "?" ++ alt, "");
}

test "responses decode every kind of field" {
    const server = try fake.FakeServer.create(gpa, io, null, struct {
        fn handle(_: ?*anyopaque, _: Allocator, _: usize, _: fake.Recorded) anyerror!fake.Reply {
            return .{ .body =
            \\{"name":"projects/1/secrets/s","createTime":"2024-02-29T12:34:56.5Z","labels":{"env":"prod"},
            \\ "replication":{"userManaged":{"replicas":[{"location":"us-east1"}]}},"expireTime":"2030-01-01T00:00:00Z",
            \\ "versionAliases":{"live":"3"},"state":77,"addedLater":true}
            };
        }
    }.handle);
    defer server.destroy();
    var client = try connect(server);
    defer client.deinit();
    var response = try client.getSecret(.{ .name = "projects/p/secrets/s" }, .{});
    defer response.deinit();
    const secret = response.value;
    try testing.expectEqualStrings("projects/1/secrets/s", secret.name);
    try testing.expectEqual(1709210096, secret.create_time.?.seconds);
    try testing.expectEqualStrings("prod", secret.labels.get("env").?);
    try testing.expectEqualStrings("us-east1", secret.replication.?.replication.?.user_managed.replicas[0].location);
    try testing.expectEqual(1893456000, secret.expiration.?.expire_time.seconds);
    try testing.expectEqual(3, secret.version_aliases.get("live"));
    try testing.expectEqual(77, @backingInt(secret.state));
}

/// Serves three pages of secrets; the middle one is empty.
fn pages(_: ?*anyopaque, _: Allocator, _: usize, request: fake.Recorded) anyerror!fake.Reply {
    if (std.mem.find(u8, request.target, "pageToken=two") != null) return .{ .body = "{\"nextPageToken\":\"three\"}" };
    if (std.mem.find(u8, request.target, "pageToken=three") != null) return .{ .body = "{\"secrets\":[{\"name\":\"c\"}]}" };
    return .{ .body = "{\"secrets\":[{\"name\":\"a\"},{\"name\":\"b\"}],\"nextPageToken\":\"two\"}" };
}

test "nextItem walks every item across pages" {
    const server = try fake.FakeServer.create(gpa, io, null, pages);
    defer server.destroy();
    var client = try connect(server);
    defer client.deinit();
    var pager = client.listSecretsPager(.{ .parent = "projects/p", .page_size = 2 }, .{});
    defer pager.deinit();
    for ([_][]const u8{ "a", "b", "c" }) |name| try testing.expectEqualStrings(name, (try pager.nextItem()).?.name);
    try testing.expectEqual(null, try pager.nextItem());
    try testing.expectEqual(null, try pager.nextItem());
    try testing.expectEqual(3, server.requestCount());
    try testing.expectEqualStrings("/v1/projects/p/secrets?pageSize=2&pageToken=three&" ++ alt, server.request(2).target);
}

test "nextPage returns pages the caller owns" {
    const server = try fake.FakeServer.create(gpa, io, null, pages);
    defer server.destroy();
    var client = try connect(server);
    defer client.deinit();
    var pager = client.listSecretsPager(.{ .parent = "projects/p" }, .{});
    defer pager.deinit();
    for ([_]usize{ 2, 0, 1 }) |count| {
        var page = (try pager.nextPage()).?;
        defer page.deinit();
        try testing.expectEqual(count, page.value.secrets.len);
    }
    try testing.expect(try pager.nextPage() == null);
    try testing.expectEqual(3, server.requestCount());
}

test "listSecretVersionsPager walks versions" {
    const server = try fake.FakeServer.create(gpa, io, null, struct {
        fn handle(_: ?*anyopaque, _: Allocator, _: usize, _: fake.Recorded) anyerror!fake.Reply {
            return .{ .body = "{\"versions\":[{\"name\":\"v1\",\"state\":1}]}" };
        }
    }.handle);
    defer server.destroy();
    var client = try connect(server);
    defer client.deinit();
    var pager = client.listSecretVersionsPager(.{ .parent = "projects/p/secrets/s" }, .{});
    defer pager.deinit();
    try testing.expectEqual(.enabled, (try pager.nextItem()).?.state);
    try testing.expectEqual(null, try pager.nextItem());
}

test "every method has a 60 second limit, and only accessSecretVersion retries" {
    const names = @typeInfo(Client.methods).@"struct".decl_names;
    try testing.expectEqual(17, names.len);
    inline for (names) |name| {
        const method: gax.Method = @field(Client.methods, name);
        try testing.expectEqual(60, method.timeout.toSeconds());
        if (comptime std.mem.eql(u8, name, "access_secret_version")) {
            try testing.expectEqual(5, method.retry.max_attempts);
            try testing.expectEqual(2, method.retry.initial_backoff.toSeconds());
            try testing.expectEqual(60, method.retry.max_backoff.toSeconds());
            try testing.expectEqual(2.0, method.retry.multiplier);
            try testing.expectEqualSlices(gax.Code, &.{ .unavailable, .resource_exhausted }, method.retry.retryable);
        } else {
            try testing.expectEqual(1, method.retry.max_attempts);
        }
    }
}

test "against a failing server accessSecretVersion makes 5 attempts and getSecret makes 1" {
    const server = try fake.FakeServer.create(gpa, io, null, struct {
        fn handle(_: ?*anyopaque, _: Allocator, _: usize, _: fake.Recorded) anyerror!fake.Reply {
            return .{ .status = .service_unavailable };
        }
    }.handle);
    defer server.destroy();
    var client = try connect(server);
    defer client.deinit();
    // The default policy with its waits shortened.
    var retry = Client.methods.access_secret_version.retry;
    retry.initial_backoff = .fromMilliseconds(1);
    retry.max_backoff = .fromMilliseconds(1);
    try testing.expectError(error.Unavailable, client.accessSecretVersion(.{ .name = "projects/p/secrets/s/versions/1" }, .{ .retry = retry }));
    try testing.expectEqual(5, server.requestCount());
    try testing.expectError(error.Unavailable, client.getSecret(.{ .name = "projects/p/secrets/s" }, .{}));
    try testing.expectEqual(6, server.requestCount());
}
```

`tools/generator/services.zon`:

```zig
.{
    .services = .{
        .{
            .proto_files = .{
                "google/cloud/secretmanager/v1/resources.proto",
                "google/cloud/secretmanager/v1/service.proto",
            },
            .service = "google.cloud.secretmanager.v1.SecretManagerService",
            .service_config = "google/cloud/secretmanager/v1/secretmanager_grpc_service_config.json",
            .module = "google_cloud_secretmanager_v1",
        },
    },
}
```

In `build.zig`, replace:

```zig
const std = @import("std");
```

with:

```zig
const std = @import("std");

/// A module under src/generated/. Imports must come earlier in the list.
const Generated = struct {
    module: []const u8,
    path: []const u8,
    imports: []const []const u8 = &.{},
};

const generated_modules = [_]Generated{
    .{ .module = "google_type", .path = "google/type.zig" },
    .{ .module = "google_rpc", .path = "google/rpc.zig" },
    .{ .module = "google_iam_v1", .path = "google/iam/v1.zig", .imports = &.{"google_type"} },
    .{
        .module = "google_cloud_secretmanager_v1",
        .path = "google/cloud/secretmanager/v1.zig",
        .imports = &.{ "google_iam_v1", "google_rpc" },
    },
};

/// Protos passed to protoc; keep in step with tools/generator/services.zon.
const proto_files = [_][]const u8{
    "google/cloud/secretmanager/v1/resources.proto",
    "google/cloud/secretmanager/v1/service.proto",
};
```

In `build.zig`, replace:

```zig

    const test_imports = 
```

with:

```zig
    for (generated_modules) |entry| {
        const module = b.addModule(entry.module, .{
            .root_source_file = b.path(b.fmt("src/generated/{s}", .{entry.path})),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "google_cloud_gax", .module = gax },
                .{ .name = "google_cloud_wkt", .module = wkt },
            },
        });
        for (entry.imports) |name| module.addImport(name, b.modules.get(name).?);
    }

    const test_imports = 
```

In `build.zig`, replace:

```zig
        .{ .name = "google_cloud_gax", .module = gax },
        .{ .name = "fake_server"
```

with:

```zig
        .{ .name = "google_cloud_gax", .module = gax },
        .{ .name = "google_cloud_secretmanager_v1", .module = b.modules.get("google_cloud_secretmanager_v1").? },
        .{ .name = "google_iam_v1", .module = b.modules.get("google_iam_v1").? },
        .{ .name = "fake_server"
```

In `build.zig`, replace:

```zig
[_][]const u8{ "token", "adc", "transport" }
```

with:

```zig
[_][]const u8{ "token", "adc", "transport", "secret_manager" }
```

In `build.zig`, replace:

```zig

    const golden_step = 
```

with:

```zig

    const generate_step = b.step("generate", "Regenerate src/generated/ (needs -Dregenerate)");
    const golden_step = 
```

In `build.zig`, replace:

```zig
    if (!regenerate) {
```

with:

```zig
    if (!regenerate) {
        generate_step.dependOn(&b.addFail("run: zig build generate -Dregenerate (downloads about 170 MB)").step);
```

In `build.zig`, replace:

```zig
    const update_golden = 
```

with:

```zig
    const run_generator = b.addRunArtifact(generator);
    run_generator.addFileArg(addProtoc(b, &.{googleapis}, &proto_files, "services.binpb"));
    run_generator.addFileArg(b.path("tools/generator/services.zon"));
    run_generator.addDirectoryArg(googleapis);
    const output = run_generator.addOutputDirectoryArg("generated");
    const update = b.addUpdateSourceFiles();
    for (generated_modules) |entry| {
        update.addCopyFileToSource(output.path(b, entry.path), b.fmt("src/generated/{s}", .{entry.path}));
    }
    generate_step.dependOn(&update.step);

    const update_golden = 
```

- [ ] **Step 2: Run the tests to verify they fail**

Run:

```bash
zig build test
```

Expected: FAIL, and the output contains `src/generated/google`.

- [ ] **Step 3: Check that generate refuses to run without the option**

Run:

```bash
zig build generate
```

Expected: FAIL, and the output contains `run: zig build generate -Dregenerate`.

- [ ] **Step 4: Generate the client and add the Apache license text**

Run:

```bash
zig build generate -Dregenerate
cp zig-pkg/N-V-__8AAIunKgUdBiGCQlGRxWjvMm1Z_0Suxem2yjoyxOIN/LICENSE LICENSE-APACHE
find src/generated -type f
head -3 LICENSE-APACHE
```

Expected: PASS, and the output contains `src/generated/google/cloud/secretmanager/v1.zig`. Four files are listed, followed by the Apache License heading. Never edit these files by hand; if one is wrong, fix the generator.

- [ ] **Step 5: Run the tests to verify they pass**

Run:

```bash
zig build test --summary all
```

Expected: PASS, and the output contains `run test secret_manager 8 pass`.

- [ ] **Step 6: Check that only reachable messages were generated**

Run:

```bash
! grep -rn PolicyDelta src/generated && grep -c "pub fn .*request:" src/generated/google/cloud/secretmanager/v1.zig
```

Expected: PASS, and the output contains `19`. 19 is the 17 methods plus two pager functions.

- [ ] **Step 7: Commit**

```bash
git add build.zig LICENSE-APACHE src/generated tools tests
git commit -m "Generate the Secret Manager client"
```

### Task 11: Live test

**Implements:** R22

**Files:**
- Modify: `build.zig` — `build`: add the `project` option and `test-live`
- Create: `tests/live.zig`

**Interfaces:**
- Consumes: `auth.ApplicationDefault` (Task 4) and `SecretManagerService` (Task 10)
- Produces:
  - The `test-live` build step, which needs `-Dproject=<id>`.

- [ ] **Step 1: Add the build step first, so its failure can be seen**

In `build.zig`, replace:

```zig
orelse false;
```

with:

```zig
orelse false;
    const project = b.option([]const u8, "project", "Google Cloud project for test-live");
```

In `build.zig`, replace:

```zig

    const generate_step = 
```

with:

```zig

    const live = b.addExecutable(.{
        .name = "live",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/live.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &test_imports,
        }),
    });
    // The offline suite compiles this program but never runs it.
    test_step.dependOn(&live.step);
    const live_step = b.step("test-live", "Run against the real API (needs -Dproject=<id>)");
    if (project) |id| {
        const run = b.addRunArtifact(live);
        run.addArg(id);
        run.has_side_effects = true;
        live_step.dependOn(&run.step);
    } else {
        live_step.dependOn(&b.addFail("usage: zig build test-live -Dproject=<Google Cloud project ID>").step);
    }

    const generate_step = 
```

- [ ] **Step 2: Check the usage message**

Run:

```bash
zig build test-live
```

Expected: FAIL, and the output contains `usage: zig build test-live -Dproject=`.

- [ ] **Step 3: Check that the program is missing**

Run:

```bash
zig build test-live -Dproject=
```

Expected: FAIL, and the output contains `live.zig`.

- [ ] **Step 4: Write the live test**

`tests/live.zig`:

```zig
//! Exercises the real Secret Manager API: zig build test-live -Dproject=<id>

const std = @import("std");
const auth = @import("google_cloud_auth");
const gax = @import("google_cloud_gax");
const secretmanager = @import("google_cloud_secretmanager_v1");

const payload = "hello from google-cloud-zig";

pub fn main(init: std.process.Init) !u8 {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 2 or args[1].len == 0) {
        std.debug.print("usage: zig build test-live -Dproject=<Google Cloud project ID>\n", .{});
        return 2;
    }

    var auth_diagnostics: auth.Diagnostics = .{};
    var adc = auth.ApplicationDefault.init(init.gpa, init.io, init.environ_map, .{ .diagnostics = &auth_diagnostics }) catch |err| {
        std.debug.print("credentials: {t}: {s}\n", .{ err, auth_diagnostics.message() });
        return 1;
    };
    defer adc.deinit();
    var client = try secretmanager.SecretManagerService.init(.{
        .gpa = init.gpa,
        .io = init.io,
        .credentials = adc.credentials(),
    });
    defer client.deinit();

    var diagnostics: gax.Diagnostics = .init(init.gpa);
    defer diagnostics.deinit();
    run(init, &client, args[1], &diagnostics) catch |err| {
        std.debug.print("FAILED: {t}: {s}\n", .{ err, diagnostics.message });
        return 1;
    };
    std.debug.print("live test passed\n", .{});
    return 0;
}

fn run(init: std.process.Init, client: *secretmanager.SecretManagerService, project: []const u8, diagnostics: *gax.Diagnostics) !void {
    const arena = init.arena.allocator();
    const options: gax.CallOptions = .{ .diagnostics = diagnostics };
    var random: [8]u8 = undefined;
    init.io.random(&random);
    const secret_id = try std.fmt.allocPrint(arena, "zig-live-{x:0>16}", .{std.mem.readInt(u64, &random, .little)});
    const parent = try std.fmt.allocPrint(arena, "projects/{s}", .{project});
    const name = try std.fmt.allocPrint(arena, "{s}/secrets/{s}", .{ parent, secret_id });

    std.debug.print("1. a 1 ms time limit expires\n", .{});
    if (client.getSecret(.{ .name = name }, .{ .timeout = .fromMilliseconds(1) })) |response| {
        var unexpected = response;
        unexpected.deinit();
        return error.TimeLimitIgnored;
    } else |err| if (err != error.DeadlineExceeded) return err;

    std.debug.print("2. create {s}\n", .{name});
    // Registered first, because a create that fails here may still have
    // succeeded on the server.
    var deleted = false;
    defer if (!deleted) client.deleteSecret(.{ .name = name }, .{}) catch |err| if (err != error.NotFound) {
        std.debug.print("could not delete {s} ({t}); if it exists, it expires within an hour\n", .{ name, err });
    };
    var created = try client.createSecret(.{
        .parent = parent,
        .secret_id = secret_id,
        .secret = .{
            .replication = .{ .replication = .{ .automatic = .{} } },
            // Deletes the secret even if this program is interrupted.
            .expiration = .{ .ttl = .fromSeconds(3600) },
        },
    }, options);
    defer created.deinit();

    std.debug.print("3. add and access a version\n", .{});
    var version = try client.addSecretVersion(.{ .parent = name, .payload = .{ .data = payload } }, options);
    defer version.deinit();
    if (version.value.state != .enabled) return error.UnexpectedState;
    const latest = try std.fmt.allocPrint(arena, "{s}/versions/latest", .{name});
    var accessed = try client.accessSecretVersion(.{ .name = latest }, options);
    defer accessed.deinit();
    const data = (accessed.value.payload orelse return error.MissingPayload).data;
    if (!std.mem.eql(u8, data, payload)) return error.WrongPayload;

    std.debug.print("4. find it by listing\n", .{});
    var pager = client.listSecretsPager(.{ .parent = parent, .page_size = 100 }, options);
    defer pager.deinit();
    while (try pager.nextItem()) |secret| {
        if (std.mem.endsWith(u8, secret.name, secret_id)) break;
    } else return error.NotListed;

    std.debug.print("5. update its labels\n", .{});
    var updated = try client.updateSecret(.{
        .secret = .{ .name = name, .labels = .{ .entries = &.{.{ .key = "created-by", .value = "zig-live-test" }} } },
        .update_mask = .{ .paths = &.{"labels"} },
    }, options);
    defer updated.deinit();
    const label = updated.value.labels.get("created-by") orelse return error.LabelMissing;
    if (!std.mem.eql(u8, label, "zig-live-test")) return error.WrongLabel;

    std.debug.print("6. delete it\n", .{});
    try client.deleteSecret(.{ .name = name }, options);
    deleted = true;
    if (client.getSecret(.{ .name = name }, options)) |response| {
        var unexpected = response;
        unexpected.deinit();
        return error.StillExists;
    } else |err| if (err != error.NotFound) return err;
}
```

- [ ] **Step 5: Check that it compiles and rejects an empty project**

Run:

```bash
zig build test-live -Dproject=
```

Expected: FAIL, and the output contains `usage: zig build test-live`.

- [ ] **Step 6: Check that the offline suite compiles it**

Run:

```bash
zig build test --summary all
```

Expected: PASS, and the output contains `compile exe live`.

- [ ] **Step 7: Commit**

```bash
git add build.zig tests
git commit -m "Add live Secret Manager test"
```

- [ ] **Step 8: Run it against a real project (maintainer only)**

Run:

```bash
zig build test-live -Dproject=<PROJECT_ID>
```

Expected: `live test passed`. This creates and deletes one secret in a real project, using the maintainer's own `gcloud` login. Ask the maintainer for the project ID and for permission to run it; never guess one. If it cannot be run now, report that R22 is still unverified.

### Task 12: Continuous integration

**Implements:** R1, R21, R23

**Files:**
- Create: `.github/workflows/ci.yml`

**Interfaces:**
- Consumes: the `test` and `generate` steps
- Produces:
  - The workflow `.github/workflows/ci.yml`.

- [ ] **Step 1: Write the workflow**

`.github/workflows/ci.yml`:

```yaml
name: CI

on:
  push:
    branches: [main]
  pull_request:

permissions:
  contents: read

jobs:
  test:
    strategy:
      fail-fast: false
      matrix:
        include:
          - os: ubuntu-latest
            zig: zig-x86_64-linux-0.17.1
            zig_sha256: 3581863e3cbcfd0fce0efc682ce7e9e93da96668a977791d356a26d2a7e9b17a
            protoc: protoc-36.0-linux-x86_64
            protoc_sha256: bc8211ce760bd43ee21ddc145d6d9dbaeeabae205267a79d9054a240e367d4b4
          - os: macos-latest
            zig: zig-aarch64-macos-0.17.1
            zig_sha256: 75f1bc7a1e9852f17ec9a0c1895f767c4ec56d46bc8a834920eece1d0359dd8d
            protoc: protoc-36.0-osx-aarch_64
            protoc_sha256: b6bc4afdcb880124bf342851d05155b6e3d9b6e661236d87b9c614250d26ae00
    runs-on: ${{ matrix.os }}
    steps:
      - uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1

      - name: Install Zig and protoc
        run: |
          mkdir -p "$RUNNER_TEMP/tools/protoc"
          cd "$RUNNER_TEMP/tools"
          curl -sSfLO "https://ziglang.org/download/0.17.1/${{ matrix.zig }}.tar.xz"
          curl -sSfLO "https://github.com/protocolbuffers/protobuf/releases/download/v36.0/${{ matrix.protoc }}.zip"
          echo "${{ matrix.zig_sha256 }}  ${{ matrix.zig }}.tar.xz" | shasum -a 256 -c
          echo "${{ matrix.protoc_sha256 }}  ${{ matrix.protoc }}.zip" | shasum -a 256 -c
          tar -xJf "${{ matrix.zig }}.tar.xz"
          unzip -q "${{ matrix.protoc }}.zip" -d protoc
          echo "$RUNNER_TEMP/tools/${{ matrix.zig }}" >> "$GITHUB_PATH"
          echo "$RUNNER_TEMP/tools/protoc/bin" >> "$GITHUB_PATH"

      - name: Check formatting
        run: zig fmt --check build.zig src tools tests

      - name: Build and test without fetching googleapis
        env:
          ZIG_GLOBAL_CACHE_DIR: ${{ runner.temp }}/empty-zig-cache
        run: |
          zig build test --summary all
          test ! -e zig-pkg
          test -z "$(ls "$ZIG_GLOBAL_CACHE_DIR/p" 2>/dev/null)"

      - name: Cache the googleapis package
        uses: actions/cache@55cc8345863c7cc4c66a329aec7e433d2d1c52a9 # v6.1.0
        with:
          path: ~/.cache/zig-regenerate/p
          key: googleapis-${{ runner.os }}-${{ hashFiles('build.zig.zon') }}

      - name: Check that the generated code is current
        run: |
          export ZIG_GLOBAL_CACHE_DIR="$HOME/.cache/zig-regenerate"
          for run in 1 2; do
            rm -rf src/generated .zig-cache
            zig build generate -Dregenerate
            git status --porcelain -- src/generated
            test -z "$(git status --porcelain -- src/generated)"
          done
```

- [ ] **Step 2: Run the formatting check locally**

Run:

```bash
zig fmt --check build.zig src tools tests
```

Expected: PASS.

- [ ] **Step 3: Check locally that tests do not fetch googleapis**

Run:

```bash
rm -rf zig-pkg
export ZIG_GLOBAL_CACHE_DIR="$(mktemp -d)"
zig build test --summary all && test ! -e zig-pkg && test -z "$(ls "$ZIG_GLOBAL_CACHE_DIR/p" 2>/dev/null)" && echo "no packages fetched"
unset ZIG_GLOBAL_CACHE_DIR
```

Expected: PASS, and the output contains `no packages fetched`.

- [ ] **Step 4: Check locally that regenerating changes nothing**

Run:

```bash
for run in 1 2; do
  rm -rf src/generated .zig-cache
  zig build generate -Dregenerate
  test -z "$(git status --porcelain -- src/generated)" && echo "run $run: unchanged"
done
```

Expected: PASS, and the output contains `run 2: unchanged`.

- [ ] **Step 5: Commit**

```bash
git add .github
git commit -m "Add CI for Linux and macOS"
```

- [ ] **Step 6: Confirm that CI passes**

Run:

```bash
gh pr checks --watch
```

Expected: both `test` jobs passing. CI only runs after the branch is pushed and a pull request is open, and pushing needs the maintainer's approval. Until then, report R23 as verified locally on macOS only.
