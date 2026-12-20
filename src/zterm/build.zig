const std = @import("std");

pub fn build(b: *std.Build) void {
    // Dynamic glibc build against the system GTK3; x86-64-v2 so it runs on older Celerons.
    const target = b.standardTargetOptions(.{ .default_target = .{
        .cpu_model = .{ .explicit = &std.Target.x86.cpu.x86_64_v2 },
    } });
    const optimize = b.standardOptimizeOption(.{ .preferred_optimize_mode = .ReleaseSafe });
    const exe = b.addExecutable(.{
        .name = "zterm",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .strip = optimize != .Debug,
            .link_libc = true,
        }),
    });
    exe.root_module.linkSystemLibrary("gtk+-3.0", .{});
    exe.root_module.linkSystemLibrary("vte-2.91", .{});
    b.installArtifact(exe);
}
