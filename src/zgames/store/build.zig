const std = @import("std");

pub fn build(b: *std.Build) void {
    // Dynamic glibc build against Ubuntu 24.04 GTK3 + libflatpak + libcurl (all in Zig OS).
    const target = b.standardTargetOptions(.{ .default_target = .{
        .cpu_model = .{ .explicit = &std.Target.x86.cpu.x86_64_v2 },
    } });
    const optimize = b.standardOptimizeOption(.{ .preferred_optimize_mode = .ReleaseSafe });
    const catalog = b.createModule(.{ .root_source_file = b.path("../catalog/catalog.zig") });
    const exe = b.addExecutable(.{
        .name = "zgames",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .strip = optimize != .Debug,
            .link_libc = true,
        }),
    });
    exe.root_module.addImport("catalog", catalog);
    exe.root_module.linkSystemLibrary("gtk+-3.0", .{});
    exe.root_module.linkSystemLibrary("flatpak", .{});
    exe.root_module.linkSystemLibrary("zlib", .{});
    exe.root_module.linkSystemLibrary("libcurl", .{});
    b.installArtifact(exe);

    const t = b.addTest(.{ .root_module = b.createModule(.{ .root_source_file = b.path("src/news.zig"), .target = target, .link_libc = true }) });
    t.root_module.linkSystemLibrary("libcurl", .{});
    b.step("test", "news parser tests").dependOn(&b.addRunArtifact(t).step);
}
