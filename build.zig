const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const core = b.addModule("zba", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    const cpu = b.createModule(.{
        .root_source_file = b.path("src/Cpu.zig"),
        .target = target,
        .optimize = optimize,
    });
    const corpus_runner = b.createModule(.{
        .root_source_file = b.path("corpus/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "Cpu", .module = cpu }},
    });

    const test_step = b.step("test", "Run the core's tests and the corpus runner's");
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = core })).step);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = corpus_runner })).step);
}
