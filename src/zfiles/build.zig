const std = @import("std");

pub fn build(b: *std.Build) void {
    // Dynamic glibc build against Ubuntu 24.04 GTK3 (the same libs Firefox uses).
    // Native target here, pinned to x86-64-v2 so it runs on the Celeron N4020.
    const target = b.standardTargetOptions(.{ .default_target = .{
        .cpu_model = .{ .explicit = &std.Target.x86.cpu.x86_64_v2 },
    } });
    const optimize = b.standardOptimizeOption(.{ .preferred_optimize_mode = .ReleaseSmall });
    const exe = b.addExecutable(.{
        .name = "zfiles",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .strip = optimize != .Debug,
            .link_libc = true,
        }),
    });
    exe.root_module.linkSystemLibrary("gtk+-3.0", .{});
    b.installArtifact(exe);
}
