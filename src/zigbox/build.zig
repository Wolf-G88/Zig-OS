const std = @import("std");

pub fn build(b: *std.Build) void {
    // Default: static x86_64 Linux, no libc, tuned to x86-64-v2 (SSE4.2), which the
    // HP Stream's Celeron N4000 (Goldmont Plus) supports and QEMU can emulate.
    const target = b.standardTargetOptions(.{ .default_target = .{
        .cpu_arch = .x86_64,
        .os_tag = .linux,
        .abi = .none,
        .cpu_model = .{ .explicit = &std.Target.x86.cpu.x86_64_v2 },
    } });
    const optimize = b.standardOptimizeOption(.{ .preferred_optimize_mode = .ReleaseSmall });

    const exe = b.addExecutable(.{
        .name = "zigbox",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .strip = optimize != .Debug,
            .single_threaded = true,
        }),
    });
    b.installArtifact(exe);
}
