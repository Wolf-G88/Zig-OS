//! Screenshots: a small toolbar (Full screen / Window / Area / Delay), area selection by
//! dragging, and the keys Print (full screen), Alt+Print (window), Shift+Print or
//! Windows+Shift+S (area). Pictures go to ~/Pictures as "Screenshot DATE TIME.png" via grim.
const std = @import("std");
const m = @import("main.zig");
const c = m.c;
const gfx = m.gfx;

pub const Kind = enum { full, window, area };

var bar: m.Widget = .{};
var hover_i: i32 = -1;
var delay_s: u32 = 0; // 0, 3, 5, 10

const btn_w = 128;
const bar_h = 52;
const labels = [_][]const u8{ "Full screen", "Window", "Area", "", "Close" };

fn delayLabel() []const u8 {
    return switch (delay_s) {
        3 => "Delay: 3 s",
        5 => "Delay: 5 s",
        10 => "Delay: 10 s",
        else => "Delay: off",
    };
}

fn barW() i32 {
    return 8 + @as(i32, labels.len) * (btn_w + 6) + 2;
}

fn drawBar() void {
    const w = barW();
    const pb = m.newPixBuf(w, bar_h) catch return;
    pb.canvas.roundRect(0, 0, w, bar_h, 18, m.glass);
    for (labels, 0..) |l0, i| {
        const x: i32 = 8 + @as(i32, @intCast(i)) * (btn_w + 6);
        const l = if (i == 3) delayLabel() else l0;
        const hl = hover_i == @as(i32, @intCast(i));
        pb.canvas.roundRect(x, 8, btn_w, bar_h - 16, 10, if (hl) gfx.rgba(255, 255, 255, 50) else gfx.rgba(255, 255, 255, 18));
        const tw = m.font.small.textWidth(l);
        m.font.small.draw(&pb.canvas, x + @divTrunc(btn_w - tw, 2), @divTrunc(bar_h - m.font.small.h, 2), l, if (i == 4) gfx.rgba(255, 170, 160, 255) else m.text_col);
    }
    bar.show(m.S.ui_tree, pb, @divTrunc(m.S.screen_w - w, 2), 12);
}

/// App menu: show the toolbar.
pub fn open() void {
    hover_i = -1;
    drawBar();
}
pub fn close() void {
    bar.hide();
}
pub fn barVisible() bool {
    return bar.visible();
}

fn btnAt(x: f64, y: f64) i32 {
    if (!bar.hit(x, y)) return -1;
    const lx = @as(i32, @intFromFloat(x)) - bar.x - 8;
    if (lx < 0) return -1;
    const i = @divTrunc(lx, btn_w + 6);
    if (i >= labels.len or @mod(lx, btn_w + 6) >= btn_w) return -1;
    return i;
}

pub fn hover(x: f64, y: f64) void {
    if (!bar.visible()) return;
    const i = btnAt(x, y);
    if (i != hover_i) {
        hover_i = i;
        drawBar();
    }
}

pub fn click(x: f64, y: f64) bool {
    if (selecting) return true;
    if (!bar.hit(x, y)) return false;
    switch (btnAt(x, y)) {
        0 => start(.full, delay_s),
        1 => start(.window, delay_s),
        2 => start(.area, 0),
        3 => {
            delay_s = switch (delay_s) {
                0 => 3,
                3 => 5,
                5 => 10,
                else => 0,
            };
            drawBar();
        },
        4 => close(),
        else => {},
    }
    return true;
}

// ------------------------------------------------------------------ capture

var pending: Kind = .full;
var geom: [4]i32 = .{ 0, 0, 0, 0 };
var timer: ?*c.struct_wl_event_source = null;
var osd_timer: ?*c.struct_wl_event_source = null;
var stage: enum { idle, capture, osd } = .idle;

fn later(ms: c_int) void {
    if (timer == null) timer = c.wl_event_loop_add_timer(c.wl_display_get_event_loop(m.S.display), onTimer, null);
    _ = c.wl_event_source_timer_update(timer, ms);
}

/// Take a screenshot now (or after `delay` seconds). Area starts the drag-to-select overlay.
pub fn start(kind: Kind, delay: u32) void {
    close();
    m.closePopupsPublic();
    if (kind == .area) {
        beginSelect();
        return;
    }
    pending = kind;
    stage = .capture;
    // a short pause lets the toolbar and menus leave the picture
    later(@intCast(if (delay > 0) delay * 1000 else 180));
}

fn onTimer(_: ?*anyopaque) callconv(.c) c_int {
    switch (stage) {
        .capture => capture(),
        .osd => {
            stage = .idle;
            m.showOsdShot();
        },
        .idle => {},
    }
    return 0;
}

fn capture() void {
    var tt: c.time_t = c.time(null);
    var tmv: c.struct_tm = undefined;
    _ = c.localtime_r(&tt, &tmv);
    var nb: [64]u8 = undefined;
    const n = c.strftime(&nb, nb.len, "Screenshot %Y-%m-%d %H-%M-%S.png", &tmv);
    var gb: [64]u8 = undefined;
    var g: []const u8 = "";
    switch (pending) {
        .window => if (m.focusedWindowBox()) |b| {
            g = std.fmt.bufPrint(&gb, "-g '{d},{d} {d}x{d}' ", .{ b[0], b[1], b[2], b[3] }) catch "";
        },
        .area => g = std.fmt.bufPrint(&gb, "-g '{d},{d} {d}x{d}' ", .{ geom[0], geom[1], geom[2], geom[3] }) catch "",
        .full => {},
    }
    var cb: [256:0]u8 = undefined;
    const cmd = std.fmt.bufPrintZ(&cb, "mkdir -p \"$HOME/Pictures\" && grim {s}\"$HOME/Pictures/{s}\"", .{ g, nb[0..n] }) catch return;
    m.spawnPublic(cmd);
    // the "Saved" note comes after grim has its picture, so it isn't in it
    stage = .osd;
    later(700);
}

// ------------------------------------------------------------------ area selection

var selecting = false;
var dragging = false;
var sx: f64 = 0;
var sy: f64 = 0;
var tree: ?*c.struct_wlr_scene_tree = null;
var dims: [4]?*c.struct_wlr_scene_rect = .{ null, null, null, null };
var edges: [4]?*c.struct_wlr_scene_rect = .{ null, null, null, null };
var hint: m.Widget = .{};

pub fn isSelecting() bool {
    return selecting;
}

fn beginSelect() void {
    if (tree == null) {
        tree = c.wlr_scene_tree_create(m.S.ui_tree) orelse return;
        const dim = [4]f32{ 0, 0, 0, 0.38 };
        const edge = [4]f32{ 0.47, 0.75, 1.0, 1.0 };
        for (&dims) |*d| d.* = c.wlr_scene_rect_create(tree.?, 1, 1, &dim);
        for (&edges) |*e| e.* = c.wlr_scene_rect_create(tree.?, 1, 1, &edge);
    }
    c.wlr_scene_node_raise_to_top(&tree.?.node);
    c.wlr_scene_node_set_enabled(&tree.?.node, true);
    selecting = true;
    dragging = false;
    layout(0, 0, 0, 0);
    const t = "Drag over the part of the screen to capture.  Esc cancels.";
    const w = m.font.small.textWidth(t) + 40;
    const pb = m.newPixBuf(w, 44) catch return;
    pb.canvas.roundRect(0, 0, w, 44, 14, m.glass);
    m.font.small.draw(&pb.canvas, 20, @divTrunc(44 - m.font.small.h, 2), t, m.text_col);
    hint.show(m.S.ui_tree, pb, @divTrunc(m.S.screen_w - w, 2), 16);
    c.wlr_cursor_set_xcursor(m.S.cursor, m.S.xcursor, "crosshair");
}

fn setRect(r: ?*c.struct_wlr_scene_rect, x: i32, y: i32, w: i32, h: i32) void {
    const rr = r orelse return;
    if (w <= 0 or h <= 0) {
        c.wlr_scene_node_set_enabled(&rr.node, false);
        return;
    }
    c.wlr_scene_node_set_enabled(&rr.node, true);
    c.wlr_scene_rect_set_size(rr, w, h);
    c.wlr_scene_node_set_position(&rr.node, x, y);
}

/// Dim everything except the box (x, y, w, h), and outline the box.
fn layout(x: i32, y: i32, w: i32, h: i32) void {
    const W = m.S.screen_w;
    const H = m.S.screen_h;
    setRect(dims[0], 0, 0, W, y); // above
    setRect(dims[1], 0, y + h, W, H - y - h); // below
    setRect(dims[2], 0, y, x, h); // left
    setRect(dims[3], x + w, y, W - x - w, h); // right
    const show = w > 0 and h > 0;
    setRect(edges[0], x - 2, y - 2, if (show) w + 4 else 0, 2);
    setRect(edges[1], x - 2, y + h, if (show) w + 4 else 0, 2);
    setRect(edges[2], x - 2, y, if (show) 2 else 0, h);
    setRect(edges[3], x + w, y, if (show) 2 else 0, h);
}

fn box(x: f64, y: f64) [4]i32 {
    const x0: i32 = @intFromFloat(@min(sx, x));
    const y0: i32 = @intFromFloat(@min(sy, y));
    const x1: i32 = @intFromFloat(@max(sx, x));
    const y1: i32 = @intFromFloat(@max(sy, y));
    return .{ x0, y0, x1 - x0, y1 - y0 };
}

pub fn press(x: f64, y: f64) void {
    dragging = true;
    sx = x;
    sy = y;
    hint.hide();
}
pub fn motion(x: f64, y: f64) void {
    if (!dragging) return;
    const b = box(x, y);
    layout(b[0], b[1], b[2], b[3]);
}
pub fn release(x: f64, y: f64) void {
    if (!dragging) return;
    const b = box(x, y);
    endSelect();
    if (b[2] < 4 or b[3] < 4) return; // a click, not a drag
    geom = b;
    pending = .area;
    stage = .capture;
    later(120);
}
pub fn cancel() void {
    endSelect();
}
fn endSelect() void {
    selecting = false;
    dragging = false;
    hint.hide();
    if (tree) |t| c.wlr_scene_node_set_enabled(&t.node, false);
    c.wlr_cursor_set_xcursor(m.S.cursor, m.S.xcursor, "default");
}
