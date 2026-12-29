//! `zadmin boot-entry` (boot script, installed systems only): keep this PC's boot list right.
//!
//! 1. The "Zig OS" entry lives in the PC, not on the drive, so a BIOS reset or a move to
//!    another PC loses it. Put it back when it is missing.
//! 2. Take entries with another system's name off our EFI partition. Acer's firmware lists a GRUB in
//!    EFI/BOOT/grubx64.efi as "Linpus lite"; Zig OS has no file of that name there (see bios.zig),
//!    so the name does not come back.
//!
//! The backup loader EFI/BOOT/BOOTX64.EFI always stays, on every PC. V1.5 took it away on an Acer
//! so that only "Zig OS" was listed; the firmware then dropped our entry and the laptop had
//! nothing left to start. A wrong or garbled name in a BIOS list is better than that.
const std = @import("std");
const sys = @import("sys.zig");
const efi = @import("efi.zig");
const gpt = @import("gpt.zig");
const inst = @import("install.zig");
const linux = sys.linux;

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
    return 0;
}
