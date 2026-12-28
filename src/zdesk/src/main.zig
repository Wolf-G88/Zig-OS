//! zdesk: the Zig OS desktop. A Wayland compositor built on wlroots, with the
//! desktop's own UI drawn in Zig: wallpaper, a centered rounded dock at the
//! bottom, a status corner (time, Wi-Fi, Bluetooth) at the top right with a
//! drop-down, an app menu, and a right-click desktop menu.
const std = @import("std");
const xwl = @import("xwl.zig");
const clipboard = @import("clipboard.zig");
const apps = @import("apps.zig");
const addons = @import("addons.zig");
pub const c = @import("c.zig").c;
const wifi = @import("wifi.zig");
const hw = @import("hwctl.zig");
const bt = @import("bt.zig");
const drivers = @import("drivers.zig");
const desktop = @import("desktop.zig");
const osk = @import("osk.zig");
const power = @import("power.zig");
const shot = @import("shot.zig");
pub const icons = @import("icons.zig");
pub const gfx = @import("gfx.zig");

const alloc = std.heap.c_allocator;
pub const font = struct {
    pub var small: gfx.Font = undefined;
    pub var big: gfx.Font = undefined;
    pub var tiny: gfx.Font = undefined; // 8x16, desktop labels at "Small icons"
};

// ------------------------------------------------------------------ colors / layout

pub const glass = gfx.rgba(24, 26, 34, 215);
pub const glass_hi = gfx.rgba(70, 76, 96, 235);
pub const text_col = gfx.rgba(240, 240, 245, 255);
pub const dim_col = gfx.rgba(150, 155, 170, 255);
pub const accent = gfx.rgba(120, 190, 255, 255);
pub const dim_dark = gfx.rgba(90, 95, 110, 255);

const dock_h = 60;
const dock_icon = 44;
const dock_gap = 14;
var status_w: i32 = 200;
const bat_w: i32 = 70; // battery glyph + percent, left of Wi-Fi
pub const status_h = 34;
const menu_w = 280;
const row_h = 40;

// ------------------------------------------------------------------ pixel buffers for our UI

const PixBuf = struct {
    base: c.struct_wlr_buffer,
    canvas: gfx.Canvas,
    gone: bool = false, // pixels freed, the graphics chip has its own copy
};

fn pbDestroy(b: [*c]c.struct_wlr_buffer) callconv(.c) void {
    const self: *PixBuf = @fieldParentPtr("base", @as(*c.struct_wlr_buffer, @ptrCast(b)));
    if (!self.gone) alloc.free(self.canvas.px);
    alloc.destroy(self);
}
fn pbBegin(b: [*c]c.struct_wlr_buffer, flags: u32, data: [*c]?*anyopaque, format: [*c]u32, stride: [*c]usize) callconv(.c) bool {
    _ = flags;
    const self: *PixBuf = @fieldParentPtr("base", @as(*c.struct_wlr_buffer, @ptrCast(b)));
    if (self.gone) return false;
    data.* = self.canvas.px.ptr;
    format.* = c.DRM_FORMAT_ARGB8888;
    stride.* = @intCast(self.canvas.w * 4);
    return true;
}
fn pbEnd(_: [*c]c.struct_wlr_buffer) callconv(.c) void {}

const pb_impl = c.struct_wlr_buffer_impl{
    .destroy = pbDestroy,
    .get_dmabuf = null,
    .get_shm = null,
    .begin_data_ptr_access = pbBegin,
    .end_data_ptr_access = pbEnd,
};

pub fn newPixBuf(w: i32, h: i32) !*PixBuf {
    const pb = try alloc.create(PixBuf);
    pb.gone = false;
    pb.canvas = try gfx.Canvas.init(alloc, w, h);
    c.wlr_buffer_init(&pb.base, &pb_impl, w, h);
    return pb;
}

/// One piece of our own UI: a scene buffer we redraw by swapping in a new PixBuf.
pub const Widget = struct {
    node: ?*c.struct_wlr_scene_buffer = null,
    x: i32 = 0,
    y: i32 = 0,
    w: i32 = 0,
    h: i32 = 0,

    pub fn show(self: *Widget, parent: *c.struct_wlr_scene_tree, pb: *PixBuf, x: i32, y: i32) void {
        self.w = pb.canvas.w;
        self.h = pb.canvas.h;
        self.x = x;
        self.y = y;
        if (self.node) |n| {
            c.wlr_scene_buffer_set_buffer(n, &pb.base);
        } else {
            self.node = c.wlr_scene_buffer_create(parent, &pb.base);
        }
        c.wlr_scene_node_set_position(&self.node.?.node, x, y);
        c.wlr_scene_node_set_enabled(&self.node.?.node, true);
        c.wlr_buffer_drop(&pb.base);
    }
    pub fn hide(self: *Widget) void {
        if (self.node) |n| c.wlr_scene_node_set_enabled(&n.node, false);
    }
    pub fn visible(self: *const Widget) bool {
        return if (self.node) |n| n.node.enabled else false;
    }
    pub fn hit(self: *const Widget, x: f64, y: f64) bool {
        if (!self.visible()) return false;
        const fx: f64 = @floatFromInt(self.x);
        const fy: f64 = @floatFromInt(self.y);
        return x >= fx and y >= fy and x < fx + @as(f64, @floatFromInt(self.w)) and y < fy + @as(f64, @floatFromInt(self.h));
    }
};

// ------------------------------------------------------------------ server state

const View = struct {
    toplevel: *c.struct_wlr_xdg_toplevel,
    tree: *c.struct_wlr_scene_tree,
    x: i32 = 0,
    y: i32 = 0,
    mapped: bool = false,
    map: c.struct_wl_listener = undefined,
    unmap: c.struct_wl_listener = undefined,
    destroy: c.struct_wl_listener = undefined,
    request_move: c.struct_wl_listener = undefined,
    request_resize: c.struct_wl_listener = undefined,
    request_maximize: c.struct_wl_listener = undefined,
    request_fullscreen: c.struct_wl_listener = undefined,
    request_minimize: c.struct_wl_listener = undefined,
    minimized: bool = false,
    maximized: bool = false,
    fullscreen: bool = false,
    saved: [4]i32 = .{ 0, 0, 0, 0 },
    saved_fs: [4]i32 = .{ 0, 0, 0, 0 },
    z: u32 = 0,
};

const Keyboard = struct {
    wlr: *c.struct_wlr_keyboard,
    modifiers: c.struct_wl_listener = undefined,
    key: c.struct_wl_listener = undefined,
    destroy: c.struct_wl_listener = undefined,
};

const Grab = enum { none, move, resize };

const MenuItem = struct { label: []const u8, action: Action, arg: usize = 0 };
pub const Action = enum { computer, trash, report, terminal, firefox, zweb, disks, install, update, files, editor, settings, wifi, vol_up, vol_down, mute, vol_slider, bright_slider, airplane, shortcuts, bluetooth, restart, poweroff, store, drivers, osk, screenshot, camera, addon, none };

pub const S = struct {
    pub var display: *c.struct_wl_display = undefined;
    pub var backend: *c.struct_wlr_backend = undefined;
    pub var session: ?*c.struct_wlr_session = null;
    pub var renderer: *c.struct_wlr_renderer = undefined;
    pub var allocator: *c.struct_wlr_allocator = undefined;
    pub var scene: *c.struct_wlr_scene = undefined;
    pub var scene_layout: *c.struct_wlr_scene_output_layout = undefined;
    pub var layout: *c.struct_wlr_output_layout = undefined;
    pub var bg_tree: *c.struct_wlr_scene_tree = undefined;
    pub var view_tree: *c.struct_wlr_scene_tree = undefined;
    pub var ui_tree: *c.struct_wlr_scene_tree = undefined;
    pub var xdg_shell: *c.struct_wlr_xdg_shell = undefined;
    pub var cursor: *c.struct_wlr_cursor = undefined;
    pub var xcursor: *c.struct_wlr_xcursor_manager = undefined;
    pub var seat: *c.struct_wlr_seat = undefined;

    pub var screen_w: i32 = 1366;
    pub var screen_h: i32 = 768;

    pub var wallpaper: Widget = .{};
    pub var dock: Widget = .{};
    pub var status: Widget = .{};
    pub var dropdown: Widget = .{};
    pub var menu: Widget = .{};
    pub var menu_items: []const MenuItem = &.{};

    pub var grab: Grab = .none;
    pub var grab_view: ?*View = null;
    pub var grab_x: f64 = 0;
    pub var grab_y: f64 = 0;
    pub var grab_box: [4]i32 = .{ 0, 0, 0, 0 };
    pub var resize_edges: u32 = 0;

    pub var have_keyboard = false;
    pub var outputs: [4]?*c.struct_wlr_output = .{ null, null, null, null };

    pub var new_output: c.struct_wl_listener = undefined;
    pub var new_xdg_surface: c.struct_wl_listener = undefined;
    pub var cursor_motion: c.struct_wl_listener = undefined;
    pub var cursor_motion_abs: c.struct_wl_listener = undefined;
    pub var cursor_button: c.struct_wl_listener = undefined;
    pub var cursor_axis: c.struct_wl_listener = undefined;
    pub var cursor_frame: c.struct_wl_listener = undefined;
    pub var new_input: c.struct_wl_listener = undefined;
    pub var request_cursor: c.struct_wl_listener = undefined;
    pub var new_decoration: c.struct_wl_listener = undefined;
    pub var clock_timer: ?*c.struct_wl_event_source = null;
    pub var views: [64]?*View = [_]?*View{null} ** 64;
    pub var hover_dock: i32 = -1;
    pub var hover_menu: i32 = -1;
    pub var hover_dropdown: i32 = -1;
    pub var hover_status: i32 = -1; // 0 clock, 1 wifi, 2 bluetooth
    pub var tooltip: Widget = .{};
    pub var tip_timer: ?*c.struct_wl_event_source = null;
    pub var anim_timer: ?*c.struct_wl_event_source = null;
    pub var anim_phase: u32 = 0;
    pub var desk_icons: Widget = .{};
    pub var desk_hover: i32 = -1;
    pub var desk_sel: i32 = -1;
    pub var desk_last_click: i64 = 0;
    // on-screen indicator for volume/brightness/airplane keys
    pub var osd: Widget = .{};
    pub var osd_timer: ?*c.struct_wl_event_source = null;
    // keyboard shortcuts help
    pub var help: Widget = .{};
    // installed store apps, beside the app menu
    pub var apps_panel: Widget = .{};
    pub var hover_apps: i32 = -1;
    // dock + status pill hide for maximized / full-screen apps
    pub var chrome_off: f32 = 0;
    pub var chrome_target: f32 = 0;
    pub var chrome_timer: ?*c.struct_wl_event_source = null;
    pub var hide_timer: ?*c.struct_wl_event_source = null;
    pub var revealed = false;
    pub var hide_armed = false;
    // slider being dragged in the drop-down
    pub var slider_drag: Action = .none;
    // keyboard
    pub var super_tap = false;
    pub var z_next: u32 = 1;
    pub var switching = false;
    pub var switch_list: [64]*View = undefined;
    pub var switch_n: usize = 0;
    pub var switch_idx: usize = 0;
};

fn listen(sig: *c.struct_wl_signal, l: *c.struct_wl_listener, f: *const fn ([*c]c.struct_wl_listener, ?*anyopaque) callconv(.c) void) void {
    l.notify = f;
    c.wl_signal_add(sig, l);
}

// ------------------------------------------------------------------ drawing our UI

const dock_items = [_]Action{ .settings, .terminal, .firefox, .files, .store };

/// Dock = fixed app icons + one icon per open window of any other app (store apps,
/// GParted, ...), so minimized windows always have a way back.
const DockEnt = struct { action: Action, view: ?*View = null, xv: ?*anyopaque = null };
var dock_ents: [24]DockEnt = undefined;
var dock_n: usize = 0;

fn matchesFixed(app_id: []const u8) bool {
    for (dock_items) |a| if (a != .settings and appMatches(a, app_id)) return true;
    return false;
}
fn buildDockEnts() void {
    dock_n = 0;
    for (dock_items) |a| {
        dock_ents[dock_n] = .{ .action = a };
        dock_n += 1;
    }
    for (S.views) |slot| if (slot) |v| {
        if (!v.mapped or dock_n >= dock_ents.len) continue;
        const aid = if (v.toplevel.app_id) |p| std.mem.span(p) else "";
        if (matchesFixed(aid)) continue;
        dock_ents[dock_n] = .{ .action = .none, .view = v };
        dock_n += 1;
    };
    // X apps (VLC, ...): one icon each so a minimized one always has a way back
    var xs: [12]*anyopaque = undefined;
    const nx = xwl.dockViews(&xs);
    for (xs[0..nx]) |xv| {
        if (dock_n >= dock_ents.len) break;
        dock_ents[dock_n] = .{ .action = .none, .xv = xv };
        dock_n += 1;
    }
}
fn viewTitle(v: *View) []const u8 {
    if (v.toplevel.title) |t| return std.mem.span(t);
    if (v.toplevel.app_id) |t| return std.mem.span(t);
    return "Window";
}
fn drawWindowIcon(cv: *gfx.Canvas, v: *View, x: i32, y: i32, sz: i32) void {
    if (v.toplevel.app_id) |aid| if (icons.draw(cv, std.mem.span(aid), x + 2, y + 2, sz - 4)) return;
    drawLetterIcon(cv, viewTitle(v), x, y, sz);
}
fn drawLetterIcon(cv: *gfx.Canvas, t: []const u8, x: i32, y: i32, sz: i32) void {
    cv.roundRect(x + 2, y + 2, sz - 4, sz - 4, 10, gfx.rgba(70, 110, 200, 255));
    if (t.len > 0) {
        var up: [1]u8 = .{std.ascii.toUpper(t[0])};
        const tw = font.small.textWidth(&up);
        font.small.draw(cv, x + @divTrunc(sz - tw, 2), y + @divTrunc(sz - font.small.h, 2), &up, text_col);
    }
}
fn dockClick(i: usize) void {
    const e = dock_ents[i];
    if (e.xv) |xv| return xwl.dockClick(xv);
    if (e.view) |v| {
        // like Windows: clicking the active window's icon minimizes it
        if (!v.minimized and focusedView() == v) minimize(v) else focusView(v, v.toplevel.base.*.surface);
        return;
    }
    if (e.action == .settings) return toggleAppMenu();
    if (findView(e.action)) |v| {
        if (!v.minimized and focusedView() == v) return minimize(v);
    }
    run(e.action);
}

pub fn drawIcon(cv: *gfx.Canvas, a: Action, x: i32, y: i32, sz: i32) void {
    const fx: f32 = @floatFromInt(x);
    const fy: f32 = @floatFromInt(y);
    const s: f32 = @floatFromInt(sz);
    switch (a) {
        .settings => { // app grid (main menu)
            var r: i32 = 0;
            while (r < 3) : (r += 1) {
                var k: i32 = 0;
                while (k < 3) : (k += 1) cv.roundRect(x + 8 + k * 10, y + 8 + r * 10, 7, 7, 2, text_col);
            }
        },
        .terminal => {
            cv.roundRect(x + 3, y + 5, sz - 6, sz - 10, 6, gfx.rgba(40, 44, 52, 255));
            cv.line(fx + 11, fy + 15, fx + 18, fy + 21, 2.5, gfx.rgba(120, 230, 140, 255));
            cv.line(fx + 18, fy + 21, fx + 11, fy + 27, 2.5, gfx.rgba(120, 230, 140, 255));
            cv.line(fx + 21, fy + 29, fx + 31, fy + 29, 2.5, text_col);
        },
        .firefox => {
            cv.disc(fx + s / 2, fy + s / 2, s / 2 - 4, gfx.rgba(255, 120, 40, 255));
            cv.disc(fx + s / 2 + 2, fy + s / 2 + 1, s / 2 - 11, gfx.rgba(110, 60, 200, 255));
        },
        .files => {
            cv.roundRect(x + 5, y + 9, 14, 8, 3, gfx.rgba(250, 200, 70, 255));
            cv.roundRect(x + 5, y + 13, sz - 10, sz - 20, 4, gfx.rgba(255, 210, 90, 255));
        },
        .store => if (!blitIconSized(cv, "store-44", x, y, 44)) {
            cv.roundRect(x + 3, y + 3, sz - 6, sz - 6, 10, gfx.rgba(110, 70, 200, 255));
            cv.roundRect(x + 12, y + 16, sz - 24, sz - 26, 4, text_col);
        },
        else => {},
    }
}

fn drawWifi(cv: *gfx.Canvas, cx: f32, cy: f32, on: bool) void {
    const col = if (on) text_col else dim_col;
    cv.arc(cx, cy, 0, 2.5, std.math.pi, col);
    cv.arc(cx, cy, 5, 7, 0.75, col);
    cv.arc(cx, cy, 10, 12, 0.75, col);
}

fn drawBluetooth(cv: *gfx.Canvas, cx: f32, cy: f32, on: bool) void {
    const col = if (on) text_col else dim_col;
    cv.line(cx, cy - 9, cx, cy + 9, 1.8, col);
    cv.line(cx, cy - 9, cx + 5, cy - 4.5, 1.8, col);
    cv.line(cx + 5, cy - 4.5, cx - 5, cy + 4.5, 1.8, col);
    cv.line(cx, cy + 9, cx + 5, cy + 4.5, 1.8, col);
    cv.line(cx + 5, cy + 4.5, cx - 5, cy - 4.5, 1.8, col);
}

pub fn readSys(path: []const u8, buf: []u8) []const u8 {
    const f = std.fs.openFileAbsolute(path, .{}) catch return "";
    defer f.close();
    // Raw read: sysfs can answer EINVAL/ENODATA, which std.posix.read treats as unreachable.
    const rc = std.os.linux.read(f.handle, buf.ptr, buf.len);
    if (std.os.linux.E.init(rc) != .SUCCESS) return "";
    return std.mem.trim(u8, buf[0..rc], " \n");
}

fn wifiUp() bool {
    var b: [16]u8 = undefined;
    return std.mem.eql(u8, readSys("/sys/class/net/wlan0/operstate", &b), "up");
}
fn btPresent() bool {
    std.fs.accessAbsolute("/sys/class/bluetooth/hci0", .{}) catch return false;
    return true;
}

fn drawDock() void {
    buildDockEnts();
    const n: i32 = @intCast(dock_n);
    const w = n * dock_icon + (n + 1) * dock_gap;
    const pb = newPixBuf(w, dock_h) catch return;
    pb.canvas.roundRect(0, 0, w, dock_h, dock_h / 2, glass);
    for (dock_ents[0..dock_n], 0..) |ent, i| {
        const a = ent.action;
        const x = dock_gap + @as(i32, @intCast(i)) * (dock_icon + dock_gap);
        const iy = @divTrunc(dock_h - dock_icon, 2);
        const launching = a != .settings and isLaunching(a);
        if (S.hover_dock == @as(i32, @intCast(i)) or launching) {
            // highlight; pulses while the app is starting
            var alpha: u8 = 70;
            if (launching) {
                const ph: i32 = @intCast(S.anim_phase % 16);
                alpha = @intCast(40 + 10 * (if (ph < 8) ph else 16 - ph));
            }
            pb.canvas.roundRect(x - 5, iy - 3, dock_icon + 10, dock_icon + 6, 12, gfx.rgba(255, 255, 255, alpha));
        }
        if (ent.xv) |xv| {
            const class = xwl.viewClass(xv);
            if (class.len == 0 or !icons.draw(&pb.canvas, class, x + 2, iy + 2, dock_icon - 4))
                drawLetterIcon(&pb.canvas, xwl.viewTitle(xv), x, iy, dock_icon);
            pb.canvas.disc(@floatFromInt(x + @divTrunc(dock_icon, 2)), @floatFromInt(dock_h - 5), 2.5, if (xwl.isMinimized(xv)) dim_col else text_col);
        } else if (ent.view) |v| {
            drawWindowIcon(&pb.canvas, v, x, iy, dock_icon);
            pb.canvas.disc(@floatFromInt(x + @divTrunc(dock_icon, 2)), @floatFromInt(dock_h - 5), 2.5, if (v.minimized) dim_col else text_col);
        } else {
            drawIcon(&pb.canvas, a, x, iy, dock_icon);
            if (a != .settings) if (findView(a)) |v| pb.canvas.disc(@floatFromInt(x + @divTrunc(dock_icon, 2)), @floatFromInt(dock_h - 5), 2.5, if (v.minimized) dim_col else text_col);
        }
    }
    S.dock.show(S.ui_tree, pb, @divTrunc(S.screen_w - w, 2), S.screen_h - dock_h - 10);
    placeChrome();
}

fn clockText(buf: []u8) []const u8 {
    var t: c.time_t = c.time(null);
    var tmv: c.struct_tm = undefined;
    _ = c.localtime_r(&t, &tmv);
    if (desktop.cfg.clock24) return std.fmt.bufPrint(buf, "{d:0>2}:{d:0>2}", .{ @as(u32, @intCast(tmv.tm_hour)), @as(u32, @intCast(tmv.tm_min)) }) catch "";
    const h: i32 = if (@mod(tmv.tm_hour, 12) == 0) 12 else @mod(tmv.tm_hour, 12);
    return std.fmt.bufPrint(buf, "{d}:{d:0>2} {s}", .{ h, @as(u32, @intCast(tmv.tm_min)), if (tmv.tm_hour < 12) "AM" else "PM" }) catch "";
}

pub fn drawStatus() void {
    status_w = if (power.hasBattery()) 200 + bat_w else 200; // battery drivers may load after the desktop starts
    const pb = newPixBuf(status_w, status_h) catch return;
    pb.canvas.roundRect(0, 0, status_w, status_h, status_h / 2, if (S.dropdown.visible()) glass_hi else glass);
    switch (S.hover_status) {
        0 => pb.canvas.roundRect(4, 3, status_w - 92 - (if (power.hasBattery()) bat_w else 0), status_h - 6, 14, gfx.rgba(255, 255, 255, 40)),
        1 => pb.canvas.roundRect(status_w - 82, 3, 38, status_h - 6, 12, gfx.rgba(255, 255, 255, 40)),
        2 => pb.canvas.roundRect(status_w - 44, 3, 36, status_h - 6, 12, gfx.rgba(255, 255, 255, 40)),
        else => {},
    }
    var tb: [32]u8 = undefined;
    const t = clockText(&tb);
    font.small.draw(&pb.canvas, 16, @divTrunc(status_h - font.small.h, 2), t, text_col);
    if (power.hasBattery()) {
        if (S.hover_status == 3) pb.canvas.roundRect(status_w - 92 - bat_w, 3, bat_w - 4, status_h - 6, 12, gfx.rgba(255, 255, 255, 40));
        const bx = status_w - 92 - bat_w + 6;
        power.drawBattery(&pb.canvas, bx, @divTrunc(status_h - 14, 2));
        if (power.battery()) |b| {
            var pbuf: [8]u8 = undefined;
            const ptxt = std.fmt.bufPrint(&pbuf, "{d}%", .{b.pct}) catch "";
            font.small.draw(&pb.canvas, bx + 30, @divTrunc(status_h - font.small.h, 2), ptxt, text_col);
        }
    }
    drawWifi(&pb.canvas, @floatFromInt(status_w - 62), status_h - 9, wifiUp());
    drawBluetooth(&pb.canvas, @floatFromInt(status_w - 26), status_h / 2, btPresent() and bt.isOn());
    S.status.show(S.ui_tree, pb, S.screen_w - status_w - 10, 8);
    placeChrome();
}

// ------------------------------------------------------------------ auto-hide for maximized / full-screen apps

fn focusedView() ?*View {
    const surf = S.seat.keyboard_state.focused_surface orelse return null;
    const t = c.wlr_xdg_toplevel_try_from_wlr_surface(surf) orelse return null;
    for (S.views) |slot| if (slot) |v| {
        if (v.toplevel == t and v.mapped and !v.minimized) return v;
    };
    return null;
}

fn autoHide() bool {
    if (!S.view_tree.node.enabled) return false;
    if (xwl.focusedMaximized()) return true;
    const v = focusedView() orelse return false;
    return v.maximized or v.fullscreen;
}

fn popupOpen() bool {
    return S.menu.visible() or S.dropdown.visible() or wifi.visible() or S.help.visible() or bt.visible() or drivers.visible() or S.apps_panel.visible();
}

/// Decide whether the dock and status pill should be showing, and slide them.
pub fn updateChrome() void {
    const auto = autoHide();
    if (!auto) S.revealed = false;
    const want: f32 = if (auto and !S.revealed and !popupOpen()) 1 else 0;
    if (want == S.chrome_target and S.chrome_off == want) return;
    S.chrome_target = want;
    if (want == 1) S.tooltip.hide();
    if (S.chrome_timer == null) S.chrome_timer = c.wl_event_loop_add_timer(c.wl_display_get_event_loop(S.display), onChromeAnim, null);
    _ = c.wl_event_source_timer_update(S.chrome_timer, 1);
}

fn onChromeAnim(_: ?*anyopaque) callconv(.c) c_int {
    const step: f32 = 0.2;
    if (S.chrome_off < S.chrome_target) S.chrome_off = @min(S.chrome_target, S.chrome_off + step) else S.chrome_off = @max(S.chrome_target, S.chrome_off - step);
    placeChrome();
    if (S.chrome_off != S.chrome_target) _ = c.wl_event_source_timer_update(S.chrome_timer, 16);
    return 0;
}

fn placeChrome() void {
    const off = S.chrome_off;
    if (S.dock.node) |n| {
        c.wlr_scene_node_set_position(&n.node, S.dock.x, S.dock.y + @as(i32, @intFromFloat(off * (dock_h + 14))));
        c.wlr_scene_node_set_enabled(&n.node, off < 1);
    }
    if (S.status.node) |n| {
        c.wlr_scene_node_set_position(&n.node, S.status.x, S.status.y - @as(i32, @intFromFloat(off * (status_h + 12))));
        c.wlr_scene_node_set_enabled(&n.node, off < 1);
    }
}

fn inChromeArea(x: f64, y: f64) bool {
    const sh: f64 = @floatFromInt(S.screen_h);
    const sw: f64 = @floatFromInt(S.screen_w);
    if (y >= sh - dock_h - 40) return true;
    return y < status_h + 30 and x >= sw - @as(f64, @floatFromInt(status_w)) - 40;
}

/// Pointer at the bottom edge (or the top edge for full screen) brings the dock back;
/// it slides away again a moment after the pointer leaves.
fn chromeMotion(x: f64, y: f64) void {
    if (!autoHide()) return;
    const fs = if (focusedView()) |v| v.fullscreen else false;
    if (!S.revealed) {
        if (y >= @as(f64, @floatFromInt(S.screen_h)) - 2 or (fs and y <= 1)) {
            S.revealed = true;
            updateChrome();
        }
        return;
    }
    if (inChromeArea(x, y) or popupOpen()) {
        if (S.hide_timer) |t| _ = c.wl_event_source_timer_update(t, 0);
    } else {
        if (S.hide_timer == null) S.hide_timer = c.wl_event_loop_add_timer(c.wl_display_get_event_loop(S.display), onHideTimer, null);
        // only arm once; keep the pending deadline while the pointer stays away
        if (!S.hide_armed) {
            S.hide_armed = true;
            _ = c.wl_event_source_timer_update(S.hide_timer, 1200);
        }
        return;
    }
    S.hide_armed = false;
}

fn onHideTimer(_: ?*anyopaque) callconv(.c) c_int {
    S.hide_armed = false;
    if (inChromeArea(S.cursor.x, S.cursor.y) or popupOpen()) return 0;
    S.revealed = false;
    updateChrome();
    return 0;
}

fn batteryText(buf: []u8) []const u8 {
    return power.batteryText(buf);
}

/// The drop-down for this system (no Drivers entry where the drivers helper isn't installed).
var dropdown_items: []const MenuItem = &dropdown_all;
var dropdown_buf: [dropdown_all.len]MenuItem = undefined;
fn initDropdown() void {
    var n: usize = 0;
    for (dropdown_all) |it| {
        if (it.action == .drivers and !haveFile("/usr/bin/zigos-drivers")) continue;
        dropdown_buf[n] = it;
        n += 1;
    }
    dropdown_items = dropdown_buf[0..n];
}

const dropdown_all = [_]MenuItem{
    .{ .label = "Wi-Fi", .action = .wifi },
    .{ .label = "Volume", .action = .vol_slider },
    .{ .label = "Brightness", .action = .bright_slider },
    .{ .label = "Airplane mode", .action = .airplane },
    .{ .label = "Bluetooth", .action = .bluetooth },
    .{ .label = "Drivers", .action = .drivers },
    .{ .label = "On-screen keyboard", .action = .osk },
    .{ .label = "Battery", .action = .none },
    .{ .label = "Settings", .action = .settings },
    .{ .label = "Save report to USB", .action = .report },
    .{ .label = "Restart", .action = .restart },
    .{ .label = "Power off", .action = .poweroff },
};

fn drawMenu(w: *Widget, items: []const MenuItem, x: i32, y: i32) void {
    const hover: i32 = if (w == &S.menu) S.hover_menu else if (w == &S.dropdown) S.hover_dropdown else -1;
    const h: i32 = @as(i32, @intCast(items.len)) * row_h + 16;
    const pb = newPixBuf(menu_w, h) catch return;
    pb.canvas.roundRect(0, 0, menu_w, h, 16, glass);
    for (items, 0..) |it, i| {
        const ry: i32 = 8 + @as(i32, @intCast(i)) * row_h;
        var lb: [64]u8 = undefined;
        var label: []const u8 = it.label;
        if (it.action == .wifi) {
            label = if (wifiUp()) "Wi-Fi   connected" else "Wi-Fi   not connected";
        } else if (std.mem.eql(u8, it.label, "Battery")) {
            label = batteryText(&lb);
        } else if (std.mem.eql(u8, it.label, "Bluetooth")) {
            label = if (btPresent()) "Bluetooth   on" else "Bluetooth   off";
        }
        if (hover == @as(i32, @intCast(i)) and it.action != .vol_slider and it.action != .bright_slider)
            pb.canvas.roundRect(8, ry + 2, menu_w - 16, row_h - 4, 10, gfx.rgba(255, 255, 255, 45));
        switch (it.action) {
            .vol_slider => {
                if (hover == @as(i32, @intCast(i))) pb.canvas.roundRect(8, ry + 2, sl_x0 - 20, row_h - 4, 10, gfx.rgba(255, 255, 255, 45));
                label = if (hw.muted) "Muted" else "Volume";
                drawSlider(&pb.canvas, ry, if (hw.muted) 0 else hw.volume);
            },
            .bright_slider => if (hw.brightness()) |b| {
                drawSlider(&pb.canvas, ry, b);
            } else {
                label = "Brightness   n/a";
            },
            .airplane => {
                const on = hw.airplaneOn();
                const tx: i32 = menu_w - 70;
                const ty = ry + @divTrunc(row_h - 22, 2);
                pb.canvas.roundRect(tx, ty, 44, 22, 11, if (on) accent else gfx.rgba(90, 95, 110, 255));
                pb.canvas.disc(@floatFromInt(if (on) tx + 33 else tx + 11), @floatFromInt(ty + 11), 8, text_col);
            },
            else => {},
        }
        const col = if (it.action == .poweroff or it.action == .restart) gfx.rgba(255, 170, 160, 255) else text_col;
        font.small.draw(&pb.canvas, 20, ry + @divTrunc(row_h - font.small.h, 2), label, col);
        if (i + 1 < items.len) pb.canvas.rect(16, ry + row_h - 1, menu_w - 32, 1, gfx.rgba(255, 255, 255, 30));
    }
    w.show(S.ui_tree, pb, @max(0, @min(x, S.screen_w - menu_w)), @max(0, @min(y, S.screen_h - h)));
}

const app_menu = [_]MenuItem{
    .{ .label = "Terminal", .action = .terminal },
    .{ .label = "Firefox", .action = .firefox },
    .{ .label = "ZWeb browser", .action = .zweb },
    .{ .label = "Files", .action = .files },
    .{ .label = "Text Editor", .action = .editor },
    .{ .label = "Disks (GParted)", .action = .disks },
    .{ .label = "App Store", .action = .store },
    .{ .label = "Camera", .action = .camera },
    .{ .label = "Screenshot", .action = .screenshot },
    .{ .label = "Drivers", .action = .drivers },
    .{ .label = "Install Zig OS", .action = .install },
    .{ .label = "Update Zig OS", .action = .update },
    .{ .label = "On-screen keyboard", .action = .osk },
    .{ .label = "Keyboard shortcuts", .action = .shortcuts },
    .{ .label = "Settings", .action = .settings },
    .{ .label = "Restart", .action = .restart },
    .{ .label = "Power off", .action = .poweroff },
};
const sl_x0 = 136;
const sl_x1 = menu_w - 26;

fn drawSlider(cv: *gfx.Canvas, ry: i32, level: f32) void {
    const cy = ry + @divTrunc(row_h, 2);
    const len = sl_x1 - sl_x0;
    const fill: i32 = @intFromFloat(@as(f32, @floatFromInt(len)) * std.math.clamp(level, 0, 1));
    cv.roundRect(sl_x0, cy - 3, len, 6, 3, gfx.rgba(255, 255, 255, 50));
    if (fill > 0) cv.roundRect(sl_x0, cy - 3, @max(fill, 6), 6, 3, accent);
    cv.disc(@floatFromInt(sl_x0 + fill), @floatFromInt(cy), 8, text_col);
}

fn sliderLevel(x: f64) f32 {
    const lx: f32 = @floatCast(x - @as(f64, @floatFromInt(S.dropdown.x)));
    return std.math.clamp((lx - sl_x0) / @as(f32, sl_x1 - sl_x0), 0, 1);
}

/// Apply a slider position (click or drag) and redraw the drop-down.
fn sliderSet(a: Action, x: f64) void {
    const v = sliderLevel(x);
    switch (a) {
        .vol_slider => if (@abs(v - hw.volume) >= 0.02 or hw.muted or v == 0 or v == 1) hw.setVolume(v),
        .bright_slider => hw.setBrightness(v),
        else => {},
    }
    drawMenu(&S.dropdown, dropdown_items, S.dropdown.x, S.dropdown.y);
}

fn redrawDropdown() void {
    if (S.dropdown.visible()) drawMenu(&S.dropdown, dropdown_items, S.dropdown.x, S.dropdown.y);
}

fn openDropdown() void {
    hw.refreshVolume(redrawDropdown);
    drawMenu(&S.dropdown, dropdown_items, S.screen_w - menu_w - 10, 8 + status_h + 6);
    drawStatus();
}

var app_menu_buf: [app_menu.len + addons.max]MenuItem = undefined;
var app_menu_len: usize = 0;

/// Running from the boot stick (live) rather than from an installed disk?
fn isLive() bool {
    return haveFile("/run/zigos-media/zigos/usr.sqfs");
}

/// An installed Zig OS on this PC (partition named zigos-root), for "Update Zig OS" from a stick.
fn installedOnDisk() bool {
    var d = std.fs.openDirAbsolute("/sys/class/block", .{ .iterate = true }) catch return false;
    defer d.close();
    var it = d.iterate();
    while (it.next() catch null) |e| {
        var pb: [128]u8 = undefined;
        const p = std.fmt.bufPrint(&pb, "/sys/class/block/{s}/uevent", .{e.name}) catch continue;
        var b: [512]u8 = undefined;
        const t = readSys(p, &b);
        if (std.mem.indexOf(u8, t, "PARTNAME=zigos-root") != null) return true;
    }
    return false;
}

/// The app menu for this moment: "Install Zig OS" only on the live stick; "Update Zig OS"
/// only when there is something to update with (a newer stick running on a PC that has Zig OS
/// installed, or an online update found by the checker, which writes /run/zigos/update-available).
fn currentAppMenu() []const MenuItem {
    const live = isLive();
    const update = if (live) installedOnDisk() else haveFile("/run/zigos/update-available");
    app_menu_len = 0;
    for (app_menu) |it| {
        if (it.action == .install and !live) continue;
        if (it.action == .update and !update) continue;
        if (it.action == .drivers and !haveFile("/usr/bin/zigos-drivers")) continue;
        app_menu_buf[app_menu_len] = it;
        // from the stick, the same step also repairs a broken install (files are kept)
        if (it.action == .update and live) app_menu_buf[app_menu_len].label = "Repair or update Zig OS";
        app_menu_len += 1;
        // add-ons (Game Store, ...) sit right under the App Store
        if (it.action == .store) {
            addons.scan();
            for (addons.list[0..addons.count], 0..) |*ad, k| if (ad.name.n > 0 and ad.exec.n > 0) {
                app_menu_buf[app_menu_len] = .{ .label = ad.name.get(), .action = .addon, .arg = k };
                app_menu_len += 1;
            };
        }
    }
    return app_menu_buf[0..app_menu_len];
}

fn toggleAppMenu() void {
    const was = S.menu.visible() and S.menu_items.ptr == @as([*]const MenuItem, &app_menu_buf);
    closePopups();
    if (!was) {
        const items = currentAppMenu();
        S.menu_items = items;
        const h: i32 = @as(i32, @intCast(items.len)) * row_h + 16;
        const n: i32 = @intCast(dock_n);
        const dw = n * dock_icon + (n + 1) * dock_gap;
        drawMenu(&S.menu, items, @divTrunc(S.screen_w - dw, 2), S.screen_h - dock_h - 10 - h - 8);
        apps.scan();
        drawAppsPanel();
    }
    updateChrome();
}

// ------------------------------------------------------------------ on-screen indicator

const OsdKind = enum { volume, brightness, airplane, mic, screenshot, battery };

fn showOsd(kind: OsdKind, level: ?f32, text: []const u8) void {
    const w: i32 = 300;
    const h: i32 = if (level != null) 84 else 56;
    const pb = newPixBuf(w, h) catch return;
    pb.canvas.roundRect(0, 0, w, h, 18, gfx.rgba(16, 18, 24, 230));
    // small icon on the left
    const ix: f32 = 34;
    const iy: f32 = 28;
    switch (kind) {
        .volume => {
            pb.canvas.roundRect(18, 21, 8, 14, 2, text_col);
            pb.canvas.line(26, 22, 36, 14, 3, text_col);
            pb.canvas.line(26, 34, 36, 42, 3, text_col);
            pb.canvas.line(36, 14, 36, 42, 3, text_col);
            if (hw.muted) {
                pb.canvas.line(42, 22, 52, 34, 2.5, gfx.rgba(255, 140, 130, 255));
                pb.canvas.line(52, 22, 42, 34, 2.5, gfx.rgba(255, 140, 130, 255));
            } else pb.canvas.arc(36, 28, 9, 11, 0.8, text_col);
        },
        .brightness => {
            pb.canvas.disc(ix, iy, 7, text_col);
            var k: f32 = 0;
            while (k < 8) : (k += 1) {
                const a = k * std.math.pi / 4;
                pb.canvas.line(ix + 10 * @cos(a), iy + 10 * @sin(a), ix + 14 * @cos(a), iy + 14 * @sin(a), 2, text_col);
            }
        },
        .airplane => {
            pb.canvas.line(ix, iy - 14, ix, iy + 13, 3.5, text_col);
            pb.canvas.line(ix - 14, iy + 2, ix + 14, iy + 2, 3, text_col);
            pb.canvas.line(ix - 7, iy + 13, ix + 7, iy + 13, 2.5, text_col);
        },
        .mic => {
            pb.canvas.roundRect(28, 12, 12, 22, 6, text_col);
            pb.canvas.line(ix, 38, ix, 44, 2.5, text_col);
        },
        .battery => power.drawBattery(&pb.canvas, 20, 21),
        .screenshot => {
            pb.canvas.roundRect(18, 16, 32, 24, 5, text_col);
            pb.canvas.disc(ix, iy, 7, gfx.rgba(16, 18, 24, 255));
            pb.canvas.disc(ix, iy, 4, text_col);
        },
    }
    font.small.draw(&pb.canvas, 66, 28 - @divTrunc(font.small.h, 2), text, text_col);
    if (level) |lv| {
        const len = w - 48;
        const fill: i32 = @intFromFloat(@as(f32, @floatFromInt(len)) * std.math.clamp(lv, 0, 1));
        pb.canvas.roundRect(24, 60, len, 8, 4, gfx.rgba(255, 255, 255, 50));
        if (fill > 0) pb.canvas.roundRect(24, 60, @max(fill, 8), 8, 4, accent);
    }
    S.osd.show(S.ui_tree, pb, @divTrunc(S.screen_w - w, 2), S.screen_h - dock_h - 40 - h);
    if (S.osd_timer == null) S.osd_timer = c.wl_event_loop_add_timer(c.wl_display_get_event_loop(S.display), onOsd, null);
    _ = c.wl_event_source_timer_update(S.osd_timer, 1600);
    if (S.dropdown.visible()) drawMenu(&S.dropdown, dropdown_items, S.dropdown.x, S.dropdown.y);
}

fn onOsd(_: ?*anyopaque) callconv(.c) c_int {
    S.osd.hide();
    return 0;
}

fn volumeOsd() void {
    var b: [32]u8 = undefined;
    const t = if (hw.muted) "Muted" else std.fmt.bufPrint(&b, "Volume  {d}%", .{@as(u32, @intFromFloat(@round(hw.volume * 100)))}) catch "";
    showOsd(.volume, if (hw.muted) 0 else hw.volume, t);
}

fn brightnessKey(up: bool) void {
    if (hw.stepBrightness(up)) |v| {
        var b: [32]u8 = undefined;
        showOsd(.brightness, v, std.fmt.bufPrint(&b, "Brightness  {d}%", .{@as(u32, @intFromFloat(@round(v * 100)))}) catch "");
    } else showOsd(.brightness, null, "No brightness control");
}

fn toggleAirplane() void {
    const on = !hw.airplaneOn();
    hw.setAirplane(on);
    showOsd(.airplane, null, if (hw.airplaneOn()) "Airplane mode on" else "Airplane mode off");
    drawStatus();
}

fn screenshot() void {
    shot.start(.full, 0);
}
pub fn showOsdShot() void {
    showOsd(.screenshot, null, "Saved to Pictures");
}
/// Screen box of the active window (for window screenshots), null if none.
pub fn focusedWindowBox() ?[4]i32 {
    const v = focusedView() orelse topView(null) orelse return null;
    var geo: c.struct_wlr_box = undefined;
    c.wlr_xdg_surface_get_geometry(v.toplevel.base, &geo);
    const x = @max(0, v.x + geo.x);
    const y = @max(0, v.y + geo.y);
    return .{ x, y, @min(geo.width, S.screen_w - x), @min(geo.height, S.screen_h - y) };
}

// ------------------------------------------------------------------ keyboard shortcuts help

const shortcut_rows = [_][2][]const u8{
    .{ "Windows key", "Open the app menu" },
    .{ "Alt + Tab", "Switch windows" },
    .{ "Alt + F4", "Close the window" },
    .{ "Windows + Up", "Maximize the window" },
    .{ "Windows + Down", "Restore the window" },
    .{ "Windows + D", "Show the desktop" },
    .{ "Windows + E", "Files" },
    .{ "Ctrl + Alt + T", "Terminal" },
    .{ "Ctrl + Shift + Esc", "Den Task Manager" },
    .{ "Print Screen", "Screenshot into Pictures" },
    .{ "Shift + Print Screen", "Screenshot of an area (drag)" },
    .{ "Alt + Print Screen", "Screenshot of the window" },
    .{ "F11", "Full screen (in Firefox)" },
    .{ "Volume keys", "Louder, quieter, mute" },
    .{ "Brightness keys", "Brighter, dimmer" },
    .{ "Airplane key", "Wi-Fi + Bluetooth off/on" },
};

fn showHelp() void {
    const w: i32 = 560;
    const lh: i32 = 32;
    const h: i32 = 70 + @as(i32, shortcut_rows.len) * lh + 44;
    const pb = newPixBuf(w, h) catch return;
    pb.canvas.roundRect(0, 0, w, h, 18, glass);
    font.big.draw(&pb.canvas, 28, 20, "Keyboard shortcuts", text_col);
    for (shortcut_rows, 0..) |r, i| {
        const y = 70 + @as(i32, @intCast(i)) * lh;
        pb.canvas.roundRect(24, y, 190, lh - 6, 8, gfx.rgba(255, 255, 255, 28));
        font.small.draw(&pb.canvas, 36, y + @divTrunc(lh - 6 - font.small.h, 2), r[0], accent);
        font.small.draw(&pb.canvas, 232, y + @divTrunc(lh - 6 - font.small.h, 2), r[1], text_col);
    }
    font.small.draw(&pb.canvas, 28, h - 34, "Click anywhere or press Esc to close", dim_col);
    S.help.show(S.ui_tree, pb, @divTrunc(S.screen_w - w, 2), @max(10, @divTrunc(S.screen_h - h, 2)));
}

fn closePopups() void {
    desktop.closeMenus();
    S.help.hide();
    bt.close();
    drivers.close();
    S.hover_menu = -1;
    S.hover_dropdown = -1;
    S.menu.hide();
    S.apps_panel.hide();
    S.hover_apps = -1;
    wifi.close();
    if (S.dropdown.visible()) {
        S.dropdown.hide();
        drawStatus();
    }
    updateChrome();
}

fn drawWallpaper() void {
    if (desktop.wallpaperPath()) |wp| user: {
        const f = std.fs.openFileAbsolute(wp, .{}) catch break :user;
        defer f.close();
        const w = desktop.cfg.wp_w;
        const h = desktop.cfg.wp_h;
        if ((f.getEndPos() catch 0) != @as(u64, @intCast(w * h * 4))) break :user;
        const pb = newPixBuf(w, h) catch break :user;
        _ = f.readAll(std.mem.sliceAsBytes(pb.canvas.px)) catch {};
        showWallpaper(pb);
        return;
    }
    // 1366x768 (Stream build) or 1920x1080 (universal build) raw BGRA; scaled to the screen.
    const f = std.fs.openFileAbsolute("/usr/share/zigos/wallpaper.bgra", .{}) catch {
        const pb = newPixBuf(1366, 768) catch return;
        // No picture: soft gradient.
        var y: i32 = 0;
        while (y < 768) : (y += 1) {
            const t: u32 = @intCast(@divTrunc(y * 60, 768));
            pb.canvas.rect(0, y, 1366, 1, gfx.rgba(@intCast(20 + t), @intCast(30 + t), @intCast(60 + t), 255));
        }
        showWallpaper(pb);
        return;
    };
    defer f.close();
    const size = f.getEndPos() catch 0;
    const big = size == 1920 * 1080 * 4;
    const pb = newPixBuf(if (big) 1920 else 1366, if (big) 1080 else 768) catch return;
    _ = f.readAll(std.mem.sliceAsBytes(pb.canvas.px)) catch {};
    showWallpaper(pb);
}
/// Shows the picture at the screen's own size: a bigger one only costs memory.
fn showWallpaper(big: *PixBuf) void {
    const pb = shrinkPicture(big, S.screen_w, S.screen_h) orelse big;
    if (pb != big) c.wlr_buffer_drop(&big.base);
    wallpaper_pb = pb;
    S.wallpaper.show(S.bg_tree, pb, 0, 0);
    c.wlr_scene_buffer_set_dest_size(S.wallpaper.node.?, S.screen_w, S.screen_h);
}

/// The wallpaper while its pixels are still in our own memory.
var wallpaper_pb: ?*PixBuf = null;

/// With a graphics chip, the wallpaper is in graphics memory after the first picture on screen, so
/// our copy can go (8 MB at 1920x1080). Without one, the picture is drawn from our copy: it stays.
fn freeWallpaperCopy() void {
    const pb = wallpaper_pb orelse return;
    const node = S.wallpaper.node orelse return;
    if (node.buffer != &pb.base or node.texture == null) return;
    wallpaper_pb = null;
    if (c.wlr_renderer_is_pixman(S.renderer)) return;
    alloc.free(pb.canvas.px);
    pb.canvas.px = &.{};
    pb.gone = true;
}

/// A smaller copy of `src`, each pixel the average of the area it covers. Null if `src` is no
/// bigger than the wanted size.
fn shrinkPicture(src: *PixBuf, w: i32, h: i32) ?*PixBuf {
    const sw = src.canvas.w;
    const sh = src.canvas.h;
    if (w < 1 or h < 1 or w > sw or h > sh or (w == sw and h == sh)) return null;
    const pb = newPixBuf(w, h) catch return null;
    const sum = alloc.alloc([3]f32, @intCast(w)) catch {
        c.wlr_buffer_drop(&pb.base);
        return null;
    };
    defer alloc.free(sum);
    const step_x = @as(f32, @floatFromInt(sw)) / @as(f32, @floatFromInt(w));
    const step_y = @as(f32, @floatFromInt(sh)) / @as(f32, @floatFromInt(h));
    const area = 1.0 / (step_x * step_y);
    for (0..@intCast(h)) |y| {
        @memset(sum, .{ 0, 0, 0 });
        const y0 = @as(f32, @floatFromInt(y)) * step_y;
        const y1 = y0 + step_y;
        var sy: usize = @intFromFloat(y0);
        while (sy < sh and @as(f32, @floatFromInt(sy)) < y1) : (sy += 1) {
            const part_y = @min(y1, @as(f32, @floatFromInt(sy + 1))) - @max(y0, @as(f32, @floatFromInt(sy)));
            const line = src.canvas.px[sy * @as(usize, @intCast(sw)) ..][0..@intCast(sw)];
            for (sum, 0..) |*s, x| {
                const x0 = @as(f32, @floatFromInt(x)) * step_x;
                const x1 = x0 + step_x;
                var sx: usize = @intFromFloat(x0);
                while (sx < sw and @as(f32, @floatFromInt(sx)) < x1) : (sx += 1) {
                    const k = part_y * (@min(x1, @as(f32, @floatFromInt(sx + 1))) - @max(x0, @as(f32, @floatFromInt(sx))));
                    const p = line[sx];
                    s[0] += k * @as(f32, @floatFromInt(p & 255));
                    s[1] += k * @as(f32, @floatFromInt(p >> 8 & 255));
                    s[2] += k * @as(f32, @floatFromInt(p >> 16 & 255));
                }
            }
        }
        const out = pb.canvas.px[y * @as(usize, @intCast(w)) ..][0..@intCast(w)];
        for (sum, out) |s, *o| {
            var v: [3]u32 = undefined;
            for (s, &v) |f, *i| i.* = @intFromFloat(@min(255, f * area + 0.5));
            o.* = 0xff000000 | v[2] << 16 | v[1] << 8 | v[0];
        }
    }
    return pb;
}

// ------------------------------------------------------------------ desktop icons
// Art can be swapped without rebuilding: /usr/share/zigos/icons/<name>.bgra (64x64 BGRA,
// made from a PNG at ISO build time). Without a file, a drawn placeholder is used.

fn trashPath(buf: []u8) []const u8 {
    const home = std.posix.getenv("HOME") orelse "/root";
    return std.fmt.bufPrint(buf, "{s}/.local/share/Trash/files", .{home}) catch "/root/.local/share/Trash/files";
}

pub fn trashFull() bool {
    var b: [256]u8 = undefined;
    var d = std.fs.openDirAbsolute(trashPath(&b), .{ .iterate = true }) catch return false;
    defer d.close();
    var it = d.iterate();
    return (it.next() catch null) != null;
}


fn layoutUi() void {
    drawWallpaper();
    desktop.draw();
    drawDock();
    drawStatus();
}

// ------------------------------------------------------------------ actions

fn spawn(cmd: [:0]const u8) void {
    const pid = c.fork();
    if (pid == 0) {
        // double fork: the app is re-parented to init, so no zombies pile up here
        if (c.fork() != 0) c._exit(0);
        _ = c.setsid();
        const argv = [_:null]?[*:0]const u8{ "/bin/sh", "-c", cmd.ptr };
        _ = c.execv("/bin/sh", @ptrCast(&argv));
        c._exit(127);
    }
    if (pid > 0) _ = std.posix.waitpid(pid, 0);
}

fn haveFile(p: []const u8) bool {
    std.fs.accessAbsolute(p, .{}) catch return false;
    return true;
}

// ------------------------------------------------------------------ launching

const Launch = struct { action: Action = .none, active: bool = false, started: i64 = 0 };
var launches: [8]Launch = [_]Launch{.{}} ** 8;

fn appMatches(a: Action, app_id: []const u8) bool {
    return switch (a) {
        .firefox => std.ascii.indexOfIgnoreCase(app_id, "firefox") != null,
        .files => std.ascii.indexOfIgnoreCase(app_id, "zfiles") != null or std.ascii.indexOfIgnoreCase(app_id, "files") != null,
        .terminal => std.ascii.indexOfIgnoreCase(app_id, "zterm") != null or std.ascii.indexOfIgnoreCase(app_id, "foot") != null,
        .editor => std.ascii.indexOfIgnoreCase(app_id, "zedit") != null,
        .zweb => std.ascii.indexOfIgnoreCase(app_id, "zweb") != null,
        .disks => std.ascii.indexOfIgnoreCase(app_id, "gparted") != null,
        .store => std.ascii.indexOfIgnoreCase(app_id, "zstore") != null,
        .settings => std.ascii.indexOfIgnoreCase(app_id, "zsettings") != null,
        .camera => std.ascii.indexOfIgnoreCase(app_id, "zcamera") != null,
        else => false,
    };
}

fn findView(a: Action) ?*View {
    for (S.views) |vo| if (vo) |v| {
        if (!v.mapped) continue;
        if (v.toplevel.app_id) |aid| if (appMatches(a, std.mem.span(aid))) return v;
    };
    return null;
}

fn isLaunching(a: Action) bool {
    const now = std.time.timestamp();
    for (&launches) |*l| if (l.active and l.action == a) {
        if (now - l.started > 90) l.active = false else return true;
    };
    return false;
}

fn anyLaunching() bool {
    for (launches) |l| if (l.active) return true;
    return false;
}

fn markLaunching(a: Action) void {
    for (&launches) |*l| if (!l.active) {
        l.* = .{ .action = a, .active = true, .started = std.time.timestamp() };
        break;
    };
    if (S.anim_timer == null) S.anim_timer = c.wl_event_loop_add_timer(c.wl_display_get_event_loop(S.display), onAnim, null);
    _ = c.wl_event_source_timer_update(S.anim_timer, 80);
    drawDock();
}

fn onAnim(_: ?*anyopaque) callconv(.c) c_int {
    S.anim_phase +%= 1;
    drawDock();
    if (anyLaunching()) _ = c.wl_event_source_timer_update(S.anim_timer, 80);
    return 0;
}

/// Apps that should have one window: bring the open one forward instead of starting another.
/// While an app is starting, more clicks do nothing (the dock icon pulses meanwhile).
fn launchOnce(a: Action, cmd: [:0]const u8) void {
    if (findView(a)) |v| {
        focusView(v, v.toplevel.base.*.surface);
        return;
    }
    if (isLaunching(a)) return;
    markLaunching(a);
    spawn(cmd);
}

fn runAddon(k: usize) void {
    closePopups();
    if (k >= addons.count) return;
    var cb: [200:0]u8 = undefined;
    const cmd = std.fmt.bufPrintZ(&cb, "{s}", .{addons.list[k].exec.get()}) catch return;
    spawn(cmd);
}

fn run(a: Action) void {
    closePopups();
    switch (a) {
        .terminal => launchOnce(.terminal, "/usr/bin/zterm"),
        .firefox => if (haveFile("/opt/firefox/firefox"))
            launchOnce(.firefox, "/usr/bin/firefox")
        else
            spawn("zterm -e sh -c 'echo Firefox is not on this build.; echo; sh'"),
        .zweb => launchOnce(.zweb, "/usr/bin/zweb"),
        .store => launchOnce(.store, "/usr/bin/zstore"),
        .disks => launchOnce(.disks, "zoo /usr/bin/zmount gparted"),
        .install => spawn("zterm --title 'Install Zig OS' -e sh -c 'zoo /usr/sbin/zigos-install; echo; echo Done. Close this window.; sh'"),
        .update => if (isLive())
            spawn("/usr/bin/zupdater --stick")
        else
            spawn("/usr/bin/zupdater --online"),
        .editor => spawn("/usr/bin/zedit"),
        .vol_up, .vol_down => {
            hw.stepVolume(a == .vol_up, volumeOsd);
        },
        .mute => {
            hw.toggleMute(volumeOsd);
        },
        .vol_slider, .bright_slider => {},
        .airplane => toggleAirplane(),
        .shortcuts => showHelp(),
        .bluetooth => bt.open(),
        .drivers => drivers.open(),
        .osk => osk.toggle(),
        .screenshot => shot.open(),
        .camera => launchOnce(.camera, "/usr/bin/zcamera"),
        .addon => {},
        .files => if (haveFile("/usr/bin/zfiles")) launchOnce(.files, "/usr/bin/zfiles") else spawn("zterm -e sh -c 'echo The file manager comes in the next build. Shell for now:; ls -l ~; sh'"),
        .settings => launchOnce(.settings, "/usr/bin/zsettings"),
        .wifi => wifi.open(),
        .report => wifi.saveReport(),
        .computer => if (!isLaunching(.files)) {
            markLaunching(.files);
            spawn("/usr/bin/zfiles computer:");
        },
        .trash => if (!isLaunching(.files)) {
            var b: [256]u8 = undefined;
            var cb: [300:0]u8 = undefined;
            const tp = trashPath(&b);
            std.fs.cwd().makePath(tp) catch {};
            const cmd = std.fmt.bufPrintZ(&cb, "/usr/bin/zfiles '{s}'", .{tp}) catch return;
            markLaunching(.files);
            spawn(cmd);
        },
        .restart => {
            _ = c.sync();
            _ = c.reboot(c.RB_AUTOBOOT);
        },
        .poweroff => {
            _ = c.sync();
            _ = c.reboot(c.RB_POWER_OFF);
        },
        .none => {},
    }
}

/// Returns true when the click was on our own UI.
fn uiClick(x: f64, y: f64, button: u32) bool {
    S.tooltip.hide();
    if (osk.click(x, y)) return true;
    if (shot.click(x, y)) return true;
    if (S.help.visible()) {
        S.help.hide();
        return true;
    }
    if (wifi.click(x, y)) return true;
    if (bt.click(x, y)) return true;
    if (drivers.click(x, y)) return true;
    if (desktop.clickOverlay(x, y, button)) return true;
    if (!S.menu.visible() and !S.dropdown.visible() and viewAt(x, y, null, null, null) == null and desktop.clickIcon(x, y, button)) return true;
    if (S.apps_panel.hit(x, y)) {
        const r = appsRowAt(y);
        if (r >= 0) launchStoreApp(@intCast(r));
        return true;
    }
    if (S.menu.hit(x, y)) {
        const i: usize = @intFromFloat((y - @as(f64, @floatFromInt(S.menu.y)) - 8) / row_h);
        if (i < S.menu_items.len) {
            if (S.menu_items[i].action == .addon) runAddon(S.menu_items[i].arg) else run(S.menu_items[i].action);
        }
        return true;
    }
    if (S.dropdown.hit(x, y)) {
        const i: usize = @intFromFloat(@max(0, (y - @as(f64, @floatFromInt(S.dropdown.y)) - 8) / row_h));
        if (i >= dropdown_items.len) return true;
        const a = dropdown_items[i].action;
        const lx = x - @as(f64, @floatFromInt(S.dropdown.x));
        switch (a) {
            .vol_slider, .bright_slider => {
                if (lx >= sl_x0 - 14) {
                    S.slider_drag = a;
                    sliderSet(a, x);
                } else if (a == .vol_slider) {
                    hw.toggleMute(redrawDropdown);
                }
            },
            .airplane => {
                hw.setAirplane(!hw.airplaneOn());
                drawMenu(&S.dropdown, dropdown_items, S.dropdown.x, S.dropdown.y);
                drawStatus();
            },
            .none => {},
            else => run(a),
        }
        return true;
    }
    if (S.status.hit(x, y)) {
        // the Wi-Fi icon opens the network list directly
        const lx: i32 = @as(i32, @intFromFloat(x)) - S.status.x;
        if (lx >= status_w - 82 and lx < status_w - 44) {
            const was_open = wifi.visible();
            closePopups();
            if (!was_open) wifi.open();
            return true;
        }
        if (power.hasBattery() and lx >= status_w - 92 - bat_w and lx < status_w - 88 and lx < status_w - 82) { // battery opens Power settings
            closePopups();
            spawn("/usr/bin/zsettings --page power");
            return true;
        }
        if (lx >= status_w - 44) { // the Bluetooth icon opens the device list
            const was_open = bt.visible();
            closePopups();
            if (!was_open) bt.open();
            return true;
        }
        const was = S.dropdown.visible();
        closePopups();
        if (!was) openDropdown();
        return true;
    }
    if (S.dock.hit(x, y)) {
        const rel: i32 = @as(i32, @intFromFloat(x)) - S.dock.x - dock_gap / 2;
        const i: usize = @intCast(@max(0, @divTrunc(rel, dock_icon + dock_gap)));
        if (i < dock_n) dockClick(i);
        return true;
    }
    // Anywhere else closes popups; right-click on the bare desktop opens its menu.
    const had_popup = S.menu.visible() or S.dropdown.visible() or wifi.visible() or bt.visible() or drivers.visible();
    closePopups();
    if (button == c.BTN_RIGHT and viewAt(x, y, null, null, null) == null) {
        desktop.clickBare(x, y);
        return true;
    }
    return had_popup and viewAt(x, y, null, null, null) == null;
}

fn onClock(_: ?*anyopaque) callconv(.c) c_int {
    drawStatus();
    desktop.draw();
    _ = c.wl_event_source_timer_update(S.clock_timer, 15000);
    return 0;
}

// ------------------------------------------------------------------ views

fn viewAt(lx: f64, ly: f64, surface: ?*?*c.struct_wlr_surface, sx: ?*f64, sy: ?*f64) ?*View {
    var dx: f64 = 0;
    var dy: f64 = 0;
    const node = c.wlr_scene_node_at(&S.view_tree.node, lx, ly, &dx, &dy) orelse return null;
    if (node.*.type != c.WLR_SCENE_NODE_BUFFER) return null;
    const sbuf = c.wlr_scene_buffer_from_node(node);
    const ssurf = c.wlr_scene_surface_try_from_buffer(sbuf) orelse return null;
    if (surface) |p| p.* = ssurf.*.surface;
    if (sx) |p| p.* = dx;
    if (sy) |p| p.* = dy;
    var tree: ?*c.struct_wlr_scene_tree = node.*.parent;
    while (tree) |t| {
        if (t.node.data) |d| return @ptrCast(@alignCast(d));
        tree = t.node.parent;
    }
    return null;
}

fn focusView(view: *View, surface: *c.struct_wlr_surface) void {
    if (!S.view_tree.node.enabled) c.wlr_scene_node_set_enabled(&S.view_tree.node, true);
    if (view.minimized) {
        view.minimized = false;
        c.wlr_scene_node_set_enabled(&view.tree.node, true);
        drawDock();
    }
    if (!S.switching) {
        view.z = S.z_next;
        S.z_next += 1;
    }
    defer updateChrome();
    defer xwl.refreshBars();
    const prev = S.seat.keyboard_state.focused_surface;
    if (prev == surface) {
        c.wlr_scene_node_raise_to_top(&view.tree.node);
        return;
    }
    if (prev) |p| {
        if (c.wlr_xdg_toplevel_try_from_wlr_surface(p)) |pt| _ = c.wlr_xdg_toplevel_set_activated(pt, false);
        xwl.deactivate(p);
    }
    c.wlr_scene_node_raise_to_top(&view.tree.node);
    _ = c.wlr_xdg_toplevel_set_activated(view.toplevel, true);
    if (c.wlr_seat_get_keyboard(S.seat)) |kb| {
        c.wlr_seat_keyboard_notify_enter(S.seat, view.toplevel.base.*.surface, &kb.*.keycodes, kb.*.num_keycodes, &kb.*.modifiers);
    }
}

fn viewMap(l: [*c]c.struct_wl_listener, _: ?*anyopaque) callconv(.c) void {
    const view: *View = @fieldParentPtr("map", @as(*c.struct_wl_listener, @ptrCast(l)));
    view.mapped = true;
    // Center new windows, and shrink any that are bigger than the screen.
    var geo: c.struct_wlr_box = undefined;
    c.wlr_xdg_surface_get_geometry(view.toplevel.base, &geo);
    const max_w = S.screen_w - 40;
    const max_h = S.screen_h - dock_h - 60;
    if (geo.width > max_w or geo.height > max_h) {
        _ = c.wlr_xdg_toplevel_set_size(view.toplevel, @min(geo.width, max_w), @min(geo.height, max_h));
        geo.width = @min(geo.width, max_w);
        geo.height = @min(geo.height, max_h);
    }
    view.x = @divTrunc(S.screen_w - geo.width, 2);
    view.y = @max(48, @divTrunc(S.screen_h - dock_h - geo.height, 2));
    c.wlr_scene_node_set_position(&view.tree.node, view.x, view.y);
    focusView(view, view.toplevel.base.*.surface);
    // a launch we were waiting for has its window now
    if (view.toplevel.app_id) |aid| for (&launches) |*ln| {
        if (ln.active and appMatches(ln.action, std.mem.span(aid))) ln.active = false;
    };
    drawDock();
}
fn viewUnmap(l: [*c]c.struct_wl_listener, _: ?*anyopaque) callconv(.c) void {
    const view: *View = @fieldParentPtr("unmap", @as(*c.struct_wl_listener, @ptrCast(l)));
    view.mapped = false;
    if (view.minimized) {
        view.minimized = false;
        c.wlr_scene_node_set_enabled(&view.tree.node, true);
    }
    defer drawDock();
    if (S.grab_view == view) {
        S.grab = .none;
        S.grab_view = null;
    }
    S.switching = false;
    // hand the keyboard to the window that was under it
    if (topView(view)) |next| focusView(next, next.toplevel.base.*.surface) else {
        c.wlr_seat_keyboard_clear_focus(S.seat);
        updateChrome();
    }
}

/// The most recently used mapped window, other than `skip`.
fn topView(skip: ?*View) ?*View {
    var best: ?*View = null;
    for (S.views) |slot| if (slot) |v| {
        if (v == skip or !v.mapped or v.minimized) continue;
        if (best == null or v.z > best.?.z) best = v;
    };
    return best;
}
fn viewDestroy(l: [*c]c.struct_wl_listener, _: ?*anyopaque) callconv(.c) void {
    const view: *View = @fieldParentPtr("destroy", @as(*c.struct_wl_listener, @ptrCast(l)));
    c.wl_list_remove(&view.map.link);
    c.wl_list_remove(&view.unmap.link);
    c.wl_list_remove(&view.destroy.link);
    c.wl_list_remove(&view.request_move.link);
    c.wl_list_remove(&view.request_resize.link);
    c.wl_list_remove(&view.request_maximize.link);
    c.wl_list_remove(&view.request_fullscreen.link);
    for (&S.views) |*slot| if (slot.* == view) {
        slot.* = null;
    };
    alloc.destroy(view);
    drawDock();
}

fn beginGrab(view: *View, mode: Grab, edges: u32) void {
    const focused = S.seat.pointer_state.focused_surface;
    if (focused == null or c.wlr_surface_get_root_surface(focused) != view.toplevel.base.*.surface) return;
    S.grab_view = view;
    S.grab = mode;
    S.grab_x = S.cursor.x;
    S.grab_y = S.cursor.y;
    var geo: c.struct_wlr_box = undefined;
    c.wlr_xdg_surface_get_geometry(view.toplevel.base, &geo);
    S.grab_box = .{ view.x, view.y, geo.width, geo.height };
    S.resize_edges = edges;
}
fn viewRequestMove(l: [*c]c.struct_wl_listener, _: ?*anyopaque) callconv(.c) void {
    const view: *View = @fieldParentPtr("request_move", @as(*c.struct_wl_listener, @ptrCast(l)));
    beginGrab(view, .move, 0);
}
fn viewRequestResize(l: [*c]c.struct_wl_listener, data: ?*anyopaque) callconv(.c) void {
    const view: *View = @fieldParentPtr("request_resize", @as(*c.struct_wl_listener, @ptrCast(l)));
    const ev: *c.struct_wlr_xdg_toplevel_resize_event = @ptrCast(@alignCast(data));
    beginGrab(view, .resize, ev.edges);
}
fn viewRequestMaximize(l: [*c]c.struct_wl_listener, _: ?*anyopaque) callconv(.c) void {
    const view: *View = @fieldParentPtr("request_maximize", @as(*c.struct_wl_listener, @ptrCast(l)));
    if (!view.toplevel.base.*.initialized) return;
    var geo: c.struct_wlr_box = undefined;
    c.wlr_xdg_surface_get_geometry(view.toplevel.base, &geo);
    if (!view.maximized) {
        view.saved = .{ view.x, view.y, geo.width, geo.height };
        view.x = 0;
        view.y = 0;
        // the dock and status pill slide away, so a maximized window gets the whole screen
        _ = c.wlr_xdg_toplevel_set_size(view.toplevel, S.screen_w, S.screen_h);
    } else {
        view.x = view.saved[0];
        view.y = view.saved[1];
        _ = c.wlr_xdg_toplevel_set_size(view.toplevel, view.saved[2], view.saved[3]);
    }
    view.maximized = !view.maximized;
    _ = c.wlr_xdg_toplevel_set_maximized(view.toplevel, view.maximized);
    c.wlr_scene_node_set_position(&view.tree.node, view.x, view.y);
    updateChrome();
}

fn setMaximized(view: *View, on: bool) void {
    if (view.maximized != on and !view.fullscreen) viewRequestMaximize(&view.request_maximize, null);
}

fn viewRequestFullscreen(l: [*c]c.struct_wl_listener, _: ?*anyopaque) callconv(.c) void {
    const view: *View = @fieldParentPtr("request_fullscreen", @as(*c.struct_wl_listener, @ptrCast(l)));
    if (!view.toplevel.base.*.initialized) return;
    const want = view.toplevel.requested.fullscreen;
    if (want != view.fullscreen) {
        if (want) {
            var geo: c.struct_wlr_box = undefined;
            c.wlr_xdg_surface_get_geometry(view.toplevel.base, &geo);
            view.saved_fs = .{ view.x, view.y, geo.width, geo.height };
            view.x = 0;
            view.y = 0;
            _ = c.wlr_xdg_toplevel_set_size(view.toplevel, S.screen_w, S.screen_h);
        } else {
            view.x = view.saved_fs[0];
            view.y = view.saved_fs[1];
            _ = c.wlr_xdg_toplevel_set_size(view.toplevel, view.saved_fs[2], view.saved_fs[3]);
        }
        view.fullscreen = want;
        c.wlr_scene_node_set_position(&view.tree.node, view.x, view.y);
    }
    _ = c.wlr_xdg_toplevel_set_fullscreen(view.toplevel, view.fullscreen);
    focusView(view, view.toplevel.base.*.surface);
    S.revealed = false;
    updateChrome();
}

fn newXdgSurface(_: [*c]c.struct_wl_listener, data: ?*anyopaque) callconv(.c) void {
    const xs: *c.struct_wlr_xdg_surface = @ptrCast(@alignCast(data));
    if (xs.role == c.WLR_XDG_SURFACE_ROLE_POPUP) {
        const parent = c.wlr_xdg_surface_try_from_wlr_surface(xs.unnamed_0.popup.*.parent) orelse return;
        const parent_tree: *c.struct_wlr_scene_tree = @ptrCast(@alignCast(parent.*.data));
        xs.data = c.wlr_scene_xdg_surface_create(parent_tree, xs);
        return;
    }
    if (xs.role != c.WLR_XDG_SURFACE_ROLE_TOPLEVEL) return;
    const view = alloc.create(View) catch return;
    view.* = .{ .toplevel = xs.unnamed_0.toplevel, .tree = c.wlr_scene_xdg_surface_create(S.view_tree, xs) };
    view.tree.node.data = view;
    xs.data = view.tree;
    for (&S.views) |*slot| if (slot.* == null) {
        slot.* = view;
        break;
    };
    listen(&xs.surface.*.events.map, &view.map, viewMap);
    listen(&xs.surface.*.events.unmap, &view.unmap, viewUnmap);
    listen(&xs.events.destroy, &view.destroy, viewDestroy);
    listen(&view.toplevel.events.request_move, &view.request_move, viewRequestMove);
    listen(&view.toplevel.events.request_resize, &view.request_resize, viewRequestResize);
    listen(&view.toplevel.events.request_maximize, &view.request_maximize, viewRequestMaximize);
    listen(&view.toplevel.events.request_fullscreen, &view.request_fullscreen, viewRequestFullscreen);
    listen(&view.toplevel.events.request_minimize, &view.request_minimize, viewRequestMinimize);
}

fn viewRequestMinimize(l: [*c]c.struct_wl_listener, _: ?*anyopaque) callconv(.c) void {
    const view: *View = @fieldParentPtr("request_minimize", @as(*c.struct_wl_listener, @ptrCast(l)));
    minimize(view);
}

/// Hide a window; its dock icon (or Alt+Tab) brings it back.
pub fn minimize(view: *View) void {
    if (!view.mapped or view.minimized) return;
    view.minimized = true;
    c.wlr_scene_node_set_enabled(&view.tree.node, false);
    if (S.seat.keyboard_state.focused_surface == view.toplevel.base.*.surface) {
        _ = c.wlr_xdg_toplevel_set_activated(view.toplevel, false);
        if (topView(view)) |next| focusView(next, next.toplevel.base.*.surface) else {
            c.wlr_seat_keyboard_clear_focus(S.seat);
        }
    }
    updateChrome();
    drawDock();
}

// ------------------------------------------------------------------ outputs

const Output = struct {
    wlr: *c.struct_wlr_output,
    frame: c.struct_wl_listener = undefined,
    destroy: c.struct_wl_listener = undefined,
};

fn outputFrame(l: [*c]c.struct_wl_listener, _: ?*anyopaque) callconv(.c) void {
    const out: *Output = @fieldParentPtr("frame", @as(*c.struct_wl_listener, @ptrCast(l)));
    const so = c.wlr_scene_get_scene_output(S.scene, out.wlr) orelse return;
    _ = c.wlr_scene_output_commit(so, null);
    if (wallpaper_pb != null) freeWallpaperCopy();
    var now: c.struct_timespec = undefined;
    _ = c.clock_gettime(c.CLOCK_MONOTONIC, &now);
    c.wlr_scene_output_send_frame_done(so, &now);
}
fn outputDestroy(l: [*c]c.struct_wl_listener, _: ?*anyopaque) callconv(.c) void {
    const out: *Output = @fieldParentPtr("destroy", @as(*c.struct_wl_listener, @ptrCast(l)));
    for (&S.outputs) |*slot| if (slot.* == out.wlr) {
        slot.* = null;
    };
    c.wl_list_remove(&out.frame.link);
    c.wl_list_remove(&out.destroy.link);
    alloc.destroy(out);
}

fn newOutput(_: [*c]c.struct_wl_listener, data: ?*anyopaque) callconv(.c) void {
    const wo: *c.struct_wlr_output = @ptrCast(@alignCast(data));
    _ = c.wlr_output_init_render(wo, S.allocator, S.renderer);
    var st: c.struct_wlr_output_state = undefined;
    c.wlr_output_state_init(&st);
    c.wlr_output_state_set_enabled(&st, true);
    // The first screen may have a saved resolution (Settings > Display).
    var rb: [32]u8 = undefined;
    const want = if (S.outputs[0] == null) savedResolution(&rb) else "";
    if (findMode(wo, want)) |m| c.wlr_output_state_set_mode(&st, m) else if (c.wlr_output_preferred_mode(wo)) |m| c.wlr_output_state_set_mode(&st, m);
    if (!c.wlr_output_commit_state(wo, &st)) {
        // saved mode refused: fall back to the screen's own preferred mode
        if (c.wlr_output_preferred_mode(wo)) |m| c.wlr_output_state_set_mode(&st, m);
        _ = c.wlr_output_commit_state(wo, &st);
    }
    c.wlr_output_state_finish(&st);

    const out = alloc.create(Output) catch return;
    out.* = .{ .wlr = wo };
    for (&S.outputs) |*slot| if (slot.* == null) {
        slot.* = wo;
        break;
    };
    listen(&wo.events.frame, &out.frame, outputFrame);
    listen(&wo.events.destroy, &out.destroy, outputDestroy);

    const lo = c.wlr_output_layout_add_auto(S.layout, wo);
    const so = c.wlr_scene_output_create(S.scene, wo);
    c.wlr_scene_output_layout_add_output(S.scene_layout, lo, so);

    // The first (built-in) screen decides the desktop size.
    if (wo.width > 0 and S.outputs[0] == wo) {
        S.screen_w = wo.width;
        S.screen_h = wo.height;
        writeModes(wo);
    }
    layoutUi();
}

// ------------------------------------------------------------------ resolution (Settings > Display)

/// Safe mode (boot menu "Zig OS - safe mode"): kernel command line has ZIGOS_SAFE=1.
pub fn safeMode() bool {
    var b: [2048]u8 = undefined;
    const f = std.fs.openFileAbsolute("/proc/cmdline", .{}) catch return false;
    defer f.close();
    const n = f.read(&b) catch return false;
    return std.mem.indexOf(u8, b[0..n], "ZIGOS_SAFE=1") != null;
}

fn savedResolution(buf: []u8) []const u8 {
    // safe mode ignores a saved resolution the screen may not show
    if (safeMode()) return "";
    var pb: [256]u8 = undefined;
    const home = std.posix.getenv("HOME") orelse "/root";
    const path = std.fmt.bufPrint(&pb, "{s}/.config/zigos/desktop.conf", .{home}) catch return "";
    var tb: [4096]u8 = undefined;
    const f = std.fs.openFileAbsolute(path, .{}) catch return "";
    defer f.close();
    const n = f.readAll(&tb) catch return "";
    var it = std.mem.splitScalar(u8, tb[0..n], '\n');
    while (it.next()) |l| {
        if (std.mem.startsWith(u8, l, "resolution=")) {
            const v = std.mem.trim(u8, l[11..], " \r\t");
            const k = @min(v.len, buf.len);
            @memcpy(buf[0..k], v[0..k]);
            return buf[0..k];
        }
    }
    return "";
}

/// "1366x768" -> the matching mode with the highest refresh rate; "" or "auto" -> null.
fn findMode(wo: *c.struct_wlr_output, spec: []const u8) ?*c.struct_wlr_output_mode {
    const x = std.mem.indexOfScalar(u8, spec, 'x') orelse return null;
    const w = std.fmt.parseInt(i32, spec[0..x], 10) catch return null;
    const h = std.fmt.parseInt(i32, spec[x + 1 ..], 10) catch return null;
    var best: ?*c.struct_wlr_output_mode = null;
    var link: *c.struct_wl_list = wo.modes.next;
    while (link != &wo.modes) : (link = link.next) {
        const md: *c.struct_wlr_output_mode = @fieldParentPtr("link", link);
        if (md.width == w and md.height == h and (best == null or md.refresh > best.?.refresh)) best = md;
    }
    return best;
}

/// /run/zigos/display-modes: "current WxH", "preferred WxH", then one "WxH" per line (biggest first).
fn writeModes(wo: *c.struct_wlr_output) void {
    var out: [8192]u8 = undefined;
    var n: usize = 0;
    const pm = c.wlr_output_preferred_mode(wo);
    const head = std.fmt.bufPrint(out[n..], "current {d}x{d}\npreferred {d}x{d}\n", .{
        wo.width, wo.height, if (pm) |p| p.*.width else wo.width, if (pm) |p| p.*.height else wo.height,
    }) catch return;
    n += head.len;
    var seen: [64][2]i32 = undefined;
    var ns: usize = 0;
    var link: *c.struct_wl_list = wo.modes.next;
    while (link != &wo.modes and ns < seen.len) : (link = link.next) {
        const md: *c.struct_wlr_output_mode = @fieldParentPtr("link", link);
        var dup = false;
        for (seen[0..ns]) |sv| if (sv[0] == md.width and sv[1] == md.height) {
            dup = true;
        };
        if (dup) continue;
        seen[ns] = .{ md.width, md.height };
        ns += 1;
        const l = std.fmt.bufPrint(out[n..], "{d}x{d}\n", .{ md.width, md.height }) catch break;
        n += l.len;
    }
    std.fs.cwd().makePath("/run/zigos") catch {};
    const f = std.fs.createFileAbsolute("/run/zigos/display-modes", .{}) catch return;
    defer f.close();
    f.writeAll(out[0..n]) catch {};
}

/// Settings asked for a new resolution (saved in desktop.conf as resolution=WxH or auto).
pub fn applyResolution() void {
    const wo = S.outputs[0] orelse return;
    var rb: [32]u8 = undefined;
    const spec = savedResolution(&rb);
    const md = findMode(wo, spec) orelse c.wlr_output_preferred_mode(wo) orelse return;
    var st: c.struct_wlr_output_state = undefined;
    c.wlr_output_state_init(&st);
    c.wlr_output_state_set_mode(&st, md);
    const ok = c.wlr_output_commit_state(wo, &st);
    c.wlr_output_state_finish(&st);
    if (!ok) return;
    S.screen_w = wo.width;
    S.screen_h = wo.height;
    writeModes(wo);
    refitWindows();
    layoutUi();
}

// ------------------------------------------------------------------ input

fn kbModifiers(l: [*c]c.struct_wl_listener, _: ?*anyopaque) callconv(.c) void {
    const kb: *Keyboard = @fieldParentPtr("modifiers", @as(*c.struct_wl_listener, @ptrCast(l)));
    c.wlr_seat_set_keyboard(S.seat, kb.wlr);
    c.wlr_seat_keyboard_notify_modifiers(S.seat, &kb.wlr.modifiers);
}

fn compositorKey(sym: c.xkb_keysym_t, mods: u32) bool {
    const ctrl_alt = c.WLR_MODIFIER_CTRL | c.WLR_MODIFIER_ALT;
    if (mods & ctrl_alt == ctrl_alt and sym == c.XKB_KEY_t) {
        closePopups();
        if (!isLaunching(.terminal)) {
            markLaunching(.terminal);
            spawn("/usr/bin/zterm"); // shortcut: always a new terminal window
        }
        return true;
    }
    const ctrl_shift = c.WLR_MODIFIER_CTRL | c.WLR_MODIFIER_SHIFT;
    if (mods & ctrl_shift == ctrl_shift and sym == c.XKB_KEY_Escape and haveFile("/usr/bin/den-task-manager")) {
        closePopups();
        spawn("/usr/bin/den-task-manager"); // brings its open window forward by itself
        return true;
    }
    if (mods & ctrl_alt == ctrl_alt and sym == c.XKB_KEY_BackSpace) {
        c.wl_display_terminate(S.display);
        return true;
    }
    if (mods & c.WLR_MODIFIER_ALT != 0 and sym == c.XKB_KEY_F4) {
        if (S.seat.keyboard_state.focused_surface) |surf| {
            if (c.wlr_xdg_toplevel_try_from_wlr_surface(surf)) |t| c.wlr_xdg_toplevel_send_close(t) else _ = xwl.close(surf);
        }
        return true;
    }
    const logo = mods & c.WLR_MODIFIER_LOGO != 0;
    const alt = mods & c.WLR_MODIFIER_ALT != 0;
    switch (sym) {
        c.XKB_KEY_XF86AudioRaiseVolume => run(.vol_up),
        c.XKB_KEY_XF86AudioLowerVolume => run(.vol_down),
        c.XKB_KEY_XF86AudioMute => run(.mute),
        c.XKB_KEY_XF86AudioMicMute => showOsd(.mic, null, if (hw.toggleMicMute()) "Microphone off" else "Microphone on"),
        c.XKB_KEY_XF86MonBrightnessUp => brightnessKey(true),
        c.XKB_KEY_XF86MonBrightnessDown => brightnessKey(false),
        c.XKB_KEY_XF86RFKill, c.XKB_KEY_XF86WLAN => toggleAirplane(),
        c.XKB_KEY_Print => {
            if (mods & c.WLR_MODIFIER_SHIFT != 0) shot.start(.area, 0) else if (alt) shot.start(.window, 0) else screenshot();
        },
        else => {
            if (alt and (sym == c.XKB_KEY_Tab or sym == c.XKB_KEY_ISO_Left_Tab)) {
                switchWindows(sym == c.XKB_KEY_ISO_Left_Tab or mods & c.WLR_MODIFIER_SHIFT != 0);
                return true;
            }
            if (logo) {
                switch (sym) {
                    c.XKB_KEY_e, c.XKB_KEY_E => run(.files),
                    c.XKB_KEY_s, c.XKB_KEY_S => if (mods & c.WLR_MODIFIER_SHIFT != 0) shot.start(.area, 0) else return false,
                    c.XKB_KEY_d, c.XKB_KEY_D => showDesktop(),
                    c.XKB_KEY_Up => if (focusedView()) |v| setMaximized(v, true),
                    c.XKB_KEY_Down => if (focusedView()) |v| {
                        if (v.maximized) setMaximized(v, false) else minimize(v);
                    },
                    c.XKB_KEY_slash, c.XKB_KEY_question => {
                        closePopups();
                        showHelp();
                    },
                    else => return false,
                }
                S.super_tap = false;
                return true;
            }
            if (sym == c.XKB_KEY_Escape and popupOpen()) {
                closePopups();
                return true;
            }
            if (sym >= c.XKB_KEY_XF86Switch_VT_1 and sym <= c.XKB_KEY_XF86Switch_VT_12) {
                if (S.session) |sess| _ = c.wlr_session_change_vt(sess, sym - c.XKB_KEY_XF86Switch_VT_1 + 1);
                return true;
            }
            if (sym >= 0x1008FF00 and sym <= 0x1008FFFF) { // other special keys: log them for the report
                var nb: [64]u8 = undefined;
                const n = c.xkb_keysym_get_name(sym, &nb, nb.len);
                if (n > 0) std.debug.print("zdesk: unhandled key {s}\n", .{nb[0..@intCast(n)]});
            }
            return false;
        },
    }
    return true;
}

/// Alt+Tab: while Alt is held, each Tab moves one window further back in the
/// most-recently-used order (Shift goes the other way); letting go of Alt keeps it.
fn switchWindows(back: bool) void {
    if (!S.switching) {
        S.switch_n = 0;
        // snapshot, most recent first
        var used = [_]bool{false} ** 64;
        while (S.switch_n < 64) {
            var best: ?usize = null;
            for (S.views, 0..) |slot, i| if (slot) |v| {
                if (!v.mapped or used[i]) continue;
                if (best == null or v.z > S.views[best.?].?.z) best = i;
            };
            const b = best orelse break;
            used[b] = true;
            S.switch_list[S.switch_n] = S.views[b].?;
            S.switch_n += 1;
        }
        if (S.switch_n < 2) {
            if (S.switch_n == 1) focusView(S.switch_list[0], S.switch_list[0].toplevel.base.*.surface);
            return;
        }
        S.switching = true;
        S.switch_idx = 0;
    }
    S.switch_idx = if (back) (S.switch_idx + S.switch_n - 1) % S.switch_n else (S.switch_idx + 1) % S.switch_n;
    const v = S.switch_list[S.switch_idx];
    if (!v.mapped) return;
    focusView(v, v.toplevel.base.*.surface);
}

fn finishSwitch() void {
    if (!S.switching) return;
    S.switching = false;
    if (focusedView()) |v| {
        v.z = S.z_next;
        S.z_next += 1;
    }
}

/// Windows+D: hide every window to show the desktop; again brings them back.
fn showDesktop() void {
    closePopups();
    const on = !S.view_tree.node.enabled;
    c.wlr_scene_node_set_enabled(&S.view_tree.node, on);
    if (!on) c.wlr_seat_pointer_clear_focus(S.seat);
    updateChrome();
}

fn kbKey(l: [*c]c.struct_wl_listener, data: ?*anyopaque) callconv(.c) void {
    const kb: *Keyboard = @fieldParentPtr("key", @as(*c.struct_wl_listener, @ptrCast(l)));
    const ev: *c.struct_wlr_keyboard_key_event = @ptrCast(@alignCast(data));
    power.activity();
    var handled = false;
    if (desktop.wantsKeys()) { // rename box has the keyboard
        if (ev.state == c.WL_KEYBOARD_KEY_STATE_PRESSED) {
            const sym = c.xkb_state_key_get_one_sym(kb.wlr.xkb_state, ev.keycode + 8);
            desktop.key(kb.wlr, ev.keycode, sym);
        }
        return;
    }
    if (wifi.wantsKeys()) { // password box has the keyboard
        if (ev.state == c.WL_KEYBOARD_KEY_STATE_PRESSED) {
            const sym = c.xkb_state_key_get_one_sym(kb.wlr.xkb_state, ev.keycode + 8);
            _ = wifi.key(kb.wlr, ev.keycode, sym);
        }
        return;
    }
    const sym0 = c.xkb_state_key_get_one_sym(kb.wlr.xkb_state, ev.keycode + 8);
    if (shot.isSelecting()) {
        if (ev.state == c.WL_KEYBOARD_KEY_STATE_PRESSED and sym0 == c.XKB_KEY_Escape) shot.cancel();
        return;
    }
    const is_super = sym0 == c.XKB_KEY_Super_L or sym0 == c.XKB_KEY_Super_R;
    if (ev.state == c.WL_KEYBOARD_KEY_STATE_RELEASED) {
        if (is_super and S.super_tap) toggleAppMenu();
        if (sym0 == c.XKB_KEY_Alt_L or sym0 == c.XKB_KEY_Alt_R) finishSwitch();
        if (is_super) S.super_tap = false;
    }
    if (ev.state == c.WL_KEYBOARD_KEY_STATE_PRESSED) {
        S.super_tap = is_super;
        const mods = c.wlr_keyboard_get_modifiers(kb.wlr);
        var syms: [*c]const c.xkb_keysym_t = undefined;
        const n = c.xkb_state_key_get_syms(kb.wlr.xkb_state, ev.keycode + 8, &syms);
        var i: usize = 0;
        while (i < n) : (i += 1) {
            if (compositorKey(syms[i], mods)) handled = true;
        }
    }
    if (!handled) {
        c.wlr_seat_set_keyboard(S.seat, kb.wlr);
        c.wlr_seat_keyboard_notify_key(S.seat, ev.time_msec, ev.keycode, ev.state);
    }
}
fn kbDestroy(l: [*c]c.struct_wl_listener, _: ?*anyopaque) callconv(.c) void {
    const kb: *Keyboard = @fieldParentPtr("destroy", @as(*c.struct_wl_listener, @ptrCast(l)));
    c.wl_list_remove(&kb.modifiers.link);
    c.wl_list_remove(&kb.key.link);
    c.wl_list_remove(&kb.destroy.link);
    alloc.destroy(kb);
}

fn newInput(_: [*c]c.struct_wl_listener, data: ?*anyopaque) callconv(.c) void {
    const dev: *c.struct_wlr_input_device = @ptrCast(@alignCast(data));
    switch (dev.type) {
        c.WLR_INPUT_DEVICE_KEYBOARD => {
            const wk = c.wlr_keyboard_from_input_device(dev);
            const kb = alloc.create(Keyboard) catch return;
            kb.* = .{ .wlr = wk };
            const ctx = c.xkb_context_new(c.XKB_CONTEXT_NO_FLAGS);
            const keymap = c.xkb_keymap_new_from_names(ctx, null, c.XKB_KEYMAP_COMPILE_NO_FLAGS);
            _ = c.wlr_keyboard_set_keymap(wk, keymap);
            c.xkb_keymap_unref(keymap);
            c.xkb_context_unref(ctx);
            c.wlr_keyboard_set_repeat_info(wk, 25, 600);
            listen(&wk.*.events.modifiers, &kb.modifiers, kbModifiers);
            listen(&wk.*.events.key, &kb.key, kbKey);
            listen(&dev.events.destroy, &kb.destroy, kbDestroy);
            c.wlr_seat_set_keyboard(S.seat, wk);
            S.have_keyboard = true;
        },
        c.WLR_INPUT_DEVICE_SWITCH => {
            const sw = c.wlr_switch_from_input_device(dev);
            const lis = alloc.create(c.struct_wl_listener) catch return;
            listen(&sw.*.events.toggle, lis, switchToggle);
        },
        c.WLR_INPUT_DEVICE_POINTER => {
            setupTouchpad(dev);
            c.wlr_cursor_attach_input_device(S.cursor, dev);
        },
        else => {},
    }
    var caps: u32 = c.WL_SEAT_CAPABILITY_POINTER;
    if (S.have_keyboard) caps |= c.WL_SEAT_CAPABILITY_KEYBOARD;
    c.wlr_seat_set_capabilities(S.seat, caps);
}

fn switchToggle(_: [*c]c.struct_wl_listener, data: ?*anyopaque) callconv(.c) void {
    const ev: *c.struct_wlr_switch_toggle_event = @ptrCast(@alignCast(data));
    if (ev.switch_type == c.WLR_SWITCH_TYPE_LID) power.lid(ev.switch_state == c.WLR_SWITCH_STATE_ON);
}

/// Touchpads: tap to click (one finger = left, two = right, three = middle),
/// double tap = double click, tap and drag, two-finger scrolling, no clicks while typing.
fn setupTouchpad(dev: *c.struct_wlr_input_device) void {
    if (!c.wlr_input_device_is_libinput(dev)) return;
    const li = c.wlr_libinput_get_device_handle(dev) orelse return;
    if (c.libinput_device_config_tap_get_finger_count(li) == 0) return; // a mouse, not a touchpad
    _ = c.libinput_device_config_tap_set_enabled(li, c.LIBINPUT_CONFIG_TAP_ENABLED);
    _ = c.libinput_device_config_tap_set_button_map(li, c.LIBINPUT_CONFIG_TAP_MAP_LRM);
    _ = c.libinput_device_config_tap_set_drag_enabled(li, c.LIBINPUT_CONFIG_DRAG_ENABLED);
    _ = c.libinput_device_config_tap_set_drag_lock_enabled(li, c.LIBINPUT_CONFIG_DRAG_LOCK_DISABLED);
    if (c.libinput_device_config_scroll_get_methods(li) & c.LIBINPUT_CONFIG_SCROLL_2FG != 0)
        _ = c.libinput_device_config_scroll_set_method(li, c.LIBINPUT_CONFIG_SCROLL_2FG);
    if (c.libinput_device_config_dwt_is_available(li) != 0)
        _ = c.libinput_device_config_dwt_set_enabled(li, c.LIBINPUT_CONFIG_DWT_ENABLED);
    // buttonless pads: two-finger click = right click
    if (c.libinput_device_config_click_get_methods(li) & c.LIBINPUT_CONFIG_CLICK_METHOD_CLICKFINGER != 0 and
        c.libinput_device_config_click_get_methods(li) & c.LIBINPUT_CONFIG_CLICK_METHOD_BUTTON_AREAS == 0)
        _ = c.libinput_device_config_click_set_method(li, c.LIBINPUT_CONFIG_CLICK_METHOD_CLICKFINGER);
    std.debug.print("zdesk: touchpad {s}: tap-to-click on\n", .{std.mem.span(c.libinput_device_get_name(li))});
}

fn rowAt(w: *const Widget, y: f64, n: usize) i32 {
    const r: i32 = @intFromFloat(@floor((y - @as(f64, @floatFromInt(w.y)) - 8) / row_h));
    return if (r >= 0 and r < @as(i32, @intCast(n))) r else -1;
}

fn updateHover(x: f64, y: f64) void {
    var hd: i32 = -1;
    var hm: i32 = -1;
    var hdd: i32 = -1;
    var hs: i32 = -1;
    var ha: i32 = -1;
    if (S.apps_panel.hit(x, y)) {
        ha = appsRowAt(y);
    } else if (S.menu.hit(x, y)) {
        hm = rowAt(&S.menu, y, S.menu_items.len);
    } else if (S.dropdown.hit(x, y)) {
        hdd = rowAt(&S.dropdown, y, dropdown_items.len);
    } else if (S.dock.hit(x, y)) {
        const rel: i32 = @as(i32, @intFromFloat(x)) - S.dock.x - dock_gap / 2;
        const i = @divTrunc(rel, dock_icon + dock_gap);
        if (i >= 0 and i < dock_n) hd = i;
    } else if (S.status.hit(x, y)) {
        const lx: i32 = @as(i32, @intFromFloat(x)) - S.status.x;
        hs = if (lx >= status_w - 82 and lx < status_w - 44) 1 else if (lx >= status_w - 44) 2 else if (power.hasBattery() and lx >= status_w - 92 - bat_w and lx < status_w - 88) 3 else 0;
    }
    wifi.hover(x, y);
    bt.hover(x, y);
    drivers.hover(x, y);
    desktop.hover(x, y);
    osk.hover(x, y);
    shot.hover(x, y);
    const changed_tip = hd != S.hover_dock or hs != S.hover_status;
    if (hd != S.hover_dock) {
        S.hover_dock = hd;
        drawDock();
    }
    if (ha != S.hover_apps) {
        S.hover_apps = ha;
        if (S.apps_panel.visible()) drawAppsPanel();
    }
    if (hm != S.hover_menu) {
        S.hover_menu = hm;
        if (S.menu.visible()) drawMenu(&S.menu, S.menu_items, S.menu.x, S.menu.y);
    }
    if (hdd != S.hover_dropdown) {
        S.hover_dropdown = hdd;
        if (S.dropdown.visible()) drawMenu(&S.dropdown, dropdown_items, S.dropdown.x, S.dropdown.y);
    }
    if (hs != S.hover_status) {
        S.hover_status = hs;
        drawStatus();
    }
    if (changed_tip) {
        S.tooltip.hide();
        if (hd >= 0 or hs >= 0) {
            if (S.tip_timer == null) S.tip_timer = c.wl_event_loop_add_timer(c.wl_display_get_event_loop(S.display), onTip, null);
            _ = c.wl_event_source_timer_update(S.tip_timer, 450);
        }
    }
}

fn onTip(_: ?*anyopaque) callconv(.c) c_int {
    var buf: [128]u8 = undefined;
    var text: []const u8 = "";
    var cx: i32 = 0;
    var below = false;
    if (S.hover_dock >= 0 and !S.menu.visible()) {
        const ent = dock_ents[@intCast(S.hover_dock)];
        const a = ent.action;
        text = if (ent.xv) |xv| xwl.viewTitle(xv) else if (ent.view) |v| viewTitle(v) else switch (a) {
            .settings => "Apps",
            .terminal => "Terminal",
            .firefox => if (isLaunching(.firefox)) "Firefox is starting..." else "Firefox web browser",
            .files => "Files",
            .store => if (isLaunching(.store)) "App Store is starting..." else "App Store",
            else => "",
        };
        cx = S.dock.x + dock_gap + S.hover_dock * (dock_icon + dock_gap) + @divTrunc(dock_icon, 2);
    } else if (S.hover_status >= 0 and !S.dropdown.visible() and !wifi.visible() and !bt.visible()) {
        below = true;
        switch (S.hover_status) {
            0 => {
                var tt: c.time_t = c.time(null);
                var tmv: c.struct_tm = undefined;
                _ = c.localtime_r(&tt, &tmv);
                const n = c.strftime(&buf, buf.len, "%A, %B %-d", &tmv);
                text = buf[0..n];
                cx = S.status.x + 60;
            },
            3 => {
                text = power.batteryText(&buf);
                cx = S.status.x + status_w - 92 - @divTrunc(bat_w, 2);
            },
            1 => {
                text = if (wifiUp()) "Wi-Fi: connected. Click to change" else "Wi-Fi: not connected. Click to connect";
                cx = S.status.x + status_w - 63;
            },
            else => {
                text = if (btPresent()) "Bluetooth: click to connect a device" else "Bluetooth is off";
                cx = S.status.x + status_w - 26;
            },
        }
    }
    if (text.len == 0) return 0;
    const tw = font.small.textWidth(text) + 24;
    const th = font.small.h + 14;
    const pb = newPixBuf(tw, th) catch return 0;
    pb.canvas.roundRect(0, 0, tw, th, 10, gfx.rgba(16, 18, 24, 235));
    font.small.draw(&pb.canvas, 12, 7, text, text_col);
    const x = std.math.clamp(cx - @divTrunc(tw, 2), 4, S.screen_w - tw - 4);
    const y = if (below) S.status.y + status_h + 6 else S.dock.y - th - 8;
    S.tooltip.show(S.ui_tree, pb, x, y);
    return 0;
}

fn processMotion(time: u32) void {
    if (shot.isSelecting()) {
        shot.motion(S.cursor.x, S.cursor.y);
        return;
    }
    if (S.slider_drag != .none) {
        sliderSet(S.slider_drag, S.cursor.x);
        return;
    }
    updateHover(S.cursor.x, S.cursor.y);
    chromeMotion(S.cursor.x, S.cursor.y);
    if (xwl.grab != null) {
        xwl.moveGrab();
        return;
    }
    switch (S.grab) {
        .move => {
            const v = S.grab_view.?;
            v.x = S.grab_box[0] + @as(i32, @intFromFloat(S.cursor.x - S.grab_x));
            v.y = @max(0, S.grab_box[1] + @as(i32, @intFromFloat(S.cursor.y - S.grab_y)));
            c.wlr_scene_node_set_position(&v.tree.node, v.x, v.y);
            return;
        },
        .resize => {
            const v = S.grab_view.?;
            const dx: i32 = @intFromFloat(S.cursor.x - S.grab_x);
            const dy: i32 = @intFromFloat(S.cursor.y - S.grab_y);
            var x = S.grab_box[0];
            var y = S.grab_box[1];
            var w = S.grab_box[2];
            var h = S.grab_box[3];
            const e = S.resize_edges;
            if (e & c.WLR_EDGE_LEFT != 0) {
                x += dx;
                w -= dx;
            } else if (e & c.WLR_EDGE_RIGHT != 0) w += dx;
            if (e & c.WLR_EDGE_TOP != 0) {
                y += dy;
                h -= dy;
            } else if (e & c.WLR_EDGE_BOTTOM != 0) h += dy;
            w = @max(w, 120);
            h = @max(h, 80);
            v.x = x;
            v.y = y;
            c.wlr_scene_node_set_position(&v.tree.node, x, y);
            _ = c.wlr_xdg_toplevel_set_size(v.toplevel, w, h);
            return;
        },
        .none => {},
    }
    var surface: ?*c.struct_wlr_surface = null;
    var sx: f64 = 0;
    var sy: f64 = 0;
    _ = viewAt(S.cursor.x, S.cursor.y, &surface, &sx, &sy);
    if (surface) |surf| {
        c.wlr_seat_pointer_notify_enter(S.seat, surf, sx, sy);
        c.wlr_seat_pointer_notify_motion(S.seat, time, sx, sy);
    } else {
        c.wlr_cursor_set_xcursor(S.cursor, S.xcursor, "default");
        c.wlr_seat_pointer_clear_focus(S.seat);
    }
}

fn cursorMotion(_: [*c]c.struct_wl_listener, data: ?*anyopaque) callconv(.c) void {
    const ev: *c.struct_wlr_pointer_motion_event = @ptrCast(@alignCast(data));
    power.activity();
    c.wlr_cursor_move(S.cursor, &ev.pointer.*.base, ev.delta_x, ev.delta_y);
    processMotion(ev.time_msec);
}
fn cursorMotionAbs(_: [*c]c.struct_wl_listener, data: ?*anyopaque) callconv(.c) void {
    const ev: *c.struct_wlr_pointer_motion_absolute_event = @ptrCast(@alignCast(data));
    power.activity();
    c.wlr_cursor_warp_absolute(S.cursor, &ev.pointer.*.base, ev.x, ev.y);
    processMotion(ev.time_msec);
}
fn cursorButton(_: [*c]c.struct_wl_listener, data: ?*anyopaque) callconv(.c) void {
    const ev: *c.struct_wlr_pointer_button_event = @ptrCast(@alignCast(data));
    power.activity();
    if (shot.isSelecting()) {
        if (ev.state == c.WLR_BUTTON_PRESSED) shot.press(S.cursor.x, S.cursor.y) else shot.release(S.cursor.x, S.cursor.y);
        return;
    }
    if (ev.state == c.WLR_BUTTON_RELEASED) {
        if (S.slider_drag != .none) {
            S.slider_drag = .none;
            return;
        }
        if (S.grab != .none) {
            S.grab = .none;
            S.grab_view = null;
        }
        if (xwl.grab != null) {
            xwl.grab = null;
            return;
        }
        _ = c.wlr_seat_pointer_notify_button(S.seat, ev.time_msec, ev.button, ev.state);
        return;
    }
    S.super_tap = false;
    // title bars zdesk draws on X windows (VLC, ...)
    if (ev.button == 0x110 and xwl.barPress(S.cursor.x, S.cursor.y, ev.time_msec)) {
        updateChrome();
        return;
    }
    if (uiClick(S.cursor.x, S.cursor.y, ev.button)) {
        updateChrome();
        return;
    }
    // clicking into a full-screen/maximized app sends the dock away again
    if (S.revealed and !inChromeArea(S.cursor.x, S.cursor.y)) {
        S.revealed = false;
        updateChrome();
    }
    var surface: ?*c.struct_wlr_surface = null;
    var sx: f64 = 0;
    var sy: f64 = 0;
    if (viewAt(S.cursor.x, S.cursor.y, &surface, &sx, &sy)) |v| focusView(v, surface.?) else if (surface) |sf| {
        const root = c.wlr_surface_get_root_surface(sf);
        if (xwl.focusSurface(root)) {
            // Alt+drag moves X windows, which have no title bar here
            const kb = c.wlr_seat_get_keyboard(S.seat);
            if (kb != null and c.wlr_keyboard_get_modifiers(kb) & c.WLR_MODIFIER_ALT != 0 and xwl.beginMove(root)) return;
        }
    }
    _ = c.wlr_seat_pointer_notify_button(S.seat, ev.time_msec, ev.button, ev.state);
}
fn cursorAxis(_: [*c]c.struct_wl_listener, data: ?*anyopaque) callconv(.c) void {
    const ev: *c.struct_wlr_pointer_axis_event = @ptrCast(@alignCast(data));
    power.activity();
    c.wlr_seat_pointer_notify_axis(S.seat, ev.time_msec, ev.orientation, ev.delta, ev.delta_discrete, ev.source);
}
fn cursorFrame(_: [*c]c.struct_wl_listener, _: ?*anyopaque) callconv(.c) void {
    c.wlr_seat_pointer_notify_frame(S.seat);
}

fn requestCursor(_: [*c]c.struct_wl_listener, data: ?*anyopaque) callconv(.c) void {
    const ev: *c.struct_wlr_seat_pointer_request_set_cursor_event = @ptrCast(@alignCast(data));
    if (S.seat.pointer_state.focused_client == ev.seat_client)
        c.wlr_cursor_set_surface(S.cursor, ev.surface, ev.hotspot_x, ev.hotspot_y);
}

// Ask apps to draw their own title bars (GTK, Firefox and foot all do).
fn newDecoration(_: [*c]c.struct_wl_listener, data: ?*anyopaque) callconv(.c) void {
    const deco: *c.struct_wlr_xdg_toplevel_decoration_v1 = @ptrCast(@alignCast(data));
    _ = c.wlr_xdg_toplevel_decoration_v1_set_mode(deco, c.WLR_XDG_TOPLEVEL_DECORATION_V1_MODE_CLIENT_SIDE);
}

// ------------------------------------------------------------------ store apps ("Your apps" panel)

/// A square BGRA icon file of any size from /usr/share/zigos/icons.
fn blitIconSized(cv: *gfx.Canvas, name: []const u8, x: i32, y: i32, size: i32) bool {
    var pb: [128]u8 = undefined;
    const path = std.fmt.bufPrint(&pb, "/usr/share/zigos/icons/{s}.bgra", .{name}) catch return false;
    const f = std.fs.openFileAbsolute(path, .{}) catch return false;
    defer f.close();
    var px: [64 * 64 * 4]u8 = undefined;
    const want: usize = @intCast(size * size * 4);
    if (want > px.len) return false;
    const n = f.readAll(px[0..want]) catch return false;
    if (n != want) return false;
    var yy: i32 = 0;
    while (yy < size) : (yy += 1) {
        var xx: i32 = 0;
        while (xx < size) : (xx += 1) {
            const o: usize = @intCast((yy * size + xx) * 4);
            const a = px[o + 3];
            if (a == 0) continue;
            cv.blend(x + xx, y + yy, gfx.rgba(px[o + 2], px[o + 1], px[o], 255), a);
        }
    }
    return true;
}

const apps_w = 300;
const apps_head = 44;

fn appsRows() usize {
    if (apps.count == 0) return 1; // "Get apps from the App Store"
    return if (apps.count > apps.max) apps.max + 1 else apps.count;
}

fn appsRowAt(y: f64) i32 {
    const r: i32 = @intFromFloat(@floor((y - @as(f64, @floatFromInt(S.apps_panel.y)) - 8 - apps_head) / row_h));
    return if (r >= 0 and r < @as(i32, @intCast(appsRows()))) r else -1;
}

fn drawAppsPanel() void {
    if (!S.menu.visible()) return;
    const rows: i32 = @intCast(appsRows());
    const h: i32 = apps_head + rows * row_h + 16;
    const pb = newPixBuf(apps_w, h) catch return;
    pb.canvas.roundRect(0, 0, apps_w, h, 16, glass);
    // a thin band of the store's colours over the title
    const band = [_]u32{ gfx.rgba(224, 51, 111, 255), gfx.rgba(242, 164, 60, 255), gfx.rgba(70, 192, 138, 255), gfx.rgba(47, 168, 224, 255), gfx.rgba(106, 79, 214, 255) };
    const seg: i32 = @divTrunc(apps_w - 40, band.len);
    for (band, 0..) |col, i| pb.canvas.rect(20 + @as(i32, @intCast(i)) * seg, apps_head - 4, seg, 2, col);
    font.small.draw(&pb.canvas, 20, 12, "Your apps", text_col);
    var i: i32 = 0;
    while (i < rows) : (i += 1) {
        const ry: i32 = 8 + apps_head + i * row_h;
        if (S.hover_apps == i) pb.canvas.roundRect(8, ry + 2, apps_w - 16, row_h - 4, 10, gfx.rgba(255, 255, 255, 45));
        const idx: usize = @intCast(i);
        var label: []const u8 = undefined;
        var col = text_col;
        if (apps.count == 0) {
            label = "Get apps from the App Store";
            col = accent;
        } else if (idx >= apps.max) {
            label = "More in the App Store...";
            col = accent;
        } else label = apps.name(&apps.list[idx]);
        // keep long names inside the panel
        var lb: [64]u8 = undefined;
        if (font.small.textWidth(label) > apps_w - 44) {
            var cut = label.len;
            while (cut > 0 and font.small.textWidth(label[0..cut]) > apps_w - 70) cut -= 1;
            label = std.fmt.bufPrint(&lb, "{s}...", .{label[0..cut]}) catch label;
        }
        font.small.draw(&pb.canvas, 20, ry + @divTrunc(row_h - font.small.h, 2), label, col);
    }
    const mh: i32 = @as(i32, @intCast(app_menu_len)) * row_h + 16;
    var x = S.menu.x + menu_w + 8;
    if (x + apps_w > S.screen_w) x = S.menu.x - apps_w - 8;
    const y = @max(8, S.menu.y + mh - h);
    S.apps_panel.show(S.ui_tree, pb, x, y);
}

fn launchStoreApp(row: usize) void {
    if (apps.count == 0 or row >= apps.max) {
        closePopups();
        run(.store);
        return;
    }
    var pbuf: [256]u8 = undefined;
    const fid = apps.flatpakId(&apps.list[row], &pbuf);
    var cb: [300:0]u8 = undefined;
    var rb: [300]u8 = undefined;
    const local = apps.localPath(&apps.list[row]);
    const cmd = if (local.len > 0)
        std.fmt.bufPrintZ(&cb, "/usr/bin/zdesk --open-app '{s}'", .{local}) catch return
    else if (addons.runnerFor(fid, &rb)) |r|
        std.fmt.bufPrintZ(&cb, "{s}", .{r}) catch return
    else
        std.fmt.bufPrintZ(&cb, "/usr/bin/zstore --run '{s}'", .{fid}) catch return;
    closePopups();
    spawn(cmd);
}

// ------------------------------------------------------------------ hooks used by xwl.zig

pub fn dockSpace() i32 {
    return dock_h + 20;
}
pub fn xwlChanged() void {
    drawDock();
    updateChrome();
}
pub fn focusTopView() void {
    if (topView(null)) |v| focusView(v, v.toplevel.base.*.surface) else {
        c.wlr_seat_keyboard_clear_focus(S.seat);
        updateChrome();
    }
}
pub fn deactivateSurface(p: ?*c.struct_wlr_surface) void {
    const surf = p orelse return;
    if (c.wlr_xdg_toplevel_try_from_wlr_surface(surf)) |pt| _ = c.wlr_xdg_toplevel_set_activated(pt, false);
}

// ------------------------------------------------------------------ main

pub fn main() !void {
    // session.sh: run the add-ons' start-up steps, then exit
    var args = std.process.args();
    _ = args.next();
    if (args.next()) |a1| if (std.mem.eql(u8, a1, "--addons-boot")) {
        addons.bootAll();
        return;
    } else if (std.mem.eql(u8, a1, "--open-app")) {
        // menu entries and shortcuts of apps that came with their own installer
        if (args.next()) |p| apps.openDesktopFile(p);
        std.process.exit(1);
    };
    c.wlr_log_init(c.WLR_ERROR, null);
    font.small = gfx.Font.load(@embedFile("font20.psf"));
    font.big = gfx.Font.load(@embedFile("font28.psf"));
    font.tiny = gfx.Font.load(@embedFile("font16.psf"));

    S.display = c.wl_display_create() orelse return error.NoDisplay;
    desktop.init();
    S.backend = c.wlr_backend_autocreate(S.display, &S.session) orelse return error.NoBackend;
    // Old or unsupported GPUs (no working OpenGL ES / EGL): fall back to software drawing.
    S.renderer = c.wlr_renderer_autocreate(S.backend) orelse blk: {
        _ = c.setenv("WLR_RENDERER", "pixman", 1);
        break :blk c.wlr_renderer_autocreate(S.backend) orelse return error.NoRenderer;
    };
    _ = c.wlr_renderer_init_wl_display(S.renderer, S.display);
    S.allocator = c.wlr_allocator_autocreate(S.backend, S.renderer) orelse return error.NoAllocator;

    S.layout = c.wlr_output_layout_create() orelse return error.NoLayout;
    const compositor = c.wlr_compositor_create(S.display, 5, S.renderer) orelse return error.NoCompositor;
    _ = c.wlr_subcompositor_create(S.display);
    _ = c.wlr_data_device_manager_create(S.display);
    _ = c.wlr_primary_selection_v1_device_manager_create(S.display);
    _ = c.wlr_viewporter_create(S.display);
    _ = c.wlr_screencopy_manager_v1_create(S.display);
    _ = c.wlr_xdg_output_manager_v1_create(S.display, S.layout);
    _ = c.wlr_fractional_scale_manager_v1_create(S.display, 1);

    listen(&S.backend.events.new_output, &S.new_output, newOutput);

    S.scene = c.wlr_scene_create() orelse return error.NoScene;
    S.scene_layout = c.wlr_scene_attach_output_layout(S.scene, S.layout) orelse return error.NoScene;
    S.bg_tree = c.wlr_scene_tree_create(&S.scene.tree) orelse return error.NoScene;
    S.view_tree = c.wlr_scene_tree_create(&S.scene.tree) orelse return error.NoScene;
    S.ui_tree = c.wlr_scene_tree_create(&S.scene.tree) orelse return error.NoScene;

    S.xdg_shell = c.wlr_xdg_shell_create(S.display, 3) orelse return error.NoShell;
    listen(&S.xdg_shell.events.new_surface, &S.new_xdg_surface, newXdgSurface);
    const deco_mgr = c.wlr_xdg_decoration_manager_v1_create(S.display);
    listen(&deco_mgr.*.events.new_toplevel_decoration, &S.new_decoration, newDecoration);

    S.cursor = c.wlr_cursor_create() orelse return error.NoCursor;
    c.wlr_cursor_attach_output_layout(S.cursor, S.layout);
    S.xcursor = c.wlr_xcursor_manager_create(null, 24) orelse return error.NoCursor;
    listen(&S.cursor.events.motion, &S.cursor_motion, cursorMotion);
    listen(&S.cursor.events.motion_absolute, &S.cursor_motion_abs, cursorMotionAbs);
    listen(&S.cursor.events.button, &S.cursor_button, cursorButton);
    listen(&S.cursor.events.axis, &S.cursor_axis, cursorAxis);
    listen(&S.cursor.events.frame, &S.cursor_frame, cursorFrame);

    listen(&S.backend.events.new_input, &S.new_input, newInput);
    S.seat = c.wlr_seat_create(S.display, "seat0") orelse return error.NoSeat;
    listen(&S.seat.events.request_set_cursor, &S.request_cursor, requestCursor);
    clipboard.init();
    xwl.init(S.display, compositor);

    const sock = c.wl_display_add_socket_auto(S.display) orelse return error.NoSocket;
    if (!c.wlr_backend_start(S.backend)) return error.BackendStart;
    _ = c.setenv("WAYLAND_DISPLAY", sock, 1);
    // Services started by D-Bus (desktop portal, which opens links from store apps) need to know our display.
    if (haveFile("/usr/bin/dbus-update-activation-environment") and std.posix.getenv("DBUS_SESSION_BUS_ADDRESS") != null)
        spawn("/usr/bin/dbus-update-activation-environment WAYLAND_DISPLAY DISPLAY XDG_CURRENT_DESKTOP XDG_SESSION_TYPE");
    c.wlr_cursor_set_xcursor(S.cursor, S.xcursor, "default");

    power.init();
    initDropdown();
    drawStatus();
    S.clock_timer = c.wl_event_loop_add_timer(c.wl_display_get_event_loop(S.display), onClock, null);
    _ = c.wl_event_source_timer_update(S.clock_timer, 15000);

    if (std.posix.getenv("ZDESK_AUTOSTART")) |cmd| spawn(std.mem.span(@as([*:0]const u8, @ptrCast(cmd.ptr))));

    c.wl_display_run(S.display);
    c.wl_display_destroy_clients(S.display);
    c.wl_display_destroy(S.display);
}

// ------------------------------------------------------------------ helpers for desktop.zig
pub fn viewAtPublic(x: f64, y: f64) bool {
    return viewAt(x, y, null, null, null) != null;
}
pub fn closePopupsPublic() void {
    closePopups();
}
pub fn runPublic(a: Action) void {
    run(a);
}
pub fn spawnPublic(cmd: [:0]const u8) void {
    spawn(cmd);
}
pub fn trashPathPublic(buf: []u8) []const u8 {
    return trashPath(buf);
}
pub fn drawWallpaperPublic() void {
    drawWallpaper();
}
pub fn addKeyboard(dev: *c.struct_wlr_input_device) void {
    newInput(null, dev);
}
pub fn showOsdText(text: []const u8) void {
    showOsd(.battery, null, text);
}
pub fn anyFullscreen() bool {
    for (S.views) |slot| if (slot) |v| {
        if (v.mapped and v.fullscreen and !v.minimized) return true;
    };
    return false;
}

/// After a resolution change: maximized/fullscreen windows take the new size, others stay on screen.
fn refitWindows() void {
    for (S.views) |slot| if (slot) |v| {
        if (!v.toplevel.base.*.initialized) continue;
        if (v.maximized or v.fullscreen) {
            _ = c.wlr_xdg_toplevel_set_size(v.toplevel, S.screen_w, S.screen_h);
            continue;
        }
        var geo: c.struct_wlr_box = undefined;
        c.wlr_xdg_surface_get_geometry(v.toplevel.base, &geo);
        if (geo.width > S.screen_w - 20 or geo.height > S.screen_h - 40)
            _ = c.wlr_xdg_toplevel_set_size(v.toplevel, @min(geo.width, S.screen_w - 20), @min(geo.height, S.screen_h - 40));
        v.x = std.math.clamp(v.x, 0, @max(0, S.screen_w - @min(geo.width, S.screen_w)));
        v.y = std.math.clamp(v.y, 0, @max(0, S.screen_h - @min(geo.height, S.screen_h)));
        c.wlr_scene_node_set_position(&v.tree.node, v.x, v.y);
    };
}
