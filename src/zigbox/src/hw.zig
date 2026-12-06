//! Hardware bring-up tools: lspci, lsusb, and `report`, which writes a full
//! hardware report to the boot USB stick (or SD card) so it can be read on
//! another computer. `report` never touches the internal eMMC (mmcblk0).
const std = @import("std");
const sys = @import("sys.zig");
const tools = @import("tools.zig");
const linux = sys.linux;

const Args = []const [*:0]const u8;

fn readTrim(path: []const u8, buf: []u8) []const u8 {
    var pb: [512]u8 = undefined;
    const data = sys.readFile(sys.z(&pb, path), buf) orelse return "";
    return std.mem.trim(u8, data, " \n\t");
}

fn linkBase(path: []const u8, buf: []u8) []const u8 {
    var pb: [512]u8 = undefined;
    const rc = linux.readlink(sys.z(&pb, path), buf.ptr, buf.len);
    if (!sys.ok(rc)) return "-";
    return std.fs.path.basename(buf[0..rc]);
}

fn forEachDir(dir: [*:0]const u8, comptime f: fn ([]const u8) void) void {
    var it = tools.DirIter.open(dir) orelse return;
    defer it.close();
    var names: [256][64]u8 = undefined;
    var lens: [256]usize = undefined;
    var n: usize = 0;
    while (it.next()) |e| {
        if (e.name[0] == '.' or n >= names.len) continue;
        const l = @min(e.name.len, 64);
        @memcpy(names[n][0..l], e.name[0..l]);
        lens[n] = l;
        n += 1;
    }
    // Simple insertion sort so output is stable.
    var i: usize = 1;
    while (i < n) : (i += 1) {
        var j = i;
        while (j > 0 and std.mem.lessThan(u8, names[j][0..lens[j]], names[j - 1][0..lens[j - 1]])) : (j -= 1) {
            std.mem.swap([64]u8, &names[j], &names[j - 1]);
            std.mem.swap(usize, &lens[j], &lens[j - 1]);
        }
    }
    for (0..n) |k| f(names[k][0..lens[k]]);
}

fn pciOne(name: []const u8) void {
    var p: [256]u8 = undefined;
    var b1: [32]u8 = undefined;
    var b2: [32]u8 = undefined;
    var b3: [32]u8 = undefined;
    var b4: [128]u8 = undefined;
    const base = "/sys/bus/pci/devices/";
    const class = readTrim(std.fmt.bufPrint(&p, "{s}{s}/class", .{ base, name }) catch return, &b1);
    const ven = readTrim(std.fmt.bufPrint(&p, "{s}{s}/vendor", .{ base, name }) catch return, &b2);
    const dev = readTrim(std.fmt.bufPrint(&p, "{s}{s}/device", .{ base, name }) catch return, &b3);
    const drv = linkBase(std.fmt.bufPrint(&p, "{s}{s}/driver", .{ base, name }) catch return, &b4);
    sys.print("{s}  class {s}  [{s}:{s}]  driver: {s}\n", .{ name, trimHex(class), trimHex(ven), trimHex(dev), drv });
}

fn trimHex(s: []const u8) []const u8 {
    return if (std.mem.startsWith(u8, s, "0x")) s[2..] else s;
}

pub fn lspci(_: Args) u8 {
    forEachDir("/sys/bus/pci/devices", pciOne);
    return 0;
}

fn usbOne(name: []const u8) void {
    if (std.mem.indexOfScalar(u8, name, ':') != null) return; // interfaces, not devices
    var p: [256]u8 = undefined;
    var b1: [16]u8 = undefined;
    var b2: [16]u8 = undefined;
    var b3: [128]u8 = undefined;
    var b4: [128]u8 = undefined;
    const base = "/sys/bus/usb/devices/";
    const ven = readTrim(std.fmt.bufPrint(&p, "{s}{s}/idVendor", .{ base, name }) catch return, &b1);
    if (ven.len == 0) return;
    const prod = readTrim(std.fmt.bufPrint(&p, "{s}{s}/idProduct", .{ base, name }) catch return, &b2);
    const mfr = readTrim(std.fmt.bufPrint(&p, "{s}{s}/manufacturer", .{ base, name }) catch return, &b3);
    const pname = readTrim(std.fmt.bufPrint(&p, "{s}{s}/product", .{ base, name }) catch return, &b4);
    sys.print("{s: <8} [{s}:{s}]  {s} {s}\n", .{ name, ven, prod, mfr, pname });
}

pub fn lsusb(_: Args) u8 {
    forEachDir("/sys/bus/usb/devices", usbOne);
    return 0;
}

fn section(title: []const u8) void {
    sys.print("\n===== {s} =====\n", .{title});
}

fn catFile(path: [*:0]const u8) void {
    const a = [_][*:0]const u8{ "cat", path };
    _ = tools.cat(&a);
}

fn listDir(path: [*:0]const u8) void {
    const a = [_][*:0]const u8{ "ls", path };
    _ = tools.ls(&a);
}

fn netOne(name: []const u8) void {
    var p: [256]u8 = undefined;
    var b1: [32]u8 = undefined;
    var b2: [32]u8 = undefined;
    var b3: [128]u8 = undefined;
    const st = readTrim(std.fmt.bufPrint(&p, "/sys/class/net/{s}/operstate", .{name}) catch return, &b1);
    const mac = readTrim(std.fmt.bufPrint(&p, "/sys/class/net/{s}/address", .{name}) catch return, &b2);
    const drv = linkBase(std.fmt.bufPrint(&p, "/sys/class/net/{s}/device/driver", .{name}) catch return, &b3);
    sys.print("{s: <8} {s: <8} {s}  driver: {s}\n", .{ name, st, mac, drv });
}

fn batOne(name: []const u8) void {
    var p: [256]u8 = undefined;
    var b1: [32]u8 = undefined;
    var b2: [32]u8 = undefined;
    const cap = readTrim(std.fmt.bufPrint(&p, "/sys/class/power_supply/{s}/capacity", .{name}) catch return, &b1);
    const st = readTrim(std.fmt.bufPrint(&p, "/sys/class/power_supply/{s}/status", .{name}) catch return, &b2);
    sys.print("{s}: {s}% {s}\n", .{ name, cap, st });
}

fn blOne(name: []const u8) void {
    var p: [256]u8 = undefined;
    var b1: [32]u8 = undefined;
    var b2: [32]u8 = undefined;
    var b3: [32]u8 = undefined;
    const cur = readTrim(std.fmt.bufPrint(&p, "/sys/class/backlight/{s}/brightness", .{name}) catch return, &b1);
    const max = readTrim(std.fmt.bufPrint(&p, "/sys/class/backlight/{s}/max_brightness", .{name}) catch return, &b2);
    const typ = readTrim(std.fmt.bufPrint(&p, "/sys/class/backlight/{s}/type", .{name}) catch return, &b3);
    sys.print("{s}: {s}/{s} ({s})\n", .{ name, cur, max, typ });
}

fn rfOne(name: []const u8) void {
    var p: [256]u8 = undefined;
    var b1: [32]u8 = undefined;
    var b2: [32]u8 = undefined;
    var b3: [8]u8 = undefined;
    var b4: [8]u8 = undefined;
    const n = readTrim(std.fmt.bufPrint(&p, "/sys/class/rfkill/{s}/name", .{name}) catch return, &b1);
    const t = readTrim(std.fmt.bufPrint(&p, "/sys/class/rfkill/{s}/type", .{name}) catch return, &b2);
    const soft = readTrim(std.fmt.bufPrint(&p, "/sys/class/rfkill/{s}/soft", .{name}) catch return, &b3);
    const hard = readTrim(std.fmt.bufPrint(&p, "/sys/class/rfkill/{s}/hard", .{name}) catch return, &b4);
    sys.print("{s}: {s} {s} soft={s} hard={s}\n", .{ name, n, t, soft, hard });
}

fn writeReport() void {
    sys.out("Zig OS hardware report\n");
    section("uname");
    _ = tools.uname(&[_][*:0]const u8{ "uname", "-a" });
    section("memory");
    _ = tools.free(&[_][*:0]const u8{"free"});
    section("cpu");
    var b: [512]u8 = undefined;
    if (sys.readFile("/proc/cpuinfo", &b)) |ci| {
        if (std.mem.indexOf(u8, ci, "model name")) |i| {
            const e = std.mem.indexOfScalarPos(u8, ci, i, '\n') orelse ci.len;
            sys.print("{s}\n", .{ci[i..e]});
        }
    }
    section("pci");
    _ = lspci(&[_][*:0]const u8{"lspci"});
    section("usb");
    _ = lsusb(&[_][*:0]const u8{"lsusb"});
    section("network");
    forEachDir("/sys/class/net", netOne);
    section("bluetooth");
    listDir("/sys/class/bluetooth");
    section("sound");
    catFile("/proc/asound/cards");
    section("graphics");
    listDir("/sys/class/drm");
    catFile("/proc/fb");
    section("input");
    catFile("/proc/bus/input/devices");
    section("backlight");
    forEachDir("/sys/class/backlight", blOne);
    section("rfkill");
    forEachDir("/sys/class/rfkill", rfOne);
    section("power");
    forEachDir("/sys/class/power_supply", batOne);
    section("block devices");
    catFile("/proc/partitions");
    section("mounts");
    catFile("/proc/mounts");
    section("wifi log");
    catFile("/var/log/wifi.log");
    section("desktop log");
    catFile("/var/log/desktop.log");
    section("pipewire / wireplumber");
    catFile("/var/log/pipewire.log");
    catFile("/var/log/wireplumber.log");
    section("dmesg");
    _ = tools.dmesg(&[_][*:0]const u8{"dmesg"});
}

fn writeTo(dir: []const u8) bool {
    var pb: [128]u8 = undefined;
    const path = std.fmt.bufPrintZ(&pb, "{s}/zigos-report.txt", .{dir}) catch return false;
    const rc = linux.fork();
    if (rc == 0) {
        const fd = sys.open(path, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o644) orelse linux.exit(1);
        _ = linux.dup2(fd, 1);
        _ = linux.dup2(fd, 2);
        writeReport();
        _ = linux.fsync(fd);
        linux.exit(0);
    }
    if (!sys.ok(rc)) return false;
    var st: u32 = 0;
    _ = linux.wait4(@intCast(rc), &st, 0, null);
    linux.sync();
    return linux.W.EXITSTATUS(st) == 0;
}

fn mountedDev(dev: []const u8) bool {
    var b: [16 * 1024]u8 = undefined;
    const m = sys.readFile("/proc/mounts", &b) orelse return false;
    var it = std.mem.splitScalar(u8, m, '\n');
    while (it.next()) |l| {
        if (std.mem.startsWith(u8, l, dev) and l.len > dev.len and l[dev.len] == ' ') return true;
    }
    return false;
}

pub fn report(_: Args) u8 {
    // 1) Live system started from a stick (Ventoy etc.): that stick is already mounted
    //    read-only at /run/zigos-stick. Switch it to read-write just long enough to save.
    var st: linux.Stat = undefined;
    if (sys.ok(linux.stat("/run/zigos-stick/.", &st)) and mountedAt("/run/zigos-stick")) {
        if (sys.ok(linux.mount(null, "/run/zigos-stick", null, linux.MS.REMOUNT, 0))) {
            const ok = writeTo("/run/zigos-stick");
            _ = linux.mount(null, "/run/zigos-stick", null, linux.MS.REMOUNT | linux.MS.RDONLY, 0);
            if (ok) {
                sys.out("report: saved zigos-report.txt on the boot stick.\n");
                return 0;
            }
        }
    }
    // 2) Any other USB stick or SD card that is not in use. mmcblk0 (internal eMMC) is never touched.
    const candidates = [_][*:0]const u8{
        "/dev/sda1", "/dev/sdb1", "/dev/sdc1", "/dev/sdd1", "/dev/sda", "/dev/sdb", "/dev/mmcblk1p1",
    };
    const types = [_][*:0]const u8{ "exfat", "vfat" };
    sys.mkdirP("/mnt/report", 0o755);
    for (candidates) |dev| {
        if (mountedDev(std.mem.span(dev))) continue;
        for (types) |t| {
            if (!sys.ok(linux.mount(dev, "/mnt/report", t, 0, 0))) continue;
            const ok = writeTo("/mnt/report");
            _ = linux.umount2("/mnt/report", 0);
            if (ok) {
                sys.print("report: saved zigos-report.txt on {s}. Safe to unplug.\n", .{std.mem.span(dev)});
                return 0;
            }
        }
    }
    sys.err("report: no USB stick or SD card found to save to.\n");
    return 1;
}

fn mountedAt(dir: []const u8) bool {
    var b: [16 * 1024]u8 = undefined;
    const m = sys.readFile("/proc/mounts", &b) orelse return false;
    var it = std.mem.splitScalar(u8, m, '\n');
    while (it.next()) |l| {
        var f = std.mem.splitScalar(u8, l, ' ');
        _ = f.next();
        if (std.mem.eql(u8, f.next() orelse continue, dir)) return true;
    }
    return false;
}
