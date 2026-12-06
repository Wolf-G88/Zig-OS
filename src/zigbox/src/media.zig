//! zigos-media: attach the big read-only parts of Zig OS at boot.
//!
//! Live USB: the kernel's built-in initramfs holds only the small base. /usr, Firefox and
//! WebKit stay compressed on the boot stick (zigos/usr.sqfs, firefox.sqfs, webkit.sqfs) and
//! are mounted from there, so they cost disk reads, not RAM. The stick is found either as a
//! raw ISO9660 device (ISO written with dd, or a CD) or as an exFAT/FAT/NTFS/ext4 partition
//! holding a file named *zigos*.iso (Ventoy), which is loop-mounted first.
//! Installed system: /usr is on the disk already; only /opt/<name>.sqfs files are mounted.
const std = @import("std");
const mod = @import("mod.zig");
const linux = std.os.linux;
const sys = @import("sys.zig");
const tools = @import("tools.zig");

const media = "/run/zigos-media";
const stick = "/run/zigos-stick";
const RO = linux.MS.RDONLY;

fn exists(p: [*:0]const u8) bool {
    var st: linux.Stat = undefined;
    return sys.ok(linux.stat(p, &st));
}

fn loopMount(file: [*:0]const u8, dir: [*:0]const u8, fs: [*:0]const u8) bool {
    var name: [24:0]u8 = undefined;
    const dev = tools.loopSetup(file, true, &name) orelse return false;
    sys.mkdirP(dir, 0o755);
    return sys.ok(linux.mount(dev, dir, fs, RO, 0));
}

/// The stick can hold several Zig OS ISOs (Ventoy). Use only the one this kernel and
/// initramfs came from: its zigos/build-id must match /etc/zigos/build-id.
fn haveParts() bool {
    if (!exists(media ++ "/zigos/usr.sqfs")) return false;
    var a: [128]u8 = undefined;
    const mine = std.mem.trim(u8, sys.readFile("/etc/zigos/build-id", &a) orelse return true, " \n");
    var b: [128]u8 = undefined;
    const theirs = std.mem.trim(u8, sys.readFile(media ++ "/zigos/build-id", &b) orelse return false, " \n");
    return std.mem.eql(u8, mine, theirs);
}

fn lowerEql(a: []const u8, comptime needle: []const u8) bool {
    if (a.len < needle.len) return false;
    var i: usize = 0;
    while (i + needle.len <= a.len) : (i += 1) {
        var ok = true;
        for (needle, 0..) |ch, j| if (std.ascii.toLower(a[i + j]) != ch) {
            ok = false;
            break;
        };
        if (ok) return true;
    }
    return false;
}

/// Look for *zigos*.iso in dir (and one level of subfolders when depth > 0).
fn findIso(dir: []const u8, depth: u8) bool {
    var pb: [512]u8 = undefined;
    var it = tools.DirIter.open(sys.z(&pb, dir)) orelse return false;
    defer it.close();
    var names: [64][128]u8 = undefined;
    var lens: [64]usize = undefined;
    var isdir: [64]bool = undefined;
    var n: usize = 0;
    while (it.next()) |e| {
        if (n == names.len) break;
        if (e.name.len >= 128 or e.name[0] == '.') continue;
        @memcpy(names[n][0..e.name.len], e.name);
        lens[n] = e.name.len;
        isdir[n] = e.dtype == linux.DT.DIR;
        n += 1;
    }
    var i: usize = 0;
    while (i < n) : (i += 1) {
        const nm = names[i][0..lens[i]];
        var fb: [512]u8 = undefined;
        const full = std.fmt.bufPrintZ(&fb, "{s}/{s}", .{ dir, nm }) catch continue;
        if (!isdir[i] and std.ascii.endsWithIgnoreCase(nm, ".iso") and lowerEql(nm, "zigos")) {
            if (loopMount(full, media, "iso9660")) {
                if (haveParts()) return true;
                _ = linux.umount2(media, linux.MNT.DETACH);
            }
        } else if (isdir[i] and depth > 0) {
            if (findIso(full, depth - 1)) return true;
        }
    }
    return false;
}

/// Identify the filesystem by its superblock, so we never make the kernel guess (and log errors).
fn probe(dev: [*:0]const u8) ?[*:0]const u8 {
    const fd = sys.open(dev, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0) orelse return null;
    defer _ = linux.close(fd);
    var b: [0x8010]u8 = undefined;
    const n = linux.pread(fd, &b, b.len, 0);
    if (!sys.ok(n) or n < b.len) return null;
    if (std.mem.eql(u8, b[0x8001..0x8006], "CD001")) return "iso9660";
    if (std.mem.eql(u8, b[3..11], "EXFAT   ")) return "exfat";
    if (std.mem.eql(u8, b[3..11], "NTFS    ")) return "ntfs3";
    if (b[510] == 0x55 and b[511] == 0xAA and (std.mem.eql(u8, b[82..87], "FAT32") or std.mem.eql(u8, b[54..57], "FAT"))) return "vfat";
    if (b[1080] == 0x53 and b[1081] == 0xEF) return "ext4";
    return null;
}

fn tryDevice(dev: [*:0]const u8) bool {
    const fs = probe(dev) orelse return false;
    if (std.mem.eql(u8, std.mem.span(fs), "iso9660")) {
        sys.mkdirP(media, 0o755);
        if (sys.ok(linux.mount(dev, media, fs, RO, 0))) {
            if (haveParts()) return true;
            _ = linux.umount2(media, 0);
        }
        return false;
    }
    sys.mkdirP(stick, 0o755);
    if (sys.ok(linux.mount(dev, stick, fs, RO, 0))) {
        if (findIso(stick, 1)) return true;
        _ = linux.umount2(stick, 0);
    }
    return false;
}

fn findMedia() bool {
    var tries: usize = 0;
    while (tries < 30) : (tries += 1) { // USB disks show up a few seconds after boot
        // universal kernel: load storage/USB drivers for whatever this PC has
        _ = mod.coldplugOnce();
        var it = tools.DirIter.open("/sys/class/block") orelse return false;
        var names: [64][32]u8 = undefined;
        var lens: [64]usize = undefined;
        var n: usize = 0;
        while (it.next()) |e| {
            const nm = e.name;
            if (n == names.len or nm.len >= 32 or nm[0] == '.') continue;
            // never the internal eMMC, and no virtual devices
            if (std.mem.startsWith(u8, nm, "loop") or std.mem.startsWith(u8, nm, "ram") or
                std.mem.startsWith(u8, nm, "zram") or std.mem.startsWith(u8, nm, "mmcblk0")) continue;
            @memcpy(names[n][0..nm.len], nm);
            lens[n] = nm.len;
            n += 1;
        }
        it.close();
        var i: usize = 0;
        while (i < n) : (i += 1) {
            var db: [48]u8 = undefined;
            const dev = std.fmt.bufPrintZ(&db, "/dev/{s}", .{names[i][0..lens[i]]}) catch continue;
            if (tryDevice(dev)) return true;
        }
        sys.sleepMs(500);
    }
    return false;
}

fn attach(comptime name: []const u8, dir: [*:0]const u8, live: bool) void {
    const local = "/opt/" ++ name ++ ".sqfs";
    const src: [*:0]const u8 = if (exists(local)) local else if (live) media ++ "/zigos/" ++ name ++ ".sqfs" else return;
    if (!exists(src)) return;
    if (!loopMount(src, dir, "squashfs")) sys.eprint("zigos-media: cannot mount {s}\n", .{std.mem.span(src)});
}

pub fn main(args: []const [*:0]const u8) u8 {
    _ = args;
    var live = false;
    if (!exists("/usr/lib64/ld-linux-x86-64.so.2")) {
        if (!findMedia()) {
            sys.err("\x1b[1;31mZig OS: the boot USB stick was not found, so the desktop cannot start.\x1b[0m\n");
            return 1;
        }
        if (!loopMount(media ++ "/zigos/usr.sqfs", "/usr", "squashfs")) {
            sys.err("\x1b[1;31mZig OS: the system files on the boot stick are damaged or were not fully copied.\n" ++
                "Copy the Zig OS .iso to the stick again, then use Eject / Safely Remove before unplugging it.\x1b[0m\n");
            return 1;
        }
        live = true;
    }
    attach("firefox", "/opt/firefox", live);
    attach("webkit", "/opt/webkit", live);
    return 0;
}
