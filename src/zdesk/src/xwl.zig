//! Xwayland: lets older X11-only apps (Zoom, Slack, ONLYOFFICE and other Flathub apps
//! that have no Wayland mode) open on the Zig OS desktop. Xwayland starts only when the
//! first such app connects (lazy), so it costs nothing until then.
//!
//! X apps don't draw a title bar themselves, so zdesk draws one (Minimize + Close; drag to
//! move, double-click to maximize) unless the app asks for none (Steam and others that draw
//! their own). Big windows open maximized, small ones centered. Alt+F4 closes; Alt+drag moves.
const std = @import("std");
const c = @import("c.zig").c;
const m = @import("main.zig");
const S = m.S;
const gfx = @import("gfx.zig");
const alloc = std.heap.c_allocator;

const XView = struct {
    xs: *c.struct_wlr_xwayland_surface,
    tree: ?*c.struct_wlr_scene_tree = null, // frame: title bar + the app's surfaces
    stree: ?*c.struct_wlr_scene_tree = null,
    bar: ?*c.struct_wlr_scene_buffer = null,
    bar_w: i32 = 0,
    bar_focused: bool = false,
    minimized: bool = false,
    last_click: u32 = 0,
    commit: c.struct_wl_listener = undefined,
    set_title: c.struct_wl_listener = undefined,
    x: i32 = 0, // the app's own top-left (below the title bar)
    y: i32 = 0,
    maximized: bool = false,
    associate: c.struct_wl_listener = undefined,
    dissociate: c.struct_wl_listener = undefined,
    map: c.struct_wl_listener = undefined,
    unmap: c.struct_wl_listener = undefined,
    destroy: c.struct_wl_listener = undefined,
    request_configure: c.struct_wl_listener = undefined,
    request_activate: c.struct_wl_listener = undefined,
    request_maximize: c.struct_wl_listener = undefined,
    request_fullscreen: c.struct_wl_listener = undefined,
    set_geometry: c.struct_wl_listener = undefined,
    associated: bool = false,
};

var xwl: ?*c.struct_wlr_xwayland = null;
var l_ready: c.struct_wl_listener = undefined;
var l_new: c.struct_wl_listener = undefined;
var views: [64]?*XView = [_]?*XView{null} ** 64;
pub var grab: ?*XView = null;
var grab_off: [2]f64 = .{ 0, 0 };

/// Is this Xwayland itself, which stands in for every X app?
pub fn isServer(client: *c.struct_wl_client) bool {
    const x = xwl orelse return false;
    return x.server != null and x.server.*.client == client;
}

pub const bar_h: i32 = 32;
const btn_w: i32 = 44;

fn decorated(xs: *c.struct_wlr_xwayland_surface) bool {
    return !xs.override_redirect and xs.decorations == c.WLR_XWAYLAND_SURFACE_DECORATIONS_ALL;
}
fn barH(v: *XView) i32 {
    return if (v.bar != null) bar_h else 0;
}
/// Highest the app's top edge may sit when not maximized: title bar clear of the clock corner.
fn minTop(v: *XView) i32 {
    return if (v.bar != null) m.status_h + 16 + bar_h else 0;
}
fn place(v: *XView) void {
    if (v.tree) |t| c.wlr_scene_node_set_position(&t.node, v.x, v.y - barH(v));
}
fn focused(v: *XView) bool {
    return v.xs.surface != null and S.seat.keyboard_state.focused_surface == v.xs.surface;
}

fn drawBar(v: *XView) void {
    const bar = v.bar orelse return;
    const w: i32 = @max(@as(i32, v.xs.width), 3 * btn_w);
    const foc = focused(v);
    const pb = m.newPixBuf(w, bar_h) catch return;
    const bg = if (foc) gfx.rgba(38, 42, 52, 255) else gfx.rgba(58, 62, 72, 255);
    pb.canvas.rect(0, 0, w, bar_h, bg);
    const fcol = if (foc) m.text_col else m.dim_col;
    const title: []const u8 = if (v.xs.title) |t| std.mem.span(t) else if (v.xs.class) |t| std.mem.span(t) else "Window";
    // keep the title clear of the buttons
    var n = title.len;
    while (n > 0 and m.font.small.textWidth(title[0..n]) > w - 2 * btn_w - 20) n -= 1;
    m.font.small.draw(&pb.canvas, 12, @divTrunc(bar_h - m.font.small.h, 2), title[0..n], fcol);
    // Minimize (a dash) and Close (an X); no Maximize button (double-click the bar)
    const cy: f32 = @floatFromInt(@divTrunc(bar_h, 2));
    const mx: f32 = @floatFromInt(w - 2 * btn_w + @divTrunc(btn_w, 2));
    pb.canvas.line(mx - 6, cy + 5, mx + 6, cy + 5, 1.6, fcol);
    const cx: f32 = @floatFromInt(w - btn_w + @divTrunc(btn_w, 2));
    pb.canvas.line(cx - 6, cy - 6, cx + 6, cy + 6, 1.6, fcol);
    pb.canvas.line(cx - 6, cy + 6, cx + 6, cy - 6, 1.6, fcol);
    v.bar_w = w;
    v.bar_focused = foc;
    c.wlr_scene_buffer_set_buffer(bar, &pb.base);
    c.wlr_buffer_drop(&pb.base);
}

fn onCommit(l: [*c]c.struct_wl_listener, _: ?*anyopaque) callconv(.c) void {
    const v: *XView = @fieldParentPtr("commit", @as(*c.struct_wl_listener, @ptrCast(l)));
    if (v.bar != null and (@as(i32, v.xs.width) != v.bar_w and v.xs.width >= 3 * btn_w or focused(v) != v.bar_focused)) drawBar(v);
}
fn onSetTitle(l: [*c]c.struct_wl_listener, _: ?*anyopaque) callconv(.c) void {
    const v: *XView = @fieldParentPtr("set_title", @as(*c.struct_wl_listener, @ptrCast(l)));
    if (v.bar != null) drawBar(v);
    m.xwlChanged();
}

/// Redraws every title bar whose focus look is stale (keyboard moved to another window).
pub fn refreshBars() void {
    for (views) |slot| if (slot) |v| if (v.bar != null and v.tree != null and focused(v) != v.bar_focused) drawBar(v);
}

fn listen(sig: *c.struct_wl_signal, l: *c.struct_wl_listener, f: *const fn ([*c]c.struct_wl_listener, ?*anyopaque) callconv(.c) void) void {
    l.notify = f;
    c.wl_signal_add(sig, l);
}

pub fn init(display: *c.struct_wl_display, compositor: *c.struct_wlr_compositor) void {
    if (std.posix.getenv("ZDESK_NO_XWAYLAND") != null) return;
    std.fs.accessAbsolute("/usr/bin/Xwayland", .{}) catch return;
    const x = c.wlr_xwayland_create(display, compositor, true) orelse {
        std.debug.print("zdesk: Xwayland could not start\n", .{});
        return;
    };
    xwl = x;
    listen(&x.*.events.ready, &l_ready, onReady);
    listen(&x.*.events.new_surface, &l_new, onNewSurface);
    _ = c.setenv("DISPLAY", x.*.display_name, 1);
}

fn onReady(_: [*c]c.struct_wl_listener, _: ?*anyopaque) callconv(.c) void {
    c.wlr_xwayland_set_seat(xwl.?, S.seat);
}

fn onNewSurface(_: [*c]c.struct_wl_listener, data: ?*anyopaque) callconv(.c) void {
    const xs: *c.struct_wlr_xwayland_surface = @ptrCast(@alignCast(data));
    const v = alloc.create(XView) catch return;
    v.* = .{ .xs = xs };
    for (&views) |*slot| if (slot.* == null) {
        slot.* = v;
        break;
    };
    listen(&xs.events.destroy, &v.destroy, onDestroy);
    listen(&xs.events.associate, &v.associate, onAssociate);
    listen(&xs.events.dissociate, &v.dissociate, onDissociate);
    listen(&xs.events.request_configure, &v.request_configure, onRequestConfigure);
    listen(&xs.events.request_activate, &v.request_activate, onRequestActivate);
    listen(&xs.events.request_maximize, &v.request_maximize, onRequestMaximize);
    listen(&xs.events.request_fullscreen, &v.request_fullscreen, onRequestMaximize);
    listen(&xs.events.set_geometry, &v.set_geometry, onSetGeometry);
}

fn onAssociate(l: [*c]c.struct_wl_listener, _: ?*anyopaque) callconv(.c) void {
    const v: *XView = @fieldParentPtr("associate", @as(*c.struct_wl_listener, @ptrCast(l)));
    const surf = v.xs.surface orelse return;
    listen(&surf.*.events.map, &v.map, onMap);
    listen(&surf.*.events.unmap, &v.unmap, onUnmap);
    v.associated = true;
}

fn onDissociate(l: [*c]c.struct_wl_listener, _: ?*anyopaque) callconv(.c) void {
    const v: *XView = @fieldParentPtr("dissociate", @as(*c.struct_wl_listener, @ptrCast(l)));
    if (!v.associated) return;
    c.wl_list_remove(&v.map.link);
    c.wl_list_remove(&v.unmap.link);
    v.associated = false;
}

fn isPopupLike(xs: *c.struct_wlr_xwayland_surface) bool {
    return xs.override_redirect or xs.parent != null or xs.modal;
}

fn onMap(l: [*c]c.struct_wl_listener, _: ?*anyopaque) callconv(.c) void {
    const v: *XView = @fieldParentPtr("map", @as(*c.struct_wl_listener, @ptrCast(l)));
    const xs = v.xs;
    const surf = xs.surface orelse return;
    v.tree = c.wlr_scene_tree_create(S.view_tree);
    if (v.tree == null) return;
    v.stree = c.wlr_scene_subsurface_tree_create(v.tree.?, surf);
    if (v.stree == null) {
        c.wlr_scene_node_destroy(&v.tree.?.node);
        v.tree = null;
        return;
    }
    v.minimized = false;
    if (decorated(xs)) {
        v.bar = c.wlr_scene_buffer_create(v.tree.?, null);
        c.wlr_scene_node_set_position(&v.stree.?.node, 0, bar_h);
        drawBar(v);
    }
    listen(&surf.*.events.commit, &v.commit, onCommit);
    listen(&xs.events.set_title, &v.set_title, onSetTitle);
    if (xs.override_redirect) {
        // menus, tooltips: the app places them itself
        v.x = xs.x;
        v.y = xs.y;
    } else {
        const w: i32 = xs.width;
        const h: i32 = xs.height;
        const big = !isPopupLike(xs) and (w >= @divTrunc(S.screen_w * 4, 5) or h >= @divTrunc((S.screen_h - 80) * 9, 10));
        if (big) {
            setMax(v, true);
        } else {
            const bh = barH(v);
            const cw = @min(w, S.screen_w);
            const ch = @min(h, S.screen_h - minTop(v) - m.dockSpace());
            v.x = @max(0, @divTrunc(S.screen_w - cw, 2));
            v.y = @max(minTop(v), @divTrunc(S.screen_h - m.dockSpace() - ch - bh, 2) + bh);
            c.wlr_xwayland_surface_configure(xs, @intCast(v.x), @intCast(v.y), @intCast(cw), @intCast(ch));
        }
    }
    place(v);
    if (!xs.override_redirect or c.wlr_xwayland_or_surface_wants_focus(xs)) focus(v);
    m.xwlChanged();
}

fn setMax(v: *XView, on: bool) void {
    v.maximized = on;
    if (on) {
        v.x = 0;
        v.y = barH(v);
        c.wlr_xwayland_surface_configure(v.xs, 0, @intCast(v.y), @intCast(S.screen_w), @intCast(S.screen_h - v.y));
    }
    c.wlr_xwayland_surface_set_maximized(v.xs, on);
    place(v);
}

fn onUnmap(l: [*c]c.struct_wl_listener, _: ?*anyopaque) callconv(.c) void {
    const v: *XView = @fieldParentPtr("unmap", @as(*c.struct_wl_listener, @ptrCast(l)));
    if (grab == v) grab = null;
    c.wl_list_remove(&v.commit.link);
    c.wl_list_remove(&v.set_title.link);
    if (v.tree) |t| c.wlr_scene_node_destroy(&t.node);
    v.tree = null;
    v.stree = null;
    v.bar = null;
    v.minimized = false;
    const was_focused = v.xs.surface != null and S.seat.keyboard_state.focused_surface == v.xs.surface;
    if (was_focused) {
        // give the keyboard to the X window it belonged to, else the last normal window
        if (v.xs.parent) |p| if (find(p)) |pv| if (pv.tree != null) {
            focus(pv);
            return;
        };
        if (topX(v)) |o| focus(o) else m.focusTopView();
    }
    m.xwlChanged();
}

fn topX(skip: *XView) ?*XView {
    for (views) |slot| if (slot) |o| {
        if (o != skip and o.tree != null and !o.minimized and !o.xs.override_redirect) return o;
    };
    return null;
}

fn find(xs: *c.struct_wlr_xwayland_surface) ?*XView {
    for (views) |slot| if (slot) |v| if (v.xs == xs) return v;
    return null;
}

fn onDestroy(l: [*c]c.struct_wl_listener, _: ?*anyopaque) callconv(.c) void {
    const v: *XView = @fieldParentPtr("destroy", @as(*c.struct_wl_listener, @ptrCast(l)));
    if (v.associated) {
        c.wl_list_remove(&v.map.link);
        c.wl_list_remove(&v.unmap.link);
    }
    c.wl_list_remove(&v.destroy.link);
    c.wl_list_remove(&v.associate.link);
    c.wl_list_remove(&v.dissociate.link);
    c.wl_list_remove(&v.request_configure.link);
    c.wl_list_remove(&v.request_activate.link);
    c.wl_list_remove(&v.request_maximize.link);
    c.wl_list_remove(&v.request_fullscreen.link);
    c.wl_list_remove(&v.set_geometry.link);
    if (grab == v) grab = null;
    for (&views) |*slot| if (slot.* == v) {
        slot.* = null;
    };
    alloc.destroy(v);
}

fn onRequestConfigure(l: [*c]c.struct_wl_listener, data: ?*anyopaque) callconv(.c) void {
    const v: *XView = @fieldParentPtr("request_configure", @as(*c.struct_wl_listener, @ptrCast(l)));
    const ev: *c.struct_wlr_xwayland_surface_configure_event = @ptrCast(@alignCast(data));
    if (v.tree == null or v.xs.override_redirect) {
        c.wlr_xwayland_surface_configure(v.xs, ev.x, ev.y, ev.width, ev.height);
        return;
    }
    if (v.maximized) {
        c.wlr_xwayland_surface_configure(v.xs, 0, @intCast(v.y), @intCast(S.screen_w), @intCast(S.screen_h - v.y));
        return;
    }
    // a mapped window resizing itself: keep it where we put it
    c.wlr_xwayland_surface_configure(v.xs, @intCast(v.x), @intCast(v.y), ev.width, ev.height);
}

fn onRequestActivate(l: [*c]c.struct_wl_listener, _: ?*anyopaque) callconv(.c) void {
    const v: *XView = @fieldParentPtr("request_activate", @as(*c.struct_wl_listener, @ptrCast(l)));
    if (v.tree != null) focus(v);
}

fn onRequestMaximize(l: [*c]c.struct_wl_listener, _: ?*anyopaque) callconv(.c) void {
    // request_maximize and request_fullscreen share this handler
    const v: *XView = blk: {
        for (views) |slot| if (slot) |o| {
            if (&o.request_maximize == @as(*c.struct_wl_listener, @ptrCast(l)) or &o.request_fullscreen == @as(*c.struct_wl_listener, @ptrCast(l))) break :blk o;
        };
        return;
    };
    const want = v.xs.maximized_horz or v.xs.maximized_vert or v.xs.fullscreen;
    if (want != v.maximized) {
        if (!want) {
            unmaximize(v);
        } else setMax(v, true);
    }
    m.xwlChanged();
}

fn unmaximize(v: *XView) void {
    const w = @min(@as(i32, v.xs.width), S.screen_w - 120);
    const h = @min(@as(i32, v.xs.height), S.screen_h - minTop(v) - m.dockSpace());
    v.x = @divTrunc(S.screen_w - w, 2);
    v.y = @max(minTop(v), @divTrunc(S.screen_h - m.dockSpace() - h - barH(v), 2) + barH(v));
    c.wlr_xwayland_surface_configure(v.xs, @intCast(v.x), @intCast(v.y), @intCast(w), @intCast(h));
    v.maximized = false;
    c.wlr_xwayland_surface_set_maximized(v.xs, false);
    place(v);
}

fn onSetGeometry(l: [*c]c.struct_wl_listener, _: ?*anyopaque) callconv(.c) void {
    const v: *XView = @fieldParentPtr("set_geometry", @as(*c.struct_wl_listener, @ptrCast(l)));
    if (!v.xs.override_redirect) return;
    v.x = v.xs.x;
    v.y = v.xs.y;
    place(v);
}

fn focus(v: *XView) void {
    const surf = v.xs.surface orelse return;
    if (!S.view_tree.node.enabled) c.wlr_scene_node_set_enabled(&S.view_tree.node, true);
    if (v.minimized) {
        v.minimized = false;
        if (v.tree) |t| c.wlr_scene_node_set_enabled(&t.node, true);
        m.xwlChanged();
    }
    const prev = S.seat.keyboard_state.focused_surface;
    if (prev != null and prev != surf) {
        m.deactivateSurface(prev);
        deactivate(prev);
    }
    if (v.tree) |t| c.wlr_scene_node_raise_to_top(&t.node);
    c.wlr_xwayland_surface_activate(v.xs, true);
    c.wlr_xwayland_surface_restack(v.xs, null, c.XCB_STACK_MODE_ABOVE);
    if (c.wlr_seat_get_keyboard(S.seat)) |kb| {
        c.wlr_seat_keyboard_notify_enter(S.seat, surf, &kb.*.keycodes, kb.*.num_keycodes, &kb.*.modifiers);
    }
    refreshBars();
    m.updateChrome();
}

/// Click on an X window: give it the keyboard (true when the surface was an X one).
pub fn focusSurface(surf: *c.struct_wlr_surface) bool {
    const xs: *c.struct_wlr_xwayland_surface = c.wlr_xwayland_surface_try_from_wlr_surface(surf) orelse return false;
    const v = find(xs) orelse return false;
    if (xs.override_redirect) return true;
    focus(v);
    return true;
}

pub fn deactivate(surf: ?*c.struct_wlr_surface) void {
    const s = surf orelse return;
    const xs = c.wlr_xwayland_surface_try_from_wlr_surface(s) orelse return;
    c.wlr_xwayland_surface_activate(xs, false);
}

/// Alt+F4 on an X window.
pub fn close(surf: *c.struct_wlr_surface) bool {
    const xs: *c.struct_wlr_xwayland_surface = c.wlr_xwayland_surface_try_from_wlr_surface(surf) orelse return false;
    c.wlr_xwayland_surface_close(xs);
    return true;
}

pub fn focusedMaximized() bool {
    const s = S.seat.keyboard_state.focused_surface orelse return false;
    const xs: *c.struct_wlr_xwayland_surface = c.wlr_xwayland_surface_try_from_wlr_surface(s) orelse return false;
    const v = find(xs) orelse return false;
    return v.maximized and v.tree != null;
}

/// Alt+drag moves an X window (they have no title bar here).
pub fn beginMove(surf: *c.struct_wlr_surface) bool {
    const xs: *c.struct_wlr_xwayland_surface = c.wlr_xwayland_surface_try_from_wlr_surface(surf) orelse return false;
    const v = find(xs) orelse return false;
    if (xs.override_redirect or v.maximized) return false;
    grab = v;
    grab_off = .{ S.cursor.x - @as(f64, @floatFromInt(v.x)), S.cursor.y - @as(f64, @floatFromInt(v.y)) };
    return true;
}

pub fn moveGrab() void {
    const v = grab orelse return;
    v.x = @intFromFloat(S.cursor.x - grab_off[0]);
    v.y = @max(barH(v), @as(i32, @intFromFloat(S.cursor.y - grab_off[1])));
    place(v);
    c.wlr_xwayland_surface_configure(v.xs, @intCast(v.x), @intCast(v.y), v.xs.width, v.xs.height);
}

fn minimize(v: *XView) void {
    if (v.tree == null or v.minimized) return;
    v.minimized = true;
    c.wlr_scene_node_set_enabled(&v.tree.?.node, false);
    if (focused(v)) {
        c.wlr_xwayland_surface_activate(v.xs, false);
        if (topX(v)) |o| focus(o) else m.focusTopView();
    }
    m.xwlChanged();
}

/// A press on one of our title bars (the topmost thing under the pointer). True when handled.
pub fn barPress(lx: f64, ly: f64, time: u32) bool {
    var dx: f64 = 0;
    var dy: f64 = 0;
    const node = c.wlr_scene_node_at(&S.scene.tree.node, lx, ly, &dx, &dy) orelse return false;
    if (node.*.type != c.WLR_SCENE_NODE_BUFFER) return false;
    const v = blk: {
        for (views) |slot| if (slot) |o| if (o.bar) |b| if (&b.node == node) break :blk o;
        return false;
    };
    const w: f64 = @floatFromInt(v.bar_w);
    if (dx >= w - @as(f64, @floatFromInt(btn_w))) {
        c.wlr_xwayland_surface_close(v.xs);
        return true;
    }
    if (dx >= w - 2 * @as(f64, @floatFromInt(btn_w))) {
        minimize(v);
        return true;
    }
    focus(v);
    if (time -% v.last_click < 500) {
        v.last_click = 0;
        if (v.maximized) unmaximize(v) else setMax(v, true);
        m.xwlChanged();
        return true;
    }
    v.last_click = time;
    if (v.maximized) return true;
    grab = v;
    grab_off = .{ S.cursor.x - @as(f64, @floatFromInt(v.x)), S.cursor.y - @as(f64, @floatFromInt(v.y)) };
    return true;
}

/// X windows for the dock: normal top-level windows (with or without our bar).
pub fn dockViews(out: []*anyopaque) usize {
    var n: usize = 0;
    for (views) |slot| if (slot) |v| {
        if (n >= out.len) break;
        if (v.tree == null or v.xs.override_redirect or v.xs.parent != null) continue;
        out[n] = v;
        n += 1;
    };
    return n;
}
pub fn viewTitle(p: *anyopaque) []const u8 {
    const v: *XView = @ptrCast(@alignCast(p));
    if (v.xs.title) |t| return std.mem.span(t);
    if (v.xs.class) |t| return std.mem.span(t);
    return "Window";
}
/// The window's class ("Penthouse"), which names its .desktop file and icon.
pub fn viewClass(p: *anyopaque) []const u8 {
    const v: *XView = @ptrCast(@alignCast(p));
    return if (v.xs.class) |t| std.mem.span(t) else "";
}
pub fn isMinimized(p: *anyopaque) bool {
    const v: *XView = @ptrCast(@alignCast(p));
    return v.minimized;
}
/// Dock icon click: restore, bring forward, or (when already in front) minimize.
pub fn dockClick(p: *anyopaque) void {
    const v: *XView = @ptrCast(@alignCast(p));
    if (!v.minimized and focused(v)) return minimize(v);
    focus(v);
}
