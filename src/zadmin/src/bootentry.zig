//! `zadmin boot-entry` (boot script, installed systems only): keep this PC's boot list right.
//!
//! 1. The "Zig OS" entry lives in the PC, not on the drive, so a BIOS reset or a move to
//!    another PC loses it. Put it back when it is missing.
//! 2. Take entries with another system's name off our EFI partition. Acer's firmware lists a GRUB in
//!    EFI/BOOT/grubx64.efi as "Linpus lite"; Zig OS has no file of that name there (see bios.zig),
//!    so the name does not come back.
//! 3. For the backup loader EFI/BOOT/BOOTX64.EFI Acer's firmware makes a second entry, named after
//!    the storage chip and garbled in its setup screen. An Acer must show only "Zig OS" (Wolf,
//!    2026-12-28), so with soldered storage (eMMC) that file goes there. The PC then needs its
//!    "Zig OS" entry to start, so only after a start through that entry, and never on a PC whose
//!    clock was reset: its battery is empty, and the entry might not last either.
const std = @import("std");
const sys = @import("sys.zig");
const efi = @import("efi.zig");
const gpt = @import("gpt.zig");
const bios = @import("bios.zig");
const inst = @import("install.zig");
const linux = sys.linux;

const espdir = "/run/zigos-esp";

fn dmiIsAcer() bool {
    var b: [64]u8 = undefined;
    const v = sys.readFile("/sys/class/dmi/id/sys_vendor", &b) orelse return false;
    return std.ascii.startsWithIgnoreCase(v, "acer");
}

/// eMMC chips are soldered to the board. SD cards are "SD" here.
fn soldered(disk: []const u8) bool {
    var pb: [96]u8 = undefined;
    var b: [16]u8 = undefined;
    const t = sys.readFile(sys.zfmt(&pb, "/sys/block/{s}/device/type", .{disk}), &b) orelse return false;
    return std.mem.startsWith(u8, t, "MMC");
}

/// Can this PC's drive go without the backup loader? A drive that can move always keeps it.
pub fn mayHideFallback(disk: []const u8) bool {
    return soldered(disk);
}

/// Did the PC's clock keep running while it was off? An empty battery puts it years back.
fn clockKept() bool {
    var cb: [32]u8 = undefined;
    var bb: [32]u8 = undefined;
    const now = sys.readFile("/sys/class/rtc/rtc0/date", &cb) orelse return false;
    const built = sys.readFile("/etc/zigos/build-date", &bb) orelse return false;
    if (now.len < 10 or built.len < 10) return false;
    return std.mem.order(u8, now[0..10], built[0..10]) != .lt; // both YYYY-MM-DD
}

/// The disk "/" is on ("mmcblk0", "sda", "nvme0n1"); null on the live stick and USB drives.
fn rootDisk(buf: []u8) ?[]const u8 {
    var st: linux.Stat = undefined;
    if (!sys.ok(linux.stat("/", &st))) return null;
    const dev: u64 = st.dev;
    const major = ((dev >> 8) & 0xfff) | ((dev >> 32) & ~@as(u64, 0xfff));
    const minor = (dev & 0xff) | ((dev >> 12) & ~@as(u64, 0xff));
    var pb: [64]u8 = undefined;
    const rc = linux.readlink(sys.zfmt(&pb, "/sys/dev/block/{d}:{d}", .{ major, minor }), buf.ptr, buf.len);
    if (!sys.ok(rc)) return null;
    const link = buf[0..rc]; // ../../devices/.../block/DISK/PART
    if (std.mem.indexOf(u8, link, "/usb") != null) return null;
    const parent = std.fs.path.dirname(link) orelse return null;
    if (!std.mem.endsWith(u8, std.fs.path.dirname(parent) orelse return null, "/block")) return null;
    return std.fs.path.basename(parent);
}

fn sameFile(a: [*:0]const u8, b: [*:0]const u8) bool {
    const fa = sys.open(a, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0) orelse return false;
    defer _ = linux.close(fa);
    const fb = sys.open(b, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0) orelse return false;
    defer _ = linux.close(fb);
    var ba: [16384]u8 = undefined;
    var bb: [16384]u8 = undefined;
    var total: usize = 0;
    while (true) {
        const na = linux.pread(fa, &ba, ba.len, @intCast(total));
        const nb = linux.pread(fb, &bb, bb.len, @intCast(total));
        if (!sys.ok(na) or !sys.ok(nb) or na != nb) return false;
        if (na == 0) return total > 0;
        if (!std.mem.eql(u8, ba[0..na], bb[0..na])) return false;
        total += na;
    }
}

fn log(t: []const u8) void {
    sys.out(t);
}

pub fn main(_: []const [*:0]const u8) u8 {
    if (!sys.exists("/etc/zigos/installed") or !efi.available()) return 0;
    var lb: [512]u8 = undefined;
    const disk = rootDisk(&lb) orelse return 0;

    var db: [64]u8 = undefined;
    var d = gpt.Disk.open(sys.zfmt(&db, "/dev/{s}", .{disk}), false) orelse return 1;
    defer d.close();
    var parts: [32]gpt.Part = undefined;
    var names: [32][36]u8 = undefined;
    const np = gpt.read(&d, &parts, &names);
    var esp: ?gpt.Part = null;
    var ours = false;
    for (parts[0..np]) |p| {
        if (std.mem.eql(u8, p.name, "zigos-root")) ours = true;
        if (esp == null and std.mem.eql(u8, &p.type_guid, &gpt.type_esp)) esp = p;
    }
    const e = esp orelse return 0;
    if (!ours or !efi.mountVars()) return 0;

    const wrong = efi.wrongName(e.guid);
    const num = efi.findZigEntry(e.guid) orelse blk: {
        const added = efi.addEntry(e.num, e, inst.loader_path, "") orelse {
            sys.out("boot list: could not add \"Zig OS\"\n");
            return 1;
        };
        sys.out("boot list: \"Zig OS\" was missing, added again\n");
        break :blk added;
    };
    if (efi.tidyEntry(num)) sys.out("boot list: \"Zig OS\" entry cleaned up\n");
    efi.putBeforeOthersOnEsp(e.guid, num);
    efi.removeDuplicates(e.guid, num, &log);
    efi.removeOtherNames(e.guid, num, &log);

    const second = wrong == .loader or (dmiIsAcer() and efi.firmwareEntry(e.guid));
    if (!second or !mayHideFallback(disk) or !clockKept()) return 0;
    if (efi.bootCurrent() != num) return 0; // not proven to work on this PC yet

    sys.mkdirs(espdir, 0o755);
    var eb: [64]u8 = undefined;
    if (!sys.ok(linux.mount(inst.partDev(&eb, disk, e.num), espdir, "vfat", 0, @intFromPtr("umask=0077")))) return 1;
    defer {
        linux.sync();
        _ = linux.umount2(espdir, 0);
    }
    const loader = espdir ++ "/EFI/BOOT/BOOTX64.EFI";
    // Only our own copy, and only when what the "Zig OS" entry starts is complete.
    if (!sameFile(loader, espdir ++ "/EFI/ZIGOS/ZIGOS.EFI") or !sys.exists(espdir ++ "/EFI/ZIGOS/grubx64.efi")) return 0;
    bios.removeFallback(espdir);
    efi.removeOthersOnEsp(e.guid, num, &log);
    sys.out("boot list: backup loader removed, only \"Zig OS\" is left\n");
    return 0;
}
