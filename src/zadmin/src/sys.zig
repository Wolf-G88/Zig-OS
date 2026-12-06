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

// ------------------------------------------------------------------ additions for zadmin

pub fn exists(path: [*:0]const u8) bool {
    var st: linux.Stat = undefined;
    return ok(linux.stat(path, &st));
}

/// Format into a NUL-terminated buffer for syscalls.
pub fn zfmt(buf: []u8, comptime fmt: []const u8, args: anytype) [*:0]const u8 {
    const s = std.fmt.bufPrintZ(buf, fmt, args) catch {
        buf[0] = 0;
        return @ptrCast(buf.ptr);
    };
    return s.ptr;
}

/// Write a whole file atomically: path.new, fsync, rename.
pub fn writeFileAtomic(path: []const u8, data: []const u8, mode: linux.mode_t) bool {
    var pb: [512]u8 = undefined;
    var tb: [520]u8 = undefined;
    const p = z(&pb, path);
    const t = zfmt(&tb, "{s}.new", .{path});
    const fd = open(t, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true }, mode) orelse return false;
    writeAll(fd, data);
    _ = linux.fchmod(fd, mode);
    _ = linux.fsync(fd);
    _ = linux.close(fd);
    return ok(linux.rename(t, p));
}

pub fn writeFile(path: [*:0]const u8, data: []const u8, mode: linux.mode_t) bool {
    const fd = open(path, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true }, mode) orelse return false;
    writeAll(fd, data);
    _ = linux.close(fd);
    return true;
}

pub fn mkdirs(path: []const u8, mode: linux.mode_t) void {
    var b: [512]u8 = undefined;
    var i: usize = 1;
    while (i <= path.len) : (i += 1) {
        if (i == path.len or path[i] == '/') _ = linux.mkdir(z(&b, path[0..i]), mode);
    }
}

/// Run a program and wait. Returns exit status (255 on failure to run).
pub fn run(argv: []const ?[*:0]const u8, quiet: bool) u8 {
    var av: [32:null]?[*:0]const u8 = [_:null]?[*:0]const u8{null} ** 32;
    for (argv, 0..) |a, i| av[i] = a;
    const pid = linux.fork();
    if (!ok(pid)) return 255;
    if (pid == 0) {
        if (quiet) {
            if (open("/dev/null", .{ .ACCMODE = .RDWR }, 0)) |n| {
                _ = linux.dup2(n, 1);
                _ = linux.dup2(n, 2);
            }
        }
        const envp = [_:null]?[*:0]const u8{ "PATH=/usr/sbin:/usr/bin:/sbin:/bin", "LANG=C" };
        _ = linux.execve(av[0].?, &av, &envp);
        linux.exit(127);
    }
    var status: u32 = 0;
    while (true) {
        const rc = linux.wait4(@intCast(pid), &status, 0, null);
        if (errno(rc) == .INTR) continue;
        break;
    }
    if (linux.W.IFEXITED(status)) return linux.W.EXITSTATUS(status);
    return 255;
}

pub fn lchown(path: [*:0]const u8, uid: u32, gid: u32) usize {
    return linux.syscall5(.fchownat, @bitCast(@as(isize, linux.AT.FDCWD)), @intFromPtr(path), uid, gid, linux.AT.SYMLINK_NOFOLLOW);
}
pub fn fchownat(dirfd: i32, path: [*:0]const u8, uid: u32, gid: u32) usize {
    return linux.syscall5(.fchownat, @bitCast(@as(isize, dirfd)), @intFromPtr(path), uid, gid, linux.AT.SYMLINK_NOFOLLOW);
}
