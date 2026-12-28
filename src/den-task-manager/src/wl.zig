//! A small Wayland client that speaks the wire protocol directly, so the
//! program needs no libwayland or libxkbcommon.
const std = @import("std");
const posix = std.posix;
const linux = std.os.linux;
const win_ = @import("win.zig");
const xkb = @import("xkb.zig");
const sys = @import("sys.zig");
const Event = win_.Event;
const gpa = std.heap.c_allocator;
const W = @This();

const Global = enum { wl_compositor, wl_shm, xdg_wm_base, wl_seat, wp_cursor_shape_manager_v1, wp_viewporter, wp_fractional_scale_manager_v1, xdg_activation_v1 };
/// The newest version of each this file understands.
const versions = [_]u32{ 4, 1, 6, 5, 1, 1, 1, 1 };

fd: posix.fd_t,
out: std.ArrayList(u8) = .empty,
in: std.ArrayList(u8) = .empty,
head: usize = 0,
fds: std.ArrayList(posix.fd_t) = .empty,
queue: std.ArrayList(Event) = .empty,
queue_head: usize = 0,
ids: u32 = 3,
free: std.ArrayList(u32) = .empty,
glob: [versions.len]u32 = @splat(0),
sync_id: u32 = 0,
surface: u32 = 0,
xdg: u32 = 0,
top: u32 = 0,
viewport: u32 = 0,
frac: u32 = 0,
pointer: u32 = 0,
keyboard: u32 = 0,
shape: u32 = 0,
arrow: u32 = 0, // own cursor picture, for desktops without cursor shapes
scale: f32 = 1,
title: []const u8 = "",
size: [2]i32 = .{ 0, 0 }, // logical
configured: bool = false,
pending: [2]i32 = .{ 0, 0 },
frame: u32 = 0,
hidden: bool = false,
suspended: bool = false,
maxed: bool = false,
// pixels
bufs: [2]Buffer = .{ .{}, .{} },
at: usize = 0,
buf: [2]i32 = .{ 0, 0 },
damage: bool = false,
// input
serial: u32 = 0,
enter_serial: u32 = 0,
ptr: [2]i32 = @splat(0),
cur: win_.Cursor = .arrow,
steps: i32 = 0,
axis: f32 = 0,
click_time: u32 = 0,
click_at: [2]i32 = @splat(-99),
keys: xkb = .{},
mods: u32 = 0,
group: u32 = 0,
focused: bool = false,
rate: i32 = 25,
delay: i32 = 500,
held: ?u32 = null,
next_rep: i64 = 0,

/// Most desktops copy the pixels and hand the buffer back at once, so one is
/// enough. The second is only made for those that keep it until the next frame.
const Buffer = struct { id: u32 = 0, fd: posix.fd_t = -1, busy: bool = false };

const Args = struct {
    b: [512]u8 = undefined,
    n: usize = 8,
    fn u(a: *Args, v: u32) void {
        std.mem.writeInt(u32, a.b[a.n..][0..4], v, .little);
        a.n += 4;
    }
    fn s(a: *Args, v: []const u8) void {
        a.u(@intCast(v.len + 1));
        @memcpy(a.b[a.n..][0..v.len], v);
        const to = std.mem.alignForward(usize, a.n + v.len + 1, 4);
        @memset(a.b[a.n + v.len .. to], 0);
        a.n = to;
    }
};
fn send(w: *W, obj: u32, op: u16, a: *Args) void {
    std.mem.writeInt(u32, a.b[0..4], obj, .little);
    std.mem.writeInt(u32, a.b[4..8], (@as(u32, @intCast(a.n)) << 16) | op, .little);
    w.out.appendSlice(gpa, a.b[0..a.n]) catch @panic("oom");
}
fn req(w: *W, obj: u32, op: u16, args: []const u32) void {
    var a: Args = .{};
    for (args) |v| a.u(v);
    w.send(obj, op, &a);
}
fn id(w: *W) u32 {
    if (w.free.pop()) |v| return v;
    defer w.ids += 1;
    return w.ids;
}
fn g(w: *const W, x: Global) u32 {
    return w.glob[@intFromEnum(x)];
}

pub fn flush(w: *W) !void {
    var o: usize = 0;
    while (o < w.out.items.len) o += try posix.write(w.fd, w.out.items[o..]);
    w.out.clearRetainingCapacity();
}

fn sendFd(w: *W, obj: u32, op: u16, a: *Args, f: posix.fd_t) !void {
    try w.flush();
    w.send(obj, op, a);
    var ctl: [24]u8 align(8) = @splat(0);
    std.mem.writeInt(u64, ctl[0..8], 20, .little);
    std.mem.writeInt(u32, ctl[8..12], posix.SOL.SOCKET, .little);
    std.mem.writeInt(u32, ctl[12..16], 1, .little); // SCM_RIGHTS
    std.mem.writeInt(i32, ctl[16..20], f, .little);
    const iov = [1]posix.iovec_const{.{ .base = w.out.items.ptr, .len = w.out.items.len }};
    const m: posix.msghdr_const = .{ .name = null, .namelen = 0, .iov = &iov, .iovlen = 1, .control = &ctl, .controllen = ctl.len, .flags = 0 };
    if (try posix.sendmsg(w.fd, &m, 0) != w.out.items.len) return error.ShortWrite;
    w.out.clearRetainingCapacity();
}

fn fill(w: *W) !void {
    if (w.head == w.in.items.len) {
        w.in.clearRetainingCapacity();
        w.head = 0;
    }
    var b: [4096]u8 = undefined;
    var ctl: [128]u8 align(8) = undefined;
    var iov = [1]posix.iovec{.{ .base = &b, .len = b.len }};
    var m: linux.msghdr = .{ .name = null, .namelen = 0, .iov = &iov, .iovlen = 1, .control = &ctl, .controllen = ctl.len, .flags = 0 };
    const rc = linux.recvmsg(w.fd, &m, linux.MSG.CMSG_CLOEXEC);
    switch (sys.err(rc)) {
        .SUCCESS => {},
        .INTR, .AGAIN => return,
        else => return error.Disconnected,
    }
    if (rc == 0) return error.Disconnected;
    var o: usize = 0;
    while (o + 16 <= m.controllen) {
        const len: usize = @intCast(std.mem.readInt(u64, ctl[o..][0..8], .little));
        if (len < 16 or o + len > m.controllen) break;
        if (std.mem.readInt(u32, ctl[o + 12 ..][0..4], .little) == 1) {
            var i = o + 16;
            while (i + 4 <= o + len) : (i += 4) try w.fds.append(gpa, std.mem.readInt(i32, ctl[i..][0..4], .little));
        }
        o += std.mem.alignForward(usize, len, 8);
    }
    try w.in.appendSlice(gpa, b[0..rc]);
}

const In = struct {
    d: []const u8,
    fn u(r: *In) u32 {
        if (r.d.len < 4) return 0;
        defer r.d = r.d[4..];
        return std.mem.readInt(u32, r.d[0..4], .little);
    }
    fn i(r: *In) i32 {
        return @bitCast(r.u());
    }
    fn fixed(r: *In) f32 {
        return @as(f32, @floatFromInt(r.i())) / 256;
    }
    fn s(r: *In) []const u8 {
        const n = r.u();
        const e = std.mem.alignForward(usize, n, 4);
        if (n == 0 or e > r.d.len) return "";
        defer r.d = r.d[e..];
        return r.d[0 .. n - 1];
    }
};

fn push(w: *W, e: Event) void {
    w.queue.append(gpa, e) catch {};
}

/// Handles one complete message if there is one.
fn message(w: *W) !bool {
    const d = w.in.items[w.head..];
    if (d.len < 8) return false;
    const obj = std.mem.readInt(u32, d[0..4], .little);
    const w2 = std.mem.readInt(u32, d[4..8], .little);
    const len = w2 >> 16;
    if (len < 8) return error.Protocol;
    if (d.len < len) return false;
    w.head += len;
    var r: In = .{ .d = d[8..len] };
    try w.event(obj, @truncate(w2), &r);
    return true;
}

fn event(w: *W, obj: u32, op: u16, r: *In) !void {
    if (obj == 1) {
        if (op == 0) {
            const o = r.u();
            const code = r.u();
            std.debug.print("den-task-manager: wayland object {d}, error {d}: {s}\n", .{ o, code, r.s() });
            return error.Protocol;
        }
        w.free.append(gpa, r.u()) catch {};
        return;
    }
    if (obj == 2) {
        if (op != 0) return;
        const name = r.u();
        const kind = std.meta.stringToEnum(Global, r.s()) orelse return;
        const slot = &w.glob[@intFromEnum(kind)];
        if (slot.* != 0) return;
        const v = @min(r.u(), versions[@intFromEnum(kind)]);
        slot.* = w.id();
        var a: Args = .{};
        a.u(name);
        a.s(@tagName(kind));
        a.u(v);
        a.u(slot.*);
        w.send(2, 0, &a);
        return;
    }
    if (obj == w.sync_id) {
        w.sync_id = 0;
    } else if (obj == w.frame) {
        w.frame = 0;
        w.setHidden();
    } else if (obj == w.bufs[0].id or obj == w.bufs[1].id) {
        w.bufs[if (obj == w.bufs[0].id) 0 else 1].busy = false;
    } else if (obj == w.g(.xdg_wm_base)) {
        w.req(obj, 3, &.{r.u()});
    } else if (obj == w.g(.wl_seat)) {
        if (op != 0) return;
        const caps = r.u();
        // Unplugged: the old objects stay silent even when a device comes back.
        if (caps & 1 == 0 and w.pointer != 0) {
            if (w.shape != 0) w.req(w.shape, 0, &.{});
            w.req(w.pointer, 1, &.{});
            w.pointer = 0;
            w.shape = 0;
        }
        if (caps & 2 == 0 and w.keyboard != 0) {
            w.req(w.keyboard, 0, &.{});
            w.keyboard = 0;
            w.held = null;
            w.focused = false;
            w.mods = 0;
        }
        if (caps & 1 != 0 and w.pointer == 0) {
            w.pointer = w.id();
            w.req(obj, 0, &.{w.pointer});
            if (w.g(.wp_cursor_shape_manager_v1) != 0) {
                w.shape = w.id();
                w.req(w.g(.wp_cursor_shape_manager_v1), 1, &.{ w.shape, w.pointer });
            }
        }
        if (caps & 2 != 0 and w.keyboard == 0) {
            w.keyboard = w.id();
            w.req(obj, 1, &.{w.keyboard});
        }
    } else if (obj == w.xdg) {
        w.req(w.xdg, 4, &.{r.u()});
        const n = if (w.pending[0] > 0) w.pending else w.size;
        // Shown again: the desktop kept none of the old picture.
        if (!w.configured) w.push(.expose);
        w.configured = true;
        w.size = n;
        w.push(.{ .resize = w.pixels() });
    } else if (obj == w.top) {
        if (op == 1) w.push(.close);
        if (op != 0) return;
        w.pending = .{ r.i(), r.i() };
        var max = false;
        w.suspended = false;
        var n = r.u() / 4;
        while (n > 0) : (n -= 1) switch (r.u()) {
            1, 2 => max = true,
            9 => w.suspended = true,
            else => {},
        };
        if (max != w.maxed) w.push(.{ .maximized = max });
        w.maxed = max;
        w.setHidden();
    } else if (obj == w.frac) {
        w.scale = @as(f32, @floatFromInt(r.u())) / 120;
        w.push(.{ .scale = w.scale });
        if (w.configured) w.push(.{ .resize = w.pixels() });
    } else if (obj == w.pointer) {
        try w.pointerEvent(op, r);
    } else if (obj == w.keyboard) {
        try w.keyEvent(op, r);
    }
}

fn pixels(w: *W) [2]i32 {
    var o: [2]i32 = undefined;
    for (&o, w.size) |*p, v| p.* = @intFromFloat(@round(@as(f32, @floatFromInt(v)) * w.scale));
    return o;
}
fn setHidden(w: *W) void {
    if (w.suspended == w.hidden) return;
    w.hidden = w.suspended;
    w.push(.{ .hidden = w.hidden });
}

fn pointerEvent(w: *W, op: u16, r: *In) !void {
    switch (op) {
        0, 2 => {
            if (op == 0) {
                w.enter_serial = r.u();
                _ = r.u();
                w.applyCursor();
            } else _ = r.u();
            w.ptr = .{ @intFromFloat(r.fixed() * w.scale), @intFromFloat(r.fixed() * w.scale) };
            w.push(.{ .motion = w.ptr });
        },
        1 => w.push(.leave),
        3 => {
            w.serial = r.u();
            const t = r.u();
            const n: u8 = switch (r.u()) {
                0x110 => 1,
                0x111 => 3,
                0x112 => 2,
                else => return,
            };
            const down = r.u() == 1;
            const dbl = down and n == 1 and t -% w.click_time < 400 and @abs(w.click_at[0] - w.ptr[0]) < 5 and @abs(w.click_at[1] - w.ptr[1]) < 5;
            if (down) {
                w.click_time = if (dbl) 0 else t;
                w.click_at = w.ptr;
            }
            w.push(.{ .button = .{ .n = n, .down = down, .double = dbl } });
        },
        4 => {
            _ = r.u();
            if (r.u() == 0) w.axis += r.fixed();
        },
        8 => if (r.u() == 0) {
            w.steps += r.i();
        },
        5 => {
            // A wheel notch moves three rows, a touchpad follows the finger.
            const s: f32 = if (w.steps != 0) @floatFromInt(w.steps * 3) else w.axis / 20;
            if (s != 0) w.push(.{ .scroll = s });
            w.steps = 0;
            w.axis = 0;
        },
        else => {},
    }
}

fn keyEvent(w: *W, op: u16, r: *In) !void {
    switch (op) {
        0 => {
            const format = r.u();
            const n = r.u();
            if (w.fds.items.len == 0) return error.Protocol;
            const f = w.fds.orderedRemove(0);
            defer posix.close(f);
            if (format != 1 or n == 0) return;
            const m = posix.mmap(null, n, posix.PROT.READ, .{ .TYPE = .PRIVATE }, f, 0) catch return;
            defer posix.munmap(m);
            w.keys.parse(m);
        },
        1 => w.focused = true,
        2 => {
            w.focused = false;
            w.held = null;
        },
        3 => {
            w.serial = r.u();
            _ = r.u();
            const code = r.u();
            if (r.u() == 1) {
                w.press(code);
                if (w.rate > 0) {
                    w.held = code;
                    w.next_rep = std.time.milliTimestamp() + w.delay;
                }
            } else if (w.held == code) w.held = null;
        },
        4 => {
            _ = r.u();
            w.mods = r.u() | r.u() | r.u();
            w.group = r.u();
        },
        5 => {
            w.rate = r.i();
            w.delay = r.i();
        },
        else => {},
    }
}
fn press(w: *W, code: u32) void {
    const s = w.keys.lookup(code + 8, w.group, w.mods);
    if (s == 0) return;
    w.push(.{ .key = .{ .sym = s, .text = std.math.cast(u21, win_.X.unicodeOf(s)) orelse 0, .ctrl = w.mods & 4 != 0, .shift = w.mods & 1 != 0 } });
}
pub fn repeatIn(w: *W, now: i64) ?i64 {
    if (w.held == null) return null;
    return @max(0, w.next_rep - now);
}

pub fn next(w: *W) !?Event {
    while (true) {
        if (w.queue_head < w.queue.items.len) {
            defer w.queue_head += 1;
            return w.queue.items[w.queue_head];
        }
        w.queue.clearRetainingCapacity();
        w.queue_head = 0;
        if (w.held) |code| {
            const now = std.time.milliTimestamp();
            if (now >= w.next_rep) {
                w.next_rep = now + @divTrunc(1000, @max(1, w.rate));
                w.press(code);
                continue;
            }
        }
        if (try w.message()) continue;
        try w.flush();
        var p = [1]posix.pollfd{.{ .fd = w.fd, .events = posix.POLL.IN, .revents = 0 }};
        if (try posix.poll(&p, 0) == 0) return null;
        try w.fill();
    }
}

/// Waits until everything sent so far has been answered.
fn roundtrip(w: *W) !void {
    w.sync_id = w.id();
    w.req(1, 0, &.{w.sync_id});
    try w.flush();
    while (w.sync_id != 0) if (!try w.message()) try w.fill();
}

pub fn open(w: *W, width: i32, height: i32, title: []const u8) !void {
    const name = posix.getenv("WAYLAND_DISPLAY").?;
    var sa: posix.sockaddr.un = .{ .path = @splat(0) };
    _ = try (if (name[0] == '/')
        std.fmt.bufPrint(&sa.path, "{s}", .{name})
    else
        std.fmt.bufPrint(&sa.path, "{s}/{s}", .{ posix.getenv("XDG_RUNTIME_DIR") orelse return error.CannotConnect, name }));
    const s = try posix.socket(posix.AF.UNIX, posix.SOCK.STREAM | posix.SOCK.CLOEXEC, 0);
    errdefer posix.close(s);
    posix.connect(s, @ptrCast(&sa), @sizeOf(posix.sockaddr.un)) catch return error.CannotConnect;
    w.* = .{ .fd = s };
    w.size = .{ width, height };
    w.req(1, 1, &.{2});
    try w.roundtrip();
    if (w.g(.wl_compositor) == 0 or w.g(.wl_shm) == 0 or w.g(.xdg_wm_base) == 0) return error.CannotConnect;

    w.surface = w.id();
    w.req(w.g(.wl_compositor), 0, &.{w.surface});
    if (w.g(.wp_viewporter) != 0 and w.g(.wp_fractional_scale_manager_v1) != 0) {
        w.viewport = w.id();
        w.req(w.g(.wp_viewporter), 1, &.{ w.viewport, w.surface });
        w.frac = w.id();
        w.req(w.g(.wp_fractional_scale_manager_v1), 1, &.{ w.frac, w.surface });
    }
    w.xdg = w.id();
    w.req(w.g(.xdg_wm_base), 2, &.{ w.xdg, w.surface });
    w.top = w.id();
    w.req(w.xdg, 1, &.{w.top});
    w.title = title;
    w.introduce();
    try w.roundtrip();
    while (!w.configured) if (!try w.message()) try w.fill();
}

/// Tells the desktop about the window and asks it for a size.
fn introduce(w: *W) void {
    for ([_]u16{ 2, 3 }, [_][]const u8{ w.title, "den-task-manager" }) |op, t| {
        var a: Args = .{};
        a.s(t);
        w.send(w.top, op, &a);
    }
    w.req(w.top, 8, &.{ 640, 420 });
    w.req(w.surface, 6, &.{});
}

pub fn ready(w: *W) bool {
    return w.configured and w.frame == 0 and !(w.bufs[0].busy and w.bufs[1].busy);
}

fn make(w: *W, b: *Buffer, n: usize) !void {
    b.fd = try posix.memfd_create("den-task-manager", linux.MFD.CLOEXEC);
    try posix.ftruncate(b.fd, n);
    const pool = w.id();
    var a: Args = .{};
    a.u(pool);
    a.u(@intCast(n));
    try w.sendFd(w.g(.wl_shm), 0, &a, b.fd);
    b.id = w.id();
    b.busy = false;
    w.req(pool, 0, &.{ b.id, 0, @intCast(w.buf[0]), @intCast(w.buf[1]), @intCast(w.buf[0] * 4), 1 });
    w.req(pool, 1, &.{});
}
/// The window's pixels live in memory shared with the desktop. Only the rows
/// being written are ever mapped here. Returns true when everything has to be
/// drawn again.
pub fn begin(w: *W, wd: i32, h: i32) !bool {
    const n: usize = @intCast(wd * h * 4);
    const fresh = wd != w.buf[0] or h != w.buf[1];
    w.damage = false;
    if (fresh) {
        for (&w.bufs) |*b| if (b.id != 0) {
            w.req(b.id, 0, &.{});
            posix.close(b.fd);
            b.* = .{};
        };
        w.buf = .{ wd, h };
        w.at = 0;
        try w.make(&w.bufs[0], n);
    } else if (w.bufs[w.at].busy) {
        const from = w.bufs[w.at].fd;
        w.at = 1 - w.at;
        if (w.bufs[w.at].id == 0) try w.make(&w.bufs[w.at], n);
        try posix.lseek_SET(w.bufs[w.at].fd, 0);
        var off: i64 = 0;
        while (off < n) {
            const k = linux.sendfile(w.bufs[w.at].fd, from, &off, n - @as(usize, @intCast(off)));
            if (sys.err(k) != .SUCCESS or k == 0) return true; // can't copy, so draw it all
        }
    }
    return fresh;
}
pub fn tile(w: *W, px: []const u32, stride: i32, sx: i32, wd: i32, h: i32, dy: i32) !void {
    const row: usize = @intCast(w.buf[0] * 4);
    const from = @as(usize, @intCast(dy)) * row;
    const base = std.mem.alignBackward(usize, from, std.heap.pageSize());
    const len = from - base + @as(usize, @intCast(h)) * row;
    const m = try posix.mmap(null, len, posix.PROT.READ | posix.PROT.WRITE, .{ .TYPE = .SHARED }, w.bufs[w.at].fd, base);
    defer posix.munmap(m);
    const out: []align(4) u8 = @alignCast(m[from - base ..]);
    const rows = std.mem.bytesAsSlice(u32, out);
    var y: i32 = 0;
    while (y < h) : (y += 1) {
        @memcpy(rows[@intCast(y * w.buf[0] + sx)..][0..@intCast(wd)], px[@intCast(y * stride + sx)..][0..@intCast(wd)]);
    }
    w.req(w.surface, 9, &.{ @intCast(sx), @intCast(dy), @intCast(wd), @intCast(h) });
    w.damage = true;
}
pub fn end(w: *W) !void {
    if (w.damage) {
        w.req(w.surface, 1, &.{ w.bufs[w.at].id, 0, 0 });
        if (w.viewport != 0) w.req(w.viewport, 2, &.{ @intCast(w.size[0]), @intCast(w.size[1]) });
        w.frame = w.id();
        w.req(w.surface, 3, &.{w.frame});
        w.req(w.surface, 6, &.{});
        w.bufs[w.at].busy = true;
    }
    try w.flush();
}

pub fn setCursor(w: *W, c: win_.Cursor) void {
    if (w.cur == c) return;
    w.cur = c;
    w.applyCursor();
}
fn applyCursor(w: *W) void {
    if (w.pointer == 0) return;
    if (w.shape != 0) {
        w.req(w.shape, 1, &.{ w.enter_serial, switch (w.cur) {
            .arrow => 1,
            .hand => 4,
            .text => 9,
            .ew => 26,
            .ns => 27,
            .nesw => 28,
            .nwse => 29,
        } });
        return;
    }
    if (w.arrow == 0) w.makeArrow() catch return;
    w.req(w.pointer, 0, &.{ w.enter_serial, w.arrow, 0, 0 });
}
fn makeArrow(w: *W) !void {
    const n = 20;
    var px: [n * n]u32 = @splat(0);
    for (0..n) |y| for (0..n) |x| {
        // Edges at the left and on the diagonal, with a notch below.
        if (x > y or x + y > 22 or y > 17) continue;
        const rim = x == 0 or x == y or x + y == 22 or (y == 17);
        px[y * n + x] = if (rim) 0xff000000 else 0xffffffff;
    };
    const f = try posix.memfd_create("cursor", linux.MFD.CLOEXEC);
    defer posix.close(f);
    _ = try posix.write(f, std.mem.sliceAsBytes(&px));
    const pool = w.id();
    var a: Args = .{};
    a.u(pool);
    a.u(n * n * 4);
    try w.sendFd(w.g(.wl_shm), 0, &a, f);
    const b = w.id();
    w.req(pool, 0, &.{ b, 0, n, n, n * 4, 0 });
    w.req(pool, 1, &.{});
    w.arrow = w.id();
    w.req(w.g(.wl_compositor), 0, &.{w.arrow});
    w.req(w.arrow, 1, &.{ b, 0, 0 });
    w.req(w.arrow, 9, &.{ 0, 0, n, n });
    w.req(w.arrow, 6, &.{});
}

pub fn drag(w: *W, e: win_.Edge) void {
    const seat = w.g(.wl_seat);
    if (e == .none) return w.req(w.top, 5, &.{ seat, w.serial });
    w.req(w.top, 6, &.{ seat, w.serial, switch (e) {
        .none => 0,
        .top => 1,
        .bottom => 2,
        .left => 4,
        .top_left => 5,
        .bottom_left => 6,
        .right => 8,
        .top_right => 9,
        .bottom_right => 10,
    } });
}
pub fn minimize(w: *W) void {
    w.req(w.top, 13, &.{});
}
/// A Wayland window comes to the front only with the token its launcher got.
/// Without one it is taken away and shown again, as a new window would be.
pub fn raise(w: *W, token: []const u8) void {
    if (token.len > 0 and token.len < 400 and w.g(.xdg_activation_v1) != 0) {
        var a: Args = .{};
        a.s(token);
        a.u(w.surface);
        return w.send(w.g(.xdg_activation_v1), 2, &a);
    }
    if (w.focused or !w.configured) return;
    w.req(w.surface, 1, &.{ 0, 0, 0 });
    w.req(w.surface, 6, &.{});
    w.configured = false;
    w.frame = 0;
    if (w.maxed) w.req(w.top, 9, &.{});
    w.introduce();
}
pub fn toggleMax(w: *W) void {
    w.req(w.top, if (w.maxed) 10 else 9, &.{});
}
