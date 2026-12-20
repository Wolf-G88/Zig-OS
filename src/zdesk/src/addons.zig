//! Optional add-ons (for example the Game Store in /opt/zigos-games) hook into the desktop
//! with one small file, /opt/<name>/zigos-addon.conf. /opt survives Zig OS updates, so an
//! add-on keeps its menu entry and start-up step without touching /usr or /etc:
//!   name=Game Store                          app menu entry (under App Store)
//!   exec=/opt/zigos-games/bin/zgames         what the menu entry starts
//!   boot=/opt/zigos-games/addon-boot         run at start-up before devices start (zdesk --addons-boot)
//!   runner=/opt/zigos-games/bin/zgames --run starts this add-on's Flathub apps ("Your apps",
//!                                            desktop shortcuts) instead of zstore --run
//!   apps=/opt/zigos-games/share/apps.list    those apps' ids, one per line
const std = @import("std");

pub const max = 6;
const Str = struct {
    b: [192]u8 = undefined,
    n: usize = 0,
    fn set(s: *Str, v: []const u8) void {
        s.n = @min(v.len, s.b.len);
        @memcpy(s.b[0..s.n], v[0..s.n]);
    }
    pub fn get(s: *const Str) []const u8 {
        return s.b[0..s.n];
    }
};
pub const Addon = struct { name: Str = .{}, exec: Str = .{}, boot: Str = .{}, runner: Str = .{}, apps: Str = .{} };
pub var list: [max]Addon = undefined;
pub var count: usize = 0;

pub fn scan() void {
    count = 0;
    var d = std.fs.openDirAbsolute("/opt", .{ .iterate = true }) catch return;
    defer d.close();
    var it = d.iterate();
    while (it.next() catch null) |e| {
        if (count >= max) break;
        if (e.kind != .directory) continue;
        var pb: [256]u8 = undefined;
        const p = std.fmt.bufPrint(&pb, "/opt/{s}/zigos-addon.conf", .{e.name}) catch continue;
        var buf: [2048]u8 = undefined;
        const f = std.fs.openFileAbsolute(p, .{}) catch continue;
        defer f.close();
        const n = f.readAll(&buf) catch continue;
        var a: Addon = .{};
        var lines = std.mem.splitScalar(u8, buf[0..n], '\n');
        while (lines.next()) |raw| {
            const line = std.mem.trim(u8, raw, " \r\t");
            const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
            const k = std.mem.trim(u8, line[0..eq], " ");
            const v = std.mem.trim(u8, line[eq + 1 ..], " ");
            if (std.mem.eql(u8, k, "name")) a.name.set(v);
            if (std.mem.eql(u8, k, "exec")) a.exec.set(v);
            if (std.mem.eql(u8, k, "boot")) a.boot.set(v);
            if (std.mem.eql(u8, k, "runner")) a.runner.set(v);
            if (std.mem.eql(u8, k, "apps")) a.apps.set(v);
        }
        if (a.name.n == 0 and a.boot.n == 0 and a.runner.n == 0) continue;
        list[count] = a;
        count += 1;
    }
    std.mem.sort(Addon, list[0..count], {}, struct {
        fn lt(_: void, x: Addon, y: Addon) bool {
            return std.mem.lessThan(u8, x.name.get(), y.name.get());
        }
    }.lt);
}

/// The command that starts Flathub app `id`, if an add-on looks after it.
pub fn runnerFor(id: []const u8, out: []u8) ?[]const u8 {
    scan();
    for (list[0..count]) |*a| {
        if (a.runner.n == 0 or a.apps.n == 0) continue;
        var buf: [16384]u8 = undefined;
        const f = std.fs.openFileAbsolute(a.apps.get(), .{}) catch continue;
        defer f.close();
        const n = f.readAll(&buf) catch continue;
        var lines = std.mem.splitScalar(u8, buf[0..n], '\n');
        while (lines.next()) |l| if (std.mem.eql(u8, std.mem.trim(u8, l, " \r\t"), id))
            return std.fmt.bufPrint(out, "{s} {s}", .{ a.runner.get(), id }) catch null;
    }
    return null;
}

/// `zdesk --addons-boot`: run every add-on's start-up step, one after the other, each with
/// its own log in /var/log/zigos-addon-<n>.log. Called by session.sh before udevd starts.
pub fn bootAll() void {
    // safe mode starts without add-ons (a broken add-on driver must not stop the desktop)
    if (@import("main.zig").safeMode()) return;
    scan();
    for (list[0..count], 0..) |*a, i| {
        if (a.boot.n == 0) continue;
        var lb: [64]u8 = undefined;
        const log = std.fmt.bufPrint(&lb, "/var/log/zigos-addon-{d}.log", .{i}) catch continue;
        var cb: [512]u8 = undefined;
        const cmd = std.fmt.bufPrint(&cb, "{s} > {s} 2>&1", .{ a.boot.get(), log }) catch continue;
        var child = std.process.Child.init(&.{ "/bin/sh", "-c", cmd }, std.heap.page_allocator);
        child.spawn() catch continue;
        _ = child.wait() catch {};
    }
}
