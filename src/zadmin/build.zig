const std = @import("std");

pub fn build(b: *std.Build) void {
    // Static x86_64 Linux, no libc, x86-64-v2 (Celeron N4020), like zigbox.
    const target = b.standardTargetOptions(.{ .default_target = .{
        .cpu_arch = .x86_64,
        .os_tag = .linux,
        .abi = .none,
        .cpu_model = .{ .explicit = &std.Target.x86.cpu.x86_64_v2 },
    } });
    const optimize = b.standardOptimizeOption(.{ .preferred_optimize_mode = .ReleaseSmall });
    // zoo: the small setuid admin command. zadmin: installer + account tools (not setuid).
    for ([_][]const u8{ "zoo", "zadmin" }) |name| {
        const exe = b.addExecutable(.{
            .name = name,
            .root_module = b.createModule(.{
                .root_source_file = b.path(b.fmt("src/{s}.zig", .{name})),
                .target = target,
                .optimize = optimize,
                .strip = optimize != .Debug,
                .single_threaded = true,
            }),
        });
        b.installArtifact(exe);
    }
}
