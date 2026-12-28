//! zigos-install: install Zig OS from the live system onto a disk (the eMMC).
//!
//! Text mode, run as root from the live system. Steps:
//!   pick disk -> name, account, optional password, swap -> summary ->
//!   type ERASE -> GPT (EFI 256 MiB + root) -> mkfs.fat / mke2fs -> copy system ->
//!   accounts/hostname/fstab -> kernel onto the EFI partition -> UEFI boot entry.
//! Nothing touches a disk before the person types ERASE.
const std = @import("std");
const bios = @import("bios.zig");
const sys = @import("sys.zig");
const tty = @import("tty.zig");
const acct = @import("acct.zig");
const gpt = @import("gpt.zig");
const efi = @import("efi.zig");
const copy = @import("copy.zig");
const swap = @import("swap.zig");
const linux = sys.linux;

const kernel_default = "/usr/lib/zigos/zigos-disk.efi";
const target = "/mnt/zigos-target";
const esp_mib = 256;
pub const loader_path = "\\EFI\\ZIGOS\\ZIGOS.EFI";

pub const DiskInfo = struct {
    name: [32]u8,
    name_len: usize,
    bytes: u64,
    removable: bool,
    model: [64]u8,
    model_len: usize,
    kind: []const u8,

    pub fn n(d: *const DiskInfo) []const u8 {
        return d.name[0..d.name_len];
    }
    pub fn m(d: *const DiskInfo) []const u8 {
        return d.model[0..d.model_len];
    }
};

fn readSys(buf: []u8, comptime fmt: []const u8, args: anytype) []const u8 {
    var pb: [256]u8 = undefined;
    const d = sys.readFile(sys.zfmt(&pb, fmt, args), buf) orelse return "";
    return std.mem.trim(u8, d, " \t\r\n");
}

pub fn listDisks(out: []DiskInfo) usize {
    const fd = sys.open("/sys/class/block", .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true }, 0) orelse return 0;
    defer _ = linux.close(fd);
    var buf: [8192]u8 = undefined;
    var n: usize = 0;
    while (true) {
        const rc = linux.getdents64(fd, &buf, buf.len);
        if (!sys.ok(rc) or rc == 0) break;
        var off: usize = 0;
        while (off < rc) {
            const ent: *align(1) linux.dirent64 = @ptrCast(&buf[off]);
            const nm = std.mem.sliceTo(@as([*:0]u8, @ptrCast(&buf[off + 19])), 0);
            off += ent.reclen;
            if (nm[0] == '.') continue;
            const skip = [_][]const u8{ "loop", "ram", "zram", "sr", "dm-", "nbd", "fd" };
            var bad = false;
            for (skip) |p| if (std.mem.startsWith(u8, nm, p)) {
                bad = true;
            };
            if (std.mem.indexOf(u8, nm, "boot") != null or std.mem.indexOf(u8, nm, "rpmb") != null) bad = true;
            var pb: [128]u8 = undefined;
            if (sys.exists(sys.zfmt(&pb, "/sys/class/block/{s}/partition", .{nm}))) bad = true;
            if (!bad and holdsLiveMedia(nm)) bad = true; // the Zig OS USB stick itself
            if (bad or n >= out.len or nm.len >= 32) continue;
            var d = &out[n];
            @memcpy(d.name[0..nm.len], nm);
            d.name_len = nm.len;
            var vb: [128]u8 = undefined;
            d.bytes = (std.fmt.parseInt(u64, readSys(&vb, "/sys/class/block/{s}/size", .{nm}), 10) catch 0) * 512;
            if (d.bytes == 0) continue;
            d.removable = std.mem.eql(u8, readSys(&vb, "/sys/class/block/{s}/removable", .{nm}), "1");
            var model = readSys(&vb, "/sys/class/block/{s}/device/model", .{nm});
            if (model.len == 0) model = readSys(&vb, "/sys/class/block/{s}/device/name", .{nm});
            d.model_len = @min(model.len, 64);
            @memcpy(d.model[0..d.model_len], model[0..d.model_len]);
            d.kind = "disk";
            if (std.mem.startsWith(u8, nm, "mmcblk")) {
                const t = readSys(&vb, "/sys/class/block/{s}/device/type", .{nm});
                d.kind = if (std.mem.eql(u8, t, "MMC")) "eMMC (built-in)" else "SD card";
            } else if (std.mem.startsWith(u8, nm, "nvme")) {
                d.kind = "NVMe SSD";
            } else if (std.mem.startsWith(u8, nm, "sd")) {
                d.kind = if (d.removable) "USB / removable" else "SATA / USB disk";
            } else if (std.mem.startsWith(u8, nm, "vd")) {
                d.kind = "virtual disk";
            }
            n += 1;
        }
    }
    return n;
}

/// True if a partition of this disk is mounted under /run/zigos* (the live stick).
fn holdsLiveMedia(disk: []const u8) bool {
    var buf: [16384]u8 = undefined;
    const m = sys.readFile("/proc/mounts", &buf) orelse return false;
    var pre_b: [64]u8 = undefined;
    const pre = std.fmt.bufPrint(&pre_b, "/dev/{s}", .{disk}) catch return false;
    var it = std.mem.splitScalar(u8, m, '\n');
    while (it.next()) |l| {
        var f = std.mem.splitScalar(u8, l, ' ');
        const dev = f.next() orelse continue;
        const dir = f.next() orelse continue;
        if (!std.mem.startsWith(u8, dev, pre)) continue;
        // sda vs sdaa: next char must be end, a digit or 'p'
        const rest = dev[pre.len..];
        if (rest.len > 0 and !std.ascii.isDigit(rest[0]) and rest[0] != 'p') continue;
        if (std.mem.startsWith(u8, dir, "/run/zigos")) return true;
    }
    return false;
}

pub fn partDev(buf: []u8, disk: []const u8, num: u32) [*:0]const u8 {
    const needs_p = disk.len > 0 and std.ascii.isDigit(disk[disk.len - 1]);
    return sys.zfmt(buf, "/dev/{s}{s}{d}", .{ disk, if (needs_p) "p" else "", num });
}

pub fn gib(bytes: u64, buf: []u8) []const u8 {
    if (bytes < 1024 * 1024 * 1024) return std.fmt.bufPrint(buf, "{d} MB", .{bytes >> 20}) catch "?";
    const tenths = bytes * 10 / (1024 * 1024 * 1024);
    return std.fmt.bufPrint(buf, "{d}.{d} GB", .{ tenths / 10, tenths % 10 }) catch "?";
}

fn log(s: []const u8) void {
    sys.out(s);
}

/// Unmount anything from this disk (by device name prefix) that is mounted.
pub fn unmountDisk(disk: []const u8) bool {
    var buf: [16384]u8 = undefined;
    const m = sys.readFile("/proc/mounts", &buf) orelse return true;
    var ok_all = true;
    var it = std.mem.splitScalar(u8, m, '\n');
    var dev_prefix_b: [64]u8 = undefined;
    const pre = std.fmt.bufPrint(&dev_prefix_b, "/dev/{s}", .{disk}) catch return false;
    while (it.next()) |l| {
        var f = std.mem.splitScalar(u8, l, ' ');
        const dev = f.next() orelse continue;
        const dir = f.next() orelse continue;
        if (!std.mem.startsWith(u8, dev, pre)) continue;
        var db: [512]u8 = undefined;
        const rc = linux.umount2(sys.z(&db, dir), 0);
        if (!sys.ok(rc)) {
            sys.eprint("  cannot unmount {s} ({s}): {s}\n", .{ dev, dir, @tagName(sys.errno(rc)) });
            ok_all = false;
        } else sys.print("  unmounted {s}\n", .{dir});
    }
    return ok_all;
}

pub fn waitFor(path: [*:0]const u8) bool {
    var i: usize = 0;
    while (i < 50) : (i += 1) {
        if (sys.exists(path)) return true;
        sys.sleepMs(100);
    }
    return false;
}

pub fn step(s: []const u8) void {
    sys.print("\n\x1b[1;36m==>\x1b[0m {s}\n", .{s});
}

pub fn failed(s: []const u8) u8 {
    sys.eprint("\n\x1b[1;31mInstall failed:\x1b[0m {s}\nNothing else was changed after this point. Fix it and run zigos-install again.\n", .{s});
    return 1;
}

const Opts = struct {
    disk: ?[]const u8 = null,
    kernel: []const u8 = kernel_default,
    source: []const u8 = "/",
};

pub fn main(args: []const [*:0]const u8) u8 {
    var o = Opts{};
    // universal edition: systemd-boot (UEFI) + extlinux (BIOS) load kernel + initramfs from the ESP
    if (bios.available()) o.kernel = bios.sdboot;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const a = std.mem.span(args[i]);
        if (std.mem.eql(u8, a, "--update")) {
            return @import("update.zig").main(o.kernel);
        } else if (std.mem.eql(u8, a, "--disk") and i + 1 < args.len) {
            i += 1;
            o.disk = std.mem.span(args[i]);
        } else if (std.mem.eql(u8, a, "--kernel") and i + 1 < args.len) {
            i += 1;
            o.kernel = std.mem.span(args[i]);
        } else {
            sys.out("usage: zigos-install [--disk NAME] [--kernel FILE.efi]   new install (erases the disk)\n       zigos-install --update                      update an installed Zig OS, keeping files and settings\n");
            return 1;
        }
    }
    if (linux.getuid() != 0) {
        sys.err("zigos-install: run it as admin: zoo zigos-install\n");
        return 1;
    }

    sys.out("\n\x1b[1;36mZig OS installer\x1b[0m\n");
    sys.out("This copies the running Zig OS onto a disk so it starts without the USB stick.\n");
    sys.out("\n\x1b[1;33mImportant:\x1b[0m installing ERASES THE WHOLE DISK you pick: every partition on it,\n");
    sys.out("any Windows or other system on it, and all files on it. Zig OS can't share a disk with\n");
    sys.out("another system yet (no dual boot). Other disks are not touched. Copy your files off first.\n");
    sys.out("\nNothing is written until you type ERASE at the end. Ctrl-C quits at any time.\n");

    var kb: [256]u8 = undefined;
    if (!sys.exists(sys.z(&kb, o.kernel))) {
        sys.eprint("zigos-install: the disk kernel {s} is missing from this live system.\n", .{o.kernel});
        return 1;
    }
    const has_efi = efi.available();
    if (!has_efi) sys.out("\nNote: this PC did not start in UEFI mode, so no boot entry can be added.\nZig OS will still be installed with the standard fallback loader (EFI/BOOT/BOOTX64.EFI).\n");

    // ---------------------------------------------------------------- disk
    var disks: [16]DiskInfo = undefined;
    var nd = listDisks(&disks);
    var waited: usize = 0;
    while (nd < 2 and waited < 8) : (waited += 1) {
        // USB and SD disks can take a few seconds to show up after boot.
        sys.sleepMs(1000);
        nd = listDisks(&disks);
    }
    if (nd == 0) return failed("no disks found");
    var chosen: ?*DiskInfo = null;
    if (o.disk) |want| {
        for (disks[0..nd]) |*d| if (std.mem.eql(u8, d.n(), want)) {
            chosen = d;
        };
        if (chosen == null) return failed("that disk was not found");
    } else {
        sys.out("\nDisks:\n");
        var suggest: usize = 0;
        for (disks[0..nd], 0..) |*d, k| {
            var gb: [32]u8 = undefined;
            sys.print("  {d}) {s: <10} {s: >9}  {s}  {s}\n", .{ k + 1, d.n(), gib(d.bytes, &gb), d.kind, d.m() });
            if (std.mem.startsWith(u8, d.kind, "eMMC")) suggest = k;
        }
        var ab: [64]u8 = undefined;
        var db: [8]u8 = undefined;
        const def = std.fmt.bufPrint(&db, "{d}", .{suggest + 1}) catch "1";
        const pick = tty.ask("\nInstall Zig OS on which disk? (number)", def, &ab);
        const k = std.fmt.parseInt(usize, pick, 10) catch 0;
        if (k < 1 or k > nd) return failed("no such disk number");
        chosen = &disks[k - 1];
    }
    const disk = chosen.?;
    if (disk.bytes < 4 * 1024 * 1024 * 1024) return failed("that disk is smaller than 4 GB");

    var devb: [64]u8 = undefined;
    const dev = sys.zfmt(&devb, "/dev/{s}", .{disk.n()});
    var d = gpt.Disk.open(dev, false) orelse return failed("cannot open the disk");
    var old: [32]gpt.Part = undefined;
    var old_names: [32][36]u8 = undefined;
    const nold = gpt.read(&d, &old, &old_names);
    d.close();
    var old_guids: [32]gpt.Guid = undefined;
    for (old[0..nold], 0..) |p, k| old_guids[k] = p.guid;
    if (nold > 0) {
        sys.print("\n{s} has these partitions now (they will ALL be erased):\n", .{disk.n()});
        for (old[0..nold], 0..) |p, k| {
            var gb: [32]u8 = undefined;
            sys.print("  {d}. {s: <24} {s}\n", .{ k + 1, if (p.name.len > 0) p.name else "(no name)", gib((p.last - p.first + 1) * d.sector, &gb) });
        }
    }

    // ---------------------------------------------------------------- questions
    var hb: [64]u8 = undefined;
    var host: []const u8 = "";
    while (true) {
        host = tty.ask("\nComputer name", "zigos", &hb);
        if (acct.validName(host)) break;
        sys.out("  Use lowercase letters, digits and '-', starting with a letter.\n");
    }
    var fb: [64]u8 = undefined;
    const full_in = tty.ask("Your full name (optional)", "", &fb);
    var full_clean: [64]u8 = undefined;
    var fl: usize = 0;
    for (full_in) |c| if (c != ':' and c != '\n' and fl < 63) {
        full_clean[fl] = c;
        fl += 1;
    };
    const full = full_clean[0..fl];
    var ub: [64]u8 = undefined;
    var user: []const u8 = "";
    var defb: [32]u8 = undefined;
    var def_user: []const u8 = "user";
    if (full.len > 0) {
        var k: usize = 0;
        for (full) |c| {
            if (c == ' ') break;
            const lc = std.ascii.toLower(c);
            if ((lc >= 'a' and lc <= 'z') or (lc >= '0' and lc <= '9')) {
                if (k < 31) {
                    defb[k] = lc;
                    k += 1;
                }
            }
        }
        if (k > 0 and defb[0] >= 'a') def_user = defb[0..k];
    }
    while (true) {
        user = tty.ask("Login name (lowercase)", def_user, &ub);
        if (acct.validName(user) and !std.mem.eql(u8, user, "root")) break;
        sys.out("  Use lowercase letters, digits, '-' or '_', starting with a letter.\n");
    }
    sys.out("\nA password is optional. Leave it empty to start straight to the desktop;\nadmin tasks will then just ask \"y/n\". You can add one later with: zoo passwd\n");
    var hashb: [128]u8 = undefined;
    var hash: []const u8 = "";
    while (true) {
        var p1b: [256]u8 = undefined;
        var p2b: [256]u8 = undefined;
        const p1 = tty.readSecret("Password (Enter for none): ", &p1b) orelse "";
        if (p1.len == 0) break;
        const p2 = tty.readSecret("Type it again: ", &p2b) orelse "";
        if (std.mem.eql(u8, p1, p2)) {
            hash = acct.hashPassword(p1, &hashb);
            break;
        }
        sys.out("  They did not match. Try again.\n");
    }
    const tz = askTimeZone();
    // Some older BIOS-only PCs (about 2012 and before, e.g. HP EliteBook 8440p) only start a
    // disk whose first sector is marked "active". UEFI PCs don't need it, and a few strict
    // ones dislike it, so it is set only when asked (or when this PC itself started in BIOS mode).
    var ob: [8]u8 = undefined;
    const old_pc = !has_efi or std.ascii.eqlIgnoreCase(std.mem.trim(u8, tty.ask("\nWill this disk go into an older computer without UEFI (about 2012 or older)? y/n", "n", &ob), " "), "y");
    var sb: [16]u8 = undefined;
    const swap_s = tty.ask("Swap file size in GB (0 = none; with 8 GB RAM none is fine)", "0", &sb);
    const swap_gb = std.fmt.parseInt(u32, swap_s, 10) catch 0;

    // ---------------------------------------------------------------- confirm
    var gb1: [32]u8 = undefined;
    sys.out("\n\x1b[1mSummary\x1b[0m\n");
    sys.print("  Disk:      /dev/{s} ({s}, {s} {s})  -> EVERYTHING ON IT IS ERASED\n", .{ disk.n(), gib(disk.bytes, &gb1), disk.kind, disk.m() });
    sys.print("  Layout:    {d} MB EFI system partition + the rest for Zig OS (ext4)\n", .{esp_mib});
    sys.print("  Computer:  {s}\n  Account:   {s}{s}{s}{s}, admin\n", .{ host, user, if (full.len > 0) " (" else "", full, if (full.len > 0) ")" else "" });
    sys.print("  Password:  {s}\n", .{if (hash.len == 0) "none (starts straight to the desktop, admin asks y/n)" else "set"});
    if (swap_gb > 0) sys.print("  Swap file: {d} GB\n", .{swap_gb}) else sys.out("  Swap file: none\n");
    sys.print("  Time zone: {s}\n", .{tz});
    if (old_pc) sys.out("  Older PCs: disk marked to start on BIOS-only computers too\n");
    var cb: [32]u8 = undefined;
    sys.print("\nType ERASE (capitals) to wipe /dev/{s} and install, anything else cancels: ", .{disk.n()});
    const conf = std.mem.trim(u8, tty.readLine(&cb) orelse "", " \t");
    if (!std.mem.eql(u8, conf, "ERASE")) {
        sys.out("Cancelled. Nothing was changed.\n");
        return 1;
    }

    // ---------------------------------------------------------------- partition
    step("Partitioning");
    if (!unmountDisk(disk.n())) return failed("a partition on this disk is in use");
    _ = linux.syscall1(.swapoff, @intFromPtr(dev));
    var wd = gpt.Disk.open(dev, true) orelse return failed("cannot open the disk for writing");
    const layout = gpt.plan(&wd, esp_mib) orelse return failed("the disk is too small");
    var bc_buf: [440]u8 = undefined;
    gpt.boot_code = bios.bootCode(&bc_buf);
    gpt.mark_active = old_pc;
    var esp_part = layout.esp;
    if (gpt.boot_code != null) esp_part.attrs = 4;
    const parts = [_]gpt.Part{ esp_part, layout.root };
    if (!gpt.write(&wd, &parts)) return failed("writing the partition table failed");
    if (!gpt.reread(&wd)) {
        wd.close();
        return failed("the kernel did not accept the new partition table (disk busy?). Reboot and try again.");
    }
    wd.close();
    var p1b: [64]u8 = undefined;
    var p2b: [64]u8 = undefined;
    const p1 = partDev(&p1b, disk.n(), 1);
    const p2 = partDev(&p2b, disk.n(), 2);
    if (!waitFor(p1) or !waitFor(p2)) return failed("the new partitions did not appear");
    var gb2: [32]u8 = undefined;
    sys.print("  {s}: EFI system, {d} MB\n  {s}: Zig OS, {s}\n", .{ std.mem.span(p1), esp_mib, std.mem.span(p2), gib((layout.root.last - layout.root.first + 1) * wd.sector, &gb2) });

    // ---------------------------------------------------------------- format
    step("Formatting");
    if (sys.run(&.{ "/usr/sbin/mkfs.fat", "-F", "32", "-n", "ZIGOS-EFI", p1 }, true) != 0) return failed("mkfs.fat failed");
    sys.out("  EFI partition: FAT32\n");
    var ub2: [64]u8 = undefined;
    var uuid_s: [40]u8 = undefined;
    const fs_uuid = gpt.fmtGuid(gpt.randomGuid(), &uuid_s);
    if (sys.run(&.{ "/usr/sbin/mke2fs", "-q", "-F", "-t", "ext4", "-L", "zigos-root", "-m", "1", "-E", "nodiscard", "-U", sys.z(&ub2, fs_uuid), p2 }, false) != 0)
        return failed("mke2fs failed");
    sys.out("  Zig OS partition: ext4\n");

    // ---------------------------------------------------------------- copy
    step("Copying Zig OS");
    sys.mkdirs(target, 0o755);
    var rc = linux.mount(p2, target, "ext4", linux.MS.NOATIME, 0);
    if (!sys.ok(rc)) return failed("cannot mount the new ext4 partition");
    defer _ = linux.umount2(target, 0);
    var st = copy.Stats{};
    var srcb: [256]u8 = undefined;
    const src = sys.z(&srcb, o.source);
    // Live ISO layout: big parts (Firefox, WebKit) are squashfs images on the stick,
    // loop-mounted at /opt/NAME. Copy the image file, not the mounted contents;
    // the installed system mounts /opt/NAME.sqfs at boot.
    const media = "/run/zigos-media/zigos";
    const sq_names = [_][]const u8{ "firefox", "webkit" };
    var sq_copy: [2]bool = .{ false, false };
    for (sq_names, 0..) |nm, k| {
        var sb2: [128]u8 = undefined;
        if (sys.exists(sys.zfmt(&sb2, media ++ "/{s}.sqfs", .{nm}))) {
            sq_copy[k] = true;
            copy.skip_paths[copy.n_skip_paths] = std.fmt.allocPrint(acct.gpa, "/opt/{s}", .{nm}) catch continue;
            copy.n_skip_paths += 1;
        }
    }
    copy.measure(src, &st);
    if (!copy.copyTree(src, target, "", &st)) sys.print("  ({d} files could not be copied; see above)\n", .{st.errors});
    sys.print("  {d} files, {d} MB\n", .{ st.files, st.bytes >> 20 });
    for (sq_names, 0..) |nm, k| {
        if (!sq_copy[k]) continue;
        var from: [128]u8 = undefined;
        var to: [128]u8 = undefined;
        sys.mkdirs(target ++ "/opt", 0o755);
        sys.print("  copying {s}.sqfs...\n", .{nm});
        if (!copyFile(sys.zfmt(&from, media ++ "/{s}.sqfs", .{nm}), sys.zfmt(&to, target ++ "/opt/{s}.sqfs", .{nm})))
            sys.print("  could not copy {s}.sqfs\n", .{nm});
    }
    for (copy.skip_top) |dname| {
        var pb: [128]u8 = undefined;
        _ = linux.mkdir(sys.zfmt(&pb, target ++ "/{s}", .{dname}), 0o755);
    }
    _ = linux.chmod(target ++ "/tmp", 0o1777);

    // ---------------------------------------------------------------- configure
    step("Setting up the computer");
    configure(host, user, full, hash, layout, fs_uuid) catch return failed("writing settings failed");
    setTimeZone(tz);
    if (swap_gb > 0) {
        if (swap.create(target ++ "/swapfile", @as(u64, swap_gb) << 30)) {
            sys.print("  swap file: {d} GB\n", .{swap_gb});
        } else sys.out("  swap file: could not be made (skipped)\n");
    }

    // ---------------------------------------------------------------- boot
    step("Making it bootable");
    const espdir = target ++ "/boot/efi";
    sys.mkdirs(espdir, 0o755);
    rc = linux.mount(p1, espdir, "vfat", 0, @intFromPtr("umask=0077"));
    if (!sys.ok(rc)) return failed("cannot mount the EFI partition");
    sys.mkdirs(espdir ++ "/EFI/ZIGOS", 0o755);
    if (!copyFile(sys.z(&kb, o.kernel), espdir ++ "/EFI/ZIGOS/ZIGOS.EFI")) {
        _ = linux.umount2(espdir, 0);
        return failed("copying the kernel to the EFI partition failed");
    }

    // A "Zig OS" boot entry on this PC, plus the standard EFI/BOOT loader so the drive also
    // starts in any other PC it is moved to (Wolf, 2026-12-20). Entries of other systems and
    // other drives are never touched; only stale entries that point at this drive's old
    // partitions (erased now) and extra firmware-made ones for our own EFI partition go.
    var pu: [40]u8 = undefined;
    const partuuid = gpt.fmtGuid(layout.root.guid, &pu);
    var optb: [160]u8 = undefined;
    const options_k = std.fmt.bufPrint(&optb, "root=PARTUUID={s} rootfstype=ext4 rootwait rw", .{partuuid}) catch "";
    // universal: shim -> GRUB reads its own config; it gets no options
    const options = if (bios.available()) "" else options_k;
    var entry: ?u16 = null;
    if (has_efi and efi.mountVars()) {
        efi.removeStale(old_guids[0..nold], &log);
        entry = efi.addEntry(1, layout.esp, loader_path, options);
        if (entry) |num| {
            efi.removeOthersOnEsp(layout.esp.guid, num, &log);
            sys.print("  UEFI boot entry Boot{X:0>4} \"Zig OS\" added, first in boot order\n", .{num});
        } else sys.out("  could not add a UEFI boot entry; the fallback loader will be used\n");
    }
    const fallback = true;
    if (fallback) {
        sys.mkdirs(espdir ++ "/EFI/BOOT", 0o755);
        if (!copyFile(sys.z(&kb, o.kernel), espdir ++ "/EFI/BOOT/BOOTX64.EFI")) {
            _ = linux.umount2(espdir, 0);
            return failed("copying the kernel to the EFI partition failed");
        }
    }
    if (bios.available()) {
        sys.out(if (bios.install(espdir, fallback)) "  old-style BIOS start: extlinux installed\n" else "  could not set up old-style BIOS start (UEFI start still works)\n");
    }
    linux.sync();
    _ = linux.umount2(espdir, 0);
    sys.out("  loader: EFI/ZIGOS/ZIGOS.EFI (+ EFI/BOOT/BOOTX64.EFI so the drive starts in other PCs too)\n");

    linux.sync();
    sys.out("\n\x1b[1;32mZig OS is installed.\x1b[0m Remove the USB stick and type: reboot\n");
    return 0;
}

pub fn copyFile(src: [*:0]const u8, dst: [*:0]const u8) bool {
    const s = sys.open(src, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0) orelse return false;
    defer _ = linux.close(s);
    const d = sys.open(dst, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true }, 0o644) orelse return false;
    defer _ = linux.close(d);
    var buf: [65536]u8 = undefined;
    while (true) {
        const rc = linux.read(s, &buf, buf.len);
        if (!sys.ok(rc)) return false;
        if (rc == 0) break;
        sys.writeAll(d, buf[0..rc]);
    }
    return sys.ok(linux.fsync(d));
}

fn configure(host: []const u8, user: []const u8, full: []const u8, hash: []const u8, layout: gpt.Layout, fs_uuid: []const u8) !void {
    var b: [1024]u8 = undefined;
    sys.mkdirs(target ++ "/etc/zigos", 0o755);
    if (!sys.writeFileAtomic(target ++ "/etc/hostname", try std.fmt.bufPrint(&b, "{s}\n", .{host}), 0o644)) return error.Io;
    if (!sys.writeFileAtomic(target ++ "/etc/hosts", try std.fmt.bufPrint(&b, "127.0.0.1\tlocalhost\n127.0.1.1\t{s}\n::1\tlocalhost\n", .{host}), 0o644)) return error.Io;

    var pu: [40]u8 = undefined;
    var eu: [40]u8 = undefined;
    const fstab = try std.fmt.bufPrint(&b,
        \\# Zig OS. The kernel mounts / itself (root=PARTUUID=... on its command line).
        \\# <device>                                 <dir>      <type> <options>          <dump> <pass>
        \\UUID={s} /          ext4   rw,noatime         0 1
        \\PARTUUID={s} /boot/efi  vfat   umask=0077,noauto  0 2
        \\
    , .{ fs_uuid, gpt.fmtGuid(layout.esp.guid, &eu) });
    _ = &pu;
    if (!sys.writeFileAtomic(target ++ "/etc/fstab", fstab, 0o644)) return error.Io;

    // Accounts: system ones, then the person's account (admin, optional password).
    acct.ensureBase(target);
    _ = acct.deleteUser(target, user);
    _ = acct.addUser(target, user, full, hash, true) catch return error.Io;
    if (!acct.setSessionUser(target, user)) return error.Io;
    sys.print("  account {s} (admin, {s})\n", .{ user, if (hash.len == 0) "no password, starts automatically" else "password set" });

    // zoo/sudo must be setuid root (tar or cpio may have dropped the bit).
    for ([_][*:0]const u8{ target ++ "/usr/bin/zoo", target ++ "/bin/zoo" }) |p| {
        if (sys.exists(p)) {
            _ = sys.lchown(p, 0, 0);
            _ = linux.chmod(p, 0o4755);
        }
    }
    _ = linux.chmod(target ++ "/etc/shadow", 0o600);

    const now = std.time.timestamp();
    if (!sys.writeFileAtomic(target ++ "/etc/zigos/installed", try std.fmt.bufPrint(&b, "installed={d}\nroot_partuuid={s}\n", .{ now, gpt.fmtGuid(layout.root.guid, &pu) }), 0o644)) return error.Io;
    @import("update.zig").copyVersion();
    // The live system's "live" marker must not survive.
    _ = linux.unlink(target ++ "/etc/zigos/live");
    sys.print("  computer name {s}\n", .{host});
}

// ---------------------------------------------------------------- time zone

const Zone = struct { label: []const u8, name: []const u8 };
const zones = [_]Zone{
    .{ .label = "US Eastern (New York, Miami)", .name = "America/New_York" },
    .{ .label = "US Central (Chicago, Dallas)", .name = "America/Chicago" },
    .{ .label = "US Mountain (Denver)", .name = "America/Denver" },
    .{ .label = "US Arizona (Phoenix)", .name = "America/Phoenix" },
    .{ .label = "US Pacific (Los Angeles, Seattle)", .name = "America/Los_Angeles" },
    .{ .label = "US Alaska (Anchorage)", .name = "America/Anchorage" },
    .{ .label = "US Hawaii (Honolulu)", .name = "Pacific/Honolulu" },
    .{ .label = "Canada Atlantic (Halifax)", .name = "America/Halifax" },
    .{ .label = "Mexico City", .name = "America/Mexico_City" },
    .{ .label = "UK and Ireland (London)", .name = "Europe/London" },
    .{ .label = "Central Europe (Berlin, Paris, Rome)", .name = "Europe/Berlin" },
    .{ .label = "Eastern Europe (Athens, Kyiv)", .name = "Europe/Athens" },
    .{ .label = "India (Kolkata)", .name = "Asia/Kolkata" },
    .{ .label = "China, Philippines (Shanghai, Manila)", .name = "Asia/Shanghai" },
    .{ .label = "Japan (Tokyo)", .name = "Asia/Tokyo" },
    .{ .label = "Australia East (Sydney)", .name = "Australia/Sydney" },
    .{ .label = "UTC (no time zone)", .name = "UTC" },
};

var tz_buf: [64]u8 = undefined;

fn zoneExists(name: []const u8) bool {
    if (name.len == 0 or name.len > 60 or std.mem.indexOf(u8, name, "..") != null) return false;
    var pb: [128]u8 = undefined;
    return sys.exists(sys.zfmt(&pb, "/usr/share/zoneinfo/{s}", .{name}));
}

/// The live system's zone (set in Settings > Date & time), if any.
fn currentZone(buf: []u8) ?[]const u8 {
    const t = std.posix.readlink("/etc/localtime", buf) catch return null;
    const i = std.mem.indexOf(u8, t, "zoneinfo/") orelse return null;
    return t[i + 9 ..];
}

fn askTimeZone() []const u8 {
    sys.out("\nTime zone (the clock uses it):\n");
    var cb: [128]u8 = undefined;
    const cur = currentZone(&cb);
    var def: usize = 2; // US Central
    for (zones, 0..) |z, k| {
        sys.print("  {d: >2}) {s}\n", .{ k + 1, z.label });
        if (cur) |c| if (std.mem.eql(u8, c, z.name)) {
            def = k + 1;
        };
    }
    sys.out("  or type a zone name, like Europe/Madrid or America/Toronto\n");
    var db: [8]u8 = undefined;
    const d = std.fmt.bufPrint(&db, "{d}", .{def}) catch "2";
    while (true) {
        var ab: [64]u8 = undefined;
        const a = std.mem.trim(u8, tty.ask("Time zone (number or name)", d, &ab), " ");
        if (std.fmt.parseInt(usize, a, 10)) |k| {
            if (k >= 1 and k <= zones.len) return zones[k - 1].name;
        } else |_| {
            if (zoneExists(a)) {
                @memcpy(tz_buf[0..a.len], a);
                return tz_buf[0..a.len];
            }
        }
        sys.out("  Pick a number from the list, or a name like Europe/Madrid.\n");
    }
}

fn setTimeZone(name: []const u8) void {
    var pb: [128]u8 = undefined;
    const tgt = sys.zfmt(&pb, "/usr/share/zoneinfo/{s}", .{name});
    _ = linux.unlink(target ++ "/etc/localtime");
    if (!sys.ok(linux.symlink(tgt, target ++ "/etc/localtime"))) sys.out("  could not set the time zone (change it later in Settings > Date & time)\n");
    var b: [80]u8 = undefined;
    _ = sys.writeFileAtomic(target ++ "/etc/timezone", std.fmt.bufPrint(&b, "{s}\n", .{name}) catch return, 0o644);
    sys.print("  time zone {s}\n", .{name});
}
