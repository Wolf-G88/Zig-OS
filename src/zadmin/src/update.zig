//! zigos-install --update: replace the system parts of an installed Zig OS with the
//! ones from this (newer) live USB, keeping the person's files and settings.
//!
//! Kept: /home /root /var /usr/local /opt (except the .sqfs images) /etc/passwd shadow group
//! hostname hosts fstab localtime /etc/zigos/* (account, saved Wi-Fi), swap file,
//! UEFI boot entry.
//! Replaced: every other top-level system entry (/usr /bin /sbin /lib ...),
//! /etc/rc.d, the other /etc files that come with the image, /opt/*.sqfs, kernel.
//!
//! Safety: everything new is first copied to /.zigos-update on the same partition;
//! only then is each part swapped in with an atomic rename exchange. A power cut
//! during the long copy leaves the old system untouched.
const std = @import("std");
const sys = @import("sys.zig");
const tty = @import("tty.zig");
const acct = @import("acct.zig");
const gpt = @import("gpt.zig");
const copy = @import("copy.zig");
const inst = @import("install.zig");
const linux = sys.linux;

const target = "/mnt/zigos-target";
const stage = target ++ "/.zigos-update";
const media = "/run/zigos-media/zigos";
const RENAME_EXCHANGE: u32 = 2;

/// Top-level names never replaced (person's data, runtime, settings handled apart).
const keep_top = [_][]const u8{ "etc", "opt", "home", "root", "var", "boot", "swapfile", "srv", ".zigos-update" };
/// /etc entries that belong to the person or this machine.
const keep_etc = [_][]const u8{
    "passwd",   "shadow",   "group",    "gshadow", "passwd-",  "shadow-",   "group-", "gshadow-",
    "hostname", "hosts",    "fstab",    "zigos",   "machine-id", "localtime", "timezone", "subuid",
    "subgid",   "adjtime",
};

fn inList(list: []const []const u8, name: []const u8) bool {
    for (list) |n| if (std.mem.eql(u8, n, name)) return true;
    return false;
}

fn eqlAny(name: []const u8, extra: []const []const u8) bool {
    return inList(extra, name);
}

/// Names of the entries of a directory (allocated).
fn listDir(path: [*:0]const u8, out: *std.ArrayList([]const u8)) void {
    const fd = sys.open(path, .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true }, 0) orelse return;
    defer _ = linux.close(fd);
    const Ctx = struct { out: *std.ArrayList([]const u8) };
    copy.eachEntry(fd, Ctx{ .out = out }, struct {
        fn f(c: Ctx, nm: [*:0]const u8) void {
            const d = acct.gpa.dupe(u8, std.mem.span(nm)) catch return;
            c.out.append(acct.gpa, d) catch {};
        }
    }.f);
}

/// Delete a tree (no symlink following).
pub fn rmTree(dirfd: i32, name: [*:0]const u8) void {
    const rc = linux.openat(dirfd, name, .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .NOFOLLOW = true, .CLOEXEC = true }, 0);
    if (sys.ok(rc)) {
        const fd: i32 = @intCast(rc);
        copy.eachEntry(fd, fd, struct {
            fn f(parent: i32, nm: [*:0]const u8) void {
                if (sys.errno(linux.unlinkat(parent, nm, 0)) == .ISDIR) rmTree(parent, nm);
            }
        }.f);
        _ = linux.close(fd);
        _ = linux.unlinkat(dirfd, name, linux.AT.REMOVEDIR);
    } else {
        _ = linux.unlinkat(dirfd, name, 0);
    }
}

fn readVersion(path: [*:0]const u8, buf: []u8) ?[]const u8 {
    const d = sys.readFile(path, buf) orelse return null;
    var it = std.mem.splitScalar(u8, d, '\n');
    const first = std.mem.trim(u8, it.next() orelse "", " \t\r");
    return if (first.len > 0) first else null;
}

fn dateOf(secs: i64, buf: []u8) []const u8 {
    const es = std.time.epoch.EpochSeconds{ .secs = @intCast(@max(secs, 0)) };
    const day = es.getEpochDay().calculateYearDay();
    const md = day.calculateMonthDay();
    return std.fmt.bufPrint(buf, "{d}-{d:0>2}-{d:0>2}", .{ day.year, md.month.numeric(), md.day_index + 1 }) catch "?";
}

/// The live USB's version: /etc/zigos/version, else "build of <date of /bin/zigbox>".
fn liveVersion(buf: []u8) []const u8 {
    if (readVersion("/etc/zigos/version", buf)) |v| return v;
    var st: linux.Stat = undefined;
    if (!sys.ok(linux.stat("/bin/zigbox", &st))) return "this USB's build";
    var db: [32]u8 = undefined;
    return std.fmt.bufPrint(buf, "build of {s}", .{dateOf(st.mtim.sec, &db)}) catch "this USB's build";
}

/// Write the live version into the target's /etc/zigos/version (install and update).
pub fn copyVersion() void {
    var vb: [128]u8 = undefined;
    const v = liveVersion(&vb);
    var b: [160]u8 = undefined;
    sys.mkdirs(target ++ "/etc/zigos", 0o755);
    _ = sys.writeFileAtomic(target ++ "/etc/zigos/version", std.fmt.bufPrint(&b, "{s}\n", .{v}) catch return, 0o644);
    // release tag and update address for online updates (zigos-update)
    for ([_][]const u8{ "release-tag", "update-url", "edition", "build-date", "build-id", "app-policy" }) |nm| {
        var fb: [512]u8 = undefined;
        var pb: [96]u8 = undefined;
        var tp: [128]u8 = undefined;
        // the person's own app policy stays; systems from before V1.1 get the default one
        if (std.mem.eql(u8, nm, "app-policy") and sys.exists(target ++ "/etc/zigos/app-policy")) continue;
        const d = sys.readFile(sys.zfmt(&pb, "/etc/zigos/{s}", .{nm}), &fb) orelse continue;
        _ = sys.writeFileAtomic(std.mem.span(sys.zfmt(&tp, target ++ "/etc/zigos/{s}", .{nm})), d, 0o644);
    }
}

const Found = struct { disk: inst.DiskInfo, root: gpt.Part, esp: ?gpt.Part };

fn findInstalls(out: []Found) usize {
    var disks: [16]inst.DiskInfo = undefined;
    var nd = inst.listDisks(&disks);
    var waited: usize = 0;
    while (nd == 0 and waited < 8) : (waited += 1) {
        sys.sleepMs(1000);
        nd = inst.listDisks(&disks);
    }
    var n: usize = 0;
    for (disks[0..nd]) |d| {
        var db: [64]u8 = undefined;
        var disk = gpt.Disk.open(sys.zfmt(&db, "/dev/{s}", .{d.n()}), false) orelse continue;
        defer disk.close();
        var parts: [32]gpt.Part = undefined;
        var names: [32][36]u8 = undefined;
        const np = gpt.read(&disk, &parts, &names);
        var root: ?gpt.Part = null;
        var esp: ?gpt.Part = null;
        for (parts[0..np]) |p| {
            if (std.mem.eql(u8, p.name, "zigos-root") and root == null) root = p;
            if (std.mem.eql(u8, &p.type_guid, &gpt.type_esp) and esp == null) esp = p;
        }
        if (root != null and n < out.len) {
            out[n] = .{ .disk = d, .root = root.?, .esp = esp };
            n += 1;
        }
    }
    return n;
}

fn freeBytes(path: [*:0]const u8) u64 {
    var buf: [120]u8 align(8) = undefined;
    if (!sys.ok(linux.syscall2(.statfs, @intFromPtr(path), @intFromPtr(&buf)))) return 0;
    const bsize = std.mem.readInt(u64, buf[8..16], .little);
    const bavail = std.mem.readInt(u64, buf[32..40], .little);
    return bsize * bavail;
}

/// Move everything in `from` into `into`, replacing files atomically, merging dirs.
fn mergeInto(from: []const u8, into: []const u8) void {
    var names: std.ArrayList([]const u8) = .empty;
    var fb: [512]u8 = undefined;
    listDir(sys.z(&fb, from), &names);
    for (names.items) |nm| {
        var sb: [1024]u8 = undefined;
        var tb: [1024]u8 = undefined;
        const s = std.fmt.bufPrint(&sb, "{s}/{s}", .{ from, nm }) catch continue;
        const t = std.fmt.bufPrint(&tb, "{s}/{s}", .{ into, nm }) catch continue;
        var sz: [1024]u8 = undefined;
        var tz: [1024]u8 = undefined;
        var sst: linux.Stat = undefined;
        var tst: linux.Stat = undefined;
        _ = linux.lstat(sys.z(&sz, s), &sst);
        const t_exists = sys.ok(linux.lstat(sys.z(&tz, t), &tst));
        const s_dir = sst.mode & 0o170000 == 0o040000;
        const t_dir = t_exists and tst.mode & 0o170000 == 0o040000;
        if (s_dir and t_dir) {
            mergeInto(s, t);
            continue;
        }
        if (t_dir and !s_dir) continue; // never replace a directory of theirs with a file
        _ = linux.rename(sys.z(&sz, s), sys.z(&tz, t));
    }
}

/// Add accounts and groups the new system brings (e.g. a new service group),
/// without touching existing ones.
fn mergeAccounts() void {
    inline for (.{ .{ "passwd", 0o644 }, .{ "group", 0o644 } }) |f| {
        const live = acct.Db.load("", f[0]);
        var tgt = acct.Db.load(target, f[0]);
        var sh = acct.Db.load(target, "shadow");
        var changed = false;
        for (live.lines.items) |l| {
            const name = acct.field(l, 0);
            if (name.len == 0 or tgt.find(name) != null) continue;
            tgt.add(l);
            changed = true;
            if (std.mem.eql(u8, f[0], "passwd") and sh.find(name) == null) {
                var lb: [128]u8 = undefined;
                sh.add(std.fmt.bufPrint(&lb, "{s}:!:20000:0:99999:7:::", .{name}) catch continue);
                _ = sh.save(target, "shadow", 0o600);
            }
        }
        if (changed) _ = tgt.save(target, f[0], f[1]);
    }
    acct.ensureBase(target);
}

pub fn main(kernel: []const u8) u8 {
    if (linux.getuid() != 0) {
        sys.err("zigos-install: run it as admin: zoo zigos-install --update\n");
        return 1;
    }
    sys.out("\n\x1b[1;36mUpdate Zig OS\x1b[0m\n");
    if (std.posix.getenv("ZIGOS_ONLINE_UPDATE") != null)
        sys.out("This replaces the system on this computer with the downloaded new version.\n")
    else
        sys.out("This replaces the system on this computer with the one on this USB stick.\n");
    sys.out("Files, accounts, passwords, saved Wi-Fi and settings are kept.\n");

    var kb: [256]u8 = undefined;
    const kz = sys.z(&kb, kernel);
    if (!sys.exists(kz)) {
        sys.eprint("zigos-install: the disk kernel {s} is missing from this live system.\n", .{kernel});
        return 1;
    }

    // ------------------------------------------------------------ find the install
    var found: [8]Found = undefined;
    const nf = findInstalls(&found);
    if (nf == 0) return inst.failed("no installed Zig OS found (no partition named zigos-root). Use zigos-install for a new install.");
    var pick: usize = 0;
    // clicked through the updater window (zupdater): no typed answers
    const confirmed = std.posix.getenv("ZIGOS_CONFIRMED") != null or std.posix.getenv("ZIGOS_ONLINE_UPDATE") != null;
    if (nf > 1 and !confirmed) {
        sys.out("\nInstalled Zig OS systems:\n");
        for (found[0..nf], 0..) |f, k| {
            var gb: [32]u8 = undefined;
            sys.print("  {d}) {s} ({s}, {s})\n", .{ k + 1, f.disk.n(), inst.gib(f.disk.bytes, &gb), f.disk.kind });
        }
        var ab: [16]u8 = undefined;
        const a = tty.ask("Update which one? (number)", "1", &ab);
        pick = (std.fmt.parseInt(usize, a, 10) catch 0) -% 1;
        if (pick >= nf) return inst.failed("no such number");
    }
    const f = found[pick];
    var rb: [64]u8 = undefined;
    const rootdev = inst.partDev(&rb, f.disk.n(), f.root.num);

    sys.mkdirs(target, 0o755);
    _ = linux.umount2(target, 0);
    if (!sys.ok(linux.mount(rootdev, target, "ext4", linux.MS.NOATIME, 0)))
        return inst.failed("cannot open the installed system's partition");
    defer _ = linux.umount2(target, 0);
    if (!sys.exists(target ++ "/etc/zigos/installed")) return inst.failed("that partition does not look like an installed Zig OS");

    var ovb: [128]u8 = undefined;
    var nvb: [128]u8 = undefined;
    var old_v: []const u8 = "an earlier build";
    if (readVersion(target ++ "/etc/zigos/version", &ovb)) |v| old_v = v;
    const new_v = liveVersion(&nvb);

    // What will be replaced.
    var live_top: std.ArrayList([]const u8) = .empty;
    listDir("/", &live_top);
    var repl: std.ArrayList([]const u8) = .empty;
    for (live_top.items) |nm| {
        if (inList(&keep_top, nm) or inList(&copy.skip_top, nm)) continue;
        repl.append(acct.gpa, nm) catch {};
    }
    var live_etc: std.ArrayList([]const u8) = .empty;
    listDir("/etc", &live_etc);
    var etc_repl: std.ArrayList([]const u8) = .empty;
    for (live_etc.items) |nm| {
        if (inList(&keep_etc, nm)) continue;
        etc_repl.append(acct.gpa, nm) catch {};
    }

    var ub: [64]u8 = undefined;
    var gb: [32]u8 = undefined;
    sys.out("\n\x1b[1mSummary\x1b[0m\n");
    sys.print("  Computer disk: /dev/{s} ({s}, {s})\n", .{ f.disk.n(), inst.gib(f.disk.bytes, &gb), f.disk.kind });
    sys.print("  Updating from: {s}\n  Updating to:   {s}\n", .{ old_v, new_v });
    sys.out("  Replaced:      system programs (");
    for (repl.items, 0..) |nm, k| sys.print("{s}/{s}", .{ if (k > 0) ", " else "", nm });
    sys.out("), /etc/rc.d, system settings files, Firefox/WebKit images, kernel\n");
    sys.print("  Kept:          /home, accounts and passwords (desktop user: {s}), computer name,\n", .{acct.sessionUser(target, &ub) orelse "?"});
    sys.out("                 saved Wi-Fi, /root, /var, /usr/local, swap file, boot entry\n");

    // Space: new system copy + .sqfs images, plus 10 %.
    var need = copy.Stats{};
    copy.only_top = repl.items;
    copy.n_skip_paths = 0;
    copy.measure("/", &need);
    copy.only_top = etc_repl.items;
    copy.measure("/etc", &need);
    copy.only_top = null;
    const files_total = need.total; // what the progress line counts
    for ([_][]const u8{ "firefox", "webkit" }) |nm| {
        var pb: [128]u8 = undefined;
        var st: linux.Stat = undefined;
        if (sys.ok(linux.stat(sys.zfmt(&pb, media ++ "/{s}.sqfs", .{nm}), &st))) need.total += @intCast(st.size);
    }
    const free = freeBytes(target);
    sys.print("  Space needed:  {d} MB (free: {d} MB)\n", .{ need.total * 11 / 10 >> 20, free >> 20 });
    if (free < need.total * 11 / 10) return inst.failed("not enough free space on the computer's disk for a safe update");

    // online updates (zigos-update install) were already confirmed with a click
    const online = std.posix.getenv("ZIGOS_ONLINE_UPDATE") != null;
    var cb: [32]u8 = undefined;
    if (!confirmed) sys.out("\nType UPDATE (capitals) to update, anything else cancels: ");
    const conf = if (confirmed) "UPDATE" else std.mem.trim(u8, tty.readLine(&cb) orelse "", " \t");
    if (!std.mem.eql(u8, conf, "UPDATE")) {
        sys.out("Cancelled. Nothing was changed.\n");
        return 1;
    }

    // ------------------------------------------------------------ stage
    inst.step("Copying the new system (the old one stays in place until this is done)");
    rmTree(linux.AT.FDCWD, stage);
    sys.mkdirs(stage ++ "/sys", 0o755);
    sys.mkdirs(stage ++ "/etc", 0o755);
    sys.mkdirs(stage ++ "/opt", 0o755);
    var st = copy.Stats{ .total = files_total };
    copy.only_top = repl.items;
    _ = copy.copyTreeKeep("/", stage ++ "/sys", &st);
    copy.only_top = etc_repl.items;
    _ = copy.copyTreeKeep("/etc", stage ++ "/etc", &st);
    copy.only_top = null;
    st.bytes = st.total;
    st.last_pct = 999;
    sys.print("\r  copying system: 100%  ({d} of {d} MB)   \n", .{ st.total >> 20, st.total >> 20 });
    var have_sq = [2]bool{ false, false };
    for ([_][]const u8{ "firefox", "webkit" }, 0..) |nm, k| {
        var from: [128]u8 = undefined;
        var to: [128]u8 = undefined;
        const fz = sys.zfmt(&from, media ++ "/{s}.sqfs", .{nm});
        if (!sys.exists(fz)) continue;
        sys.print("  copying {s}.sqfs...\n", .{nm});
        if (!inst.copyFile(fz, sys.zfmt(&to, stage ++ "/opt/{s}.sqfs", .{nm}))) {
            rmTree(linux.AT.FDCWD, stage);
            return inst.failed("copying the Firefox/WebKit image failed (old system unchanged)");
        }
        have_sq[k] = true;
    }
    if (st.errors > 0) {
        rmTree(linux.AT.FDCWD, stage);
        return inst.failed("some files could not be copied (old system unchanged)");
    }
    linux.sync();

    // ------------------------------------------------------------ swap in
    var ust: linux.Stat = undefined;
    inst.step("Switching to the new system");
    for (repl.items) |nm| {
        var a: [256]u8 = undefined;
        var b: [256]u8 = undefined;
        const s = sys.zfmt(&a, stage ++ "/sys/{s}", .{nm});
        const t = sys.zfmt(&b, target ++ "/{s}", .{nm});
        var tst: linux.Stat = undefined;
        if (sys.ok(linux.lstat(t, &tst))) {
            if (!sys.ok(linux.renameat2(linux.AT.FDCWD, s, linux.AT.FDCWD, t, RENAME_EXCHANGE)))
                sys.print("  could not swap /{s}\n", .{nm});
        } else _ = linux.rename(s, t);
    }
    // Programs people installed themselves (sh install.sh) live in /usr/local. The image has
    // none, so bring the old one back; if it ever has one, the person's still wins.
    if (sys.ok(linux.lstat(stage ++ "/sys/usr/local", &ust))) {
        if (!sys.ok(linux.rename(stage ++ "/sys/usr/local", target ++ "/usr/local")) and
            !sys.ok(linux.renameat2(linux.AT.FDCWD, stage ++ "/sys/usr/local", linux.AT.FDCWD, target ++ "/usr/local", RENAME_EXCHANGE)))
            sys.out("  could not keep /usr/local\n");
    }
    // /etc/rc.d as a whole (so removed boot scripts go away), the rest file by file.
    var rcs: linux.Stat = undefined;
    if (sys.ok(linux.lstat(stage ++ "/etc/rc.d", &rcs))) {
        if (sys.exists(target ++ "/etc/rc.d"))
            _ = linux.renameat2(linux.AT.FDCWD, stage ++ "/etc/rc.d", linux.AT.FDCWD, target ++ "/etc/rc.d", RENAME_EXCHANGE)
        else
            _ = linux.rename(stage ++ "/etc/rc.d", target ++ "/etc/rc.d");
        rmTree(linux.AT.FDCWD, stage ++ "/etc/rc.d");
    }
    mergeInto(stage ++ "/etc", target ++ "/etc");
    sys.mkdirs(target ++ "/opt", 0o755);
    for ([_][]const u8{ "firefox", "webkit" }, 0..) |nm, k| {
        if (!have_sq[k]) continue;
        var a: [128]u8 = undefined;
        var b: [128]u8 = undefined;
        var c: [128]u8 = undefined;
        _ = linux.rename(sys.zfmt(&a, stage ++ "/opt/{s}.sqfs", .{nm}), sys.zfmt(&b, target ++ "/opt/{s}.sqfs", .{nm}));
        _ = linux.mkdir(sys.zfmt(&c, target ++ "/opt/{s}", .{nm}), 0o755);
    }
    mergeAccounts();
    for ([_][*:0]const u8{ target ++ "/usr/bin/zoo", target ++ "/bin/zoo" }) |p| {
        if (sys.exists(p)) {
            _ = sys.lchown(p, 0, 0);
            _ = linux.chmod(p, 0o4755);
        }
    }
    // the new library list does not know the libraries of the person's own programs
    if (sys.exists(target ++ "/usr/local/lib"))
        _ = sys.run(&.{ "/usr/sbin/ldconfig.real", "-r", target }, true);
    copyVersion();
    linux.sync();
    sys.out("  system programs and settings updated\n");

    // ------------------------------------------------------------ kernel
    inst.step("Updating the kernel");
    if (f.esp) |esp| {
        var eb: [64]u8 = undefined;
        const espdev = inst.partDev(&eb, f.disk.n(), esp.num);
        const espdir = "/run/zigos-esp";
        sys.mkdirs(espdir, 0o755);
        if (sys.ok(linux.mount(espdev, espdir, "vfat", 0, @intFromPtr("umask=0077")))) {
            sys.mkdirs(espdir ++ "/EFI/ZIGOS", 0o755);
            var ok_k = inst.copyFile(kz, espdir ++ "/EFI/ZIGOS/ZIGOS.NEW");
            if (ok_k) {
                // Keep the previous kernel as ZIGOS-PREV.EFI.
                _ = linux.rename(espdir ++ "/EFI/ZIGOS/ZIGOS.EFI", espdir ++ "/EFI/ZIGOS/ZIGOS-PREV.EFI");
                ok_k = sys.ok(linux.rename(espdir ++ "/EFI/ZIGOS/ZIGOS.NEW", espdir ++ "/EFI/ZIGOS/ZIGOS.EFI"));
            }
            // Universal edition: keep the EFI/BOOT loader (the drive must start in other PCs
            // too); drop extra entries the firmware made for our own EFI partition.
            const bios = @import("bios.zig");
            const efi = @import("efi.zig");
            const bootentry = @import("bootentry.zig");
            var zig_entry: ?u16 = null;
            var fallback = true;
            var grub_copy = true;
            if (bios.available() and efi.available() and efi.mountVars()) {
                zig_entry = efi.findZigEntry(esp.guid);
                // zadmin boot-entry took the backup loader away on this PC: don't bring it back
                if (zig_entry != null and bootentry.hidesFallback(f.disk.n(), esp.guid)) {
                    fallback = sys.exists(espdir ++ "/EFI/BOOT/BOOTX64.EFI");
                    grub_copy = sys.exists(espdir ++ "/EFI/BOOT/grubx64.efi");
                }
                // a BIOS reset can wipe the entry
                if (zig_entry == null and ok_k) {
                    zig_entry = efi.addEntry(esp.num, esp, inst.loader_path, "");
                    if (zig_entry != null) sys.out("  \"Zig OS\" boot entry was missing; added again\n");
                }
            }
            if (ok_k and !bios.available()) {
                sys.mkdirs(espdir ++ "/EFI/BOOT", 0o755);
                if (inst.copyFile(kz, espdir ++ "/EFI/BOOT/BOOTX64.NEW"))
                    _ = linux.rename(espdir ++ "/EFI/BOOT/BOOTX64.NEW", espdir ++ "/EFI/BOOT/BOOTX64.EFI");
            }
            if (ok_k and bios.available()) _ = bios.install(espdir, fallback);
            if (!grub_copy) _ = linux.unlink(espdir ++ "/EFI/BOOT/grubx64.efi");
            if (ok_k) if (zig_entry) |num| efi.removeOthersOnEsp(esp.guid, num, &logOut);
            linux.sync();
            _ = linux.umount2(espdir, 0);
            sys.out(if (ok_k) "  kernel updated (previous one kept as EFI/ZIGOS/ZIGOS-PREV.EFI)\n" else "  kernel could NOT be updated; the old kernel is still used\n");
        } else sys.out("  could not open the EFI partition; the old kernel is still used\n");
    } else sys.out("  no EFI partition found; the old kernel is still used\n");

    // ------------------------------------------------------------ clean up
    inst.step("Cleaning up");
    rmTree(linux.AT.FDCWD, stage);
    linux.sync();
    if (!online) sys.print("\n\x1b[1;32mZig OS is updated\x1b[0m ({s} -> {s}). Remove the USB stick and type: reboot\n", .{ old_v, new_v });
    return 0;
}

fn logOut(t: []const u8) void {
    sys.out(t);
}
