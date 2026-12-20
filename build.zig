const std = @import("std");

/// A module under src/generated/.
const Generated = struct {
    module: []const u8,
    path: []const u8,
    imports: []const []const u8,
};

/// Written by the generator, from the APIs listed in tools/generator/services.zon.
const generated_modules: []const Generated = @import("src/generated/modules.zon");

/// Protos in tests/golden/reject/ that the generator must refuse, and part of the message.
const RejectCase = struct { name: []const u8, message: []const u8 };

const reject_cases = [_]RejectCase{
    .{ .name = "reject_streaming", .message = "golden.reject.v1.Service: the client would leave out every method" },
    .{ .name = "reject_operation", .message = "golden.reject.v1.Service.Start: the method has no google.longrunning.operation_info" },
    .{ .name = "reject_no_http", .message = "golden.reject.v1.Service: the client would leave out every method" },
    .{ .name = "reject_map_key", .message = "golden.reject.v1.Request.by_flag: only maps with string or integer keys are supported" },
    .{ .name = "reject_well_known", .message = "golden.reject.v1.Request.extra: google.protobuf.DescriptorProto is not supported" },
    .{ .name = "reject_proto2", .message = "reject_proto2.proto: only proto3 files are supported" },
    .{ .name = "reject_proto2_message", .message = "legacy.proto: only proto3 files are supported" },
};

/// Other ways to run the generator that must fail. Both paths are in tests/golden/.
const FailureCase = struct { config: []const u8 = "this_folder.zon", root: []const u8 = "library", message: []const u8 };

const failure_cases = [_]FailureCase{
    .{ .config = "malformed.zon", .message = "malformed.zon:3:13: error: unexpected field 'dri'" },
    .{ .config = "missing_folder.zon", .message = "no_such_folder: FileNotFound" },
    .{ .config = "missing_service.zon", .message = ".: the folder has no service Missing" },
    .{ .config = "needless_operation.zon", .root = "library", .message = "golden.library.v1.Library: the service YAML says where operations are, so get_operation must not" },
    .{ .root = "two_configs", .message = ".: the folder has more than one gRPC service config" },
    .{ .root = "no_yaml", .message = "golden.library.v1.Library: long-running operations need a service YAML file in the folder of the API" },
    .{
        .root = "no_operations",
        .message = "golden.library.v1.Library: the service YAML has no usable HTTP rule for google.longrunning.Operations.GetOperation",
    },
};

/// A program in tests/ that calls a real API. It gets -Dproject, then -Dlocation
/// if it has a default location, and then -Dmodel if it has a default model.
const LiveTest = struct {
    name: []const u8,
    step: []const u8,
    service: []const u8,
    location: ?[]const u8 = "us-central1",
    model: ?[]const u8 = null,
};

const live_tests = [_]LiveTest{
    .{ .name = "live", .step = "test-live", .service = "Secret Manager", .location = null },
    .{ .name = "live_artifact_registry", .step = "test-live-artifact-registry", .service = "Artifact Registry" },
    .{ .name = "live_bigquery", .step = "test-live-bigquery", .service = "BigQuery" },
    .{ .name = "live_compute", .step = "test-live-compute", .service = "Compute Engine", .location = "us-central1-a" },
    .{ .name = "live_dns", .step = "test-live-dns", .service = "Cloud DNS", .location = null },
    .{ .name = "live_gemini", .step = "test-live-gemini", .service = "Vertex AI", .location = "global", .model = "gemini-3.5-flash-lite" },
    .{ .name = "live_healthcare", .step = "test-live-healthcare", .service = "Cloud Healthcare" },
    .{ .name = "live_kms", .step = "test-live-kms", .service = "Cloud KMS" },
    .{ .name = "live_pubsub", .step = "test-live-pubsub", .service = "Pub/Sub", .location = null },
    .{ .name = "live_scheduler", .step = "test-live-scheduler", .service = "Cloud Scheduler" },
    .{ .name = "live_storage", .step = "test-live-storage", .service = "Cloud Storage", .location = null },
    .{ .name = "live_tasks", .step = "test-live-tasks", .service = "Cloud Tasks" },
    .{ .name = "live_workflows", .step = "test-live-workflows", .service = "Cloud Workflows" },
};

pub fn build(b: *std.Build) !void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const regenerate = b.option(bool, "regenerate", "Fetch googleapis (about 170 MB) and allow the generate steps") orelse false;
    const project = b.option([]const u8, "project", "Google Cloud project for the live tests");
    const location = b.option([]const u8, "location", "Region for the live tests of regional services and the smoke run (default: us-central1, or global for Gemini), or zone for Compute Engine live tests (default: us-central1-a); the smoke run's zone is -Dzone");
    const model = b.option([]const u8, "model", "Model for test-live-gemini (default: gemini-3.5-flash-lite)");
    const zone = b.option([]const u8, "zone", "Zone for the smoke run (default: us-central1-a)") orelse "us-central1-a";
    const apis = b.option([]const u8, "apis", "Comma-separated APIs for the smoke run: module names such as google_cloud_kms_v1, or parts of their paths such as kms");
    const dry_run = b.option(bool, "dry-run", "Have the smoke run print the call it would make for each API, and send nothing") orelse false;
    const python = b.option([]const u8, "python", "Python for the conformance step, with tests/conformance/requirements.txt installed (default: python3)") orelse "python3";

    const wkt = b.addModule("google_cloud_wkt", .{
        .root_source_file = b.path("src/wkt/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    const auth = b.addModule("google_cloud_auth", .{
        .root_source_file = b.path("src/auth/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    const gax = b.addModule("google_cloud_gax", .{
        .root_source_file = b.path("src/gax/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "google_cloud_auth", .module = auth },
            .{ .name = "google_cloud_wkt", .module = wkt },
        },
    });
    for (generated_modules) |entry| {
        _ = b.addModule(entry.module, .{
            .root_source_file = b.path(b.fmt("src/generated/{s}", .{entry.path})),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "google_cloud_gax", .module = gax },
                .{ .name = "google_cloud_wkt", .module = wkt },
            },
        });
    }
    for (generated_modules) |entry| {
        for (entry.imports) |name| b.modules.get(entry.module).?.addImport(name, b.modules.get(name).?);
    }

    const storage = b.addModule("google_cloud_storage", .{
        .root_source_file = b.path("src/storage/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "google_cloud_auth", .module = auth },
            .{ .name = "google_cloud_gax", .module = gax },
            .{ .name = "google_cloud_wkt", .module = wkt },
            .{ .name = "google_storage_v1", .module = b.modules.get("google_storage_v1").? },
        },
    });

    // One documentation site for every module: a root file that names them all.
    var docs_root: std.ArrayList(u8) = .empty;
    var docs_imports: std.ArrayList(std.Build.Module.Import) = .empty;
    const library_modules = [_]struct { []const u8, *std.Build.Module }{
        .{ "google_cloud_auth", auth },
        .{ "google_cloud_gax", gax },
        .{ "google_cloud_storage", storage },
        .{ "google_cloud_wkt", wkt },
    };
    for (library_modules) |entry| {
        try docs_root.print(b.allocator, "pub const {s} = @import(\"{s}\");\n", .{ entry[0], entry[0] });
        try docs_imports.append(b.allocator, .{ .name = entry[0], .module = entry[1] });
    }
    for (generated_modules) |entry| {
        try docs_root.print(b.allocator, "pub const {s} = @import(\"{s}\");\n", .{ entry.module, entry.module });
        try docs_imports.append(b.allocator, .{ .name = entry.module, .module = b.modules.get(entry.module).? });
    }
    const docs_files = b.addWriteFiles();
    const docs_library = b.addLibrary(.{
        .name = "google_cloud",
        .root_module = b.createModule(.{
            .root_source_file = docs_files.add("google_cloud.zig", docs_root.items),
            .target = target,
            .optimize = optimize,
            .imports = docs_imports.items,
        }),
    });
    const docs_trim = b.addExecutable(.{
        .name = "docs_trim",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/docs/trim.zig"),
            .target = b.graph.host,
        }),
    });
    const trim_docs = b.addRunArtifact(docs_trim);
    trim_docs.addFileArg(docs_library.getEmittedDocs().path(b, "sources.tar"));
    const trimmed_sources = trim_docs.addOutputFileArg("sources.tar");
    for (generated_modules) |entry| trim_docs.addArg(b.fmt("{s}={s}", .{ entry.module, std.fs.path.basename(entry.path) }));
    const docs_step = b.step("docs", "Build the API documentation into zig-out/docs");
    docs_step.dependOn(&b.addInstallDirectory(.{
        .source_dir = docs_library.getEmittedDocs(),
        .install_dir = .prefix,
        .install_subdir = "docs",
        .exclude_extensions = &.{".tar"},
    }).step);
    docs_step.dependOn(&b.addInstallFile(trimmed_sources, "docs/sources.tar").step);

    var imports: std.ArrayList(std.Build.Module.Import) = .empty;
    try imports.appendSlice(b.allocator, &.{
        .{ .name = "google_cloud_auth", .module = auth },
        .{ .name = "google_cloud_gax", .module = gax },
        .{ .name = "google_cloud_storage", .module = storage },
        .{ .name = "google_cloud_wkt", .module = wkt },
        .{ .name = "fake_server", .module = b.createModule(.{
            .root_source_file = b.path("tests/support/fake_server.zig"),
            .target = target,
            .optimize = optimize,
        }) },
        .{ .name = "lossy_allocator", .module = b.createModule(.{
            .root_source_file = b.path("tests/support/lossy_allocator.zig"),
            .target = target,
            .optimize = optimize,
        }) },
    });
    for (generated_modules) |entry| try imports.append(b.allocator, .{ .name = entry.module, .module = b.modules.get(entry.module).? });
    const test_imports = imports.items;

    const test_step = b.step("test", "Run all offline tests");
    addTest(b, test_step, "wkt", wkt);
    addTest(b, test_step, "gax", gax);
    addTest(b, test_step, "storage_module", storage);
    for ([_][]const u8{ "connect", "http", "token", "adc", "external_account", "service_account", "transport", "operation", "stream", "aiplatform", "artifact_registry", "discovery", "pubsub", "raw", "scheduler", "secret_manager", "storage", "tasks", "workflows" }) |name| {
        addTest(b, test_step, name, b.createModule(.{
            .root_source_file = b.path(b.fmt("tests/{s}_test.zig", .{name})),
            .target = target,
            .optimize = optimize,
            .imports = test_imports,
        }));
    }

    const generator_library = b.createModule(.{
        .root_source_file = b.path("tools/generator/root.zig"),
        .target = b.graph.host,
    });
    addTest(b, test_step, "generator", generator_library);
    addTest(b, test_step, "docs_trim", b.createModule(.{
        .root_source_file = b.path("tools/docs/trim.zig"),
        .target = b.graph.host,
    }));
    for ([_][]const u8{ "descriptor", "golden" }) |name| {
        addTest(b, test_step, name, b.createModule(.{
            .root_source_file = b.path(b.fmt("tests/{s}_test.zig", .{name})),
            .target = b.graph.host,
            .imports = &.{.{ .name = "generator", .module = generator_library }},
        }));
    }
    // The generator never imports the Zig files in src/generated/, so it builds
    // while they are missing.
    const generator = b.addExecutable(.{
        .name = "generator",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/generator/main.zig"),
            .target = b.graph.host,
        }),
    });
    for (reject_cases) |case| {
        const set = b.path(b.fmt("tests/golden/reject/{s}.binpb", .{case.name}));
        test_step.dependOn(addFailingRun(b, generator, "this_folder.zon", "reject", set, case.message));
    }
    for (failure_cases) |case| {
        const set = b.path("tests/golden/library/library.binpb");
        test_step.dependOn(addFailingRun(b, generator, case.config, case.root, set, case.message));
    }
    const list_protos = b.addRunArtifact(generator);
    list_protos.addArg("protos");
    list_protos.addFileArg(b.path("tests/golden/library_folder.zon"));
    list_protos.addDirectoryArg(b.path("tests/golden"));
    list_protos.expectStdOutEqual("library/library.proto\nlibrary/shared.proto\n");
    test_step.dependOn(&list_protos.step);

    const golden_shared = b.createModule(.{
        .root_source_file = b.path("tests/golden/expected/golden/shared.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "google_cloud_wkt", .module = wkt }},
    });
    const golden_library = b.createModule(.{
        .root_source_file = b.path("tests/golden/expected/golden/library/v1.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "google_cloud_gax", .module = gax },
            .{ .name = "google_cloud_wkt", .module = wkt },
            .{ .name = "golden_shared", .module = golden_shared },
        },
    });
    const golden_zoo = b.createModule(.{
        .root_source_file = b.path("tests/golden/expected/golden/zoo/v1.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "google_cloud_gax", .module = gax },
            .{ .name = "google_cloud_wkt", .module = wkt },
        },
    });
    // Offline tests of the smoke run's parts. The smoke programs themselves are
    // built only by the "smoke" step.
    var smoke_imports: std.ArrayList(std.Build.Module.Import) = .empty;
    try smoke_imports.appendSlice(b.allocator, test_imports);
    try smoke_imports.appendSlice(b.allocator, &.{
        .{ .name = "golden_library_v1", .module = golden_library },
        .{ .name = "golden_zoo_v1", .module = golden_zoo },
    });
    for ([_][]const u8{ "pick", "classify", "run" }) |name| {
        addTest(b, test_step, b.fmt("smoke_{s}", .{name}), b.createModule(.{
            .root_source_file = b.path(b.fmt("tests/smoke/{s}_test.zig", .{name})),
            .target = target,
            .optimize = optimize,
            .imports = smoke_imports.items,
        }));
    }

    addTest(b, test_step, "golden_output", b.createModule(.{
        .root_source_file = b.path("tests/golden_output_test.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "google_cloud_auth", .module = auth },
            .{ .name = "google_cloud_gax", .module = gax },
            .{ .name = "google_cloud_wkt", .module = wkt },
            .{ .name = "golden_library_v1", .module = golden_library },
            .{ .name = "golden_shared", .module = golden_shared },
            .{ .name = "golden_zoo_v1", .module = golden_zoo },
        },
    }));

    for (live_tests) |case| {
        const compile = b.addExecutable(.{
            .name = case.name,
            .root_module = b.createModule(.{
                .root_source_file = b.path(b.fmt("tests/{s}.zig", .{case.name})),
                .target = target,
                .optimize = optimize,
                .imports = test_imports,
            }),
        });
        // The offline suite compiles the live tests but never runs them.
        test_step.dependOn(&compile.step);
        const step = b.step(case.step, b.fmt("Run against the real {s} API (needs -Dproject=<id>)", .{case.service}));
        if (project) |id| {
            const run = b.addRunArtifact(compile);
            run.addArg(id);
            if (case.location) |default| run.addArg(location orelse default);
            if (case.model) |default| run.addArg(model orelse default);
            run.has_side_effects = true;
            step.dependOn(&run.step);
        } else {
            step.dependOn(&b.addFail(b.fmt("usage: zig build {s} -Dproject=<Google Cloud project ID>{s}{s}", .{
                case.step,
                if (case.location != null) " [-Dlocation=<region>]" else "",
                if (case.model != null) " [-Dmodel=<model>]" else "",
            })).step);
        }
    }

    // Each module is compiled by itself, because all of them together need more
    // memory than most computers have.
    const check_step = b.step("check-clients", "Compile every method of every client (takes minutes)");
    for (generated_modules) |entry| {
        const compile = b.addTest(.{
            .name = entry.module,
            .root_module = b.createModule(.{
                .root_source_file = b.path("tests/support/every_client.zig"),
                .target = target,
                .optimize = optimize,
                .imports = &.{.{ .name = "module", .module = b.modules.get(entry.module).? }},
            }),
        });
        check_step.dependOn(&compile.step);
    }

    // One program for each module, each making one read-only call, and a runner
    // that prints the table. Built only for this step.
    const smoke_step = b.step("smoke", "Make one read-only call to every API (needs -Dproject=<id>, or -Ddry-run)");
    if (project == null and !dry_run) {
        smoke_step.dependOn(&b.addFail("usage: zig build smoke -Dproject=<Google Cloud project ID> [-Dlocation=<region>] [-Dzone=<zone>] [-Dapis=<a,b>] [-Ddry-run]").step);
    } else {
        const runner = b.addExecutable(.{
            .name = "smoke_runner",
            .root_module = b.createModule(.{
                .root_source_file = b.path("tests/smoke/run.zig"),
                .target = target,
                .optimize = optimize,
            }),
        });
        const summary = b.addRunArtifact(runner);
        summary.setCwd(b.path("."));
        summary.addArg("zig-out/smoke/report.txt");
        summary.has_side_effects = true;
        var selected: usize = 0;
        for (generated_modules) |entry| {
            const key = entry.path[0 .. entry.path.len - ".zig".len];
            if (apis) |list| if (!isSelected(list, entry.module, key)) continue;
            selected += 1;
            const smoke_options = b.addOptions();
            smoke_options.addOption([]const u8, "key", key);
            const probe = b.addExecutable(.{
                .name = b.fmt("smoke_{s}", .{entry.module}),
                .root_module = b.createModule(.{
                    .root_source_file = b.path("tests/smoke/probe.zig"),
                    .target = target,
                    .optimize = optimize,
                    .imports = &.{
                        .{ .name = "module", .module = b.modules.get(entry.module).? },
                        .{ .name = "smoke_options", .module = smoke_options.createModule() },
                        .{ .name = "google_cloud_auth", .module = auth },
                        .{ .name = "google_cloud_gax", .module = gax },
                        .{ .name = "google_cloud_wkt", .module = wkt },
                    },
                }),
            });
            const run = b.addRunArtifact(probe);
            run.addArgs(&.{ project orelse "my-project", location orelse "us-central1", zone, if (dry_run) "dry" else "live" });
            run.has_side_effects = true;
            // Pipes stderr too, so that the probes run in parallel; a crash still fails the step.
            run.expectExitCode(0);
            summary.addArg(key);
            summary.addFileArg(run.captureStdOut(.{ .basename = entry.module }));
        }
        if (selected == 0) {
            smoke_step.dependOn(&b.addFail(b.fmt("-Dapis={s} matches no module; use module names such as google_cloud_kms_v1 or path parts such as kms", .{apis.?})).step);
        } else smoke_step.dependOn(&summary.step);
    }

    // One program for each module, which tests/conformance/check.py compares with
    // Google's reference implementations.
    const harness_step = b.step("conformance-harness", "Build the programs that tests/conformance/check.py runs");
    const harnesses = b.allocator.alloc(*std.Build.Step.Compile, generated_modules.len) catch @panic("OOM");
    for (generated_modules, harnesses) |entry, *harness_slot| {
        const harness = b.addExecutable(.{
            .name = entry.module,
            .root_module = b.createModule(.{
                .root_source_file = b.path("tests/conformance/harness.zig"),
                .target = target,
                .optimize = optimize,
                .imports = &.{
                    .{ .name = "module", .module = b.modules.get(entry.module).? },
                    .{ .name = "google_cloud_gax", .module = b.modules.get("google_cloud_gax").? },
                    .{ .name = "google_cloud_wkt", .module = b.modules.get("google_cloud_wkt").? },
                },
            }),
        });
        harness_slot.* = harness;
        harness_step.dependOn(&b.addInstallArtifact(harness, .{ .dest_dir = .{ .override = .{ .custom = "conformance" } } }).step);
    }

    const conformance_step = b.step("conformance", "Compare every message and method with Google's reference implementations (needs -Dregenerate and Python)");
    const generate_step = b.step("generate", "Regenerate src/generated/ (needs -Dregenerate)");
    const golden_step = b.step("golden-descriptors", "Rebuild tests/golden/*.binpb (needs -Dregenerate)");
    if (regenerate) {
        const protoc = try addRegeneration(b, generator, generate_step, golden_step);
        const check = b.addSystemCommand(&.{ python, "-I" });
        check.addFileArg(b.path("tests/conformance/check.py"));
        check.addDirectoryArg(b.path("."));
        check.addFileArg(protoc);
        for (harnesses) |harness| check.addArtifactArg(harness);
        check.has_side_effects = true;
        conformance_step.dependOn(&check.step);
    } else {
        generate_step.dependOn(&b.addFail("run: zig build generate -Dregenerate (downloads about 170 MB)").step);
        golden_step.dependOn(&b.addFail("run: zig build golden-descriptors -Dregenerate (downloads about 170 MB)").step);
        conformance_step.dependOn(&b.addFail("run: zig build conformance -Dregenerate (downloads about 170 MB; see tests/conformance/check.py)").step);
    }
}

/// Adds the steps that need googleapis and protoc. Returns the descriptor set of
/// every API in services.zon.
fn addRegeneration(
    b: *std.Build,
    generator: *std.Build.Step.Compile,
    generate_step: *std.Build.Step,
    golden_step: *std.Build.Step,
) !std.Build.LazyPath {
    // Zig resolves this while configuring, whichever step was requested, so it
    // must stay behind the option.
    const googleapis = (try b.dependencyLazy("googleapis", .{})).path(".");

    const services = b.path("tools/generator/services.zon");
    const list_protos = b.addRunArtifact(generator);
    list_protos.addArg("protos");
    list_protos.addFileArg(services);
    list_protos.addDirectoryArg(googleapis);
    const protoc = addProtoc(b, &.{googleapis}, "services.binpb");
    protoc.run.addPrefixedFileArg("@", list_protos.captureStdOut(.{}));

    const run_generator = b.addRunArtifact(generator);
    run_generator.addArg("code");
    run_generator.addFileArg(services);
    run_generator.addDirectoryArg(googleapis);
    run_generator.addFileArg(protoc.output);
    // The modules are not known before it runs, so it writes to the source tree itself.
    run_generator.setCwd(b.path("."));
    run_generator.addArg("src/generated");
    run_generator.has_side_effects = true;
    generate_step.dependOn(&run_generator.step);

    const update_golden = b.addUpdateSourceFiles();
    const library = addProtoc(b, &.{ b.path("tests/golden/library"), googleapis }, "library.binpb");
    library.run.addArgs(&.{ "shared.proto", "library.proto" });
    update_golden.addCopyFileToSource(library.output, "tests/golden/library/library.binpb");
    for (reject_cases) |case| {
        const name = b.fmt("{s}.binpb", .{case.name});
        const set = addProtoc(b, &.{ b.path("tests/golden/reject"), googleapis }, name);
        set.run.addArg(b.fmt("{s}.proto", .{case.name}));
        update_golden.addCopyFileToSource(set.output, b.fmt("tests/golden/reject/{s}", .{name}));
    }
    golden_step.dependOn(&update_golden.step);
    return protoc.output;
}

fn addTest(b: *std.Build, step: *std.Build.Step, name: []const u8, module: *std.Build.Module) void {
    const compile = b.addTest(.{ .name = name, .root_module = module });
    step.dependOn(&b.addRunArtifact(compile).step);
}

/// Whether a term of the comma-separated "list" is the module's name or a
/// segment of its key, such as "kms" for "google/cloud/kms/v1".
fn isSelected(list: []const u8, module: []const u8, key: []const u8) bool {
    var terms = std.mem.splitScalar(u8, list, ',');
    while (terms.next()) |raw| {
        const term = std.mem.trim(u8, raw, " ");
        if (term.len == 0) continue;
        if (std.mem.eql(u8, term, module)) return true;
        var segments = std.mem.splitScalar(u8, key, '/');
        while (segments.next()) |segment| if (std.mem.eql(u8, segment, term)) return true;
    }
    return false;
}

/// Adds a run of the generator that must fail. Both paths are in tests/golden/.
fn addFailingRun(
    b: *std.Build,
    generator: *std.Build.Step.Compile,
    config: []const u8,
    root: []const u8,
    descriptor_set: std.Build.LazyPath,
    message: []const u8,
) *std.Build.Step {
    const run = b.addRunArtifact(generator);
    run.addArg("code");
    run.addFileArg(b.path(b.fmt("tests/golden/{s}", .{config})));
    run.addDirectoryArg(b.path(b.fmt("tests/golden/{s}", .{root})));
    run.addFileArg(descriptor_set);
    _ = run.addOutputDirectoryArg("unused");
    run.expectExitCode(1);
    run.expectStdErrMatch(message);
    return &run.step;
}

const Protoc = struct { run: *std.Build.Step.Run, output: std.Build.LazyPath };

/// Compiles protos to a descriptor set with comments and imports included. The
/// caller adds the names of the protos.
fn addProtoc(b: *std.Build, include_dirs: []const std.Build.LazyPath, output: []const u8) Protoc {
    const run = b.addSystemCommand(&.{ "protoc", "--include_imports", "--include_source_info" });
    // The cache sees the include directories' paths but not the protos in them,
    // so a cached result would miss edits.
    run.has_side_effects = true;
    for (include_dirs) |dir| run.addPrefixedDirectoryArg("-I", dir);
    return .{ .run = run, .output = run.addPrefixedOutputFileArg("--descriptor_set_out=", output) };
}
