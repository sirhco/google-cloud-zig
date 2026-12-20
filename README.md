# google-cloud-zig

Google Cloud client libraries for Zig, generated from Google's published
[API definitions](https://github.com/googleapis/googleapis). They use REST and
JSON over `std.http`, and depend only on the Zig standard library.

This is an early version, and its API may change. It is not an official Google
product.

It covers 244 Google Cloud APIs: nearly every stable API in Google's
[googleapis](https://github.com/googleapis/googleapis) repository, and 26 that
Google describes only in
[discovery documents](https://github.com/googleapis/discovery-artifact-manager),
such as Cloud Storage, Cloud DNS, Dataflow and Apigee. A module is named after its
API's package and version, so `google.cloud.kms.v1` is `google_cloud_kms_v1`.
[`modules.zon`](src/generated/modules.zon) lists them all, and the
[API documentation](https://sirhco.github.io/google-cloud-zig/) describes every one. `zig build docs`
builds the same documentation into `zig-out/docs`.

These have been tested against the real APIs. The others compile, but have not
been tried:

| Service | Module | Client |
|---|---|---|
| Secret Manager | `google_cloud_secretmanager_v1` | `SecretManagerService` |
| Vertex AI (Gemini) | `google_cloud_aiplatform_v1` | `PredictionService` |
| Artifact Registry | `google_devtools_artifactregistry_v1` | `ArtifactRegistry` |
| Cloud Storage | `google_cloud_storage` | `Client` |
| Cloud DNS | `google_cloud_dns_v1` | `Dns` |
| Cloud Healthcare | `google_cloud_healthcare_v1` | `CloudHealthcare` |
| Pub/Sub | `google_pubsub_v1` | `Publisher`, `Subscriber`, `SchemaService` |
| Cloud Scheduler | `google_cloud_scheduler_v1` | `CloudScheduler` |
| Cloud Tasks | `google_cloud_tasks_v2` | `CloudTasks` |
| Cloud Workflows | `google_cloud_workflows_v1` | `Workflows` |
| BigQuery | `google_cloud_bigquery_v2` | `DatasetService`, `TableService`, `JobService` |
| Compute Engine | `google_cloud_compute_v1` | `Networks`, `Firewalls`, `Disks`, `GlobalOperations`, `ZoneOperations` |
| Cloud KMS | `google_cloud_kms_v1` | `KeyManagementService` |

## Requirements

- Zig 0.17.1 exactly. The library works around bugs in that version's standard
  library, so other versions are not supported.
- Linux or macOS. Windows is not supported.

## Install

Add the library to your `build.zig.zon`. Each fetch pins the commit it got:

```sh
zig fetch --save=google_cloud git+https://github.com/sirhco/google-cloud-zig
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

Outside Google Cloud, such as in GitHub Actions, GitLab or Azure, use
[workload identity federation](https://docs.cloud.google.com/iam/docs/workload-identity-federation).
Point `GOOGLE_APPLICATION_CREDENTIALS` at the credential file that `gcloud` or the
`google-github-actions/auth` action writes; your code stays the same. The identity
token can come from a file or a URL. Identities from AWS, tokens from a program,
and client certificates are not supported yet.

Where neither is possible, point `GOOGLE_APPLICATION_CREDENTIALS` at a
[service account key file](https://docs.cloud.google.com/iam/docs/keys-create-delete).
Prefer the other ways: anyone who gets a copy of the file can use it until the key
is deleted. Keep it out of your repository.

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

## Wait for a long-running operation

Some methods only start work that continues on the server. They return an
operation, and its `wait` gives the result:

```zig
var operation = try client.createWorkflow(.{
    .parent = "projects/my-project/locations/us-central1",
    .workflow_id = "my-workflow",
    .workflow = .{ .source_code = .{ .source_contents = source } },
}, .{});
defer operation.deinit();

var workflow = try operation.wait(.{});
defer workflow.deinit();
std.debug.print("created {s}\n", .{workflow.value.name});
```

- `wait` has no time limit unless you set `.timeout`. A limit stops only the
  waiting: the operation continues, and you can call `wait` again.
- If a check on the operation fails and its retries do too, `wait` returns that
  error, such as `error.Unavailable`. You can call `wait` again then as well.
- If the operation itself failed, `wait` returns the error for its status, such
  as `error.AlreadyExists`. To tell this from a failed check, call `poll`: it
  returns `true` if the operation itself failed.
- `poll` checks once, and `operation.metadata` holds the latest progress.
- To continue in another process, save `operation.name` and pass it to
  `client.createWorkflowOperation`.
- Deleting a workflow is an operation too, but its `wait` returns nothing.
- Batch methods can succeed in part. Then `wait` returns no error, so check
  `operation.metadata`. For Cloud Tasks' `batchCreateTasks`, `failed_requests`
  gives the error for each request by its index. For Artifact Registry's
  `batchDeleteVersions`, `failed_versions` lists the versions that failed.

## Stream a response

Some methods send many responses to one request. They return a stream, whose
`next` gives each response as it arrives. This prints an answer from Gemini:

```zig
var stream = try client.streamGenerateContent(.{
    .model = "projects/my-project/locations/global/publishers/google/models/gemini-3.5-flash-lite",
    .contents = &.{.{ .role = "user", .parts = &.{.{ .data = .{ .text = "Why is the sky blue?" } }} }},
}, .{});
defer stream.deinit();
while (try stream.next()) |response| {
    for (response.candidates) |candidate| {
        const content = candidate.content orelse continue;
        for (content.parts) |part| switch (part.data orelse continue) {
            .text => |text| std.debug.print("{s}", .{text}),
            else => {},
        };
    }
}
```

- A response is valid until the next call to `next`.
- The time limit applies to the wait for the first response, and then to each
  wait for another one. A long stream is not cut off while responses arrive.
- Only failures before the first response are retried. After that, an error from
  `next` ends the stream.
- To stop early, call `deinit`. That closes the connection.
- To use Gemini in one region instead of `global`, name the region in `.model`,
  and set the client's `.endpoint`, such as
  `https://us-central1-aiplatform.googleapis.com`.

## Send and receive messages

Pub/Sub's `Publisher` and `Subscriber` are separate clients. This receives up to
10 messages and acknowledges them:

```zig
var pulled = try subscriber.pull(.{
    .subscription = "projects/my-project/subscriptions/my-subscription",
    .max_messages = 10,
}, .{});
defer pulled.deinit();
for (pulled.value.received_messages) |received| {
    const message = received.message orelse continue;
    std.debug.print("{s}\n", .{message.data});
    try subscriber.acknowledge(.{
        .subscription = "projects/my-project/subscriptions/my-subscription",
        .ack_ids = &.{received.ack_id},
    }, .{});
}
```

- `data` holds plain bytes. The client converts them to and from base64.
- If no message arrives in time, `pull` returns an empty list or
  `error.DeadlineExceeded`. Call it again to keep waiting.
- `publish` retries by default, also after its reply was lost, so a message can
  be published twice. Pub/Sub may deliver a message more than once as well.
- `StreamingPull` needs gRPC, so it is not available.

## Store files in Cloud Storage

The module `google_cloud_storage` uploads from any `std.Io.Reader` and downloads
to any `std.Io.Writer`. This stores a file and reads it back:

```zig
const storage = @import("google_cloud_storage");

var client = try storage.Client.init(.{ .gpa = gpa, .io = io, .credentials = adc.credentials() });
defer client.deinit();

var source = try std.Io.Dir.cwd().openFile(io, "report.pdf", .{});
defer source.close(io);
var read_buffer: [4096]u8 = undefined;
var reader = source.reader(io, &read_buffer);
var object = try storage.upload(&client, .{
    .bucket = "my-bucket",
    .name = "reports/report.pdf",
    .if_generation_match = 0,
    .body = .{ .content_type = "application/pdf" },
}, &reader.interface, .{});
defer object.deinit();

var target = try std.Io.Dir.cwd().createFile(io, "copy.pdf", .{});
defer target.close(io);
var write_buffer: [4096]u8 = undefined;
var writer = target.writer(io, &write_buffer);
const downloaded = try storage.download(&client, .{
    .bucket = "my-bucket",
    .object = "reports/report.pdf",
}, &writer.interface, .{});
std.debug.print("{d} bytes\n", .{downloaded.size});
```

- An upload replaces an object of the same name. With `.if_generation_match = 0`,
  as here, it fails with `error.FailedPrecondition` if there is one. To replace
  only the version you know, pass its `generation`.
- Both continue after a lost connection, and compare checksums. The exception is
  an upload of up to 16 MiB without `.if_generation_match`: it is tried only once,
  because repeating it could replace what someone else has stored meanwhile.
- After an error, the target of a download may hold part of the content.
- The time limit is for a transfer that stalls, not for the whole one.
- An upload needs 16 MiB of memory. `.chunk_size` changes that.
- Content arrives as it is stored, so gzip content is still compressed.

The client has methods for everything else, such as `bucketsInsert`,
`objectsListPager` and `objectsDelete`. Their `body` holds the resource. A patch
changes the fields that are set, and removes those named in `clear`:

```zig
var patched = try client.objectsPatch(.{
    .bucket = "my-bucket",
    .object = "reports/report.pdf",
    .body = .{ .cache_control = "no-store" },
    .clear = &.{ "custom_time", "metadata.draft" },
}, .{});
defer patched.deinit();
```

## Send and receive raw content

Some methods carry data in a format of their own, such as the FHIR resources and
DICOM images of Cloud Healthcare. A request holds it in a `wkt.HttpBody`, with its
type. This stores a patient:

```zig
const healthcare = @import("google_cloud_healthcare_v1");

var client = try healthcare.CloudHealthcare.init(.{ .gpa = gpa, .io = io, .credentials = adc.credentials() });
defer client.deinit();

const store = "projects/my-project/locations/us-central1/datasets/my-dataset/fhirStores/my-store";
var created = try client.projectsLocationsDatasetsFhirStoresFhirCreate(.{
    .parent = store,
    .type = "Patient",
    .body = .{
        .content_type = "application/fhir+json",
        .data = "{\"resourceType\":\"Patient\",\"active\":true}",
    },
}, .{});
defer created.deinit();
std.debug.print("version {s}: {s}\n", .{ created.header("ETag") orelse "unknown", created.data });
```

- The response is a `gax.RawResponse`, with `data`, `content_type`, `http_status`
  and `headers`.
- A streaming method, such as `streamRawPredict` of Vertex AI, returns a
  `gax.RawStream`. Its `next` gives the data as it arrives, in pieces that can
  begin and end anywhere.
- If the service describes an error in a format of its own, that text is the
  `message` of the diagnostics.
- Some methods need an `Accept` header, or take parameters that Google's
  definitions do not list. Every method of a client accepts both:

```zig
var found = try client.projectsLocationsDatasetsDicomStoresSearchForStudies(.{
    .parent = "projects/my-project/locations/us-central1/datasets/my-dataset/dicomStores/images",
    .dicom_web_path = "studies",
}, .{
    .headers = &.{.{ .name = "Accept", .value = "application/dicom+json" }},
    .query = &.{.{ .name = "limit", .value = "10" }},
});
defer found.deinit();
```

## Free-form JSON

Some fields hold any JSON object, such as the `metadata` of an Artifact Registry
version. Their type is `wkt.Struct`, a list of entries with a `get` function:

```zig
if (version.metadata) |metadata| if (metadata.get("mediaType")) |value| switch (value) {
    .string => |text| std.debug.print("{s}\n", .{text}),
    else => {},
};
```

Numbers are 64-bit floats, so integers beyond 2^53 may lose precision.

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
Artifact Registry's and Cloud Workflows' methods, including reads, do not retry
by default; set `.retry` if you want them to.

## Known limits

- Looking up a host name can overrun a time limit by several seconds on macOS,
  and on Linux in programs that link libc.
- The workarounds for standard library bugs apply only to the standard
  `std.Io.Threaded`. With another `Io`, or one that wraps it, calls may outlast
  their time limits, and connections on macOS may fail.
- Methods that are defined only for gRPC, such as those that stream requests, are
  left out. A client's documentation lists any that are missing.
- Except for Cloud Storage, uploads and downloads of content, such as the files in
  Artifact Registry, are not part of the published definitions, so the clients have
  no methods for them.
- Cloud Storage has no signed URLs, batch requests, parallel uploads or
  customer-supplied encryption keys yet.
- Long-running operations cannot be cancelled or listed.
- Compute Engine has its own kind of operation, without this library's `wait`. Use
  the clients `ZoneOperations`, `RegionOperations` and `GlobalOperations` instead.
- Nor do the operations of the APIs that come from discovery documents, such as
  Cloud Storage and Cloud Healthcare. Use the client's method for getting an
  operation, such as `operationsGet` or `projectsLocationsOperationsGet`.
- Compute Engine sends enums by name. A value that this version of the library
  does not know reads as the unset value, such as `.undefined_status`.
- Cloud DNS does not remove single labels of a zone named in `.clear`, such as
  `labels.env`. Read the zone, change its labels, and write it back with
  `managedZonesUpdate`.
- Raw content is held in memory, and a response of more than 64 MiB is an error,
  except in a stream.
- Sign-in always asks for the `cloud-platform` scope. Some methods of Cloud
  Identity, such as those for devices, need another one and will be refused.
- [`services.zon`](tools/generator/services.zon) names the few APIs that are
  missing because their proto files describe only a gRPC API.
- Google does not publish where to check the long-running operations of Analytics
  Hub, so waiting for one may not work.
- Beta versions of APIs are not included.
- A few APIs have no global host. GKE Multi-Cloud, for one, is served from hosts
  such as `https://us-west1-gkemulticloud.googleapis.com`. Set the client's
  `.endpoint` to the host for your region.
- Google's published definitions can lag behind its servers. A response field
  that they do not name yet, such as `maxListSize` in BigQuery Data Transfer, is
  skipped when the response is read.

## Development

| Command | What it does |
|---|---|
| `zig build test` | Runs all offline tests |
| `zig build check-clients` | Compiles every method of every client |
| `zig build generate -Dregenerate` | Regenerates `src/generated/` |
| `zig build conformance -Dregenerate` | Compares every message and method with Google's reference implementations |
| `zig build smoke -Dproject=<id>` | Makes one read-only call to every API and reports which work |
| `zig build test-live -Dproject=<id>` | Tests Secret Manager against the real API |
| `zig build test-live-artifact-registry -Dproject=<id>` | Tests Artifact Registry against the real API |
| `zig build test-live-bigquery -Dproject=<id>` | Tests BigQuery against the real API |
| `zig build test-live-compute -Dproject=<id>` | Tests Compute Engine against the real API |
| `zig build test-live-dns -Dproject=<id>` | Tests Cloud DNS against the real API |
| `zig build test-live-gemini -Dproject=<id>` | Tests Gemini on Vertex AI against the real API |
| `zig build test-live-healthcare -Dproject=<id>` | Tests Cloud Healthcare against the real API |
| `zig build test-live-kms -Dproject=<id>` | Tests Cloud KMS against the real API |
| `zig build test-live-pubsub -Dproject=<id>` | Tests Pub/Sub against the real API |
| `zig build test-live-scheduler -Dproject=<id>` | Tests Cloud Scheduler against the real API |
| `zig build test-live-storage -Dproject=<id>` | Tests Cloud Storage against the real API |
| `zig build test-live-tasks -Dproject=<id>` | Tests Cloud Tasks against the real API |
| `zig build test-live-workflows -Dproject=<id>` | Tests Cloud Workflows against the real API |

[Another live test](docs/live-workload-identity.md) signs in from GitHub Actions
with workload identity.

The live tests create resources in your project and delete them afterwards. Cloud
KMS cannot delete keys, so its test keeps a key ring named `zig-live-test`, adds a
key on each run, and destroys the key's versions at the end. The Gemini test
creates nothing, but sends a few short prompts, which are billed.

Regenerating needs `protoc` and downloads about 170 MB.

The conformance check covers the APIs that have proto files. It fills each message
type and request with sample values: once for each member of its largest oneof,
and once with zero values, three levels deep. It checks that this library reads
the JSON that Google's Python `protobuf` writes, and writes it back the same way,
and that it builds the same URL, query and body as Google's Python clients do with
`google.api_core`, for each URL mapping that a request can reach. It needs Python with the
pinned packages installed:

```sh
python3 -m venv ~/.venvs/google-cloud-zig
~/.venvs/google-cloud-zig/bin/pip install --require-hashes -r tests/conformance/requirements.txt
zig build conformance -Dregenerate -Dpython=$HOME/.venvs/google-cloud-zig/bin/python
```

The few differences it allows are explained in `tests/conformance/check.py`.
The APIs built from discovery documents are not covered.

The smoke run makes one read-only (GET) call to each API in your project, usually
a List call, and prints a table:

| Result | Meaning |
|---|---|
| PASS | The call worked and the response was read |
| WARN | The same, but the response had fields this library does not know |
| REACHED | A call naming something made up got "not found" from the API |
| SKIP | The API is not enabled, billing is off, permission was denied, the location is not supported, or the API is not set up in the project |
| FAIL | Anything else, such as a response that could not be read or a wrong URL |
| NONE | The API has no call the smoke run can make |
| DRY | With `-Ddry-run`: the call and URL it would send; nothing was sent |

```sh
zig build smoke -Dproject=<id> [-Dlocation=us-central1] [-Dzone=us-central1-a] [-Dapis=kms,dns]
zig build smoke -Ddry-run   # prints the URL of each call, and sends nothing
```

It uses Application Default Credentials, so run `gcloud auth application-default login`
first; otherwise every API fails the same way. It exits with an error only if some API fails, and writes the details of every
result other than PASS, NONE and DRY to `zig-out/smoke/report.txt`. Each call names
your project in the header `X-Goog-User-Project`, which with your own gcloud
credentials needs the permission `serviceusage.services.use`, as in the roles
Owner and Editor. Building a program for every API takes a few minutes; `-Dapis`
builds fewer.

To add an API, list its folder of googleapis in `tools/generator/services.zon` and
regenerate. This adds every service in the folder, unless the entry names the ones
to include under `.services`. The generator stops with an explanation if a service
needs something it does not support.

For an API without proto files, save its discovery document in
`tools/generator/discoveries/` and list it under `.discoveries`.

## Reporting problems

Open an [issue](https://github.com/sirhco/google-cloud-zig/issues) for a bug or a missing feature. Report a
security vulnerability privately instead, as [`SECURITY.md`](SECURITY.md) explains.
[`CHANGELOG.md`](CHANGELOG.md) lists the changes in each version.

## License

[MIT](LICENSE). The code in `src/generated/` is derived from googleapis
and discovery-artifact-manager, which are under the [Apache License 2.0](LICENSE-APACHE).
