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

    const clone_corpus = b.addSystemCommand(&.{
        "git",
        "-c",
        "advice.detachedHead=false",
        "clone",
        "--quiet",
        "--depth",
        "1",
        "--revision",
        "e3097d88d428752736b949d94c094d5da50f0db6",
        "https://github.com/SingleStepTests/ARM7TDMI",
    });
    const corpus = clone_corpus.addOutputDirectoryArg("ARM7TDMI");

    const run_corpus = b.addRunArtifact(b.addExecutable(.{ .name = "corpus", .root_module = corpus_runner }));
    run_corpus.addDirectoryArg(corpus.path(b, "v1"));
    run_corpus.addPassthruArgs();
    b.step("corpus", "Run the CPU against the SingleStepTests corpus; the first run downloads 1.3 GB").dependOn(&run_corpus.step);
}
