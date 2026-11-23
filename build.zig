const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const core = b.addModule("zba", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    const corpus_runner = b.createModule(.{
        .root_source_file = b.path("corpus/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "zba", .module = core }},
    });

    const test_step = b.step("test", "Run the core's tests and the corpus runner's");
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = core })).step);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = corpus_runner })).step);

    const corpus = pinnedClone(b, "https://github.com/SingleStepTests/ARM7TDMI", "e3097d88d428752736b949d94c094d5da50f0db6");

    const run_corpus = b.addRunArtifact(b.addExecutable(.{ .name = "corpus", .root_module = corpus_runner }));
    run_corpus.addDirectoryArg(corpus.path(b, "v1"));
    run_corpus.addPassthruArgs();
    b.step("corpus", "Run the CPU against the SingleStepTests corpus; the first run downloads 1.3 GB").dependOn(&run_corpus.step);

    const jsmolka = pinnedClone(b, "https://github.com/jsmolka/gba-tests", "a7113b67e63f83a9b321696ddd7042ccfad6c881");
    const roms = b.createModule(.{
        .root_source_file = b.path("roms/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "zba", .module = core }},
    });
    roms.addAnonymousImport("jsmolka/arm.gba", .{ .root_source_file = jsmolka.path(b, "arm/arm.gba") });
    roms.addAnonymousImport("jsmolka/thumb.gba", .{ .root_source_file = jsmolka.path(b, "thumb/thumb.gba") });

    const alyosha = pinnedClone(b, "https://github.com/alyosha-tas/gba-tests", "66f5f1d60cd7030b600606886c76f5c821ecaf9d");
    roms.addAnonymousImport("alyosha/arm.gba", .{ .root_source_file = alyosha.path(b, "arm/arm.gba") });
    roms.addAnonymousImport("alyosha/blx.gba", .{ .root_source_file = alyosha.path(b, "thumb/blx.gba") });
    roms.addAnonymousImport("alyosha/cpy.gba", .{ .root_source_file = alyosha.path(b, "thumb/cpy.gba") });
    roms.addAnonymousImport("alyosha/STM_ALU_IMM.gba", .{ .root_source_file = alyosha.path(b, "STM_ALU_IMM.gba") });
    b.step("roms", "Run test ROMs on the board; the first run downloads them").dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = roms })).step);
}

fn pinnedClone(b: *std.Build, url: []const u8, revision: []const u8) std.Build.LazyPath {
    const clone = b.addSystemCommand(&.{
        "git",
        "-c",
        "advice.detachedHead=false",
        "clone",
        "--quiet",
        "--depth",
        "1",
        "--revision",
        revision,
        url,
    });
    return clone.addOutputDirectoryArg("clone");
}
