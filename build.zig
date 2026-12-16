const std = @import("std");
const builtin = @import("builtin");

// Keep in sync with build.zig.zon. Zig 0.17 parses `minimum_zig_version` for
// the root package but does not enforce it, so check the running compiler here.
const min_zig_version = std.SemanticVersion{ .major = 0, .minor = 17, .patch = 1 };
comptime {
    if (builtin.zig_version.order(min_zig_version) == .lt) {
        @compileError("ThermoMonitor requires Zig 0.17.1 or newer (see build.zig.zon)");
    }
}

// Keep in sync with app/Package.swift and app/Info.plist.
const macos_deployment_target = std.SemanticVersion{ .major = 15, .minor = 0, .patch = 0 };

// Builds the Zig core as a static library (libcore.a) plus the sensor-probe
// CLI. Lives at the repository root (rather than core/) so that a single
// `zig build` covers both artifacts and can reference probe/ sources.
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    // Spec section 10: the default is ReleaseSafe. `preferred_optimize_mode`
    // only applies when `--release` is passed in Zig 0.17, so pick the default
    // explicitly. `-Doptimize=Debug` still works for development builds, and
    // `--release=fast|safe|small` keeps the usual meaning.
    const optimize: std.builtin.Optimize = b.option(
        std.builtin.Optimize,
        "optimize",
        "Prioritize performance, safety, or binary size (default: ReleaseSafe)",
    ) orelse switch (b.graph.release_mode) {
        .off, .any => .ReleaseSafe,
        .fast => .fast,
        .safe => .safe,
        .small => .small,
    };

    // The Swift package deploys to macOS 15.0, while Zig's native target uses
    // the host version (e.g. 15.4.1). Pin only the shipped static library to
    // the app's deployment target so the final link has consistent metadata.
    // Probe/smoke/tests stay native because an explicit -target makes Zig
    // stop searching the host SDK for libsqlite3/IOKit/CoreFoundation.
    const core_target: std.Build.ResolvedTarget = if (target.result.os.tag == .macos and target.query.isNative())
        b.resolveTargetQuery(.{
            .cpu_arch = target.result.cpu.arch,
            .cpu_model = .native,
            .os_tag = .macos,
            .abi = target.result.abi,
            .os_version_min = .{ .semver = macos_deployment_target },
        })
    else
        target;

    const core_lib_mod = b.createModule(.{
        .root_source_file = b.path("core/src/core.zig"),
        .target = core_target,
        .optimize = optimize,
        .link_libc = true,
    });

    const lib = b.addLibrary(.{
        .linkage = .static,
        .name = "core",
        .root_module = core_lib_mod,
    });
    b.installArtifact(lib);
    // Zig 0.17 installs this relative to zig-out/include already.
    const install_header = b.addInstallHeaderFile(b.path("core/include/core.h"), "core.h");
    b.getInstallStep().dependOn(&install_header.step);

    // Native module used by the dev CLIs and tests: those need the system
    // SQLite/frameworks resolved from the host SDK.
    const core_native_mod = b.createModule(.{
        .root_source_file = b.path("core/src/core.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    // D4: system SQLite, linked with -lsqlite3. IOKit for SMC access,
    // CoreFoundation because IOKit entry points take CF dictionaries.
    core_native_mod.linkSystemLibrary("sqlite3", .{});
    core_native_mod.linkFramework("IOKit", .{});
    core_native_mod.linkFramework("CoreFoundation", .{});

    const probe_mod = b.createModule(.{
        .root_source_file = b.path("probe/src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "core", .module = core_native_mod },
        },
    });

    const probe = b.addExecutable(.{
        .name = "sensor-probe",
        .root_module = probe_mod,
    });
    b.installArtifact(probe);

    const probe_run = b.addRunArtifact(probe);
    probe_run.step.dependOn(b.getInstallStep());
    // Zig 0.17: `b.args` is gone; pass `zig build probe -- <args>` through.
    probe_run.addPassthruArgs();
    const probe_step = b.step("probe", "Run the sensor-probe CLI");
    probe_step.dependOn(&probe_run.step);

    const smoke_mod = b.createModule(.{
        .root_source_file = b.path("probe/src/smoke.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "core", .module = core_native_mod },
        },
    });
    const smoke = b.addExecutable(.{ .name = "smoke", .root_module = smoke_mod });
    // Also install it: a stable zig-out/bin/smoke path makes A/B measurements
    // (size, CPU, peak RSS between toolchains) easy to reproduce.
    b.installArtifact(smoke);
    const smoke_run = b.addRunArtifact(smoke);
    smoke_run.step.dependOn(b.getInstallStep());
    const smoke_step = b.step("smoke", "Drive the C ABI like the shell does");
    smoke_step.dependOn(&smoke_run.step);

    const tests = b.addTest(.{ .root_module = core_native_mod });
    const run_tests = b.addRunArtifact(tests);
    const test_step = b.step("test", "Run core unit tests");
    test_step.dependOn(&run_tests.step);
}
