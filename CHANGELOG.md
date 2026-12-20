# Changelog

All notable changes to this project are listed here. Versions follow
[semantic versioning](https://semver.org/); before 1.0, a minor version may
change the API.

## [0.1.0] - 2026-12-19

The first release.

### Clients

- Clients for 244 Google Cloud APIs, generated from Google's published
  definitions: 218 from the proto files in
  [googleapis](https://github.com/googleapis/googleapis), and 26 from
  discovery documents, such as Cloud Storage, Cloud DNS, Dataflow and Apigee.
- REST and JSON over `std.http`, with only the Zig standard library as a
  dependency.
- Pagers for List methods, `wait` and `poll` for long-running operations,
  streams for methods that send many responses, such as Gemini on Vertex AI,
  and raw content for methods with a format of their own, such as FHIR and
  DICOM in Cloud Healthcare.
- Each method's time limit and retries come from Google's published
  configuration, and can be changed for one call or a whole client.
- Errors name their cause, such as `error.NotFound`, and optional diagnostics
  add the server's message, details and the number of attempts.
- Pub/Sub's `Publisher` and `Subscriber`, which convert message data to and
  from base64.
- `google_cloud_storage`, which uploads from any `std.Io.Reader` and
  downloads to any `std.Io.Writer`, continues after a lost connection, and
  compares checksums.
- API documentation for every module, built by `zig build docs` and published
  at https://sirhco.github.io/google-cloud-zig/.

### Sign-in

- Application Default Credentials: the file named by
  `GOOGLE_APPLICATION_CREDENTIALS`, the file written by
  `gcloud auth application-default login`, and the metadata server on Compute
  Engine, GKE and Cloud Run.
- Workload identity federation, with the identity token from a file or a URL,
  as written by `gcloud` or the `google-github-actions/auth` action.
- Service account key files.

### Testing

- Offline tests, and a build step that compiles every method of every client.
- A conformance check that compares every message and URL mapping of the
  proto-based APIs with Google's Python libraries.
- `zig build smoke`, which makes one read-only call to every API in a
  project.
- Live tests against the real APIs for Secret Manager, Gemini on Vertex AI,
  Artifact Registry, Cloud Storage, Cloud DNS, Cloud Healthcare, Pub/Sub, Cloud
  Scheduler, Cloud Tasks, Cloud Workflows, BigQuery, Compute Engine and Cloud
  KMS, and a sign-in from GitHub Actions with workload identity.

### Requirements and limits

- Zig 0.17.1 exactly, on Linux or macOS.
- Not an official Google product.
- Methods defined only for gRPC are left out, as are APIs that Google has shut
  down. The README's [Known limits](README.md#known-limits) list the rest.

[0.1.0]: https://github.com/sirhco/google-cloud-zig/releases/tag/v0.1.0
