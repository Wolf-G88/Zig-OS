//! zigos-drivers: what hardware this PC has, which driver runs it, and which firmware
//! files the drivers asked for but did not find. `fetch` downloads those files from
//! linux-firmware into /var/lib/zigos/firmware (the kernel looks there first:
//! firmware_class.path) and restarts the drivers that wanted them.
//!   zigos-drivers list    one line per device: kind|bus|dev|name|driver|status|missing
//!   zigos-drivers fetch   download missing files, re-probe devices, print progress
const std = @import("std");
const c = @cImport(@cInclude("curl/curl.h"));

const fw_dir = "/var/lib/zigos/firmware";
const unavailable_file = fw_dir ++ "/.unavailable";
const default_urls = [_][]const u8{
    "https://git.kernel.org/pub/scm/linux/kernel/git/firmware/linux-firmware.git/plain/",
    "https://gitlab.com/kernel-firmware/linux-firmware/-/raw/main/",
};

var gpa_state = std.heap.GeneralPurposeAllocator(.{}){};
const A = gpa_state.allocator();

fn out(comptime fmt: []const u8, args: anytype) void {
    var b: [2048]u8 = undefined;
    const s = std.fmt.bufPrint(&b, fmt, args) catch return;
    _ = std.posix.write(1, s) catch {};
}

fn readSmall(path: []const u8, buf: []u8) []const u8 {
    const f = std.fs.openFileAbsolute(path, .{}) catch return "";
    defer f.close();
    // Raw read: sysfs can answer EINVAL/ENODATA, which std.posix.read treats as unreachable.
    const rc = std.os.linux.read(f.handle, buf.ptr, buf.len);
    if (std.os.linux.E.init(rc) != .SUCCESS) return "";
    return std.mem.trim(u8, buf[0..rc], " \n\t");
}

fn exists(path: []const u8) bool {
    std.fs.accessAbsolute(path, .{}) catch return false;
    return true;
}

// ------------------------------------------------------------------ missing firmware

const Missing = struct { file: []const u8, bus: []const u8, dev: []const u8 };

fn haveFirmware(name: []const u8) bool {
    const roots = [_][]const u8{ fw_dir, "/usr/lib/firmware", "/lib/firmware" };
    const exts = [_][]const u8{ "", ".zst", ".xz" };
    for (roots) |r| for (exts) |e| {
        var b: [512]u8 = undefined;
        const p = std.fmt.bufPrint(&b, "{s}/{s}{s}", .{ r, name, e }) catch continue;
        if (exists(p)) return true;
    };
    return false;
}

fn unavailable(name: []const u8) bool {
    var b: [32768]u8 = undefined;
    const t = readSmall(unavailable_file, &b);
    var it = std.mem.splitScalar(u8, t, '\n');
    while (it.next()) |l| if (std.mem.eql(u8, l, name)) return true;
    return false;
}

/// Firmware requests that failed, from the kernel log (/dev/kmsg, with its DEVICE= tags).
fn missingFirmware() []Missing {
    var list: std.ArrayList(Missing) = .empty;
    const fd = std.posix.open("/dev/kmsg", .{ .ACCMODE = .RDONLY, .NONBLOCK = true }, 0) catch return list.items;
    defer std.posix.close(fd);
    var rec: [8192]u8 = undefined;
    while (true) {
        const n = std.posix.read(fd, &rec) catch |e| switch (e) {
            error.WouldBlock => break,
            else => continue, // EPIPE: overwritten record
        };
        if (n == 0) break;
        const r = rec[0..n];
        const semi = std.mem.indexOfScalar(u8, r, ';') orelse continue;
        var lines = std.mem.splitScalar(u8, r[semi + 1 ..], '\n');
        const msg = lines.next() orelse continue;
        var file: ?[]const u8 = null;
        if (std.mem.indexOf(u8, msg, "Direct firmware load for ")) |i| {
            const rest = msg[i + 25 ..];
            if (std.mem.indexOf(u8, rest, " failed")) |j| file = rest[0..j];
        } else if (std.mem.indexOf(u8, msg, "firmware: failed to load ")) |i| {
            const rest = msg[i + 25 ..];
            file = rest[0 .. std.mem.indexOfScalar(u8, rest, ' ') orelse rest.len];
        }
        const f = file orelse continue;
        var bus: []const u8 = "";
        var dev: []const u8 = "";
        while (lines.next()) |kv| {
            const t = std.mem.trim(u8, kv, " ");
            if (std.mem.startsWith(u8, t, "DEVICE=+")) {
                const v = t[8..];
                const colon = std.mem.indexOfScalar(u8, v, ':') orelse continue;
                bus = v[0..colon];
                dev = v[colon + 1 ..];
            }
        }
        if (dev.len == 0) {
            // "driver 0000:01:00.0: Direct firmware ..." -> device is the second word
            var w = std.mem.tokenizeScalar(u8, msg, ' ');
            _ = w.next();
            if (w.next()) |d| dev = std.mem.trimRight(u8, d, ":");
        }
        if (haveFirmware(f) or unavailable(f)) continue;
        var dup = false;
        for (list.items) |m| if (std.mem.eql(u8, m.file, f)) {
            dup = true;
        };
        if (dup) continue;
        list.append(A, .{ .file = A.dupe(u8, f) catch continue, .bus = A.dupe(u8, bus) catch "", .dev = A.dupe(u8, dev) catch "" }) catch {};
    }
    return list.items;
}

// ------------------------------------------------------------------ names

var pci_ids: []const u8 = "";
fn pciName(buf: []u8, vendor: u16, device: u16) []const u8 {
    if (pci_ids.len == 0) pci_ids = std.fs.cwd().readFileAlloc(A, "/usr/share/zigos/pci.ids", 8 << 20) catch "";
    var vb: [8]u8 = undefined;
    var db: [8]u8 = undefined;
    const vs = std.fmt.bufPrint(&vb, "{x:0>4}  ", .{vendor}) catch return "";
    const ds = std.fmt.bufPrint(&db, "\t{x:0>4}  ", .{device}) catch return "";
    var vname: []const u8 = "";
    var it = std.mem.splitScalar(u8, pci_ids, '\n');
    var in_vendor = false;
    while (it.next()) |l| {
        if (l.len > 0 and l[0] != '\t' and l[0] != '#') {
            if (in_vendor) break;
            if (std.mem.startsWith(u8, l, vs)) {
                vname = l[6..];
                in_vendor = true;
            }
        } else if (in_vendor and std.mem.startsWith(u8, l, ds)) {
            return std.fmt.bufPrint(buf, "{s} {s}", .{ shortVendor(vname), l[7..] }) catch l[7..];
        }
    }
    if (vname.len > 0) return std.fmt.bufPrint(buf, "{s} device {x:0>4}", .{ shortVendor(vname), device }) catch "";
    return std.fmt.bufPrint(buf, "Device {x:0>4}:{x:0>4}", .{ vendor, device }) catch "";
}

fn shortVendor(v: []const u8) []const u8 {
    const names = [_][2][]const u8{
        .{ "Intel", "Intel" },         .{ "Realtek", "Realtek" }, .{ "Advanced Micro Devices", "AMD" },
        .{ "NVIDIA", "NVIDIA" },       .{ "Broadcom", "Broadcom" }, .{ "Qualcomm", "Qualcomm" },
        .{ "MEDIATEK", "MediaTek" },   .{ "MediaTek", "MediaTek" }, .{ "Samsung", "Samsung" },
        .{ "Red Hat", "Virtual" },     .{ "QEMU", "Virtual" },
    };
    for (names) |p| if (std.mem.indexOf(u8, v, p[0]) != null) return p[1];
    return v;
}

// ------------------------------------------------------------------ devices

const Dev = struct {
    kind: []const u8,
    bus: []const u8,
    id: []const u8,
    name: []const u8,
    driver: []const u8,
    missing: usize = 0,
};

fn driverOf(path: []const u8, buf: []u8) []const u8 {
    var pb: [512]u8 = undefined;
    const p = std.fmt.bufPrint(&pb, "{s}/driver", .{path}) catch return "";
    const l = std.posix.readlink(p, buf) catch return "";
    return std.fs.path.basename(l);
}

fn pciKind(class: u32) ?[]const u8 {
    const base = class >> 16;
    const sub = (class >> 8) & 0xff;
    return switch (base) {
        0x02 => if (sub == 0x80) "Wi-Fi" else "Ethernet",
        0x03 => "Graphics",
        0x04 => if (sub == 0x03 or sub == 0x01) "Sound" else "Camera",
        0x01 => "Storage",
        0x08 => if (sub == 0x05) "Card reader" else null,
        0x0d => "Wireless",
        0x09 => null,
        0x0c => if (sub == 0x03) "USB ports" else null,
        else => null,
    };
}

fn hexFile(path: []const u8) u32 {
    var b: [32]u8 = undefined;
    const t = readSmall(path, &b);
    const s = if (std.mem.startsWith(u8, t, "0x")) t[2..] else t;
    return std.fmt.parseInt(u32, s, 16) catch 0;
}

fn listDevices() []Dev {
    var list: std.ArrayList(Dev) = .empty;
    if (std.fs.openDirAbsolute("/sys/bus/pci/devices", .{ .iterate = true })) |d0| {
        var d = d0;
        defer d.close();
        var it = d.iterate();
        while (it.next() catch null) |e| {
            var pb: [256]u8 = undefined;
            const base = std.fmt.bufPrint(&pb, "/sys/bus/pci/devices/{s}", .{e.name}) catch continue;
            var fb: [300]u8 = undefined;
            const class = hexFile(std.fmt.bufPrint(&fb, "{s}/class", .{base}) catch continue);
            const kind = pciKind(class) orelse continue;
            const ven: u16 = @truncate(hexFile(std.fmt.bufPrint(&fb, "{s}/vendor", .{base}) catch continue));
            const dev: u16 = @truncate(hexFile(std.fmt.bufPrint(&fb, "{s}/device", .{base}) catch continue));
            var nb: [256]u8 = undefined;
            var drb: [256]u8 = undefined;
            list.append(A, .{
                .kind = kind,
                .bus = "pci",
                .id = A.dupe(u8, e.name) catch continue,
                .name = A.dupe(u8, pciName(&nb, ven, dev)) catch continue,
                .driver = A.dupe(u8, driverOf(base, &drb)) catch "",
            }) catch {};
        }
    } else |_| {}
    if (std.fs.openDirAbsolute("/sys/bus/usb/devices", .{ .iterate = true })) |d0| {
        var d = d0;
        defer d.close();
        var it = d.iterate();
        while (it.next() catch null) |e| {
            if (std.mem.indexOfScalar(u8, e.name, ':') != null or std.mem.startsWith(u8, e.name, "usb")) continue;
            var pb: [256]u8 = undefined;
            const base = std.fmt.bufPrint(&pb, "/sys/bus/usb/devices/{s}", .{e.name}) catch continue;
            var fb: [300]u8 = undefined;
            if (hexFile(std.fmt.bufPrint(&fb, "{s}/bDeviceClass", .{base}) catch continue) == 9) continue; // hubs
            // kind and driver from the first interface that says something
            var kind: []const u8 = "USB device";
            var drv: []const u8 = "";
            var drb: [256]u8 = undefined;
            var ifn: u8 = 0;
            while (ifn < 4) : (ifn += 1) {
                var ib: [300]u8 = undefined;
                const ip = std.fmt.bufPrint(&ib, "{s}/{s}:1.{d}", .{ base, e.name, ifn }) catch break;
                if (!exists(ip)) break;
                const icls = hexFile(std.fmt.bufPrint(&fb, "{s}/bInterfaceClass", .{ip}) catch break);
                const k: ?[]const u8 = switch (icls) {
                    0xe0 => "Bluetooth",
                    0x0e => "Camera",
                    0x01 => "Sound",
                    0x03 => "Input",
                    0x08 => "USB drive",
                    0x02, 0x0a => "Ethernet",
                    else => null,
                };
                if (k) |kk| {
                    if (std.mem.eql(u8, kind, "USB device")) kind = kk;
                }
                const dd = driverOf(ip, &drb);
                if (dd.len > 0 and drv.len == 0) drv = A.dupe(u8, dd) catch "";
                var wb: [320]u8 = undefined;
                if (exists(std.fmt.bufPrint(&wb, "{s}/net", .{ip}) catch "")) {
                    const wl = std.fmt.bufPrint(&wb, "{s}/ieee80211", .{ip}) catch "";
                    kind = if (exists(wl)) "Wi-Fi" else "Ethernet";
                }
            }
            var mb: [128]u8 = undefined;
            var prb: [128]u8 = undefined;
            const mfr = readSmall(std.fmt.bufPrint(&fb, "{s}/manufacturer", .{base}) catch continue, &mb);
            const prod = readSmall(std.fmt.bufPrint(&fb, "{s}/product", .{base}) catch continue, &prb);
            var nb: [300]u8 = undefined;
            const name = if (prod.len > 0 and mfr.len > 0 and std.mem.indexOf(u8, prod, mfr) == null)
                std.fmt.bufPrint(&nb, "{s} {s}", .{ mfr, prod }) catch prod
            else if (prod.len > 0) prod else "USB device";
            list.append(A, .{
                .kind = kind,
                .bus = "usb",
                .id = A.dupe(u8, e.name) catch continue,
                .name = A.dupe(u8, name) catch continue,
                .driver = drv,
            }) catch {};
        }
    } else |_| {}
    return list.items;
}

fn clean(buf: []u8, s: []const u8) []const u8 {
    const n = @min(s.len, buf.len);
    for (s[0..n], 0..) |ch, i| buf[i] = if (ch == '|' or ch == '\n') ' ' else ch;
    return buf[0..n];
}

fn cmdList() void {
    const devs = listDevices();
    const miss = missingFirmware();
    for (miss) |m| {
        var matched = false;
        for (devs) |*d| {
            // usb interface "1-2:1.0" belongs to device "1-2"
            const did = if (std.mem.indexOfScalar(u8, m.dev, ':')) |i| (if (std.mem.eql(u8, m.bus, "usb")) m.dev[0..i] else m.dev) else m.dev;
            if (std.mem.eql(u8, d.id, did)) {
                d.missing += 1;
                matched = true;
            }
        }
        if (!matched) out("file|{s}|{s}\n", .{ m.file, m.dev });
    }
    for (devs) |d| {
        const status = if (d.missing > 0) "needs-files" else if (d.driver.len > 0) "working" else "no-driver";
        var nb: [256]u8 = undefined;
        out("dev|{s}|{s}|{s}|{s}|{s}|{s}|{d}\n", .{ d.kind, d.bus, d.id, clean(&nb, d.name), d.driver, status, d.missing });
    }
    out("online|{s}\n", .{if (online()) "yes" else "no"});
}

fn online() bool {
    var b: [8192]u8 = undefined;
    const t = readSmall("/proc/net/route", &b);
    var it = std.mem.splitScalar(u8, t, '\n');
    _ = it.next();
    while (it.next()) |l| {
        var f = std.mem.tokenizeAny(u8, l, " \t");
        _ = f.next();
        if (std.mem.eql(u8, f.next() orelse "", "00000000")) return true;
    }
    return false;
}

// ------------------------------------------------------------------ fetch

fn writeCb(ptr: [*c]u8, size: usize, n: usize, ud: ?*anyopaque) callconv(.c) usize {
    const list: *std.ArrayList(u8) = @ptrCast(@alignCast(ud));
    list.appendSlice(A, ptr[0 .. size * n]) catch return 0;
    return size * n;
}

fn download(url: []const u8, data: *std.ArrayList(u8)) bool {
    const h = c.curl_easy_init() orelse return false;
    defer c.curl_easy_cleanup(h);
    const urlz = A.dupeZ(u8, url) catch return false;
    defer A.free(urlz);
    _ = c.curl_easy_setopt(h, c.CURLOPT_URL, urlz.ptr);
    _ = c.curl_easy_setopt(h, c.CURLOPT_FOLLOWLOCATION, @as(c_long, 1));
    _ = c.curl_easy_setopt(h, c.CURLOPT_FAILONERROR, @as(c_long, 1));
    _ = c.curl_easy_setopt(h, c.CURLOPT_CONNECTTIMEOUT, @as(c_long, 15));
    _ = c.curl_easy_setopt(h, c.CURLOPT_TIMEOUT, @as(c_long, 300));
    _ = c.curl_easy_setopt(h, c.CURLOPT_USERAGENT, "zigos-drivers/1");
    _ = c.curl_easy_setopt(h, c.CURLOPT_CAINFO, "/etc/ssl/certs/ca-certificates.crt");
    _ = c.curl_easy_setopt(h, c.CURLOPT_WRITEFUNCTION, writeCb);
    _ = c.curl_easy_setopt(h, c.CURLOPT_WRITEDATA, @as(*anyopaque, @ptrCast(data)));
    data.clearRetainingCapacity();
    return c.curl_easy_perform(h) == c.CURLE_OK and data.items.len > 0;
}

fn saveFile(rel: []const u8, data: []const u8) bool {
    var pb: [512]u8 = undefined;
    const p = std.fmt.bufPrint(&pb, "{s}/{s}", .{ fw_dir, rel }) catch return false;
    if (std.fs.path.dirname(p)) |d| std.fs.cwd().makePath(d) catch return false;
    const f = std.fs.createFileAbsolute(p, .{}) catch return false;
    defer f.close();
    f.writeAll(data) catch return false;
    return true;
}

fn markUnavailable(name: []const u8) void {
    std.fs.cwd().makePath(fw_dir) catch {};
    const f = std.fs.cwd().createFile(unavailable_file, .{ .truncate = false }) catch return;
    defer f.close();
    f.seekFromEnd(0) catch {};
    f.writeAll(name) catch {};
    f.writeAll("\n") catch {};
}

fn writeSys(path: []const u8, val: []const u8) bool {
    const f = std.fs.openFileAbsolute(path, .{ .mode = .write_only }) catch return false;
    defer f.close();
    f.writeAll(val) catch return false;
    return true;
}

/// Make the driver try again now that the files are there.
fn reprobe(bus: []const u8, dev: []const u8) void {
    if (bus.len == 0 or dev.len == 0) return;
    var pb: [256]u8 = undefined;
    var lb: [256]u8 = undefined;
    const base = std.fmt.bufPrint(&pb, "/sys/bus/{s}/devices/{s}", .{ bus, dev }) catch return;
    const drv = driverOf(base, &lb);
    var b: [300]u8 = undefined;
    if (drv.len > 0) {
        _ = writeSys(std.fmt.bufPrint(&b, "/sys/bus/{s}/drivers/{s}/unbind", .{ bus, drv }) catch return, dev);
        std.Thread.sleep(300 * std.time.ns_per_ms);
    }
    _ = writeSys(std.fmt.bufPrint(&b, "/sys/bus/{s}/drivers_probe", .{bus}) catch return, dev);
}

fn cmdFetch() u8 {
    const miss = missingFirmware();
    if (miss.len == 0) {
        out("done|0|0\n", .{});
        return 0;
    }
    if (c.curl_global_init(c.CURL_GLOBAL_DEFAULT) != c.CURLE_OK) return 1;
    var bases: [3][]const u8 = undefined;
    var nb: usize = 0;
    var ub0: [512]u8 = undefined;
    const file_url = readSmall("/etc/zigos/firmware-url", &ub0);
    if (std.posix.getenv("ZIGOS_FW_URL")) |u| {
        bases[0] = u;
        nb = 1;
    } else if (file_url.len > 0) {
        bases[0] = file_url;
        nb = 1;
    } else {
        for (default_urls) |u| {
            bases[nb] = u;
            nb += 1;
        }
    }
    var data: std.ArrayList(u8) = .empty;
    var got: usize = 0;
    var failed: usize = 0;
    var net_error = false;
    for (miss, 0..) |m, i| {
        out("progress|{d}|{d}|{s}\n", .{ i + 1, miss.len, m.file });
        var ok = false;
        var reached = false;
        for (bases[0..nb]) |base| {
            var ub: [1024]u8 = undefined;
            const url = std.fmt.bufPrint(&ub, "{s}{s}", .{ base, m.file }) catch continue;
            if (download(url, &data)) {
                ok = saveFile(m.file, data.items);
                reached = true;
                break;
            }
            // tell "not on the server" (HTTP error) apart from "no internet"
            if (data.items.len == 0) {
                const h = c.curl_easy_init();
                if (h) |hh| {
                    defer c.curl_easy_cleanup(hh);
                    const z = A.dupeZ(u8, url) catch continue;
                    _ = c.curl_easy_setopt(hh, c.CURLOPT_URL, z.ptr);
                    _ = c.curl_easy_setopt(hh, c.CURLOPT_NOBODY, @as(c_long, 1));
                    _ = c.curl_easy_setopt(hh, c.CURLOPT_CONNECTTIMEOUT, @as(c_long, 10));
                    _ = c.curl_easy_setopt(hh, c.CURLOPT_CAINFO, "/etc/ssl/certs/ca-certificates.crt");
                    if (c.curl_easy_perform(hh) == c.CURLE_OK) reached = true;
                }
            }
        }
        if (ok) {
            got += 1;
            out("got|{s}\n", .{m.file});
        } else if (reached) {
            failed += 1;
            markUnavailable(m.file); // the driver asked for a version that does not exist
            out("unavailable|{s}\n", .{m.file});
        } else {
            net_error = true;
            out("neterror|{s}\n", .{m.file});
        }
    }
    // restart each device that got something new
    for (miss, 0..) |m, i| {
        if (!haveFirmware(m.file)) continue;
        var seen = false;
        for (miss[0..i]) |p| if (std.mem.eql(u8, p.dev, m.dev) and haveFirmware(p.file)) {
            seen = true;
        };
        if (!seen) reprobe(m.bus, m.dev);
    }
    out("done|{d}|{d}|{s}\n", .{ got, failed, if (net_error) "offline" else "ok" });
    return 0;
}

pub fn main() u8 {
    const args = std.process.argsAlloc(A) catch return 2;
    if (args.len >= 2 and std.mem.eql(u8, args[1], "fetch")) return cmdFetch();
    if (args.len >= 2 and std.mem.eql(u8, args[1], "missing")) {
        for (missingFirmware()) |m| out("{s} {s} {s}\n", .{ m.file, m.bus, m.dev });
        return 0;
    }
    cmdList();
    return 0;
}
