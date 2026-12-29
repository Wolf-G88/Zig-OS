//! Starting the program while it is already open brings the open window to the
//! front. The open window listens on a socket only its own user can reach, so
//! this needs nothing in the background.
const std = @import("std");
const posix = std.posix;

/// Listens for later starts. -1 when this window can't be found by them.
pub var fd: posix.fd_t = -1;
var lock: posix.fd_t = -1;

/// What a later start hands over: the desktop's permission to come to the
/// front, which may be empty, and the page to show, which may be empty too.
pub const Call = struct {
    buf: [512]u8 = undefined,
    n: usize = 0,
    fn part(c: *const Call, first: bool) []const u8 {
        const s = c.buf[0..c.n];
        const i = std.mem.indexOfScalar(u8, s, '\n') orelse return "";
        return if (first) s[0..i] else s[i + 1 ..];
    }
    pub fn token(c: *const Call) []const u8 {
        return c.part(true);
    }
    pub fn page(c: *const Call) []const u8 {
        return c.part(false);
    }
};

/// True when an open window took the call, so this start has nothing to do.
pub fn handOver(page: []const u8) bool {
    return tryHandOver(page) catch false;
}

fn tryHandOver(page: []const u8) !bool {
    const dir = posix.getenv("XDG_RUNTIME_DIR") orelse return false;
    // One window for each desktop, should the user be signed in to several.
    var name: [64]u8 = undefined;
    const x11 = std.mem.eql(u8, posix.getenv("DEN_DISPLAY") orelse "", "x11");
    const wl = posix.getenv("WAYLAND_DISPLAY") orelse "";
    const display = try std.fmt.bufPrint(&name, "{s}", .{if (wl.len > 0 and !x11) wl else posix.getenv("DISPLAY") orelse return false});
    std.mem.replaceScalar(u8, display, '/', '_');
    var b: [256]u8 = undefined;
    const lock_path = try std.fmt.bufPrintZ(&b, "{s}/den-task-manager-{s}.lock", .{ dir, display });
    lock = try posix.openZ(lock_path, .{ .ACCMODE = .RDWR, .CREAT = true, .CLOEXEC = true }, 0o600);
    var sa: posix.sockaddr.un = .{ .path = @splat(0) };
    const path = try std.fmt.bufPrintZ(&sa.path, "{s}/den-task-manager-{s}.sock", .{ dir, display });

    // The system drops the lock when its owner ends, however it ends.
    if (posix.flock(lock, posix.LOCK.EX | posix.LOCK.NB)) {
        posix.unlinkZ(path) catch {};
        const s = try posix.socket(posix.AF.UNIX, posix.SOCK.SEQPACKET | posix.SOCK.CLOEXEC | posix.SOCK.NONBLOCK, 0);
        errdefer posix.close(s);
        try posix.bind(s, @ptrCast(&sa), @sizeOf(posix.sockaddr.un));
        try posix.listen(s, 4);
        fd = s;
        return false;
    } else |_| {}
    posix.close(lock);
    lock = -1;

    const s = try posix.socket(posix.AF.UNIX, posix.SOCK.SEQPACKET | posix.SOCK.CLOEXEC, 0);
    defer posix.close(s);
    // The other start may have come only a moment ago and not listen yet.
    for (0..20) |_| {
        if (posix.connect(s, @ptrCast(&sa), @sizeOf(posix.sockaddr.un))) break else |_| std.Thread.sleep(10 * std.time.ns_per_ms);
    } else return false;
    var m: [512]u8 = undefined;
    const token = posix.getenv("XDG_ACTIVATION_TOKEN") orelse "";
    _ = try posix.write(s, try std.fmt.bufPrint(&m, "{s}\n{s}", .{ token, page }));
    // A window that hangs or is suspended doesn't answer. Then a new one opens.
    var p = [1]posix.pollfd{.{ .fd = s, .events = posix.POLL.IN, .revents = 0 }};
    if (try posix.poll(&p, 1500) == 0) return false;
    return try posix.read(s, &m) == 1;
}

/// The next waiting call.
pub fn take() ?Call {
    const s = posix.accept(fd, null, null, posix.SOCK.CLOEXEC | posix.SOCK.NONBLOCK) catch return null;
    defer posix.close(s);
    var p = [1]posix.pollfd{.{ .fd = s, .events = posix.POLL.IN, .revents = 0 }};
    _ = posix.poll(&p, 100) catch return null;
    var c: Call = .{};
    c.n = posix.read(s, &c.buf) catch return null;
    if (c.n == 0) return null;
    _ = posix.write(s, "k") catch return null; // it gave up waiting and opened its own
    return c;
}
