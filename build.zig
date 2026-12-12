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

pub fn build(b: *std.Build) !void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const regenerate = b.option(bool, "regenerate", "Fetch googleapis (about 170 MB) and allow the generate steps") orelse false;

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

    const test_imports = [_]std.Build.Module.Import{
        .{ .name = "google_cloud_auth", .module = auth },
        .{ .name = "google_cloud_gax", .module = gax },
        .{ .name = "fake_server", .module = b.createModule(.{
            .root_source_file = b.path("tests/support/fake_server.zig"),
            .target = target,
            .optimize = optimize,
        }) },
    };

    const test_step = b.step("test", "Run all offline tests");
    addTest(b, test_step, "wkt", wkt);
    addTest(b, test_step, "gax", gax);
    for ([_][]const u8{ "token", "adc", "transport" }) |name| {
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
