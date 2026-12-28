//! Kernel modules without kmod: `modprobe NAME|ALIAS`, `rmmod NAME`, `lsmod`, and
//! `coldplug`, which loads the driver for every device the kernel has found so far
//! (matches each /sys/bus/*/devices/*/modalias against modules.alias, like udev does).
//! Used early in boot to reach the boot stick on any PC; udevd takes over later.
const std = @import("std");
const sys = @import("sys.zig");
const tools = @import("tools.zig");
const linux = sys.linux;

const MODULE_INIT_COMPRESSED_FILE: usize = 4;
const gpa = std.heap.page_allocator;

var kver_buf: [128]u8 = undefined;
fn kernelRelease() []const u8 {
    var u: linux.utsname = undefined;
    _ = linux.uname(&u);
    const r = std.mem.sliceTo(&u.release, 0);
    @memcpy(kver_buf[0..r.len], r);
    return kver_buf[0..r.len];
}

fn readAlloc(path: []const u8) ?[]u8 {
    var pb: [256]u8 = undefined;
    const fd = sys.open(sys.z(&pb, path), .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0) orelse return null;
    defer _ = linux.close(fd);
    var st: linux.Stat = undefined;
    if (!sys.ok(linux.fstat(fd, &st))) return null;
    const size: usize = @intCast(st.size);
    const buf = gpa.alloc(u8, size + 1) catch return null;
    var n: usize = 0;
    while (n < size) {
        const rc = linux.read(fd, buf[n..].ptr, size - n);
        if (!sys.ok(rc) or rc == 0) break;
        n += rc;
    }
    return buf[0..n];
}

/// Shell-style glob, as used in modules.alias: * ? [abc] [a-z] [!x]
fn glob(p: []const u8, s: []const u8) bool {
    var pi: usize = 0;
    var si: usize = 0;
    var star_p: ?usize = null;
    var star_s: usize = 0;
    while (si < s.len) {
        if (pi < p.len) {
            const c = p[pi];
            if (c == '*') {
                star_p = pi;
                star_s = si;
                pi += 1;
                continue;
            }
            if (c == '?') {
                pi += 1;
                si += 1;
                continue;
            }
            if (c == '[') {
                if (classMatch(p, pi, s[si])) |next| {
                    pi = next;
                    si += 1;
                    continue;
                }
            } else if (c == s[si]) {
                pi += 1;
                si += 1;
                continue;
            }
        }
        if (star_p) |sp| {
            pi = sp + 1;
            star_s += 1;
            si = star_s;
            continue;
        }
        return false;
    }
    while (pi < p.len and p[pi] == '*') pi += 1;
    return pi == p.len;
}

/// Returns the index after the class if `ch` matches it, else null.
fn classMatch(p: []const u8, start: usize, ch: u8) ?usize {
    var i = start + 1;
    var neg = false;
    if (i < p.len and (p[i] == '!' or p[i] == '^')) {
        neg = true;
        i += 1;
    }
    var hit = false;
    var first = true;
    while (i < p.len and (first or p[i] != ']')) : (first = false) {
        if (i + 2 < p.len and p[i + 1] == '-' and p[i + 2] != ']') {
            if (ch >= p[i] and ch <= p[i + 2]) hit = true;
            i += 3;
        } else {
            if (ch == p[i]) hit = true;
            i += 1;
        }
    }
    if (i >= p.len) return null;
    return if (hit != neg) i + 1 else null;
}

fn normName(buf: []u8, n: []const u8) []const u8 {
    const len = @min(n.len, buf.len);
    for (n[0..len], 0..) |c, i| buf[i] = if (c == '-') '_' else c;
    return buf[0..len];
}

/// Name of a module from its path in modules.dep: kernel/a/b/snd-hda-intel.ko.zst -> snd_hda_intel
fn nameFromPath(buf: []u8, path: []const u8) []const u8 {
    const base = std.fs.path.basename(path);
    const end = std.mem.indexOf(u8, base, ".ko") orelse base.len;
    return normName(buf, base[0..end]);
}

const Db = struct {
    dir: []const u8,
    dep: []u8,
    alias: []u8,

    fn load() ?Db {
        var db: Db = undefined;
        var b: [256]u8 = undefined;
        db.dir = std.fmt.bufPrint(&b, "/usr/lib/modules/{s}", .{kernelRelease()}) catch return null;
        db.dir = gpa.dupe(u8, db.dir) catch return null;
        var pb: [300]u8 = undefined;
        db.dep = readAlloc(std.fmt.bufPrint(&pb, "{s}/modules.dep", .{db.dir}) catch return null) orelse return null;
        db.alias = readAlloc(std.fmt.bufPrint(&pb, "{s}/modules.alias", .{db.dir}) catch return null) orelse "";
        return db;
    }

    /// The modules.dep line of module `name`, or null.
    fn depLine(self: Db, name: []const u8) ?[]const u8 {
        var it = std.mem.splitScalar(u8, self.dep, '\n');
        var nb: [128]u8 = undefined;
        while (it.next()) |line| {
            const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
            if (std.mem.eql(u8, nameFromPath(&nb, line[0..colon]), name)) return line;
        }
        return null;
    }
};

fn isLoaded(name: []const u8) bool {
    var b: [160]u8 = undefined;
    const p = std.fmt.bufPrintZ(&b, "/sys/module/{s}", .{name}) catch return false;
    var st: linux.Stat = undefined;
    return sys.ok(linux.stat(p, &st));
}

fn loadFile(db: Db, rel: []const u8) bool {
    var b: [512]u8 = undefined;
    const p = std.fmt.bufPrintZ(&b, "{s}/{s}", .{ db.dir, rel }) catch return false;
    const fd = sys.open(p, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0) orelse return false;
    defer _ = linux.close(fd);
    const flags: usize = if (std.mem.endsWith(u8, rel, ".zst") or std.mem.endsWith(u8, rel, ".xz")) MODULE_INIT_COMPRESSED_FILE else 0;
    const rc = linux.syscall3(.finit_module, @intCast(fd), @intFromPtr(""), flags);
    return sys.ok(rc) or sys.errno(rc) == .EXIST;
}

/// Load module `name` (normalised) and everything it depends on. Returns true if it is loaded now.
fn loadModule(db: Db, name: []const u8, depth: u8) bool {
    if (isLoaded(name)) return true;
    if (depth > 16) return false;
    const line = db.depLine(name) orelse return false;
    const colon = std.mem.indexOfScalar(u8, line, ':').?;
    // deps are listed with the deepest last: load them in reverse order
    var deps: [64][]const u8 = undefined;
    var nd: usize = 0;
    var it = std.mem.tokenizeScalar(u8, line[colon + 1 ..], ' ');
    while (it.next()) |d| {
        if (nd < deps.len) {
            deps[nd] = d;
            nd += 1;
        }
    }
    var i = nd;
    while (i > 0) {
        i -= 1;
        var nb: [128]u8 = undefined;
        const dn = nameFromPath(&nb, deps[i]);
        if (!isLoaded(dn)) _ = loadFile(db, deps[i]);
    }
    return loadFile(db, line[0..colon]);
}

/// Virtualization drivers: every PC's processor asks for them, but only virtual machine apps use
/// them, so they wait until one opens /dev/kvm (see modprobe). /etc/modprobe.d says so to udev.
fn isKvm(name: []const u8) bool {
    return std.mem.eql(u8, name, "kvm_intel") or std.mem.eql(u8, name, "kvm_amd");
}

/// Load every module whose alias pattern matches `modalias`. Returns how many loaded.
fn loadAlias(db: Db, modalias: []const u8) usize {
    var count: usize = 0;
    var it = std.mem.splitScalar(u8, db.alias, '\n');
    while (it.next()) |line| {
        if (!std.mem.startsWith(u8, line, "alias ")) continue;
        const rest = line[6..];
        const sp = std.mem.lastIndexOfScalar(u8, rest, ' ') orelse continue;
        if (!glob(rest[0..sp], modalias)) continue;
        var nb: [128]u8 = undefined;
        const name = normName(&nb, rest[sp + 1 ..]);
        if (isLoaded(name) or isKvm(name)) continue;
        if (loadModule(db, name, 0)) count += 1;
    }
    return count;
}

/// One pass over all devices on all buses. Returns how many modules were loaded.
pub fn coldplugOnce() usize {
    const db = Db.load() orelse return 0;
    defer {
        gpa.free(db.dep);
        if (db.alias.len > 0) gpa.free(db.alias);
    }
    var loaded: usize = 0;
    var buses = tools.DirIter.open("/sys/bus") orelse return 0;
    defer buses.close();
    while (buses.next()) |bus| {
        if (bus.name[0] == '.') continue;
        var pb: [256]u8 = undefined;
        const dpath = std.fmt.bufPrintZ(&pb, "/sys/bus/{s}/devices", .{bus.name}) catch continue;
        var devs = tools.DirIter.open(dpath) orelse continue;
        defer devs.close();
        while (devs.next()) |dev| {
            if (dev.name[0] == '.') continue;
            var mb: [400]u8 = undefined;
            const mp = std.fmt.bufPrintZ(&mb, "{s}/{s}/modalias", .{ dpath, dev.name }) catch continue;
            var ab: [512]u8 = undefined;
            var al: []const u8 = "";
            if (sys.readFile(mp, &ab)) |t| {
                al = std.mem.trim(u8, t, " \n");
            } else {
                // Some buses (mmc: eMMC / SD cards -> "mmc:block") have no modalias file;
                // the alias is only in uevent as MODALIAS=...
                const up = std.fmt.bufPrintZ(&mb, "{s}/{s}/uevent", .{ dpath, dev.name }) catch continue;
                const u = sys.readFile(up, &ab) orelse continue;
                var lines = std.mem.splitScalar(u8, u, '\n');
                while (lines.next()) |l| if (std.mem.startsWith(u8, l, "MODALIAS=")) {
                    al = std.mem.trim(u8, l[9..], " ");
                };
            }
            if (al.len == 0) continue;
            loaded += loadAlias(db, al);
        }
    }
    return loaded;
}

/// Keep loading until nothing new turns up (a USB controller driver reveals USB disks, etc.).
pub fn coldplug(_: []const [*:0]const u8) u8 {
    var rounds: usize = 0;
    while (rounds < 6) : (rounds += 1) {
        if (coldplugOnce() == 0) break;
        sys.sleepMs(300);
    }
    return 0;
}

pub fn modprobe(args: []const [*:0]const u8) u8 {
    const db = Db.load() orelse {
        sys.err("modprobe: no modules.dep for this kernel\n");
        return 1;
    };
    var status: u8 = 0;
    for (args[1..]) |a| {
        const arg = std.mem.span(a);
        if (arg.len > 0 and arg[0] == '-') continue;
        // the kernel asks for this when a program opens /dev/kvm; only the one that fits loads
        if (std.mem.eql(u8, arg, "char-major-10-232")) {
            if (!loadModule(db, "kvm_intel", 0) and !loadModule(db, "kvm_amd", 0)) status = 1;
            continue;
        }
        var nb: [128]u8 = undefined;
        const name = normName(&nb, arg);
        if (loadModule(db, name, 0)) continue;
        if (loadAlias(db, arg) > 0) continue;
        sys.eprint("modprobe: cannot load {s}\n", .{arg});
        status = 1;
    }
    return status;
}

pub fn rmmod(args: []const [*:0]const u8) u8 {
    var status: u8 = 0;
    for (args[1..]) |a| {
        var nb: [128]u8 = undefined;
        var zb: [130]u8 = undefined;
        const name = sys.z(&zb, normName(&nb, std.mem.span(a)));
        const rc = linux.syscall2(.delete_module, @intFromPtr(name), @as(usize, 0o4000));
        if (!sys.ok(rc)) {
            sys.eprint("rmmod: {s}: {s}\n", .{ std.mem.span(a), @tagName(sys.errno(rc)) });
            status = 1;
        }
    }
    return status;
}

pub fn lsmod(_: []const [*:0]const u8) u8 {
    var buf: [65536]u8 = undefined;
    const t = sys.readFile("/proc/modules", &buf) orelse return 1;
    var it = std.mem.splitScalar(u8, t, '\n');
    while (it.next()) |line| {
        var f = std.mem.tokenizeScalar(u8, line, ' ');
        const n = f.next() orelse continue;
        const sz = f.next() orelse "";
        _ = f.next();
        const users = f.next() orelse "";
        sys.print("{s: <24} {s: >8}  {s}\n", .{ n, sz, std.mem.trimRight(u8, users, ",") });
    }
    return 0;
}

test "glob" {
    try std.testing.expect(glob("pci:v00008086d*sv*sd*bc03sc*i*", "pci:v00008086d00003185sv0000103Csd00008590bc03sc00i00"));
    try std.testing.expect(!glob("pci:v00001002d*", "pci:v00008086d00003185"));
    try std.testing.expect(glob("usb:v*p*d*dc*dsc*dp*ic08isc06ip50in*", "usb:v0781p5567d0100dc00dsc00dp00ic08isc06ip50in00"));
    try std.testing.expect(glob("acpi*:PNP0C0[9A]:*", "acpi:PNP0C0A:"));
    try std.testing.expect(!glob("acpi*:PNP0C0[!A]:*", "acpi:PNP0C0A:"));
}

/// Load modules by name, quietly (missing ones are skipped). For the boot fallback.
pub fn loadNames(names: []const []const u8) void {
    const db = Db.load() orelse return;
    defer {
        gpa.free(db.dep);
        if (db.alias.len > 0) gpa.free(db.alias);
    }
    for (names) |n| {
        var nb: [128]u8 = undefined;
        _ = loadModule(db, normName(&nb, n), 0);
    }
}
