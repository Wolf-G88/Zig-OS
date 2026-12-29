//! What can be done to processes and services. Each action goes to exactly the
//! process that was chosen, even if its number was reused in the meantime.
const std = @import("std");
const posix = std.posix;
const linux = std.os.linux;
const sys = @import("sys.zig");
const apps = @import("apps.zig");
const gpa = std.heap.c_allocator;

extern fn setpriority(which: c_int, who: c_uint, prio: c_int) c_int;

pub const Target = struct { pid: i32, start: u64 };
pub const What = union(enum) { end, kill, pause, cont, nice: i32 };

var msg_buf: [256]u8 = undefined;
pub var msg: []const u8 = "";
pub var msg_bad = false;
pub fn say(is_bad: bool, comptime f: []const u8, a: anytype) void {
    msg_bad = is_bad;
    msg = std.fmt.bufPrint(&msg_buf, f, a) catch "";
}

fn startOf(pid: i32) ?u64 {
    var pb: [32]u8 = undefined;
    var b: [1024]u8 = undefined;
    const s = sys.slurp(posix.AT.FDCWD, std.fmt.bufPrintZ(&pb, "/proc/{d}/stat", .{pid}) catch return null, &b) orelse return null;
    const z = std.mem.lastIndexOfScalar(u8, s, ')') orelse return null;
    var it = std.mem.tokenizeScalar(u8, s[z + 1 ..], ' ');
    for (0..19) |_| _ = it.next() orelse return null;
    return std.fmt.parseInt(u64, it.next() orelse return null, 10) catch null;
}

const Result = enum { ok, gone, denied, failed };
fn one(t: Target, what: What) Result {
    // The handle keeps pointing at the same process whatever happens to its number.
    const h = linux.pidfd_open(t.pid, 0);
    if (sys.err(h) != .SUCCESS) return if (sys.err(h) == .SRCH) .gone else .failed;
    const fd: posix.fd_t = @intCast(h);
    defer posix.close(fd);
    if (startOf(t.pid) != t.start) return .gone;
    const sig: i32 = switch (what) {
        .end => posix.SIG.TERM,
        .kill => posix.SIG.KILL,
        .pause => posix.SIG.STOP,
        .cont => posix.SIG.CONT,
        .nice => |n| {
            if (setpriority(0, @intCast(t.pid), n) == 0) return .ok;
            return switch (@as(posix.E, @enumFromInt(std.c._errno().*))) {
                .ACCES, .PERM => .denied,
                .SRCH => .gone,
                else => .failed,
            };
        },
    };
    return switch (sys.err(linux.syscall4(.pidfd_send_signal, @intCast(fd), @intCast(sig), 0, 0))) {
        .SUCCESS => .ok,
        .PERM => .denied,
        .SRCH => .gone,
        else => .failed,
    };
}

pub fn run(list: []const Target, what: What, name: []const u8) void {
    var denied: usize = 0;
    var ok: usize = 0;
    var gone: usize = 0;
    var first_denied: Target = undefined;
    for (list) |t| {
        if (t.pid <= 1) {
            denied += 1;
            continue;
        }
        switch (one(t, what)) {
            .ok => ok += 1,
            .gone => gone += 1,
            .denied => {
                if (denied == 0) first_denied = t;
                denied += 1;
            },
            .failed => {},
        }
    }
    if (denied == 1 and list.len == 1 and list[0].pid > 1) return asRoot(first_denied, what, name);
    if (ok > 0) return switch (what) {
        .end => say(false, "Asked {s} to close", .{name}),
        .kill => say(false, "Ended {s}", .{name}),
        .pause => say(false, "Suspended {s}", .{name}),
        .cont => say(false, "Resumed {s}", .{name}),
        .nice => |n| say(false, "Priority of {s} is now nice {d}", .{ name, n }),
    };
    if (gone > 0) return say(false, "{s} had already ended", .{name});
    say(true, "Not allowed for {s}", .{name});
}

/// Someone else's process: the desktop asks for the administrator password.
fn asRoot(t: Target, what: What, name: []const u8) void {
    if (!apps.inPath("pkexec")) return say(true, "{s} needs administrator rights, and pkexec is not installed", .{name});
    var pb: [16]u8 = undefined;
    var nb: [16]u8 = undefined;
    const pid = std.fmt.bufPrintZ(&pb, "{d}", .{t.pid}) catch return;
    const r = switch (what) {
        .nice => |n| apps.spawn(&.{ "pkexec", "renice", "-n", std.fmt.bufPrintZ(&nb, "{d}", .{n}) catch return, "-p", pid }, false),
        else => apps.spawn(&.{ "pkexec", "kill", switch (what) {
            .end => "-TERM",
            .kill => "-KILL",
            .pause => "-STOP",
            else => "-CONT",
        }, pid }, false),
    };
    if (r == null) say(true, "Could not start pkexec", .{}) else say(false, "{s} needs administrator rights, asking for the password", .{name});
}

/// Shows the program's file in Den Penthouse, or in the default file manager
/// where that is not installed.
pub fn location(pid: i32, name: []const u8) void {
    var pb: [32]u8 = undefined;
    var b: [std.fs.max_path_bytes]u8 = undefined;
    const link = std.fmt.bufPrint(&pb, "/proc/{d}/exe", .{pid}) catch return;
    var p: []const u8 = posix.readlink(link, &b) catch return say(true, "The file behind {s} is only visible to its owner", .{name});
    if (std.mem.endsWith(u8, p, " (deleted)")) p = p[0 .. p.len - 10];
    if (apps.inPath("penthouse")) {
        const z = gpa.dupeZ(u8, p) catch return;
        defer gpa.free(z);
        _ = apps.spawn(&.{ "penthouse", "--select", z }, false);
        return say(false, "Opened in Den Penthouse: {s}", .{p[0..@min(p.len, 180)]});
    }
    const z = gpa.dupeZ(u8, std.fs.path.dirname(p) orelse "/") catch return;
    defer gpa.free(z);
    if (apps.inPath("zfiles")) { // the file manager of Zig OS
        _ = apps.spawn(&.{ "zfiles", z }, false) orelse return say(true, "Could not open the folder", .{});
        return say(false, "Opened in Files: {s}", .{z[0..@min(z.len, 180)]});
    }
    if (!apps.inPath("xdg-open")) return say(true, "No file manager found to open {s}", .{z[0..@min(z.len, 180)]});
    _ = apps.spawn(&.{ "xdg-open", z }, false) orelse return say(true, "Could not open the folder", .{});
    say(false, "Den Penthouse is not installed, opened in the default file manager", .{});
}

// ---------------------------------------------------------------- services

/// `unit` is the exact name systemd wants, `name` the readable one.
pub const Service = struct { unit: []const u8, name: []const u8, active: []const u8, sub: []const u8, desc: []const u8, user: bool };
pub var services: std.ArrayList(Service) = .empty;
var texts: [2][]u8 = .{ &.{}, &.{} };
var names = std.heap.ArenaAllocator.init(gpa);
pub const Job = struct { pid: i32 = 0, fd: posix.fd_t = -1, out: std.ArrayList(u8) = .empty };
pub var jobs: [2]Job = .{ .{}, .{} };
pub var service_note: []const u8 = "";
/// Set when a service was started or stopped, so the list is read again.
var watch: i32 = 0;

pub fn listServices() void {
    if (!apps.inPath("systemctl")) {
        service_note = "This system does not use systemd, so there is no service list.";
        return;
    }
    for (&jobs, 0..) |*j, i| {
        if (j.fd >= 0) continue;
        const r = apps.spawn(&.{ "systemctl", if (i == 0) "--system" else "--user", "--no-pager", "--no-legend", "--plain", "--full", "--all", "--type=service", "list-units" }, true) orelse continue;
        j.* = .{ .pid = r.pid, .fd = r.fd };
    }
    service_note = "Reading the service list";
}

/// Takes what systemctl has written so far. Returns true when a list is complete.
pub fn readJob(i: usize) bool {
    const j = &jobs[i];
    var b: [8192]u8 = undefined;
    const n = posix.read(j.fd, &b) catch 0;
    if (n > 0 and j.out.items.len < 1 << 20) {
        j.out.appendSlice(gpa, b[0..n]) catch {};
        return false;
    }
    posix.close(j.fd);
    j.fd = -1;
    gpa.free(texts[i]);
    texts[i] = j.out.toOwnedSlice(gpa) catch &.{};
    rebuild();
    return true;
}

/// Removes ".service" and turns systemd's \x2d back into the dash it stands for.
fn plain(out: []u8, unit: []const u8) []const u8 {
    const u = unit[0 .. unit.len - ".service".len];
    var n: usize = 0;
    var i: usize = 0;
    while (i < u.len) : (n += 1) {
        out[n] = u[i];
        if (u[i] == '\\' and i + 4 <= u.len and u[i + 1] == 'x') {
            const v = std.fmt.parseInt(u8, u[i + 2 ..][0..2], 16) catch 0;
            if (v >= 32 and v != 127) {
                out[n] = v;
                i += 3;
            }
        }
        i += 1;
    }
    return out[0..n];
}

fn rebuild() void {
    services.clearRetainingCapacity();
    _ = names.reset(.retain_capacity);
    for (texts, 0..) |t, i| {
        var it = std.mem.splitScalar(u8, t, '\n');
        while (it.next()) |l| {
            var f = std.mem.tokenizeScalar(u8, l, ' ');
            const unit = f.next() orelse continue;
            const load = f.next() orelse continue;
            if (std.mem.eql(u8, load, "not-found") or !std.mem.endsWith(u8, unit, ".service")) continue;
            const active = f.next() orelse continue;
            const sub = f.next() orelse continue;
            const room = names.allocator().alloc(u8, unit.len) catch return;
            services.append(gpa, .{ .unit = unit, .name = plain(room, unit), .active = active, .sub = sub, .desc = std.mem.trim(u8, f.rest(), " "), .user = i == 1 }) catch return;
        }
    }
    service_note = if (services.items.len == 0) "systemd gave no list of services." else "";
}

pub fn dropServices() void {
    for (&texts) |*t| {
        gpa.free(t.*);
        t.* = &.{};
    }
    services.clearAndFree(gpa);
    _ = names.reset(.free_all);
}

pub fn service(verb: [:0]const u8, unit: []const u8, name: []const u8, user: bool) void {
    const z = gpa.dupeZ(u8, unit) catch return;
    defer gpa.free(z);
    const r = apps.spawn(&.{ "systemctl", if (user) "--user" else "--system", verb, z }, false) orelse return say(true, "Could not start systemctl", .{});
    watch = r.pid;
    say(false, "systemctl {s} {s}", .{ verb, name[0..@min(name.len, 180)] });
}

/// Collects helpers that have finished.
pub fn reap() bool {
    var again = false;
    while (true) {
        var st: u32 = 0;
        const pid = linux.waitpid(-1, &st, linux.W.NOHANG);
        if (sys.err(pid) != .SUCCESS or pid == 0) return again;
        if (pid == watch) {
            watch = 0;
            again = true;
            if (st != 0) say(true, "The service did not change. systemctl gave exit code {d}", .{(st >> 8) & 255});
        }
    }
}

test "service names read as people write them" {
    var b: [64]u8 = undefined;
    try std.testing.expectEqualStrings("app-gnome-keyring-ssh@autostart", plain(&b, "app-gnome\\x2dkeyring\\x2dssh@autostart.service"));
    try std.testing.expectEqualStrings("ssh", plain(&b, "ssh.service"));
    try std.testing.expectEqualStrings("odd\\x2", plain(&b, "odd\\x2.service"));
    try std.testing.expectEqualStrings("odd\\xzz", plain(&b, "odd\\xzz.service"));
    try std.testing.expectEqualStrings("odd\\x00", plain(&b, "odd\\x00.service"));
}

test "acts on the right process only" {
    const r = apps.spawn(&.{ "sleep", "30" }, false).?;
    defer _ = linux.waitpid(r.pid, @constCast(&@as(u32, 0)), 0);
    const st = startOf(r.pid).?;
    try std.testing.expectEqual(.gone, one(.{ .pid = r.pid, .start = st + 1 }, .kill));
    try std.testing.expectEqual(.ok, one(.{ .pid = r.pid, .start = st }, .pause));
    std.Thread.sleep(50_000_000);
    var b: [1024]u8 = undefined;
    var pb: [32]u8 = undefined;
    const s = sys.slurp(posix.AT.FDCWD, try std.fmt.bufPrintZ(&pb, "/proc/{d}/stat", .{r.pid}), &b).?;
    try std.testing.expect(std.mem.indexOf(u8, s, ") T ") != null);
    try std.testing.expectEqual(.ok, one(.{ .pid = r.pid, .start = st }, .cont));
    try std.testing.expectEqual(.ok, one(.{ .pid = r.pid, .start = st }, .{ .nice = 10 }));
    try std.testing.expectEqual(.ok, one(.{ .pid = r.pid, .start = st }, .kill));
}
