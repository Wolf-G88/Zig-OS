//! PID 1. Mounts the kernel filesystems, names the machine, then keeps a shell
//! alive on the console and reaps orphaned processes forever.
const std = @import("std");
const sys = @import("sys.zig");
const linux = sys.linux;

const Mount = struct { src: [*:0]const u8, dir: [*:0]const u8, fs: [*:0]const u8, flags: u32 = 0, data: ?[*:0]const u8 = null };

const MS = linux.MS;
const mounts = [_]Mount{
    .{ .src = "proc", .dir = "/proc", .fs = "proc", .flags = MS.NOSUID | MS.NODEV | MS.NOEXEC },
    .{ .src = "sysfs", .dir = "/sys", .fs = "sysfs", .flags = MS.NOSUID | MS.NODEV | MS.NOEXEC },
    .{ .src = "devtmpfs", .dir = "/dev", .fs = "devtmpfs", .flags = MS.NOSUID, .data = "mode=0755" },
    .{ .src = "devpts", .dir = "/dev/pts", .fs = "devpts", .flags = MS.NOSUID | MS.NOEXEC, .data = "gid=5,mode=0620,ptmxmode=0666" },
    .{ .src = "tmpfs", .dir = "/dev/shm", .fs = "tmpfs", .flags = MS.NOSUID | MS.NODEV, .data = "mode=1777" },
    .{ .src = "tmpfs", .dir = "/run", .fs = "tmpfs", .flags = MS.NOSUID | MS.NODEV, .data = "mode=0755" },
    .{ .src = "tmpfs", .dir = "/tmp", .fs = "tmpfs", .flags = MS.NOSUID | MS.NODEV, .data = "mode=1777" },
    .{ .src = "cgroup2", .dir = "/sys/fs/cgroup", .fs = "cgroup2", .flags = MS.NOSUID | MS.NODEV | MS.NOEXEC },
};

const base_env = [_][*:0]const u8{
    "HOME=/root",
    "PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin",
    "TERM=linux",
    "SHELL=/bin/sh",
    "USER=root",
    "LANG=C.UTF-8",
};

/// Base environment plus any WLR_*/ZIGOS_* settings passed on the kernel command line.
var env_buf: [48:null]?[*:0]const u8 = [_:null]?[*:0]const u8{null} ** 48;
var envp: [*:null]const ?[*:0]const u8 = undefined;
fn buildEnv() void {
    var n: usize = 0;
    for (base_env) |e| {
        env_buf[n] = e;
        n += 1;
    }
    for (std.os.environ) |e| {
        const s = std.mem.span(e);
        if (n < 47 and (std.mem.startsWith(u8, s, "WLR_") or std.mem.startsWith(u8, s, "ZIGOS_"))) {
            env_buf[n] = e;
            n += 1;
        }
    }
    envp = &env_buf;
}

pub fn run() noreturn {
    buildEnv();
    for (mounts) |m| {
        sys.mkdirP(m.dir, 0o755);
        const rc = linux.mount(m.src, m.dir, m.fs, m.flags, if (m.data) |d| @intFromPtr(d) else 0);
        if (!sys.ok(rc) and sys.errno(rc) != .BUSY)
            sys.eprint("init: mount {s} failed: {s}\n", .{ std.mem.span(m.dir), @tagName(sys.errno(rc)) });
    }
    // Installed universal system: this is the initramfs. Load the disk drivers, find the
    // Zig OS partition and continue from it.
    if (inInitramfs() and cmdlineHas("root=")) {
        switchRoot();
        // only back here when the disk was not found or could not be opened
        rescue();
    }
    var hb: [64]u8 = undefined;
    const host_file = sys.readFile("/etc/hostname", &hb) orelse "zigos";
    const host = std.mem.trim(u8, host_file, " \n");
    _ = linux.syscall2(.sethostname, @intFromPtr(host.ptr), host.len);

    // Hand Ctrl-Alt-Del to us as SIGINT instead of an instant hard reset.
    _ = linux.reboot(.MAGIC1, .MAGIC2, .CAD_OFF, null);

    var ut: linux.utsname = undefined;
    _ = linux.uname(&ut);
    sys.print("\n\x1b[1;36mZig OS\x1b[0m  (kernel {s}, init + shell written in Zig)\n\n", .{std.mem.sliceTo(&ut.release, 0)});

    runRc();
    var shell_pid: linux.pid_t = spawnShell("/dev/console");
    var tty2_pid: linux.pid_t = spawnShell("/dev/tty2");
    while (true) {
        var status: u32 = 0;
        const rc = linux.wait4(-1, &status, 0, null);
        if (!sys.ok(rc)) {
            if (sys.errno(rc) == .CHILD) {
                sys.sleepMs(500);
                shell_pid = spawnShell("/dev/console");
            }
            continue;
        }
        const pid: linux.pid_t = @intCast(rc);
        if (pid == shell_pid) {
            sys.sleepMs(300);
            shell_pid = spawnShell("/dev/console");
        } else if (pid == tty2_pid) {
            sys.sleepMs(300);
            tty2_pid = spawnShell("/dev/tty2");
        }
    }
}

fn spawnShell(tty: [*:0]const u8) linux.pid_t {
    const rc = linux.fork();
    if (!sys.ok(rc)) return -1;
    if (rc != 0) return @intCast(rc);

    // Child: new session with the console as its controlling terminal.
    _ = linux.setsid();
    const fd = sys.open(tty, .{ .ACCMODE = .RDWR }, 0) orelse linux.exit(1);
    _ = linux.ioctl(fd, linux.T.IOCSCTTY, 1);
    _ = linux.dup2(fd, 0);
    _ = linux.dup2(fd, 1);
    _ = linux.dup2(fd, 2);
    if (fd > 2) _ = linux.close(fd);
    _ = linux.chdir("/root");

    // Installed system with an account: the console shell runs as that person
    // (asks the password first if the account has one). Live ISO: root shell.
    var st: linux.Stat = undefined;
    if (sys.ok(linux.stat("/etc/zigos/user", &st)) and sys.ok(linux.stat("/usr/sbin/zlogin-session", &st))) {
        const largv = [_:null]?[*:0]const u8{ "zlogin-session", "--console", "/bin/sh" };
        _ = linux.execve("/usr/sbin/zlogin-session", &largv, envp);
    }
    const argv = [_:null]?[*:0]const u8{"-sh"};
    _ = linux.execve("/bin/sh", &argv, envp);
    sys.err("init: cannot run /bin/sh\n");
    linux.exit(127);
}

/// Run /etc/rc, then every /etc/rc.d/*.sh in name order (zigbox shell scripts).
fn runRc() void {
    runScript("/etc/rc");
    const tools = @import("tools.zig");
    var it = tools.DirIter.open("/etc/rc.d") orelse return;
    defer it.close();
    var names: [64][64]u8 = undefined;
    var lens: [64]usize = undefined;
    var n: usize = 0;
    while (it.next()) |e| {
        if (!std.mem.endsWith(u8, e.name, ".sh") or n >= 64 or e.name.len > 60) continue;
        @memcpy(names[n][0..e.name.len], e.name);
        lens[n] = e.name.len;
        n += 1;
    }
    var i: usize = 1;
    while (i < n) : (i += 1) {
        var j = i;
        while (j > 0 and std.mem.lessThan(u8, names[j][0..lens[j]], names[j - 1][0..lens[j - 1]])) : (j -= 1) {
            std.mem.swap([64]u8, &names[j], &names[j - 1]);
            std.mem.swap(usize, &lens[j], &lens[j - 1]);
        }
    }
    for (0..n) |k| {
        var pb: [96]u8 = undefined;
        const path = std.fmt.bufPrintZ(&pb, "/etc/rc.d/{s}", .{names[k][0..lens[k]]}) catch continue;
        runScript(path.ptr);
    }
}

fn runScript(path: [*:0]const u8) void {
    var st: linux.Stat = undefined;
    if (!sys.ok(linux.stat(path, &st))) return;
    const rc = linux.fork();
    if (!sys.ok(rc)) return;
    if (rc == 0) {
        // boot scripts always run in zigbox's own shell (bash may not be there yet)
        const argv = [_:null]?[*:0]const u8{ "zigbox", "sh", path };
        _ = linux.execve("/bin/zigbox", &argv, envp);
        linux.exit(127);
    }
    var status: u32 = 0;
    _ = linux.wait4(@intCast(rc), &status, 0, null);
}

fn cmdlineHas(needle: []const u8) bool {
    var b: [1024]u8 = undefined;
    const t = sys.readFile("/proc/cmdline", &b) orelse return false;
    return std.mem.indexOf(u8, t, needle) != null;
}

/// True only while / is the in-memory initramfs (ramfs/tmpfs), never on a disk root,
/// so the cleanup in switchRoot can never touch an installed system.
fn inInitramfs() bool {
    var sf: [120]u8 align(8) = undefined; // struct statfs; f_type is the first 8 bytes
    const rc = linux.syscall2(.statfs, @intFromPtr("/"), @intFromPtr(&sf));
    if (!sys.ok(rc)) return false;
    const t = std.mem.readInt(u64, sf[0..8], .little);
    return t == 0x858458f6 or t == 0x01021994;
}

/// Find the partition named zigos-root (GPT name, set by the installer).
fn findRoot(buf: []u8) ?[*:0]const u8 {
    var it = @import("tools.zig").DirIter.open("/sys/class/block") orelse return null;
    defer it.close();
    while (it.next()) |e| {
        if (e.name[0] == '.') continue;
        var pb: [128]u8 = undefined;
        const p = std.fmt.bufPrintZ(&pb, "/sys/class/block/{s}/uevent", .{e.name}) catch continue;
        var ub: [512]u8 = undefined;
        const t = sys.readFile(p, &ub) orelse continue;
        if (std.mem.indexOf(u8, t, "PARTNAME=zigos-root\n") == null) continue;
        return (std.fmt.bufPrintZ(buf, "/dev/{s}", .{e.name}) catch continue).ptr;
    }
    return null;
}

const storage_mods = [_][]const u8{
    "vmd",           "nvme",          "ahci",     "ata_piix",    "ata_generic",   "pata_acpi",
    "sdhci_pci",     "sdhci_acpi",    "mmc_block", "rtsx_pci_sdmmc", "rtsx_usb_sdmmc", "cqhci",
    "ufshcd_pci",    "usb_storage",   "uas",      "xhci_pci",    "ehci_pci",      "ohci_pci",
    "uhci_hcd",      "virtio_blk",    "virtio_scsi", "megaraid_sas", "hv_storvsc", "vmw_pvscsi",
};

/// The installed system's disk was not found: say why in plain words and give a shell.
/// Never falls through to the live start-up scripts.
fn rescue() noreturn {
    sys.err("\n\x1b[1;31mZig OS could not find its drive (the partition named zigos-root).\x1b[0m\n\n");
    sys.err("What usually fixes it:\n");
    sys.err("  1. Turn the computer off and on once (some drives wake up slowly).\n");
    sys.err("  2. In the computer's setup screen (BIOS/UEFI), set the storage / SATA mode to AHCI\n");
    sys.err("     instead of RAID or Intel RST, then start again.\n");
    sys.err("  3. If the drive was moved from another computer, check its cable or adapter.\n");
    sys.err("  4. Start from the Zig OS USB stick and choose \"Repair or update Zig OS\" in the\n");
    sys.err("     menu. Your files are kept.\n\n");
    sys.err("Disks this computer sees:\n");
    var it = @import("tools.zig").DirIter.open("/sys/class/block");
    if (it) |*d| {
        defer d.close();
        while (d.next()) |e| {
            if (e.name[0] == '.' or std.mem.startsWith(u8, e.name, "loop") or std.mem.startsWith(u8, e.name, "ram")) continue;
            sys.eprint("  {s}\n", .{e.name});
        }
    }
    sys.err("\nType reboot to restart, or poweroff to turn the computer off.\n");
    while (true) {
        const pid = spawnRescueShell();
        var status: u32 = 0;
        while (true) {
            const rc = linux.wait4(-1, &status, 0, null);
            if (!sys.ok(rc)) break;
            if (@as(linux.pid_t, @intCast(rc)) == pid) break;
        }
        sys.sleepMs(300);
    }
}

fn spawnRescueShell() linux.pid_t {
    const rc = linux.fork();
    if (!sys.ok(rc)) return -1;
    if (rc != 0) return @intCast(rc);
    _ = linux.setsid();
    const fd = sys.open("/dev/console", .{ .ACCMODE = .RDWR }, 0) orelse linux.exit(1);
    _ = linux.ioctl(fd, linux.T.IOCSCTTY, 1);
    _ = linux.dup2(fd, 0);
    _ = linux.dup2(fd, 1);
    _ = linux.dup2(fd, 2);
    const argv = [_:null]?[*:0]const u8{"-sh"};
    _ = linux.execve("/bin/sh", &argv, envp);
    linux.exit(127);
}

fn switchRoot() void {
    const mod = @import("mod.zig");
    var db: [64]u8 = undefined;
    var dev: ?[*:0]const u8 = null;
    var tries: usize = 0;
    while (tries < 60) : (tries += 1) { // up to 30 s for slow USB/eMMC controllers
        _ = mod.coldplugOnce();
        dev = findRoot(&db);
        if (dev != null) break;
        // After 5 s, load every disk controller driver we carry, whether or not the hardware
        // announced itself (Intel VMD/RST NVMe, card readers, UFS, USB disks).
        if (tries == 10) mod.loadNames(&storage_mods);
        sys.sleepMs(500);
    }
    const d = dev orelse return;
    sys.mkdirP("/newroot", 0o755);
    const rc = linux.mount(d, "/newroot", "ext4", linux.MS.NOATIME, 0);
    if (!sys.ok(rc)) {
        sys.eprint("init: cannot mount {s}: {s}\n", .{ std.mem.span(d), @tagName(sys.errno(rc)) });
        return;
    }
    // free the initramfs memory (everything but the mount points we carry over)
    freeInitramfs("/");
    for ([_][*:0]const u8{ "/dev", "/proc", "/sys", "/run" }) |m| {
        var nb: [64]u8 = undefined;
        const to = std.fmt.bufPrintZ(&nb, "/newroot{s}", .{std.mem.span(m)}) catch continue;
        sys.mkdirP(to, 0o755);
        _ = linux.mount(m, to, null, linux.MS.MOVE, 0);
    }
    _ = linux.umount2("/tmp", linux.MNT.DETACH);
    _ = linux.chdir("/newroot");
    _ = linux.mount(".", "/", null, linux.MS.MOVE, 0);
    _ = linux.chroot(".");
    _ = linux.chdir("/");
    const argv = [_:null]?[*:0]const u8{"/sbin/init"};
    _ = linux.execve("/sbin/init", &argv, envp);
    sys.err("init: cannot start /sbin/init on the disk\n");
}

/// rm -r of the initramfs, staying on the rootfs (skips other mounts such as /newroot, /dev).
fn freeInitramfs(path: [*:0]const u8) void {
    var root_st: linux.Stat = undefined;
    if (!sys.ok(linux.stat("/", &root_st))) return;
    rmOnDev(path, root_st.dev, 0);
}

fn rmOnDev(path: [*:0]const u8, dev: u64, depth: u8) void {
    if (depth > 24) return;
    var it = @import("tools.zig").DirIter.open(path) orelse return;
    defer it.close();
    while (it.next()) |e| {
        if (std.mem.eql(u8, e.name, ".") or std.mem.eql(u8, e.name, "..")) continue;
        var b: [512]u8 = undefined;
        const sep: []const u8 = if (std.mem.eql(u8, std.mem.span(path), "/")) "" else "/";
        const child = std.fmt.bufPrintZ(&b, "{s}{s}{s}", .{ std.mem.span(path), sep, e.name }) catch continue;
        var st: linux.Stat = undefined;
        if (!sys.ok(linux.lstat(child, &st))) continue;
        if (st.dev != dev) continue; // another filesystem (mount point)
        if ((st.mode & linux.S.IFMT) == linux.S.IFDIR) {
            rmOnDev(child, dev, depth + 1);
            _ = linux.rmdir(child);
        } else _ = linux.unlink(child);
    }
}
