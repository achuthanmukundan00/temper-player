const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{ .default_target = .{
        .cpu_arch = .aarch64,
        .os_tag = .macos,
    } });
    const optimize = b.standardOptimizeOption(.{ .preferred_optimize_mode = .ReleaseFast });

    const lib = b.addLibrary(.{
        .linkage = .dynamic,
        .name = "temperplayer",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/c_abi.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    b.installArtifact(lib);

    // One binary per module, so they run side by side. Optimized with safety
    // checks on, because the signal tests are slow in Debug.
    const test_step = b.step("test", "Run the signal processing tests");
    for ([_][]const u8{
        "fft",         "limiter", "loudness", "meters", "pitch",
        "scan",        "scope",   "source",   "stream", "spectrum",
        "spectrogram",
    }) |name| {
        const tests = b.addTest(.{
            .name = name,
            .filters = &.{b.fmt("{s}.test", .{name})},
            .root_module = b.createModule(.{
                .root_source_file = b.path(b.fmt("src/{s}.zig", .{name})),
                .target = target,
                .optimize = .ReleaseSafe,
                .link_libc = true,
            }),
        });
        test_step.dependOn(&b.addRunArtifact(tests).step);
    }
}
