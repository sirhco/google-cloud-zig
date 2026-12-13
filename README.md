# google-cloud-zig

Google Cloud client libraries for Zig, generated from Google's published
[API definitions](https://github.com/googleapis/googleapis). They use REST and
JSON over `std.http`, and depend only on the Zig standard library.

This is an early version, and its API may change. It is not an official Google
product.

| Service | Module | Client |
|---|---|---|
| Secret Manager | `google_cloud_secretmanager_v1` | `SecretManagerService` |
| Cloud Scheduler | `google_cloud_scheduler_v1` | `CloudScheduler` |

## Requirements

- Zig 0.17.1 exactly. The library works around bugs in that version's standard
  library, so other versions are not supported.
- Linux or macOS. Windows is not supported.

## Install

Add the package to your project:

```sh
zig fetch --save git+https://github.com/sirhco/google-cloud-zig
```

Or point `build.zig.zon` at a local clone:

```zig
.dependencies = .{
    .google_cloud = .{ .path = "../google-cloud-zig" },
},
```

Then import the modules you need in `build.zig`, where `exe` is your program:

```zig
const google_cloud = b.dependency("google_cloud", .{ .target = target, .optimize = optimize });
for ([_][]const u8{
    "google_cloud_auth",
    "google_cloud_gax",
    "google_cloud_secretmanager_v1",
}) |name| exe.root_module.addImport(name, google_cloud.module(name));
```

## Sign in

`auth.ApplicationDefault` looks for credentials in this order:

1. The file named by `GOOGLE_APPLICATION_CREDENTIALS`.
2. The file written by `gcloud auth application-default login`.
3. The metadata server, on Compute Engine, GKE and Cloud Run.

For local development, run `gcloud auth application-default login` once.
Service account key files and workload identity federation are not supported yet.

## Read a secret

This program prints the size of a secret's latest version. Replace
`my-project` and `my-secret` with your own.

```zig
const std = @import("std");
const auth = @import("google_cloud_auth");
const gax = @import("google_cloud_gax");
const secretmanager = @import("google_cloud_secretmanager_v1");

pub fn main(init: std.process.Init) !void {
    var adc = try auth.ApplicationDefault.init(init.gpa, init.io, init.environ_map, .{});
    defer adc.deinit();

    var client = try secretmanager.SecretManagerService.init(.{
        .gpa = init.gpa,
        .io = init.io,
        .credentials = adc.credentials(),
    });
    defer client.deinit();

    var diagnostics: gax.Diagnostics = .init(init.gpa);
    defer diagnostics.deinit();

    var response = client.accessSecretVersion(
        .{ .name = "projects/my-project/secrets/my-secret/versions/latest" },
        .{ .diagnostics = &diagnostics },
    ) catch |err| {
        std.debug.print("{t}: {s}\n", .{ err, diagnostics.message });
        return err;
    };
    defer response.deinit();

    const payload = response.value.payload orelse return error.MissingPayload;
    std.debug.print("the secret has {d} bytes\n", .{payload.data.len});
}
```

- `response.deinit()` frees everything in the response.
- One client can serve many concurrent calls. Do not move it after its first call.
- Errors name the cause, such as `error.NotFound` or `error.PermissionDenied`.
  `diagnostics` is optional and adds the server's message.

## List with a pager

List methods have a pager that fetches each page when it is needed:

```zig
var pager = client.listSecretsPager(.{ .parent = "projects/my-project" }, .{});
defer pager.deinit();
while (try pager.nextItem()) |secret| {
    std.debug.print("{s}\n", .{secret.name});
}
```

An item is valid until the next call to `nextItem`.

## Time limits and retries

Each method's defaults come from Google's published configuration. You can
override them for one call, as here, or for a whole client in its options:

```zig
var secret = try client.getSecret(
    .{ .name = "projects/my-project/secrets/my-secret" },
    .{
        .timeout = .fromSeconds(5),
        .retry = .{ .max_attempts = 3, .retryable = &.{.unavailable} },
    },
);
defer secret.deinit();
```

The time limit covers the whole call: signing in, every attempt, and the waits
between them. Only some methods retry by default. Cloud Scheduler's `deleteJob`
is one: if a delete works but its reply is lost, the retry gives `error.NotFound`.

## Known limits

- Looking up a host name can overrun a time limit by several seconds on macOS,
  and on Linux in programs that link libc.
- The workarounds for standard library bugs apply only to the standard
  `std.Io.Threaded`. With another `Io`, or one that wraps it, calls may outlast
  their time limits, and connections on macOS may fail.
- Streaming and long-running operations are not supported, so services that need
  them cannot be generated yet.

## Development

| Command | What it does |
|---|---|
| `zig build test` | Runs all offline tests |
| `zig build generate -Dregenerate` | Regenerates `src/generated/` |
| `zig build test-live -Dproject=<id>` | Tests Secret Manager against the real API |
| `zig build test-live-scheduler -Dproject=<id>` | Tests Cloud Scheduler against the real API |

Regenerating needs `protoc` and downloads about 170 MB. The live tests create
resources in your project and delete them afterwards.

To add a service, list it in `tools/generator/services.zon`, and add its protos
and modules to `build.zig`. The generator stops with an explanation if the
service needs something it does not support.

## License

[MIT](LICENSE). The code in `src/generated/` is derived from googleapis, which
is under the [Apache License 2.0](LICENSE-APACHE).
