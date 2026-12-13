# Long-Running Operations Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use orchestration:sdd (recommended), orchestration:sdd-slim (mechanical low-risk work), or orchestration:exec-plan (separate session) to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Let generated clients start, check, wait for and resume `google.longrunning.Operation` work with typed results, and prove it with a Cloud Workflows client.

**Architecture:** A generic `gax.Operation(Result, Metadata, get_method)` holds the latest state of one operation and checks it through the existing `Transport`. The generator reads each method's result and metadata types from `google.longrunning.operation_info` and the address for checks from the service's YAML file, and writes one-line functions that return a `gax.Operation`.

**Tech Stack:** Zig 0.17.1 standard library, `protoc` 36.0 (regeneration only).

**Spec:** `docs/orchestration/specs/2026-12-13-long-running-operations-design.md`

## Global Constraints

- Zig exactly 0.17.1; no third-party packages; no libc requirement.
- googleapis pinned to commit `b958589b4265234f5052c120077ca729f9e372e7`; `protoc` 36.0 only for regeneration.
- Supported platforms: Linux and macOS, on x86_64 and aarch64.
- Dependency direction: generated → gax → auth → wkt. gax must not import `google_rpc` or any other generated module.
- The existing public API does not change. `src/generated/` files for Secret Manager, Cloud Scheduler, IAM, RPC and type stay byte-identical.
- `build.zig` must not `@import` anything under `tools/` or `tests/`, which are not in the package's `.paths`.
- Request and response bodies are never logged or placed in diagnostics. A failed operation's `error.message` and `error.details` may go in diagnostics, like those of a failed call.
- The library never creates threads or an `Io` instance.
- New module name: `google_cloud_workflows_v1`.

## Spec Coverage

| Requirement | Task(s) |
|---|---|
| R1: methods return a typed operation; its types are generated | Tasks 2, 4, 5 |
| R2: a function that resumes from a saved name | Tasks 2, 4, 5 |
| R3: address from the service YAML; default settings for checks | Tasks 2, 3, 4 |
| R4: the generator names what it cannot use | Tasks 3, 4 |
| R5: `wait` returns an owned, typed result, or nothing | Task 2 |
| R6: no time limit by default | Task 2 |
| R7: an optional time limit ends only the wait | Task 2 |
| R8: pauses between checks | Task 2 |
| R9: a failed operation gives its error and details | Tasks 1, 2 |
| R10: a failed check leaves the operation usable | Task 2 |
| R11: `poll` and `metadata` | Task 2 |
| R12: cancellation, also with an allocator that loses it | Tasks 1, 2 |
| R13: unusable replies | Task 2 |
| R14: the Workflows client | Task 5 |
| R15: `test-live-workflows` | Task 6 |
| R16: README | Task 7 |

## Notes for Implementers

- Run every command from the repository root. Check that `zig version` prints `0.17.1` and `protoc --version` prints `libprotoc 36.0` before starting.
- Zig 0.17.1's standard library differs from most published examples. When unsure, read the source under the `std_dir` that `zig env` prints.
- "Create" blocks hold a whole file. "Patch" blocks are unified diffs: save one to a file outside the repository and run `git apply <file>`, or make the same edit by hand. They apply in this order to the branch's current state. The `index` lines can be ignored.
- The code was compiled and run in this order on macOS (aarch64) before the plan was written, and the suites that changed also ran on Linux (aarch64).
- Zig leaves cached suites out of its totals, so compare the line for the named suite, not the total at the top.
- `.gitignore` has an uncommitted edit that belongs to the maintainer. Never stage it: add files by name, never with `git add -A` or `git add .`.
- Never run a `test-live` step with `-Dproject`, and do not push. The maintainer does both.
- `zig build ... -Dregenerate` needs googleapis, about 170 MB, which is already unpacked in the git-ignored `zig-pkg/`. In a new worktree it is downloaded again.

---

### Task 1: Diagnostics that do not lose cancellations, and status numbers

**Implements:** R9 (status numbers), R12 (diagnostics)

In Debug builds, the default allocator can drop a task's pending cancellation while it allocates or frees (see the header of `src/auth/cancel_safe.zig`). The transport writes the caller's `Diagnostics` after every failed attempt, with the caller's allocator. A wait without a time limit must not lose a cancellation there.

**Files:**
- Modify: `src/gax/errors.zig` — add `Code.fromNumber` and `Reporter`
- Modify: `src/gax/Transport.zig` — `call` and `execute`
- Test: `src/gax/errors_test.zig`, `tests/transport_test.zig`

**Interfaces:**
- Consumes: `Diagnostics.reset(d: *Diagnostics) void`, `Diagnostics.clear(d: *Diagnostics, http_status: ?u16) void`, `Diagnostics.record(d: *Diagnostics, failure: Failure) void`; `Io.swapCancelProtection`.
- Produces, in `src/gax/errors.zig`:
  - `Code.fromNumber(number: i32) Code`
  - `Reporter{ io: Io, diagnostics: ?*Diagnostics }` with `reset(r) void`, `clear(r, http_status: ?u16) void` and `record(r, failure: Failure) void`. Each does nothing without diagnostics. It is not exported from `root.zig`.

- [ ] **Step 1: Write the failing tests**

Patch `src/gax/errors_test.zig`:

```diff
diff --git a/src/gax/errors_test.zig b/src/gax/errors_test.zig
index 0f3ec4c..e94702c 100644
--- a/src/gax/errors_test.zig
+++ b/src/gax/errors_test.zig
@@ -38,6 +38,14 @@ test "HTTP statuses map to codes" {
     for (cases) |case| try testing.expectEqual(case[1], Code.fromHttpStatus(case[0]));
 }
 
+test "status numbers map to codes" {
+    try testing.expectEqual(Code.cancelled, Code.fromNumber(1));
+    try testing.expectEqual(Code.not_found, Code.fromNumber(5));
+    try testing.expectEqual(Code.already_exists, Code.fromNumber(6));
+    try testing.expectEqual(Code.unauthenticated, Code.fromNumber(16));
+    for ([_]i32{ -1, 0, 17, 99 }) |number| try testing.expectEqual(Code.unknown, Code.fromNumber(number));
+}
+
 test "Failure prefers the named status and falls back to the HTTP status" {
     var arena: std.heap.ArenaAllocator = .init(testing.allocator);
     defer arena.deinit();
```

Patch `tests/transport_test.zig`:

```diff
diff --git a/tests/transport_test.zig b/tests/transport_test.zig
index 4164772..e45ad45 100644
--- a/tests/transport_test.zig
+++ b/tests/transport_test.zig
@@ -459,3 +459,79 @@ test "a time limit holds when the allocator loses cancellations" {
         try testing.expect(start.durationTo(Io.Clock.awake.now(io)).toSeconds() < 5);
     }
 }
+
+/// Loses a cancellation that arrives during one chosen operation.
+const PausingAllocator = struct {
+    /// Counts down to the operation to pause in; null never pauses.
+    remaining: ?usize = null,
+    paused: Io.Event = .unset,
+
+    fn allocator(p: *PausingAllocator) Allocator {
+        return .{ .ptr = p, .vtable = &.{ .alloc = alloc, .resize = Allocator.noResize, .remap = Allocator.noRemap, .free = free } };
+    }
+
+    fn step(p: *PausingAllocator) void {
+        const remaining = p.remaining orelse return;
+        p.remaining = if (remaining > 0) remaining - 1 else null;
+        if (remaining > 0) return;
+        p.paused.set(io);
+        const previous = io.swapCancelProtection(.blocked);
+        io.sleep(.fromMilliseconds(100), .awake) catch unreachable;
+        _ = io.swapCancelProtection(previous);
+        io.checkCancel() catch {};
+    }
+
+    fn alloc(context: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
+        step(@ptrCast(@alignCast(context)));
+        return std.heap.page_allocator.rawAlloc(len, alignment, ret_addr);
+    }
+
+    fn free(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
+        step(@ptrCast(@alignCast(context)));
+        std.heap.page_allocator.rawFree(memory, alignment, ret_addr);
+    }
+};
+
+/// Returns early only if a call fails.
+fn callRepeatedly(transport: *gax.Transport, diagnostics: *gax.Diagnostics) gax.Error!void {
+    for (0..100) |_| {
+        var response = try transport.call(Reply, get, request, .{ .retry = fast_retry, .diagnostics = diagnostics });
+        response.deinit();
+    }
+}
+
+test "a cancellation that arrives while diagnostics are written is kept" {
+    const Server = struct {
+        /// Alternates between "busy", with ever longer messages, and success.
+        fn handle(_: ?*anyopaque, arena: Allocator, index: usize, _: fake.Recorded) anyerror!fake.Reply {
+            if (index % 2 == 1) return .{};
+            const message = try arena.alloc(u8, 5000 * (index + 1));
+            @memset(message, 'x');
+            return .{
+                .status = .service_unavailable,
+                .body = try std.fmt.allocPrint(arena, "{{\"error\":{{\"message\":\"{s}\",\"details\":[{{\"a\":\"{s}\"}}]}}}}", .{ message, message }),
+            };
+        }
+    };
+    for (0..12) |i| {
+        const server = try fake.FakeServer.create(gpa, io, null, Server.handle);
+        defer server.destroy();
+        var transport: gax.Transport = try .init(.{
+            .gpa = gpa,
+            .io = io,
+            .credentials = auth.anonymous,
+            .endpoint = try server.url(""),
+        }, "https://unused.example.com");
+        defer transport.deinit();
+        var pausing: PausingAllocator = .{};
+        var diagnostics: gax.Diagnostics = .init(pausing.allocator());
+        defer diagnostics.deinit();
+        // Gives the first reset something to free.
+        for (0..2) |_| _ = try diagnostics.arena.allocator().alloc(u8, 20_000);
+
+        pausing.remaining = i;
+        var task = try io.concurrent(callRepeatedly, .{ &transport, &diagnostics });
+        pausing.paused.waitUncancelable(io);
+        try testing.expectError(error.Canceled, task.cancel(io));
+    }
+}
```

- [ ] **Step 2: Run the tests to verify they fail**

Run: `zig build test --summary all`
Expected: the `gax` suite does not compile, with `enum 'errors.Code' has no member named 'fromNumber'`. The `transport` suite reports `22 pass, 1 fail`: `a cancellation that arrives while diagnostics are written is kept` fails with `expected error.Canceled, found void`.

- [ ] **Step 3: Implement**

Patch `src/gax/Transport.zig`:

```diff
diff --git a/src/gax/Transport.zig b/src/gax/Transport.zig
index 4308566..89907cf 100644
--- a/src/gax/Transport.zig
+++ b/src/gax/Transport.zig
@@ -76,7 +76,8 @@ pub fn call(t: *Transport, comptime T: type, comptime method: Method, request: a
     const value = wkt.json.decode(T, arena.allocator(), success.body) catch |err| switch (err) {
         error.OutOfMemory => |e| return e,
         error.InvalidProtoJson => {
-            if (options.diagnostics) |d| d.record(.{
+            const report: errors.Reporter = .{ .io = t.http_client.io, .diagnostics = options.diagnostics };
+            report.record(.{
                 .code = .internal,
                 .http_status = success.http_status,
                 .message = "the response is not valid ProtoJSON for " ++ method.name,
@@ -113,12 +114,13 @@ fn execute(t: *Transport, arena: Allocator, comptime method: Method, request: an
     const timeout = options.timeout orelse t.timeout orelse method.timeout;
     const retry = options.retry orelse t.retry orelse method.retry;
     const deadline: Io.Clock.Timestamp = .fromNow(io, .{ .raw = timeout, .clock = .awake });
-    if (options.diagnostics) |d| d.reset();
+    const report: errors.Reporter = .{ .io = io, .diagnostics = options.diagnostics };
+    report.reset();
 
     const bound = switch (try bind(arena, method, t.endpoint, request)) {
         .bound => |bound| bound,
         .invalid => |message| {
-            if (options.diagnostics) |d| d.record(.{ .code = .invalid_argument, .message = message });
+            report.record(.{ .code = .invalid_argument, .message = message });
             return error.InvalidRequest;
         },
     };
@@ -130,24 +132,24 @@ fn execute(t: *Transport, arena: Allocator, comptime method: Method, request: an
             t, arena, method.http_method, bound.url, bound.body,
         }) catch |err| switch (err) {
             error.Timeout => {
-                if (options.diagnostics) |d| d.record(.{ .code = .deadline_exceeded, .message = "the call exceeded its time limit" });
+                report.record(.{ .code = .deadline_exceeded, .message = "the call exceeded its time limit" });
                 return error.DeadlineExceeded;
             },
             error.ConcurrencyUnavailable, error.Canceled => |e| return e,
         };
         const failure = switch (outcome) {
             .success => |success| {
-                if (options.diagnostics) |d| d.clear(success.http_status);
+                report.clear(success.http_status);
                 return success;
             },
             .too_large => |http_status| {
-                if (options.diagnostics) |d| d.record(.{ .code = .internal, .http_status = http_status, .message = "the response is larger than 64 MiB" });
+                report.record(.{ .code = .internal, .http_status = http_status, .message = "the response is larger than 64 MiB" });
                 return error.ResponseTooLarge;
             },
             .fatal => |err| return err,
             .failure => |failure| failure,
         };
-        if (options.diagnostics) |d| d.record(failure);
+        report.record(failure);
         if (attempt >= retry.max_attempts or !retry.allows(failure.code)) return failure.code.toError();
         const wait = retry.backoff(attempt, randomFraction(io));
         if (wait.nanoseconds >= deadline.durationFromNow(io).raw.nanoseconds) return failure.code.toError();
```

Patch `src/gax/errors.zig`:

```diff
diff --git a/src/gax/errors.zig b/src/gax/errors.zig
index fc113e3..e101736 100644
--- a/src/gax/errors.zig
+++ b/src/gax/errors.zig
@@ -1,6 +1,7 @@
 const std = @import("std");
 const wkt = @import("google_cloud_wkt");
 const Allocator = std.mem.Allocator;
+const Io = std.Io;
 
 /// Everything a client call can return.
 pub const Error = error{
@@ -84,6 +85,13 @@ pub const Code = enum {
         return null;
     }
 
+    /// The code that google.rpc.Status gives as "number".
+    pub fn fromNumber(number: i32) Code {
+        // The fields are declared in the order of their numbers, from 1.
+        const count = @typeInfo(Code).@"enum".field_names.len;
+        return if (number >= 1 and number <= count) @fromBackingInt(@intCast(number - 1)) else .unknown;
+    }
+
     /// The code for a response that does not name one.
     pub fn fromHttpStatus(status: u16) Code {
         return switch (status) {
@@ -176,3 +184,32 @@ pub const Diagnostics = struct {
         d.details = details;
     }
 };
+
+/// Updates the caller's diagnostics, if there are any. Their memory comes from
+/// the caller's allocator, which can lose a cancellation that arrives while it
+/// works (see cancel_safe.zig), so every update is protected from that.
+pub const Reporter = struct {
+    io: Io,
+    diagnostics: ?*Diagnostics,
+
+    pub fn reset(r: Reporter) void {
+        const d = r.diagnostics orelse return;
+        const previous = r.io.swapCancelProtection(.blocked);
+        defer _ = r.io.swapCancelProtection(previous);
+        d.reset();
+    }
+
+    pub fn clear(r: Reporter, http_status: ?u16) void {
+        const d = r.diagnostics orelse return;
+        const previous = r.io.swapCancelProtection(.blocked);
+        defer _ = r.io.swapCancelProtection(previous);
+        d.clear(http_status);
+    }
+
+    pub fn record(r: Reporter, failure: Failure) void {
+        const d = r.diagnostics orelse return;
+        const previous = r.io.swapCancelProtection(.blocked);
+        defer _ = r.io.swapCancelProtection(previous);
+        d.record(failure);
+    }
+};
```

- [ ] **Step 4: Run the tests to verify they pass**

Run: `zig build test --summary all`
Expected: all steps succeed; `gax` 22 pass, `transport` 23 pass.

- [ ] **Step 5: Commit**

```bash
git add src/gax/errors.zig src/gax/errors_test.zig src/gax/Transport.zig tests/transport_test.zig
git commit -m "Keep cancellations that arrive while diagnostics are written"
```

---

### Task 2: `gax.Operation`

**Implements:** R1, R2, R3 (client overrides), R5 to R13

**Files:**
- Create: `src/gax/operation.zig`
- Modify: `src/gax/root.zig` — export `Operation` and `WaitOptions`
- Modify: `build.zig` — `test_imports` and the list of test names
- Test: `src/gax/operation_test.zig`, `tests/operation_test.zig`

**Interfaces:**
- Consumes: `errors.Reporter` and `errors.Code.fromNumber` from Task 1; `Transport.call(t: *Transport, comptime T: type, comptime method: Method, request: anytype, options: CallOptions) Error!Response(T)`; the `Transport` fields `gpa: Allocator`, `safe: *auth.internal.CancelSafeAllocator`, `timeout: ?Io.Duration` and `http_client.io`; `wkt.json.decode(comptime T: type, arena: Allocator, text: []const u8) DecodeError!T`; `wkt.Any{ json: []const u8 }`; `Response(T){ value: T, arena: std.heap.ArenaAllocator }`.
- Produces:
  - `gax.Operation(comptime Result: type, comptime Metadata: type, comptime get_method: Method) type` with the fields `name: []const u8` and `metadata: ?Metadata`, and the functions
    - `start(transport: *Transport, comptime method: Method, request: anytype, options: CallOptions) Error!Self`
    - `fromName(transport: *Transport, name: []const u8) Allocator.Error!Self`
    - `poll(operation: *Self, options: CallOptions) Error!bool`
    - `wait(operation: *Self, options: WaitOptions)`, which returns `Error!void` if `Result` is `wkt.Empty`, else `Error!Response(Result)`
    - `deinit(operation: *Self) void`
  - `gax.WaitOptions{ timeout: ?Io.Duration = null, initial_interval: Io.Duration, max_interval: Io.Duration, diagnostics: ?*Diagnostics = null }`
  - The test import `google_cloud_wkt` in `build.zig`.

- [ ] **Step 1: Write the failing tests**

Patch `build.zig`:

```diff
diff --git a/build.zig b/build.zig
index 0a9348b..376dffa 100644
--- a/build.zig
+++ b/build.zig
@@ -103,6 +103,7 @@ pub fn build(b: *std.Build) !void {
         .{ .name = "google_cloud_gax", .module = gax },
         .{ .name = "google_cloud_scheduler_v1", .module = b.modules.get("google_cloud_scheduler_v1").? },
         .{ .name = "google_cloud_secretmanager_v1", .module = b.modules.get("google_cloud_secretmanager_v1").? },
+        .{ .name = "google_cloud_wkt", .module = wkt },
         .{ .name = "google_iam_v1", .module = b.modules.get("google_iam_v1").? },
         .{ .name = "fake_server", .module = b.createModule(.{
             .root_source_file = b.path("tests/support/fake_server.zig"),
@@ -119,7 +120,7 @@ pub fn build(b: *std.Build) !void {
     const test_step = b.step("test", "Run all offline tests");
     addTest(b, test_step, "wkt", wkt);
     addTest(b, test_step, "gax", gax);
-    for ([_][]const u8{ "connect", "http", "token", "adc", "transport", "scheduler", "secret_manager" }) |name| {
+    for ([_][]const u8{ "connect", "http", "token", "adc", "transport", "operation", "scheduler", "secret_manager" }) |name| {
         addTest(b, test_step, name, b.createModule(.{
             .root_source_file = b.path(b.fmt("tests/{s}_test.zig", .{name})),
             .target = target,
```

Create `src/gax/operation_test.zig`:

```zig
const std = @import("std");
const operation = @import("operation.zig");
const testing = std.testing;

test "the pauses between checks grow by half up to the maximum" {
    const options: operation.WaitOptions = .{};
    var interval = operation.firstInterval(options);
    const milliseconds = [_]i64{ 1000, 1500, 2250, 3375, 5062, 7593, 11390, 17085, 20000, 20000 };
    for (milliseconds) |expected| {
        try testing.expectEqual(expected, interval.toMilliseconds());
        interval = operation.nextInterval(interval, options);
    }
}

test "the first pause is never longer than the maximum" {
    const interval = operation.firstInterval(.{ .initial_interval = .fromSeconds(5), .max_interval = .fromSeconds(2) });
    try testing.expectEqual(2, interval.toSeconds());
}
```

Patch `src/gax/root.zig`:

```diff
diff --git a/src/gax/root.zig b/src/gax/root.zig
index 089df8b..afcddcf 100644
--- a/src/gax/root.zig
+++ b/src/gax/root.zig
@@ -21,4 +21,5 @@ test {
     _ = @import("errors_test.zig");
     _ = @import("options_test.zig");
     _ = @import("binding_test.zig");
+    _ = @import("operation_test.zig");
 }
```

Create `tests/operation_test.zig`:

```zig
const std = @import("std");
const auth = @import("google_cloud_auth");
const gax = @import("google_cloud_gax");
const wkt = @import("google_cloud_wkt");
const fake = @import("fake_server");
const lossy = @import("lossy_allocator");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const gpa = testing.allocator;
const io = testing.io;

const Book = struct { title: []const u8 = "", pages: i32 = 0 };
const Progress = struct { percent: i32 = 0 };
const Request = struct { name: []const u8 = "" };

const create: gax.Method = .{
    .name = "CreateBook",
    .http_method = .POST,
    .bindings = &.{.{ .path = "/v1/books", .body = .all }},
    .timeout = .fromSeconds(60),
};
const get_operation: gax.Method = .{
    .name = "GetOperation",
    .http_method = .GET,
    .bindings = &.{.{ .path = "/v1/{name=operations/*}" }},
    .timeout = .fromSeconds(10),
    .retry = fast_retry,
};
const fast_retry: gax.RetryPolicy = .{
    .max_attempts = 5,
    .initial_backoff = .fromMilliseconds(1),
    .max_backoff = .fromMilliseconds(2),
    .retryable = &.{.unavailable},
};

const BookOperation = gax.Operation(Book, Progress, get_operation);
const EmptyOperation = gax.Operation(wkt.Empty, Progress, get_operation);

const fast: gax.WaitOptions = .{ .initial_interval = .fromMilliseconds(1), .max_interval = .fromMilliseconds(5) };

const running = "{\"name\":\"operations/a\",\"metadata\":{\"@type\":\"type.googleapis.com/a.Progress\",\"percent\":10}}";
const done = "{\"name\":\"operations/a\",\"metadata\":{\"@type\":\"type.googleapis.com/a.Progress\",\"percent\":100},\"done\":true," ++
    "\"response\":{\"@type\":\"type.googleapis.com/a.Book\",\"title\":\"Zig\",\"pages\":7}}";
const failed = "{\"name\":\"operations/a\",\"done\":true,\"error\":{\"code\":6,\"message\":\"it exists\"," ++
    "\"details\":[{\"@type\":\"type.googleapis.com/google.rpc.ErrorInfo\",\"reason\":\"TAKEN\"}]}}";

/// A server that gives the replies in order and then repeats the last one.
const Fixture = struct {
    script: *Script,
    server: *fake.FakeServer,
    transport: gax.Transport,
    diagnostics: gax.Diagnostics,

    const Script = struct { mutex: Io.Mutex = .init, replies: []const fake.Reply, start: usize = 0 };

    fn init(replies: []const fake.Reply, retry: ?gax.RetryPolicy) !Fixture {
        const script = try gpa.create(Script);
        errdefer gpa.destroy(script);
        script.* = .{ .replies = replies };
        const server = try fake.FakeServer.create(gpa, io, script, handle);
        errdefer server.destroy();
        return .{
            .script = script,
            .server = server,
            .transport = try .init(.{
                .gpa = gpa,
                .io = io,
                .credentials = auth.anonymous,
                .endpoint = try server.url(""),
                .retry = retry,
            }, "https://unused.example.com"),
            .diagnostics = .init(gpa),
        };
    }

    fn deinit(f: *Fixture) void {
        f.diagnostics.deinit();
        f.transport.deinit();
        f.server.destroy();
        gpa.destroy(f.script);
    }

    /// Makes the server give "replies" from the next request on.
    fn replace(f: *Fixture, replies: []const fake.Reply) void {
        f.script.mutex.lockUncancelable(io);
        defer f.script.mutex.unlock(io);
        f.script.start = f.server.requestCount();
        f.script.replies = replies;
    }

    fn handle(context: ?*anyopaque, _: Allocator, index: usize, _: fake.Recorded) anyerror!fake.Reply {
        const script: *Script = @ptrCast(@alignCast(context));
        script.mutex.lockUncancelable(io);
        defer script.mutex.unlock(io);
        return script.replies[@min(index - script.start, script.replies.len - 1)];
    }

    fn start(f: *Fixture) !BookOperation {
        return .start(&f.transport, create, Request{ .name = "b" }, .{ .diagnostics = &f.diagnostics });
    }

    fn waitOptions(f: *Fixture) gax.WaitOptions {
        var options = fast;
        options.diagnostics = &f.diagnostics;
        return options;
    }
};

fn expectBook(operation: *BookOperation, options: gax.WaitOptions) !void {
    var book = try operation.wait(options);
    defer book.deinit();
    try testing.expectEqualStrings("Zig", book.value.title);
    try testing.expectEqual(7, book.value.pages);
}

test "wait checks until the operation is done and returns the typed result" {
    var f: Fixture = try .init(&.{
        .{ .body = running }, .{ .body = running }, .{ .body = running }, .{ .body = running },
        .{ .body = running }, .{ .body = running }, .{ .body = done },
    }, null);
    defer f.deinit();
    var operation = try f.start();
    defer operation.deinit();
    try testing.expectEqualStrings("operations/a", operation.name);
    try testing.expectEqual(10, operation.metadata.?.percent);

    try expectBook(&operation, fast);
    try testing.expectEqual(100, operation.metadata.?.percent);
    try testing.expectEqual(7, f.server.requestCount());
    const sent = f.server.request(1);
    try testing.expectEqual(.GET, sent.method);
    try testing.expectEqualStrings("/v1/operations/a?%24alt=json%3Benum-encoding%3Dint", sent.target);

    // Waiting again decodes another copy without asking the server.
    try expectBook(&operation, fast);
    try testing.expectEqual(7, f.server.requestCount());
}

test "an operation that is done when it starts needs no check" {
    var f: Fixture = try .init(&.{.{ .body = done }}, null);
    defer f.deinit();
    var operation = try f.start();
    defer operation.deinit();
    try testing.expect(try operation.poll(.{}));
    try expectBook(&operation, .{});
    try testing.expectEqual(1, f.server.requestCount());
}

test "an operation made from its name is checked at once" {
    var f: Fixture = try .init(&.{.{ .body = done }}, null);
    defer f.deinit();
    var name = "operations/a".*;
    var operation: BookOperation = try .fromName(&f.transport, &name);
    defer operation.deinit();
    // The name was copied.
    name[0] = 'x';
    try testing.expectEqual(null, operation.metadata);
    try testing.expectEqual(0, f.server.requestCount());
    // The default first pause would be a second.
    const before = Io.Clock.awake.now(io);
    try expectBook(&operation, .{});
    try testing.expect(before.durationTo(Io.Clock.awake.now(io)).toMilliseconds() < 900);
    try testing.expectEqual(1, f.server.requestCount());
}

test "a name that does not fit the address is error.InvalidRequest" {
    var f: Fixture = try .init(&.{.{ .body = done }}, null);
    defer f.deinit();
    var operation: BookOperation = try .fromName(&f.transport, "books/a");
    defer operation.deinit();
    try testing.expectError(error.InvalidRequest, operation.wait(fast));
    try testing.expectEqual(0, f.server.requestCount());
}

test "the result outlives the operation and the transport" {
    var f: Fixture = try .init(&.{.{ .body = done }}, null);
    var book = book: {
        defer f.deinit();
        var operation = try f.start();
        defer operation.deinit();
        break :book try operation.wait(fast);
    };
    defer book.deinit();
    try testing.expectEqualStrings("Zig", book.value.title);
}

test "an operation without a result waits for nothing" {
    for ([_][]const u8{
        "{\"name\":\"operations/a\",\"done\":true}",
        "{\"name\":\"operations/a\",\"done\":true,\"response\":{\"@type\":\"type.googleapis.com/google.protobuf.Empty\",\"value\":{}}}",
    }) |body| {
        var f: Fixture = try .init(&.{ .{ .body = running }, .{ .body = body } }, null);
        defer f.deinit();
        var operation: EmptyOperation = try .start(&f.transport, create, Request{}, .{});
        defer operation.deinit();
        const result: void = try operation.wait(fast);
        _ = result;
        // No metadata came with the last reply.
        try testing.expectEqual(null, operation.metadata);
    }
}

test "poll checks once and keeps the latest metadata" {
    var f: Fixture = try .init(&.{
        .{ .body = running },
        .{ .body = "{\"name\":\"operations/other\",\"metadata\":{\"percent\":50}}" },
        .{ .body = done },
    }, null);
    defer f.deinit();
    var operation = try f.start();
    defer operation.deinit();
    try testing.expect(!try operation.poll(.{}));
    try testing.expectEqual(50, operation.metadata.?.percent);
    // Later replies do not change the name.
    try testing.expectEqualStrings("operations/a", operation.name);
    try testing.expect(try operation.poll(.{}));
    try testing.expectEqual(100, operation.metadata.?.percent);
    try testing.expectEqual(3, f.server.requestCount());
}

test "a failed operation gives the error for its code" {
    var f: Fixture = try .init(&.{ .{ .body = running }, .{ .body = failed } }, null);
    defer f.deinit();
    var operation = try f.start();
    defer operation.deinit();
    try testing.expectError(error.AlreadyExists, operation.wait(f.waitOptions()));
    try testing.expectEqualStrings("it exists", f.diagnostics.message);
    try testing.expectEqual(1, f.diagnostics.details.len);
    try testing.expect(std.mem.find(u8, f.diagnostics.details[0].json, "TAKEN") != null);
    try testing.expectEqual(200, f.diagnostics.http_status);

    // The second time there is no check, so there is no HTTP status.
    try testing.expect(try operation.poll(.{}));
    try testing.expectError(error.AlreadyExists, operation.wait(f.waitOptions()));
    try testing.expectEqualStrings("it exists", f.diagnostics.message);
    try testing.expectEqual(null, f.diagnostics.http_status);
    try testing.expectEqual(2, f.server.requestCount());
}

test "a failed operation with an unknown code is error.Unknown" {
    var f: Fixture = try .init(&.{.{ .body = "{\"done\":true,\"error\":{\"code\":99}}" }}, null);
    defer f.deinit();
    var operation = try f.start();
    defer operation.deinit();
    try testing.expectError(error.Unknown, operation.wait(fast));
}

test "replies that break the protocol are error.InvalidResponse" {
    // The operation says it is done, but its result is unusable.
    for ([_][]const u8{
        "{\"name\":\"operations/a\",\"done\":true}",
        "{\"name\":\"operations/a\",\"done\":true,\"response\":{\"pages\":\"many\"}}",
    }) |body| {
        var f: Fixture = try .init(&.{ .{ .body = running }, .{ .body = body } }, null);
        defer f.deinit();
        var operation = try f.start();
        defer operation.deinit();
        try testing.expect(try operation.poll(.{}));
        try testing.expectError(error.InvalidResponse, operation.wait(f.waitOptions()));
        try testing.expect(f.diagnostics.message.len > 0);
    }
    // The check itself is unusable, so the old state stays.
    for ([_][]const u8{ "[]", "{\"done\":true,\"metadata\":{\"percent\":\"half\"}}" }) |body| {
        var f: Fixture = try .init(&.{ .{ .body = running }, .{ .body = body } }, null);
        defer f.deinit();
        var operation = try f.start();
        defer operation.deinit();
        try testing.expectError(error.InvalidResponse, operation.poll(.{ .diagnostics = &f.diagnostics }));
        try testing.expect(f.diagnostics.message.len > 0);
        try testing.expectError(error.InvalidResponse, operation.wait(fast));
        try testing.expectEqual(10, operation.metadata.?.percent);
    }
    // A running operation without a name could never be checked.
    var f: Fixture = try .init(&.{.{ .body = "{}" }}, null);
    defer f.deinit();
    try testing.expectError(error.InvalidResponse, f.start());
    try testing.expectEqualStrings("the started operation has no name", f.diagnostics.message);
}

test "a time limit stops the wait but not the operation" {
    var f: Fixture = try .init(&.{.{ .body = running }}, null);
    defer f.deinit();
    var operation = try f.start();
    defer operation.deinit();
    var options = f.waitOptions();
    options.timeout = .fromMilliseconds(200);
    const before = Io.Clock.awake.now(io);
    try testing.expectError(error.DeadlineExceeded, operation.wait(options));
    const elapsed = before.durationTo(Io.Clock.awake.now(io)).toMilliseconds();
    try testing.expect(elapsed >= 200 and elapsed < 2000);

    // An interval longer than the limit is cut short.
    options.initial_interval = .fromSeconds(20);
    options.max_interval = .fromSeconds(20);
    const again = Io.Clock.awake.now(io);
    try testing.expectError(error.DeadlineExceeded, operation.wait(options));
    try testing.expect(again.durationTo(Io.Clock.awake.now(io)).toMilliseconds() < 2000);
    try testing.expectEqualStrings("the operation is still running", f.diagnostics.message);

    f.replace(&.{.{ .body = done }});
    try expectBook(&operation, fast);
}

test "a time limit also stops a check that is never answered" {
    var f: Fixture = try .init(&.{ .{ .body = running }, .{ .hang = true } }, null);
    defer f.deinit();
    var operation = try f.start();
    defer operation.deinit();
    var options = fast;
    options.timeout = .fromMilliseconds(200);
    const before = Io.Clock.awake.now(io);
    try testing.expectError(error.DeadlineExceeded, operation.wait(options));
    try testing.expect(before.durationTo(Io.Clock.awake.now(io)).toMilliseconds() < 2000);
    f.replace(&.{.{ .body = done }});
    try expectBook(&operation, fast);
}

test "the client's time limit applies to each check" {
    var f: Fixture = try .init(&.{ .{ .body = running }, .{ .hang = true } }, null);
    defer f.deinit();
    var operation = try f.start();
    defer operation.deinit();
    f.transport.timeout = .fromMilliseconds(200);
    const before = Io.Clock.awake.now(io);
    try testing.expectError(error.DeadlineExceeded, operation.wait(fast));
    try testing.expect(before.durationTo(Io.Clock.awake.now(io)).toMilliseconds() < 2000);
}

test "a check that keeps failing ends the wait but not the operation" {
    var f: Fixture = try .init(&.{ .{ .body = running }, .{ .status = .service_unavailable }, .{ .body = done } }, gax.RetryPolicy.none);
    defer f.deinit();
    var operation = try f.start();
    defer operation.deinit();
    try testing.expectError(error.Unavailable, operation.wait(fast));
    try testing.expectEqual(2, f.server.requestCount());
    try expectBook(&operation, fast);
}

test "a check is retried by the method's policy" {
    var f: Fixture = try .init(&.{ .{ .body = running }, .{ .status = .service_unavailable }, .{ .body = done } }, null);
    defer f.deinit();
    var operation = try f.start();
    defer operation.deinit();
    try expectBook(&operation, fast);
    try testing.expectEqual(3, f.server.requestCount());
}

fn waitForBook(operation: *BookOperation, options: gax.WaitOptions) gax.Error!void {
    var book = try operation.wait(options);
    book.deinit();
}

test "cancelling the task stops the wait" {
    const cases = [_]struct { reply: fake.Reply, options: gax.WaitOptions }{
        // Between checks.
        .{ .reply = .{ .body = running }, .options = .{ .initial_interval = .fromSeconds(20) } },
        // During a check.
        .{ .reply = .{ .hang = true }, .options = fast },
    };
    for (cases) |case| {
        var f: Fixture = try .init(&.{ .{ .body = running }, case.reply }, null);
        defer f.deinit();
        var operation = try f.start();
        defer operation.deinit();
        var task = try io.concurrent(waitForBook, .{ &operation, case.options });
        try io.sleep(.fromMilliseconds(100), .awake);
        const before = Io.Clock.awake.now(io);
        try testing.expectError(error.Canceled, task.cancel(io));
        try testing.expect(before.durationTo(Io.Clock.awake.now(io)).toMilliseconds() < 2000);
        f.replace(&.{.{ .body = done }});
        try expectBook(&operation, fast);
    }
}

test "a wait can be cancelled at any moment when the allocator loses cancellations" {
    const Server = struct {
        /// Some checks succeed only when they are retried.
        fn handle(_: ?*anyopaque, _: Allocator, index: usize, _: fake.Recorded) anyerror!fake.Reply {
            if (index % 4 == 2) return .{
                .status = .service_unavailable,
                .body = "{\"error\":{\"message\":\"busy\",\"status\":\"UNAVAILABLE\",\"details\":[{\"@type\":\"a\"}]}}",
            };
            return .{ .body = running };
        }
    };
    const server = try fake.FakeServer.create(gpa, io, null, Server.handle);
    defer server.destroy();
    var threaded: Io.Threaded = .init(lossy.allocator, .{});
    defer threaded.deinit();
    const lossy_io = threaded.io();
    var transport: gax.Transport = try .init(.{
        .gpa = lossy.allocator,
        .io = lossy_io,
        .credentials = auth.anonymous,
        .endpoint = try server.url(""),
    }, "https://unused.example.com");
    defer transport.deinit();

    for (0..20) |i| {
        var diagnostics: gax.Diagnostics = .init(lossy.allocator);
        defer diagnostics.deinit();
        var operation: BookOperation = try .fromName(&transport, "operations/a");
        defer operation.deinit();
        // A lost cancellation ends as error.DeadlineExceeded.
        var task = try lossy_io.concurrent(waitForBook, .{ &operation, gax.WaitOptions{
            .timeout = .fromSeconds(10),
            .initial_interval = .fromMilliseconds(1),
            .max_interval = .fromMilliseconds(1),
            .diagnostics = &diagnostics,
        } });
        try io.sleep(.fromMilliseconds(@intCast(250 + 13 * i)), .awake);
        const before = Io.Clock.awake.now(io);
        try testing.expectError(error.Canceled, task.cancel(lossy_io));
        try testing.expect(before.durationTo(Io.Clock.awake.now(io)).toMilliseconds() < 2000);
    }
}
```

- [ ] **Step 2: Run the tests to verify they fail**

Run: `zig build test --summary all`
Expected: FAIL with `unable to load "operation.zig": FileNotFound`.

- [ ] **Step 3: Implement**

Create `src/gax/operation.zig`:

```zig
const std = @import("std");
const wkt = @import("google_cloud_wkt");
const errors = @import("errors.zig");
const options_ = @import("options.zig");
const Transport = @import("Transport.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Error = errors.Error;

/// Settings for waiting until an operation is done.
pub const WaitOptions = struct {
    /// Limits the wait, not the operation, which continues on the server. Null
    /// waits until the operation is done, however long that takes.
    ///
    /// A check in progress can overrun it: see CallOptions.timeout.
    timeout: ?Io.Duration = null,
    /// The pause before the first check. Each later one is half as long again.
    initial_interval: Io.Duration = .fromSeconds(1),
    max_interval: Io.Duration = .fromSeconds(20),
    diagnostics: ?*errors.Diagnostics = null,
};

/// The JSON form of google.longrunning.Operation.
const State = struct {
    name: []const u8 = "",
    metadata: ?wkt.Any = null,
    done: bool = false,
    result: ?ResultOneof = null,

    const ResultOneof = union(enum) { @"error": Status, response: wkt.Any };
    const Status = struct { code: i32 = 0, message: []const u8 = "", details: []const wkt.Any = &.{} };
};

/// Work that continues on the server after the call that started it. Client
/// methods return it. The client must outlive it and must not move. Do not use
/// one from several tasks at once.
pub fn Operation(
    comptime Result: type,
    comptime Metadata: type,
    /// GetOperation, with the service's own address.
    comptime get_method: options_.Method,
) type {
    return struct {
        /// Identifies the operation on the server. Save it to continue with the
        /// operation later. Valid until deinit.
        name: []const u8,
        /// What the server last said about progress, if anything. Valid until
        /// the next poll, wait or deinit.
        metadata: ?Metadata = null,
        transport: *Transport,
        /// Null before the first check of an operation made from a name.
        state: ?options_.Response(State) = null,

        const Self = @This();

        /// Sends the request that starts the operation. For generated code.
        pub fn start(transport: *Transport, comptime method: options_.Method, request: anytype, options: options_.CallOptions) Error!Self {
            var operation: Self = .{ .name = "", .transport = transport };
            errdefer operation.deinit();
            const report: errors.Reporter = .{ .io = transport.http_client.io, .diagnostics = options.diagnostics };
            try operation.update(try transport.call(State, method, request, options), report);
            const state = operation.state.?.value;
            if (!state.done and state.name.len == 0) return operation.invalid(report, "the started operation has no name");
            operation.name = try transport.safe.allocator().dupe(u8, state.name);
            return operation;
        }

        /// Continues an operation from its saved name, which is copied. Sends
        /// nothing: a wrong name is an error at the first check.
        pub fn fromName(transport: *Transport, name: []const u8) Allocator.Error!Self {
            return .{ .name = try transport.safe.allocator().dupe(u8, name), .transport = transport };
        }

        /// Frees the object. The operation itself continues on the server.
        pub fn deinit(operation: *Self) void {
            if (operation.state) |*state| state.deinit();
            operation.transport.safe.allocator().free(operation.name);
            operation.* = undefined;
        }

        /// Checks once, and returns whether the operation is done. A failed
        /// operation is done too; wait returns its error. Sends nothing if the
        /// operation is known to be done.
        pub fn poll(operation: *Self, options: options_.CallOptions) Error!bool {
            const report: errors.Reporter = .{ .io = operation.transport.http_client.io, .diagnostics = options.diagnostics };
            if (operation.isDone()) {
                report.reset();
                return true;
            }
            try operation.update(try operation.transport.call(State, get_method, .{ .name = operation.name }, options), report);
            return operation.isDone();
        }

        /// Waits until the operation is done and returns its result, which the
        /// caller must deinit, or nothing if the operation has none. A failed
        /// operation gives the error for its status code. After any error from
        /// a check, including a time limit, wait can be called again.
        pub fn wait(operation: *Self, options: WaitOptions) Error!(if (Result == wkt.Empty) void else options_.Response(Result)) {
            const io = operation.transport.http_client.io;
            const report: errors.Reporter = .{ .io = io, .diagnostics = options.diagnostics };
            report.reset();
            const deadline: ?Io.Clock.Timestamp = if (options.timeout) |timeout|
                .fromNow(io, .{ .raw = timeout, .clock = .awake })
            else
                null;

            if (operation.state == null) try operation.check(deadline, options);
            var interval = firstInterval(options);
            while (!operation.isDone()) : (interval = nextInterval(interval, options)) {
                const left = timeLeft(io, deadline);
                try io.sleep(if (left) |l| shorter(interval, l) else interval, .awake);
                try operation.check(deadline, options);
            }
            return operation.takeResult(report);
        }

        fn isDone(operation: *const Self) bool {
            return if (operation.state) |state| state.value.done else false;
        }

        /// Checks once on behalf of wait.
        fn check(operation: *Self, deadline: ?Io.Clock.Timestamp, options: WaitOptions) Error!void {
            const io = operation.transport.http_client.io;
            var limit = operation.transport.timeout orelse get_method.timeout;
            if (timeLeft(io, deadline)) |left| {
                if (left.nanoseconds <= 0) {
                    const report: errors.Reporter = .{ .io = io, .diagnostics = options.diagnostics };
                    report.record(.{ .code = .deadline_exceeded, .message = "the operation is still running" });
                    return error.DeadlineExceeded;
                }
                limit = shorter(limit, left);
            }
            _ = try operation.poll(.{ .timeout = limit, .diagnostics = options.diagnostics });
        }

        /// Replaces the state with "response", or leaves it alone on error.
        fn update(operation: *Self, response: options_.Response(State), report: errors.Reporter) Error!void {
            var next = response;
            // Transport.call gives the arena the caller's allocator, which can
            // lose a cancellation. See cancel_safe.zig.
            next.arena.child_allocator = operation.transport.safe.allocator();
            errdefer next.deinit();
            const metadata: ?Metadata = if (next.value.metadata) |any|
                wkt.json.decode(Metadata, next.arena.allocator(), any.json) catch |err| switch (err) {
                    error.OutOfMemory => |e| return e,
                    error.InvalidProtoJson => return operation.invalid(report, "the operation's metadata is not valid ProtoJSON"),
                }
            else
                null;
            if (operation.state) |*old| old.deinit();
            operation.state = next;
            operation.metadata = metadata;
        }

        /// Returns the result of an operation that is done.
        fn takeResult(operation: *Self, report: errors.Reporter) Error!(if (Result == wkt.Empty) void else options_.Response(Result)) {
            const outcome = operation.state.?.value.result orelse {
                if (Result == wkt.Empty) return;
                return operation.invalid(report, "the operation is done but has no result");
            };
            const any = switch (outcome) {
                .@"error" => |status| {
                    const code: errors.Code = .fromNumber(status.code);
                    report.record(.{
                        .code = code,
                        .http_status = if (report.diagnostics) |d| d.http_status else null,
                        .message = status.message,
                        .details = status.details,
                    });
                    return code.toError();
                },
                .response => |any| any,
            };
            if (Result == wkt.Empty) return;
            var arena: std.heap.ArenaAllocator = .init(operation.transport.safe.allocator());
            errdefer arena.deinit();
            const value = wkt.json.decode(Result, arena.allocator(), any.json) catch |err| switch (err) {
                error.OutOfMemory => |e| return e,
                error.InvalidProtoJson => return operation.invalid(report, "the operation's result is not valid ProtoJSON"),
            };
            // The result may outlive the transport.
            arena.child_allocator = operation.transport.gpa;
            return .{ .value = value, .arena = arena };
        }

        fn invalid(_: *const Self, report: errors.Reporter, message: []const u8) Error {
            report.record(.{
                .code = .internal,
                .http_status = if (report.diagnostics) |d| d.http_status else null,
                .message = message,
            });
            return error.InvalidResponse;
        }
    };
}

fn timeLeft(io: Io, deadline: ?Io.Clock.Timestamp) ?Io.Duration {
    return if (deadline) |d| d.durationFromNow(io).raw else null;
}

fn shorter(a: Io.Duration, b: Io.Duration) Io.Duration {
    return if (a.nanoseconds < b.nanoseconds) a else b;
}

/// The pause before the first check.
pub fn firstInterval(options: WaitOptions) Io.Duration {
    return shorter(options.initial_interval, options.max_interval);
}

/// The pause after one of length "interval".
pub fn nextInterval(interval: Io.Duration, options: WaitOptions) Io.Duration {
    return shorter(.fromNanoseconds(interval.nanoseconds +| @divTrunc(interval.nanoseconds, 2)), options.max_interval);
}
```

Patch `src/gax/root.zig`:

```diff
diff --git a/src/gax/root.zig b/src/gax/root.zig
index afcddcf..461d11e 100644
--- a/src/gax/root.zig
+++ b/src/gax/root.zig
@@ -14,8 +14,10 @@ pub const Response = options.Response;
 pub const RetryPolicy = options.RetryPolicy;
 
 pub const InitError = Transport.InitError;
+pub const Operation = @import("operation.zig").Operation;
 pub const Pager = @import("pager.zig").Pager;
 pub const Transport = @import("Transport.zig");
+pub const WaitOptions = @import("operation.zig").WaitOptions;
 
 test {
     _ = @import("errors_test.zig");
```

- [ ] **Step 4: Run the tests to verify they pass**

Run: `zig build test --summary all`
Expected: all steps succeed; `gax` 24 pass, `operation` 17 pass (about 10 seconds).

- [ ] **Step 5: Commit**

```bash
git add build.zig src/gax/operation.zig src/gax/operation_test.zig src/gax/root.zig tests/operation_test.zig
git commit -m "Add gax.Operation for long-running operations"
```

---

### Task 3: Reading `GetOperation`'s address from service YAML files

**Implements:** R3 (address), R4 (unusable rules)

**Files:**
- Create: `tools/generator/service_yaml.zig`
- Modify: `tools/generator/root.zig` — its `test` block
- Test: `tools/generator/service_yaml_test.zig`

**Interfaces:**
- Consumes: `descriptor.Binding{ verb: []const u8, path: []const u8, body: []const u8 }`.
- Produces: `service_yaml.getBindings(arena: Allocator, text: []const u8, selector: []const u8) error{ InvalidServiceYaml, OutOfMemory }![]const Binding`. The result has at least one binding, all with the verb "GET". The paths point into `text`.

- [ ] **Step 1: Write the failing tests**

Patch `tools/generator/root.zig`:

```diff
diff --git a/tools/generator/root.zig b/tools/generator/root.zig
index 89a177b..0eb44ad 100644
--- a/tools/generator/root.zig
+++ b/tools/generator/root.zig
@@ -7,6 +7,7 @@ pub const Service = @import("generate.zig").Service;
 test {
     _ = @import("wire_test.zig");
     _ = @import("service_config_test.zig");
+    _ = @import("service_yaml_test.zig");
     _ = @import("model_test.zig");
     _ = @import("writer_test.zig");
 }
```

Create `tools/generator/service_yaml_test.zig`:

```zig
const std = @import("std");
const getBindings = @import("service_yaml.zig").getBindings;
const testing = std.testing;

const selector = "google.longrunning.Operations.GetOperation";

fn expectPaths(text: []const u8, expected: []const []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const bindings = try getBindings(arena.allocator(), text, selector);
    try testing.expectEqual(expected.len, bindings.len);
    for (expected, bindings) |path, binding| {
        try testing.expectEqualStrings("GET", binding.verb);
        try testing.expectEqualStrings(path, binding.path);
        try testing.expectEqualStrings("", binding.body);
    }
}

fn expectInvalid(text: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    testing.expectError(error.InvalidServiceYaml, getBindings(arena.allocator(), text, selector)) catch |err| {
        std.debug.print("accepted:\n{s}\n", .{text});
        return err;
    };
}

test "the rule is found among others in the http section" {
    try expectPaths(
        \\type: google.api.Service
        \\documentation:
        \\  rules:
        \\  - selector: google.longrunning.Operations.GetOperation
        \\    description: Not an HTTP rule.
        \\
        \\http:
        \\  rules:
        \\  - selector: google.longrunning.Operations.CancelOperation
        \\    post: '/v1/{name=operations/**}:cancel'
        \\    body: '*'
        \\  - selector: google.longrunning.Operations.GetOperation
        \\    get: '/v1/{name=operations/*}'
        \\  - selector: google.longrunning.Operations.ListOperations
        \\    get: '/v1/{name=operations}'
        \\
        \\authentication:
        \\  rules:
        \\  - selector: google.longrunning.Operations.GetOperation
        \\    oauth: {}
        \\
    , &.{"/v1/{name=operations/*}"});
}

test "additional bindings follow the first one" {
    try expectPaths(
        \\http:
        \\  rules:
        \\  - selector: google.longrunning.Operations.GetOperation
        \\    get: '/v1/{name=a/*}'
        \\    additional_bindings:
        \\    - get: '/v1/{name=b/*}'
        \\    - get: '/v1/{name=c/*}'
        \\authentication:
        \\  rules: []
    , &.{ "/v1/{name=a/*}", "/v1/{name=b/*}", "/v1/{name=c/*}" });
}

test "a rule that is missing or written differently is an error" {
    try expectInvalid("");
    try expectInvalid("http:\n  rules:\n  - selector: google.longrunning.Operations.ListOperations\n    get: '/v1/a'\n");
    const rule = "http:\n  rules:\n  - selector: " ++ selector ++ "\n";
    for ([_][]const u8{
        "",
        "    get: /v1/a\n",
        "    get: \"/v1/a\"\n",
        "    get: ''\n",
        "    get: '/v1/it''s'\n",
        "    get: '/v1/{name=operations/**}'\n",
        "    post: '/v1/a'\n",
        "    get: '/v1/a'\n    get: '/v1/b'\n",
        "    get: '/v1/a'\n    body: '*'\n",
        "    get: '/v1/a'\n    additional_bindings:\n    - post: '/v1/b'\n",
        "    get: '/v1/a'\n    additional_bindings:\n    additional_bindings:\n",
        "    additional_bindings:\n    - get: '/v1/a'\n",
        "    get: '/v1/a'\n# note\n    additional_bindings:\n    - get: '/v1/b'\n",
        "    - get: '/v1/a'\n",
    }) |lines| {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        try expectInvalid(try std.mem.concat(arena.allocator(), u8, &.{ rule, lines }));
    }
}
```

- [ ] **Step 2: Run the tests to verify they fail**

Run: `zig build test --summary all`
Expected: the `generator`, `descriptor` and `golden` suites fail with `unable to load "service_yaml.zig": FileNotFound`.

- [ ] **Step 3: Implement**

Create `tools/generator/service_yaml.zig`:

```zig
//! Finds one HTTP rule in the service YAML files published with googleapis.
//!
//! This is not a YAML parser. It knows only how those files write the rules it
//! needs, and reports anything else in such a rule as an error.

const std = @import("std");
const Binding = @import("descriptor.zig").Binding;
const Allocator = std.mem.Allocator;

/// Returns the GET bindings that the "http:" section of "text" gives "selector",
/// such as "google.longrunning.Operations.GetOperation".
pub fn getBindings(arena: Allocator, text: []const u8, selector: []const u8) error{ InvalidServiceYaml, OutOfMemory }![]const Binding {
    var bindings: std.ArrayList(Binding) = .empty;
    var in_http = false;
    var in_rule = false;
    var in_additional = false;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        if (line[0] != ' ') {
            // A comment does not end the section.
            if (in_rule and line[0] == '#') return error.InvalidServiceYaml;
            if (in_rule) break;
            in_http = std.mem.eql(u8, line, "http:");
            continue;
        }
        if (!in_http) continue;
        if (std.mem.cutPrefix(u8, line, "  - selector: ")) |name| {
            if (in_rule) break;
            in_rule = std.mem.eql(u8, name, selector);
            continue;
        }
        if (!in_rule) continue;
        if (std.mem.eql(u8, line, "    additional_bindings:")) {
            if (in_additional or bindings.items.len == 0) return error.InvalidServiceYaml;
            in_additional = true;
            continue;
        }
        const start = if (in_additional) "    - get: '" else "    get: '";
        if (!in_additional and bindings.items.len > 0) return error.InvalidServiceYaml;
        const rest = std.mem.cutPrefix(u8, line, start) orelse return error.InvalidServiceYaml;
        const path = std.mem.cutSuffix(u8, rest, "'") orelse return error.InvalidServiceYaml;
        // YAML doubles a quote inside quotes, and gax has no "**".
        if (path.len == 0 or std.mem.findScalar(u8, path, '\'') != null or std.mem.find(u8, path, "**") != null) {
            return error.InvalidServiceYaml;
        }
        try bindings.append(arena, .{ .verb = "GET", .path = path });
    }
    if (bindings.items.len == 0) return error.InvalidServiceYaml;
    return bindings.items;
}
```

- [ ] **Step 4: Run the tests to verify they pass**

Run: `zig build test --summary all`
Expected: all steps succeed; `generator` 19 pass.

- [ ] **Step 5: Commit**

```bash
git add tools/generator/root.zig tools/generator/service_yaml.zig tools/generator/service_yaml_test.zig
git commit -m "Read the address of GetOperation from service YAML files"
```

---

### Task 4: Generating long-running methods

**Implements:** R1, R2, R3, R4

**Files:**
- Modify: `tools/generator/descriptor.zig` — `Method`, `decodeMethod`; add `OperationInfo`
- Modify: `tools/generator/model.zig` — `Model.addService`; add `addOperation`, `operationType`, `isLongRunning`
- Modify: `tools/generator/writer.zig` — `ServiceInput`, `writeHeader`, `writeService`; add `writeOperation`
- Modify: `tools/generator/generate.zig` — `Service`, `generate`; add `operationBindings`
- Modify: `tools/generator/main.zig` — `Config`, `main`
- Modify: `build.zig` — `reject_cases`, `failure_cases`
- Modify: `tests/golden/library.proto`, `tests/golden/library.zon`
- Create: `tests/golden/library.yaml`, `tests/golden/no_operations.yaml`, `tests/golden/no_yaml.zon`, `tests/golden/missing_yaml.zon`, `tests/golden/no_operations.zon`
- Regenerate: `tests/golden/library.binpb`, `tests/golden/expected/golden/library/v1.zig`
- Test: `tests/golden_test.zig`, `tools/generator/model_test.zig`

**Interfaces:**
- Consumes: `service_yaml.getBindings` from Task 3; `gax.Operation`, its `start` and `fromName` from Task 2, in generated code; `Model.reject(m: *Model, element: []const u8, reason: []const u8) Error`; `Printer.writeMethodConstant(p: *Printer, method: descriptor.Method, settings: Settings) Error!void`.
- Produces:
  - `descriptor.OperationInfo{ response_type: []const u8, metadata_type: []const u8 }` and `descriptor.Method.operation_info: OperationInfo`
  - `generate.Service.service_yaml: ?[]const u8 = null`, the file's text
  - `service_yaml: ?[]const u8 = null` in the entries of `services.zon`, a path relative to the service config root
  - For a long-running method `CreateX`, generated code with `createX(client, request, options) gax.Error!CreateXOperation`, the type `CreateXOperation`, `createXOperation(client, name) std.mem.Allocator.Error!CreateXOperation`, and one `methods.get_operation` per service.

- [ ] **Step 1: Write the failing tests**

Patch `build.zig`:

```diff
diff --git a/build.zig b/build.zig
index 376dffa..8ecaadf 100644
--- a/build.zig
+++ b/build.zig
@@ -38,7 +38,7 @@ const RejectCase = struct { name: []const u8, message: []const u8 };
 
 const reject_cases = [_]RejectCase{
     .{ .name = "reject_streaming", .message = "golden.reject.v1.Service.Watch: streaming methods are not supported" },
-    .{ .name = "reject_operation", .message = "golden.reject.v1.Service.Start: long-running operations are not supported" },
+    .{ .name = "reject_operation", .message = "golden.reject.v1.Service.Start: the method has no google.longrunning.operation_info" },
     .{ .name = "reject_no_http", .message = "golden.reject.v1.Service.Get: the method has no google.api.http rule" },
     .{ .name = "reject_map_key", .message = "golden.reject.v1.Request.by_id: only maps with string keys are supported" },
     .{ .name = "reject_struct", .message = "golden.reject.v1.Request.extra: google.protobuf.Struct is not supported" },
@@ -52,6 +52,12 @@ const FailureCase = struct { config: []const u8, modules: []const []const u8 = &
 const failure_cases = [_]FailureCase{
     .{ .config = "malformed.zon", .message = "malformed.zon:3:13: error: unexpected field 'servce'" },
     .{ .config = "missing_config.zon", .message = "no_such_config.json: FileNotFound" },
+    .{ .config = "no_yaml.zon", .message = "golden.library.v1.Library: long-running operations need service_yaml in services.zon" },
+    .{ .config = "missing_yaml.zon", .message = "no_such.yaml: FileNotFound" },
+    .{
+        .config = "no_operations.zon",
+        .message = "golden.library.v1.Library: the service YAML has no usable HTTP rule for google.longrunning.Operations.GetOperation",
+    },
     .{
         .config = "library.zon",
         .modules = &.{"golden/library/v1.zig"},
```

Patch `tests/golden/library.proto`:

```diff
diff --git a/tests/golden/library.proto b/tests/golden/library.proto
index 7ed8acb..2727035 100644
--- a/tests/golden/library.proto
+++ b/tests/golden/library.proto
@@ -4,6 +4,7 @@ package golden.library.v1;
 
 import "google/api/annotations.proto";
 import "google/api/client.proto";
+import "google/longrunning/operations.proto";
 import "google/protobuf/empty.proto";
 import "google/protobuf/field_mask.proto";
 import "google/protobuf/timestamp.proto";
@@ -36,6 +37,29 @@ service Library {
       delete: "/v1/{name=shelves/*/books/*}"
     };
   }
+
+  // Prints a book.
+  rpc PrintBook(PrintBookRequest) returns (google.longrunning.Operation) {
+    option (google.api.http) = {
+      post: "/v1/{name=shelves/*/books/*}:print"
+      body: "*"
+    };
+    option (google.longrunning.operation_info) = {
+      response_type: "PrintedBook"
+      metadata_type: "golden.library.v1.PrintProgress"
+    };
+  }
+
+  rpc ClearShelf(ClearShelfRequest) returns (google.longrunning.Operation) {
+    option (google.api.http) = {
+      post: "/v1/{name=shelves/*}:clear"
+      body: "*"
+    };
+    option (google.longrunning.operation_info) = {
+      response_type: "google.protobuf.Empty"
+      metadata_type: "PrintProgress"
+    };
+  }
 }
 
 // A book.
@@ -99,6 +123,25 @@ message DeleteBookRequest {
   string name = 1;
 }
 
+message PrintBookRequest {
+  string name = 1;
+}
+
+// Only an operation's result.
+message PrintedBook {
+  string name = 1;
+  int32 copies = 2;
+}
+
+// Only an operation's metadata.
+message PrintProgress {
+  int32 percent = 1;
+}
+
+message ClearShelfRequest {
+  string name = 1;
+}
+
 // Never used by the service, so it must not be generated.
 message Orphan {
   string name = 1;
```

Create `tests/golden/library.yaml`:

```yaml
type: google.api.Service
name: library.example.com

apis:
- name: golden.library.v1.Library
- name: google.longrunning.Operations

http:
  rules:
  - selector: google.longrunning.Operations.DeleteOperation
    delete: '/v1/{name=operations/**}'
  - selector: google.longrunning.Operations.GetOperation
    get: '/v1/{name=shelves/*/operations/*}'
    additional_bindings:
    - get: '/v1/{name=rooms/*/shelves/*/operations/*}'

authentication:
  rules:
  - selector: google.longrunning.Operations.GetOperation
    oauth:
      canonical_scopes: |-
        https://www.googleapis.com/auth/cloud-platform
```

Patch `tests/golden/library.zon`:

```diff
diff --git a/tests/golden/library.zon b/tests/golden/library.zon
index f87c418..1142405 100644
--- a/tests/golden/library.zon
+++ b/tests/golden/library.zon
@@ -4,6 +4,7 @@
             .proto_files = .{ "shared.proto", "library.proto" },
             .service = "golden.library.v1.Library",
             .service_config = "library_config.json",
+            .service_yaml = "library.yaml",
             .module = "golden_library_v1",
         },
     },
```

Create `tests/golden/missing_yaml.zon`:

```zig
.{
    .services = .{
        .{
            .proto_files = .{},
            .service = "golden.library.v1.Library",
            .service_config = "library_config.json",
            .service_yaml = "no_such.yaml",
            .module = "golden_library_v1",
        },
    },
}
```

Create `tests/golden/no_operations.yaml`:

```yaml
type: google.api.Service
name: library.example.com

http:
  rules:
  - selector: google.longrunning.Operations.ListOperations
    get: '/v1/{name=shelves/*}/operations'
```

Create `tests/golden/no_operations.zon`:

```zig
.{
    .services = .{
        .{
            .proto_files = .{},
            .service = "golden.library.v1.Library",
            .service_config = "library_config.json",
            .service_yaml = "no_operations.yaml",
            .module = "golden_library_v1",
        },
    },
}
```

Create `tests/golden/no_yaml.zon`:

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

Patch `tests/golden_test.zig`:

```diff
diff --git a/tests/golden_test.zig b/tests/golden_test.zig
index 0e678b6..eb224b9 100644
--- a/tests/golden_test.zig
+++ b/tests/golden_test.zig
@@ -6,6 +6,7 @@ const service: generator.Service = .{
     .name = "golden.library.v1.Library",
     .module = "golden_library_v1",
     .config = @embedFile("golden/library_config.json"),
+    .service_yaml = @embedFile("golden/library.yaml"),
 };
 
 test "the library descriptor set generates the expected files" {
```

Patch `tools/generator/model_test.zig`:

```diff
diff --git a/tools/generator/model_test.zig b/tools/generator/model_test.zig
index 0bae85d..fd6f836 100644
--- a/tools/generator/model_test.zig
+++ b/tools/generator/model_test.zig
@@ -37,3 +37,62 @@ test "a service without a default host is rejected" {
     try testing.expectError(error.Rejected, m.addService(try m.findService("a.S")));
     try testing.expectEqualStrings("a.S: the service has no google.api.default_host option", m.problem);
 }
+
+fn expectOperationRejected(info: descriptor.OperationInfo, expected: []const u8) !void {
+    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
+    defer arena.deinit();
+    var m: model.Model = try .init(arena.allocator(), &operationFiles(info));
+    try testing.expectError(error.Rejected, m.addService(try m.findService("a.v1.S")));
+    try testing.expectEqualStrings(expected, m.problem);
+}
+
+/// Package "a.v1" with one long-running method, and package "b" with a message.
+fn operationFiles(info: descriptor.OperationInfo) [2]descriptor.File {
+    const static = struct {
+        var methods: [1]descriptor.Method = undefined;
+        const services = [_]descriptor.Service{.{ .name = "S", .default_host = "a.example.com", .methods = &methods }};
+    };
+    static.methods = .{.{
+        .name = "Start",
+        .input = ".a.v1.Request",
+        .output = ".google.longrunning.Operation",
+        .bindings = &.{.{ .verb = "POST", .path = "/v1/a" }},
+        .operation_info = info,
+    }};
+    return .{
+        .{
+            .name = "a.proto",
+            .package = "a.v1",
+            .syntax = "proto3",
+            .messages = &.{ .{ .name = "Request" }, .{ .name = "Result" }, .{ .name = "Progress" } },
+            .enums = &.{.{ .name = "Kind", .values = &.{.{ .name = "ZERO" }} }},
+            .services = &static.services,
+        },
+        .{ .name = "b.proto", .package = "b", .syntax = "proto3", .messages = &.{.{ .name = "Other" }} },
+    };
+}
+
+test "operations without usable types are rejected" {
+    const missing = "a.v1.S.Start: the method has no google.longrunning.operation_info";
+    try expectOperationRejected(.{}, missing);
+    try expectOperationRejected(.{ .response_type = "Result" }, missing);
+    try expectOperationRejected(.{ .metadata_type = "Progress" }, missing);
+    try expectOperationRejected(.{ .response_type = "Gone", .metadata_type = "Progress" }, "a.v1.S.Start: operation_info refers to a missing type: Gone");
+    try expectOperationRejected(.{ .response_type = "Kind", .metadata_type = "Progress" }, "a.v1.S.Start: operation_info refers to a missing type: Kind");
+    // Not imported here, but that is not the point.
+    try expectOperationRejected(.{ .response_type = "Result", .metadata_type = "google.protobuf.Struct" }, "a.v1.S.Start: operation_info: google.protobuf.Struct is not supported");
+}
+
+test "the types inside an operation are reachable, but the operation is not" {
+    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
+    defer arena.deinit();
+    var m: model.Model = try .init(arena.allocator(), &operationFiles(.{ .response_type = "Result", .metadata_type = "b.Other" }));
+    try m.addService(try m.findService("a.v1.S"));
+    for ([_][]const u8{ ".a.v1.Request", ".a.v1.Result", ".b.Other" }) |name| try testing.expect(m.types.get(name).?.reachable);
+    try testing.expect(!m.types.get(".a.v1.Progress").?.reachable);
+
+    m = try .init(arena.allocator(), &operationFiles(.{ .response_type = "google.protobuf.Empty", .metadata_type = "a.v1.Progress" }));
+    try m.addService(try m.findService("a.v1.S"));
+    try testing.expect(m.types.get(".a.v1.Progress").?.reachable);
+    try testing.expect(!m.types.get(".a.v1.Result").?.reachable);
+}
```

- [ ] **Step 2: Rebuild the descriptor set**

Run: `zig build golden-descriptors -Dregenerate`
Expected: exit 0. `git status --short tests/golden` shows `library.binpb` as the only changed `.binpb` file.

- [ ] **Step 3: Run the tests to verify they fail**

Run: `zig build test --summary all`
Expected: FAIL. The `golden` suite does not compile, with `no field named 'service_yaml' in struct 'generate.Service'`; the `generator` suite does not compile, with `has no member named 'OperationInfo'`; five runs of the generator print other messages than expected.

- [ ] **Step 4: Implement**

Patch `tools/generator/descriptor.zig`:

```diff
diff --git a/tools/generator/descriptor.zig b/tools/generator/descriptor.zig
index 3909b1a..3853cdc 100644
--- a/tools/generator/descriptor.zig
+++ b/tools/generator/descriptor.zig
@@ -91,6 +91,14 @@ pub const Method = struct {
     streaming: bool = false,
     /// The google.api.http rule followed by its additional bindings.
     bindings: []const Binding = &.{},
+    operation_info: OperationInfo = .{},
+};
+
+/// From google.longrunning.operation_info. Names are as written in the proto:
+/// relative to its package, or fully qualified without a leading dot.
+pub const OperationInfo = struct {
+    response_type: []const u8 = "",
+    metadata_type: []const u8 = "",
 };
 
 pub const Binding = struct {
@@ -282,9 +290,19 @@ fn decodeMethod(c: Context, bytes: []const u8, path: []const u8) DecodeError!Met
         3 => method.output = try f.string(),
         4 => {
             var options: wire.Reader = .init(try f.string());
-            // google.api.http
-            while (try options.next()) |option| if (option.number == 72295728) {
-                try decodeHttpRule(c.arena, try option.string(), &bindings);
+            while (try options.next()) |option| switch (option.number) {
+                // google.api.http
+                72295728 => try decodeHttpRule(c.arena, try option.string(), &bindings),
+                // google.longrunning.operation_info
+                1049 => {
+                    var info: wire.Reader = .init(try option.string());
+                    while (try info.next()) |part| switch (part.number) {
+                        1 => method.operation_info.response_type = try part.string(),
+                        2 => method.operation_info.metadata_type = try part.string(),
+                        else => {},
+                    };
+                },
+                else => {},
             };
         },
         5, 6 => method.streaming = method.streaming or f.boolean(),
```

Patch `tools/generator/generate.zig`:

```diff
diff --git a/tools/generator/generate.zig b/tools/generator/generate.zig
index f54c76a..97b73b7 100644
--- a/tools/generator/generate.zig
+++ b/tools/generator/generate.zig
@@ -4,6 +4,7 @@ const std = @import("std");
 const descriptor = @import("descriptor.zig");
 const model = @import("model.zig");
 const service_config = @import("service_config.zig");
+const getBindings = @import("service_yaml.zig").getBindings;
 const writer = @import("writer.zig");
 const Allocator = std.mem.Allocator;
 
@@ -14,6 +15,9 @@ pub const Service = struct {
     module: []const u8,
     /// The text of its gRPC service config.
     config: []const u8,
+    /// The text of its service YAML file. Needed only if it has long-running
+    /// operations.
+    service_yaml: ?[]const u8 = null,
     /// Files that must be in the descriptor set.
     proto_files: []const []const u8 = &.{},
 };
@@ -50,7 +54,11 @@ pub fn generate(arena: Allocator, descriptor_set: []const u8, services: []const
             return m.reject(requested.name, try std.fmt.allocPrint(arena, "belongs to module {s}, not {s}", .{ module, requested.module }));
         }
         try m.addService(service);
-        input.* = .{ .service = service, .settings = try methodSettings(&m, service, requested.config) };
+        input.* = .{
+            .service = service,
+            .settings = try methodSettings(&m, service, requested.config),
+            .get_operation = try operationBindings(&m, service, requested.service_yaml),
+        };
     }
 
     var packages: std.StringArrayHashMapUnmanaged(void) = .empty;
@@ -86,6 +94,19 @@ fn methodSettings(m: *model.Model, service: model.Service, text: []const u8) Err
     return settings;
 }
 
+/// Returns how to check the service's long-running operations, if it has any.
+fn operationBindings(m: *model.Model, service: model.Service, service_yaml: ?[]const u8) Error![]const descriptor.Binding {
+    for (service.descriptor.methods) |method| {
+        if (model.isLongRunning(method)) break;
+    } else return &.{};
+    const text = service_yaml orelse return m.reject(service.full_name, "long-running operations need service_yaml in services.zon");
+    const selector = "google.longrunning.Operations.GetOperation";
+    return getBindings(m.arena, text, selector) catch |err| switch (err) {
+        error.OutOfMemory => |e| return e,
+        error.InvalidServiceYaml => return m.reject(service.full_name, "the service YAML has no usable HTTP rule for " ++ selector),
+    };
+}
+
 fn contains(files: []const descriptor.File, name: []const u8) bool {
     for (files) |file| if (std.mem.eql(u8, file.name, name)) return true;
     return false;
```

Patch `tools/generator/main.zig`:

```diff
diff --git a/tools/generator/main.zig b/tools/generator/main.zig
index 9e532e9..cf81307 100644
--- a/tools/generator/main.zig
+++ b/tools/generator/main.zig
@@ -15,6 +15,8 @@ const Config = struct {
         service: []const u8,
         /// Relative to the service config root.
         service_config: []const u8,
+        /// Also relative to it. Needed only for long-running operations.
+        service_yaml: ?[]const u8 = null,
         module: []const u8,
     },
 };
@@ -51,6 +53,10 @@ pub fn main(init: std.process.Init) !u8 {
             .name = entry.service,
             .module = entry.module,
             .config = cwd.readFileAlloc(io, path, arena, .unlimited) catch |err| return cannotRead(path, err),
+            .service_yaml = if (entry.service_yaml) |name| yaml: {
+                const yaml_path = try std.fs.path.join(arena, &.{ args[3], name });
+                break :yaml cwd.readFileAlloc(io, yaml_path, arena, .unlimited) catch |err| return cannotRead(yaml_path, err);
+            } else null,
             .proto_files = entry.proto_files,
         };
     }
```

Patch `tools/generator/model.zig`:

```diff
diff --git a/tools/generator/model.zig b/tools/generator/model.zig
index 850d7cc..bd72035 100644
--- a/tools/generator/model.zig
+++ b/tools/generator/model.zig
@@ -98,9 +98,6 @@ pub const Model = struct {
         for (service.descriptor.methods) |method| {
             const name = try std.fmt.allocPrint(m.arena, "{s}.{s}", .{ service.full_name, method.name });
             if (method.streaming) return m.reject(name, "streaming methods are not supported");
-            if (std.mem.eql(u8, method.output, ".google.longrunning.Operation")) {
-                return m.reject(name, "long-running operations are not supported");
-            }
             if (method.bindings.len == 0) return m.reject(name, "the method has no google.api.http rule");
             for (method.bindings) |binding| {
                 if (binding.verb.len == 0) return m.reject(name, "custom HTTP verbs are not supported");
@@ -110,13 +107,44 @@ pub const Model = struct {
                 }
             }
             try m.markReachable(name, method.input);
-            try m.markReachable(name, method.output);
+            if (isLongRunning(method)) {
+                try m.addOperation(name, service.file.package, method.operation_info);
+            } else {
+                try m.markReachable(name, method.output);
+            }
         }
         if (service.descriptor.default_host.len == 0) {
             return m.reject(service.full_name, "the service has no google.api.default_host option");
         }
     }
 
+    /// Marks the types inside a long-running operation as reachable. The
+    /// operation itself is part of gax.
+    fn addOperation(m: *Model, method: []const u8, package: []const u8, info: descriptor.OperationInfo) Error!void {
+        if (info.response_type.len == 0 or info.metadata_type.len == 0) {
+            return m.reject(method, "the method has no google.longrunning.operation_info");
+        }
+        for ([_][]const u8{ info.response_type, info.metadata_type }) |name| {
+            if (std.mem.startsWith(u8, name, "google.protobuf.") and !std.mem.eql(u8, name, "google.protobuf.Empty")) {
+                return m.reject(method, try std.fmt.allocPrint(m.arena, "operation_info: {s} is not supported", .{name}));
+            }
+            const full_name = try m.operationType(package, name) orelse
+                return m.reject(method, try std.fmt.allocPrint(m.arena, "operation_info refers to a missing type: {s}", .{name}));
+            try m.markReachable(method, full_name);
+        }
+    }
+
+    /// Returns the fully qualified name of the message that operation_info
+    /// calls "name" in a proto of "package".
+    pub fn operationType(m: *const Model, package: []const u8, name: []const u8) Allocator.Error!?[]const u8 {
+        // Its file need not be imported.
+        if (std.mem.eql(u8, name, "google.protobuf.Empty")) return ".google.protobuf.Empty";
+        const relative = try std.fmt.allocPrint(m.arena, ".{s}.{s}", .{ package, name });
+        if (m.messageNamed(relative) != null) return relative;
+        const absolute = relative[package.len + 1 ..];
+        return if (m.messageNamed(absolute) != null) absolute else null;
+    }
+
     fn requireProto3(m: *Model, file: *const descriptor.File) Error!void {
         if (!std.mem.eql(u8, file.syntax, "proto3")) return m.reject(file.name, "only proto3 files are supported");
     }
@@ -200,6 +228,10 @@ fn hasField(message: *const descriptor.Message, name: []const u8, field_type: de
     return false;
 }
 
+pub fn isLongRunning(method: descriptor.Method) bool {
+    return std.mem.eql(u8, method.output, ".google.longrunning.Operation");
+}
+
 /// Returns the name in the wkt module of a supported well-known type.
 pub fn wellKnown(type_name: []const u8) ?[]const u8 {
     const prefix = ".google.protobuf.";
```

Patch `tools/generator/writer.zig`:

```diff
diff --git a/tools/generator/writer.zig b/tools/generator/writer.zig
index dd717ea..62c3816 100644
--- a/tools/generator/writer.zig
+++ b/tools/generator/writer.zig
@@ -11,10 +11,24 @@ pub const ServiceInput = struct {
     service: model.Service,
     /// One entry per method, in order.
     settings: []const Settings,
+    /// Where to check long-running operations. Empty if no method starts one.
+    get_operation: []const descriptor.Binding = &.{},
 };
 
 const Error = Writer.Error || Allocator.Error;
 
+/// What google/longrunning/longrunning_grpc_service_config.json says.
+const get_operation_settings: Settings = .{
+    .timeout_ms = 10_000,
+    .retry = .{
+        .max_attempts = 5,
+        .initial_backoff_ms = 500,
+        .max_backoff_ms = 10_000,
+        .multiplier = 2.0,
+        .codes = &.{"UNAVAILABLE"},
+    },
+};
+
 /// Turns "google.cloud.secretmanager.v1" into "google_cloud_secretmanager_v1".
 pub fn moduleName(arena: Allocator, package: []const u8) Allocator.Error![]const u8 {
     const name = try arena.dupe(u8, package);
@@ -63,7 +77,12 @@ const Printer = struct {
         for (p.m.files) |*file| {
             if (std.mem.eql(u8, file.package, p.package) and p.contributes(file, services)) try p.w.print("//   {s}\n", .{file.name});
         }
-        try p.w.writeAll("\nconst _root = @This();\nconst wkt = @import(\"google_cloud_wkt\");\n");
+        try p.w.writeByte('\n');
+        for (services) |input| if (input.get_operation.len > 0) {
+            try p.w.writeAll("const std = @import(\"std\");\n");
+            break;
+        };
+        try p.w.writeAll("const _root = @This();\nconst wkt = @import(\"google_cloud_wkt\");\n");
         if (services.len > 0) try p.w.writeAll("const gax = @import(\"google_cloud_gax\");\n");
         const Sorter = struct {
             names: []const []const u8,
@@ -268,12 +287,49 @@ const Printer = struct {
             \\    }}
             \\
         , .{ name, service.default_host, name, name });
-        for (service.methods) |method| try p.writeMethod(name, method);
+        for (service.methods) |method| {
+            if (model.isLongRunning(method)) try p.writeOperation(name, method) else try p.writeMethod(name, method);
+        }
         try p.w.writeAll("\n/// The HTTP mapping and default settings of each method.\npub const methods = struct {\n");
         for (service.methods, input.settings) |method, settings| try p.writeMethodConstant(method, settings);
+        if (input.get_operation.len > 0) {
+            try p.writeMethodConstant(.{ .name = "GetOperation", .bindings = input.get_operation }, get_operation_settings);
+        }
         try p.w.writeAll("};\n};\n\n");
     }
 
+    /// Writes a method that starts a long-running operation.
+    fn writeOperation(p: *Printer, service: []const u8, method: descriptor.Method) Error!void {
+        const function = try lowerFirst(p.m.arena, method.name);
+        const constant = try snake(p.m.arena, method.name);
+        try p.w.writeByte('\n');
+        try p.writeComment(method.comment);
+        if (method.comment.len > 0) try p.w.writeAll("///\n");
+        try p.w.print("/// Returns once the operation has started. Its wait() gives the result.\npub fn {f}(client: *{s}, request: ", .{ std.zig.fmtId(function), service });
+        try p.writeTypeReference(method.input);
+        try p.w.print(
+            \\, options: gax.CallOptions) gax.Error!{s}Operation {{
+            \\    return .start(&client.transport, methods.{f}, request, options);
+            \\}}
+            \\
+            \\pub const {s}Operation = gax.Operation(
+        , .{ method.name, std.zig.fmtId(constant), method.name });
+        for ([_][]const u8{ method.operation_info.response_type, method.operation_info.metadata_type }) |name| {
+            // The model has checked that both exist.
+            try p.writeTypeReference((try p.m.operationType(p.package, name)).?);
+            try p.w.writeAll(", ");
+        }
+        try p.w.print(
+            \\methods.get_operation);
+            \\
+            \\/// Continues an operation that {s} started, from its name.
+            \\pub fn {s}Operation(client: *{s}, name: []const u8) std.mem.Allocator.Error!{s}Operation {{
+            \\    return .fromName(&client.transport, name);
+            \\}}
+            \\
+        , .{ function, function, service, method.name });
+    }
+
     fn writeMethod(p: *Printer, service: []const u8, method: descriptor.Method) Error!void {
         const function = try lowerFirst(p.m.arena, method.name);
         const constant = try snake(p.m.arena, method.name);
```

- [ ] **Step 5: Run the tests; only the expected output is out of date**

Run: `zig build test --summary all`
Expected: one failure, `golden_test.test.the library descriptor set generates the expected files`. `generator` 21 pass.

- [ ] **Step 6: Regenerate the expected output and compare it**

Run:

```bash
zig run tools/generator/main.zig -- tests/golden/library.binpb tests/golden/library.zon tests/golden tests/golden/expected golden/library/v1.zig golden/shared.zig
git diff -- tests/golden/expected
```

The second command must print exactly this. If it differs, the generator is wrong: fix the generator, not this output.

```diff
diff --git a/tests/golden/expected/golden/library/v1.zig b/tests/golden/expected/golden/library/v1.zig
index 1e26a73..be209db 100644
--- a/tests/golden/expected/golden/library/v1.zig
+++ b/tests/golden/expected/golden/library/v1.zig
@@ -4,6 +4,7 @@
 // (see LICENSE-APACHE):
 //   library.proto
 
+const std = @import("std");
 const _root = @This();
 const wkt = @import("google_cloud_wkt");
 const gax = @import("google_cloud_gax");
@@ -47,6 +48,32 @@ pub const Library = struct {
         return client.transport.callEmpty(methods.delete_book, request, options);
     }
 
+    /// Prints a book.
+    ///
+    /// Returns once the operation has started. Its wait() gives the result.
+    pub fn printBook(client: *Library, request: _root.PrintBookRequest, options: gax.CallOptions) gax.Error!PrintBookOperation {
+        return .start(&client.transport, methods.print_book, request, options);
+    }
+
+    pub const PrintBookOperation = gax.Operation(_root.PrintedBook, _root.PrintProgress, methods.get_operation);
+
+    /// Continues an operation that printBook started, from its name.
+    pub fn printBookOperation(client: *Library, name: []const u8) std.mem.Allocator.Error!PrintBookOperation {
+        return .fromName(&client.transport, name);
+    }
+
+    /// Returns once the operation has started. Its wait() gives the result.
+    pub fn clearShelf(client: *Library, request: _root.ClearShelfRequest, options: gax.CallOptions) gax.Error!ClearShelfOperation {
+        return .start(&client.transport, methods.clear_shelf, request, options);
+    }
+
+    pub const ClearShelfOperation = gax.Operation(wkt.Empty, _root.PrintProgress, methods.get_operation);
+
+    /// Continues an operation that clearShelf started, from its name.
+    pub fn clearShelfOperation(client: *Library, name: []const u8) std.mem.Allocator.Error!ClearShelfOperation {
+        return .fromName(&client.transport, name);
+    }
+
     /// The HTTP mapping and default settings of each method.
     pub const methods = struct {
         pub const list_books: gax.Method = .{
@@ -81,6 +108,38 @@ pub const Library = struct {
             },
             .timeout = .fromMilliseconds(30000),
         };
+        pub const print_book: gax.Method = .{
+            .name = "PrintBook",
+            .http_method = .POST,
+            .bindings = &.{
+                .{ .path = "/v1/{name=shelves/*/books/*}:print", .body = .all },
+            },
+            .timeout = .fromMilliseconds(30000),
+        };
+        pub const clear_shelf: gax.Method = .{
+            .name = "ClearShelf",
+            .http_method = .POST,
+            .bindings = &.{
+                .{ .path = "/v1/{name=shelves/*}:clear", .body = .all },
+            },
+            .timeout = .fromMilliseconds(30000),
+        };
+        pub const get_operation: gax.Method = .{
+            .name = "GetOperation",
+            .http_method = .GET,
+            .bindings = &.{
+                .{ .path = "/v1/{name=shelves/*/operations/*}" },
+                .{ .path = "/v1/{name=rooms/*/shelves/*/operations/*}" },
+            },
+            .timeout = .fromMilliseconds(10000),
+            .retry = .{
+                .max_attempts = 5,
+                .initial_backoff = .fromMilliseconds(500),
+                .max_backoff = .fromMilliseconds(10000),
+                .multiplier = 2,
+                .retryable = &.{.unavailable},
+            },
+        };
     };
 };
 
@@ -161,3 +220,22 @@ pub const UpdateBookRequest = struct {
 pub const DeleteBookRequest = struct {
     name: []const u8 = "",
 };
+
+pub const PrintBookRequest = struct {
+    name: []const u8 = "",
+};
+
+/// Only an operation's result.
+pub const PrintedBook = struct {
+    name: []const u8 = "",
+    copies: i32 = 0,
+};
+
+/// Only an operation's metadata.
+pub const PrintProgress = struct {
+    percent: i32 = 0,
+};
+
+pub const ClearShelfRequest = struct {
+    name: []const u8 = "",
+};
```

- [ ] **Step 7: Run the tests to verify they pass**

Run: `zig build test --summary all`
Expected: all steps succeed; `golden` 2 pass, `golden_output` 2 pass.

- [ ] **Step 8: Commit**

```bash
git add build.zig tests/golden tests/golden_test.zig tools/generator/descriptor.zig tools/generator/generate.zig \
  tools/generator/main.zig tools/generator/model.zig tools/generator/model_test.zig tools/generator/writer.zig
git commit -m "Generate long-running operations"
```

---

### Task 5: Cloud Workflows client

**Implements:** R1, R2, R14

**Files:**
- Modify: `tools/generator/services.zon`
- Modify: `build.zig` — `generated_modules`, `proto_files`, `test_imports`, the list of test names
- Generate: `src/generated/google/cloud/workflows/v1.zig`
- Test: `tests/workflows_test.zig`

**Interfaces:**
- Consumes: the `service_yaml` setting and the generated shape from Task 4; `FakeServer` from `tests/support/fake_server.zig`.
- Produces: module `google_cloud_workflows_v1` with the client `Workflows` (`listWorkflows`, `getWorkflow`, `createWorkflow`, `deleteWorkflow`, `updateWorkflow`, `listWorkflowRevisions`, `listWorkflowsPager`, `listWorkflowRevisionsPager`, `createWorkflowOperation`, `deleteWorkflowOperation`, `updateWorkflowOperation`) and the messages it uses, such as `Workflow` and `OperationMetadata`.

- [ ] **Step 1: Write the failing test**

Patch `build.zig`:

```diff
diff --git a/build.zig b/build.zig
index 8ecaadf..4226a9a 100644
--- a/build.zig
+++ b/build.zig
@@ -21,6 +21,7 @@ const generated_modules = [_]Generated{
         .path = "google/cloud/scheduler/v1.zig",
         .imports = &.{"google_rpc"},
     },
+    .{ .module = "google_cloud_workflows_v1", .path = "google/cloud/workflows/v1.zig" },
 };
 
 /// Protos passed to protoc. The generator checks that they include every file
@@ -31,6 +32,7 @@ const proto_files = [_][]const u8{
     "google/cloud/scheduler/v1/target.proto",
     "google/cloud/secretmanager/v1/resources.proto",
     "google/cloud/secretmanager/v1/service.proto",
+    "google/cloud/workflows/v1/workflows.proto",
 };
 
 /// Protos in tests/golden/ that the generator must refuse, and part of the message.
@@ -110,6 +112,7 @@ pub fn build(b: *std.Build) !void {
         .{ .name = "google_cloud_scheduler_v1", .module = b.modules.get("google_cloud_scheduler_v1").? },
         .{ .name = "google_cloud_secretmanager_v1", .module = b.modules.get("google_cloud_secretmanager_v1").? },
         .{ .name = "google_cloud_wkt", .module = wkt },
+        .{ .name = "google_cloud_workflows_v1", .module = b.modules.get("google_cloud_workflows_v1").? },
         .{ .name = "google_iam_v1", .module = b.modules.get("google_iam_v1").? },
         .{ .name = "fake_server", .module = b.createModule(.{
             .root_source_file = b.path("tests/support/fake_server.zig"),
@@ -126,7 +129,7 @@ pub fn build(b: *std.Build) !void {
     const test_step = b.step("test", "Run all offline tests");
     addTest(b, test_step, "wkt", wkt);
     addTest(b, test_step, "gax", gax);
-    for ([_][]const u8{ "connect", "http", "token", "adc", "transport", "operation", "scheduler", "secret_manager" }) |name| {
+    for ([_][]const u8{ "connect", "http", "token", "adc", "transport", "operation", "scheduler", "secret_manager", "workflows" }) |name| {
         addTest(b, test_step, name, b.createModule(.{
             .root_source_file = b.path(b.fmt("tests/{s}_test.zig", .{name})),
             .target = target,
```

Create `tests/workflows_test.zig`:

```zig
const std = @import("std");
const auth = @import("google_cloud_auth");
const fake = @import("fake_server");
const workflows = @import("google_cloud_workflows_v1");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const gpa = testing.allocator;
const io = testing.io;
const Client = workflows.Workflows;

const alt = "%24alt=json%3Benum-encoding%3Dint";
const parent = "projects/p/locations/us-east1";
const name = parent ++ "/workflows/w";
const operation_name = parent ++ "/operations/o";

fn connect(server: *fake.FakeServer) !Client {
    return .init(.{ .gpa = gpa, .io = io, .credentials = auth.anonymous, .endpoint = try server.url("") });
}

/// Calls a method, frees what it returns, and checks what the server received.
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
    var result = try @field(Client, method)(client, request, .{});
    result.deinit();
    const sent = server.request(index);
    errdefer std.debug.print("method {s} sent {s}\n", .{ method, sent.target });
    try testing.expectEqual(http_method, sent.method);
    try testing.expectEqualStrings(target, sent.target);
    try testing.expectEqualStrings(body, sent.body);
}

test "all 6 methods send the documented request" {
    const server = try fake.FakeServer.create(gpa, io, null, struct {
        fn handle(_: ?*anyopaque, _: Allocator, _: usize, _: fake.Recorded) anyerror!fake.Reply {
            return .{ .body = "{\"name\":\"" ++ operation_name ++ "\"}" };
        }
    }.handle);
    defer server.destroy();
    var client = try connect(server);
    defer client.deinit();

    try check(&client, server, "listWorkflows", workflows.ListWorkflowsRequest{ .parent = parent, .page_size = 5, .filter = "a=b" }, .GET, "/v1/" ++ parent ++ "/workflows?pageSize=5&filter=a%3Db&" ++ alt, "");
    try check(&client, server, "getWorkflow", workflows.GetWorkflowRequest{ .name = name, .revision_id = "000001-a4d" }, .GET, "/v1/" ++ name ++ "?revisionId=000001-a4d&" ++ alt, "");
    try check(&client, server, "createWorkflow", workflows.CreateWorkflowRequest{
        .parent = parent,
        .workflow = .{
            .description = "d",
            .source_code = .{ .source_contents = "main:" },
            .call_log_level = .log_none,
        },
        .workflow_id = "w",
    }, .POST, "/v1/" ++ parent ++ "/workflows?workflowId=w&" ++ alt, "{\"description\":\"d\",\"sourceContents\":\"main:\",\"callLogLevel\":3}");
    // The name comes from inside the workflow, which is also the body.
    try check(&client, server, "updateWorkflow", workflows.UpdateWorkflowRequest{
        .workflow = .{ .name = name, .description = "e" },
        .update_mask = .{ .paths = &.{"description"} },
    }, .PATCH, "/v1/" ++ name ++ "?updateMask=description&" ++ alt, "{\"name\":\"" ++ name ++ "\",\"description\":\"e\"}");
    try check(&client, server, "deleteWorkflow", workflows.DeleteWorkflowRequest{ .name = name }, .DELETE, "/v1/" ++ name ++ "?" ++ alt, "");
    try check(&client, server, "listWorkflowRevisions", workflows.ListWorkflowRevisionsRequest{ .name = name, .page_size = 5 }, .GET, "/v1/" ++ name ++ ":listRevisions?pageSize=5&" ++ alt, "");
    try testing.expectEqual(6, server.requestCount());
}

test "both pagers walk workflows across pages" {
    const server = try fake.FakeServer.create(gpa, io, null, struct {
        fn handle(_: ?*anyopaque, _: Allocator, index: usize, _: fake.Recorded) anyerror!fake.Reply {
            if (index % 2 == 0) return .{ .body = "{\"workflows\":[{\"name\":\"a\"}],\"nextPageToken\":\"two\"}" };
            return .{ .body = "{\"workflows\":[{\"name\":\"b\"}]}" };
        }
    }.handle);
    defer server.destroy();
    var client = try connect(server);
    defer client.deinit();

    var all = client.listWorkflowsPager(.{ .parent = parent }, .{});
    defer all.deinit();
    try testing.expectEqualStrings("a", (try all.nextItem()).?.name);
    try testing.expectEqualStrings("b", (try all.nextItem()).?.name);
    try testing.expectEqual(null, try all.nextItem());

    var revisions = client.listWorkflowRevisionsPager(.{ .name = name }, .{});
    defer revisions.deinit();
    try testing.expectEqualStrings("a", (try revisions.nextItem()).?.name);
    try testing.expectEqualStrings("b", (try revisions.nextItem()).?.name);
    try testing.expectEqual(null, try revisions.nextItem());
    try testing.expectEqualStrings("/v1/" ++ name ++ ":listRevisions?pageToken=two&" ++ alt, server.request(3).target);
}

/// A create that finishes at the second check, and a delete that finishes at once.
fn runOperations(_: ?*anyopaque, _: Allocator, index: usize, _: fake.Recorded) anyerror!fake.Reply {
    const type_prefix = "{\"@type\":\"type.googleapis.com/google.cloud.workflows.v1.";
    const start = "{\"name\":\"" ++ operation_name ++ "\",\"metadata\":" ++ type_prefix ++ "OperationMetadata\"," ++
        "\"createTime\":\"2024-02-29T12:34:56Z\",\"target\":\"" ++ name ++ "\",\"verb\":\"create\",\"apiVersion\":\"v1\"}";
    return switch (index) {
        0, 1 => .{ .body = start ++ "}" },
        2 => .{ .body = start ++ ",\"done\":true,\"response\":" ++ type_prefix ++ "Workflow\"," ++
            "\"name\":\"" ++ name ++ "\",\"state\":1,\"revisionId\":\"000001-a4d\",\"sourceContents\":\"main:\"}}" },
        else => .{ .body = "{\"name\":\"" ++ operation_name ++ "\",\"done\":true," ++
            "\"response\":{\"@type\":\"type.googleapis.com/google.protobuf.Empty\"}}" },
    };
}

test "a workflow is created and deleted through operations" {
    const server = try fake.FakeServer.create(gpa, io, null, runOperations);
    defer server.destroy();
    var client = try connect(server);
    defer client.deinit();

    var created = try client.createWorkflow(.{ .parent = parent, .workflow_id = "w", .workflow = .{} }, .{});
    defer created.deinit();
    try testing.expectEqualStrings(operation_name, created.name);
    try testing.expectEqualStrings("create", created.metadata.?.verb);
    try testing.expectEqual(1709210096, created.metadata.?.create_time.?.seconds);
    try testing.expect(!try created.poll(.{}));

    // Finish waiting through a second object, as another process would.
    var resumed = try client.createWorkflowOperation(created.name);
    defer resumed.deinit();
    var workflow = try resumed.wait(.{});
    defer workflow.deinit();
    try testing.expectEqualStrings(name, workflow.value.name);
    try testing.expectEqual(.active, workflow.value.state);
    try testing.expectEqualStrings("main:", workflow.value.source_code.?.source_contents);
    try testing.expectEqual(.GET, server.request(2).method);
    try testing.expectEqualStrings("/v1/" ++ operation_name ++ "?" ++ alt, server.request(2).target);

    var deleted = try client.deleteWorkflow(.{ .name = name }, .{});
    defer deleted.deinit();
    try deleted.wait(.{});
    try testing.expectEqual(4, server.requestCount());
}
```

- [ ] **Step 2: Run the test to verify it fails**

Run: `zig build test --summary all`
Expected: the `workflows` suite fails with `src/generated/google/cloud/workflows/v1.zig:1:1: error: unable to load "v1.zig": FileNotFound`.

- [ ] **Step 3: Configure the service and generate its module**

Patch `tools/generator/services.zon`:

```diff
diff --git a/tools/generator/services.zon b/tools/generator/services.zon
index 63cb1fe..b72fffe 100644
--- a/tools/generator/services.zon
+++ b/tools/generator/services.zon
@@ -19,5 +19,12 @@
             .service_config = "google/cloud/secretmanager/v1/secretmanager_grpc_service_config.json",
             .module = "google_cloud_secretmanager_v1",
         },
+        .{
+            .proto_files = .{"google/cloud/workflows/v1/workflows.proto"},
+            .service = "google.cloud.workflows.v1.Workflows",
+            .service_config = "google/cloud/workflows/v1/workflows_grpc_service_config.json",
+            .service_yaml = "google/cloud/workflows/v1/workflows_v1.yaml",
+            .module = "google_cloud_workflows_v1",
+        },
     },
 }
```

Run:

```bash
zig build generate -Dregenerate
git status --porcelain -- src/generated
```

Expected: `protoc` warns that `workflows.proto` does not use its import of `empty.proto`, which is harmless. The second command prints only `?? src/generated/google/cloud/workflows/`: no existing file changed. The new file has 478 lines.

- [ ] **Step 4: Run the test to verify it passes**

Run: `zig build test --summary all`
Expected: all steps succeed; `workflows` 3 pass.

- [ ] **Step 5: Commit**

```bash
git add build.zig src/generated/google/cloud/workflows/v1.zig tests/workflows_test.zig tools/generator/services.zon
git commit -m "Add a Cloud Workflows client"
```

---

### Task 6: Live test for Cloud Workflows

**Implements:** R15

**Files:**
- Create: `tests/live_workflows.zig`
- Modify: `build.zig` — the `-Dlocation` description, `live_workflows`, the `test-live-workflows` step

**Interfaces:**
- Consumes: the `Workflows` client from Task 5; `Settling.init(io)` and `Settling.pause()` from `tests/support/Settling.zig`; `addLiveTest(b, name, path, target, optimize, imports)` in `build.zig`.
- Produces: the build step `test-live-workflows`.

- [ ] **Step 1: Verify that the step is missing**

Run: `zig build test-live-workflows`
Expected: FAIL with `no such step: test-live-workflows`.

- [ ] **Step 2: Implement**

Patch `build.zig`:

```diff
diff --git a/build.zig b/build.zig
index 4226a9a..e0d5c6d 100644
--- a/build.zig
+++ b/build.zig
@@ -72,7 +72,7 @@ pub fn build(b: *std.Build) !void {
     const optimize = b.standardOptimizeOption(.{});
     const regenerate = b.option(bool, "regenerate", "Fetch googleapis (about 170 MB) and allow the generate steps") orelse false;
     const project = b.option([]const u8, "project", "Google Cloud project for the live tests");
-    const location = b.option([]const u8, "location", "Region for test-live-scheduler (default: us-central1)") orelse "us-central1";
+    const location = b.option([]const u8, "location", "Region for test-live-scheduler and test-live-workflows (default: us-central1)") orelse "us-central1";
 
     const wkt = b.addModule("google_cloud_wkt", .{
         .root_source_file = b.path("src/wkt/root.zig"),
@@ -214,8 +214,11 @@ pub fn build(b: *std.Build) !void {
     test_step.dependOn(&live.step);
     const live_scheduler = addLiveTest(b, "live_scheduler", "tests/live_scheduler.zig", target, optimize, &test_imports);
     test_step.dependOn(&live_scheduler.step);
+    const live_workflows = addLiveTest(b, "live_workflows", "tests/live_workflows.zig", target, optimize, &test_imports);
+    test_step.dependOn(&live_workflows.step);
     const live_step = b.step("test-live", "Run against the real Secret Manager API (needs -Dproject=<id>)");
     const live_scheduler_step = b.step("test-live-scheduler", "Run against the real Cloud Scheduler API (needs -Dproject=<id>)");
+    const live_workflows_step = b.step("test-live-workflows", "Run against the real Cloud Workflows API (needs -Dproject=<id>)");
     if (project) |id| {
         const run = b.addRunArtifact(live);
         run.addArg(id);
@@ -225,9 +228,14 @@ pub fn build(b: *std.Build) !void {
         run_scheduler.addArgs(&.{ id, location });
         run_scheduler.has_side_effects = true;
         live_scheduler_step.dependOn(&run_scheduler.step);
+        const run_workflows = b.addRunArtifact(live_workflows);
+        run_workflows.addArgs(&.{ id, location });
+        run_workflows.has_side_effects = true;
+        live_workflows_step.dependOn(&run_workflows.step);
     } else {
         live_step.dependOn(&b.addFail("usage: zig build test-live -Dproject=<Google Cloud project ID>").step);
         live_scheduler_step.dependOn(&b.addFail("usage: zig build test-live-scheduler -Dproject=<Google Cloud project ID> [-Dlocation=<region>]").step);
+        live_workflows_step.dependOn(&b.addFail("usage: zig build test-live-workflows -Dproject=<Google Cloud project ID> [-Dlocation=<region>]").step);
     }
 
     const generate_step = b.step("generate", "Regenerate src/generated/ (needs -Dregenerate)");
```

Create `tests/live_workflows.zig`:

```zig
//! Creates, updates and deletes one workflow in a real project. The workflow is
//! never run. Run it with:
//!   zig build test-live-workflows -Dproject=<id> [-Dlocation=<region>]
//!
//! The project needs the Workflows API (workflows.googleapis.com) and a service
//! account for the workflow: by default the Compute Engine one, which the
//! caller must be allowed to use.

const std = @import("std");
const auth = @import("google_cloud_auth");
const gax = @import("google_cloud_gax");
const workflows = @import("google_cloud_workflows_v1");
const Settling = @import("support/Settling.zig");
const Client = workflows.Workflows;

const source =
    \\main:
    \\  steps:
    \\    - done:
    \\        return: "hello from google-cloud-zig"
    \\
;
const description = "zig live test";
const wait_limit: std.Io.Duration = .fromSeconds(5 * 60);

pub fn main(init: std.process.Init) !u8 {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 3 or args[1].len == 0 or args[2].len == 0) {
        std.debug.print("usage: zig build test-live-workflows -Dproject=<Google Cloud project ID> [-Dlocation=<region>]\n", .{});
        return 2;
    }

    var auth_diagnostics: auth.Diagnostics = .{};
    var adc = auth.ApplicationDefault.init(init.gpa, init.io, init.environ_map, .{ .diagnostics = &auth_diagnostics }) catch |err| {
        std.debug.print("credentials: {t}: {s}\n", .{ err, auth_diagnostics.message() });
        return 1;
    };
    defer adc.deinit();
    var client = try Client.init(.{
        .gpa = init.gpa,
        .io = init.io,
        .credentials = adc.credentials(),
    });
    defer client.deinit();

    var diagnostics: gax.Diagnostics = .init(init.gpa);
    defer diagnostics.deinit();
    run(init.arena.allocator(), init.io, &client, args[1], args[2], &diagnostics) catch |err| {
        std.debug.print("FAILED: {t}: {s}\n", .{ err, diagnostics.message });
        return 1;
    };
    std.debug.print("live test passed\n", .{});
    return 0;
}

pub fn run(
    arena: std.mem.Allocator,
    io: std.Io,
    client: *Client,
    project: []const u8,
    location: []const u8,
    diagnostics: *gax.Diagnostics,
) !void {
    const options: gax.CallOptions = .{ .diagnostics = diagnostics };
    const wait_options: gax.WaitOptions = .{ .timeout = wait_limit, .diagnostics = diagnostics };
    var random: [8]u8 = undefined;
    io.random(&random);
    const workflow_id = try std.fmt.allocPrint(arena, "zig-live-{x:0>16}", .{std.mem.readInt(u64, &random, .little)});
    const parent = try std.fmt.allocPrint(arena, "projects/{s}/locations/{s}", .{ project, location });
    const name = try std.fmt.allocPrint(arena, "{s}/workflows/{s}", .{ parent, workflow_id });

    std.debug.print("1. create {s}\n", .{name});
    // Registered first, because a create that fails here may still have
    // succeeded on the server.
    var deleted = false;
    defer if (!deleted) delete(client, name, .{}, .{ .timeout = wait_limit }) catch |err| {
        std.debug.print("could not delete the workflow ({t}); if it exists, remove it with:\n" ++
            "  gcloud workflows delete {s} --project={s} --location={s}\n", .{ err, workflow_id, project, location });
    };
    var creating = try client.createWorkflow(.{
        .parent = parent,
        .workflow_id = workflow_id,
        .workflow = .{ .source_code = .{ .source_contents = source } },
    }, options);
    defer creating.deinit();
    var created = try creating.wait(wait_options);
    defer created.deinit();
    if (created.value.state != .active) return error.UnexpectedState;
    if (!std.mem.endsWith(u8, created.value.name, workflow_id)) return error.WrongName;
    const metadata = creating.metadata orelse return error.MissingMetadata;
    if (!std.mem.endsWith(u8, metadata.target, workflow_id)) return error.WrongTarget;

    std.debug.print("2. read it back\n", .{});
    var read = try client.getWorkflow(.{ .name = name }, options);
    defer read.deinit();
    switch (read.value.source_code orelse return error.MissingSource) {
        .source_contents => |contents| if (!std.mem.eql(u8, contents, source)) return error.WrongSource,
    }

    std.debug.print("3. update its description, and wait by the operation's name\n", .{});
    const operation_name = started: {
        var updating = try client.updateWorkflow(.{
            .workflow = .{ .name = name, .description = description },
            .update_mask = .{ .paths = &.{"description"} },
        }, options);
        defer updating.deinit();
        break :started try arena.dupe(u8, updating.name);
    };
    var resumed = try client.updateWorkflowOperation(operation_name);
    defer resumed.deinit();
    var updated = try resumed.wait(wait_options);
    defer updated.deinit();
    if (!std.mem.eql(u8, updated.value.description, description)) return error.WrongDescription;

    std.debug.print("4. find it by listing\n", .{});
    const settling: Settling = .init(io);
    while (!try isListed(client, parent, workflow_id, options)) {
        if (!try settling.pause()) return error.NotListed;
    }

    std.debug.print("5. delete it\n", .{});
    try delete(client, name, options, wait_options);
    deleted = true;
    while (try exists(client, name, options)) {
        if (!try settling.pause()) return error.StillExists;
    }
}

/// Deletes the workflow and waits until that is done. A missing one counts as
/// deleted.
fn delete(client: *Client, name: []const u8, options: gax.CallOptions, wait_options: gax.WaitOptions) !void {
    var deleting = client.deleteWorkflow(.{ .name = name }, options) catch |err| switch (err) {
        error.NotFound => return,
        else => |e| return e,
    };
    defer deleting.deinit();
    deleting.wait(wait_options) catch |err| if (err != error.NotFound) return err;
}

fn isListed(client: *Client, parent: []const u8, workflow_id: []const u8, options: gax.CallOptions) !bool {
    var pager = client.listWorkflowsPager(.{ .parent = parent, .page_size = 100 }, options);
    defer pager.deinit();
    while (try pager.nextItem()) |workflow| {
        // The project may come back as its number.
        if (std.mem.endsWith(u8, workflow.name, workflow_id)) return true;
    }
    return false;
}

fn exists(client: *Client, name: []const u8, options: gax.CallOptions) !bool {
    var response = client.getWorkflow(.{ .name = name }, options) catch |err| switch (err) {
        error.NotFound => return false,
        else => |e| return e,
    };
    response.deinit();
    return true;
}
```

- [ ] **Step 3: Verify the usage message and that the program compiles**

Run: `zig build test-live-workflows`
Expected: exit 1 with `usage: zig build test-live-workflows -Dproject=<Google Cloud project ID> [-Dlocation=<region>]`.

Run: `zig build test --summary all`
Expected: all steps succeed, including `compile exe live_workflows`. Do not run the program itself; the maintainer does that.

- [ ] **Step 4: Commit**

```bash
git add build.zig tests/live_workflows.zig
git commit -m "Add a live test for Cloud Workflows"
```

---

### Task 7: README and final checks

**Implements:** R16, and the "All" acceptance criterion

**Files:**
- Modify: `README.md`

**Interfaces:**
- Consumes: the API from Tasks 2 and 5 and the step from Task 6.
- Produces: nothing.

`README.md` comes from pull request #6. If it is missing on this branch, stop and report BLOCKED: the maintainer has to merge that pull request, and then this branch has to be rebased onto `main`.

- [ ] **Step 1: Check that the README is there**

Run: `test -f README.md && grep -c "long-running operations are not supported" README.md`
Expected: `1`.

- [ ] **Step 2: Update it**

Patch `README.md`:

````diff
diff --git a/README.md b/README.md
index 2c9c6da..78cbac2 100644
--- a/README.md
+++ b/README.md
@@ -11,6 +11,7 @@ product.
 |---|---|---|
 | Secret Manager | `google_cloud_secretmanager_v1` | `SecretManagerService` |
 | Cloud Scheduler | `google_cloud_scheduler_v1` | `CloudScheduler` |
+| Cloud Workflows | `google_cloud_workflows_v1` | `Workflows` |
 
 ## Requirements
 
@@ -114,6 +115,35 @@ while (try pager.nextItem()) |secret| {
 
 An item is valid until the next call to `nextItem`.
 
+## Wait for a long-running operation
+
+Some methods only start work that continues on the server. They return an
+operation, and its `wait` gives the result:
+
+```zig
+var operation = try client.createWorkflow(.{
+    .parent = "projects/my-project/locations/us-central1",
+    .workflow_id = "my-workflow",
+    .workflow = .{ .source_code = .{ .source_contents = source } },
+}, .{});
+defer operation.deinit();
+
+var workflow = try operation.wait(.{});
+defer workflow.deinit();
+std.debug.print("created {s}\n", .{workflow.value.name});
+```
+
+- `wait` has no time limit unless you set `.timeout`. A limit stops only the
+  waiting: the operation continues, and you can call `wait` again.
+- If a check on the operation fails and its retries do too, `wait` returns that
+  error, such as `error.Unavailable`. You can call `wait` again then as well.
+- If the operation itself failed, `wait` returns the error for its status, such
+  as `error.AlreadyExists`.
+- `poll` checks once, and `operation.metadata` holds the latest progress.
+- To continue in another process, save `operation.name` and pass it to
+  `client.createWorkflowOperation`.
+- Deleting a workflow is an operation too, but its `wait` returns nothing.
+
 ## Time limits and retries
 
 Each method's defaults come from Google's published configuration. You can
@@ -141,8 +171,8 @@ is one: if a delete works but its reply is lost, the retry gives `error.NotFound
 - The workarounds for standard library bugs apply only to the standard
   `std.Io.Threaded`. With another `Io`, or one that wraps it, calls may outlast
   their time limits, and connections on macOS may fail.
-- Streaming and long-running operations are not supported, so services that need
-  them cannot be generated yet.
+- Streaming is not supported, so services that need it cannot be generated yet.
+- Long-running operations cannot be cancelled or listed.
 
 ## Development
 
@@ -152,6 +182,7 @@ is one: if a delete works but its reply is lost, the retry gives `error.NotFound
 | `zig build generate -Dregenerate` | Regenerates `src/generated/` |
 | `zig build test-live -Dproject=<id>` | Tests Secret Manager against the real API |
 | `zig build test-live-scheduler -Dproject=<id>` | Tests Cloud Scheduler against the real API |
+| `zig build test-live-workflows -Dproject=<id>` | Tests Cloud Workflows against the real API |
 
 Regenerating needs `protoc` and downloads about 170 MB. The live tests create
 resources in your project and delete them afterwards.
````

- [ ] **Step 3: Compile the example in a separate project**

Create an empty directory outside the repository with these three files. Replace `<repository>` with the relative path from that directory to the repository.

`build.zig.zon`:

```zig
.{
    .name = .consumer,
    .version = "0.0.0",
    .fingerprint = 0x705b37278eb77870,
    .minimum_zig_version = "0.17.1",
    .dependencies = .{ .google_cloud = .{ .path = "<repository>" } },
    .paths = .{""},
}
```

`build.zig`:

```zig
const std = @import("std");
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{}); const optimize = b.standardOptimizeOption(.{});
    const exe = b.addExecutable(.{ .name = "app", .root_module = b.createModule(.{ .root_source_file = b.path("src/main.zig"), .target = target, .optimize = optimize }) });
    const google_cloud = b.dependency("google_cloud", .{ .target = target, .optimize = optimize });
    for ([_][]const u8{ "google_cloud_auth", "google_cloud_gax", "google_cloud_workflows_v1" }) |name| exe.root_module.addImport(name, google_cloud.module(name));
    b.installArtifact(exe);
}
```

`src/main.zig`:

```zig
const std = @import("std");
const auth = @import("google_cloud_auth");
const workflows = @import("google_cloud_workflows_v1");
const source = "main:\n  steps: []\n";

pub fn main(init: std.process.Init) !void {
    var adc = try auth.ApplicationDefault.init(init.gpa, init.io, init.environ_map, .{});
    defer adc.deinit();
    var client = try workflows.Workflows.init(.{ .gpa = init.gpa, .io = init.io, .credentials = adc.credentials() });
    defer client.deinit();

var operation = try client.createWorkflow(.{
    .parent = "projects/my-project/locations/us-central1",
    .workflow_id = "my-workflow",
    .workflow = .{ .source_code = .{ .source_contents = source } },
}, .{});
defer operation.deinit();

var workflow = try operation.wait(.{});
defer workflow.deinit();
std.debug.print("created {s}\n", .{workflow.value.name});

    var resumed = try client.createWorkflowOperation(operation.name);
    defer resumed.deinit();
}
```

Run there: `zig build`
Expected: exit 0. Do not run the program.

- [ ] **Step 4: Run the final checks**

Run, in the repository:

```bash
zig fmt --check build.zig src tests/*.zig tools
zig build test --summary all --cache-dir "$(mktemp -d)"
zig build test --summary all --cache-dir "$(mktemp -d)" -Doptimize=ReleaseSafe
zig build generate -Dregenerate
zig build generate -Dregenerate
git status --porcelain -- src/generated
git diff --stat main -- src/generated
```

Expected: `zig fmt` prints nothing. Both test runs report `181/181 tests passed`. `git status` prints nothing. The last command lists only `src/generated/google/cloud/workflows/v1.zig`.

- [ ] **Step 5: Commit**

```bash
git add README.md
git commit -m "Document long-running operations"
```

## After the Tasks

These need the maintainer:

- Run `zig build test-live-workflows -Dproject=<id>`. The project needs the Workflows API and a service account that the workflow can use.
- Push the branch; CI then runs the suite on Linux and macOS.
