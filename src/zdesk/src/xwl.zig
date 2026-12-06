//! Xwayland: lets older X11-only apps (Zoom, Slack, ONLYOFFICE and other Flathub apps
//! that have no Wayland mode) open on the Zig OS desktop. Xwayland starts only when the
//! first such app connects (lazy), so it costs nothing until then.
//!
//! X windows have no title bar of their own here, so big ones open maximized and small
//! ones centered. Alt+F4 closes them; Alt+drag moves them.
const std = @import("std");
const c = @import("c.zig").c;
const m = @import("main.zig");
const S = m.S;
const alloc = std.heap.c_allocator;

const XView = struct {
    xs: *c.struct_wlr_xwayland_surface,
    tree: ?*c.struct_wlr_scene_tree = null,
    x: i32 = 0,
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
    v.tree = c.wlr_scene_subsurface_tree_create(S.view_tree, surf);
    if (v.tree == null) return;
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
            const cw = @min(w, S.screen_w);
            const ch = @min(h, S.screen_h);
            v.x = @max(0, @divTrunc(S.screen_w - cw, 2));
            v.y = @max(0, @divTrunc(S.screen_h - m.dockSpace() - ch, 2));
            c.wlr_xwayland_surface_configure(xs, @intCast(v.x), @intCast(v.y), @intCast(cw), @intCast(ch));
        }
    }
    c.wlr_scene_node_set_position(&v.tree.?.node, v.x, v.y);
    if (!xs.override_redirect or c.wlr_xwayland_or_surface_wants_focus(xs)) focus(v);
    m.xwlChanged();
}

fn setMax(v: *XView, on: bool) void {
    v.maximized = on;
    if (on) {
        v.x = 0;
        v.y = 0;
        c.wlr_xwayland_surface_configure(v.xs, 0, 0, @intCast(S.screen_w), @intCast(S.screen_h));
    }
    c.wlr_xwayland_surface_set_maximized(v.xs, on);
    if (v.tree) |t| c.wlr_scene_node_set_position(&t.node, v.x, v.y);
}

fn onUnmap(l: [*c]c.struct_wl_listener, _: ?*anyopaque) callconv(.c) void {
    const v: *XView = @fieldParentPtr("unmap", @as(*c.struct_wl_listener, @ptrCast(l)));
    if (grab == v) grab = null;
    if (v.tree) |t| c.wlr_scene_node_destroy(&t.node);
    v.tree = null;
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
        if (o != skip and o.tree != null and !o.xs.override_redirect) return o;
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
        c.wlr_xwayland_surface_configure(v.xs, 0, 0, @intCast(S.screen_w), @intCast(S.screen_h));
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
            const w = @min(@as(i32, v.xs.width), S.screen_w - 120);
            const h = @min(@as(i32, v.xs.height), S.screen_h - 160);
            v.x = @divTrunc(S.screen_w - w, 2);
            v.y = @divTrunc(S.screen_h - m.dockSpace() - h, 2);
            c.wlr_xwayland_surface_configure(v.xs, @intCast(v.x), @intCast(v.y), @intCast(w), @intCast(h));
            v.maximized = false;
            c.wlr_xwayland_surface_set_maximized(v.xs, false);
            if (v.tree) |t| c.wlr_scene_node_set_position(&t.node, v.x, v.y);
        } else setMax(v, true);
    }
    m.xwlChanged();
}

fn onSetGeometry(l: [*c]c.struct_wl_listener, _: ?*anyopaque) callconv(.c) void {
    const v: *XView = @fieldParentPtr("set_geometry", @as(*c.struct_wl_listener, @ptrCast(l)));
    if (!v.xs.override_redirect) return;
    v.x = v.xs.x;
    v.y = v.xs.y;
    if (v.tree) |t| c.wlr_scene_node_set_position(&t.node, v.x, v.y);
}

fn focus(v: *XView) void {
    const surf = v.xs.surface orelse return;
    if (!S.view_tree.node.enabled) c.wlr_scene_node_set_enabled(&S.view_tree.node, true);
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
    v.y = @max(0, @as(i32, @intFromFloat(S.cursor.y - grab_off[1])));
    if (v.tree) |t| c.wlr_scene_node_set_position(&t.node, v.x, v.y);
    c.wlr_xwayland_surface_configure(v.xs, @intCast(v.x), @intCast(v.y), v.xs.width, v.xs.height);
}
