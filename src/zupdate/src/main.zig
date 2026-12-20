//! zigos-update: online updates from the Zig OS GitHub releases.
//!
//!   zigos-update check     ask GitHub for the latest release; if it is not this build,
//!                          write /run/zigos/update-available (tag, ISO URL, checksum URL, size)
//!   zigos-update watch     check 2 minutes after start, then every 6 hours (run at boot)
//!   zigos-update install   (admin) download the new ISO, verify its SHA-256, and install it
//!                          over this system with zigos-install --update (files and settings kept)
//!
//! /etc/zigos/update-url   the "latest release" API URL
//! /etc/zigos/release-tag  this build's release tag, e.g. v2026.12.06
//! ZIGOS_EXTRA_CA          extra CA file (testing behind a proxy)
const std = @import("std");
const fastsha = @import("fastsha.zig");
const timesync = @import("timesync.zig");
const linux = std.os.linux;

const gpa = std.heap.page_allocator;

const avail_path = "/run/zigos/update-available";
const work = "/var/lib/zigos-update";

fn out(comptime f: []const u8, args: anytype) void {
    var b: [1024]u8 = undefined;
    const s = std.fmt.bufPrint(&b, f, args) catch return;
    _ = std.posix.write(1, s) catch {};
}
fn errOut(comptime f: []const u8, args: anytype) void {
    var b: [1024]u8 = undefined;
    const s = std.fmt.bufPrint(&b, f, args) catch return;
    _ = std.posix.write(2, s) catch {};
}

fn readSmall(path: []const u8, buf: []u8) []const u8 {
    const f = std.fs.openFileAbsolute(path, .{}) catch return "";
    defer f.close();
    const n = f.readAll(buf) catch return "";
    return std.mem.trim(u8, buf[0..n], " \t\r\n");
}

fn newClient(arena: std.mem.Allocator) !std.http.Client {
    var client: std.http.Client = .{ .allocator = gpa };
    if (std.posix.getenv("ZIGOS_UPDATE_NOPROXY") == null) client.initDefaultProxies(arena) catch {};
    // load the system CAs now, plus an extra one if asked
    try client.ca_bundle.rescan(gpa);
    if (std.posix.getenv("ZIGOS_EXTRA_CA")) |p| client.ca_bundle.addCertsFromFilePathAbsolute(gpa, p) catch {};
    client.next_https_rescan_certs = false;
    return client;
}

const ua = std.http.Client.Request.Headers{ .user_agent = .{ .override = "zigos-update" } };

/// GET a small document into memory.
fn getText(client: *std.http.Client, url: []const u8, arena: std.mem.Allocator) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(arena);
    const r = try client.fetch(.{
        .location = .{ .url = url },
        .headers = ua,
        .extra_headers = &.{.{ .name = "Accept", .value = "application/vnd.github+json" }},
        .response_writer = &aw.writer,
    });
    if (r.status != .ok) return error.HttpStatus;
    return aw.toOwnedSlice();
}

const Release = struct { tag: []const u8, iso: []const u8, sha: []const u8, size: u64, published: []const u8 = "" };

fn latest(arena: std.mem.Allocator) !Release {
    var ub: [512]u8 = undefined;
    const url = std.posix.getenv("ZIGOS_UPDATE_URL") orelse readSmall("/etc/zigos/update-url", &ub);
    if (url.len == 0) return error.NoUpdateUrl;
    var client = try newClient(arena);
    defer client.deinit();
    const body = try getText(&client, url, arena);
    const J = struct {
        tag_name: []const u8,
        published_at: ?[]const u8 = null,
        assets: []const struct { name: []const u8, browser_download_url: []const u8, size: u64 = 0, digest: ?[]const u8 = null },
    };
    const parsed = try std.json.parseFromSliceLeaky(J, arena, body, .{ .ignore_unknown_fields = true });
    var rel: Release = .{ .tag = parsed.tag_name, .iso = "", .sha = "", .size = 0, .published = parsed.published_at orelse "" };
    // which edition's ISO to take from the release (/etc/zigos/update-asset, default zigos-universal)
    var ab: [64]u8 = undefined;
    const asset_v = readSmall("/etc/zigos/update-asset", &ab);
    const prefix = if (asset_v.len > 0) asset_v else "zigos-universal";
    // Take the edition's ISO (name starts with the prefix) if the release has one, otherwise
    // any .iso: Wolf names release files by hand, so the name is not fixed.
    var iso_name: []const u8 = "";
    var digest: []const u8 = "";
    for (0..2) |pass| {
        for (parsed.assets) |a| {
            if (pass == 0 and !std.mem.startsWith(u8, a.name, prefix)) continue;
            if (!std.ascii.endsWithIgnoreCase(a.name, ".iso")) continue;
            rel.iso = a.browser_download_url;
            rel.size = a.size;
            iso_name = a.name;
            digest = a.digest orelse "";
            break;
        }
        if (rel.iso.len > 0) break;
    }
    if (rel.iso.len == 0) return error.NoIsoInRelease;
    // checksum: NAME.sha256 (or NAME.iso.sha256 / any .sha256 if only one), else GitHub's own digest
    var any_sha: []const u8 = "";
    var n_sha: usize = 0;
    for (parsed.assets) |a| {
        if (!std.ascii.endsWithIgnoreCase(a.name, ".sha256")) continue;
        n_sha += 1;
        any_sha = a.browser_download_url;
        const base = a.name[0 .. a.name.len - 7];
        if (std.ascii.eqlIgnoreCase(base, iso_name)) rel.sha = a.browser_download_url;
    }
    if (rel.sha.len == 0 and n_sha == 1) rel.sha = any_sha;
    if (rel.sha.len == 0 and std.mem.startsWith(u8, digest, "sha256:") and digest.len == 71) rel.sha = digest;
    if (rel.sha.len == 0) return error.NoChecksumInRelease;

    return rel;
}

/// Any release tag other than the one installed is the update (names like V1.1 or
/// v2026.12.06 are chosen by hand, so they are not compared by size).
fn differs(a: []const u8, b: []const u8) bool {
    return !std.ascii.eqlIgnoreCase(std.mem.trim(u8, a, " \n"), std.mem.trim(u8, b, " \n"));
}

/// True when the release is an update for this computer: its tag differs from ours and it was
/// published on or after the day this system was built (/etc/zigos/build-date, YYYY-MM-DD), so an
/// older release that is still marked "latest" is never offered as an update.
fn isUpdate(rel: Release, mine: []const u8) bool {
    if (mine.len == 0) return true;
    if (!differs(rel.tag, mine)) return false;
    var db: [32]u8 = undefined;
    const built = readSmall("/etc/zigos/build-date", &db);
    if (built.len >= 10 and rel.published.len >= 10)
        return std.mem.order(u8, rel.published[0..10], built[0..10]) != .lt;
    return true;
}

/// Old numeric comparison, kept for the `newer` test command.
fn newer(a: []const u8, b: []const u8) bool {
    var ia = std.mem.tokenizeAny(u8, a, "v.-");
    var ib = std.mem.tokenizeAny(u8, b, "v.-");
    while (true) {
        const x = ia.next();
        const y = ib.next();
        if (x == null and y == null) return false;
        const nx = if (x) |s| std.fmt.parseInt(u64, s, 10) catch 0 else 0;
        const ny = if (y) |s| std.fmt.parseInt(u64, s, 10) catch 0 else 0;
        if (nx != ny) return nx > ny;
    }
}

fn check(arena: std.mem.Allocator) u8 {
    const rel = latest(arena) catch |e| {
        errOut("zigos-update: cannot check for updates ({s})\n", .{@errorName(e)});
        if (@errorReturnTrace()) |t| std.debug.dumpStackTrace(t.*);
        return 2;
    };
    var tb: [64]u8 = undefined;
    const mine = readSmall("/etc/zigos/release-tag", &tb);
    if (!isUpdate(rel, mine)) {
        std.fs.deleteFileAbsolute(avail_path) catch {};
        out("Zig OS is up to date ({s}).\n", .{mine});
        return 1;
    }
    std.fs.makeDirAbsolute("/run/zigos") catch {};
    var b: [2048]u8 = undefined;
    const txt = std.fmt.bufPrint(&b, "{s}\n{s}\n{s}\n{d}\n", .{ rel.tag, rel.iso, rel.sha, rel.size }) catch return 2;
    const f = std.fs.createFileAbsolute(avail_path, .{}) catch return 2;
    defer f.close();
    f.writeAll(txt) catch return 2;
    out("Update available: {s} (this computer has {s}).\n", .{ rel.tag, if (mine.len > 0) mine else "an older build" });
    return 0;
}

fn watch() u8 {
    // the live stick has nothing to update (its menu offers "Update" for an installed disk), but
    // it needs the right clock too: https (App Store, Firefox) fails when it is hours off
    if (std.fs.accessAbsolute("/run/zigos-media/zigos/usr.sqfs", .{})) |_| {
        timesync.untilDone();
        return 0;
    } else |_| {}
    if (std.Thread.spawn(.{}, timesync.untilDone, .{})) |t| t.detach() else |_| {}
    std.Thread.sleep(120 * std.time.ns_per_s);
    while (true) {
        var arena = std.heap.ArenaAllocator.init(gpa);
        _ = check(arena.allocator());
        arena.deinit();
        std.Thread.sleep(6 * 3600 * std.time.ns_per_s);
    }
}

// ------------------------------------------------------------------ download

fn download(client: *std.http.Client, url: []const u8, path: []const u8, expect: u64) !void {
    const uri = try std.Uri.parse(url);
    var req = try client.request(.GET, uri, .{ .headers = ua });
    defer req.deinit();
    try req.sendBodiless();
    var redir: [8 * 1024]u8 = undefined;
    var resp = try req.receiveHead(&redir);
    if (resp.head.status != .ok) return error.HttpStatus;
    const total = resp.head.content_length orelse expect;
    var tbuf: [64 * 1024]u8 = undefined;
    const rd = resp.reader(&tbuf);
    const f = try std.fs.createFileAbsolute(path, .{});
    defer f.close();
    var chunk: [64 * 1024]u8 = undefined;
    var got: u64 = 0;
    var last_pct: u64 = 101;
    while (true) {
        const n = rd.readSliceShort(&chunk) catch return resp.bodyErr() orelse error.ReadFailed;
        if (n == 0) break;
        try f.writeAll(chunk[0..n]);
        got += n;
        if (total > 0) {
            const pct = got * 100 / total;
            if (pct != last_pct) {
                last_pct = pct;
                out("\r  Downloading: {d}%  ({d} of {d} MB)   ", .{ pct, got >> 20, total >> 20 });
            }
        }
        if (n < chunk.len and total > 0 and got >= total) break;
    }
    out("\n", .{});
    if (total > 0 and got != total) return error.Incomplete;
}

fn sha256File(path: []const u8, hex: *[64]u8) !void {
    const f = try std.fs.openFileAbsolute(path, .{});
    defer f.close();
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    const ni = fastsha.hasShaNi();
    var buf: [256 * 1024]u8 = undefined;
    while (true) {
        const n = try f.read(&buf);
        if (n == 0) break;
        fastsha.update(&h, buf[0..n], ni);
    }
    var d: [32]u8 = undefined;
    h.final(&d);
    _ = std.fmt.bufPrint(hex, "{x}", .{&d}) catch unreachable;
}

// ------------------------------------------------------------------ mounts

fn ok(rc: usize) bool {
    return linux.E.init(rc) == .SUCCESS;
}

fn loopAttach(file: []const u8, devbuf: []u8) ?[:0]const u8 {
    const ctl = std.posix.openZ("/dev/loop-control", .{ .ACCMODE = .RDWR, .CLOEXEC = true }, 0) catch return null;
    defer std.posix.close(ctl);
    const n = linux.ioctl(ctl, 0x4C82, 0); // LOOP_CTL_GET_FREE
    if (@as(isize, @bitCast(n)) < 0) return null;
    const dev = std.fmt.bufPrintZ(devbuf, "/dev/loop{d}", .{n}) catch return null;
    // lfd stays open until this process exits: with AUTOCLEAR, closing it before mount()
    // detaches the device (squashfs then fails with EIO). The mount keeps it bound after.
    const lfd = std.posix.openZ(dev, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0) catch return null;
    const ffd = std.posix.openat(std.posix.AT.FDCWD, file, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0) catch return null;
    defer std.posix.close(ffd);
    if (!ok(linux.ioctl(lfd, 0x4C00, @intCast(ffd)))) return null; // LOOP_SET_FD
    // LOOP_SET_STATUS64 with LO_FLAGS_AUTOCLEAR | READ_ONLY: freed on the last umount
    var info: [232]u8 = .{0} ** 232;
    std.mem.writeInt(u32, info[52..56], 4 | 1, .little);
    _ = linux.ioctl(lfd, 0x4C04, @intFromPtr(&info));
    return dev;
}

fn mountRo(src: [:0]const u8, dst: [:0]const u8, fstype: [:0]const u8) bool {
    std.fs.cwd().makePath(dst) catch {};
    const rc = linux.mount(src, dst, fstype, linux.MS.RDONLY, 0);
    if (ok(rc)) return true;
    errOut("zigos-update: mount {s} on {s} ({s}): {s}\n", .{ src, dst, fstype, @tagName(linux.E.init(rc)) });
    return false;
}

/// The installed system only loads drivers for its hardware; the ISO needs isofs, squashfs and loop.
fn loadFsModules() void {
    const argv = [_][]const u8{ "/sbin/modprobe", "loop", "isofs", "squashfs" };
    var ch = std.process.Child.init(&argv, std.heap.page_allocator);
    ch.stdout_behavior = .Ignore;
    ch.stderr_behavior = .Ignore;
    _ = ch.spawnAndWait() catch {};
}
fn bind(src: [:0]const u8, dst: [:0]const u8) bool {
    std.fs.cwd().makePath(dst) catch {};
    return ok(linux.mount(src, dst, null, linux.MS.BIND | linux.MS.REC, 0));
}

// ------------------------------------------------------------------ initrd (zstd newc cpio)

fn hex8(s: []const u8) u32 {
    return std.fmt.parseInt(u32, s, 16) catch 0;
}

fn extractInitrd(zst: []const u8, dest: []const u8) !void {
    const f = try std.fs.openFileAbsolute(zst, .{});
    defer f.close();
    var fbuf: [64 * 1024]u8 = undefined;
    var fr = f.reader(&fbuf);
    const win = try gpa.alloc(u8, std.compress.zstd.default_window_len + std.compress.zstd.block_size_max);
    defer gpa.free(win);
    var dz = std.compress.zstd.Decompress.init(&fr.interface, win, .{});
    const r = &dz.reader;
    var root = try std.fs.cwd().makeOpenPath(dest, .{});
    defer root.close();
    var off: u64 = 0;
    var data = try gpa.alloc(u8, 1 << 20);
    defer gpa.free(data);
    while (true) {
        var hdr: [110]u8 = undefined;
        try r.readSliceAll(&hdr);
        off += 110;
        if (!std.mem.eql(u8, hdr[0..6], "070701")) return error.BadCpio;
        const mode = hex8(hdr[14..22]);
        const fsize = hex8(hdr[54..62]);
        const nsize = hex8(hdr[94..102]);
        var nb: [4096]u8 = undefined;
        if (nsize > nb.len) return error.BadCpio;
        try r.readSliceAll(nb[0..nsize]);
        off += nsize;
        const npad = (4 - off % 4) % 4;
        try r.discardAll(npad);
        off += npad;
        const name = std.mem.trimLeft(u8, nb[0 .. nsize - 1], "./");
        if (std.mem.eql(u8, name, "TRAILER!!!")) break;
        if (fsize > data.len) data = try gpa.realloc(data, fsize);
        try r.readSliceAll(data[0..fsize]);
        off += fsize;
        const dpad = (4 - off % 4) % 4;
        try r.discardAll(dpad);
        off += dpad;
        if (name.len == 0) continue;
        const kind = mode & 0o170000;
        const perm: std.fs.File.Mode = @intCast(mode & 0o7777);
        if (std.fs.path.dirname(name)) |d| root.makePath(d) catch {};
        switch (kind) {
            0o040000 => {
                root.makePath(name) catch {};
                var dd = root.openDir(name, .{}) catch continue;
                defer dd.close();
                _ = std.posix.fchmod(dd.fd, perm) catch {};
            },
            0o100000 => {
                root.deleteFile(name) catch {};
                const o = try root.createFile(name, .{ .mode = perm });
                defer o.close();
                try o.writeAll(data[0..fsize]);
                o.chmod(perm) catch {};
            },
            0o120000 => {
                root.deleteFile(name) catch {};
                root.symLink(data[0..fsize], name, .{}) catch {};
            },
            else => {}, // device nodes: /dev is bound in from the running system
        }
    }
}

// ------------------------------------------------------------------ install

fn freeBytes(path: [:0]const u8) u64 {
    var st: [15]u64 = undefined; // struct statfs on x86-64: type, bsize, blocks, bfree, bavail, ...
    if (!ok(linux.syscall2(.statfs, @intFromPtr(path.ptr), @intFromPtr(&st)))) return 0;
    return st[4] * st[1];
}

fn install(arena: std.mem.Allocator, repair: bool) u8 {
    if (linux.getuid() != 0) {
        errOut("zigos-update: run it as admin: zoo zigos-update install\n", .{});
        return 1;
    }
    out("\n\x1b[1;36mUpdate Zig OS\x1b[0m\n", .{});
    out("Your files, accounts, passwords, saved Wi-Fi and settings are kept.\n\n", .{});
    out("  Checking for the newest version...\n", .{});
    const rel = latest(arena) catch |e| {
        out("\x1b[1;31mCould not reach the Zig OS update server ({s}). Check the internet connection and try again.\x1b[0m\n", .{@errorName(e)});
        return 2;
    };
    var tb: [64]u8 = undefined;
    const mine = readSmall("/etc/zigos/release-tag", &tb);
    if (!repair and !isUpdate(rel, mine)) {
        out("Zig OS is already up to date ({s}).\n", .{mine});
        std.fs.deleteFileAbsolute(avail_path) catch {};
        return 0;
    }
    if (repair) out("  Repairing with version {s}\n", .{rel.tag}) else out("  New version: {s}\n", .{rel.tag});

    std.fs.cwd().makePath(work) catch {};
    const need = rel.size + (1536 << 20);
    const free = freeBytes(work);
    if (free > 0 and free < need) {
        out("\x1b[1;31mNot enough free space: the update needs about {d} MB, {d} MB are free.\x1b[0m\nDelete some files (empty the Recycle Bin) and try again.\n", .{ need >> 20, free >> 20 });
        return 1;
    }

    var client = newClient(arena) catch {
        out("\x1b[1;31mCannot load the security certificates.\x1b[0m\n", .{});
        return 2;
    };
    defer client.deinit();
    const want = if (std.mem.startsWith(u8, rel.sha, "sha256:")) rel.sha[7..] else blk: {
        const sums = getText(&client, rel.sha, arena) catch |e| {
            out("\x1b[1;31mCould not download the checksum ({s}).\x1b[0m\n", .{@errorName(e)});
            return 2;
        };
        break :blk std.mem.trim(u8, sums[0..@min(sums.len, 64)], " \r\n\t");
    };
    if (want.len != 64) {
        out("\x1b[1;31mThe checksum file of this release is not valid.\x1b[0m\n", .{});
        return 2;
    }
    const iso = std.fmt.allocPrint(arena, work ++ "/zigos-{s}.iso", .{rel.tag}) catch return 2;
    var have_hex: [64]u8 = undefined;
    const cached = blk: {
        sha256File(iso, &have_hex) catch break :blk false;
        break :blk std.ascii.eqlIgnoreCase(&have_hex, want);
    };
    if (!cached) {
        var tries: u32 = 0;
        while (true) : (tries += 1) {
            download(&client, rel.iso, iso, rel.size) catch |e| {
                out("\n  Download problem ({s}).", .{@errorName(e)});
                if (tries < 2) {
                    out(" Trying again...\n", .{});
                    continue;
                }
                out("\n\x1b[1;31mThe download did not finish. Check the internet connection and try again.\x1b[0m\n", .{});
                return 2;
            };
            break;
        }
        out("  Checking the download...\n", .{});
        sha256File(iso, &have_hex) catch return 2;
        if (!std.ascii.eqlIgnoreCase(&have_hex, want)) {
            std.fs.deleteFileAbsolute(iso) catch {};
            out("\x1b[1;31mThe download is damaged (checksum does not match). Nothing was changed. Try again later.\x1b[0m\n", .{});
            return 2;
        }
    }
    out("  Download OK.\n", .{});

    // The new system, as the live stick would run it: initrd + usr.sqfs, with the ISO as media.
    const root = work ++ "/root";
    const isomnt = "/run/zigos-update/iso";
    var lb: [32]u8 = undefined;
    const isoz = arena.dupeZ(u8, iso) catch return 2;
    loadFsModules();
    const loopdev = loopAttach(isoz, &lb) orelse {
        out("\x1b[1;31mCannot open the downloaded ISO.\x1b[0m\n", .{});
        return 2;
    };
    if (!mountRo(loopdev, isomnt, "iso9660")) {
        if (std.posix.openZ(loopdev, .{ .ACCMODE = .RDONLY }, 0)) |fd| {
            _ = linux.ioctl(fd, 0x4C01, 0); // LOOP_CLR_FD
            std.posix.close(fd);
        } else |_| {}
        out("\x1b[1;31mCannot mount the downloaded ISO.\x1b[0m\n", .{});
        return 2;
    }
    defer _ = linux.umount2(isomnt, linux.MNT.DETACH);
    out("  Preparing the new system...\n", .{});
    {
        var d = std.fs.openDirAbsolute(work, .{}) catch return 2;
        d.deleteTree("root") catch {};
        d.close();
    }
    extractInitrd(isomnt ++ "/boot/initrd.zst", root) catch |e| {
        out("\x1b[1;31mCannot unpack the new system ({s}).\x1b[0m\n", .{@errorName(e)});
        return 2;
    };
    defer {
        var d = std.fs.openDirAbsolute(work, .{}) catch unreachable;
        d.deleteTree("root") catch {};
        d.close();
    }
    var lb2: [32]u8 = undefined;
    const usrloop = loopAttach(isomnt ++ "/zigos/usr.sqfs", &lb2) orelse return 2;
    if (!mountRo(usrloop, root ++ "/usr", "squashfs")) {
        out("\x1b[1;31mCannot open the new system files.\x1b[0m\n", .{});
        return 2;
    }
    defer _ = linux.umount2(root ++ "/usr", linux.MNT.DETACH);
    const binds = [_][2][:0]const u8{
        .{ isomnt, root ++ "/run/zigos-media" },
        .{ "/dev", root ++ "/dev" },
        .{ "/proc", root ++ "/proc" },
        .{ "/sys", root ++ "/sys" },
    };
    for (binds) |b| if (!bind(b[0], b[1])) {
        out("\x1b[1;31mCannot prepare {s}.\x1b[0m\n", .{b[1]});
        return 2;
    };
    defer for (binds) |b| {
        _ = linux.umount2(b[1], linux.MNT.DETACH);
    };

    out("  Installing...\n", .{});
    const pid = std.posix.fork() catch return 2;
    if (pid == 0) {
        if (!ok(linux.chroot(root))) linux.exit(120);
        std.posix.chdirZ("/") catch linux.exit(121);
        const argv = [_:null]?[*:0]const u8{ "/usr/sbin/zigos-install", "--update" };
        const envp = [_:null]?[*:0]const u8{ "PATH=/usr/sbin:/usr/bin:/sbin:/bin", "TERM=xterm-256color", "HOME=/root", "ZIGOS_ONLINE_UPDATE=1" };
        _ = linux.execve(argv[0].?, &argv, &envp);
        linux.exit(122);
    }
    const res = std.posix.waitpid(pid, 0);
    const code: u8 = if (std.posix.W.IFEXITED(res.status)) std.posix.W.EXITSTATUS(res.status) else 1;
    if (code != 0) {
        out("\n\x1b[1;31mThe update did not finish (code {d}). Your system was not changed.\x1b[0m\n", .{code});
        return 1;
    }
    std.fs.deleteFileAbsolute(avail_path) catch {};
    std.fs.deleteFileAbsolute(iso) catch {};
    out("\n\x1b[1;32mZig OS is updated to {s}. Restart the computer to finish.\x1b[0m\n", .{rel.tag});
    return 0;
}

pub fn main() u8 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var args = std.process.args();
    _ = args.next();
    const cmd = args.next() orelse "check";
    if (std.mem.eql(u8, cmd, "check")) return check(arena.allocator());
    if (std.mem.eql(u8, cmd, "watch")) return watch();
    if (std.mem.eql(u8, cmd, "timesync")) {
        if (!timesync.once(true)) return 1;
        timesync.addFlathub();
        return 0;
    }
    if (std.mem.eql(u8, cmd, "install")) {
        const r = args.next() orelse "";
        return install(arena.allocator(), std.mem.eql(u8, r, "--repair"));
    }
    if (std.mem.eql(u8, cmd, "unpack")) { // testing: unpack INITRD.zst DIR
        extractInitrd(args.next() orelse return 2, args.next() orelse return 2) catch |e| {
            errOut("{s}\n", .{@errorName(e)});
            return 1;
        };
        return 0;
    }
    if (std.mem.eql(u8, cmd, "newer")) { // testing: newer A B
        const a = args.next() orelse return 2;
        const b = args.next() orelse return 2;
        return if (newer(a, b)) 0 else 1;
    }
    errOut("usage: zigos-update check | watch | install [--repair]\n", .{});
    return 2;
}
