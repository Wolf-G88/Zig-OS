//! On-screen keyboard: a click-to-type keyboard drawn by the desktop. Keys go through a
//! virtual wlroots keyboard, so apps (and the desktop's own text boxes) see normal key
//! presses. Shift, Ctrl and Alt are one-shot (tap Shift, then a letter); Caps toggles.
const std = @import("std");
const m = @import("main.zig");
const c = m.c;
const gfx = m.gfx;

const K = struct { l: []const u8, s: []const u8 = "", code: u32, w: f32 = 1 };

const row0 = [_]K{
    .{ .l = "`", .s = "~", .code = 41 }, .{ .l = "1", .s = "!", .code = 2 },  .{ .l = "2", .s = "@", .code = 3 },
    .{ .l = "3", .s = "#", .code = 4 },  .{ .l = "4", .s = "$", .code = 5 },  .{ .l = "5", .s = "%", .code = 6 },
    .{ .l = "6", .s = "^", .code = 7 },  .{ .l = "7", .s = "&", .code = 8 },  .{ .l = "8", .s = "*", .code = 9 },
    .{ .l = "9", .s = "(", .code = 10 }, .{ .l = "0", .s = ")", .code = 11 }, .{ .l = "-", .s = "_", .code = 12 },
    .{ .l = "=", .s = "+", .code = 13 }, .{ .l = "Bksp", .code = 14, .w = 2 },
};
const row1 = [_]K{
    .{ .l = "Tab", .code = 15, .w = 1.5 }, .{ .l = "q", .code = 16 }, .{ .l = "w", .code = 17 }, .{ .l = "e", .code = 18 },
    .{ .l = "r", .code = 19 },             .{ .l = "t", .code = 20 }, .{ .l = "y", .code = 21 }, .{ .l = "u", .code = 22 },
    .{ .l = "i", .code = 23 },             .{ .l = "o", .code = 24 }, .{ .l = "p", .code = 25 }, .{ .l = "[", .s = "{", .code = 26 },
    .{ .l = "]", .s = "}", .code = 27 },   .{ .l = "\\", .s = "|", .code = 43, .w = 1.5 },
};
const row2 = [_]K{
    .{ .l = "Caps", .code = 58, .w = 1.75 }, .{ .l = "a", .code = 30 }, .{ .l = "s", .code = 31 },               .{ .l = "d", .code = 32 },
    .{ .l = "f", .code = 33 },               .{ .l = "g", .code = 34 }, .{ .l = "h", .code = 35 },               .{ .l = "j", .code = 36 },
    .{ .l = "k", .code = 37 },               .{ .l = "l", .code = 38 }, .{ .l = ";", .s = ":", .code = 39 },     .{ .l = "'", .s = "\"", .code = 40 },
    .{ .l = "Enter", .code = 28, .w = 2.25 },
};
const row3 = [_]K{
    .{ .l = "Shift", .code = 42, .w = 2.25 }, .{ .l = "z", .code = 44 },             .{ .l = "x", .code = 45 },             .{ .l = "c", .code = 46 },
    .{ .l = "v", .code = 47 },                .{ .l = "b", .code = 48 },             .{ .l = "n", .code = 49 },             .{ .l = "m", .code = 50 },
    .{ .l = ",", .s = "<", .code = 51 },      .{ .l = ".", .s = ">", .code = 52 },   .{ .l = "/", .s = "?", .code = 53 },   .{ .l = "Shift", .code = 54, .w = 2.75 },
};
const row4 = [_]K{
    .{ .l = "Ctrl", .code = 29, .w = 1.5 }, .{ .l = "Alt", .code = 56, .w = 1.5 }, .{ .l = "Esc", .code = 1, .w = 1.5 },
    .{ .l = "", .code = 57, .w = 5 },       .{ .l = "<", .code = 105 },           .{ .l = "^", .code = 103 },
    .{ .l = "v", .code = 108 },             .{ .l = ">", .code = 106 },           .{ .l = "Hide", .code = 0, .w = 1.5 },
};
const rows = [_][]const K{ &row0, &row1, &row2, &row3, &row4 };

var widget: m.Widget = .{};
var vkb: c.struct_wlr_keyboard = undefined;
var vkb_ready = false;
const impl = c.struct_wlr_keyboard_impl{ .name = "zigos-osk", .led_update = null };

var shift = false;
var ctrl = false;
var alt = false;
var hover_r: i32 = -1;
var hover_k: i32 = -1;

const pad = 10;
const gap = 6;

fn panelW() i32 {
    return @min(m.S.screen_w - 40, 1040);
}
fn unit() f32 {
    return @as(f32, @floatFromInt(panelW() - 2 * pad)) / 15.0;
}
fn keyH() i32 {
    return @intFromFloat(@min(56, unit() * 0.85));
}
fn panelH() i32 {
    return 5 * keyH() + 4 * gap + 2 * pad;
}

pub fn visible() bool {
    return widget.visible();
}

fn ensureKeyboard() void {
    if (vkb_ready) return;
    c.wlr_keyboard_init(&vkb, &impl, "zigos-osk");
    vkb_ready = true;
    m.addKeyboard(&vkb.base);
}

pub fn toggle() void {
    if (widget.visible()) {
        widget.hide();
        return;
    }
    ensureKeyboard();
    draw();
}

fn capsOn() bool {
    if (!vkb_ready or vkb.xkb_state == null) return false;
    return c.xkb_state_mod_name_is_active(vkb.xkb_state, c.XKB_MOD_NAME_CAPS, c.XKB_STATE_MODS_LOCKED) > 0;
}

fn isMod(code: u32) bool {
    return code == 42 or code == 54 or code == 29 or code == 56;
}
fn modOn(code: u32) bool {
    return switch (code) {
        42, 54 => shift,
        29 => ctrl,
        56 => alt,
        58 => capsOn(),
        else => false,
    };
}

fn draw() void {
    const w = panelW();
    const h = panelH();
    const pb = m.newPixBuf(w, h) catch return;
    const cv = &pb.canvas;
    cv.roundRect(0, 0, w, h, 14, gfx.rgba(20, 22, 30, 232));
    const u = unit();
    const kh = keyH();
    const upper = shift != capsOn();
    for (rows, 0..) |r, ri| {
        var x: f32 = pad;
        const y: i32 = pad + @as(i32, @intCast(ri)) * (kh + gap);
        for (r, 0..) |k, ki| {
            const kw: i32 = @as(i32, @intFromFloat(k.w * u)) - gap;
            const kx: i32 = @intFromFloat(x);
            const hot = hover_r == @as(i32, @intCast(ri)) and hover_k == @as(i32, @intCast(ki));
            var col = gfx.rgba(255, 255, 255, if (hot) 70 else 30);
            if (modOn(k.code)) col = m.accent;
            if (k.code == 0) col = gfx.rgba(255, 255, 255, if (hot) 50 else 18);
            cv.roundRect(kx, y, kw, kh, 8, col);
            var lb: [8]u8 = undefined;
            var text: []const u8 = k.l;
            if (shift and k.s.len > 0) {
                text = k.s;
            } else if (k.l.len == 1 and std.ascii.isAlphabetic(k.l[0]) and upper) {
                lb[0] = std.ascii.toUpper(k.l[0]);
                text = lb[0..1];
            }
            const fnt = if (text.len == 1) &m.font.big else &m.font.small;
            const tw = fnt.textWidth(text);
            fnt.draw(cv, kx + @divTrunc(kw - tw, 2), y + @divTrunc(kh - fnt.h, 2), text, if (modOn(k.code)) gfx.rgba(10, 20, 40, 255) else m.text_col);
            x += k.w * u;
        }
    }
    widget.show(m.S.ui_tree, pb, @divTrunc(m.S.screen_w - w, 2), m.S.screen_h - h - 60 - 20);
}

fn keyAt(x: f64, y: f64, out_r: *i32, out_k: *i32) bool {
    out_r.* = -1;
    out_k.* = -1;
    if (!widget.hit(x, y)) return false;
    const lx: f32 = @floatCast(x - @as(f64, @floatFromInt(widget.x)));
    const ly: i32 = @as(i32, @intFromFloat(y)) - widget.y - pad;
    const kh = keyH();
    const ri = @divTrunc(ly, kh + gap);
    if (ri < 0 or ri >= rows.len) return true;
    var kx: f32 = pad;
    for (rows[@intCast(ri)], 0..) |k, ki| {
        if (lx >= kx and lx < kx + k.w * unit()) {
            out_r.* = ri;
            out_k.* = @intCast(ki);
            return true;
        }
        kx += k.w * unit();
    }
    return true;
}

fn send(code: u32, pressed: bool) void {
    var ev = c.struct_wlr_keyboard_key_event{
        .time_msec = @intCast(@as(u64, @intCast(std.time.milliTimestamp())) & 0xffffffff),
        .keycode = code,
        .update_state = true,
        .state = if (pressed) c.WL_KEYBOARD_KEY_STATE_PRESSED else c.WL_KEYBOARD_KEY_STATE_RELEASED,
    };
    c.wlr_keyboard_notify_key(&vkb, &ev);
}

fn tap(code: u32) void {
    if (shift) send(42, true);
    if (ctrl) send(29, true);
    if (alt) send(56, true);
    send(code, true);
    send(code, false);
    if (alt) send(56, false);
    if (ctrl) send(29, false);
    if (shift) send(42, false);
    shift = false;
    ctrl = false;
    alt = false;
}

/// Returns true if the click was on the keyboard.
pub fn click(x: f64, y: f64) bool {
    if (!widget.visible()) return false;
    var r: i32 = -1;
    var k: i32 = -1;
    if (!keyAt(x, y, &r, &k)) return false;
    if (r < 0 or k < 0) return true;
    const key = rows[@intCast(r)][@intCast(k)];
    switch (key.code) {
        0 => {
            widget.hide();
            return true;
        },
        42, 54 => shift = !shift,
        29 => ctrl = !ctrl,
        56 => alt = !alt,
        else => tap(key.code),
    }
    if (!isMod(key.code) or true) draw();
    return true;
}

pub fn hover(x: f64, y: f64) void {
    if (!widget.visible()) return;
    var r: i32 = -1;
    var k: i32 = -1;
    _ = keyAt(x, y, &r, &k);
    if (r != hover_r or k != hover_k) {
        hover_r = r;
        hover_k = k;
        draw();
    }
}

pub fn relayout() void {
    if (widget.visible()) draw();
}
