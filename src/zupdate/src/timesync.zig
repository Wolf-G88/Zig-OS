//! Set the clock from the internet (the HTTP "Date" header, plain http so a wrong clock can't
//! break it the way it breaks https). Many PCs keep the hardware clock in local time (Windows does),
//! which puts Linux hours off and makes https downloads (Flathub, updates) fail.
const std = @import("std");
const linux = std.os.linux;

const servers = [_][]const u8{
    "http://detectportal.firefox.com/success.txt",
    "http://connectivitycheck.gstatic.com/generate_204",
    "http://www.msftconnecttest.com/connecttest.txt",
};

fn month(m: []const u8) ?u8 {
    const names = [_][]const u8{ "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" };
    for (names, 1..) |n, i| if (std.mem.eql(u8, n, m)) return @intCast(i);
    return null;
}

/// "Sun, 20 Dec 2026 20:19:34 GMT" -> seconds since 1970
pub fn parseDate(s: []const u8) ?i64 {
    var it = std.mem.tokenizeAny(u8, s, " ,:");
    _ = it.next() orelse return null; // weekday
    const d = std.fmt.parseInt(u8, it.next() orelse return null, 10) catch return null;
    const mo = month(it.next() orelse return null) orelse return null;
    const y = std.fmt.parseInt(i64, it.next() orelse return null, 10) catch return null;
    const hh = std.fmt.parseInt(i64, it.next() orelse return null, 10) catch return null;
    const mm = std.fmt.parseInt(i64, it.next() orelse return null, 10) catch return null;
    const ss = std.fmt.parseInt(i64, it.next() orelse return null, 10) catch return null;
    if (y < 2024 or d < 1 or d > 31) return null;
    // days from civil (Howard Hinnant)
    const yy = if (mo <= 2) y - 1 else y;
    const era = @divFloor(yy, 400);
    const yoe = yy - era * 400;
    const mp: i64 = if (mo > 2) mo - 3 else mo + 9;
    const doy = @divFloor(153 * mp + 2, 5) + d - 1;
    const doe = yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + doy;
    const days = era * 146097 + doe - 719468;
    return days * 86400 + hh * 3600 + mm * 60 + ss;
}

fn fetchDate(url: []const u8) ?i64 {
    var client: std.http.Client = .{ .allocator = std.heap.page_allocator };
    defer client.deinit();
    const uri = std.Uri.parse(url) catch return null;
    var req = client.request(.HEAD, uri, .{ .redirect_behavior = .unhandled, .keep_alive = false }) catch return null;
    defer req.deinit();
    req.sendBodiless() catch return null;
    const resp = req.receiveHead(&.{}) catch return null;
    var hi = resp.head.iterateHeaders();
    while (hi.next()) |h| if (std.ascii.eqlIgnoreCase(h.name, "date")) return parseDate(h.value);
    return null;
}

/// One try over the servers; true when the clock is right (set or already close).
pub fn once(log: bool) bool {
    var list: [4][]const u8 = undefined;
    var n: usize = 0;
    if (std.posix.getenv("ZIGOS_TIME_URL")) |u| {
        list[0] = u;
        n = 1;
    } else for (servers) |s| {
        list[n] = s;
        n += 1;
    }
    for (list[0..n]) |url| {
        const t = fetchDate(url) orelse continue;
        const now = std.time.timestamp();
        if (@abs(t - now) > 30) {
            const ts = linux.timespec{ .sec = @intCast(t), .nsec = 0 };
            const rc = linux.clock_settime(@intFromEnum(linux.CLOCK.REALTIME), &ts);
            if (log) std.debug.print("clock was {d} s off; set from {s} ({s})\n", .{ t - now, url, if (rc == 0) "ok" else "failed" });
        } else if (log) std.debug.print("clock is right ({s})\n", .{url});
        return true;
    }
    return false;
}

/// Try every 15 s for up to 30 min (waits for Wi-Fi), then make sure the Flathub source exists.
pub fn untilDone() void {
    var k: u32 = 0;
    while (k < 120) : (k += 1) {
        if (once(true)) break;
        std.Thread.sleep(15 * std.time.ns_per_s);
    }
    addFlathub();
}

/// The App Store needs the Flathub source; add it if missing (needs the right clock for https).
pub fn addFlathub() void {
    std.fs.accessAbsolute("/usr/bin/flatpak", .{}) catch return;
    var ch = std.process.Child.init(&.{ "/usr/bin/flatpak", "remote-add", "--system", "--if-not-exists", "flathub", "https://dl.flathub.org/repo/flathub.flatpakrepo" }, std.heap.page_allocator);
    ch.stdin_behavior = .Ignore;
    _ = ch.spawnAndWait() catch {};
}
