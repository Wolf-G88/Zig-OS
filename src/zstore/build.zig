const std = @import("std");

pub fn build(b: *std.Build) void {
    // Dynamic glibc build against Ubuntu 24.04 GTK3 + libflatpak, pinned to x86-64-v2 (Celeron N4020).
    const target = b.standardTargetOptions(.{ .default_target = .{
        .cpu_model = .{ .explicit = &std.Target.x86.cpu.x86_64_v2 },
    } });
    const optimize = b.standardOptimizeOption(.{ .preferred_optimize_mode = .ReleaseSafe });
    const exe = b.addExecutable(.{
        .name = "zstore",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .strip = optimize != .Debug,
            .link_libc = true,
        }),
    });
    exe.root_module.linkSystemLibrary("gtk+-3.0", .{});
    exe.root_module.linkSystemLibrary("flatpak", .{});
    exe.root_module.linkSystemLibrary("zlib", .{});
    b.installArtifact(exe);
}
