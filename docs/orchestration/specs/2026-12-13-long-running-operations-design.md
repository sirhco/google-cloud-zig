# Long-Running Operations Design

## Goal

Let generated clients call methods that return `google.longrunning.Operation`, wait for the result with the right Zig type, and pick an operation up again by name. Prove it by adding Cloud Workflows, whose create, update and delete methods are long-running.

## Context

The first slice (`docs/orchestration/specs/2026-12-12-secret-manager-slice-design.md`) excluded long-running operations. What exists today:

- `tools/generator/model.zig`: `Model.addService` rejects any method whose output is `.google.longrunning.Operation` with "long-running operations are not supported". `markReachable` rejects unknown `google.protobuf.*` types. `wellKnown` covers `Any`, `Duration`, `Empty`, `FieldMask` and `Timestamp`.
- `tools/generator/descriptor.zig`: `decodeMethod` reads only the `google.api.http` method option (72295728). `Binding` holds a verb, path and body.
- `tools/generator/service_config.zig`: `Settings` and `Retry` hold a method's timeout and retry policy.
- `tools/generator/writer.zig`: `writeService`, `writeMethod` (which also writes the pager type and function) and `writeMethodConstant` (which writes one `gax.Method`).
- `tools/generator/generate.zig`: `generate.Service` describes one requested service. `tools/generator/main.zig` reads `services.zon` into `Config` and each service config relative to the service config root, which is the googleapis tree.
- `src/gax/Transport.zig`: `call` returns `gax.Response(T)`, `callEmpty` returns nothing. The effective time limit is the call's, else the client's (`Transport.timeout`), else the method's. The same order applies to the retry policy.
- `src/auth/cancel_safe.zig`: in Debug builds, std can drop a task's pending cancellation while the default allocator allocates or frees. `Transport.safe` (a `CancelSafeAllocator`) protects against that. `Transport.call` allocates through it, and hands the finished response over to the caller's allocator (`Transport.gpa`) last. `Transport.http_client.io` is the matching protected `Io`.
- `src/gax/errors.zig`: `Error`, `Code` (declared in the order of the canonical numbers 1 to 16), `Failure` and `Diagnostics` with `reset`, `clear` and `record`.
- `src/gax/pager.zig`: `Pager`, the existing pattern for an object that a client method returns and that borrows the transport.
- `src/wkt/json.zig`: `decode` ignores unknown fields. `wkt.Any` keeps the text of its JSON object.
- `tests/golden/`: `library.proto` with its expected output in `expected/`, and the rejection cases. `reject_operation.proto` checks today's rejection; its method has no `operation_info`.
- `build.zig`: `generated_modules`, `proto_files`, `reject_cases`, `failure_cases`, `addLiveTest`, and the `-Dproject` and `-Dlocation` options (`-Dlocation` defaults to `us-central1`).
- `tests/support/fake_server.zig`, `tests/support/Settling.zig`, and `tests/support/lossy_allocator.zig`, an allocator that drops cancellations on purpose.
- `src/gax/binding.zig`: `parsePath` does not support `**` in path templates; using one is a compile error.

Facts about googleapis at the pinned commit, checked on 2026-12-13:

- `google.longrunning.operation_info` is method option 1049, with `response_type` = 1 and `metadata_type` = 2. About 2,800 methods set it. 723 have the response type `google.protobuf.Empty`. No response type is another `google.protobuf` type. 64 have the metadata type `google.protobuf.Struct` or `Any`.
- The HTTP address of `GetOperation` is not in the service's protos. It is in the service YAML file (`type: google.api.Service`), under `http:` → `rules:`, as the rule with selector `google.longrunning.Operations.GetOperation`. 237 files have that rule, and all 237 use only the line forms listed under "Service YAML reader" below. 24 of their path lines contain `**`.
- `google/longrunning/longrunning_grpc_service_config.json` gives `GetOperation` a 10s timeout and 5 attempts on `UNAVAILABLE`, with 0.5s initial backoff, 10s maximum and multiplier 2.0.
- `google/cloud/workflows/v1/`: `workflows.proto` defines `Workflows` with 6 methods. `CreateWorkflow` and `UpdateWorkflow` have the response type `Workflow`, `DeleteWorkflow` has `google.protobuf.Empty`, and all three have the metadata type `OperationMetadata`. `workflows_v1.yaml` binds `GetOperation` to `/v1/{name=projects/*/locations/*/operations/*}` and does not offer `CancelOperation`.
- `workflows_grpc_service_config.json` names the service `google.cloud.workflows.v1`, without `Workflows`, so its entries match no method. Our generator's defaults therefore apply: 60s and no retries.

Reference: `googleapis/google-cloud-rust` also waits without a time limit by default. Unlike this design, it keeps checking after temporary errors, and slows down to one check a minute.

## Scope and Non-Goals

- In: starting an operation, checking it, waiting for it, typed results and metadata, and resuming by name.
- In: the generator, runtime, tests and README changes this needs, and Cloud Workflows as the first service.
- Out: cancelling, deleting and listing operations on the server, and `WaitOperation`. Workflows does not offer cancelling, so it could not be tested for real.
- Out: operations whose metadata type is `google.protobuf.Struct` or `Any`; the generator rejects them.
- Out: services whose `GetOperation` address contains `**`; the generator rejects them.
- Out: Compute-style operations that do not use `google.longrunning.Operation`.
- Out: Cloud Tasks and other services, and running workflows (the separate Workflow Executions API).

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

## Requirements

**Generator**

- R1: A method that returns `google.longrunning.Operation` is generated as a function that returns an operation object typed with the method's response and metadata types. The response and metadata types count as used by the service, so they and what they refer to are generated; `google.longrunning.Operation` itself is not, unless something else refers to it.
- R2: For each such method the client also gets a function that makes the same operation object from a saved operation name, without sending a request.
- R3: The address for checking operations, including additional bindings, comes from the service YAML file that `services.zon` names. By default a check has a 10s timeout and 5 attempts on `UNAVAILABLE` with 0.5s initial backoff, 10s maximum backoff and multiplier 2.0. The client's `timeout` and `retry` override these, as for any call.
- R4: The generator exits non-zero and names the cause when a long-running method has no `operation_info` or an incomplete one, when `operation_info` names a type that is missing or is a `google.protobuf` type other than `Empty`, when a service has a long-running method but no YAML file in `services.zon`, when the YAML file cannot be read, and when it has no usable `GetOperation` rule, which includes a path containing `**`.

**Runtime**

- R5: `wait` returns the result with the method's response type, owned by the caller. For the response type `Empty` it returns nothing.
- R6: Without a time limit, `wait` continues until the operation is done, a check fails, or the calling task is cancelled.
- R7: With a time limit, `wait` returns within 2 seconds of the limit, with `error.DeadlineExceeded` unless a check failed before the limit; then R10 applies. The host name lookup limitation documented on `CallOptions.timeout` applies here too. The operation object stays usable, and a later `wait` can succeed.
- R8: The first check comes after the initial interval (1s by default), and each later interval is 1.5 times the one before, up to the maximum interval (20s by default). Both can be set per wait. An operation made from a saved name is checked at once. An operation known to be done sends no request.
- R9: If the operation failed, `wait` returns the error for its status code, and the diagnostics, if given, hold its message and details.
- R10: If a check fails after its own retries, `wait` and `poll` return that error, and the operation object stays usable.
- R11: `poll` checks once and returns whether the operation is done. After `poll` or `wait`, `metadata` holds the latest metadata, or null if the service sent none.
- R12: Cancelling the calling task stops `wait` promptly with `error.Canceled`, during a check, between checks, and while a response is processed, also when the caller's allocator drops cancellations. The operation object stays usable.
- R13: If an operation is done without a result, or its `response` object does not decode into the response type, `poll` returns true and `wait` returns `error.InvalidResponse`. If the body of a check is not a valid operation, or its metadata does not decode into the metadata type, both return `error.InvalidResponse`. An operation with the response type `Empty` may omit its response.

**Cloud Workflows**

- R14: `google_cloud_workflows_v1.Workflows` has all 6 methods and pagers for `listWorkflows` and `listWorkflowRevisions`.
- R15: `zig build test-live-workflows -Dproject=<id> [-Dlocation=<region>]` creates, reads, updates and deletes a workflow in a real project through operations, including one resumed by name. It never runs the workflow, and it deletes it even if an earlier step fails. Without `-Dproject` it exits non-zero with usage text.
- R16: `README.md` lists Workflows, shows how to wait for an operation, and no longer says that long-running operations are unsupported.

## Design

### Public API

```zig
var operation = try client.createWorkflow(.{
    .parent = "projects/my-project/locations/us-central1",
    .workflow_id = "my-workflow",
    .workflow = .{ .source_code = .{ .source_contents = source } },
}, .{});
defer operation.deinit();

var workflow = try operation.wait(.{});
defer workflow.deinit();
// workflow.value is a Workflow.
```

`CallOptions` given to `createWorkflow` apply only to the request that starts the operation.

Resuming, for example in another process:

```zig
var operation = try client.createWorkflowOperation(saved_name);
```

### `gax.Operation` — `src/gax/operation.zig`

A generic type, used like `gax.Pager`:

```zig
pub fn Operation(comptime Result: type, comptime Metadata: type, comptime get_method: Method) type
```

Public fields, which callers only read:

- `name: []const u8`: the operation's name, copied once by `start` or `fromName`, never changed by later responses, and valid until `deinit`.
- `metadata: ?Metadata`: the latest metadata, valid until the next `poll`, `wait` or `deinit`.

Functions:

- `start(transport: *Transport, comptime method: Method, request: anytype, options: CallOptions) Error!Self` sends the request that starts the operation. Only generated code uses it.
- `fromName(transport: *Transport, name: []const u8) Allocator.Error!Self` copies the name and sends nothing. A name that does not fit the service's address gives `error.InvalidRequest` at the first check.
- `poll(operation: *Self, options: CallOptions) Error!bool` checks once. It returns true without a request if the operation is already known to be done. A failed operation is also done: `poll` returns true and `wait` reports the error.
- `wait(operation: *Self, options: WaitOptions)` returns `Error!void` if `Result` is `wkt.Empty`, else `Error!Response(Result)`. Each call decodes its own copy of the result, so it can be called again.
- `deinit(operation: *Self) void` frees the object. It does not affect the operation on the server.

The object borrows the transport, so the client must outlive it and must not move. One operation object must not be used by several tasks at once; several objects may share a client.

`WaitOptions` is in the same file and exported from `src/gax/root.zig`:

```zig
pub const WaitOptions = struct {
    /// Limits the wait, not the operation. Null waits until it is done.
    timeout: ?Io.Duration = null,
    /// The pause before the first check. Each later one is half as long again.
    initial_interval: Io.Duration = .fromSeconds(1),
    max_interval: Io.Duration = .fromSeconds(20),
    diagnostics: ?*Diagnostics = null,
};
```

**Wire format.** gax declares a private struct for the JSON of `google.longrunning.Operation`: `name`, `metadata: ?wkt.Any`, `done`, and a oneof of `error` (code, message, details) and `response: wkt.Any`. The object keeps the latest one in its own arena. After a successful check the new state replaces the old one; after a failed check the old state stays.

**Memory and cancellation.** Everything the object allocates or frees, including `name`, each state and its metadata, goes through `transport.safe.allocator()`, and `wait` sleeps on `transport.http_client.io`. Otherwise a cancellation could get lost between checks, and a wait without a limit would go on. `Transport.call` returns a response whose arena already belongs to `transport.gpa`, so the object must switch that arena back to the safe allocator before it decodes metadata into it or frees it. Only the result that `wait` returns is handed over to `transport.gpa`, as the last step, as `Transport.call` does.

`Diagnostics` has its own arena on the caller's allocator, and `Transport.execute` writes to it after every failed attempt. `Transport.execute` and `wait` therefore make their `Diagnostics` calls with cancellation protection (`io.swapCancelProtection(.blocked)`, restored afterwards). This also closes the same small gap for ordinary calls.

**Typed values.** `response` and `metadata` are JSON objects holding `@type` and the message's fields. They are decoded with `wkt.json.decode` into `Result` and `Metadata`; `@type` is ignored like any unknown field. `metadata` is decoded when a state arrives. If it cannot be decoded, the call returns `error.InvalidResponse`, and the old state stays.

**Starting.** A start response that is not done and has no name gives `error.InvalidResponse`.

**`wait`.**

1. Reset the diagnostics. Compute the deadline on the `.awake` clock if there is a time limit.
2. If the state is done, go to step 5. If no state is held (an object from `fromName`), go to step 4.
3. Sleep for the interval, or until the deadline if that is sooner. If the deadline has passed, return `error.DeadlineExceeded` with the message "the operation is still running". The interval starts at `min(initial_interval, max_interval)` and after each sleep becomes `min(interval × 1.5, max_interval)`.
4. Check once through `Transport.call`. The time limit is the client's or else the method's, reduced to what is left until the deadline. If nothing is left, return as in step 3 without a request. If the deadline passes during the check, the check returns `error.DeadlineExceeded` with the transport's own message, "the call exceeded its time limit". A failed check returns its error. If the operation is not done, go to step 3.
5. If the result is an error, record it in the diagnostics and return the error for its code. Otherwise decode the response.

Intervals have no random part: a wait is one request at a time, spread out by the work's own duration. An interval of zero checks continuously and is the caller's choice.

**Failed operations.** `Code` gets `fromNumber(number: i32) Code`, which maps 1 to 16 to the canonical codes and anything else to `.unknown`. The failure is recorded with `Diagnostics.record`, with the `http_status` the diagnostics already hold: null when `wait` made no check. Callers can tell a failed operation from a failed check because `poll` returns true without a request after the former.

### Generator

**Descriptor reader.** `descriptor.Method` gets `operation: ?OperationInfo`, with `response_type` and `metadata_type`, read from method option 1049.

**Service YAML reader — `tools/generator/service_yaml.zig`.** It takes the text of a service YAML file and returns the bindings of one selector. It is not a general YAML parser. It reads only the top-level `http:` section, finds the line `  - selector: <name>`, and accepts exactly these lines until the next `  - selector:` line or the end of the section; blank lines are skipped:

```
    get: '<path>'
    additional_bindings:
    - get: '<path>'
```

Any other line in the rule, a rule without a first `get`, a path containing `**`, or a missing rule is an error. Other rules are skipped without checking.

**Model.** For a long-running method, `addService` resolves `response_type` and `metadata_type`: first relative to the method's package, then as a fully qualified name. It marks them reachable in place of the method's output. Rejections (R4), checked in this order and each prefixed with the proto element:

- "the method has no google.longrunning.operation_info", also when either type is empty
- "operation_info: <name> is not supported", for a name that starts with `google.protobuf.` other than `google.protobuf.Empty`, whether or not its file is imported
- "operation_info refers to a missing type: <name>"

**Configuration.** `services.zon` entries get an optional `service_yaml`, relative to the service config root like `service_config`. `generate.Service` gets the file's text as `?[]const u8`. A service with a long-running method is rejected with "long-running operations need service_yaml in services.zon" if it is null, and with "the service YAML has no usable HTTP rule for google.longrunning.Operations.GetOperation" if the reader fails. The text is not looked at for services without long-running methods.

**Writer.** For `CreateWorkflow` it writes:

```zig
/// (the method's comment)
///
/// Returns once the operation has started. Its wait() gives the result.
pub fn createWorkflow(client: *Workflows, request: _root.CreateWorkflowRequest, options: gax.CallOptions) gax.Error!CreateWorkflowOperation {
    return .start(&client.transport, methods.create_workflow, request, options);
}

pub const CreateWorkflowOperation = gax.Operation(_root.Workflow, _root.OperationMetadata, methods.get_operation);

/// Continues an operation that createWorkflow started, from its name.
pub fn createWorkflowOperation(client: *Workflows, name: []const u8) std.mem.Allocator.Error!CreateWorkflowOperation {
    return .fromName(&client.transport, name);
}
```

The header imports `std` only in files that need it. `methods` gets one `get_operation` constant per service, written by the existing `writeMethodConstant` from the YAML bindings and the fixed settings in R3. If a service declares its own `GetOperation` method, the names clash and the existing check for invalid Zig rejects the service; 3 protos in googleapis declare one.

### Cloud Workflows

`services.zon` and `build.zig` get an entry for `google.cloud.workflows.v1.Workflows`: `workflows.proto`, `workflows_grpc_service_config.json`, `workflows_v1.yaml` and module `google_cloud_workflows_v1` at `google/cloud/workflows/v1.zig`.

### Testing

- **Generator unit tests:** `service_yaml_test.zig` for the reader; `model_test.zig` for type resolution and rejections.
- **Golden:** `library.proto` gets one long-running method with a message result and one with `Empty`. `library.yaml` holds the `GetOperation` rule with an additional binding. `reject_operation` keeps its proto and expects the new message. New failure cases cover a missing `service_yaml` entry, an unreadable file and a file without the rule. The expected output is compiled by `golden_output_test.zig`.
- **Runtime:** `tests/operation_test.zig` runs `gax.Operation` against the fake server with intervals of a few milliseconds.
- **Workflows:** `tests/workflows_test.zig` checks the request of each method, as `scheduler_test.zig` does, and one operation from start to result.
- **Live:** `tests/live_workflows.zig`, described next.

**Live test.** It uses a random name, `zig-live-<16 random hex digits>`, and a workflow whose only step returns a constant. Steps: create it and wait; get it and check its source; update its description, then finish waiting through an operation made from the saved name; list it; delete it and wait; check that getting it gives `error.NotFound`. Each wait has a 5 minute limit. Cleanup is registered before the create request. Unless the test has already deleted the workflow, cleanup starts the deletion and waits for it, for at most 5 minutes. `error.NotFound` counts as deleted. If starting or waiting fails, the test prints the `gcloud workflows delete` command. Like the other live tests, the offline suite compiles it but does not run it.

## Acceptance Criteria

- R1 → The golden output has a typed function for both long-running methods and no `longrunning` file; it compiles.
- R2 → An `operation_test.zig` test makes an operation from a name, checks that the server saw no request, then waits for its result.
- R3 → The golden output holds both YAML bindings and the stated timeout and retry values in `get_operation`. The R10 test shows that the client's retry policy overrides them.
- R4 → One test per listed case checks the rejection message: `reject_operation`, `model_test.zig` cases for an incomplete `operation_info`, a missing type and an unsupported type, `failure_cases` for the YAML cases, and a `service_yaml_test.zig` case for `**`.
- R5 → Tests under `std.testing.allocator` decode a message result and free it with only `deinit`; an `Empty` operation's `wait` compiles with a `void` result.
- R6 → A test with default `timeout` gets its result after the server has answered "not done" 5 times.
- R7 → With a server that never finishes the operation and a 200ms limit, and again with a server that never answers the check, `wait` returns `error.DeadlineExceeded` in under 2 seconds. A second `wait` on the first object succeeds once the server reports it done.
- R8 → A unit test checks the sequence of default intervals: 1, 1.5, 2.25 … up to 20 seconds. A server test counts requests: none for an operation that is done when it starts, and one for a resumed operation that is done.
- R9 → An operation that ends with code 6 gives `error.AlreadyExists`, with the server's message and one detail in the diagnostics. A code of 99 gives `error.Unknown`.
- R10 → With the client's retry policy set to none, a 503 for one check gives `error.Unavailable` from `wait`, and the next `wait` succeeds.
- R11 → A test calls `poll` twice and checks the returned values and the changed metadata; another checks null metadata.
- R12 → Tests cancel a `wait` during a long interval and during a check that never answers. Both give `error.Canceled` in under 2 seconds, and a later `wait` succeeds. Another test uses `lossy_allocator` and a server that keeps answering "not done" with metadata, and cancels at 12 or more different moments, with diagnostics given and some checks answered with a 503 that is retried; each gives `error.Canceled` in under 2 seconds.
- R13 → Tests cover a done operation without a result and one whose `response` object has a field of the wrong type (`poll` gives true, `wait` the error), a body that is not an operation, malformed metadata (both give the error), and an `Empty` operation without a response.
- R14 → `workflows_test.zig` checks the verb, path, query and body of all 6 methods and walks both pagers.
- R15 → `zig build test-live-workflows -Dproject=<id>` passes when the maintainer runs it; without `-Dproject` it exits non-zero with usage text.
- R16 → `README.md` has the Workflows row and an operation example that compiles in a separate project.
- All → `zig build test` passes from an empty cache in Debug and ReleaseSafe. `zig build generate -Dregenerate`, run twice, leaves `git status --porcelain -- src/generated` unchanged, and files of other services are identical to those on `main`. CI passes on both platforms.

## Risks

- **A wait without a limit can last forever** if the server never finishes the operation. This was chosen deliberately; `WaitOptions.timeout` documents it, and cancelling the task always works.
- **An outage longer than one check's retries ends a wait.** The error returns to the caller, who can call `wait` again. The README example section says so.
- **The YAML format may change** when googleapis is updated. The reader rejects what it does not recognise, so this shows up as a generator error, not as a wrong address.
- **The live test may lack permissions.** A workflow runs as a service account, by default the project's Compute Engine one, which may not exist or may not be usable by the caller. Failures print the server's message. The test creates one workflow and deletes it.
- **`README.md` is in pull request #6**, which is not merged yet. R16 needs it, so that pull request goes in first.
