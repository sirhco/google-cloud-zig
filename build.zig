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
    .{
        .module = "google_cloud_scheduler_v1",
        .path = "google/cloud/scheduler/v1.zig",
        .imports = &.{"google_rpc"},
    },
    .{
        .module = "google_cloud_tasks_v2",
        .path = "google/cloud/tasks/v2.zig",
        .imports = &.{ "google_iam_v1", "google_rpc" },
    },
    .{ .module = "google_cloud_workflows_v1", .path = "google/cloud/workflows/v1.zig" },
};

/// Protos passed to protoc. The generator checks that they include every file
/// listed in tools/generator/services.zon.
const proto_files = [_][]const u8{
    "google/cloud/scheduler/v1/cloudscheduler.proto",
    "google/cloud/scheduler/v1/job.proto",
    "google/cloud/scheduler/v1/target.proto",
    "google/cloud/secretmanager/v1/resources.proto",
    "google/cloud/secretmanager/v1/service.proto",
    "google/cloud/tasks/v2/cloudtasks.proto",
    "google/cloud/tasks/v2/cmek_config.proto",
    "google/cloud/tasks/v2/queue.proto",
    "google/cloud/tasks/v2/target.proto",
    "google/cloud/tasks/v2/task.proto",
    "google/cloud/workflows/v1/workflows.proto",
};

/// Protos in tests/golden/ that the generator must refuse, and part of the message.
const RejectCase = struct { name: []const u8, message: []const u8 };

const reject_cases = [_]RejectCase{
    .{ .name = "reject_streaming", .message = "golden.reject.v1.Service.Watch: streaming methods are not supported" },
    .{ .name = "reject_operation", .message = "golden.reject.v1.Service.Start: the method has no google.longrunning.operation_info" },
    .{ .name = "reject_no_http", .message = "golden.reject.v1.Service.Get: the method has no google.api.http rule" },
    .{ .name = "reject_map_key", .message = "golden.reject.v1.Request.by_flag: only maps with string or integer keys are supported" },
    .{ .name = "reject_struct", .message = "golden.reject.v1.Request.extra: google.protobuf.Struct is not supported" },
    .{ .name = "reject_proto2", .message = "reject_proto2.proto: only proto3 files are supported" },
    .{ .name = "reject_proto2_message", .message = "legacy.proto: only proto3 files are supported" },
};

/// Other ways to run the generator that must fail, with files in tests/golden/.
const FailureCase = struct { config: []const u8, modules: []const []const u8 = &.{}, message: []const u8 };

const failure_cases = [_]FailureCase{
    .{ .config = "malformed.zon", .message = "malformed.zon:3:13: error: unexpected field 'servce'" },
    .{ .config = "missing_config.zon", .message = "no_such_config.json: FileNotFound" },
    .{ .config = "no_yaml.zon", .message = "golden.library.v1.Library: long-running operations need service_yaml in services.zon" },
    .{ .config = "missing_yaml.zon", .message = "no_such.yaml: FileNotFound" },
    .{
        .config = "no_operations.zon",
        .message = "golden.library.v1.Library: the service YAML has no usable HTTP rule for google.longrunning.Operations.GetOperation",
    },
    .{
        .config = "library.zon",
        .modules = &.{"golden/library/v1.zig"},
        .message = "golden/shared.zig: add this module to generated_modules in build.zig",
    },
};

pub fn build(b: *std.Build) !void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const regenerate = b.option(bool, "regenerate", "Fetch googleapis (about 170 MB) and allow the generate steps") orelse false;
    const project = b.option([]const u8, "project", "Google Cloud project for the live tests");
    const location = b.option([]const u8, "location", "Region for test-live-scheduler and test-live-workflows (default: us-central1)") orelse "us-central1";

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

    const test_imports = [_]std.Build.Module.Import{
        .{ .name = "google_cloud_auth", .module = auth },
        .{ .name = "google_cloud_gax", .module = gax },
        .{ .name = "google_cloud_scheduler_v1", .module = b.modules.get("google_cloud_scheduler_v1").? },
        .{ .name = "google_cloud_secretmanager_v1", .module = b.modules.get("google_cloud_secretmanager_v1").? },
        .{ .name = "google_cloud_tasks_v2", .module = b.modules.get("google_cloud_tasks_v2").? },
        .{ .name = "google_cloud_wkt", .module = wkt },
        .{ .name = "google_cloud_workflows_v1", .module = b.modules.get("google_cloud_workflows_v1").? },
        .{ .name = "google_iam_v1", .module = b.modules.get("google_iam_v1").? },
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
    };

    const test_step = b.step("test", "Run all offline tests");
    addTest(b, test_step, "wkt", wkt);
    addTest(b, test_step, "gax", gax);
    for ([_][]const u8{ "connect", "http", "token", "adc", "transport", "operation", "scheduler", "secret_manager", "tasks", "workflows" }) |name| {
        addTest(b, test_step, name, b.createModule(.{
            .root_source_file = b.path(b.fmt("tests/{s}_test.zig", .{name})),
            .target = target,
            .optimize = optimize,
            .imports = &test_imports,
        }));
    }

    const generator_library = b.createModule(.{
        .root_source_file = b.path("tools/generator/root.zig"),
        .target = b.graph.host,
    });
    addTest(b, test_step, "generator", generator_library);
    for ([_][]const u8{ "descriptor", "golden" }) |name| {
        addTest(b, test_step, name, b.createModule(.{
            .root_source_file = b.path(b.fmt("tests/{s}_test.zig", .{name})),
            .target = b.graph.host,
            .imports = &.{.{ .name = "generator", .module = generator_library }},
        }));
    }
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

    for (failure_cases) |case| {
        const run = b.addRunArtifact(generator);
        run.addFileArg(b.path("tests/golden/library.binpb"));
        run.addFileArg(b.path(b.fmt("tests/golden/{s}", .{case.config})));
        run.addDirectoryArg(b.path("tests/golden"));
        _ = run.addOutputDirectoryArg("unused");
        run.addArgs(case.modules);
        run.expectExitCode(1);
        run.expectStdErrMatch(case.message);
        test_step.dependOn(&run.step);
    }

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
    addTest(b, test_step, "golden_output", b.createModule(.{
        .root_source_file = b.path("tests/golden_output_test.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "google_cloud_auth", .module = auth },
            .{ .name = "google_cloud_gax", .module = gax },
            .{ .name = "golden_library_v1", .module = golden_library },
            .{ .name = "golden_shared", .module = golden_shared },
        },
    }));

    // The offline suite compiles the live tests but never runs them.
    const live = addLiveTest(b, "live", "tests/live.zig", target, optimize, &test_imports);
    test_step.dependOn(&live.step);
    const live_scheduler = addLiveTest(b, "live_scheduler", "tests/live_scheduler.zig", target, optimize, &test_imports);
    test_step.dependOn(&live_scheduler.step);
    const live_workflows = addLiveTest(b, "live_workflows", "tests/live_workflows.zig", target, optimize, &test_imports);
    test_step.dependOn(&live_workflows.step);
    const live_step = b.step("test-live", "Run against the real Secret Manager API (needs -Dproject=<id>)");
    const live_scheduler_step = b.step("test-live-scheduler", "Run against the real Cloud Scheduler API (needs -Dproject=<id>)");
    const live_workflows_step = b.step("test-live-workflows", "Run against the real Cloud Workflows API (needs -Dproject=<id>)");
    if (project) |id| {
        const run = b.addRunArtifact(live);
        run.addArg(id);
        run.has_side_effects = true;
        live_step.dependOn(&run.step);
        const run_scheduler = b.addRunArtifact(live_scheduler);
        run_scheduler.addArgs(&.{ id, location });
        run_scheduler.has_side_effects = true;
        live_scheduler_step.dependOn(&run_scheduler.step);
        const run_workflows = b.addRunArtifact(live_workflows);
        run_workflows.addArgs(&.{ id, location });
        run_workflows.has_side_effects = true;
        live_workflows_step.dependOn(&run_workflows.step);
    } else {
        live_step.dependOn(&b.addFail("usage: zig build test-live -Dproject=<Google Cloud project ID>").step);
        live_scheduler_step.dependOn(&b.addFail("usage: zig build test-live-scheduler -Dproject=<Google Cloud project ID> [-Dlocation=<region>]").step);
        live_workflows_step.dependOn(&b.addFail("usage: zig build test-live-workflows -Dproject=<Google Cloud project ID> [-Dlocation=<region>]").step);
    }

    const generate_step = b.step("generate", "Regenerate src/generated/ (needs -Dregenerate)");
    const golden_step = b.step("golden-descriptors", "Rebuild tests/golden/*.binpb (needs -Dregenerate)");
    if (regenerate) {
        try addRegeneration(b, generator, generate_step, golden_step);
    } else {
        generate_step.dependOn(&b.addFail("run: zig build generate -Dregenerate (downloads about 170 MB)").step);
        golden_step.dependOn(&b.addFail("run: zig build golden-descriptors -Dregenerate (downloads about 170 MB)").step);
    }
}

/// Adds the steps that need googleapis and protoc.
fn addRegeneration(
    b: *std.Build,
    generator: *std.Build.Step.Compile,
    generate_step: *std.Build.Step,
    golden_step: *std.Build.Step,
) !void {
    // Zig resolves this while configuring, whichever step was requested, so it
    // must stay behind the option.
    const googleapis = (try b.dependencyLazy("googleapis", .{})).path(".");

    const run_generator = b.addRunArtifact(generator);
    run_generator.addFileArg(addProtoc(b, &.{googleapis}, &proto_files, "services.binpb"));
    run_generator.addFileArg(b.path("tools/generator/services.zon"));
    run_generator.addDirectoryArg(googleapis);
    const output = run_generator.addOutputDirectoryArg("generated");
    for (generated_modules) |entry| run_generator.addArg(entry.path);
    const update = b.addUpdateSourceFiles();
    for (generated_modules) |entry| {
        update.addCopyFileToSource(output.path(b, entry.path), b.fmt("src/generated/{s}", .{entry.path}));
    }
    generate_step.dependOn(&update.step);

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

fn addLiveTest(
    b: *std.Build,
    name: []const u8,
    path: []const u8,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    imports: []const std.Build.Module.Import,
) *std.Build.Step.Compile {
    return b.addExecutable(.{
        .name = name,
        .root_module = b.createModule(.{
            .root_source_file = b.path(path),
            .target = target,
            .optimize = optimize,
            .imports = imports,
        }),
    });
}

fn addTest(b: *std.Build, step: *std.Build.Step, name: []const u8, module: *std.Build.Module) void {
    const compile = b.addTest(.{ .name = name, .root_module = module });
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
    // The cache sees the include directories' paths but not the protos in them,
    // so a cached result would miss edits.
    run.has_side_effects = true;
    for (include_dirs) |dir| run.addPrefixedDirectoryArg("-I", dir);
    const result = run.addPrefixedOutputFileArg("--descriptor_set_out=", output);
    run.addArgs(protos);
    return result;
}
