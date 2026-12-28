//! One window, on Wayland or X11. The rest of the program only sees this file.
const std = @import("std");
const posix = std.posix;
pub const X = @import("x11.zig");
pub const W = @import("wl.zig");

pub const Key = struct { sym: u32, text: u21 = 0, ctrl: bool = false, shift: bool = false };
pub const Event = union(enum) {
    resize: [2]i32,
    scale: f32,
    motion: [2]i32,
    leave,
    button: struct { n: u8, down: bool, double: bool = false },
    /// Rows, positive is down.
    scroll: f32,
    key: Key,
    close,
    expose,
    hidden: bool,
    maximized: bool,
};
pub const Cursor = enum(u8) { arrow, hand, text, ns, ew, nwse, nesw };
pub const Edge = enum(u8) { none, top, bottom, left, right, top_left, top_right, bottom_left, bottom_right };

/// Keys by their X keysym, on both systems.
pub const K = struct {
    pub const back = 0xff08;
    pub const tab = 0xff09;
    pub const enter = 0xff0d;
    pub const esc = 0xff1b;
    pub const home = 0xff50;
    pub const left = 0xff51;
    pub const up = 0xff52;
    pub const right = 0xff53;
    pub const down = 0xff54;
    pub const pgup = 0xff55;
    pub const pgdn = 0xff56;
    pub const end = 0xff57;
    pub const kp_enter = 0xff8d;
    pub const f5 = 0xffc2;
    pub const del = 0xffff;
};

pub var wayland = false;
pub var x: X = undefined;
pub var w: W = undefined;

pub fn open(width: i32, height: i32, title: [:0]const u8) !void {
    const want = posix.getenv("DEN_DISPLAY") orelse "";
    if (!std.mem.eql(u8, want, "x11") and (posix.getenv("WAYLAND_DISPLAY") orelse "").len > 0) {
        if (W.open(&w, width, height, title)) {
            wayland = true;
            return;
        } else |e| if ((posix.getenv("DISPLAY") orelse "").len == 0) return e;
    }
    x = try X.connect();
    try x.createWindow(width, height, title);
}
pub fn fd() posix.fd_t {
    return if (wayland) w.fd else x.fd;
}
pub fn next() !?Event {
    return if (wayland) w.next() else x.nextEvent();
}
/// False while the last frame is still on its way to the screen.
pub fn ready() bool {
    return if (wayland) w.ready() else true;
}
/// `begin`, then `tile` for every changed piece, then `end`.
pub fn begin(wd: i32, h: i32) !bool {
    return if (wayland) w.begin(wd, h) else true;
}
pub fn tile(px: []const u32, stride: i32, sx: i32, wd: i32, h: i32, dy: i32) !void {
    if (wayland) try w.tile(px, stride, sx, wd, h, dy) else try x.tile(px, stride, sx, wd, h, dy);
}
pub fn end() !void {
    if (wayland) try w.end() else try x.flush();
}
pub fn flush() !void {
    if (wayland) try w.flush() else try x.flush();
}
pub fn setCursor(c: Cursor) void {
    if (wayland) w.setCursor(c) else x.setCursor(c);
}
pub fn drag(e: Edge) void {
    if (wayland) w.drag(e) else x.drag(e);
}
pub fn minimize() void {
    if (wayland) w.minimize() else x.minimize();
}
/// Brings the window to the front. `token` is the desktop's permission for it.
pub fn raise(token: []const u8) void {
    if (wayland) w.raise(token) else x.raise();
}
pub fn toggleMax() void {
    if (wayland) w.toggleMax() else x.toggleMax();
}
/// Milliseconds until a held key repeats, or null.
pub fn repeatIn(now: i64) ?i64 {
    return if (wayland) w.repeatIn(now) else null;
}
