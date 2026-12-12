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
