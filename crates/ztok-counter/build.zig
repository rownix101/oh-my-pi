const std = @import("std");

/// ztok-counter — standalone AGPL token-counting binary.
///
/// LICENSE BOUNDARY: this executable links ztok (AGPL-3.0) and is therefore
/// AGPL-3.0-licensed. It is intentionally a SEPARATE PROCESS from the
/// MIT-licensed `pi_natives` addon, which spawns it and talks to it over
/// line-delimited JSON on stdio. No AGPL code is linked into the addon.
///
/// Build: `zig build` → `zig-out/bin/ztok-counter`
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{
        .preferred_optimize_mode = .ReleaseFast,
    });

    const exe = b.addExecutable(.{
        .name = "ztok-counter",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    exe.root_module.link_libc = true;

    const dep = b.dependency("ztok", .{
        .target = target,
        .optimize = optimize,
    });
    exe.root_module.addImport("ztok", dep.module("ztok"));

    b.installArtifact(exe);
}
