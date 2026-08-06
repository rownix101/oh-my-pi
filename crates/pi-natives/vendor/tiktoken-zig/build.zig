const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // The core library module. All `src/*.zig` files import each other via
    // file-relative paths; the module root is lib.zig which re-exports the API.
    // `addModule` publishes it as "tiktoken_zig" so downstream packages can
    // `dep.module("tiktoken_zig")` (see README usage).
    const lib_mod = b.addModule("tiktoken_zig", .{
        .root_source_file = b.path("src/lib.zig"),
        .target = target,
        .optimize = optimize,
    });

    const lib = b.addLibrary(.{
        .linkage = .static,
        .name = "tiktoken",
        .root_module = lib_mod,
    });
    b.installArtifact(lib);

    // Tests: a single root file that @imports every module so `zig build test`
    // exercises the whole project, plus each module's own `test` blocks.
    const test_mod = b.createModule(.{
        .root_source_file = b.path("src/tests.zig"),
        .target = target,
        .optimize = optimize,
    });
    const tests = b.addTest(.{ .root_module = test_mod });
    const run_tests = b.addRunArtifact(tests);
    const test_step = b.step("test", "Run all tests");
    test_step.dependOn(&run_tests.step);

    // CLI example binary for manual smoke tests: `zig run src/main.zig -- <model> <text...>`
    const exe_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    const exe = b.addExecutable(.{
        .name = "tiktoken-cli",
        .root_module = exe_mod,
    });
    b.installArtifact(exe);
    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    if (b.args) |args| run_cmd.addArgs(args);
    const run_step = b.step("run", "Run the tiktoken CLI");
    run_step.dependOn(&run_cmd.step);

    // Throughput benchmark: `zig build bench -- [tokenizer...] [--iters N]`
    const bench_mod = b.createModule(.{
        .root_source_file = b.path("bench/bench.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "tiktoken_zig", .module = lib_mod },
        },
    });
    const bench = b.addExecutable(.{
        .name = "tiktoken-bench",
        .root_module = bench_mod,
    });
    b.installArtifact(bench);
    const bench_cmd = b.addRunArtifact(bench);
    bench_cmd.step.dependOn(b.getInstallStep());
    if (b.args) |args| bench_cmd.addArgs(args);
    const bench_step = b.step("bench", "Run the throughput benchmark");
    bench_step.dependOn(&bench_cmd.step);
}
