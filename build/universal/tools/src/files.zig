//! Small file helpers shared by the build steps.
const std = @import("std");
const Dir = std.fs.Dir;

/// Copies a file (following links), creating folders as needed and keeping its mode and times.
pub fn copy(src: Dir, dst: Dir, rel: []const u8) !void {
    if (std.fs.path.dirname(rel)) |d| try dst.makePath(d);
    const in = try src.openFile(rel, .{});
    defer in.close();
    const st = try in.stat();
    try src.copyFile(rel, dst, rel, .{});
    const out = try dst.openFile(rel, .{ .mode = .read_write });
    defer out.close();
    try out.updateTimes(st.atime, st.mtime);
}

pub fn print(comptime fmt: []const u8, args: anytype) !void {
    var buf: [1024]u8 = undefined;
    var w = std.fs.File.stdout().writerStreaming(&buf);
    try w.interface.print(fmt, args);
    try w.interface.flush();
}
