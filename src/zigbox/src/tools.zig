//! Everyday tools, each a plain function over raw syscalls.
const std = @import("std");
const sys = @import("sys.zig");
const linux = sys.linux;

const Args = []const [*:0]const u8;

fn s(a: [*:0]const u8) []const u8 {
    return std.mem.span(a);
}
fn fail(tool: []const u8, what: [*:0]const u8, rc: usize) u8 {
    sys.eprint("{s}: {s}: {s}\n", .{ tool, s(what), @tagName(sys.errno(rc)) });
    return 1;
}

/// Split args into flag letters (from "-al" style args) and operands.
const Parsed = struct {
    flags: [128]bool = [_]bool{false} ** 128,
    ops: [64][*:0]const u8 = undefined,
    n: usize = 0,
    fn has(self: *const Parsed, c: u8) bool {
        return self.flags[c & 127];
    }
    fn operands(self: *const Parsed) []const [*:0]const u8 {
        return self.ops[0..self.n];
    }
};
fn parse(args: Args) Parsed {
    var p = Parsed{};
    for (args[1..]) |a| {
        const t = s(a);
        if (t.len > 1 and t[0] == '-') {
            for (t[1..]) |c| p.flags[c & 127] = true;
        } else if (p.n < p.ops.len) {
            p.ops[p.n] = a;
            p.n += 1;
        }
    }
    return p;
}

pub fn trueTool(_: Args) u8 {
    return 0;
}
pub fn falseTool(_: Args) u8 {
    return 1;
}
pub fn clear(_: Args) u8 {
    sys.out("\x1b[H\x1b[2J\x1b[3J");
    return 0;
}
pub fn syncTool(_: Args) u8 {
    linux.sync();
    return 0;
}

pub fn echo(args: Args) u8 {
    var start: usize = 1;
    var newline = true;
    if (args.len > 1 and std.mem.eql(u8, s(args[1]), "-n")) {
        newline = false;
        start = 2;
    }
    for (args[start..], 0..) |a, i| {
        if (i > 0) sys.out(" ");
        sys.out(s(a));
    }
    if (newline) sys.out("\n");
    return 0;
}

pub fn pwd(_: Args) u8 {
    var b: [1024]u8 = undefined;
    const rc = linux.getcwd(&b, b.len);
    if (!sys.ok(rc)) return 1;
    sys.print("{s}\n", .{std.mem.sliceTo(&b, 0)});
    return 0;
}

fn copyFd(from: i32, to: i32) bool {
    var b: [32 * 1024]u8 = undefined;
    while (true) {
        const rc = linux.read(from, &b, b.len);
        switch (sys.errno(rc)) {
            .SUCCESS => {
                if (rc == 0) return true;
                sys.writeAll(to, b[0..rc]);
            },
            .INTR => continue,
            else => return false,
        }
    }
}

pub fn cat(args: Args) u8 {
    if (args.len < 2) return if (copyFd(0, 1)) 0 else 1;
    var status: u8 = 0;
    for (args[1..]) |f| {
        const rc = linux.open(f, .{ .ACCMODE = .RDONLY }, 0);
        if (!sys.ok(rc)) {
            status = fail("cat", f, rc);
            continue;
        }
        const fd: i32 = @intCast(rc);
        if (!copyFd(fd, 1)) status = 1;
        _ = linux.close(fd);
    }
    return status;
}

pub fn cp(args: Args) u8 {
    if (args.len != 3) {
        sys.err("usage: cp SRC DST\n");
        return 1;
    }
    var st: linux.Stat = undefined;
    const src_rc = linux.open(args[1], .{ .ACCMODE = .RDONLY }, 0);
    if (!sys.ok(src_rc)) return fail("cp", args[1], src_rc);
    const src: i32 = @intCast(src_rc);
    defer _ = linux.close(src);
    _ = linux.fstat(src, &st);

    // Copying into a directory keeps the file name.
    var dbuf: [1024]u8 = undefined;
    var dst_path = args[2];
    var dst_st: linux.Stat = undefined;
    if (sys.ok(linux.stat(args[2], &dst_st)) and (dst_st.mode & linux.S.IFMT) == linux.S.IFDIR) {
        dst_path = (std.fmt.bufPrintZ(&dbuf, "{s}/{s}", .{ s(args[2]), std.fs.path.basename(s(args[1])) }) catch return 1).ptr;
    }
    const dst_rc = linux.open(dst_path, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, st.mode & 0o7777);
    if (!sys.ok(dst_rc)) return fail("cp", dst_path, dst_rc);
    const dst: i32 = @intCast(dst_rc);
    defer _ = linux.close(dst);
    return if (copyFd(src, dst)) 0 else 1;
}

pub fn mv(args: Args) u8 {
    if (args.len != 3) {
        sys.err("usage: mv SRC DST\n");
        return 1;
    }
    const rc = linux.rename(args[1], args[2]);
    return if (sys.ok(rc)) 0 else fail("mv", args[1], rc);
}

pub fn touch(args: Args) u8 {
    var status: u8 = 0;
    for (args[1..]) |f| {
        const rc = linux.open(f, .{ .ACCMODE = .WRONLY, .CREAT = true }, 0o644);
        if (!sys.ok(rc)) status = fail("touch", f, rc) else _ = linux.close(@intCast(rc));
    }
    return status;
}

pub fn mkdir(args: Args) u8 {
    const p = parse(args);
    var status: u8 = 0;
    for (p.operands()) |d| {
        if (p.has('p')) {
            var b: [1024]u8 = undefined;
            const path = s(d);
            var i: usize = 1;
            while (i <= path.len) : (i += 1) {
                if (i == path.len or path[i] == '/') _ = linux.mkdir(sys.z(&b, path[0..i]), 0o755);
            }
        } else {
            const rc = linux.mkdir(d, 0o755);
            if (!sys.ok(rc)) status = fail("mkdir", d, rc);
        }
    }
    return status;
}

pub fn rmdir(args: Args) u8 {
    var status: u8 = 0;
    for (args[1..]) |d| {
        const rc = linux.rmdir(d);
        if (!sys.ok(rc)) status = fail("rmdir", d, rc);
    }
    return status;
}

fn rmTree(path: [*:0]const u8) u8 {
    var st: linux.Stat = undefined;
    const rc = linux.lstat(path, &st);
    if (!sys.ok(rc)) return fail("rm", path, rc);
    if ((st.mode & linux.S.IFMT) == linux.S.IFDIR) {
        var it = DirIter.open(path) orelse return fail("rm", path, @bitCast(@as(isize, -1)));
        defer it.close();
        while (it.next()) |e| {
            if (std.mem.eql(u8, e.name, ".") or std.mem.eql(u8, e.name, "..")) continue;
            var b: [1024]u8 = undefined;
            const child = std.fmt.bufPrintZ(&b, "{s}/{s}", .{ s(path), e.name }) catch return 1;
            _ = rmTree(child.ptr);
        }
        const r2 = linux.rmdir(path);
        return if (sys.ok(r2)) 0 else fail("rm", path, r2);
    }
    const r3 = linux.unlink(path);
    return if (sys.ok(r3)) 0 else fail("rm", path, r3);
}

pub fn rm(args: Args) u8 {
    const p = parse(args);
    var status: u8 = 0;
    for (p.operands()) |f| {
        if (p.has('r') or p.has('R')) {
            if (rmTree(f) != 0) status = 1;
        } else {
            const rc = linux.unlink(f);
            if (!sys.ok(rc) and !(p.has('f') and sys.errno(rc) == .NOENT)) status = fail("rm", f, rc);
        }
    }
    return status;
}

// ---- directory listing

const Entry = struct { name: []const u8, dtype: u8 };

pub const DirIter = struct {
    fd: i32,
    buf: [8192]u8 align(8) = undefined,
    pos: usize = 0,
    end: usize = 0,

    pub fn open(path: [*:0]const u8) ?DirIter {
        const fd = sys.open(path, .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true }, 0) orelse return null;
        return .{ .fd = fd };
    }
    pub fn close(self: *DirIter) void {
        _ = linux.close(self.fd);
    }
    pub fn next(self: *DirIter) ?Entry {
        if (self.pos >= self.end) {
            const rc = linux.getdents64(self.fd, &self.buf, self.buf.len);
            if (!sys.ok(rc) or rc == 0) return null;
            self.pos = 0;
            self.end = rc;
        }
        const d: *align(1) linux.dirent64 = @ptrCast(&self.buf[self.pos]);
        self.pos += d.reclen;
        const name_ptr: [*:0]const u8 = @ptrCast(&d.name);
        return .{ .name = std.mem.span(name_ptr), .dtype = d.type };
    }
};

fn lessName(_: void, a: Entry, b: Entry) bool {
    return std.mem.lessThan(u8, a.name, b.name);
}

fn modeString(mode: u32, out: *[10]u8) []const u8 {
    out[0] = switch (mode & linux.S.IFMT) {
        linux.S.IFDIR => 'd',
        linux.S.IFLNK => 'l',
        linux.S.IFCHR => 'c',
        linux.S.IFBLK => 'b',
        linux.S.IFIFO => 'p',
        linux.S.IFSOCK => 's',
        else => '-',
    };
    const rwx = "rwxrwxrwx";
    for (0..9) |i| out[i + 1] = if (mode & (@as(u32, 1) << @intCast(8 - i)) != 0) rwx[i] else '-';
    return out[0..10];
}

fn humanSize(n: u64, b: []u8) []const u8 {
    if (n < 1024) return std.fmt.bufPrint(b, "{d}", .{n}) catch "?";
    const units = "KMGT";
    var v: f64 = @floatFromInt(n);
    var u: usize = 0;
    v /= 1024;
    while (v >= 1024 and u < 3) : (u += 1) v /= 1024;
    return std.fmt.bufPrint(b, "{d:.1}{c}", .{ v, units[u] }) catch "?";
}

var ls_names: [64 * 1024]u8 = undefined;

fn isTty(fd: i32) bool {
    var t: linux.termios = undefined;
    return sys.ok(linux.ioctl(fd, linux.T.CGETS, @intFromPtr(&t)));
}

fn lsOne(path: [*:0]const u8, all: bool, long: bool, header: bool) u8 {
    const tty = isTty(1);
    var st: linux.Stat = undefined;
    const rc = linux.stat(path, &st);
    if (!sys.ok(rc)) return fail("ls", path, rc);
    if ((st.mode & linux.S.IFMT) != linux.S.IFDIR) {
        sys.print("{s}\n", .{s(path)});
        return 0;
    }
    var it = DirIter.open(path) orelse return 1;
    defer it.close();
    var entries: [2048]Entry = undefined;
    var n: usize = 0;
    var used: usize = 0;
    while (it.next()) |e| {
        if (!all and e.name.len > 0 and e.name[0] == '.') continue;
        if (n >= entries.len or used + e.name.len > ls_names.len) break;
        @memcpy(ls_names[used .. used + e.name.len], e.name);
        entries[n] = .{ .name = ls_names[used .. used + e.name.len], .dtype = e.dtype };
        used += e.name.len;
        n += 1;
    }
    std.mem.sort(Entry, entries[0..n], {}, lessName);
    if (header) sys.print("{s}:\n", .{s(path)});
    for (entries[0..n]) |e| {
        const color: []const u8 = if (!tty) "" else switch (e.dtype) {
            linux.DT.DIR => "\x1b[1;34m",
            linux.DT.LNK => "\x1b[1;36m",
            linux.DT.CHR, linux.DT.BLK => "\x1b[1;33m",
            else => "",
        };
        const reset: []const u8 = if (color.len > 0) "\x1b[0m" else "";
        if (long) {
            var b: [1024]u8 = undefined;
            const full = std.fmt.bufPrintZ(&b, "{s}/{s}", .{ s(path), e.name }) catch continue;
            var es: linux.Stat = undefined;
            if (!sys.ok(linux.lstat(full.ptr, &es))) continue;
            var mb: [10]u8 = undefined;
            var sb: [16]u8 = undefined;
            sys.print("{s} {s: >7} {s}{s}{s}\n", .{ modeString(es.mode, &mb), humanSize(@intCast(es.size), &sb), color, e.name, reset });
        } else {
            sys.print("{s}{s}{s}\n", .{ color, e.name, reset });
        }
    }
    return 0;
}

pub fn ls(args: Args) u8 {
    const p = parse(args);
    const ops = p.operands();
    if (ops.len == 0) return lsOne(".", p.has('a'), p.has('l'), false);
    var status: u8 = 0;
    for (ops) |d| {
        if (lsOne(d, p.has('a'), p.has('l'), ops.len > 1) != 0) status = 1;
    }
    return status;
}

// ---- system info

pub fn uname(args: Args) u8 {
    var u: linux.utsname = undefined;
    _ = linux.uname(&u);
    const all = args.len > 1 and std.mem.eql(u8, s(args[1]), "-a");
    if (all) {
        sys.print("{s} {s} {s} {s} {s}\n", .{
            std.mem.sliceTo(&u.sysname, 0), std.mem.sliceTo(&u.nodename, 0), std.mem.sliceTo(&u.release, 0),
            std.mem.sliceTo(&u.version, 0), std.mem.sliceTo(&u.machine, 0),
        });
    } else sys.print("{s}\n", .{std.mem.sliceTo(&u.sysname, 0)});
    return 0;
}

pub fn hostname(args: Args) u8 {
    if (args.len > 1) {
        const n = s(args[1]);
        const rc = linux.syscall2(.sethostname, @intFromPtr(n.ptr), n.len);
        return if (sys.ok(rc)) 0 else fail("hostname", args[1], rc);
    }
    var u: linux.utsname = undefined;
    _ = linux.uname(&u);
    sys.print("{s}\n", .{std.mem.sliceTo(&u.nodename, 0)});
    return 0;
}

pub fn free(_: Args) u8 {
    var b: [4096]u8 = undefined;
    const data = sys.readFile("/proc/meminfo", &b) orelse return 1;
    const total = meminfo(data, "MemTotal:");
    const avail = meminfo(data, "MemAvailable:");
    const swap = meminfo(data, "SwapTotal:");
    const swapfree = meminfo(data, "SwapFree:");
    sys.out("         total      used      free\n");
    sys.print("Mem:  {d: >6} MB {d: >6} MB {d: >6} MB\n", .{ total / 1024, (total - avail) / 1024, avail / 1024 });
    sys.print("Swap: {d: >6} MB {d: >6} MB {d: >6} MB\n", .{ swap / 1024, (swap - swapfree) / 1024, swapfree / 1024 });
    return 0;
}

fn meminfo(data: []const u8, key: []const u8) u64 {
    const i = std.mem.indexOf(u8, data, key) orelse return 0;
    var it = std.mem.tokenizeAny(u8, data[i + key.len ..], " \n");
    return std.fmt.parseInt(u64, it.next() orelse "0", 10) catch 0;
}

pub fn uptime(_: Args) u8 {
    var info: linux.Sysinfo = undefined;
    _ = linux.sysinfo(&info);
    const up: u64 = @intCast(info.uptime);
    sys.print("up {d}h {d}m {d}s, {d} processes\n", .{ up / 3600, (up / 60) % 60, up % 60, info.procs });
    return 0;
}

pub fn ps(_: Args) u8 {
    var it = DirIter.open("/proc") orelse return 1;
    defer it.close();
    sys.out("  PID S  RSS(KB) COMMAND\n");
    while (it.next()) |e| {
        const pid = std.fmt.parseInt(u32, e.name, 10) catch continue;
        var pb: [64]u8 = undefined;
        var b: [1024]u8 = undefined;
        const stat = sys.readFile((std.fmt.bufPrintZ(&pb, "/proc/{d}/stat", .{pid}) catch continue).ptr, &b) orelse continue;
        // "pid (comm) S ppid ..." — comm can contain spaces, so find the last ')'.
        const l = std.mem.indexOfScalar(u8, stat, '(') orelse continue;
        const r = std.mem.lastIndexOfScalar(u8, stat, ')') orelse continue;
        const comm = stat[l + 1 .. r];
        const state = if (r + 2 < stat.len) stat[r + 2] else '?';
        var fields = std.mem.tokenizeScalar(u8, stat[r + 2 ..], ' ');
        var k: usize = 0;
        var rss_pages: u64 = 0;
        while (fields.next()) |f| : (k += 1) {
            if (k == 21) { // field 24 overall: rss
                rss_pages = std.fmt.parseInt(u64, f, 10) catch 0;
                break;
            }
        }
        sys.print("{d: >5} {c} {d: >8} {s}\n", .{ pid, state, rss_pages * 4, comm });
    }
    return 0;
}

pub fn dmesg(_: Args) u8 {
    const size = 512 * 1024;
    const buf = std.heap.page_allocator.alloc(u8, size) catch return 1;
    defer std.heap.page_allocator.free(buf);
    const rc = linux.syscall3(.syslog, 3, @intFromPtr(buf.ptr), size); // SYSLOG_ACTION_READ_ALL
    if (!sys.ok(rc)) return fail("dmesg", "syslog", rc);
    // Drop the "<6>" priority prefixes.
    var lines = std.mem.splitScalar(u8, buf[0..rc], '\n');
    while (lines.next()) |l| {
        var line = l;
        if (line.len > 2 and line[0] == '<') if (std.mem.indexOfScalar(u8, line, '>')) |gt| {
            line = line[gt + 1 ..];
        };
        if (line.len > 0) sys.print("{s}\n", .{line});
    }
    return 0;
}

pub fn kill(args: Args) u8 {
    var sig: i32 = linux.SIG.TERM;
    var i: usize = 1;
    if (args.len > 1 and s(args[1]).len > 1 and s(args[1])[0] == '-') {
        sig = std.fmt.parseInt(i32, s(args[1])[1..], 10) catch linux.SIG.TERM;
        i = 2;
    }
    var status: u8 = 0;
    for (args[i..]) |a| {
        const pid = std.fmt.parseInt(i32, s(a), 10) catch {
            status = 1;
            continue;
        };
        const rc = linux.kill(pid, sig);
        if (!sys.ok(rc)) status = fail("kill", a, rc);
    }
    return status;
}

pub fn sleep(args: Args) u8 {
    if (args.len < 2) return 1;
    const secs = std.fmt.parseFloat(f64, s(args[1])) catch return 1;
    sys.sleepMs(@intFromFloat(secs * 1000));
    return 0;
}

pub fn mount(args: Args) u8 {
    var fstype: ?[*:0]const u8 = null;
    var mflags: u32 = 0;
    var mdata: [256]u8 = undefined;
    mdata[0] = 0;
    var ops: [2][*:0]const u8 = undefined;
    var n: usize = 0;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, s(args[i]), "-t") and i + 1 < args.len) {
            i += 1;
            fstype = args[i];
        } else if (std.mem.eql(u8, s(args[i]), "-o") and i + 1 < args.len) {
            i += 1;
            var it = std.mem.tokenizeScalar(u8, s(args[i]), ',');
            var dn: usize = 0;
            while (it.next()) |o| {
                if (std.mem.eql(u8, o, "ro")) mflags |= linux.MS.RDONLY else if (std.mem.eql(u8, o, "rw")) {} else if (std.mem.eql(u8, o, "remount")) mflags |= linux.MS.REMOUNT else if (std.mem.eql(u8, o, "noatime")) mflags |= linux.MS.NOATIME else if (std.mem.eql(u8, o, "nosuid")) mflags |= linux.MS.NOSUID else if (std.mem.eql(u8, o, "nodev")) mflags |= linux.MS.NODEV else if (std.mem.eql(u8, o, "noexec")) mflags |= linux.MS.NOEXEC else if (std.mem.eql(u8, o, "bind")) mflags |= linux.MS.BIND else if (std.mem.eql(u8, o, "loop")) {} else if (dn + o.len + 2 < mdata.len) {
                    if (dn > 0) {
                        mdata[dn] = ',';
                        dn += 1;
                    }
                    @memcpy(mdata[dn .. dn + o.len], o);
                    dn += o.len;
                }
            }
            mdata[dn] = 0;
        } else if (s(args[i]).len > 1 and s(args[i])[0] == '-') {
            // ignore other flags such as -v
        } else if (n < 2) {
            ops[n] = args[i];
            n += 1;
        }
    }
    if (n == 0) {
        var b: [16 * 1024]u8 = undefined;
        sys.out(sys.readFile("/proc/mounts", &b) orelse return 1);
        return 0;
    }
    if (n != 2) {
        sys.err("usage: mount [-t TYPE] DEVICE DIR\n");
        return 1;
    }
    // A regular file as the source: attach it to a free loop device first.
    var loopname: [24:0]u8 = undefined;
    if (loopSetup(ops[0], mflags & linux.MS.RDONLY != 0, &loopname)) |dev| {
        ops[0] = dev;
        if (fstype == null) fstype = "squashfs";
    }
    if (fstype) |t| {
        const rc = linux.mount(ops[0], ops[1], t, mflags, if (mdata[0] != 0) @intFromPtr(&mdata) else 0);
        return if (sys.ok(rc)) 0 else fail("mount", ops[0], rc);
    }
    // No type given: try the common ones.
    const guesses = [_][*:0]const u8{ "ext4", "vfat", "exfat", "squashfs", "iso9660" };
    var rc: usize = 0;
    for (guesses) |g| {
        rc = linux.mount(ops[0], ops[1], g, mflags, if (mdata[0] != 0) @intFromPtr(&mdata) else 0);
        if (sys.ok(rc)) return 0;
    }
    return fail("mount", ops[0], rc);
}

pub fn loopSetup(src: [*:0]const u8, ro: bool, name: *[24:0]u8) ?[*:0]const u8 {
    const ffd = linux.open(src, .{ .ACCMODE = if (ro) .RDONLY else .RDWR, .CLOEXEC = true }, 0);
    if (!sys.ok(ffd)) return null;
    defer _ = linux.close(@intCast(ffd));
    var st: linux.Stat = undefined;
    if (!sys.ok(linux.fstat(@intCast(ffd), &st)) or (st.mode & linux.S.IFMT) != linux.S.IFREG) return null;
    const ctl = linux.open("/dev/loop-control", .{ .ACCMODE = .RDWR, .CLOEXEC = true }, 0);
    if (!sys.ok(ctl)) return null;
    defer _ = linux.close(@intCast(ctl));
    const num = linux.ioctl(@intCast(ctl), 0x4C82, 0); // LOOP_CTL_GET_FREE
    if (!sys.ok(num)) return null;
    const nm = std.fmt.bufPrintZ(name, "/dev/loop{d}", .{num}) catch return null;
    const lfd = linux.open(nm, .{ .ACCMODE = if (ro) .RDONLY else .RDWR, .CLOEXEC = true }, 0);
    if (!sys.ok(lfd)) return null;
    // lfd stays open until this process exits: with AUTOCLEAR, closing it
    // before mount() would detach the device. The mount keeps it bound after.
    if (!sys.ok(linux.ioctl(@intCast(lfd), 0x4C00, ffd))) return null; // LOOP_SET_FD
    var info = std.mem.zeroes([232]u8); // struct loop_info64
    const flags: u32 = 4 | @as(u32, if (ro) 1 else 0); // AUTOCLEAR | READ_ONLY
    std.mem.writeInt(u32, info[52..56], flags, .little);
    _ = linux.ioctl(@intCast(lfd), 0x4C04, @intFromPtr(&info)); // LOOP_SET_STATUS64
    return nm.ptr;
}

pub fn umount(args: Args) u8 {
    var status: u8 = 0;
    for (args[1..]) |d| {
        if (s(d).len > 1 and s(d)[0] == '-') continue;
        const rc = linux.umount2(d, 0);
        if (!sys.ok(rc)) status = fail("umount", d, rc);
    }
    return status;
}

fn shutdown(cmd: linux.LINUX_REBOOT.CMD) u8 {
    sys.out("Syncing disks...\n");
    linux.sync();
    _ = linux.kill(-1, linux.SIG.TERM);
    sys.sleepMs(300);
    linux.sync();
    const rc = linux.reboot(.MAGIC1, .MAGIC2, cmd, null);
    return fail("reboot", "reboot", rc);
}
pub fn reboot(_: Args) u8 {
    return shutdown(.RESTART);
}
pub fn poweroff(_: Args) u8 {
    return shutdown(.POWER_OFF);
}
