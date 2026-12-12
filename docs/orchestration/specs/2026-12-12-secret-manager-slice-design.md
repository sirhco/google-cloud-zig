# Secret Manager End-to-End Slice Design

## Goal

Build the first working slice of Google Cloud client libraries for Zig: a generator that turns Google's published protos into a Zig Secret Manager client, plus the minimal runtime and auth needed to call the real API. The slice proves the generated API's shape before it is repeated across many services.

## Context

The repository (`google-cloud-zig`) contains only `LICENSE` (MIT, 2026 Chris Olson). There is no existing code to preserve.

External facts this design relies on, checked on 2026-12-12:

- **Zig 0.17.1 std** (`std_dir` from `zig env`):
  - `std.http.Client` speaks HTTP/1.1, takes an `io: Io` field, pools connections, and has no per-request timeout. `Request.RedirectBehavior` has `.unhandled`.
  - `std.crypto.tls.Client` has no ALPN support, so gRPC over std TLS is not possible.
  - `std.Io` provides `Select`, `Mutex`, `sleep`, `random`, `Duration.fromSeconds` and `Clock`. `Select.concurrent` can fail with `error.ConcurrencyUnavailable`. Cancelled work returns `error.Canceled`.
  - `@typeInfo` struct information is exposed as parallel arrays (`field_names`, `field_types`, `field_attrs`).
  - Package manifests accept only `url` or `path` dependency locations (`compiler/Maker/Package/Manifest.zig`); there is no way to depend on a subdirectory of a remote repository. `lazy` dependencies exist, and `Build.dependencyLazy` (which replaces the deprecated `lazyDependency`) and `Build.addUpdateSourceFiles` are available. Dependencies are unpacked into `zig-pkg/` in the project root.
  - `std.process.Init` carries `environ_map: *Environ.Map`.
- **googleapis** (`github.com/googleapis/googleapis`, Apache-2.0), `google/cloud/secretmanager/v1/`:
  - `service.proto` defines `SecretManagerService` with 17 unary methods, each with a `google.api.http` rule and one additional (regional) binding. It uses messages from `google.iam.v1` (which uses `google.type.Expr`).
  - `resources.proto` uses `google.rpc.Status` (which has `repeated google.protobuf.Any`), Timestamp, Duration, maps, `oneof`, `bytes`, and an `optional int64`.
  - `operations_service.proto` defines `SecretOperationsService`, several of whose methods return `google.longrunning.Operation`.
  - `secretmanager_grpc_service_config.json` gives all methods a 60s timeout. Only `AccessSecretVersion` has a retry policy: 5 attempts, 2s initial backoff, 60s maximum, multiplier 2.0, on `UNAVAILABLE` and `RESOURCE_EXHAUSTED`.
  - `BUILD.bazel` sets `rest_numeric_enums = True` and `transport = "grpc+rest"`.
- **Reference architecture:** `googleapis/google-cloud-rust` `ARCHITECTURE.md` (REST/JSON first; separate wkt, gax, auth and generated layers; custom ProtoJSON).

## Scope and Non-Goals

- In: all 17 `SecretManagerService` methods over REST/JSON, including pagination for `ListSecrets` and `ListSecretVersions`.
- In: a Zig generator fed by `protoc` descriptor sets; generated code is committed.
- In: ADC with user login (`authorized_user`) and metadata server credentials.
- In: per-call timeout, retries, and error details; unit, golden, local-server and live tests; CI.
- Out: `SecretOperationsService` and long-running operations (later sub-project).
- Out: service account keys, workload identity federation, impersonation, ID tokens, API keys (later auth spec; ADC reports them as unsupported).
- Out: gRPC, streaming, HTTP/2, HTTP proxies, mTLS, universe domains, emulator environment variables.
- Out: `google.cloud.location` and other mixins declared in service YAML files.
- Out: generating any service other than Secret Manager; release automation; Windows support.
- Out: zeroing secret payloads in memory after use.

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

## Requirements

**Generator**

- R1: `zig build generate -Dregenerate` produces every file under `src/generated/` from the pinned googleapis commit, and running it twice gives byte-identical output. Without `-Dregenerate`, `zig build generate` fails with a message giving the full command, and no build step fetches googleapis.
- R2: The generator emits only messages and enums reachable from the configured services' methods, one module per proto package.
- R3: The generator exits non-zero, naming the offending proto element, when a configured service uses a streaming method, a method returning `google.longrunning.Operation`, a method without a `google.api.http` rule, a map with non-string keys, or a `google.protobuf` type other than Timestamp, Duration, FieldMask, Empty and Any; or when a file defining the service or a reachable message or enum is not proto3. Other imported files, such as `descriptor.proto`, are not checked.
- R4: Proto comments on services, methods, messages, fields and enum values appear as `///` comments on the matching Zig declarations.

**Client API**

- R5: `google_cloud_secretmanager_v1.SecretManagerService` has one method per RPC (17), named in lowerCamelCase, taking a request struct and a `gax.CallOptions`.
- R6: A method whose response is not `google.protobuf.Empty` returns `gax.Response(T)`, whose single `deinit` frees all memory of that response. A method returning `Empty` returns `void`.
- R7: `listSecretsPager` and `listSecretVersionsPager` iterate by page (`nextPage`) and by item (`nextItem`), and stop after a page with an empty `next_page_token`.
- R8: One client may be used from several tasks at once.

**Wire format**

- R9: Messages are encoded and decoded using the ProtoJSON rules listed under Design, "ProtoJSON codec".
- R10: Unknown response fields are ignored. Enum values unknown to the library are preserved as their integer value.
- R11: Each request uses the first `google.api.http` binding whose path variables all match the request. If none match, the call returns `error.InvalidRequest` without sending anything, and the diagnostics message names the fields involved.

**Calls**

- R12: Failed RPCs return the Zig error for their canonical status code. When `CallOptions.diagnostics` is set, it holds the HTTP status, message, details and attempt count.
- R13: Each call has one total time limit covering authentication, all attempts and backoff. Exceeding it returns `error.DeadlineExceeded`. The default comes from the service config (60s for all 17 methods).
- R14: Default retry policies come from the service config, so only `accessSecretVersion` retries by default. Timeout and retry policy can be overridden per client and per call; per call wins. A policy with `max_attempts = 1` disables retries.
- R15: Cancelling the calling task returns `error.Canceled`, and no request continues in the background.
- R16: Redirects are not followed.

**Auth**

- R17: ADC looks in order at `GOOGLE_APPLICATION_CREDENTIALS`, the gcloud well-known file, then the metadata server. If the variable is set and non-empty, its file is the only candidate: a missing, unreadable or malformed file gives `error.InvalidCredentials` and an unsupported type gives `error.UnsupportedCredentialType`. An empty variable counts as unset. The metadata server is tried only when the well-known file does not exist; if that file exists but is bad, the same errors apply.
- R18: Access tokens are cached and refreshed when less than 225 seconds of validity remain, with at most one refresh in flight per credential. If a refresh fails while the cached token is still valid, the cached token is used.
- R19: When a quota project is known, requests carry `x-goog-user-project`. `GOOGLE_CLOUD_QUOTA_PROJECT` overrides the file's `quota_project_id`.
- R20: Client initialisation returns `error.InsecureEndpoint` for an `http://` endpoint unless the credentials declare `allows_insecure_endpoint`. Of the library's credential types, only `Anonymous` does.

**Quality**

- R21: `zig build test` runs all unit, golden and local-server tests with no network access beyond loopback and no leaks under `std.testing.allocator`.
- R22: `zig build test-live -Dproject=<id>` runs a create, add version, access, list, update and delete cycle against the real API using ADC. Without `-Dproject` it fails with a usage message. No other build step runs it.
- R23: CI on Linux and macOS checks formatting (of `build.zig`, `src`, `tools` and `tests` only), builds, tests, and that regenerating leaves `src/generated/` unchanged, with no new or leftover files.

## Design

### Layout

| Path | Module | Purpose |
|---|---|---|
| `src/wkt/` | `google_cloud_wkt` | Well-known types and the ProtoJSON codec |
| `src/auth/` | `google_cloud_auth` | Credentials, ADC, token cache |
| `src/gax/` | `google_cloud_gax` | Call options, errors, retry, URL binding, transport, pager |
| `src/generated/google/cloud/secretmanager/v1.zig` | `google_cloud_secretmanager_v1` | Generated client and messages |
| `src/generated/google/iam/v1.zig`, `google/rpc.zig`, `google/type.zig` | `google_iam_v1`, `google_rpc`, `google_type` | Generated shared messages |
| `tools/generator/` | (executable) | Descriptor set to Zig |
| `tools/generator/services.zon` | — | Services to generate |
| `tests/` | — | Golden protos, local-server tests, live test |
| `.github/workflows/ci.yml` | — | CI |

It is one package with many modules, because Zig cannot depend on a subdirectory of a remote repository. All services therefore share a version.

### wkt

Hand-written types: `Timestamp` and `Duration` (`seconds: i64`, `nanos: i32`), `FieldMask` (`paths: []const []const u8`, snake_case), `Empty`, `Any` (the raw JSON object text, re-emitted verbatim), and `Map(V)` (`entries: []const Entry`, with `get(key) ?V`; the last duplicate wins). Map keys in this slice are strings; the generator rejects other key types.

**Zig mapping for generated messages**

| Proto | Zig field |
|---|---|
| Scalar or enum, no `optional` | Plain type with a proto3 default: `name: []const u8 = ""` |
| `optional` scalar | `?T = null` |
| Message | `?T = null`, or `?*const T = null` when the type is recursive |
| `repeated T` | `[]const T = &.{}` |
| `map<string, V>` | `wkt.Map(V) = .{}` |
| `oneof foo` | `foo: ?FooOneof = null`, where `FooOneof` is a nested `union(enum)` |
| Enum | Non-exhaustive `enum(i32)`; values are the proto names in lower snake_case, without prefix stripping |

Field names keep their proto spelling, quoted with `@""` when they are Zig keywords. Nested types are nested declarations. Type references are written in full from a file-level root constant, so a nested `State` never clashes with another `State`.

Each message carries a small metadata declaration recording only what Zig types cannot express: `bytes` fields (otherwise indistinguishable from `string`) and JSON names that differ from the standard lowerCamelCase form.

### ProtoJSON codec

`wkt.json` encodes and decodes any generated message through `comptime` reflection plus that metadata. Rules:

- Field names are written as their JSON name; both the JSON name and the proto name are accepted when reading.
- Fields without presence are omitted when equal to their default; `?T` fields are omitted when null. JSON `null` reads as the default.
- 64-bit integers are written as strings; strings and numbers are accepted for every integer type. Out-of-range values are errors.
- `bytes` is written as padded standard base64; standard and URL-safe alphabets, padded or not, are accepted.
- `float` and `double` use `"NaN"`, `"Infinity"` and `"-Infinity"` for non-finite values.
- Enums are written as integers. Integers and known names are accepted; an unknown name decodes as the zero value.
- `Timestamp` is RFC 3339 in UTC with 0, 3, 6 or 9 fractional digits; offsets are accepted when reading. `Duration` is decimal seconds ending in `s`. `FieldMask` is a comma-separated string of lowerCamelCase paths.
- More than one set member of the same `oneof` is an error. An unrecognised member is ignored like any unknown field.

All decoded memory comes from the arena passed to the decoder.

### auth

`Credentials` is a pointer-and-vtable interface with one operation, `getHeaders(arena, diagnostics: ?*auth.Diagnostics) auth.Error![]const std.http.Header`, and one constant property, `allows_insecure_endpoint: bool` (R20). `auth.Diagnostics` holds a message only.

- `Anonymous` returns no headers. It exists for tests and custom endpoints.
- `AuthorizedUser` exchanges `client_id`, `client_secret` and `refresh_token` for an access token at `https://oauth2.googleapis.com/token`.
- `MetadataServer` requests `/computeMetadata/v1/instance/service-accounts/default/token` with `Metadata-Flavor: Google`, from `GCE_METADATA_HOST` if set, otherwise `metadata.google.internal`.
- `TokenCache` implements R18 for both, holding an `Io.Mutex` across the refresh so that waiting tasks reuse its result. Expiry is measured on the `.boot` clock, which keeps counting while the machine is suspended.

`ApplicationDefault.init(gpa, io, environ_map, options)` performs the lookup in R17 and owns the credential it finds. Its `options` are `diagnostics: ?*auth.Diagnostics = null`, which receives the messages described below, and the internal address overrides used by tests; `credentials()` returns the interface and `deinit` frees it. The well-known file is `$CLOUDSDK_CONFIG/application_default_credentials.json` if that variable is set, otherwise `$HOME/.config/gcloud/application_default_credentials.json`. The metadata step sends a probe, limited to 3 seconds, and requires the `Metadata-Flavor: Google` response header.

Errors: `CredentialsUnavailable` (nothing found; the message suggests `gcloud auth application-default login`), `UnsupportedCredentialType` (the message names the type), `InvalidCredentials` (malformed or unreadable file, or a missing file named by `GOOGLE_APPLICATION_CREDENTIALS`), `TokenRefreshRejected` (token endpoint returned 4xx, such as `invalid_grant`), `TokenRefreshFailed` (network error or 5xx), `ConcurrencyUnavailable` (the `Io` implementation cannot enforce the probe's time limit), plus `OutOfMemory` and `Canceled`. Messages may include the token endpoint's `error` and `error_description` fields, never the rest of the body.

### gax

**Client use**

```zig
var adc = try auth.ApplicationDefault.init(gpa, io, environ_map, .{});
defer adc.deinit();

var client = try secretmanager.SecretManagerService.init(.{
    .gpa = gpa,
    .io = io,
    .credentials = adc.credentials(),
});
defer client.deinit();

var diag: gax.Diagnostics = .init(gpa);
defer diag.deinit();
var resp = try client.getSecret(
    .{ .name = "projects/my-project/secrets/db-password" },
    .{ .timeout = .fromSeconds(10), .diagnostics = &diag },
);
defer resp.deinit();
std.log.info("{s}", .{resp.value.name});
```

- `ClientOptions`: `gpa`, `io`, `credentials` (borrowed; must outlive the client), `endpoint` (default `https://secretmanager.googleapis.com`, from `google.api.default_host`), `timeout` and `retry` overrides.
- `CallOptions`: `timeout: ?Io.Duration`, `retry: ?RetryPolicy`, `diagnostics: ?*Diagnostics`; all default to null, meaning "use the client override, else the method default".
- `Response(T)`: `value: T`, an arena, and `deinit`.
- `RetryPolicy`: `max_attempts: u32`, `initial_backoff: Io.Duration`, `max_backoff: Io.Duration`, `multiplier: f64`, and `retryable: []const Code`, where `gax.Code` enumerates the canonical codes.
- `Method`: the constant the generator emits for each RPC: name, HTTP verb, bindings (path template and body selector), default timeout and default retry policy. Generated methods are one-line calls passing their `Method` to the transport.

**URL binding.** In path templates, `*` matches one non-empty segment without `/`, and nested variables such as `{secret.name=...}` read through message fields. Values are percent-encoded except unreserved characters and the `/` separators between matched segments. With `body: "*"` everything not in the path goes in the body; with `body: "field"` that field is the body. With a named body or no body, all remaining set fields become query parameters, named by JSON name; nested messages use dotted names and repeated scalars repeat the parameter. `FieldMask`, `Timestamp` and `Duration` are each one parameter holding their ProtoJSON string, for example `updateMask=labels,topics` before percent-encoding. Parameter names and values are percent-encoded except for unreserved characters, so that example is sent as `updateMask=labels%2Ctopics`. Every request ends with the parameter `%24alt=json%3Benum-encoding%3Dint` (that is, `$alt=json;enum-encoding=int`), so enums arrive as integers (R10).

**Transport.** One call proceeds as follows:

1. Compute the deadline from the total timeout on the `.awake` clock.
2. Build the URL and body once.
3. Run an attempt, which gets auth headers, sends the request and reads the response, in an `Io.Select` against the deadline. Whichever loses is cancelled and awaited before returning (R13, R15). If the `Io` implementation cannot run tasks concurrently, return `error.ConcurrencyUnavailable`.
4. On a retryable error, wait for the backoff and repeat. The wait is uniformly random between 0 and `min(max, initial × multiplier^(n−1))` after attempt n. If the wait would pass the deadline, return the last error immediately.

Headers: `Authorization` and `x-goog-user-project` from credentials, `Content-Type: application/json` when there is a body, `User-Agent: google-cloud-zig/0.1.0 zig/0.17.1`, and `Accept-Encoding: identity`. Response bodies over 64 MiB return `error.ResponseTooLarge`.

**Errors.** `gax.Error` has one member for each non-OK canonical code: `InvalidArgument`, `NotFound`, `AlreadyExists`, `PermissionDenied`, `Unauthenticated`, `ResourceExhausted`, `FailedPrecondition`, `Aborted`, `OutOfRange`, `Unimplemented`, `Internal`, `Unavailable`, `DataLoss`, `DeadlineExceeded`, `Unknown`, and `RpcCancelled` (renamed so it is not confused with `error.Canceled`). It also has `InvalidRequest`, `InvalidResponse`, `ResponseTooLarge`, `ConcurrencyUnavailable`, `OutOfMemory` and `Canceled`.

- A response body with `error.status` selects the code. Without one, the HTTP status does: 400 InvalidArgument, 401 Unauthenticated, 403 PermissionDenied, 404 NotFound, 409 Aborted, 429 ResourceExhausted, 499 RpcCancelled, 500 Internal, 501 Unimplemented, 502 and 503 Unavailable, 504 DeadlineExceeded, anything else not 2xx (including 3xx) Unknown.
- Connection, TLS and I/O failures map to `Unavailable`.
- `TokenRefreshFailed` maps to `Unavailable`; other auth errors except `ConcurrencyUnavailable`, `OutOfMemory` and `Canceled` (which pass through) map to `Unauthenticated`, with the auth message copied into the diagnostics.

`Diagnostics` holds `http_status: ?u16` (null when no response was received), `message`, `details: []const wkt.Any` and `attempts: u32`. It owns its memory and is reset at the start of every call that uses it.

**Pager.** The generator emits a pager for a method whose request has `page_size` and `page_token` and whose response has `next_page_token` and a repeated message field (the first by field number is the item field). `nextPage() !?Response(T)` gives the caller ownership of the page. `nextItem() !?*const Item` keeps the page inside the pager, and the item is valid until the next call or `deinit`. A pager uses one of the two styles; mixing them is asserted against. The request's memory is borrowed and must outlive the pager. Call options, including the timeout, apply to each page request.

### Generator

`zig build generate -Dregenerate` runs `protoc --descriptor_set_out --include_imports --include_source_info` on the pinned googleapis tree, then the generator, then writes results with `addUpdateSourceFiles`. Zig resolves `dependencyLazy` while configuring the build, whichever step was asked for, so `build.zig` calls it only when `-Dregenerate` is set. The generator never imports modules from `src/generated/`, so it still builds when that directory is missing. `.gitignore` covers `zig-pkg/`, `.zig-cache/` and `zig-out/`. The units:

- **Descriptor reader:** a small protobuf binary decoder for the parts of `descriptor.proto` in use, plus the `google.api.http` and `google.api.default_host` extensions.
- **Model:** resolves type names, computes reachability (R2), detects recursion and pagination, merges defaults from the gRPC service config JSON, and rejects unsupported input (R3).
- **Writer:** prints Zig from the model, in descriptor order, and formats it with `std.zig`'s formatter.

`services.zon` lists, for each service: its proto files, the fully qualified service name, the service config path and the output module. The build reads no environment variables and puts no timestamps in output.

### Testing

- **Unit:** codec rules, URL binding, retry schedule (injected randomness), ADC lookup (temporary directories and a constructed environment map), token cache.
- **Golden:** small protos in `tests/golden/` with expected Zig output, plus rejection cases. Their compiled descriptor sets are committed beside them as `.binpb` files, and `zig build test` reads only those. `zig build golden-descriptors -Dregenerate` rebuilds them with `protoc` and the pinned googleapis imports; without the option it fails the same way as `generate` (R1).
- **Local server:** the generated client against `std.http.Server` on loopback with anonymous credentials. Token endpoint and metadata addresses can be redirected through options marked as internal.
- **Live:** creates `zig-live-<16 random hex digits>` with automatic replication and a 3600s TTL, so an interrupted run cleans itself up, and always attempts deletion.

## Acceptance Criteria

- R1 → CI runs `zig build generate -Dregenerate` twice; `git status --porcelain -- src/generated` prints nothing after each. `zig build generate` alone exits non-zero with the message, and `zig build test`, run with an empty global cache and no `zig-pkg/` directory, creates no googleapis package in either.
- R2 → Golden test with an unreachable message, whose expected output omits it; `src/generated/google/iam/v1.zig` contains no `PolicyDelta`.
- R3 → One rejection test per listed case checks the exit code and that the message names the element.
- R4 → Golden test output contains the expected `///` lines for each listed kind of element.
- R5 → A local-server test calls all 17 methods and checks the HTTP verb, path, query and body of each.
- R6 → That test passes under `std.testing.allocator` calling only `deinit` on each response; `deleteSecret` compiles with a `void` result.
- R7 → Local-server tests over three pages, including an empty middle page, check item order and request count for both styles.
- R8 → A local-server test runs 16 concurrent calls on one client, and all succeed.
- R9 → Table-driven codec tests with at least one encode and one decode case per rule, plus error cases.
- R10 → Decode tests with an unknown field and an enum value of 9999, which re-encodes as 9999.
- R11 → Binding tests choose the global and the regional path by resource name; an `updateSecret` test expects `updateMask=labels%2Ctopics` in the query; a malformed name gives `error.InvalidRequest`, names the field, and the server sees no request.
- R12 → A table test covers every canonical code and every HTTP fallback; one test checks all four diagnostics fields.
- R13 → With a server that never replies and a 200ms timeout, the call returns `error.DeadlineExceeded` in under 2 seconds. A test checks the generated default is 60s for all 17 methods.
- R14 → Against a server returning 503, `accessSecretVersion` makes 5 attempts and `getSecret` makes 1, using an injected short backoff; override tests cover client and call level.
- R15 → A test cancels an in-flight call, gets `error.Canceled`, and the server sees the connection close.
- R16 → A 302 response returns `error.Unknown`, and the redirect target receives no request.
- R17 → Tests for each lookup step, each error, an empty variable, a variable naming a missing file, and no fall-through from a bad file.
- R18 → Tests with a fake clock and token server: cached use, refresh at the 225s threshold, one refresh for 16 concurrent callers, and fallback to a still-valid token.
- R19 → `getHeaders` tests against the fake token server check the quota header from the file, the environment override, and its absence when unknown. A local-server test with a test-only credential that returns fixed headers and allows insecure endpoints checks that the client forwards them.
- R20 → A unit test checks that `http://` is rejected with user credentials and accepted with anonymous ones.
- R21 → `zig build test` passes on both CI platforms.
- R22 → `zig build test-live -Dproject=<id>` passes on the maintainer's machine with the existing gcloud login, including one call with a 1ms timeout that returns `error.DeadlineExceeded`; without `-Dproject` it exits non-zero with usage text.
- R23 → The CI workflow passes on `ubuntu-latest` and `macos-latest`. It deletes `src/generated/` before regenerating, then requires `git status --porcelain -- src/generated` to print nothing.

## Risks

- **Compile time on large services.** Reflection-based encoding may be slow for services with thousands of messages. Zig analyses only code that is used; measure before adding large services, and generate codecs for hot spots if needed.
- **Stale pooled connections.** A server may close an idle connection just as it is reused, giving `error.Unavailable` on methods that do not retry by default. This follows Google's retry config; callers can opt in to retries, and the behaviour is documented on `RetryPolicy`.
- **std changes.** `std.Io` and `std.http` change between Zig releases. The version is pinned, and use of `std.http` is confined to the gax transport and the auth token requests.
- **Cancellation during TLS or DNS.** If std fails to unblock an operation promptly when cancelled, deadlines would overrun. The R13 and R15 tests cover plain connections; the live test checks a very short timeout over TLS.
- **googleapis download size.** The unpacked package is about 170 MB. It is fetched only when `-Dregenerate` is set, and CI caches it.
- **Live test permissions.** The test needs a project with the Secret Manager API enabled and rights to create secrets. Failures print the server's message so the cause is clear.
