//! zigos-gpu: finds the graphics card(s) by PCI ID and installs the right driver for games.
//! Used by the Game Store's Setup tab ("Set up my GPU"); every step prints one line the
//! store turns into progress text, so nobody has to type anything.
//!
//!   zigos-gpu detect       one line per GPU, then the plan:
//!                            gpu|slot|vendor|device|name|driver in use|boot (1 = shows the desktop)
//!                            plan|nvidia|<branch>|<version>      NVIDIA driver from Ubuntu (signed modules)
//!                            plan|mesa|<amd,intel,...>           Mesa (Flathub's, used by all store games)
//!                            plan|none                           no GPU found (virtual machine)
//!                            state|<what is installed now>
//!   zigos-gpu setup        does the plan; prints step|n|total|text, dl|done|total, warn|text,
//!                          done|restart or done|ready, error|text
//!   zigos-gpu boot         at boot (/etc/rc.d/45-zigos-gpu.sh): puts the NVIDIA modules back after
//!                          a Zig OS update replaced /usr, or falls back to the open driver if the
//!                          kernel changed and the driver has to be downloaded again
//!   zigos-gpu nvidia-up    udev helper: loads nvidia-modeset/drm/uvm and makes /dev/nvidia*
//!
//! NVIDIA: Zig OS runs Ubuntu's signed kernel, so it uses Ubuntu's pre-built, Canonical-signed
//! NVIDIA modules (linux-modules-nvidia-N[-open]-<kernel>, work with Secure Boot on) plus the
//! GSP firmware. The driver branch is picked like `ubuntu-drivers` does: the newest
//! nvidia-driver-N[-open] package whose Modaliases list this card's PCI ID; open modules when
//! the card supports them (Turing / GTX 16xx and newer). The archive index is checked with gpgv
//! against Ubuntu's archive key, and every .deb against the SHA-256 in that index.
//! Games run as Flatpaks, so the user-space part is Flathub's matching
//! org.freedesktop.Platform.GL.nvidia-<version> extension (64- and 32-bit).
//!
//! AMD / Intel (and NVIDIA cards too old for any current driver): the kernel driver is already
//! in Zig OS (amdgpu, radeon, i915, xe, nouveau); missing firmware is fetched by zigos-drivers;
//! Mesa (OpenGL + Vulkan) comes from Flathub's org.freedesktop.Platform.GL.default (newest
//! branch + the branch of every installed runtime, 64- and 32-bit).
//!
//! Test hooks: ZIGOS_GPU_SYSFS (fake /sys/bus/pci/devices), ZIGOS_GPU_ROOT (install under a
//! different /), ZIGOS_GPU_KVER (kernel release), ZIGOS_GPU_ARCHIVE ("URL SERIES"),
//! ZIGOS_GPU_NO_FLATPAK=1, ZIGOS_GPU_GPGV / ZIGOS_GPU_KEYRING / ZIGOS_GPU_KMOD.
const std = @import("std");
const c = @cImport(@cInclude("curl/curl.h"));
const deb = @import("deb.zig");
const pkgs = @import("packages.zig");

var gpa_state = std.heap.GeneralPurposeAllocator(.{}){};
const A = gpa_state.allocator();

// add-on install folder (kept by Zig OS updates, like the rest of /opt and /var)
const addon = "/opt/zigos-games";
const state_dir = "/var/lib/zigos/gpu";
const fw_dir = "/var/lib/zigos/firmware"; // firmware_class.path: the kernel looks here first
const default_archive = "https://archive.ubuntu.com/ubuntu noble";

// ------------------------------------------------------------------ small helpers

fn out(comptime fmt: []const u8, args: anytype) void {
    var b: [4096]u8 = undefined;
    const s = std.fmt.bufPrint(&b, fmt, args) catch return;
    _ = std.posix.write(1, s) catch {};
}

fn env(name: []const u8) ?[]const u8 {
    const v = std.posix.getenv(name) orelse return null;
    return if (v.len == 0) null else v;
}

fn readSmall(path: []const u8, buf: []u8) []const u8 {
    const f = std.fs.openFileAbsolute(path, .{}) catch return "";
    defer f.close();
    // raw read: sysfs can answer EINVAL/ENODATA, which std.posix.read treats as unreachable
    const rc = std.os.linux.read(f.handle, buf.ptr, buf.len);
    if (std.os.linux.E.init(rc) != .SUCCESS) return "";
    return std.mem.trim(u8, buf[0..rc], " \n\t");
}

fn exists(path: []const u8) bool {
    std.fs.accessAbsolute(path, .{}) catch return false;
    return true;
}

fn hexFile(path: []const u8) u32 {
    var b: [32]u8 = undefined;
    const t = readSmall(path, &b);
    const s = if (std.mem.startsWith(u8, t, "0x")) t[2..] else t;
    return std.fmt.parseInt(u32, s, 16) catch 0;
}

/// Path inside the system being changed (ZIGOS_GPU_ROOT for tests).
fn rooted(rel: []const u8) []const u8 {
    const r = env("ZIGOS_GPU_ROOT") orelse return rel;
    return std.fmt.allocPrint(A, "{s}{s}", .{ r, rel }) catch rel;
}

fn writeFile(path: []const u8, data: []const u8) bool {
    if (std.fs.path.dirname(path)) |d| std.fs.cwd().makePath(d) catch return false;
    const f = std.fs.cwd().createFile(path, .{}) catch return false;
    defer f.close();
    f.writeAll(data) catch return false;
    return true;
}

fn kernelRelease() []const u8 {
    if (env("ZIGOS_GPU_KVER")) |k| return k;
    const u = std.posix.uname();
    return A.dupe(u8, std.mem.sliceTo(&u.release, 0)) catch "";
}

fn run(argv: []const []const u8) bool {
    var ch = std.process.Child.init(argv, A);
    ch.stdin_behavior = .Ignore;
    ch.stdout_behavior = .Ignore;
    ch.stderr_behavior = .Ignore;
    const t = ch.spawnAndWait() catch return false;
    return t == .Exited and t.Exited == 0;
}

fn runOut(argv: []const []const u8) ?[]const u8 {
    const r = std.process.Child.run(.{ .allocator = A, .argv = argv, .max_output_bytes = 64 << 20 }) catch return null;
    if (r.term != .Exited or r.term.Exited != 0) return null;
    return r.stdout;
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

// ------------------------------------------------------------------ GPUs

const Vendor = enum { nvidia, amd, intel, other };

const Gpu = struct {
    slot: []const u8,
    vendor_id: u16,
    device_id: u16,
    modalias: []const u8,
    driver: []const u8,
    boot: bool,
    name: []const u8,

    fn vendor(g: Gpu) Vendor {
        return switch (g.vendor_id) {
            0x10de => .nvidia,
            0x1002, 0x1022 => .amd,
            0x8086 => .intel,
            else => .other,
        };
    }
};

fn vendorName(v: Vendor) []const u8 {
    return switch (v) {
        .nvidia => "nvidia",
        .amd => "amd",
        .intel => "intel",
        .other => "other",
    };
}

var pci_ids: []const u8 = "";
fn pciName(vendor: u16, device: u16) []const u8 {
    if (pci_ids.len == 0) pci_ids = std.fs.cwd().readFileAlloc(A, "/usr/share/zigos/pci.ids", 8 << 20) catch
        (std.fs.cwd().readFileAlloc(A, "/usr/share/misc/pci.ids", 8 << 20) catch "");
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
            const short = if (vendor == 0x10de) "NVIDIA" else if (vendor == 0x1002) "AMD" else if (vendor == 0x8086) "Intel" else vname;
            return std.fmt.allocPrint(A, "{s} {s}", .{ short, l[7..] }) catch l[7..];
        }
    }
    if (vname.len > 0) return std.fmt.allocPrint(A, "{s} graphics {x:0>4}", .{ vname, device }) catch "";
    return std.fmt.allocPrint(A, "Graphics {x:0>4}:{x:0>4}", .{ vendor, device }) catch "";
}

fn listGpus() []Gpu {
    var list: std.ArrayList(Gpu) = .empty;
    const sysfs = env("ZIGOS_GPU_SYSFS") orelse "/sys/bus/pci/devices";
    var d = std.fs.openDirAbsolute(sysfs, .{ .iterate = true }) catch return list.items;
    defer d.close();
    var it = d.iterate();
    while (it.next() catch null) |e| {
        const base = std.fmt.allocPrint(A, "{s}/{s}", .{ sysfs, e.name }) catch continue;
        var fb: [600]u8 = undefined;
        const class = hexFile(std.fmt.bufPrint(&fb, "{s}/class", .{base}) catch continue);
        if (class >> 16 != 0x03) continue; // display controllers only
        const ven: u16 = @truncate(hexFile(std.fmt.bufPrint(&fb, "{s}/vendor", .{base}) catch continue));
        const dev: u16 = @truncate(hexFile(std.fmt.bufPrint(&fb, "{s}/device", .{base}) catch continue));
        var mb: [256]u8 = undefined;
        const ma = readSmall(std.fmt.bufPrint(&fb, "{s}/modalias", .{base}) catch continue, &mb);
        var bb: [8]u8 = undefined;
        const boot = std.mem.eql(u8, readSmall(std.fmt.bufPrint(&fb, "{s}/boot_vga", .{base}) catch continue, &bb), "1");
        var lb: [512]u8 = undefined;
        const lp = std.fmt.bufPrint(&fb, "{s}/driver", .{base}) catch continue;
        const drv = if (std.posix.readlink(lp, &lb)) |l| std.fs.path.basename(l) else |_| "";
        list.append(A, .{
            .slot = A.dupe(u8, e.name) catch continue,
            .vendor_id = ven,
            .device_id = dev,
            .modalias = A.dupe(u8, ma) catch continue,
            .driver = A.dupe(u8, drv) catch "",
            .boot = boot,
            .name = pciName(ven, dev),
        }) catch {};
    }
    std.mem.sort(Gpu, list.items, {}, struct {
        fn lt(_: void, a: Gpu, b: Gpu) bool {
            return std.mem.order(u8, a.slot, b.slot) == .lt;
        }
    }.lt);
    return list.items;
}

// ------------------------------------------------------------------ downloads

const Progress = struct { label: []const u8, last: usize = 0 };

fn writeCb(ptr: [*c]u8, size: usize, n: usize, ud: ?*anyopaque) callconv(.c) usize {
    const list: *std.ArrayList(u8) = @ptrCast(@alignCast(ud));
    list.appendSlice(A, ptr[0 .. size * n]) catch return 0;
    return size * n;
}

fn progressCb(ud: ?*anyopaque, total: c.curl_off_t, now: c.curl_off_t, _: c.curl_off_t, _: c.curl_off_t) callconv(.c) c_int {
    const p: *Progress = @ptrCast(@alignCast(ud));
    if (total <= 0) return 0;
    const pct: usize = @intCast(@divTrunc(now * 100, total));
    if (pct != p.last) {
        p.last = pct;
        out("dl|{d}|{d}|{s}\n", .{ now, total, p.label });
    }
    return 0;
}

fn download(url: []const u8, data: *std.ArrayList(u8), label: ?[]const u8) bool {
    const h = c.curl_easy_init() orelse return false;
    defer c.curl_easy_cleanup(h);
    const urlz = A.dupeZ(u8, url) catch return false;
    var prog = Progress{ .label = label orelse "" };
    _ = c.curl_easy_setopt(h, c.CURLOPT_URL, urlz.ptr);
    _ = c.curl_easy_setopt(h, c.CURLOPT_FOLLOWLOCATION, @as(c_long, 1));
    _ = c.curl_easy_setopt(h, c.CURLOPT_FAILONERROR, @as(c_long, 1));
    _ = c.curl_easy_setopt(h, c.CURLOPT_CONNECTTIMEOUT, @as(c_long, 20));
    _ = c.curl_easy_setopt(h, c.CURLOPT_LOW_SPEED_LIMIT, @as(c_long, 1024));
    _ = c.curl_easy_setopt(h, c.CURLOPT_LOW_SPEED_TIME, @as(c_long, 60));
    _ = c.curl_easy_setopt(h, c.CURLOPT_USERAGENT, "zigos-gpu/1");
    if (exists("/etc/ssl/certs/ca-certificates.crt"))
        _ = c.curl_easy_setopt(h, c.CURLOPT_CAINFO, "/etc/ssl/certs/ca-certificates.crt");
    _ = c.curl_easy_setopt(h, c.CURLOPT_WRITEFUNCTION, writeCb);
    _ = c.curl_easy_setopt(h, c.CURLOPT_WRITEDATA, @as(*anyopaque, @ptrCast(data)));
    if (label != null) {
        _ = c.curl_easy_setopt(h, c.CURLOPT_NOPROGRESS, @as(c_long, 0));
        _ = c.curl_easy_setopt(h, c.CURLOPT_XFERINFOFUNCTION, progressCb);
        _ = c.curl_easy_setopt(h, c.CURLOPT_XFERINFODATA, @as(*anyopaque, @ptrCast(&prog)));
    }
    data.clearRetainingCapacity();
    return c.curl_easy_perform(h) == c.CURLE_OK and data.items.len > 0;
}

fn sha256Hex(data: []const u8) [64]u8 {
    var d: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(data, &d, .{});
    return std.fmt.bytesToHex(d, .lower);
}

// ------------------------------------------------------------------ Ubuntu archive

const Archive = struct {
    url: []const u8,
    series: []const u8,
    index: pkgs.Index,
};

fn archiveConf() [2][]const u8 {
    var b: [512]u8 = undefined;
    const conf = env("ZIGOS_GPU_ARCHIVE") orelse blk: {
        const t = readSmall("/etc/zigos/gpu-archive", &b);
        break :blk if (t.len > 0) (A.dupe(u8, t) catch default_archive) else default_archive;
    };
    var it = std.mem.tokenizeAny(u8, conf, " \t\n");
    const u = it.next() orelse "https://archive.ubuntu.com/ubuntu";
    const s = it.next() orelse "noble";
    return .{ u, s };
}

/// Downloads and checks the package lists of one component (restricted: drivers; main: the
/// linker for older cards) for <series>, -updates and -security.
fn loadArchive(component: []const u8) ?Archive {
    const conf = archiveConf();
    var ar = Archive{ .url = conf[0], .series = conf[1], .index = .{} };
    const gpgv = env("ZIGOS_GPU_GPGV") orelse addon ++ "/bin/gpgv";
    const keyring = env("ZIGOS_GPU_KEYRING") orelse addon ++ "/share/ubuntu-archive-keyring.gpg";
    if (!exists(gpgv) or !exists(keyring)) {
        out("error|The Game Store's signature checker is missing. Reinstall the Game Store.\n", .{});
        return null;
    }
    var data: std.ArrayList(u8) = .empty;
    var got_any = false;
    const all_pockets = [_][]const u8{ "", "-updates", "-security" };
    for (all_pockets) |p| {
        // the release pocket never changes and has no kernel 7.0 drivers: only needed for main
        if (p.len == 0 and std.mem.eql(u8, component, "restricted")) continue;
        const dist = std.fmt.allocPrint(A, "{s}{s}", .{ ar.series, p }) catch return null;
        const rel_url = std.fmt.allocPrint(A, "{s}/dists/{s}/InRelease", .{ ar.url, dist }) catch return null;
        if (!download(rel_url, &data, null)) continue;
        // gpgv writes the signed text only if Ubuntu's key signed it
        const tmp = std.fmt.allocPrint(A, "/tmp/zigos-gpu-{d}", .{std.os.linux.getpid()}) catch return null;
        std.fs.cwd().makePath(tmp) catch return null;
        defer std.fs.cwd().deleteTree(tmp) catch {};
        const signed = std.fmt.allocPrint(A, "{s}/InRelease", .{tmp}) catch return null;
        const verified = std.fmt.allocPrint(A, "{s}/Release", .{tmp}) catch return null;
        if (!writeFile(signed, data.items)) return null;
        if (!run(&.{ gpgv, "--quiet", "--keyring", keyring, "--output", verified, signed })) {
            out("error|Ubuntu's package list for {s} has a bad signature. Nothing was installed.\n", .{dist});
            return null;
        }
        const release = std.fs.cwd().readFileAlloc(A, verified, 4 << 20) catch return null;
        const rel_path = std.fmt.allocPrint(A, "{s}/binary-amd64/Packages.gz", .{component}) catch return null;
        const want = pkgs.releaseSha256(release, rel_path) orelse continue;
        const pk_url = std.fmt.allocPrint(A, "{s}/dists/{s}/{s}", .{ ar.url, dist, rel_path }) catch return null;
        if (!download(pk_url, &data, null)) continue;
        if (!std.mem.eql(u8, &sha256Hex(data.items), want)) {
            out("error|Ubuntu's package list for {s} did not match its checksum. Nothing was installed.\n", .{dist});
            return null;
        }
        const text = deb.gunzip(A, data.items) catch continue;
        ar.index.add(A, text) catch continue;
        got_any = true;
    }
    if (!got_any) {
        out("error|Could not reach Ubuntu's driver server ({s}). Check the internet connection.\n", .{ar.url});
        return null;
    }
    return ar;
}

/// What to install for an NVIDIA card.
const NvPlan = struct {
    branch: []const u8, // "595-open" / "580"
    version: []const u8, // "595.112.07"
    modules: pkgs.Pkg,
    common: pkgs.Pkg,
    firmware: ?pkgs.Pkg,
};

fn glRef(bits: []const u8, version: []const u8) []const u8 {
    const dashed = std.mem.replaceOwned(u8, A, version, ".", "-") catch return "";
    return std.fmt.allocPrint(A, "runtime/org.freedesktop.Platform.{s}.nvidia-{s}/x86_64/1.4", .{ bits, dashed }) catch "";
}

/// Is Flathub's matching NVIDIA library set published yet? null = could not ask Flathub.
fn flathubHasNvidia(version: []const u8) ?bool {
    if (env("ZIGOS_GPU_NO_FLATPAK") != null) return null;
    var ch = std.process.Child.init(&.{ "/usr/bin/flatpak", "remote-info", "--system", "flathub", glRef("GL", version) }, A);
    ch.stdin_behavior = .Ignore;
    ch.stdout_behavior = .Ignore;
    ch.stderr_behavior = .Pipe;
    ch.spawn() catch return null;
    var buf: [4096]u8 = undefined;
    const n = ch.stderr.?.readAll(&buf) catch 0;
    const t = ch.wait() catch return null;
    if (t == .Exited and t.Exited == 0) return true;
    // "Can't find ref" = not published; anything else (offline, no remote) = unknown
    if (std.mem.indexOf(u8, buf[0..n], "No such ref") != null or std.mem.indexOf(u8, buf[0..n], "find ref") != null or std.mem.indexOf(u8, buf[0..n], "not found") != null) return false;
    return null;
}

/// Every NVIDIA driver branch that supports this card and has signed modules for this
/// kernel, newest first (open modules before closed ones of the same branch).
fn nvidiaPlans(ix: *const pkgs.Index, g: Gpu, kver: []const u8) []NvPlan {
    var list: std.ArrayList(NvPlan) = .empty;
    for (ix.items.items) |p| {
        if (!std.mem.startsWith(u8, p.name, "nvidia-driver-")) continue;
        const rest = p.name["nvidia-driver-".len..];
        const open = std.mem.endsWith(u8, rest, "-open");
        const num = if (open) rest[0 .. rest.len - 5] else rest;
        _ = std.fmt.parseInt(u32, num, 10) catch continue; // skips -server
        if (!pkgs.modaliasMatches(p.modaliases, g.modalias)) continue;
        const branch = p.name["nvidia-driver-".len..];
        const mod_name = std.fmt.allocPrint(A, "linux-modules-nvidia-{s}-{s}", .{ branch, kver }) catch continue;
        const mods = ix.get(mod_name) orelse continue; // no signed modules for this kernel
        // linux-modules-nvidia-N needs nvidia-kernel-common-N (>= upstream version)
        const common_name = std.fmt.allocPrint(A, "nvidia-kernel-common-{s}", .{num}) catch continue;
        const want_ver = pkgs.depVersion(mods.depends, common_name) orelse continue;
        const common = ix.getVersionPrefix(common_name, want_ver) orelse continue;
        const fw_name = pkgs.depName(common.depends, "nvidia-firmware-");
        const fw = if (fw_name) |f| ix.get(f) else null;
        list.append(A, .{ .branch = branch, .version = want_ver, .modules = mods.*, .common = common.*, .firmware = if (fw) |f| f.* else null }) catch {};
    }
    std.mem.sort(NvPlan, list.items, {}, struct {
        fn newer(_: void, x: NvPlan, y: NvPlan) bool {
            const d = pkgs.versionCmp(x.version, y.version);
            if (d != 0) return d > 0;
            return std.mem.endsWith(u8, x.branch, "-open") and !std.mem.endsWith(u8, y.branch, "-open");
        }
    }.newer);
    return list.items;
}

/// The newest branch whose game libraries Flathub already has (games run as Flatpaks and
/// need the exact same version); the newest one if Flathub cannot be asked.
fn nvidiaPlan(ix: *const pkgs.Index, g: Gpu, kver: []const u8) ?NvPlan {
    const plans = nvidiaPlans(ix, g, kver);
    if (plans.len == 0) return null;
    for (plans, 0..) |p, i| {
        if (i > 0 and std.mem.eql(u8, plans[i - 1].version, p.version)) continue; // open + closed
        const has = flathubHasNvidia(p.version) orelse return plans[0];
        if (has) {
            // same version: the open modules if this card has them (listed first)
            for (plans) |q| if (std.mem.eql(u8, q.version, p.version)) return q;
        }
        out("info|NVIDIA {s} is not on Flathub yet; trying an older driver.\n", .{p.version});
    }
    return plans[0];
}

// ------------------------------------------------------------------ plan

const PlanKind = enum { nvidia, mesa, none };

fn planKind(gpus: []const Gpu) PlanKind {
    if (gpus.len == 0) return .none;
    var nv = false;
    var real = false;
    for (gpus) |g| {
        if (g.vendor() == .nvidia) nv = true;
        if (g.vendor() != .other) real = true;
    }
    if (nv) return .nvidia;
    return if (real) .mesa else .none;
}

fn stateText() []const u8 {
    var b: [1024]u8 = undefined;
    const t = readSmall(rooted(state_dir ++ "/state"), &b);
    if (t.len == 0) return "nothing";
    var v: []const u8 = "";
    var ver: []const u8 = "";
    var it = std.mem.splitScalar(u8, t, '\n');
    while (it.next()) |l| {
        if (std.mem.startsWith(u8, l, "driver=")) v = l[7..];
        if (std.mem.startsWith(u8, l, "version=")) ver = l[8..];
    }
    return std.fmt.allocPrint(A, "{s} {s}", .{ v, ver }) catch "nothing";
}

fn cmdDetect() u8 {
    const gpus = listGpus();
    var vendors: std.ArrayList(u8) = .empty;
    for (gpus) |g| {
        out("gpu|{s}|{x:0>4}|{x:0>4}|{s}|{s}|{d}\n", .{ g.slot, g.vendor_id, g.device_id, g.name, g.driver, @intFromBool(g.boot) });
        const vn = vendorName(g.vendor());
        if (std.mem.indexOf(u8, vendors.items, vn) == null) {
            if (vendors.items.len > 0) vendors.append(A, ',') catch {};
            vendors.appendSlice(A, vn) catch {};
        }
    }
    switch (planKind(gpus)) {
        .none => out("plan|none\n", .{}),
        .mesa => out("plan|mesa|{s}\n", .{vendors.items}),
        // the branch needs Ubuntu's package list: shown after `setup` looks it up
        .nvidia => out("plan|nvidia|{s}\n", .{vendors.items}),
    }
    out("state|{s}\n", .{stateText()});
    out("online|{s}\n", .{if (online()) "yes" else "no"});
    return 0;
}

// ------------------------------------------------------------------ install steps

var step_n: usize = 0;
var step_total: usize = 0;
fn step(text: []const u8) void {
    step_n += 1;
    out("step|{d}|{d}|{s}\n", .{ step_n, step_total, text });
}

fn fetchDeb(ar: *const Archive, p: pkgs.Pkg, label: []const u8, keep: bool) ?[]const u8 {
    const cache = rooted(state_dir ++ "/cache");
    std.fs.cwd().makePath(cache) catch {};
    const cached = std.fmt.allocPrint(A, "{s}/{s}", .{ cache, std.fs.path.basename(p.filename) }) catch return null;
    if (std.fs.cwd().readFileAlloc(A, cached, 512 << 20)) |d| {
        if (std.mem.eql(u8, &sha256Hex(d), p.sha256)) return d;
    } else |_| {}
    var data: std.ArrayList(u8) = .empty;
    const url = std.fmt.allocPrint(A, "{s}/{s}", .{ ar.url, p.filename }) catch return null;
    if (!download(url, &data, label)) {
        out("error|Download failed: {s}\n", .{p.name});
        return null;
    }
    if (!std.mem.eql(u8, &sha256Hex(data.items), p.sha256)) {
        out("error|{s} did not match Ubuntu's checksum. Nothing was installed.\n", .{p.name});
        return null;
    }
    if (keep) _ = writeFile(cached, data.items);
    return data.items;
}

/// Maxwell / Pascal / Volta cards (GTX 750 to GTX 1080 Ti) only have NVIDIA's closed modules,
/// which Ubuntu ships as object files plus Canonical's signatures: the .ko files are linked
/// on the PC, as Ubuntu's own installer does, with Ubuntu's linker and the kernel's objtool,
/// checked against Ubuntu's SHA256SUMS (so the signature fits), then signed by appending it.
fn lateLink(ar: *const Archive, plan: NvPlan, kver: []const u8, kdir: []const u8) bool {
    const objs_name = pkgs.depName(plan.modules.depends, "linux-objects-nvidia-") orelse return false;
    const sigs_name = pkgs.depName(plan.modules.depends, "linux-signatures-nvidia-") orelse return false;
    const objs = ar.index.get(objs_name) orelse return false;
    const sigs = ar.index.get(sigs_name) orelse return false;
    step("Getting the tools to finish the driver");
    var main_ar = loadArchive("main") orelse return false;
    const hdr_name = std.fmt.allocPrint(A, "linux-headers-{s}", .{kver}) catch return false;
    const tools = [_][]const u8{ hdr_name, "binutils-x86-64-linux-gnu", "libbinutils", "libctf0", "libctf-nobfd0", "libsframe1", "libjansson4", "libelf1t64", "libdw1t64" };
    const work = rooted("/var/tmp/zigos-gpu-link");
    std.fs.cwd().deleteTree(work) catch {};
    defer std.fs.cwd().deleteTree(work) catch {};
    const tc = std.fmt.allocPrint(A, "{s}/tc", .{work}) catch return false;
    for (tools) |t| {
        const p = main_ar.index.get(t) orelse {
            out("error|Ubuntu's server has no {s}.\n", .{t});
            return false;
        };
        const bytes = fetchDeb(&main_ar, p.*, "tools", false) orelse return false;
        _ = deb.extract(A, bytes, "", tc, false) catch return false;
    }
    step("Downloading the NVIDIA driver parts");
    const bits_prefix = std.fmt.allocPrint(A, "lib/modules/{s}/kernel/nvidia-{s}/bits/", .{ kver, plan.branch }) catch return false;
    const bits = std.fmt.allocPrint(A, "{s}/bits", .{work}) catch return false;
    const ob = fetchDeb(ar, objs.*, "driver", true) orelse return false;
    if ((deb.extract(A, ob, bits_prefix, bits, false) catch 0) == 0) return false;
    const sb = fetchDeb(ar, sigs.*, "signatures", true) orelse return false;
    if ((deb.extract(A, sb, bits_prefix, bits, false) catch 0) == 0) return false;
    step("Building the driver for this computer");
    return runBuild(bits, tc, kver, kdir);
}

fn runBuild(bits: []const u8, tc: []const u8, kver: []const u8, outdir: []const u8) bool {
    const script = std.fs.cwd().readFileAlloc(A, std.fmt.allocPrint(A, "{s}/BUILD", .{bits}) catch return false, 1 << 20) catch return false;
    const ld = std.fmt.allocPrint(A, "{s}/usr/bin/x86_64-linux-gnu-ld.bfd", .{tc}) catch return false;
    const hdr_from = std.fmt.allocPrint(A, "/usr/src/linux-headers-{s}", .{kver}) catch return false;
    var envm = std.process.getEnvMap(A) catch return false;
    envm.put("LD_LIBRARY_PATH", std.fmt.allocPrint(A, "{s}/usr/lib/x86_64-linux-gnu", .{tc}) catch return false) catch return false;
    envm.put("ELF_PACKAGE_METADATA", "") catch return false;
    var lines = std.mem.splitScalar(u8, script, '\n');
    while (lines.next()) |l0| {
        const l = std.mem.trim(u8, l0, " \t");
        if (l.len == 0 or l[0] == '[' or l[0] == '$' or l[0] == '#' or std.mem.startsWith(u8, l, "export ")) continue;
        var cmds = std.mem.splitSequence(u8, l, " ; ");
        while (cmds.next()) |cmd| {
            var argv: std.ArrayList([]const u8) = .empty;
            var toks = std.mem.tokenizeAny(u8, cmd, " \t");
            while (toks.next()) |t| {
                const v = if (std.mem.eql(u8, t, "/usr/bin/ld.bfd"))
                    ld
                else if (std.mem.startsWith(u8, t, hdr_from))
                    (std.fmt.allocPrint(A, "{s}{s}", .{ tc, t }) catch return false)
                else
                    t;
                argv.append(A, v) catch return false;
            }
            if (argv.items.len == 0) continue;
            var ch = std.process.Child.init(argv.items, A);
            ch.cwd = bits;
            ch.env_map = &envm;
            ch.stdin_behavior = .Ignore;
            ch.stdout_behavior = .Ignore;
            ch.stderr_behavior = .Ignore; // objtool warns a lot about NVIDIA's code; harmless
            const term = ch.spawnAndWait() catch return false;
            if (term != .Exited or term.Exited != 0) {
                out("error|Linking the driver failed at: {s}\n", .{argv.items[0]});
                return false;
            }
        }
    }
    // same bytes as Canonical built, or the signature would not fit
    const sums = std.fs.cwd().readFileAlloc(A, std.fmt.allocPrint(A, "{s}/SHA256SUMS", .{bits}) catch return false, 1 << 16) catch return false;
    var it = std.mem.splitScalar(u8, sums, '\n');
    var made: usize = 0;
    while (it.next()) |l| {
        var f = std.mem.tokenizeScalar(u8, l, ' ');
        const sum = f.next() orelse continue;
        const name = std.mem.trimLeft(u8, f.next() orelse continue, "*");
        const ko = std.fs.cwd().readFileAlloc(A, std.fmt.allocPrint(A, "{s}/{s}", .{ bits, name }) catch return false, 512 << 20) catch return false;
        if (!std.mem.eql(u8, &sha256Hex(ko), sum)) {
            out("error|The linked driver ({s}) does not match Ubuntu's. Nothing was installed.\n", .{name});
            return false;
        }
        if (std.mem.eql(u8, name, "nvidia-peermem.ko")) continue;
        const sig = std.fs.cwd().readFileAlloc(A, std.fmt.allocPrint(A, "{s}/{s}.sig", .{ bits, name }) catch return false, 1 << 20) catch return false;
        const f2 = std.fs.cwd().createFile(std.fmt.allocPrint(A, "{s}/{s}", .{ outdir, name }) catch return false, .{}) catch return false;
        defer f2.close();
        f2.writeAll(ko) catch return false;
        f2.writeAll(sig) catch return false;
        made += 1;
    }
    return made >= 4;
}

fn kmodPath() []const u8 {
    return env("ZIGOS_GPU_KMOD") orelse addon ++ "/bin/kmod";
}

fn depmod(kver: []const u8) bool {
    const k = kmodPath();
    const base = rooted("/usr");
    // kmod picks the tool by its name: run the "depmod" link next to it
    const dm = std.fmt.allocPrint(A, "{s}/depmod", .{std.fs.path.dirname(k) orelse "."}) catch return false;
    return run(&.{ dm, "-a", "-b", base, kver });
}

const modprobe_conf =
    \\# Zig OS Game Store: NVIDIA driver (zigos-gpu). Remove this file to go back to nouveau.
    \\blacklist nouveau
    \\blacklist nova_core
    \\blacklist nova_drm
    \\options nvidia_drm modeset=1 fbdev=1
    \\
;

fn udevRule() []const u8 {
    return "# Zig OS Game Store: start the NVIDIA driver parts once the card is bound\n" ++
        "ACTION==\"add\", DEVPATH==\"/bus/pci/drivers/nvidia\", RUN+=\"" ++ addon ++ "/bin/zigos-gpu nvidia-up\"\n";
}

const rc_script =
    \\# Zig OS Game Store: keep the graphics driver set up across Zig OS updates
    \\/opt/zigos-games/bin/zigos-gpu boot > /var/log/zigos-gpu.log 2>&1
    \\
;

/// Copies the cached modules into this kernel's module folder and writes the config files.
fn activateNvidia(kver: []const u8) bool {
    const src = std.fmt.allocPrint(A, "{s}/{s}", .{ rooted(state_dir), kver }) catch return false;
    const dst = std.fmt.allocPrint(A, "{s}/usr/lib/modules/{s}/updates/zigos-gpu", .{ env("ZIGOS_GPU_ROOT") orelse "", kver }) catch return false;
    std.fs.cwd().makePath(dst) catch return false;
    var d = std.fs.openDirAbsolute(src, .{ .iterate = true }) catch return false;
    defer d.close();
    var it = d.iterate();
    var n: usize = 0;
    while (it.next() catch null) |e| {
        if (!std.mem.endsWith(u8, e.name, ".ko")) continue;
        const to = std.fmt.allocPrint(A, "{s}/{s}", .{ dst, e.name }) catch return false;
        const from = std.fmt.allocPrint(A, "{s}/{s}", .{ src, e.name }) catch return false;
        std.fs.cwd().deleteFile(to) catch {};
        // same disk on an installed system: a hard link costs no space (the modules are ~200 MB)
        std.posix.link(from, to) catch d.copyFile(e.name, std.fs.cwd(), to, .{}) catch return false;
        n += 1;
    }
    if (n == 0) return false;
    if (!depmod(kver)) return false;
    if (!writeFile(rooted("/etc/modprobe.d/zigos-gpu.conf"), modprobe_conf)) return false;
    if (!writeFile(rooted("/etc/udev/rules.d/71-zigos-gpu.rules"), udevRule())) return false;
    _ = writeFile(rooted("/etc/rc.d/45-zigos-gpu.sh"), rc_script);
    return true;
}

fn deactivateNvidia() void {
    std.fs.cwd().deleteFile(rooted("/etc/modprobe.d/zigos-gpu.conf")) catch {};
    std.fs.cwd().deleteFile(rooted("/etc/udev/rules.d/71-zigos-gpu.rules")) catch {};
}

fn flatpakInstall(refs: []const []const u8) bool {
    if (env("ZIGOS_GPU_NO_FLATPAK") != null) {
        for (refs) |r| out("flatpak|skipped|{s}\n", .{r});
        return true;
    }
    var argv: std.ArrayList([]const u8) = .empty;
    argv.appendSlice(A, &.{ "/usr/bin/flatpak", "install", "--system", "-y", "--noninteractive", "flathub" }) catch return false;
    argv.appendSlice(A, refs) catch return false;
    return run(argv.items);
}

/// Newest org.freedesktop.Platform.GL.default branch on Flathub plus every installed
/// org.freedesktop.Platform branch (Steam and older games may sit on an older runtime).
fn mesaRefs() [][]const u8 {
    var branches: std.ArrayList([]const u8) = .empty;
    const remote = runOut(&.{ "/usr/bin/flatpak", "remote-ls", "--system", "--runtime", "--columns=ref", "flathub" }) orelse "";
    var newest: []const u8 = "";
    var it = std.mem.splitScalar(u8, remote, '\n');
    while (it.next()) |l| {
        const pre = "org.freedesktop.Platform.GL.default/x86_64/";
        const i = std.mem.indexOf(u8, l, pre) orelse continue;
        const br = std.mem.trim(u8, l[i + pre.len ..], " \t");
        if (br.len == 0 or !std.ascii.isDigit(br[0]) or std.mem.indexOfScalar(u8, br, '-') != null) continue;
        if (pkgs.versionCmp(br, newest) > 0) newest = br;
    }
    if (newest.len > 0) branches.append(A, newest) catch {};
    const local = runOut(&.{ "/usr/bin/flatpak", "list", "--system", "--runtime", "--columns=ref" }) orelse "";
    it = std.mem.splitScalar(u8, local, '\n');
    while (it.next()) |l| {
        const pre = "org.freedesktop.Platform/x86_64/";
        if (!std.mem.startsWith(u8, std.mem.trim(u8, l, " "), pre)) continue;
        const br = std.mem.trim(u8, std.mem.trim(u8, l, " ")[pre.len..], " \t");
        var dup = false;
        for (branches.items) |b| if (std.mem.eql(u8, b, br)) {
            dup = true;
        };
        if (!dup and br.len > 0) branches.append(A, A.dupe(u8, br) catch continue) catch {};
    }
    var refs: std.ArrayList([]const u8) = .empty;
    for (branches.items) |b| {
        refs.append(A, std.fmt.allocPrint(A, "runtime/org.freedesktop.Platform.GL.default/x86_64/{s}", .{b}) catch continue) catch {};
        refs.append(A, std.fmt.allocPrint(A, "runtime/org.freedesktop.Platform.GL32.default/x86_64/{s}", .{b}) catch continue) catch {};
    }
    return refs.items;
}

fn writeState(lines: []const u8) void {
    _ = writeFile(rooted(state_dir ++ "/state"), lines);
}

fn setupMesa(gpus: []const Gpu, flatpak_too: bool) u8 {
    step("Checking the graphics driver");
    var need_fw = false;
    for (gpus) |g| {
        if (g.vendor() == .other) continue;
        if (g.driver.len == 0) need_fw = true;
        out("info|{s} uses {s}\n", .{ g.name, if (g.driver.len > 0) g.driver else "no driver yet" });
    }
    // amdgpu ships no firmware on the ISO: the Drivers helper downloads what it asked for
    if (need_fw or hasVendor(gpus, .amd)) {
        step("Downloading graphics firmware");
        if (env("ZIGOS_GPU_NO_FLATPAK") == null) _ = run(&.{ "/usr/bin/zigos-drivers", "fetch" });
    }
    if (flatpak_too) {
        step("Installing Mesa (OpenGL + Vulkan) for games");
        const refs = mesaRefs();
        if (refs.len == 0 and env("ZIGOS_GPU_NO_FLATPAK") == null) {
            out("warn|Could not reach Flathub; games will fetch Mesa when they are installed.\n", .{});
        } else if (!flatpakInstall(refs)) {
            out("warn|Flathub did not finish the Mesa install; games will fetch it when installed.\n", .{});
        }
    }
    return 0;
}

fn hasVendor(gpus: []const Gpu, v: Vendor) bool {
    for (gpus) |g| if (g.vendor() == v) return true;
    return false;
}

fn cmdSetup() u8 {
    const gpus = listGpus();
    const kind = planKind(gpus);
    for (gpus) |g| out("gpu|{s}|{x:0>4}|{x:0>4}|{s}|{s}|{d}\n", .{ g.slot, g.vendor_id, g.device_id, g.name, g.driver, @intFromBool(g.boot) });
    if (kind == .none) {
        out("done|nothing|No graphics card that needs a driver was found (virtual machine?).\n", .{});
        return 0;
    }
    if (!online() and env("ZIGOS_GPU_SYSFS") == null) {
        out("error|Connect to the internet first (Wi-Fi or cable), then press Set up my GPU again.\n", .{});
        return 1;
    }
    if (c.curl_global_init(c.CURL_GLOBAL_DEFAULT) != c.CURLE_OK) return 1;

    if (kind == .mesa) {
        step_total = 3;
        _ = setupMesa(gpus, true);
        const vendors = if (hasVendor(gpus, .amd)) "amd" else "intel";
        writeState(std.fmt.allocPrint(A, "driver=mesa\nversion=flathub\nvendor={s}\n", .{vendors}) catch "driver=mesa\n");
        out("done|ready|Your graphics are set up for games.\n", .{});
        return 0;
    }

    // ---- NVIDIA
    // a live USB keeps /usr read-only and forgets changes at restart, which the driver needs
    if (env("ZIGOS_GPU_ROOT") == null and env("ZIGOS_GPU_ALLOW_LIVE") == null and !exists("/etc/zigos/installed")) {
        out("error|The NVIDIA driver can only be set up on an installed Zig OS (a live USB forgets it at restart). Install Zig OS first.\n", .{});
        return 1;
    }
    step_total = 7;
    const kver = kernelRelease();
    var nv: Gpu = undefined;
    for (gpus) |g| if (g.vendor() == .nvidia) {
        nv = g;
        break;
    };
    step("Looking up the right NVIDIA driver");
    var ar = loadArchive("restricted") orelse return 1;
    const plan = nvidiaPlan(&ar.index, nv, kver) orelse {
        // Kepler (GTX 600/700) and older: no driver builds for today's kernels
        out("info|No current NVIDIA driver supports {s}; using the open nouveau driver with Mesa.\n", .{nv.name});
        step_total = 3;
        step_n = 0;
        _ = setupMesa(gpus, true);
        writeState("driver=mesa\nversion=flathub\nvendor=nvidia-legacy\n");
        out("done|ready|Your graphics are set up for games (open driver).\n", .{});
        return 0;
    };
    out("plan|nvidia|{s}|{s}\n", .{ plan.branch, plan.version });

    step("Downloading the NVIDIA driver");
    const mods_deb = fetchDeb(&ar, plan.modules, "driver", true) orelse return 1;
    step("Downloading the NVIDIA firmware");
    const fw_deb: ?[]const u8 = if (plan.firmware) |f| (fetchDeb(&ar, f, "firmware", true) orelse return 1) else null;

    step("Installing the driver");
    const kdir = std.fmt.allocPrint(A, "{s}/{s}", .{ rooted(state_dir), kver }) catch return 1;
    std.fs.cwd().deleteTree(kdir) catch {};
    std.fs.cwd().makePath(kdir) catch return 1;
    const mod_prefix = std.fmt.allocPrint(A, "lib/modules/{s}/", .{kver}) catch return 1;
    const nmods = deb.extract(A, mods_deb, mod_prefix, kdir, true) catch |e| {
        out("error|Could not unpack the driver ({s}).\n", .{@errorName(e)});
        return 1;
    };
    // RDMA helper for data-centre cards; needs InfiniBand, which Zig OS leaves out
    std.fs.cwd().deleteFile(std.fmt.allocPrint(A, "{s}/nvidia-peermem.ko", .{kdir}) catch "") catch {};
    if (nmods == 0) {
        // older cards: closed modules that have to be linked here first
        step_total += 3;
        if (!lateLink(&ar, plan, kver, kdir)) {
            out("error|Could not build the NVIDIA driver for kernel {s}. Nothing changed for the desktop.\n", .{kver});
            return 1;
        }
    }
    if (fw_deb) |fd| {
        const fwroot = rooted(fw_dir);
        _ = deb.extract(A, fd, "lib/firmware/", fwroot, false) catch |e| {
            out("error|Could not unpack the firmware ({s}).\n", .{@errorName(e)});
            return 1;
        };
    }
    if (!activateNvidia(kver)) {
        deactivateNvidia();
        std.fs.cwd().deleteTree(kdir) catch {};
        std.fs.cwd().deleteTree(std.fmt.allocPrint(A, "{s}/usr/lib/modules/{s}/updates/zigos-gpu", .{ env("ZIGOS_GPU_ROOT") orelse "", kver }) catch "") catch {};
        _ = depmod(kver);
        out("error|Could not register the driver with the system. Nothing changed for the desktop.\n", .{});
        return 1;
    }

    step("Installing NVIDIA support for games (Flathub)");
    if (!flatpakInstall(&.{ glRef("GL", plan.version), glRef("GL32", plan.version) }))
        out("warn|Flathub does not have NVIDIA {s} for games yet; it is added automatically once it does.\n", .{plan.version});

    step("Finishing");
    // a laptop whose desktop runs on Intel/AMD keeps it there; games can use the NVIDIA card
    const hybrid = hasVendor(gpus, .intel) or hasVendor(gpus, .amd);
    writeState(std.fmt.allocPrint(A, "driver=nvidia-{s}\nversion={s}\nkernel={s}\nhybrid={d}\n", .{ plan.branch, plan.version, kver, @intFromBool(hybrid) }) catch "driver=nvidia\n");
    // the built-in GPU keeps its own driver; an AMD one may still want firmware
    if (hybrid and env("ZIGOS_GPU_NO_FLATPAK") == null) _ = run(&.{ "/usr/bin/zigos-drivers", "fetch" });
    std.fs.cwd().deleteTree(rooted(state_dir ++ "/cache")) catch {}; // downloads no longer needed
    out("done|restart|Restart the computer to start the NVIDIA driver.\n", .{});
    return 0;
}

// ------------------------------------------------------------------ boot / udev

fn stateValue(key: []const u8) ?[]const u8 {
    var b: [1024]u8 = undefined;
    const t = readSmall(rooted(state_dir ++ "/state"), &b);
    var it = std.mem.splitScalar(u8, t, '\n');
    while (it.next()) |l| {
        if (l.len > key.len and std.mem.startsWith(u8, l, key) and l[key.len] == '=')
            return A.dupe(u8, l[key.len + 1 ..]) catch null;
    }
    return null;
}

fn cmdBoot() u8 {
    const drv = stateValue("driver") orelse return 0;
    if (!std.mem.startsWith(u8, drv, "nvidia-")) return 0;
    const kver = kernelRelease();
    const kdir = std.fmt.allocPrint(A, "{s}/{s}", .{ rooted(state_dir), kver }) catch return 1;
    const mod = std.fmt.allocPrint(A, "{s}/usr/lib/modules/{s}/updates/zigos-gpu/nvidia.ko", .{ env("ZIGOS_GPU_ROOT") orelse "", kver }) catch return 1;
    const need_marker = rooted("/run/zigos/gpu-needs-setup");
    if (exists(mod) and exists(rooted("/etc/modprobe.d/zigos-gpu.conf"))) {
        out("boot|ok|{s}\n", .{kver});
        return 0;
    }
    if (exists(kdir)) {
        // a Zig OS update replaced /usr and /etc: put the driver back
        if (activateNvidia(kver)) {
            out("boot|restored|{s}\n", .{kver});
            return 0;
        }
    }
    // new kernel: keep the open driver for now so the desktop works; the Game Store offers
    // "Set up my GPU" again
    deactivateNvidia();
    _ = writeFile(need_marker, kver);
    out("boot|needs-setup|{s}\n", .{kver});
    return 0;
}

fn mknodChar(path: [*:0]const u8, major: u32, minor: u32) void {
    const dev: u32 = (major << 8) | (minor & 0xff) | ((minor & ~@as(u32, 0xff)) << 12);
    _ = std.os.linux.mknod(path, std.os.linux.S.IFCHR | 0o666, dev);
    _ = std.os.linux.chmod(path, 0o666);
}

fn procMajor(name: []const u8) ?u32 {
    var b: [8192]u8 = undefined;
    const t = readSmall("/proc/devices", &b);
    var it = std.mem.splitScalar(u8, t, '\n');
    while (it.next()) |l| {
        var f = std.mem.tokenizeScalar(u8, l, ' ');
        const num = f.next() orelse continue;
        const n = f.next() orelse continue;
        if (std.mem.eql(u8, n, name)) return std.fmt.parseInt(u32, num, 10) catch null;
    }
    return null;
}

fn cmdNvidiaUp() u8 {
    const k = kmodPath();
    const mp = std.fmt.allocPrint(A, "{s}/modprobe", .{std.fs.path.dirname(k) orelse "."}) catch return 1;
    for ([_][]const u8{ "nvidia_modeset", "nvidia_drm", "nvidia_uvm" }) |m| _ = run(&.{ mp, m });
    // device nodes normally made by nvidia-modprobe (games in Flatpak need them)
    const major = procMajor("nvidia-frontend") orelse procMajor("nvidia") orelse 195;
    mknodChar("/dev/nvidiactl", major, 255);
    mknodChar("/dev/nvidia-modeset", major, 254);
    var n: u32 = 0;
    if (std.fs.openDirAbsolute("/proc/driver/nvidia/gpus", .{ .iterate = true })) |d0| {
        var d = d0;
        defer d.close();
        var it = d.iterate();
        while (it.next() catch null) |_| n += 1;
    } else |_| {}
    var i: u32 = 0;
    while (i < @max(n, 1)) : (i += 1) {
        var pb: [32]u8 = undefined;
        const p = std.fmt.bufPrintZ(&pb, "/dev/nvidia{d}", .{i}) catch continue;
        mknodChar(p, major, i);
    }
    if (procMajor("nvidia-uvm")) |um| {
        mknodChar("/dev/nvidia-uvm", um, 0);
        mknodChar("/dev/nvidia-uvm-tools", um, 1);
    }
    return 0;
}

pub fn main() u8 {
    const args = std.process.argsAlloc(A) catch return 2;
    const cmd = if (args.len >= 2) args[1] else "detect";
    if (std.mem.eql(u8, cmd, "detect")) return cmdDetect();
    if (std.mem.eql(u8, cmd, "setup")) return cmdSetup();
    if (std.mem.eql(u8, cmd, "boot")) return cmdBoot();
    if (std.mem.eql(u8, cmd, "nvidia-up")) return cmdNvidiaUp();
    out("usage: zigos-gpu detect|setup|boot|nvidia-up\n", .{});
    return 2;
}

test {
    _ = pkgs;
    _ = deb;
}
