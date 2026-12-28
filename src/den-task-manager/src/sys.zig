//! Reads what the kernel reports in /proc and /sys. Nothing is cached on disk
//! and nothing runs between samples.
const std = @import("std");
const posix = std.posix;
const linux = std.os.linux;
const gpa = std.heap.c_allocator;

extern fn statvfs(path: [*:0]const u8, buf: *[128]u8) c_int;

pub const hist_len = 120;
pub const Hist = struct {
    v: [hist_len]f32 = @splat(0),
    i: usize = 0,
    fn add(h: *Hist, x: f32) void {
        h.v[h.i] = x;
        h.i = (h.i + 1) % hist_len;
    }
    pub fn max(h: *const Hist) f32 {
        var m: f32 = 0;
        for (h.v) |x| m = @max(m, x);
        return m;
    }
};

pub const Proc = struct {
    pid: i32,
    ppid: i32 = 0,
    start: u64 = 0,
    uid: u32 = 0,
    state: u8 = '?',
    nice: i32 = 0,
    threads: u32 = 0,
    ticks: u64 = 0,
    cpu: f32 = 0, // percent of the whole machine
    mem: u64 = 0,
    rd_total: u64 = 0,
    wr_total: u64 = 0,
    rd: f32 = 0,
    wr: f32 = 0,
    net: f32 = 0,
    net_new: u64 = 0,
    io_ok: bool = true,
    io_known: bool = false,
    fresh: bool = true,
    kernel: bool = false,
    app_known: bool = false,
    app: i32 = -1,
    comm: [16]u8 = @splat(0),
    name_buf: [40]u8 = undefined,
    name_len: u8 = 0,

    pub fn name(p: *const Proc) []const u8 {
        return p.name_buf[0..p.name_len];
    }
};

pub var procs: std.ArrayList(Proc) = .empty;
var spare: std.ArrayList(Proc) = .empty;
pub var threads: u64 = 0;
pub var kernel_threads = false;
pub var want_io = true;
pub var me: u32 = 0;

pub const Core = struct { busy: u64 = 0, total: u64 = 0, pct: f32 = 0 };
pub var cores: std.ArrayList(Core) = .empty;
var all: Core = .{};
pub var cpu: f32 = 0;
pub var cpu_hist: Hist = .{};

pub const Mem = struct { total: u64 = 0, avail: u64 = 0, free: u64 = 0, buffers: u64 = 0, cached: u64 = 0, sreclaim: u64 = 0, shmem: u64 = 0, swap_total: u64 = 0, swap_free: u64 = 0 };
pub var mem: Mem = .{};
pub var mem_hist: Hist = .{};
pub fn memUsed() u64 {
    return mem.total -| mem.avail;
}

pub const Disk = struct { name: [32]u8 = undefined, len: u8 = 0, rd: u64 = 0, wr: u64 = 0, busy: u64 = 0, real: bool = false, rd_s: f32 = 0, wr_s: f32 = 0, pct: f32 = 0 };
var disks: std.ArrayList(Disk) = .empty;
pub var disk_rd: f32 = 0;
pub var disk_wr: f32 = 0;
pub var disk_pct: f32 = 0;
pub var rd_hist: Hist = .{};
pub var wr_hist: Hist = .{};
pub var busy_hist: Hist = .{};

pub const Nic = struct { name: [16]u8 = undefined, len: u8 = 0, rx: u64 = 0, tx: u64 = 0, real: bool = false };
var nics: std.ArrayList(Nic) = .empty;
pub var net_rx: f32 = 0;
pub var net_tx: f32 = 0;
pub var rx_hist: Hist = .{};
pub var tx_hist: Hist = .{};

var last: i128 = 0;
var last_procs: i128 = 0;
var proc_dir: posix.fd_t = -1;
var page: u64 = 4096;
var turn: u32 = 0;
const hz = 100; // USER_HZ, fixed by the kernel's interface

/// The error in a raw system call's result. std's own check reads the C
/// library's errno instead, which these calls never set.
pub fn err(rc: usize) linux.E {
    const v: isize = @bitCast(rc);
    return if (v < 0 and v > -4096) @enumFromInt(-v) else .SUCCESS;
}

pub fn slurp(dir: posix.fd_t, path: [:0]const u8, buf: []u8) ?[]u8 {
    const f = posix.openatZ(dir, path, .{ .CLOEXEC = true }, 0) catch return null;
    defer posix.close(f);
    var n: usize = 0;
    while (n < buf.len) {
        // Directly, because "permission denied" is an everyday answer here.
        const k = linux.read(f, buf[n..].ptr, buf.len - n);
        if (err(k) != .SUCCESS) return if (n > 0) buf[0..n] else null;
        if (k == 0) break;
        n += k;
    }
    return buf[0..n];
}
pub fn slurpLine(path: [:0]const u8, buf: []u8) ?[]const u8 {
    const s = slurp(posix.AT.FDCWD, path, buf) orelse return null;
    return std.mem.trim(u8, s, " \n\t\x00");
}
fn num(s: []const u8) u64 {
    return std.fmt.parseInt(u64, s, 10) catch 0;
}
fn exists(comptime fmt: []const u8, name: []const u8) bool {
    var b: [128]u8 = undefined;
    const p = std.fmt.bufPrintZ(&b, fmt, .{name}) catch return false;
    posix.accessZ(p, posix.F_OK) catch return false;
    return true;
}

pub fn init() void {
    me = linux.geteuid();
    page = std.heap.pageSize();
    proc_dir = posix.openatZ(posix.AT.FDCWD, "/proc", .{ .DIRECTORY = true, .CLOEXEC = true }, 0) catch -1;
}

/// Whole machine figures: four small files.
pub fn sampleSystem() void {
    const now = std.time.nanoTimestamp();
    const dt: f32 = if (last == 0) 0 else @as(f32, @floatFromInt(now - last)) / 1e9;
    last = now;
    var b: [32768]u8 = undefined;
    if (slurp(proc_dir, "stat", &b)) |s| readCpu(s);
    if (slurp(proc_dir, "meminfo", b[0..4096])) |s| readMem(s);
    if (slurp(proc_dir, "diskstats", &b)) |s| readDisks(s, dt);
    if (slurp(proc_dir, "net/dev", &b)) |s| readNet(s, dt);
    if (slurp(proc_dir, "loadavg", b[0..256])) |s| {
        if (std.mem.indexOfScalar(u8, s, '/')) |i| {
            const e = std.mem.indexOfScalarPos(u8, s, i, ' ') orelse s.len;
            threads = num(s[i + 1 .. e]);
        }
    }
    cpu_hist.add(cpu / 100);
    mem_hist.add(@as(f32, @floatFromInt(memUsed())) / @as(f32, @floatFromInt(@max(1, mem.total))));
    rd_hist.add(disk_rd);
    wr_hist.add(disk_wr);
    busy_hist.add(disk_pct / 100);
    rx_hist.add(net_rx);
    tx_hist.add(net_tx);
}

fn readCpu(s: []const u8) void {
    var it = std.mem.splitScalar(u8, s, '\n');
    var n: usize = 0;
    while (it.next()) |l| {
        if (!std.mem.startsWith(u8, l, "cpu")) break;
        var f = std.mem.tokenizeScalar(u8, l, ' ');
        const id = f.next().?;
        var total: u64 = 0;
        var idle: u64 = 0;
        for (0..8) |i| {
            const v = num(f.next() orelse break);
            total += v;
            if (i == 3 or i == 4) idle += v;
        }
        const c = if (id.len == 3) &all else blk: {
            if (n == cores.items.len) cores.append(gpa, .{}) catch return;
            n += 1;
            break :blk &cores.items[n - 1];
        };
        const busy = total - idle;
        const d = total -| c.total;
        if (c.total != 0 and d > 0) c.pct = @as(f32, @floatFromInt(@min(busy -| c.busy, d))) * 100 / @as(f32, @floatFromInt(d));
        c.total = total;
        c.busy = busy;
    }
    cores.shrinkRetainingCapacity(@max(n, 1));
    cpu = all.pct;
}

fn readMem(s: []const u8) void {
    var it = std.mem.splitScalar(u8, s, '\n');
    while (it.next()) |l| {
        const c = std.mem.indexOfScalar(u8, l, ':') orelse continue;
        inline for (.{ .{ "MemTotal", "total" }, .{ "MemAvailable", "avail" }, .{ "MemFree", "free" }, .{ "Buffers", "buffers" }, .{ "Cached", "cached" }, .{ "SReclaimable", "sreclaim" }, .{ "Shmem", "shmem" }, .{ "SwapTotal", "swap_total" }, .{ "SwapFree", "swap_free" } }) |p| {
            if (std.mem.eql(u8, l[0..c], p[0])) {
                var f = std.mem.tokenizeScalar(u8, l[c + 1 ..], ' ');
                @field(mem, p[1]) = num(f.next() orelse "0") * 1024;
            }
        }
    }
}

fn readDisks(s: []const u8, dt: f32) void {
    disk_rd = 0;
    disk_wr = 0;
    disk_pct = 0;
    var it = std.mem.splitScalar(u8, s, '\n');
    while (it.next()) |l| {
        var f = std.mem.tokenizeScalar(u8, l, ' ');
        _ = f.next() orelse continue;
        _ = f.next() orelse continue;
        const name = f.next() orelse continue;
        if (name.len > 32) continue;
        const d = for (disks.items) |*d| {
            if (std.mem.eql(u8, d.name[0..d.len], name)) break d;
        } else blk: {
            // Only drives that are hardware: no partitions, loops, mapper or RAM disks.
            var x: Disk = .{ .len = @intCast(name.len) };
            @memcpy(x.name[0..name.len], name);
            x.real = exists("/sys/block/{s}/device", name);
            disks.append(gpa, x) catch return;
            break :blk &disks.items[disks.items.len - 1];
        };
        if (!d.real) continue;
        var v: [10]u64 = @splat(0);
        for (&v) |*x| x.* = num(f.next() orelse break);
        const rd = v[2] * 512;
        const wr = v[6] * 512;
        if (d.rd + d.wr + d.busy > 0 and dt > 0) {
            d.rd_s = @as(f32, @floatFromInt(rd -| d.rd)) / dt;
            d.wr_s = @as(f32, @floatFromInt(wr -| d.wr)) / dt;
            d.pct = @min(100, @as(f32, @floatFromInt(v[9] -| d.busy)) / 10 / dt);
        }
        d.rd = rd;
        d.wr = wr;
        d.busy = v[9];
        disk_rd += d.rd_s;
        disk_wr += d.wr_s;
        disk_pct = @max(disk_pct, d.pct);
    }
}

fn readNet(s: []const u8, dt: f32) void {
    net_rx = 0;
    net_tx = 0;
    var it = std.mem.splitScalar(u8, s, '\n');
    while (it.next()) |l| {
        const c = std.mem.indexOfScalar(u8, l, ':') orelse continue;
        const name = std.mem.trim(u8, l[0..c], " ");
        if (name.len > 16) continue;
        const n = for (nics.items) |*n| {
            if (std.mem.eql(u8, n.name[0..n.len], name)) break n;
        } else blk: {
            // Bridges, tunnels and containers would count the same bytes twice.
            var x: Nic = .{ .len = @intCast(name.len) };
            @memcpy(x.name[0..name.len], name);
            x.real = exists("/sys/class/net/{s}/device", name);
            nics.append(gpa, x) catch return;
            break :blk &nics.items[nics.items.len - 1];
        };
        if (!n.real) continue;
        var f = std.mem.tokenizeScalar(u8, l[c + 1 ..], ' ');
        var v: [9]u64 = @splat(0);
        for (&v) |*x| x.* = num(f.next() orelse break);
        if (n.rx + n.tx > 0 and dt > 0) {
            net_rx += @as(f32, @floatFromInt(v[0] -| n.rx)) / dt;
            net_tx += @as(f32, @floatFromInt(v[8] -| n.tx)) / dt;
        }
        n.rx = v[0];
        n.tx = v[8];
    }
}

/// Every process: one short file each, two when disk columns are on screen.
pub fn sampleProcs() void {
    const now = std.time.nanoTimestamp();
    const dt: f32 = if (last_procs == 0) 0 else @as(f32, @floatFromInt(now - last_procs)) / 1e9;
    last_procs = now;
    turn +%= 1;
    spare.clearRetainingCapacity();
    posix.lseek_SET(proc_dir, 0) catch return;
    var o: usize = 0;
    var b: [8192]u8 align(8) = undefined;
    while (true) {
        const n = linux.getdents64(proc_dir, &b, b.len);
        if (err(n) != .SUCCESS or n == 0) break;
        var i: usize = 0;
        while (i < n) {
            const e: *align(1) linux.dirent64 = @ptrCast(&b[i]);
            const nm = std.mem.sliceTo(@as([*:0]const u8, @ptrCast(&e.name)), 0);
            i += e.reclen;
            const pid = std.fmt.parseInt(i32, nm, 10) catch continue;
            // Both lists are in PID order, so matching them is one walk.
            while (o < procs.items.len and procs.items[o].pid < pid) o += 1;
            const old: ?*Proc = if (o < procs.items.len and procs.items[o].pid == pid) &procs.items[o] else null;
            var p: Proc = if (old) |x| x.* else .{ .pid = pid };
            // A kernel thread nobody looks at stays unread most of the time.
            if (p.kernel and !kernel_threads and (turn + @as(u32, @bitCast(pid))) % 16 != 0) {
                p.ticks = 0;
            } else if (!read(&p, dt)) continue;
            spare.append(gpa, p) catch return;
        }
    }
    std.mem.swap(std.ArrayList(Proc), &procs, &spare);
    // A new list after a burst of processes should not keep its size forever.
    if (spare.capacity > 256 and spare.capacity > procs.items.len * 3) spare.clearAndFree(gpa);
}

fn read(p: *Proc, dt: f32) bool {
    var pb: [32]u8 = undefined;
    var b: [1024]u8 = undefined;
    const path = std.fmt.bufPrintZ(&pb, "{d}/stat", .{p.pid}) catch return false;
    const s = slurp(proc_dir, path, &b) orelse return false;
    const a = std.mem.indexOfScalar(u8, s, '(') orelse return false;
    const z = std.mem.lastIndexOfScalar(u8, s, ')') orelse return false;
    if (z + 2 > s.len) return false;
    var f = std.mem.tokenizeScalar(u8, s[z + 2 ..], ' ');
    var v: [22][]const u8 = @splat("0");
    for (&v) |*x| x.* = f.next() orelse break;
    const start = num(v[19]);
    if (start != p.start) p.* = .{ .pid = p.pid, .start = start }; // the number was reused
    p.state = v[0][0];
    p.ppid = @intCast(num(v[1]));
    p.nice = std.fmt.parseInt(i32, v[16], 10) catch 0;
    p.threads = @intCast(num(v[17]));
    p.mem = num(v[21]) * page;
    const ticks = num(v[11]) + num(v[12]);
    const known = !p.fresh and p.ticks != 0;
    p.cpu = if (known and dt > 0) @min(100, @as(f32, @floatFromInt(ticks -| p.ticks)) * 100 / hz / dt / @as(f32, @floatFromInt(@max(1, cores.items.len)))) else 0;
    p.ticks = ticks;
    const comm = s[a + 1 .. z];
    if (p.fresh or !std.mem.eql(u8, std.mem.sliceTo(&p.comm, 0), comm[0..@min(comm.len, 16)])) {
        p.kernel = p.pid == 2 or p.ppid == 2;
        p.app_known = false;
        rename(p, comm);
    }
    if (p.fresh or (turn +% @as(u32, @bitCast(p.pid))) % 16 == 0) owner(p);
    p.fresh = false;
    if (want_io and !p.kernel and p.io_ok) readIo(p, dt) else if (!want_io) {
        p.io_known = false;
    }
    return true;
}

fn owner(p: *Proc) void {
    var pb: [16]u8 = undefined;
    const path = std.fmt.bufPrintZ(&pb, "{d}", .{p.pid}) catch return;
    const st = posix.fstatatZ(proc_dir, path, 0) catch return;
    p.uid = st.uid;
}

/// The kernel cuts names at 15 letters; the command line has the rest.
fn rename(p: *Proc, comm: []const u8) void {
    p.comm = @splat(0);
    const k = @min(comm.len, 16);
    @memcpy(p.comm[0..k], comm[0..k]);
    var nm = comm;
    var b: [512]u8 = undefined;
    if (comm.len == 15 and !p.kernel) {
        var pb: [32]u8 = undefined;
        const path = std.fmt.bufPrintZ(&pb, "{d}/cmdline", .{p.pid}) catch unreachable;
        var arg = std.mem.splitScalar(u8, slurp(proc_dir, path, &b) orelse "", 0);
        for (0..2) |_| {
            const base = std.fs.path.basename(std.mem.sliceTo(arg.next() orelse break, ' '));
            if (std.mem.startsWith(u8, base, comm)) {
                nm = base;
                break;
            }
        }
    }
    p.name_len = @intCast(@min(nm.len, p.name_buf.len));
    @memcpy(p.name_buf[0..p.name_len], nm[0..p.name_len]);
}

fn readIo(p: *Proc, dt: f32) void {
    var pb: [32]u8 = undefined;
    var b: [512]u8 = undefined;
    const path = std.fmt.bufPrintZ(&pb, "{d}/io", .{p.pid}) catch return;
    const s = slurp(proc_dir, path, &b) orelse {
        p.io_ok = false; // someone else's process
        return;
    };
    var rd: u64 = 0;
    var wr: u64 = 0;
    var it = std.mem.splitScalar(u8, s, '\n');
    while (it.next()) |l| {
        if (std.mem.startsWith(u8, l, "read_bytes: ")) rd = num(l[12..]);
        if (std.mem.startsWith(u8, l, "write_bytes: ")) wr = num(l[13..]);
    }
    p.rd = if (p.io_known and dt > 0) @as(f32, @floatFromInt(rd -| p.rd_total)) / dt else 0;
    p.wr = if (p.io_known and dt > 0) @as(f32, @floatFromInt(wr -| p.wr_total)) / dt else 0;
    p.rd_total = rd;
    p.wr_total = wr;
    p.io_known = true;
}

pub fn find(pid: i32) ?*Proc {
    const S = struct {
        fn cmp(k: i32, p: Proc) std.math.Order {
            return std.math.order(k, p.pid);
        }
    };
    const i = std.sort.binarySearch(Proc, procs.items, pid, S.cmp) orelse return null;
    return &procs.items[i];
}

// ---------------------------------------------------------------- network per process

const Sock = struct { ino: u32, pid: i32, bytes: u64, seen: bool };
var socks: std.ArrayList(Sock) = .empty;
var sock_wait: u8 = 0;
var last_net: i128 = 0;

/// TCP bytes per process, from the kernel's own socket counters. Works without
/// root for the user's own programs. UDP has no such counters.
pub fn sampleSockets() void {
    const now = std.time.nanoTimestamp();
    const dt: f32 = if (last_net == 0) 0 else @as(f32, @floatFromInt(now - last_net)) / 1e9;
    last_net = now;
    for (procs.items) |*p| p.net_new = 0;
    for (socks.items) |*s| s.seen = false;
    const fd = posix.socket(posix.AF.NETLINK, posix.SOCK.RAW | posix.SOCK.CLOEXEC, 4) catch return; // NETLINK_SOCK_DIAG
    defer posix.close(fd);
    var unknown = false;
    for ([_]u8{ posix.AF.INET, posix.AF.INET6 }) |fam| dump(fd, fam, &unknown) catch return;
    var i: usize = 0;
    while (i < socks.items.len) {
        if (socks.items[i].seen) i += 1 else _ = socks.swapRemove(i);
    }
    if (sock_wait > 0) sock_wait -= 1;
    if (unknown and sock_wait == 0) {
        findOwners();
        sock_wait = 4;
    }
    for (procs.items) |*p| p.net = if (dt > 0 and dt < 30) @as(f32, @floatFromInt(p.net_new)) / dt else 0;
}

fn dump(fd: posix.fd_t, family: u8, unknown: *bool) !void {
    var q: [72]u8 = @splat(0);
    std.mem.writeInt(u32, q[0..4], q.len, .little);
    std.mem.writeInt(u16, q[4..6], 20, .little); // SOCK_DIAG_BY_FAMILY
    std.mem.writeInt(u16, q[6..8], 0x301, .little); // request, dump
    q[16] = family;
    q[17] = posix.IPPROTO.TCP;
    q[18] = 1 << 1; // INET_DIAG_INFO
    // established, fin-wait 1 and 2, close-wait, last-ack, closing
    std.mem.writeInt(u32, q[20..24], 1 << 1 | 1 << 4 | 1 << 5 | 1 << 8 | 1 << 9 | 1 << 11, .little);
    _ = try posix.write(fd, &q);
    var b: [16384]u8 align(4) = undefined;
    while (true) {
        const n = try posix.read(fd, &b);
        var o: usize = 0;
        while (o + 16 <= n) {
            const len = std.mem.readInt(u32, b[o..][0..4], .little);
            const ty = std.mem.readInt(u16, b[o + 4 ..][0..2], .little);
            if (ty == 3 or ty == 2 or len < 16 or o + len > n) return;
            if (len >= 16 + 72) one(b[o + 16 .. o + len], unknown);
            o += std.mem.alignForward(usize, len, 4);
        }
        if (n == 0) return;
    }
}

fn one(m: []const u8, unknown: *bool) void {
    const uid = std.mem.readInt(u32, m[64..68], .little);
    const ino = std.mem.readInt(u32, m[68..72], .little);
    if (ino == 0 or (uid != me and me != 0)) return;
    var a: usize = 72;
    while (a + 4 <= m.len) {
        const len = std.mem.readInt(u16, m[a..][0..2], .little);
        if (len < 4 or a + len > m.len) return;
        if (std.mem.readInt(u16, m[a + 2 ..][0..2], .little) == 2 and len >= 4 + 136) {
            const t = m[a + 4 ..];
            const bytes = std.mem.readInt(u64, t[120..128], .little) + std.mem.readInt(u64, t[128..136], .little);
            for (socks.items) |*s| if (s.ino == ino) {
                const d = bytes -| s.bytes;
                s.seen = true;
                s.bytes = bytes;
                if (d == 0) return;
                if (s.pid == 0) unknown.* = true else if (find(s.pid)) |p| {
                    p.net_new += d;
                }
                return;
            };
            socks.append(gpa, .{ .ino = ino, .pid = 0, .bytes = bytes, .seen = true }) catch {};
            return;
        }
        a += std.mem.alignForward(usize, len, 4);
    }
}

/// Looks through open files for sockets that moved data but have no owner yet.
fn findOwners() void {
    for (procs.items) |*p| {
        if (p.kernel or (p.uid != me and me != 0)) continue;
        var pb: [32]u8 = undefined;
        const path = std.fmt.bufPrintZ(&pb, "{d}/fd", .{p.pid}) catch continue;
        const d = posix.openatZ(proc_dir, path, .{ .DIRECTORY = true, .CLOEXEC = true }, 0) catch continue;
        defer posix.close(d);
        var b: [4096]u8 align(8) = undefined;
        while (true) {
            const n = linux.getdents64(d, &b, b.len);
            if (err(n) != .SUCCESS or n == 0) break;
            var i: usize = 0;
            while (i < n) {
                const e: *align(1) linux.dirent64 = @ptrCast(&b[i]);
                i += e.reclen;
                var lb: [64]u8 = undefined;
                const l = posix.readlinkatZ(d, @ptrCast(&e.name), &lb) catch continue;
                if (!std.mem.startsWith(u8, l, "socket:[")) continue;
                const ino = std.fmt.parseInt(u32, l[8 .. l.len - 1], 10) catch continue;
                for (socks.items) |*s| if (s.ino == ino and s.pid == 0) {
                    s.pid = p.pid;
                };
            }
        }
    }
}

// ---------------------------------------------------------------- users

const User = struct { uid: u32, name: []const u8 };
var users: std.ArrayList(User) = .empty;
pub fn user(uid: u32) []const u8 {
    for (users.items) |u| if (u.uid == uid) return u.name;
    var nm: []const u8 = "";
    if (std.fs.cwd().readFileAlloc(gpa, "/etc/passwd", 1 << 20)) |d| {
        defer gpa.free(d);
        var it = std.mem.splitScalar(u8, d, '\n');
        while (it.next()) |l| {
            var f = std.mem.splitScalar(u8, l, ':');
            const n = f.next() orelse continue;
            _ = f.next() orelse continue;
            if (num(f.next() orelse continue) == uid and n.len > 0) {
                if (uid != 0 or std.mem.eql(u8, n, "root")) nm = gpa.dupe(u8, n) catch "";
                break;
            }
        }
    } else |_| {}
    if (nm.len == 0) nm = std.fmt.allocPrint(gpa, "{d}", .{uid}) catch "?";
    users.append(gpa, .{ .uid = uid, .name = nm }) catch {};
    return nm;
}

// ---------------------------------------------------------------- facts for the Resources page

pub const Info = struct { os: []const u8 = "Linux", kernel: []const u8 = "", host: []const u8 = "", cpu: []const u8 = "", desktop: []const u8 = "" };
pub var info: Info = .{};
var info_done = false;
pub fn loadInfo() void {
    if (info_done) return;
    info_done = true;
    var b: [8192]u8 = undefined;
    if (slurp(posix.AT.FDCWD, "/etc/os-release", &b)) |s| {
        var it = std.mem.splitScalar(u8, s, '\n');
        while (it.next()) |l| if (std.mem.startsWith(u8, l, "PRETTY_NAME=")) {
            info.os = gpa.dupe(u8, std.mem.trim(u8, l[12..], "\"'")) catch info.os;
        };
    }
    const u = posix.uname();
    info.kernel = std.fmt.allocPrint(gpa, "{s} {s}", .{ std.mem.sliceTo(&u.release, 0), std.mem.sliceTo(&u.machine, 0) }) catch "";
    info.host = gpa.dupe(u8, std.mem.sliceTo(&u.nodename, 0)) catch "";
    info.desktop = std.fmt.allocPrint(gpa, "{s} on {s}", .{ posix.getenv("XDG_CURRENT_DESKTOP") orelse "unknown", if (posix.getenv("WAYLAND_DISPLAY") != null) "Wayland" else "X11" }) catch "";
    if (slurp(posix.AT.FDCWD, "/proc/cpuinfo", &b)) |s| {
        var it = std.mem.splitScalar(u8, s, '\n');
        while (it.next()) |l| if (std.mem.startsWith(u8, l, "model name")) {
            const c = std.mem.indexOfScalar(u8, l, ':') orelse continue;
            info.cpu = gpa.dupe(u8, std.mem.trim(u8, l[c + 1 ..], " ")) catch "";
            break;
        };
    }
}

pub fn uptime() u64 {
    const t = posix.clock_gettime(.BOOTTIME) catch return 0;
    return @intCast(t.sec);
}
pub fn mhz() u64 {
    var b: [64]u8 = undefined;
    const s = slurpLine("/sys/devices/system/cpu/cpu0/cpufreq/scaling_cur_freq", &b) orelse return 0;
    return num(s) / 1000;
}

pub const Temp = struct { name: [48]u8 = undefined, len: u8 = 0, c: f32 = 0 };
pub var temps: std.ArrayList(Temp) = .empty;
pub fn readTemps() void {
    temps.clearRetainingCapacity();
    var b: [64]u8 = undefined;
    var nb: [64]u8 = undefined;
    var pb: [96]u8 = undefined;
    for (0..32) |h| {
        const chip = slurpLine(std.fmt.bufPrintZ(&pb, "/sys/class/hwmon/hwmon{d}/name", .{h}) catch continue, &nb) orelse continue;
        for (1..17) |t| {
            const v = slurpLine(std.fmt.bufPrintZ(&pb, "/sys/class/hwmon/hwmon{d}/temp{d}_input", .{ h, t }) catch continue, &b) orelse continue;
            const c = @as(f32, @floatFromInt(std.fmt.parseInt(i32, v, 10) catch continue)) / 1000;
            if (c < -50 or c > 200) continue;
            var x: Temp = .{ .c = c };
            const lbl = slurpLine(std.fmt.bufPrintZ(&pb, "/sys/class/hwmon/hwmon{d}/temp{d}_label", .{ h, t }) catch continue, &b) orelse "";
            const s = std.fmt.bufPrint(&x.name, "{s} {s}", .{ chip[0..@min(chip.len, 20)], lbl[0..@min(lbl.len, 26)] }) catch continue;
            x.len = @intCast(s.len);
            temps.append(gpa, x) catch return;
        }
    }
}

pub const Mount = struct { path: [64]u8 = undefined, len: u8 = 0, dev: [64]u8 = undefined, dlen: u8 = 0, total: u64 = 0, used: u64 = 0, avail: u64 = 0 };
pub var mounts: std.ArrayList(Mount) = .empty;
pub fn readMounts() void {
    mounts.clearRetainingCapacity();
    var b: [32768]u8 = undefined;
    const s = slurp(proc_dir, "self/mounts", &b) orelse return;
    var it = std.mem.splitScalar(u8, s, '\n');
    next: while (it.next()) |l| {
        var f = std.mem.tokenizeScalar(u8, l, ' ');
        const dev = f.next() orelse continue;
        const path = f.next() orelse continue;
        const kind = f.next() orelse continue;
        // Local drives only: asking a network share that is gone would hang.
        if (!std.mem.startsWith(u8, dev, "/dev/") or std.mem.startsWith(u8, dev, "/dev/loop") or std.mem.eql(u8, kind, "fuse.portal")) continue;
        // Read-only package images are always "full".
        if (std.mem.eql(u8, kind, "squashfs") or std.mem.eql(u8, kind, "erofs") or std.mem.eql(u8, kind, "iso9660")) continue;
        if (path.len >= 64 or dev.len >= 64) continue;
        for (mounts.items) |m| if (std.mem.eql(u8, m.dev[0..m.dlen], dev)) continue :next;
        var m: Mount = .{ .dlen = @intCast(dev.len) };
        @memcpy(m.dev[0..dev.len], dev);
        // Spaces are written as \040.
        var i: usize = 0;
        while (i < path.len) : (m.len += 1) {
            if (path[i] == '\\' and i + 4 <= path.len) {
                m.path[m.len] = std.fmt.parseInt(u8, path[i + 1 ..][0..3], 8) catch '?';
                i += 4;
            } else {
                m.path[m.len] = path[i];
                i += 1;
            }
        }
        m.path[m.len] = 0;
        var v: [128]u8 align(8) = undefined;
        if (statvfs(@ptrCast(&m.path), &v) != 0) continue;
        const w = std.mem.bytesAsSlice(u64, v[0..40]);
        // f_bsize f_frsize f_blocks f_bfree f_bavail
        m.total = w[2] * w[1];
        m.used = (w[2] -| w[3]) * w[1];
        m.avail = w[4] * w[1];
        if (m.total > 0) mounts.append(gpa, m) catch return;
    }
}

test "reads its own process" {
    init();
    sampleSystem();
    sampleProcs();
    const p = find(@intCast(linux.getpid())) orelse return error.Missing;
    try std.testing.expect(p.mem > 0 and p.threads >= 1 and p.uid == me);
    try std.testing.expect(mem.total > 0 and cores.items.len > 0);
}
