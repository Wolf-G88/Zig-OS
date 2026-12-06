//! Thin helpers over raw Linux syscalls. zigbox talks to the kernel directly: no libc.
const std = @import("std");
pub const linux = std.os.linux;

pub fn errno(rc: usize) linux.E {
    return linux.E.init(rc);
}
pub fn ok(rc: usize) bool {
    return errno(rc) == .SUCCESS;
}

pub fn writeAll(fd: i32, s: []const u8) void {
    var rest = s;
    while (rest.len > 0) {
        const rc = linux.write(fd, rest.ptr, rest.len);
        switch (errno(rc)) {
            .SUCCESS => rest = rest[rc..],
            .INTR => continue,
            else => return,
        }
    }
}
pub fn out(s: []const u8) void {
    writeAll(1, s);
}
pub fn err(s: []const u8) void {
    writeAll(2, s);
}
pub fn print(comptime fmt: []const u8, args: anytype) void {
    var buf: [4096]u8 = undefined;
    out(std.fmt.bufPrint(&buf, fmt, args) catch return);
}
pub fn eprint(comptime fmt: []const u8, args: anytype) void {
    var buf: [4096]u8 = undefined;
    err(std.fmt.bufPrint(&buf, fmt, args) catch return);
}

/// Copy `s` into `buf` with a trailing NUL so it can be passed to a syscall.
pub fn z(buf: []u8, s: []const u8) [*:0]const u8 {
    const n = @min(s.len, buf.len - 1);
    @memcpy(buf[0..n], s[0..n]);
    buf[n] = 0;
    return @ptrCast(buf.ptr);
}

pub fn open(path: [*:0]const u8, flags: linux.O, mode: linux.mode_t) ?i32 {
    const rc = linux.open(path, flags, mode);
    if (!ok(rc)) return null;
    return @intCast(rc);
}

/// Read a whole (small) file such as one in /proc into `buf`.
pub fn readFile(path: [*:0]const u8, buf: []u8) ?[]u8 {
    const fd = open(path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0) orelse return null;
    defer _ = linux.close(fd);
    var n: usize = 0;
    while (n < buf.len) {
        const rc = linux.read(fd, buf[n..].ptr, buf.len - n);
        switch (errno(rc)) {
            .SUCCESS => {
                if (rc == 0) break;
                n += rc;
            },
            .INTR => continue,
            else => return null,
        }
    }
    return buf[0..n];
}

pub fn sleepMs(ms: u64) void {
    const ts = linux.timespec{ .sec = @intCast(ms / 1000), .nsec = @intCast((ms % 1000) * 1_000_000) };
    _ = linux.nanosleep(&ts, null);
}

pub fn mkdirP(path: [*:0]const u8, mode: linux.mode_t) void {
    _ = linux.mkdir(path, mode);
}
