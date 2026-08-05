const std = @import("std");

/// Builds the `pi_natives` Node-API addon as a Zig cdylib.
///
/// Output: `zig-out/lib/pi_natives.node` (shared library with the
/// `napi_register_module_v1` symbol; Bun/Node load it like any other `.node`
/// addon — the packages/natives loader and every consumer are untouched).
///
/// Replacements for the old Rust/Bazel pipeline:
///   - `bun ../../scripts/bazel-natives.ts host --dest native` → `zig build`
///   - napi-rs generated typed conversions → thin hand-rolled binding in
///     `src/napi.zig` (JSON + typed-array crossing, tsfn for async callbacks)
///   - per-platform variants/leaves/embedding → unchanged JS loader, single
///     binary per platform tag
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{
        .preferred_optimize_mode = .ReleaseFast,
    });

    const addon = b.addLibrary(.{
        .name = "pi_natives",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/root.zig"),
            .target = target,
            .optimize = optimize,
        }),
        .linkage = .dynamic,
    });
    addon.root_module.link_libc = true;
    // N-API symbols (napi_* family) resolve at dlopen time from the host
    // runtime (Bun/Node); never link against a libnode.
    addon.linker_allow_shlib_undefined = true;

    // uucode: Unicode case mapping (full lowercase for wordSet parity with
    // JS toLowerCase). Field list is build-time configurable; only the two
    // lowercase fields are pulled in.
    if (b.lazyDependency("uucode", .{
        .target = target,
        .optimize = optimize,
        .fields = @as([]const []const u8, &.{
            "simple_lowercase_mapping",
            "special_lowercase_mapping",
        }),
    })) |dep| {
        addon.root_module.addImport("uucode", dep.module("uucode"));
    }

    const install = b.addInstallArtifact(addon, .{
        .dest_sub_path = "pi_natives.node",
    });
    b.getInstallStep().dependOn(&install.step);

    // `zig build test` — unit tests for the pure algorithm modules.
    const test_step = b.step("test", "Run unit tests");
    const unit_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/vectors.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    unit_tests.root_module.link_libc = true;
    unit_tests.linker_allow_shlib_undefined = true;
    if (b.lazyDependency("uucode", .{
        .target = target,
        .optimize = optimize,
        .fields = @as([]const []const u8, &.{
            "simple_lowercase_mapping",
            "special_lowercase_mapping",
        }),
    })) |dep| {
        unit_tests.root_module.addImport("uucode", dep.module("uucode"));
    }
    test_step.dependOn(&b.addRunArtifact(unit_tests).step);
}
