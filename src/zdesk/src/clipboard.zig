//! Copied text, links and pictures stay on the clipboard when the app they came from closes.
//!
//! On Wayland the app that copied keeps the data and hands it over at each paste, so closing
//! the app would empty the clipboard. zdesk therefore reads a copy right after "Copy" and
//! offers that copy itself once the app is gone. Nothing is written to disk.
//!
//! Not kept: anything a password manager marks as secret, and a clipboard an app empties on
//! purpose while it stays open.
const std = @import("std");
const c = @import("c.zig").c;
const m = @import("main.zig");
const xwl = @import("xwl.zig");
const S = m.S;
const alloc = std.heap.c_allocator;

const max_item = 16 * 1024 * 1024;
const Item = struct {
    mime: [:0]u8,
    data: std.ArrayList(u8) = .empty,
    fd: c_int = -1, // open while the app is still sending
    src: ?*c.struct_wl_event_source = null,
};
var items: [12]Item = undefined;
var n_items: usize = 0;

/// The app that copied, watched so we know when it goes away.
var owner: ?*c.struct_wl_client = null;
var owner_gone: c.struct_wl_listener = undefined;
var emptied = false; // the app emptied the clipboard; kept only if it is closing right now
var emptied_timer: ?*c.struct_wl_event_source = null;
var l_request: c.struct_wl_listener = undefined;
var l_changed: c.struct_wl_listener = undefined;
var offer_idle: ?*c.struct_wl_event_source = null;

fn loop() *c.struct_wl_event_loop {
    return c.wl_display_get_event_loop(S.display).?;
}

pub fn init() void {
    l_request.notify = onRequest;
    c.wl_signal_add(&S.seat.events.request_set_selection, &l_request);
    l_changed.notify = onChanged;
    c.wl_signal_add(&S.seat.events.set_selection, &l_changed);
}

fn finish(it: *Item) void {
    if (it.src) |s| _ = c.wl_event_source_remove(s);
    it.src = null;
    if (it.fd >= 0) _ = c.close(it.fd);
    it.fd = -1;
}

fn forget() void {
    for (items[0..n_items]) |*it| {
        finish(it);
        it.data.deinit(alloc);
        alloc.free(it.mime);
    }
    n_items = 0;
    emptied = false;
    watchOwner(null);
}

fn watchOwner(client: ?*c.struct_wl_client) void {
    if (owner != null) c.wl_list_remove(&owner_gone.link);
    owner = client;
    if (client) |cl| {
        owner_gone.notify = onOwnerGone;
        c.wl_client_add_destroy_listener(cl, &owner_gone);
    }
}

/// Text in any form, and one picture format: apps offer pictures in many formats, and making
/// each of them would slow every copy down.
fn wanted(mime: []const u8) bool {
    if (std.mem.startsWith(u8, mime, "text/")) return true;
    for ([_][]const u8{ "UTF8_STRING", "STRING", "TEXT", "application/rtf", "image/png", "x-special/gnome-copied-files" }) |w|
        if (std.mem.eql(u8, mime, w)) return true;
    return false;
}

fn mimes(source: *c.struct_wlr_data_source) []const [*:0]const u8 {
    if (source.mime_types.size == 0) return &.{};
    const p: [*]const [*:0]const u8 = @ptrCast(@alignCast(source.mime_types.data));
    return p[0 .. source.mime_types.size / @sizeOf([*:0]const u8)];
}

fn onRequest(_: [*c]c.struct_wl_listener, data: ?*anyopaque) callconv(.c) void {
    const ev: *c.struct_wlr_seat_request_set_selection_event = @ptrCast(@alignCast(data));
    if (ev.source == null) {
        // Some apps empty the clipboard as their last act. Wait a moment to see which it is.
        // An X app that closes looks the same, and Xwayland stays, so there it always counts as closing.
        const x_app = if (owner) |o| xwl.isServer(o) else false;
        if (n_items > 0 and !x_app) {
            emptied = true;
            if (emptied_timer == null) emptied_timer = c.wl_event_loop_add_timer(loop(), onEmptied, null);
            _ = c.wl_event_source_timer_update(emptied_timer, 5000);
        }
        c.wlr_seat_set_selection(S.seat, null, ev.serial);
        return;
    }
    forget();
    c.wlr_seat_set_selection(S.seat, ev.source, ev.serial);
    if (S.seat.selection_source == ev.source) keep(ev.source);
}

fn keep(source: *c.struct_wlr_data_source) void {
    for (mimes(source)) |t| if (std.mem.eql(u8, std.mem.span(t), "x-kde-passwordManagerHint")) return;
    if (S.seat.keyboard_state.focused_client) |fc| watchOwner(fc.*.client);
    for (mimes(source)) |t| {
        if (n_items == items.len) break;
        const mime = std.mem.span(t);
        if (!wanted(mime)) continue;
        const fds = std.posix.pipe2(.{ .CLOEXEC = true }) catch return;
        const fl = std.posix.fcntl(fds[0], std.posix.F.GETFL, 0) catch 0;
        _ = std.posix.fcntl(fds[0], std.posix.F.SETFL, fl | @as(u32, @bitCast(std.posix.O{ .NONBLOCK = true }))) catch {};
        const copy = alloc.dupeZ(u8, mime) catch {
            std.posix.close(fds[0]);
            std.posix.close(fds[1]);
            return;
        };
        const it = &items[n_items];
        it.* = .{ .mime = copy, .fd = fds[0] };
        n_items += 1;
        it.src = c.wl_event_loop_add_fd(loop(), fds[0], c.WL_EVENT_READABLE, onData, it);
        c.wlr_data_source_send(source, t, fds[1]); // closes fds[1]
    }
}

fn onData(fd: c_int, _: u32, data: ?*anyopaque) callconv(.c) c_int {
    const it: *Item = @ptrCast(@alignCast(data));
    var buf: [65536]u8 = undefined;
    const n = std.posix.read(fd, &buf) catch |e| {
        if (e == error.WouldBlock) return 0;
        it.data.clearAndFree(alloc);
        finish(it);
        return 0;
    };
    if (n == 0) {
        finish(it);
        return 0;
    }
    const fits = it.data.items.len + n <= max_item;
    if (fits) if (it.data.appendSlice(alloc, buf[0..n])) |_| return 0 else |_| {};
    it.data.clearAndFree(alloc); // too big: this form is not kept
    finish(it);
    return 0;
}

fn onEmptied(_: ?*anyopaque) callconv(.c) c_int {
    if (emptied) forget(); // the app is still open, so it meant it
    return 0;
}

fn onOwnerGone(_: [*c]c.struct_wl_listener, _: ?*anyopaque) callconv(.c) void {
    watchOwner(null);
    emptied = false;
    offerSoon();
}

/// The clipboard changed. Empty without a request to empty it: the app that copied is gone.
fn onChanged(_: [*c]c.struct_wl_listener, _: ?*anyopaque) callconv(.c) void {
    if (!emptied) offerSoon();
}

fn offerSoon() void {
    if (S.seat.selection_source == null and n_items > 0 and offer_idle == null)
        offer_idle = c.wl_event_loop_add_idle(loop(), offer, null);
}

const source_impl = c.struct_wlr_data_source_impl{ .send = onSend, .destroy = onSourceDestroy };

fn offer(_: ?*anyopaque) callconv(.c) void {
    offer_idle = null;
    if (S.seat.selection_source != null or emptied) return;
    const source = alloc.create(c.struct_wlr_data_source) catch return;
    c.wlr_data_source_init(source, &source_impl);
    var n: usize = 0;
    for (items[0..n_items]) |*it| {
        if (it.data.items.len == 0) continue;
        const slot = c.wl_array_add(&source.mime_types, @sizeOf([*c]u8)) orelse continue;
        const name = c.strdup(it.mime.ptr);
        if (name == null) {
            source.mime_types.size -= @sizeOf([*c]u8);
            continue;
        }
        @as(*[*c]u8, @ptrCast(@alignCast(slot))).* = name;
        n += 1;
    }
    if (n == 0) return c.wlr_data_source_destroy(source);
    c.wlr_seat_set_selection(S.seat, source, c.wl_display_next_serial(S.display));
}

fn onSourceDestroy(source: [*c]c.struct_wlr_data_source) callconv(.c) void {
    alloc.destroy(@as(*c.struct_wlr_data_source, source));
}

/// One paste. It gets its own copy of the data, since the next "Copy" can come before the
/// reading app has taken everything.
const Paste = struct { data: []u8, off: usize = 0, fd: c_int, src: ?*c.struct_wl_event_source = null };

fn onSend(_: [*c]c.struct_wlr_data_source, mime: [*c]const u8, fd: i32) callconv(.c) void {
    const want = std.mem.span(@as([*:0]const u8, mime));
    for (items[0..n_items]) |*it| {
        if (!std.mem.eql(u8, it.mime, want)) continue;
        const p = alloc.create(Paste) catch break;
        p.* = .{ .data = alloc.dupe(u8, it.data.items) catch {
            alloc.destroy(p);
            break;
        }, .fd = fd };
        const fl = std.posix.fcntl(fd, std.posix.F.GETFL, 0) catch 0;
        _ = std.posix.fcntl(fd, std.posix.F.SETFL, fl | @as(u32, @bitCast(std.posix.O{ .NONBLOCK = true }))) catch {};
        p.src = c.wl_event_loop_add_fd(loop(), fd, c.WL_EVENT_WRITABLE, onWritable, p);
        if (p.src == null) endPaste(p);
        return;
    }
    _ = c.close(fd);
}

fn endPaste(p: *Paste) void {
    if (p.src) |s| _ = c.wl_event_source_remove(s);
    _ = c.close(p.fd);
    alloc.free(p.data);
    alloc.destroy(p);
}

fn onWritable(fd: c_int, _: u32, data: ?*anyopaque) callconv(.c) c_int {
    const p: *Paste = @ptrCast(@alignCast(data));
    const n = std.posix.write(fd, p.data[p.off..]) catch |e| {
        if (e != error.WouldBlock) endPaste(p);
        return 0;
    };
    p.off += n;
    if (p.off == p.data.len) endPaste(p);
    return 0;
}
