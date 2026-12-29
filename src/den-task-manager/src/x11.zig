//! A small X11 client that speaks the wire protocol directly, so the program
//! needs no Xlib, GTK or Qt. Taken from Den Penthouse and cut down.
const std = @import("std");
const posix = std.posix;
const gpa = std.heap.c_allocator;

const win_ = @import("win.zig");
const Event = win_.Event;

pub const Raw = [32]u8;

pub fn u16At(b: []const u8, o: usize) u16 {
    return std.mem.readInt(u16, b[o..][0..2], .little);
}
pub fn i16At(b: []const u8, o: usize) i16 {
    return @bitCast(u16At(b, o));
}
pub fn u32At(b: []const u8, o: usize) u32 {
    return std.mem.readInt(u32, b[o..][0..4], .little);
}
/// Two 16-bit protocol fields packed in one word.
pub fn pk(a: anytype, b: anytype) u32 {
    const lo: u16 = @truncate(@as(u32, @bitCast(@as(i32, @intCast(a)))));
    const hi: u16 = @truncate(@as(u32, @bitCast(@as(i32, @intCast(b)))));
    return @as(u32, lo) | (@as(u32, hi) << 16);
}

pub const Reply = struct {
    head: Raw,
    data: []u8,
    pub fn deinit(r: Reply) void {
        gpa.free(r.data);
    }
};

pub const Prop = struct { type: u32, format: u8, data: []u8 };

pub const atom_names = [_][:0]const u8{
    "WM_PROTOCOLS",                 "WM_DELETE_WINDOW",             "_NET_WM_NAME",         "UTF8_STRING",
    "_NET_WM_ICON",                 "_NET_WM_PID",                  "_NET_WM_STATE",        "_NET_WM_STATE_HIDDEN",
    "_NET_WM_STATE_MAXIMIZED_VERT", "_NET_WM_STATE_MAXIMIZED_HORZ", "_NET_WM_MOVERESIZE",   "WM_CHANGE_STATE",
    "_MOTIF_WM_HINTS",              "_NET_ACTIVE_WINDOW",
};

fd: posix.fd_t,
seq: u16 = 0,
out: std.ArrayList(u8) = .empty,
in: std.ArrayList(u8) = .empty,
in_head: usize = 0,
events: std.ArrayList(Raw) = .empty,
ev_head: usize = 0,
root: u32 = 0,
visual: u32 = 0,
depth: u8 = 24,
screen_w: u16 = 0,
screen_h: u16 = 0,
id_base: u32 = 0,
id_next: u32 = 1,
min_kc: u8 = 8,
max_kc: u8 = 255,
syms: []u32 = &.{},
per: usize = 0,
atoms: [atom_names.len]u32 = undefined,
cursors: [7]u32 = undefined,
cur_cursor: win_.Cursor = .arrow,
win: u32 = 0,
gc: u32 = 0,
ptr: [4]i32 = @splat(0), // x, y in the window, then on the screen
click_time: u32 = 0,
click_at: [2]i32 = @splat(-99),
hidden: bool = false,
maxed: bool = false,
/// An event that belongs right after the one just returned.
later: ?Event = null,

const X = @This();

pub fn atom(x: *const X, comptime name: []const u8) u32 {
    inline for (atom_names, 0..) |n, i| {
        if (comptime std.mem.eql(u8, n, name)) return x.atoms[i];
    }
    @compileError("unknown atom " ++ name);
}

pub fn newId(x: *X) u32 {
    defer x.id_next += 1;
    return x.id_base | x.id_next;
}

fn cookie(display: []const u8, out: *[16]u8) bool {
    var pbuf: [std.fs.max_path_bytes]u8 = undefined;
    const path = posix.getenv("XAUTHORITY") orelse
        (std.fmt.bufPrint(&pbuf, "{s}/.Xauthority", .{posix.getenv("HOME") orelse return false}) catch return false);
    const data = std.fs.cwd().readFileAlloc(gpa, path, 1 << 20) catch return false;
    defer gpa.free(data);
    var hbuf: [posix.HOST_NAME_MAX]u8 = undefined;
    const host = posix.gethostname(&hbuf) catch "";
    var i: usize = 0;
    var found = false;
    while (i + 2 <= data.len) {
        const family = std.mem.readInt(u16, data[i..][0..2], .big);
        i += 2;
        var f: [4][]const u8 = undefined;
        for (&f) |*s| {
            if (i + 2 > data.len) return found;
            const n = std.mem.readInt(u16, data[i..][0..2], .big);
            i += 2;
            if (i + n > data.len) return found;
            s.* = data[i..][0..n];
            i += n;
        }
        if (!std.mem.eql(u8, f[2], "MIT-MAGIC-COOKIE-1") or f[3].len != 16) continue;
        if (f[1].len != 0 and !std.mem.eql(u8, f[1], display)) continue;
        const exact = family == 65535 or (family == 256 and std.mem.eql(u8, f[0], host));
        if (exact or !found) @memcpy(out, f[3][0..16]);
        found = true;
        if (exact) return true;
    }
    return found;
}

pub fn connect() !X {
    const disp = posix.getenv("DISPLAY") orelse return error.NoDisplay;
    const colon = std.mem.lastIndexOfScalar(u8, disp, ':') orelse return error.NoDisplay;
    var num: []const u8 = disp[colon + 1 ..];
    if (std.mem.indexOfScalar(u8, num, '.')) |d| num = num[0..d];
    const n = std.fmt.parseInt(u16, num, 10) catch return error.NoDisplay;

    var fd: posix.fd_t = -1;
    if (colon == 0 or std.mem.startsWith(u8, disp, "unix")) {
        var pb: [64]u8 = undefined;
        for ([_][]const u8{ "/tmp/.X11-unix/X", "\x00/tmp/.X11-unix/X" }) |pre| {
            const p = std.fmt.bufPrint(&pb, "{s}{d}", .{ pre, n }) catch unreachable;
            var sa: posix.sockaddr.un = .{ .path = @splat(0) };
            @memcpy(sa.path[0..p.len], p);
            const s = try posix.socket(posix.AF.UNIX, posix.SOCK.STREAM | posix.SOCK.CLOEXEC, 0);
            posix.connect(s, @ptrCast(&sa), @intCast(2 + p.len + @intFromBool(pre[0] != 0))) catch {
                posix.close(s);
                continue;
            };
            fd = s;
            break;
        }
    } else {
        const st = try std.net.tcpConnectToHost(gpa, disp[0..colon], 6000 + n);
        fd = st.handle;
    }
    if (fd < 0) return error.CannotConnect;
    var x: X = .{ .fd = fd };

    var ck: [16]u8 = undefined;
    const have = cookie(num, &ck);
    const name = "MIT-MAGIC-COOKIE-1";
    var hello: [48]u8 = @splat(0);
    hello[0] = 'l';
    hello[2] = 11;
    var hl: usize = 12;
    if (have) {
        hello[6] = name.len;
        hello[8] = 16;
        @memcpy(hello[12..][0..name.len], name);
        @memcpy(hello[32..48], &ck);
        hl = 48;
    }
    try x.out.appendSlice(gpa, hello[0..hl]);
    try x.flush();
    var h: [8]u8 = undefined;
    try x.readExact(&h);
    const body = try gpa.alloc(u8, @as(usize, u16At(&h, 6)) * 4);
    defer gpa.free(body);
    try x.readExact(body);
    if (h[0] != 1) return error.Refused;
    x.id_base = u32At(body, 4);
    x.min_kc = body[26];
    x.max_kc = body[27];
    const vlen = std.mem.alignForward(usize, u16At(body, 16), 4);
    const scr = body[32 + vlen + @as(usize, body[21]) * 8 ..];
    x.root = u32At(scr, 0);
    x.screen_w = u16At(scr, 20);
    x.screen_h = u16At(scr, 22);
    x.visual = u32At(scr, 32);
    x.depth = scr[38];
    if (x.depth != 24 and x.depth != 32) return error.UnsupportedDepth;

    // Ask for every atom first and read the answers afterwards: one round trip.
    var seqs: [atom_names.len]u16 = undefined;
    for (atom_names, 0..) |a, i| {
        x.req(16, 0, &.{pk(a.len, 0)}, a);
        seqs[i] = x.seq;
    }
    x.req(101, 0, &.{@as(u32, x.min_kc) | (@as(u32, x.max_kc - x.min_kc + 1) << 8)}, "");
    const km_seq = x.seq;
    for (seqs, 0..) |s, i| {
        const r = try x.wait(s);
        defer r.deinit();
        x.atoms[i] = u32At(&r.head, 8);
    }
    const r = try x.wait(km_seq);
    defer r.deinit();
    try x.setKeymap(r);
    return x;
}

fn setKeymap(x: *X, r: Reply) !void {
    const s = try gpa.alloc(u32, r.data.len / 4);
    for (s, 0..) |*v, i| v.* = u32At(r.data, i * 4);
    gpa.free(x.syms);
    x.syms = s;
    x.per = r.head[1];
}

pub fn reloadKeymap(x: *X) !void {
    x.req(101, 0, &.{@as(u32, x.min_kc) | (@as(u32, x.max_kc - x.min_kc + 1) << 8)}, "");
    const r = try x.wait(x.seq);
    defer r.deinit();
    try x.setKeymap(r);
}

pub fn req(x: *X, op: u8, data: u8, body: []const u32, tail: []const u8) void {
    const tw = (tail.len + 3) / 4;
    const len: u16 = @intCast(1 + body.len + tw);
    x.out.ensureUnusedCapacity(gpa, @as(usize, len) * 4) catch @panic("oom");
    x.out.appendSliceAssumeCapacity(&.{ op, data, @truncate(len), @truncate(len >> 8) });
    x.out.appendSliceAssumeCapacity(std.mem.sliceAsBytes(body));
    x.out.appendSliceAssumeCapacity(tail);
    x.out.appendNTimesAssumeCapacity(0, tw * 4 - tail.len);
    x.seq +%= 1;
}

pub fn flush(x: *X) !void {
    var o: usize = 0;
    while (o < x.out.items.len) o += try posix.write(x.fd, x.out.items[o..]);
    x.out.clearRetainingCapacity();
    if (x.out.capacity > 1 << 16) x.out.clearAndFree(gpa);
}

fn fill(x: *X) !void {
    if (x.in_head == x.in.items.len) {
        x.in.clearRetainingCapacity();
        x.in_head = 0;
    }
    var b: [4096]u8 = undefined;
    const n = try posix.read(x.fd, &b);
    if (n == 0) return error.Disconnected;
    try x.in.appendSlice(gpa, b[0..n]);
}
fn readExact(x: *X, out: []u8) !void {
    while (x.in.items.len - x.in_head < out.len) try x.fill();
    @memcpy(out, x.in.items[x.in_head..][0..out.len]);
    x.in_head += out.len;
}

/// Reads one packet; events are queued, a reply or error is returned.
fn packet(x: *X) !?Reply {
    var h: Raw = undefined;
    try x.readExact(&h);
    const t = h[0] & 0x7f;
    if (t == 1 or t == 35) {
        const d = try gpa.alloc(u8, @as(usize, u32At(&h, 4)) * 4);
        errdefer gpa.free(d);
        try x.readExact(d);
        if (t == 1) return .{ .head = h, .data = d };
        gpa.free(d);
        return null;
    }
    if (t == 0) return .{ .head = h, .data = &.{} };
    try x.events.append(gpa, h);
    return null;
}

pub fn wait(x: *X, seq: u16) !Reply {
    try x.flush();
    while (true) {
        const r = try x.packet() orelse continue;
        if (u16At(&r.head, 2) != seq) {
            r.deinit();
            continue;
        }
        if (r.head[0] == 0) return error.XError;
        return r;
    }
}

/// Next queued event, reading whatever has already arrived without blocking.
pub fn next(x: *X) !?Raw {
    while (true) {
        if (x.ev_head < x.events.items.len) {
            defer x.ev_head += 1;
            return x.events.items[x.ev_head];
        }
        x.events.clearRetainingCapacity();
        x.ev_head = 0;
        if (x.in.items.len - x.in_head < 32) {
            var p = [1]posix.pollfd{.{ .fd = x.fd, .events = posix.POLL.IN, .revents = 0 }};
            if (try posix.poll(&p, 0) == 0) return null;
            try x.fill();
            if (x.in.items.len - x.in_head < 32) continue;
        }
        if (try x.packet()) |r| r.deinit();
    }
}

pub fn getProp(x: *X, w: u32, prop: u32, delete: bool) !?Prop {
    x.req(20, @intFromBool(delete), &.{ w, prop, 0, 0, 1 << 24 }, "");
    const r = x.wait(x.seq) catch |e| switch (e) {
        error.XError => return null,
        else => return e,
    };
    const ty = u32At(&r.head, 8);
    if (ty == 0) {
        r.deinit();
        return null;
    }
    const n: usize = @as(usize, u32At(&r.head, 16)) * (r.head[1] / 8);
    defer r.deinit();
    return .{ .type = ty, .format = r.head[1], .data = try gpa.dupe(u8, r.data[0..@min(n, r.data.len)]) };
}

pub fn setProp(x: *X, w: u32, prop: u32, ty: u32, format: u8, data: []const u8) void {
    // Requests are limited to 256 KB, so longer values are appended in pieces.
    var o: usize = 0;
    while (true) {
        const n = @min(data.len - o, 200_000);
        x.req(18, if (o == 0) 0 else 2, &.{ w, prop, ty, format, @intCast(n / (format / 8)) }, data[o..][0..n]);
        o += n;
        if (o >= data.len) break;
    }
}

pub fn createWindow(x: *X, w: i32, h: i32, title: []const u8) !void {
    x.win = x.newId();
    // KeyPress ButtonPress ButtonRelease Leave PointerMotion Exposure StructureNotify PropertyChange
    const mask: u32 = 1 | 4 | 8 | 0x20 | 0x40 | 0x8000 | 0x20000 | 0x400000;
    x.req(1, x.depth, &.{ x.win, x.root, 0, pk(w, h), pk(0, 1), x.visual, 0x800, mask }, "");
    x.gc = x.newId();
    x.req(55, 0, &.{ x.gc, x.win, 0 }, "");
    x.setProp(x.win, 67, 31, 8, "den-task-manager\x00den-task-manager\x00"); // WM_CLASS
    x.setProp(x.win, x.atom("_NET_WM_NAME"), x.atom("UTF8_STRING"), 8, title);
    x.setProp(x.win, 39, 31, 8, title);
    x.setProp(x.win, x.atom("WM_PROTOCOLS"), 4, 32, std.mem.asBytes(&x.atom("WM_DELETE_WINDOW")));
    const pid: u32 = @intCast(std.os.linux.getpid());
    x.setProp(x.win, x.atom("_NET_WM_PID"), 6, 32, std.mem.asBytes(&pid));
    // The title bar is drawn by the program itself.
    const motif = [5]u32{ 2, 0, 0, 0, 0 };
    x.setProp(x.win, x.atom("_MOTIF_WM_HINTS"), x.atom("_MOTIF_WM_HINTS"), 32, std.mem.sliceAsBytes(&motif));
    var hints: [18]u32 = @splat(0);
    hints[0] = 1 << 4; // PMinSize
    hints[5] = 640;
    hints[6] = 420;
    x.setProp(x.win, 40, 41, 32, std.mem.sliceAsBytes(&hints));

    const font = x.newId();
    x.req(45, 0, &.{ font, pk(6, 0) }, "cursor");
    for ([_]u16{ 68, 60, 152, 116, 108, 134, 136 }, 0..) |g, i| {
        x.cursors[i] = x.newId();
        x.req(94, 0, &.{ x.cursors[i], font, font, pk(g, g + 1), 0, pk(0, 0xffff), pk(0xffff, 0xffff) }, "");
    }
}

/// Icon pixels as width, height, then 0xAARRGGBB rows.
pub fn setIcon(x: *X, data: []const u32) void {
    x.setProp(x.win, x.atom("_NET_WM_ICON"), 6, 32, std.mem.sliceAsBytes(data));
}
pub fn map(x: *X) void {
    x.req(8, 0, &.{x.win}, "");
}
pub fn setCursor(x: *X, c: win_.Cursor) void {
    if (x.cur_cursor == c) return;
    x.cur_cursor = c;
    x.req(2, 0, &.{ x.win, 1 << 14, if (c == .arrow) 0 else x.cursors[@intFromEnum(c)] }, "");
}

/// Sends one changed rectangle of the band.
pub fn tile(x: *X, px: []const u32, stride: i32, sx: i32, w: i32, h: i32, dy: i32) !void {
    // One request holds at most 256 KB.
    const rows = @max(1, @divTrunc(200_000, w * 4));
    var y: i32 = 0;
    while (y < h) : (y += rows) {
        const n = @min(rows, h - y);
        const words: usize = @intCast(n * w);
        const len: u16 = @intCast(6 + words);
        try x.out.ensureUnusedCapacity(gpa, 24 + words * 4);
        x.out.appendSliceAssumeCapacity(&.{ 72, 2, @truncate(len), @truncate(len >> 8) });
        x.out.appendSliceAssumeCapacity(std.mem.sliceAsBytes(&[_]u32{ x.win, x.gc, pk(w, n), pk(sx, dy + y), @as(u32, x.depth) << 8 }));
        var j: i32 = y;
        while (j < y + n) : (j += 1) x.out.appendSliceAssumeCapacity(std.mem.sliceAsBytes(px[@intCast(j * stride + sx)..][0..@intCast(w)]));
        x.seq +%= 1;
        if (x.out.items.len > 40_000) try x.flush();
    }
}

pub fn drag(x: *X, e: win_.Edge) void {
    const dir: u32 = switch (e) {
        .top_left => 0,
        .top => 1,
        .top_right => 2,
        .right => 3,
        .bottom_right => 4,
        .bottom => 5,
        .bottom_left => 6,
        .left => 7,
        .none => 8,
    };
    x.req(27, 0, &.{0}, ""); // let go of the pointer so the window manager can take it
    x.rootMsg(x.atom("_NET_WM_MOVERESIZE"), .{ @bitCast(x.ptr[2]), @bitCast(x.ptr[3]), dir, 1, 1 });
}
pub fn minimize(x: *X) void {
    x.rootMsg(x.atom("WM_CHANGE_STATE"), .{ 3, 0, 0, 0, 0 });
}
pub fn raise(x: *X) void {
    x.map(); // a minimized window is unmapped
    x.rootMsg(x.atom("_NET_ACTIVE_WINDOW"), .{ 2, 0, 0, 0, 0 }); // 2: the user asked for it
}
pub fn toggleMax(x: *X) void {
    x.rootMsg(x.atom("_NET_WM_STATE"), .{ 2, x.atom("_NET_WM_STATE_MAXIMIZED_VERT"), x.atom("_NET_WM_STATE_MAXIMIZED_HORZ"), 1, 0 });
}
fn rootMsg(x: *X, ty: u32, d: [5]u32) void {
    x.req(25, 0, &.{ x.root, 0x180000, 33 | (32 << 8), x.win, ty, d[0], d[1], d[2], d[3], d[4] }, "");
}

/// Turns raw events into the program's own.
pub fn nextEvent(x: *X) !?Event {
    if (x.later) |e| {
        x.later = null;
        return e;
    }
    while (try x.next()) |r| {
        switch (r[0] & 0x7f) {
            2 => {
                const state = u16At(&r, 28);
                const k = x.keysym(r[1], state);
                return .{ .key = .{ .sym = k, .text = std.math.cast(u21, unicodeOf(k)) orelse 0, .ctrl = state & 4 != 0, .shift = state & 1 != 0 } };
            },
            4, 5 => {
                x.ptr = .{ i16At(&r, 24), i16At(&r, 26), i16At(&r, 20), i16At(&r, 22) };
                const down = r[0] & 0x7f == 4;
                const n = r[1];
                if (n == 4 or n == 5) {
                    if (!down) continue;
                    return .{ .scroll = if (n == 4) -3 else 3 };
                }
                if (n > 3) continue;
                const t = u32At(&r, 4);
                const dbl = down and n == 1 and t -% x.click_time < 400 and @abs(x.click_at[0] - x.ptr[0]) < 5 and @abs(x.click_at[1] - x.ptr[1]) < 5;
                if (down) {
                    x.click_time = if (dbl) 0 else t;
                    x.click_at = .{ x.ptr[0], x.ptr[1] };
                }
                x.later = .{ .button = .{ .n = n, .down = down, .double = dbl } };
                return .{ .motion = .{ x.ptr[0], x.ptr[1] } };
            },
            6 => {
                x.ptr = .{ i16At(&r, 24), i16At(&r, 26), i16At(&r, 20), i16At(&r, 22) };
                return .{ .motion = .{ x.ptr[0], x.ptr[1] } };
            },
            8 => return .leave,
            12 => if (u16At(&r, 16) == 0) return .expose,
            18 => return .{ .hidden = true },
            19 => return .{ .hidden = false },
            22 => return .{ .resize = .{ u16At(&r, 20), u16At(&r, 22) } },
            28 => if (u32At(&r, 8) == x.atom("_NET_WM_STATE")) {
                var hid = false;
                var max = false;
                if (try x.getProp(x.win, x.atom("_NET_WM_STATE"), false)) |p| {
                    defer gpa.free(p.data);
                    var i: usize = 0;
                    while (i + 4 <= p.data.len) : (i += 4) {
                        const a = u32At(p.data, i);
                        if (a == x.atom("_NET_WM_STATE_HIDDEN")) hid = true;
                        if (a == x.atom("_NET_WM_STATE_MAXIMIZED_VERT")) max = true;
                    }
                }
                x.later = .{ .maximized = max };
                return .{ .hidden = hid };
            },
            33 => if (r[1] == 32 and u32At(&r, 12) == x.atom("WM_DELETE_WINDOW")) return .close,
            34 => if (r[4] != 2) try x.reloadKeymap(),
            else => {},
        }
    }
    return null;
}

pub fn keysym(x: *const X, code: u8, state: u16) u32 {
    if (code < x.min_kc or x.per == 0) return 0;
    const base = @as(usize, code - x.min_kc) * x.per;
    if (base + x.per > x.syms.len) return 0;
    const s = x.syms[base..][0..x.per];
    const group: usize = (state >> 13) & 3;
    const lvl3 = state & 0x80 != 0;
    var o: usize = if (lvl3 and x.per > 4) 4 else if (group == 1 and x.per > 3) 2 else 0;
    if (s[o] == 0) o = 0;
    const shift = state & 1 != 0;
    const caps = state & 2 != 0;
    const num = state & 0x10 != 0;
    const a = s[o];
    const b = if (o + 1 < s.len and s[o + 1] != 0) s[o + 1] else a;
    if (b >= 0xff80 and b <= 0xffbd) return if (num != shift) b else a; // keypad
    const u = std.math.cast(u21, unicodeOf(a)) orelse 0;
    const letter = a != b and (u < 128 and std.ascii.isAlphabetic(@intCast(u)) or u >= 0xc0);
    return if (shift != (caps and letter)) b else a;
}

const cyr = "юабцдефгхийклмнопярстужвьызшэщчъЮАБЦДЕФГХИЙКЛМНОПЯРСТУЖВЬЫЗШЭЩЧЪ";
pub fn unicodeOf(k: u32) u32 {
    if (k >= 0x20 and k <= 0x7e or k >= 0xa0 and k <= 0xff) return k;
    if (k & 0xff000000 == 0x01000000) return k & 0xffffff;
    if (k >= 0x6c0 and k <= 0x6ff) {
        const i = (k - 0x6c0) * 2;
        return std.unicode.utf8Decode2(cyr[i..][0..2].*) catch 0;
    }
    if (k >= 0xffaa and k <= 0xffb9) return k - 0xff80; // keypad digits and signs
    if (k == 0x20ac) return 0x20ac;
    return 0;
}
