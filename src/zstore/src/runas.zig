//! Which account a store app runs as, decided BEFORE it starts (no retry after a failure).
//! The Zig OS desktop runs as admin; apps known to refuse admin (or that should never get it)
//! start as the normal account. Policy, first match wins:
//!   /etc/zigos/app-policy   lines "APP.ID user" or "APP.ID admin" (# comments), set by the owner
//!   anything else            the normal account (store apps never need admin; an app gets
//!                            admin only when the owner lists it as "admin")
const std = @import("std");
const linux = std.os.linux;
const alloc = std.heap.c_allocator;

const policy_path = "/etc/zigos/app-policy";

pub const Mode = enum { admin, user };

pub fn policy(id: []const u8) Mode {
    var b: [16384]u8 = undefined;
    if (std.fs.cwd().readFile(policy_path, &b)) |t| {
        var lines = std.mem.splitScalar(u8, t, '\n');
        while (lines.next()) |raw| {
            const l = std.mem.trim(u8, raw, " \t\r");
            if (l.len == 0 or l[0] == '#') continue;
            var it = std.mem.tokenizeAny(u8, l, " \t=");
            const app = it.next() orelse continue;
            const m = it.next() orelse continue;
            if (!std.mem.eql(u8, app, id)) continue;
            if (std.mem.eql(u8, m, "user")) return .user;
            if (std.mem.eql(u8, m, "admin")) return .admin;
        }
    } else |_| {}
    return .user;
}

fn fmtZ(comptime f: []const u8, args: anytype) [:0]u8 {
    return std.fmt.allocPrintSentinel(alloc, f, args, 0) catch @panic("out of memory");
}

const Account = struct { name: []const u8, uid: u32, gid: u32, home: []const u8 };

fn lookup(want: ?[]const u8) ?Account {
    const text = std.fs.cwd().readFileAlloc(alloc, "/etc/passwd", 1 << 20) catch return null;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |l| {
        var f: [8][]const u8 = undefined;
        var n: usize = 0;
        var fi = std.mem.splitScalar(u8, l, ':');
        while (fi.next()) |x| {
            if (n == f.len) break;
            f[n] = x;
            n += 1;
        }
        if (n < 6) continue;
        const uid = std.fmt.parseInt(u32, f[2], 10) catch continue;
        const gid = std.fmt.parseInt(u32, f[3], 10) catch continue;
        if (want) |w| {
            if (!std.mem.eql(u8, f[0], w)) continue;
        } else if (uid < 1000 or uid >= 60000) continue;
        if (uid == 0) continue;
        return .{ .name = f[0], .uid = uid, .gid = gid, .home = f[5] };
    }
    return null;
}

fn appendLine(path: []const u8, line: []const u8) bool {
    const f = std.fs.cwd().openFile(path, .{ .mode = .read_write }) catch return false;
    defer f.close();
    f.seekFromEnd(0) catch return false;
    f.writeAll(line) catch return false;
    return true;
}

/// The installed account (/etc/zigos/user), else the first normal one, else "user" (live USB).
fn account() ?Account {
    var b: [128]u8 = undefined;
    const t = std.fs.cwd().readFile("/etc/zigos/user", &b) catch "";
    const u = std.mem.trim(u8, t, " \n\r\t");
    if (u.len > 0 and !std.mem.eql(u8, u, "root")) if (lookup(u)) |p| return p;
    if (lookup(null)) |p| return p;
    if (!appendLine("/etc/passwd", "user:x:1500:1500:User:/home/user:/bin/sh\n")) return null;
    _ = appendLine("/etc/group", "user:x:1500:\n");
    _ = appendLine("/etc/shadow", "user:!:20000::::::\n");
    return lookup("user");
}

fn groupIds(user: []const u8, gid: u32, out: []u32) usize {
    out[0] = gid;
    var n: usize = 1;
    const text = std.fs.cwd().readFileAlloc(alloc, "/etc/group", 1 << 20) catch return n;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |l| {
        var fi = std.mem.splitScalar(u8, l, ':');
        const name = fi.next() orelse continue;
        _ = fi.next();
        const g = std.fmt.parseInt(u32, fi.next() orelse continue, 10) catch continue;
        const members = fi.next() orelse "";
        var member = false;
        var mi = std.mem.splitScalar(u8, members, ',');
        while (mi.next()) |m| if (std.mem.eql(u8, m, user)) {
            member = true;
        };
        // screen, sound, controllers, and the DVD drive (a movie player reads /dev/sr0)
        const wanted = for ([_][]const u8{ "video", "render", "audio", "input", "cdrom" }) |w| {
            if (std.mem.eql(u8, name, w)) break true;
        } else false;
        if ((member or wanted) and g != gid and n < out.len) {
            out[n] = g;
            n += 1;
        }
    }
    return n;
}

fn chown(path: [*:0]const u8, uid: u32, gid: u32) void {
    _ = linux.syscall5(.fchownat, @bitCast(@as(isize, linux.AT.FDCWD)), @intFromPtr(path), uid, gid, 0);
}

fn shareSocket(from: [:0]const u8, to: [:0]const u8, uid: u32, gid: u32) void {
    std.fs.cwd().deleteFile(to) catch {};
    if (std.fs.path.dirname(to)) |d| {
        std.fs.cwd().makePath(d) catch {};
        chown(fmtZ("{s}", .{d}).ptr, uid, gid);
    }
    if (linux.link(from.ptr, to.ptr) != 0) return;
    // admin (owner) and this account's group only, never every user
    chown(from.ptr, 0, gid);
    _ = linux.chmod(from.ptr, 0o660);
}

fn writeFile(path: []const u8, v: []const u8) void {
    const f = std.fs.cwd().openFile(path, .{ .mode = .write_only }) catch return;
    defer f.close();
    f.writeAll(v) catch {};
}

/// Becomes the normal account (screen, sound and the DVD drive shared) and runs
/// `flatpak run ID` in its own session bus. Only returns if that fails.
pub fn execAsUser(id: []const u8) u8 {
    const p = account() orelse return 1;
    // the Flatpak sandbox for a normal account needs user namespaces
    writeFile("/proc/sys/kernel/apparmor_restrict_unprivileged_userns", "0");
    writeFile("/proc/sys/kernel/unprivileged_userns_clone", "1");
    const home = fmtZ("{s}", .{p.home});
    std.fs.cwd().makePath(home) catch {};
    chown(home.ptr, p.uid, p.gid);
    const rt = fmtZ("/run/user/{d}", .{p.uid});
    std.fs.cwd().makePath(rt) catch {};
    chown(rt.ptr, p.uid, p.gid);
    _ = linux.chmod(rt.ptr, 0o700);
    const src_rt = std.posix.getenv("XDG_RUNTIME_DIR") orelse "/run/user/0";
    const wl = std.posix.getenv("WAYLAND_DISPLAY") orelse "wayland-0";
    for ([_][]const u8{ wl, "pipewire-0", "pulse/native" }) |s|
        shareSocket(fmtZ("{s}/{s}", .{ src_rt, s }), fmtZ("{s}/{s}", .{ rt, s }), p.uid, p.gid);
    if (std.posix.getenv("DISPLAY")) |d| if (std.mem.lastIndexOfScalar(u8, d, ':')) |k| {
        const num = d[k + 1 ..];
        const dot = std.mem.indexOfScalar(u8, num, '.') orelse num.len;
        const sock = fmtZ("/tmp/.X11-unix/X{s}", .{num[0..dot]});
        chown(sock.ptr, 0, p.gid);
        _ = linux.chmod(sock.ptr, 0o770);
        allowX(sock, p.name);
    };
    // DVD/CD drives: this account may read discs (VLC plays DVDs); nobody else
    for ([_][:0]const u8{ "/dev/sr0", "/dev/sr1", "/dev/sr2" }) |d| {
        std.fs.accessAbsolute(d, .{}) catch continue;
        chown(d.ptr, 0, p.gid);
        _ = linux.chmod(d.ptr, 0o660);
    }
    // files in the desktop's folders (/root/Videos, ...) can be opened by path; /root itself
    // stays unlistable
    _ = linux.chmod("/root", 0o711);
    var gids: [16]u32 = undefined;
    const ng = groupIds(p.name, p.gid, &gids);
    if (linux.setgroups(ng, &gids) != 0) return 1;
    if (linux.setgid(p.gid) != 0) return 1;
    if (linux.setuid(p.uid) != 0) return 1;
    std.posix.chdir(home) catch {};

    var env: std.ArrayList(?[*:0]const u8) = .empty;
    for ([_][]const u8{ "DISPLAY", "WAYLAND_DISPLAY", "XDG_SESSION_TYPE", "XDG_CURRENT_DESKTOP", "LANG", "LC_ALL", "TZ" }) |k|
        if (std.posix.getenv(k)) |v| env.append(alloc, fmtZ("{s}={s}", .{ k, v }).ptr) catch {};
    env.append(alloc, fmtZ("HOME={s}", .{p.home}).ptr) catch {};
    env.append(alloc, fmtZ("USER={s}", .{p.name}).ptr) catch {};
    env.append(alloc, fmtZ("LOGNAME={s}", .{p.name}).ptr) catch {};
    env.append(alloc, fmtZ("XDG_RUNTIME_DIR={s}", .{rt}).ptr) catch {};
    env.append(alloc, "PATH=/usr/local/bin:/usr/bin:/bin") catch {};
    env.append(alloc, fmtZ("XDG_DATA_DIRS={s}/.local/share/flatpak/exports/share:/var/lib/flatpak/exports/share:/usr/local/share:/usr/share", .{p.home}).ptr) catch {};
    env.append(alloc, null) catch {};
    const idz = fmtZ("{s}", .{id});
    var argv = [_:null]?[*:0]const u8{ "/usr/bin/dbus-run-session", "--", "/usr/bin/flatpak", "run", idz.ptr, null };
    _ = linux.execve(argv[0].?, &argv, @ptrCast(env.items.ptr));
    return 1;
}

/// Lets the normal account use the desktop's X server (Xwayland), like `xhost +SI:localuser:NAME`.
/// Without it X11 apps (VLC's window, ...) get "Authorization required". Only this one account
/// is let in, not every local user. Connecting as admin also starts Xwayland if it is not up yet.
fn allowX(sock: [:0]const u8, name: []const u8) void {
    const fd = std.posix.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0) catch return;
    defer std.posix.close(fd);
    var addr: linux.sockaddr.un = .{ .family = linux.AF.UNIX, .path = undefined };
    @memset(&addr.path, 0);
    if (sock.len >= addr.path.len) return;
    @memcpy(addr.path[0..sock.len], sock);
    std.posix.connect(fd, @ptrCast(&addr), @sizeOf(linux.sockaddr.un)) catch return;
    // a stuck X server must not hang the launch
    const tv = linux.timeval{ .sec = 10, .usec = 0 };
    std.posix.setsockopt(fd, linux.SOL.SOCKET, linux.SO.RCVTIMEO, std.mem.asBytes(&tv)) catch {};
    // connection setup: little-endian, protocol 11.0, no auth
    const setup = [12]u8{ 'l', 0, 11, 0, 0, 0, 0, 0, 0, 0, 0, 0 };
    _ = std.posix.write(fd, &setup) catch return;
    var head: [8]u8 = undefined;
    if (!readAll(fd, &head) or head[0] != 1) return;
    var rest = std.mem.readInt(u16, head[6..8], .little) * @as(usize, 4);
    var junk: [4096]u8 = undefined;
    while (rest > 0) {
        const n = std.posix.read(fd, junk[0..@min(rest, junk.len)]) catch return;
        if (n == 0) return;
        rest -= n;
    }
    // ChangeHosts(Insert, ServerInterpreted, "localuser\0NAME"), then GetInputFocus as a round trip
    var req: [256]u8 = undefined;
    const alen = 10 + name.len;
    if (alen > 200) return;
    const pad = (4 - alen % 4) % 4;
    const words: u16 = @intCast(2 + (alen + pad) / 4);
    req[0] = 109;
    req[1] = 0;
    std.mem.writeInt(u16, req[2..4], words, .little);
    req[4] = 5;
    req[5] = 0;
    std.mem.writeInt(u16, req[6..8], @intCast(alen), .little);
    @memcpy(req[8..17], "localuser");
    req[17] = 0;
    @memcpy(req[18 .. 18 + name.len], name);
    @memset(req[8 + alen .. 8 + alen + pad], 0);
    var len: usize = 8 + alen + pad;
    req[len..][0..4].* = .{ 43, 0, 1, 0 };
    len += 4;
    _ = std.posix.write(fd, req[0..len]) catch return;
    var reply: [32]u8 = undefined;
    _ = readAll(fd, &reply);
}

fn readAll(fd: std.posix.fd_t, buf: []u8) bool {
    var got: usize = 0;
    while (got < buf.len) {
        const n = std.posix.read(fd, buf[got..]) catch return false;
        if (n == 0) return false;
        got += n;
    }
    return true;
}
