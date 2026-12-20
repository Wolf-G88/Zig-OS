//! zmount: find, mount and safely remove USB sticks, SD cards and external drives.
//!
//!   zmount list               one line per partition on removable drives:
//!                             dev, disk, bytes, fstype, label, mountpoint, kind, model (tab separated)
//!   zmount mount DEV          mount DEV (sdb1, /dev/mmcblk1p1) under /media/<label>, print the mount point
//!   zmount unmount DEV        unmount DEV
//!   zmount eject DEV|DISK     unmount every partition of the disk, flush, and power off USB drives
//!   zmount probe FILE         print fstype and label of a device or image file (testing)
//!   zmount gparted            (as root) start GParted on every disk except the live boot stick
//!
//! The stick Zig OS is running from (mounted at /run/zigos-stick or /run/zigos-media, or
//! backing a loop device) is never listed, mounted, unmounted or ejected.
//!
//! Only removable drives are touched: USB disks, SD cards, and disks the kernel marks
//! removable. The internal eMMC (mmcblk0, type MMC) is never listed or mounted, so the
//! file manager can't break the system disk. Safe to install setuid root later: it reads
//! no environment and only mounts with nosuid,nodev under /media.
const std = @import("std");
const linux = std.os.linux;

var out_buf: [16384]u8 = undefined;
var out_w: std.fs.File.Writer = undefined;
fn out() *std.Io.Writer {
    return &out_w.interface;
}
fn fail(comptime fmt: []const u8, args: anytype) u8 {
    var buf: [512]u8 = undefined;
    const s = std.fmt.bufPrint(&buf, "zmount: " ++ fmt ++ "\n", args) catch "zmount: error\n";
    std.fs.File.stderr().writeAll(s) catch {};
    return 1;
}

pub fn main() u8 {
    out_w = std.fs.File.stdout().writer(&out_buf);
    defer out().flush() catch {};
    var args = std.process.argsWithAllocator(std.heap.page_allocator) catch return 2;
    _ = args.next();
    const cmd = args.next() orelse return usage();
    const arg = args.next();
    if (std.mem.eql(u8, cmd, "list")) return cmdList();
    if (std.mem.eql(u8, cmd, "gparted")) return cmdGparted();
    if (std.mem.eql(u8, cmd, "boot")) {
        var bd: BootDisks = .{};
        bd.find();
        for (bd.names[0..bd.n]) |*b| out().print("{s}\n", .{std.mem.sliceTo(b, 0)}) catch {};
        return 0;
    }
    const a = arg orelse return usage();
    if (std.mem.eql(u8, cmd, "mount")) return cmdMount(a);
    if (std.mem.eql(u8, cmd, "unmount") or std.mem.eql(u8, cmd, "umount")) return cmdUnmount(a);
    if (std.mem.eql(u8, cmd, "eject")) return cmdEject(a);
    if (std.mem.eql(u8, cmd, "probe")) return cmdProbe(a);
    return usage();
}

fn usage() u8 {
    std.fs.File.stderr().writeAll("usage: zmount list | mount DEV | unmount DEV | eject DEV | probe FILE\n") catch {};
    return 2;
}

// ---------------------------------------------------------------- small helpers

fn readSmall(path: []const u8, buf: []u8) ?[]const u8 {
    const f = std.fs.openFileAbsolute(path, .{}) catch return null;
    defer f.close();
    const n = f.readAll(buf) catch return null;
    return std.mem.trim(u8, buf[0..n], " \t\r\n");
}

fn readU64(path: []const u8) u64 {
    var buf: [64]u8 = undefined;
    const s = readSmall(path, &buf) orelse return 0;
    return std.fmt.parseInt(u64, s, 10) catch 0;
}

fn devName(arg: []const u8) []const u8 {
    return if (std.mem.startsWith(u8, arg, "/dev/")) arg[5..] else arg;
}

const Kind = enum { usb, sd, disk, cd };

const Part = struct {
    name: [32]u8 = undefined,
    name_len: usize = 0,
    disk: [32]u8 = undefined,
    disk_len: usize = 0,
    bytes: u64 = 0,
    kind: Kind = .disk,
    model: [64]u8 = undefined,
    model_len: usize = 0,

    fn nameS(p: *const Part) []const u8 {
        return p.name[0..p.name_len];
    }
    fn diskS(p: *const Part) []const u8 {
        return p.disk[0..p.disk_len];
    }
    fn modelS(p: *const Part) []const u8 {
        return p.model[0..p.model_len];
    }
};

fn setStr(dst: []u8, len: *usize, s: []const u8) void {
    const n = @min(s.len, dst.len);
    @memcpy(dst[0..n], s[0..n]);
    len.* = n;
}

/// Is /sys/block/<disk> a drive we may mount? Returns its kind, or null for internal disks.
fn externalKind(disk: []const u8) ?Kind {
    if (std.mem.startsWith(u8, disk, "loop") or std.mem.startsWith(u8, disk, "ram") or
        std.mem.startsWith(u8, disk, "zram") or std.mem.startsWith(u8, disk, "dm-") or
        std.mem.startsWith(u8, disk, "md")) return null;
    // DVD / CD drives: always listed (empty or not), opened read-only
    if (std.mem.startsWith(u8, disk, "sr")) return .cd;
    var pb: [256]u8 = undefined;
    var buf: [64]u8 = undefined;
    if (std.mem.startsWith(u8, disk, "mmcblk")) {
        // mmcblk0 on the Stream is the eMMC (type MMC); the SD slot shows type SD.
        if (std.mem.indexOf(u8, disk, "boot") != null or std.mem.indexOf(u8, disk, "rpmb") != null) return null;
        const t = readSmall(std.fmt.bufPrint(&pb, "/sys/block/{s}/device/type", .{disk}) catch return null, &buf) orelse return null;
        return if (std.mem.eql(u8, t, "SD")) .sd else null;
    }
    // Resolve /sys/block/X to its device path; USB disks live under .../usbN/...
    var lb: [std.fs.max_path_bytes]u8 = undefined;
    const link = std.fs.readLinkAbsolute(std.fmt.bufPrint(&pb, "/sys/block/{s}", .{disk}) catch return null, &lb) catch "";
    if (std.mem.indexOf(u8, link, "/usb") != null) {
        // USB SD card readers report themselves as removable USB too; call them USB.
        return .usb;
    }
    if (readU64(std.fmt.bufPrint(&pb, "/sys/block/{s}/removable", .{disk}) catch return null) == 1) return .disk;
    return null;
}

fn diskModel(disk: []const u8, kind: Kind, buf: []u8) []const u8 {
    var pb: [256]u8 = undefined;
    if (kind == .sd) return "SD card";
    var vb: [64]u8 = undefined;
    var mb: [64]u8 = undefined;
    const vendor = readSmall(std.fmt.bufPrint(&pb, "/sys/block/{s}/device/vendor", .{disk}) catch return "", &vb) orelse "";
    const model = readSmall(std.fmt.bufPrint(&pb, "/sys/block/{s}/device/model", .{disk}) catch return "", &mb) orelse "";
    return std.fmt.bufPrint(buf, "{s}{s}{s}", .{ vendor, if (vendor.len > 0 and model.len > 0) " " else "", model }) catch "";
}

// ---------------------------------------------------------------- the live boot stick

const BootDisks = struct {
    names: [8][32:0]u8 = undefined,
    n: usize = 0,

    fn add(self: *BootDisks, dev: []const u8) void {
        var db: [32]u8 = undefined;
        const d = diskOf(dev, &db) orelse return;
        if (self.has(d) or self.n == self.names.len) return;
        @memset(&self.names[self.n], 0);
        @memcpy(self.names[self.n][0..d.len], d);
        self.n += 1;
    }
    fn has(self: *const BootDisks, disk: []const u8) bool {
        for (self.names[0..self.n]) |*b| if (std.mem.eql(u8, std.mem.sliceTo(b, 0), disk)) return true;
        return false;
    }

    /// Disks holding /run/zigos-stick or /run/zigos-media, or backing a loop device.
    fn find(self: *BootDisks) void {
        if (readSmall("/proc/self/mounts", &mounts_buf)) |data| {
            var lines = std.mem.splitScalar(u8, data, '\n');
            while (lines.next()) |line| {
                var f = std.mem.splitScalar(u8, line, ' ');
                const dev = f.next() orelse continue;
                const mp = f.next() orelse continue;
                if (!std.mem.startsWith(u8, dev, "/dev/")) continue;
                if (std.mem.startsWith(u8, mp, "/run/zigos-stick") or std.mem.startsWith(u8, mp, "/run/zigos-media"))
                    self.add(dev[5..]);
            }
        }
        var dir = std.fs.openDirAbsolute("/sys/block", .{ .iterate = true }) catch return;
        defer dir.close();
        var it = dir.iterate();
        while (it.next() catch null) |e| {
            if (!std.mem.startsWith(u8, e.name, "loop")) continue;
            var pb: [128]u8 = undefined;
            var bb: [512]u8 = undefined;
            const bf = readSmall(std.fmt.bufPrint(&pb, "/sys/block/{s}/loop/backing_file", .{e.name}) catch continue, &bb) orelse continue;
            if (std.mem.startsWith(u8, bf, "/dev/")) self.add(bf[5..]);
        }
    }
};

/// sdb1 -> sdb, mmcblk1p2 -> mmcblk1, sdb -> sdb.
fn diskOf(dev: []const u8, buf: []u8) ?[]const u8 {
    var pb: [128]u8 = undefined;
    var lb: [std.fs.max_path_bytes]u8 = undefined;
    const link = std.fs.readLinkAbsolute(std.fmt.bufPrint(&pb, "/sys/class/block/{s}", .{dev}) catch return null, &lb) catch return null;
    const ppath = std.fmt.bufPrint(&pb, "/sys/class/block/{s}/partition", .{dev}) catch return null;
    const name = if (std.fs.accessAbsolute(ppath, .{})) |_| baseName(dirName(link)) else |_| baseName(link);
    if (name.len > buf.len) return null;
    @memcpy(buf[0..name.len], name);
    return buf[0..name.len];
}

fn baseName(p: []const u8) []const u8 {
    return if (std.mem.lastIndexOfScalar(u8, p, '/')) |i| p[i + 1 ..] else p;
}
fn dirName(p: []const u8) []const u8 {
    return if (std.mem.lastIndexOfScalar(u8, p, '/')) |i| p[0..i] else "";
}

/// GParted on every real disk (internal eMMC included) except the boot stick.
fn cmdGparted() u8 {
    var bd: BootDisks = .{};
    bd.find();
    var argv_buf: [34]?[*:0]const u8 = .{null} ** 34;
    var names: [32][48:0]u8 = undefined;
    argv_buf[0] = "/usr/libexec/gpartedbin";
    var n: usize = 1;
    var dir = std.fs.openDirAbsolute("/sys/block", .{ .iterate = true }) catch return 1;
    defer dir.close();
    var it = dir.iterate();
    while (it.next() catch null) |e| {
        const d = e.name;
        if (std.mem.startsWith(u8, d, "loop") or std.mem.startsWith(u8, d, "ram") or std.mem.startsWith(u8, d, "zram") or
            std.mem.startsWith(u8, d, "sr") or std.mem.startsWith(u8, d, "dm-") or std.mem.startsWith(u8, d, "md")) continue;
        if (std.mem.indexOf(u8, d, "boot") != null or std.mem.indexOf(u8, d, "rpmb") != null) continue;
        if (bd.has(d)) continue;
        var pb: [128]u8 = undefined;
        if (readU64(std.fmt.bufPrint(&pb, "/sys/block/{s}/size", .{d}) catch continue) == 0) continue;
        if (n == 33) break;
        _ = std.fmt.bufPrintZ(&names[n - 1], "/dev/{s}", .{d}) catch continue;
        argv_buf[n] = &names[n - 1];
        n += 1;
    }
    if (n == 1) return fail("no disks to show (only the boot stick is plugged in)", .{});
    const argv: [*:null]const ?[*:0]const u8 = @ptrCast(&argv_buf);
    const envp: [*:null]const ?[*:0]const u8 = @ptrCast(std.os.environ.ptr);
    const rc = linux.execve(argv_buf[0].?, argv, envp);
    return fail("can't start GParted: {s}", .{@tagName(linux.E.init(rc))});
}

/// Every mountable partition (or partitionless disk) on an external drive.
fn listParts(parts: []Part) usize {
    var n: usize = 0;
    var boot: BootDisks = .{};
    boot.find();
    var dir = std.fs.openDirAbsolute("/sys/block", .{ .iterate = true }) catch return 0;
    defer dir.close();
    var it = dir.iterate();
    while (it.next() catch null) |e| {
        const kind = externalKind(e.name) orelse continue;
        if (boot.has(e.name)) continue; // the stick Zig OS runs from
        var pb: [256]u8 = undefined;
        // the kernel only re-reads a DVD drive's disc size when someone opens the drive
        if (kind == .cd) pokeDisc(e.name);
        const disk_bytes = readU64(std.fmt.bufPrint(&pb, "/sys/block/{s}/size", .{e.name}) catch continue) * 512;
        if (disk_bytes == 0 and kind != .cd) continue; // empty card reader slot (an empty DVD drive stays)
        var mbuf: [64]u8 = undefined;
        const model = diskModel(e.name, kind, &mbuf);
        var sub = std.fs.openDirAbsolute(std.fmt.bufPrint(&pb, "/sys/block/{s}", .{e.name}) catch continue, .{ .iterate = true }) catch continue;
        defer sub.close();
        var found = false;
        var sit = sub.iterate();
        while (sit.next() catch null) |pe| {
            if (!std.mem.startsWith(u8, pe.name, e.name)) continue;
            var pb2: [256]u8 = undefined;
            const sz = readU64(std.fmt.bufPrint(&pb2, "/sys/block/{s}/{s}/size", .{ e.name, pe.name }) catch continue) * 512;
            // Skip tiny partitions (extended-partition stubs, 1 KB) .
            if (sz < 1024 * 1024) continue;
            if (n == parts.len) return n;
            var p = &parts[n];
            p.* = .{};
            setStr(&p.name, &p.name_len, pe.name);
            setStr(&p.disk, &p.disk_len, e.name);
            setStr(&p.model, &p.model_len, model);
            p.bytes = sz;
            p.kind = kind;
            n += 1;
            found = true;
        }
        if (!found and n < parts.len) {
            var p = &parts[n];
            p.* = .{};
            setStr(&p.name, &p.name_len, e.name);
            setStr(&p.disk, &p.disk_len, e.name);
            setStr(&p.model, &p.model_len, model);
            p.bytes = disk_bytes;
            p.kind = kind;
            n += 1;
        }
    }
    // Stable order: by name.
    std.mem.sort(Part, parts[0..n], {}, struct {
        fn lt(_: void, a: Part, b: Part) bool {
            return std.mem.order(u8, a.nameS(), b.nameS()) == .lt;
        }
    }.lt);
    return n;
}

fn findPart(name: []const u8, store: []Part) ?*Part {
    const n = listParts(store);
    for (store[0..n]) |*p| if (std.mem.eql(u8, p.nameS(), name)) return p;
    return null;
}

// ---------------------------------------------------------------- /proc/self/mounts

var mounts_buf: [65536]u8 = undefined;

/// Mount point of /dev/<name>, decoded (\040 -> space), copied into `buf`.
fn mountPoint(name: []const u8, buf: []u8) ?[]const u8 {
    const data = readSmall("/proc/self/mounts", &mounts_buf) orelse return null;
    var lines = std.mem.splitScalar(u8, data, '\n');
    while (lines.next()) |line| {
        var f = std.mem.splitScalar(u8, line, ' ');
        const dev = f.next() orelse continue;
        const mp = f.next() orelse continue;
        if (!std.mem.startsWith(u8, dev, "/dev/") or !std.mem.eql(u8, dev[5..], name)) continue;
        var i: usize = 0;
        var o: usize = 0;
        while (i < mp.len and o < buf.len) {
            if (mp[i] == '\\' and i + 3 < mp.len) {
                buf[o] = std.fmt.parseInt(u8, mp[i + 1 .. i + 4], 8) catch mp[i];
                i += 4;
            } else {
                buf[o] = mp[i];
                i += 1;
            }
            o += 1;
        }
        return buf[0..o];
    }
    return null;
}

// ---------------------------------------------------------------- filesystem probe

const Fs = struct {
    kind: []const u8 = "", // kernel fs type: vfat exfat ntfs3 ext4 iso9660, or "" if unknown
    label_buf: [64]u8 = undefined,
    label_len: usize = 0,
    fn label(f: *const Fs) []const u8 {
        return f.label_buf[0..f.label_len];
    }
};

fn le16(b: []const u8) u16 {
    return std.mem.readInt(u16, b[0..2], .little);
}
fn le32(b: []const u8) u32 {
    return std.mem.readInt(u32, b[0..4], .little);
}

fn setLabel(fs: *Fs, raw: []const u8) void {
    const t = std.mem.trim(u8, raw, " \x00");
    if (std.mem.eql(u8, t, "NO NAME")) return;
    setStr(&fs.label_buf, &fs.label_len, t);
}

/// Append a UTF-16LE string as UTF-8.
fn setLabelUtf16(fs: *Fs, raw: []const u8) void {
    var o: usize = 0;
    var i: usize = 0;
    while (i + 1 < raw.len) : (i += 2) {
        const c: u21 = le16(raw[i..]);
        if (c == 0) break;
        var tmp: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(c, &tmp) catch continue;
        if (o + n > fs.label_buf.len) break;
        @memcpy(fs.label_buf[o .. o + n], tmp[0..n]);
        o += n;
    }
    fs.label_len = o;
}

fn probe(path: []const u8) ?Fs {
    const f = std.fs.openFileAbsolute(path, .{}) catch return null;
    defer f.close();
    var b: [34816]u8 = undefined;
    const n = f.preadAll(&b, 0) catch return null;
    var fs = Fs{};
    if (n < 4096) return null;
    if (std.mem.eql(u8, b[3..11], "EXFAT   ")) {
        fs.kind = "exfat";
        exfatLabel(f, &b, &fs);
        return fs;
    }
    if (std.mem.eql(u8, b[3..11], "NTFS    ")) {
        fs.kind = "ntfs3";
        return fs;
    }
    if (n >= 1024 + 136 and le16(b[1024 + 56 ..]) == 0xEF53) {
        // ext2/3/4: the kernel's ext4 driver mounts all of them.
        fs.kind = "ext4";
        setLabel(&fs, b[1024 + 120 .. 1024 + 136]);
        return fs;
    }
    if (b[510] == 0x55 and b[511] == 0xAA) {
        if (std.mem.eql(u8, b[82..87], "FAT32")) {
            fs.kind = "vfat";
            setLabel(&fs, b[71..82]);
            return fs;
        }
        if (std.mem.eql(u8, b[54..59], "FAT12") or std.mem.eql(u8, b[54..59], "FAT16") or std.mem.eql(u8, b[54..57], "FAT")) {
            fs.kind = "vfat";
            setLabel(&fs, b[43..54]);
            return fs;
        }
    }
    if (n >= 32808 + 32 and std.mem.eql(u8, b[32769..32774], "CD001")) {
        fs.kind = "iso9660";
        setLabel(&fs, b[32808 .. 32808 + 32]);
        return fs;
    }
    return fs; // unknown (or a disk with a partition table only)
}

/// The exFAT volume label lives in a root directory entry (type 0x83).
fn exfatLabel(f: std.fs.File, boot: []const u8, fs: *Fs) void {
    const heap_off: u64 = le32(boot[88..]);
    const root_clus: u64 = le32(boot[96..]);
    const bps_shift: u6 = @intCast(@min(boot[108], 12));
    const spc_shift: u6 = @intCast(@min(boot[109], 25));
    if (root_clus < 2) return;
    const off = (heap_off << bps_shift) + ((root_clus - 2) << (bps_shift + spc_shift));
    var d: [4096]u8 = undefined;
    const n = f.preadAll(&d, off) catch return;
    var i: usize = 0;
    while (i + 32 <= n) : (i += 32) {
        const t = d[i];
        if (t == 0) return;
        if (t == 0x83) {
            const cnt: usize = @min(d[i + 1], 11);
            setLabelUtf16(fs, d[i + 2 .. i + 2 + cnt * 2]);
            return;
        }
    }
}

fn cmdProbe(path: []const u8) u8 {
    const fs = probe(path) orelse return fail("can't read {s}", .{path});
    out().print("{s}\t{s}\n", .{ fs.kind, fs.label() }) catch {};
    return 0;
}

// ---------------------------------------------------------------- commands

fn cmdList() u8 {
    var parts: [64]Part = undefined;
    const n = listParts(&parts);
    for (parts[0..n]) |*p| {
        var pb: [64]u8 = undefined;
        const fs = probe(std.fmt.bufPrint(&pb, "/dev/{s}", .{p.nameS()}) catch continue) orelse Fs{};
        var mb: [512]u8 = undefined;
        const mp = mountPoint(p.nameS(), &mb) orelse "";
        out().print("{s}\t{s}\t{d}\t{s}\t{s}\t{s}\t{s}\t{s}\n", .{
            p.nameS(), p.diskS(), p.bytes, fs.kind, fs.label(), mp, @tagName(p.kind), p.modelS(),
        }) catch {};
    }
    return 0;
}

/// A safe directory name for /media from a label: no '/', no control chars, no leading dot.
fn safeName(src: []const u8, buf: []u8) []const u8 {
    var o: usize = 0;
    for (src) |c| {
        if (o == buf.len) break;
        buf[o] = if (c == '/' or c < 0x20 or c == 0x7f) '_' else c;
        if (o == 0 and buf[o] == '.') buf[o] = '_';
        o += 1;
    }
    return buf[0..o];
}

fn friendlySize(bytes: u64, buf: []u8) []const u8 {
    const gb = bytes / 1_000_000_000;
    if (gb >= 1) return std.fmt.bufPrint(buf, "{d} GB", .{gb}) catch "";
    return std.fmt.bufPrint(buf, "{d} MB", .{bytes / 1_000_000}) catch "";
}

fn isDir(path: []const u8) bool {
    var d = std.fs.openDirAbsolute(path, .{}) catch return false;
    d.close();
    return true;
}

fn cmdMount(arg: []const u8) u8 {
    const name = devName(arg);
    var store: [64]Part = undefined;
    const p = findPart(name, &store) orelse return fail("{s} is not a removable drive", .{name});
    var mb: [512]u8 = undefined;
    if (mountPoint(name, &mb)) |mp| {
        out().print("{s}\n", .{mp}) catch {};
        return 0;
    }
    if (p.kind == .cd) return mountDisc(name, p.bytes);
    var devb: [64]u8 = undefined;
    const dev = std.fmt.bufPrint(&devb, "/dev/{s}\x00", .{name}) catch return 1;
    const fs = probe(dev[0 .. dev.len - 1]) orelse return fail("can't read {s}", .{name});
    if (fs.kind.len == 0) return fail("{s}: unknown format (it may need formatting in GParted)", .{name});

    // Mount point: /media/<label>, or /media/<USB drive 32 GB>; add " 2", " 3" if taken.
    std.fs.makeDirAbsolute("/media") catch {};
    var nb: [80]u8 = undefined;
    var sb: [32]u8 = undefined;
    const base = if (fs.label().len > 0) safeName(fs.label(), &nb) else std.fmt.bufPrint(&nb, "{s} {s}", .{
        switch (p.kind) {
            .usb => "USB drive",
            .sd => "SD card",
            .disk => "Drive",
            .cd => "DVD",
        },
        friendlySize(p.bytes, &sb),
    }) catch "Drive";
    var mpb: [160]u8 = undefined;
    var mp: []const u8 = undefined;
    var i: u32 = 1;
    while (i < 100) : (i += 1) {
        mp = if (i == 1)
            std.fmt.bufPrint(&mpb, "/media/{s}\x00", .{base}) catch return 1
        else
            std.fmt.bufPrint(&mpb, "/media/{s} {d}\x00", .{ base, i }) catch return 1;
        const plain = mp[0 .. mp.len - 1];
        if (!isDir(plain)) {
            std.fs.makeDirAbsolute(plain) catch return fail("can't create {s}", .{plain});
            break;
        }
        // An existing, empty, unused directory (left over) is fine to reuse.
        var d = std.fs.openDirAbsolute(plain, .{ .iterate = true }) catch continue;
        var it = d.iterate();
        const empty = (it.next() catch null) == null;
        d.close();
        if (empty and !isMountPoint(plain)) break;
    }

    const uid = linux.getuid();
    const gid = linux.getgid();
    var ob: [160]u8 = undefined;
    const opts: []const u8 = if (std.mem.eql(u8, fs.kind, "vfat"))
        std.fmt.bufPrint(&ob, "uid={d},gid={d},fmask=0022,dmask=0022,utf8=1,shortname=mixed,flush\x00", .{ uid, gid }) catch return 1
    else if (std.mem.eql(u8, fs.kind, "exfat"))
        std.fmt.bufPrint(&ob, "uid={d},gid={d},fmask=0022,dmask=0022,iocharset=utf8\x00", .{ uid, gid }) catch return 1
    else if (std.mem.eql(u8, fs.kind, "ntfs3"))
        std.fmt.bufPrint(&ob, "uid={d},gid={d},fmask=0022,dmask=0022,iocharset=utf8,windows_names\x00", .{ uid, gid }) catch return 1
    else
        "\x00";
    var tb: [16]u8 = undefined;
    const fstype = std.fmt.bufPrint(&tb, "{s}\x00", .{fs.kind}) catch return 1;
    var flags: u32 = linux.MS.NOSUID | linux.MS.NODEV | linux.MS.RELATIME;
    if (std.mem.eql(u8, fs.kind, "iso9660")) flags |= linux.MS.RDONLY;
    var rc = linux.mount(@ptrCast(dev.ptr), @ptrCast(mp.ptr), @ptrCast(fstype.ptr), flags, @intFromPtr(opts.ptr));
    var e = linux.E.init(rc);
    if (e == .ROFS or e == .ACCES or (e == .INVAL and std.mem.eql(u8, fs.kind, "ntfs3"))) {
        // Write-protected card, or Windows left NTFS hibernated/dirty: open read-only.
        rc = linux.mount(@ptrCast(dev.ptr), @ptrCast(mp.ptr), @ptrCast(fstype.ptr), flags | linux.MS.RDONLY, @intFromPtr(opts.ptr));
        e = linux.E.init(rc);
        if (e == .SUCCESS) std.fs.File.stderr().writeAll("zmount: mounted read-only\n") catch {};
    }
    if (e != .SUCCESS) {
        std.fs.deleteDirAbsolute(mp[0 .. mp.len - 1]) catch {};
        return fail("can't open {s} ({s}): {s}", .{ name, fs.kind, @tagName(e) });
    }
    out().print("{s}\n", .{mp[0 .. mp.len - 1]}) catch {};
    return 0;
}

fn isMountPoint(path: []const u8) bool {
    const data = readSmall("/proc/self/mounts", &mounts_buf) orelse return false;
    var lines = std.mem.splitScalar(u8, data, '\n');
    while (lines.next()) |line| {
        var f = std.mem.splitScalar(u8, line, ' ');
        _ = f.next();
        const mp = f.next() orelse continue;
        if (std.mem.eql(u8, mp, path)) return true;
    }
    return false;
}

fn unmountOne(name: []const u8) u8 {
    var mb: [512]u8 = undefined;
    const mp = mountPoint(name, &mb) orelse return 0;
    var zb: [520]u8 = undefined;
    const mpz = std.fmt.bufPrintZ(&zb, "{s}", .{mp}) catch return 1;
    linux.sync();
    var rc = linux.umount2(mpz, 0);
    if (linux.E.init(rc) == .BUSY) {
        linux.sync();
        _ = linux.nanosleep(&.{ .sec = 0, .nsec = 500_000_000 }, null);
        rc = linux.umount2(mpz, 0);
    }
    const e = linux.E.init(rc);
    if (e == .BUSY) return fail("busy: a file on the drive is still open", .{});
    if (e != .SUCCESS) return fail("can't unmount {s}: {s}", .{ name, @tagName(e) });
    if (std.mem.startsWith(u8, mp, "/media/")) std.fs.deleteDirAbsolute(mp) catch {};
    return 0;
}

fn cmdUnmount(arg: []const u8) u8 {
    const name = devName(arg);
    var store: [64]Part = undefined;
    _ = findPart(name, &store) orelse return fail("{s} is not a removable drive", .{name});
    return unmountOne(name);
}

fn cmdEject(arg: []const u8) u8 {
    const name = devName(arg);
    var store: [64]Part = undefined;
    const n = listParts(&store);
    var disk: ?[]const u8 = null;
    for (store[0..n]) |*p| {
        if (std.mem.eql(u8, p.nameS(), name) or std.mem.eql(u8, p.diskS(), name)) disk = p.diskS();
    }
    const d = disk orelse return fail("{s} is not a removable drive", .{name});
    for (store[0..n]) |*p| {
        if (!std.mem.eql(u8, p.diskS(), d)) continue;
        if (unmountOne(p.nameS()) != 0) return 1;
    }
    linux.sync();
    if (std.mem.startsWith(u8, d, "sr")) {
        openTray(d);
        out().print("safe to remove\n", .{}) catch {};
        return 0;
    }
    // USB disks: tell the kernel to drop the device so it can be pulled out safely.
    // SD cards have no such switch; unmounted and flushed is enough.
    if (std.mem.startsWith(u8, d, "sd")) {
        var pb: [128]u8 = undefined;
        const path = std.fmt.bufPrint(&pb, "/sys/block/{s}/device/delete", .{d}) catch return 0;
        if (std.fs.openFileAbsolute(path, .{ .mode = .write_only })) |f| {
            f.writeAll("1") catch {};
            f.close();
        } else |_| {}
    }
    out().print("safe to remove\n", .{}) catch {};
    return 0;
}

// ---------------------------------------------------------------- DVD / CD

/// Movie DVDs are UDF (with an ISO 9660 copy), data CDs ISO 9660: try both, read-only,
/// under /media/<disc label> or /media/DVD.
fn mountDisc(name: []const u8, bytes: u64) u8 {
    _ = bytes; // may be stale (0) until the drive is opened; ask the drive instead
    var devb: [64]u8 = undefined;
    const dev = std.fmt.bufPrint(&devb, "/dev/{s}\x00", .{name}) catch return 1;
    if (!waitDiscReady(dev[0 .. dev.len - 1])) return fail("there is no disc in the drive", .{});
    const fs = probe(dev[0 .. dev.len - 1]);
    var nb: [80]u8 = undefined;
    const base = if (fs != null and fs.?.label().len > 0) safeName(fs.?.label(), &nb) else "DVD";
    std.fs.makeDirAbsolute("/media") catch {};
    var mpb: [160]u8 = undefined;
    const mp = std.fmt.bufPrint(&mpb, "/media/{s}\x00", .{base}) catch return 1;
    std.fs.makeDirAbsolute(mp[0 .. mp.len - 1]) catch {};
    const flags: u32 = linux.MS.NOSUID | linux.MS.NODEV | linux.MS.RDONLY;
    var e: linux.E = .NODEV;
    // a drive that just closed its tray answers "no medium" until the disc spins up
    var tries: u32 = 0;
    while (tries < 15) : (tries += 1) {
        for ([_][]const u8{ "udf\x00", "iso9660\x00" }) |t| {
            e = linux.E.init(linux.mount(@ptrCast(dev.ptr), @ptrCast(mp.ptr), @ptrCast(t.ptr), flags, 0));
            if (e == .SUCCESS) break;
        }
        if (e != .NOMEDIUM and e != .AGAIN and e != .IO) break;
        std.Thread.sleep(std.time.ns_per_s);
    }
    if (e != .SUCCESS) {
        std.fs.deleteDirAbsolute(mp[0 .. mp.len - 1]) catch {};
        return fail("can't read the disc: {s}", .{@tagName(e)});
    }
    out().print("{s}\n", .{mp[0 .. mp.len - 1]}) catch {};
    return 0;
}

/// Open the drive tray (CDROMEJECT).
fn openTray(name: []const u8) void {
    var devb: [64]u8 = undefined;
    const dev = std.fmt.bufPrint(&devb, "/dev/{s}", .{name}) catch return;
    const f = std.fs.openFileAbsolute(dev, .{ .lock_nonblocking = true }) catch return;
    defer f.close();
    _ = linux.ioctl(f.handle, 0x5309, 0);
}

/// Wait (up to 30 s) until the drive reports a readable disc (CDROM_DRIVE_STATUS == CDS_DISC_OK).
/// Opens the drive (which makes the kernel re-read the disc) and waits up to 30 s for the
/// disc to be readable. False: no disc (empty drive or open tray).
fn waitDiscReady(dev: []const u8) bool {
    const fd = std.posix.open(dev, .{ .NONBLOCK = true }, 0) catch return false;
    defer std.posix.close(fd);
    var k: u32 = 0;
    while (k < 30) : (k += 1) {
        const st = linux.ioctl(fd, 0x5326, 0x7fffffff); // CDROM_DRIVE_STATUS, CDSL_CURRENT
        if (st == 4 or st == 0) return true; // CDS_DISC_OK (or the drive can't tell: just try)
        if (st == 1 or st == 2) return false; // CDS_NO_DISC, CDS_TRAY_OPEN
        std.Thread.sleep(std.time.ns_per_s); // CDS_DRIVE_NOT_READY: still spinning up
    }
    return false;
}

/// Open and close the drive so the kernel notices a newly inserted disc (size in /sys).
fn pokeDisc(name: []const u8) void {
    var b: [64]u8 = undefined;
    const dev = std.fmt.bufPrint(&b, "/dev/{s}", .{name}) catch return;
    const fd = std.posix.open(dev, .{ .NONBLOCK = true }, 0) catch return;
    std.posix.close(fd);
}
