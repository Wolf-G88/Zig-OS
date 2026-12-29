//! Desktop icons and the desktop's right-click menus (Windows 10 feature set, kept plain):
//!
//!   desktop:  View > Large / Medium / Small icons, Sort by > Name / Type / Date modified,
//!             Refresh, New > Folder / Text document / Shortcut..., Display settings, Personalize
//!   icon:     Open, Rename, Delete (or Remove from desktop / Empty Recycle Bin), Properties
//!
//! Icons are My PC + Recycle Bin (built in, can be hidden or renamed) plus everything in
//! ~/Desktop (folders, files, .desktop shortcuts). Settings live in
//! ~/.config/zigos/desktop.conf; the Settings app edits that file and sends SIGUSR1.
const std = @import("std");
const m = @import("main.zig");
const c = m.c;
const gfx = m.gfx;
const apps = @import("apps.zig");
const power = @import("power.zig");

// ------------------------------------------------------------------ config

pub const Size = enum { small, medium, large };
pub const Sort = enum { name, kind, date };

pub const Config = struct {
    size: Size = .medium,
    sort: Sort = .name,
    show_computer: bool = true,
    show_trash: bool = true,
    computer_label: [64]u8 = undefined,
    computer_label_len: usize = 0,
    trash_label: [64]u8 = undefined,
    trash_label_len: usize = 0,
    wallpaper: [256]u8 = undefined,
    wallpaper_len: usize = 0,
    wp_w: i32 = 0,
    wp_h: i32 = 0,
    clock24: bool = false,
};
pub var cfg: Config = .{};

fn home() []const u8 {
    return std.posix.getenv("HOME") orelse "/root";
}

fn confPath(buf: []u8) []const u8 {
    return std.fmt.bufPrint(buf, "{s}/.config/zigos/desktop.conf", .{home()}) catch "/root/.config/zigos/desktop.conf";
}

fn deskDir(buf: []u8) []const u8 {
    return std.fmt.bufPrint(buf, "{s}/Desktop", .{home()}) catch "/root/Desktop";
}

fn setStr(dst: []u8, len: *usize, v: []const u8) void {
    len.* = @min(v.len, dst.len);
    @memcpy(dst[0..len.*], v[0..len.*]);
}

pub fn computerLabel() []const u8 {
    if (cfg.computer_label_len > 0) return cfg.computer_label[0..cfg.computer_label_len];
    // the universal edition says "My PC"; the HP Stream build keeps its "My Computer"
    std.fs.accessAbsolute("/etc/zigos/edition", .{}) catch return "My Computer";
    return "My PC";
}
pub fn trashLabel() []const u8 {
    return if (cfg.trash_label_len > 0) cfg.trash_label[0..cfg.trash_label_len] else "Recycle Bin";
}
pub fn wallpaperPath() ?[]const u8 {
    return if (cfg.wallpaper_len > 0 and cfg.wp_w > 0 and cfg.wp_h > 0) cfg.wallpaper[0..cfg.wallpaper_len] else null;
}

pub fn loadConfig() void {
    cfg = .{};
    var pb: [256]u8 = undefined;
    const f = std.fs.openFileAbsolute(confPath(&pb), .{}) catch return;
    defer f.close();
    var buf: [4096]u8 = undefined;
    const n = f.readAll(&buf) catch return;
    var lines = std.mem.splitScalar(u8, buf[0..n], '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \r\t");
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        const k = line[0..eq];
        const v = line[eq + 1 ..];
        if (std.mem.eql(u8, k, "icon_size")) {
            cfg.size = std.meta.stringToEnum(Size, v) orelse .medium;
        } else if (std.mem.eql(u8, k, "sort")) {
            cfg.sort = std.meta.stringToEnum(Sort, v) orelse .name;
        } else if (std.mem.eql(u8, k, "show_computer")) {
            cfg.show_computer = !std.mem.eql(u8, v, "0");
        } else if (std.mem.eql(u8, k, "show_trash")) {
            cfg.show_trash = !std.mem.eql(u8, v, "0");
        } else if (std.mem.eql(u8, k, "computer_label")) {
            setStr(&cfg.computer_label, &cfg.computer_label_len, v);
        } else if (std.mem.eql(u8, k, "trash_label")) {
            setStr(&cfg.trash_label, &cfg.trash_label_len, v);
        } else if (std.mem.eql(u8, k, "wallpaper")) {
            setStr(&cfg.wallpaper, &cfg.wallpaper_len, v);
        } else if (std.mem.eql(u8, k, "wallpaper_size")) {
            const x = std.mem.indexOfScalar(u8, v, 'x') orelse continue;
            cfg.wp_w = std.fmt.parseInt(i32, v[0..x], 10) catch 0;
            cfg.wp_h = std.fmt.parseInt(i32, v[x + 1 ..], 10) catch 0;
        } else if (std.mem.eql(u8, k, "clock24")) {
            cfg.clock24 = std.mem.eql(u8, v, "1");
        }
    }
}

pub fn saveConfig() void {
    var pb: [256]u8 = undefined;
    const path = confPath(&pb);
    std.fs.cwd().makePath(std.fs.path.dirname(path).?) catch {};
    var out: [4096]u8 = undefined;
    const text = std.fmt.bufPrint(&out,
        \\icon_size={s}
        \\sort={s}
        \\show_computer={d}
        \\show_trash={d}
        \\computer_label={s}
        \\trash_label={s}
        \\wallpaper={s}
        \\wallpaper_size={d}x{d}
        \\clock24={d}
        \\
    , .{
        @tagName(cfg.size),                     @tagName(cfg.sort),
        @intFromBool(cfg.show_computer),        @intFromBool(cfg.show_trash),
        cfg.computer_label[0..cfg.computer_label_len], cfg.trash_label[0..cfg.trash_label_len],
        cfg.wallpaper[0..cfg.wallpaper_len],    cfg.wp_w,
        cfg.wp_h,                               @intFromBool(cfg.clock24),
    }) catch return;
    const f = std.fs.createFileAbsolute(path, .{}) catch return;
    defer f.close();
    f.writeAll(text) catch {};
}

// ------------------------------------------------------------------ items

pub const Kind = enum { computer, trash, folder, file, shortcut };

const Item = struct {
    kind: Kind,
    name: [128]u8 = undefined, // shown label
    name_len: usize = 0,
    file: [128]u8 = undefined, // file name in ~/Desktop
    file_len: usize = 0,
    exec: [256]u8 = undefined, // shortcuts
    exec_len: usize = 0,
    icon: [64]u8 = undefined, // shortcuts: terminal/firefox/files/store/settings/... or flatpak:ID
    icon_len: usize = 0,
    mtime: i128 = 0,
    size: u64 = 0,

    fn label(self: *const Item) []const u8 {
        return switch (self.kind) {
            .computer => computerLabel(),
            .trash => trashLabel(),
            else => self.name[0..self.name_len],
        };
    }
    fn fileName(self: *const Item) []const u8 {
        return self.file[0..self.file_len];
    }
};

var items: [160]Item = undefined;
var n_items: usize = 0;

fn ext(name: []const u8) []const u8 {
    const dot = std.mem.lastIndexOfScalar(u8, name, '.') orelse return "";
    if (dot == 0) return "";
    return name[dot + 1 ..];
}

fn readShortcut(it: *Item, dir: std.fs.Dir, fname: []const u8) void {
    var buf: [4096]u8 = undefined;
    const f = dir.openFile(fname, .{}) catch return;
    defer f.close();
    const n = f.readAll(&buf) catch return;
    var lines = std.mem.splitScalar(u8, buf[0..n], '\n');
    var in_main = false;
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \r");
        if (line.len > 0 and line[0] == '[') {
            in_main = std.mem.eql(u8, line, "[Desktop Entry]");
            continue;
        }
        if (!in_main) continue;
        if (std.mem.startsWith(u8, line, "Name=")) setStr(&it.name, &it.name_len, line[5..]);
        if (std.mem.startsWith(u8, line, "Exec=")) setStr(&it.exec, &it.exec_len, line[5..]);
        if (std.mem.startsWith(u8, line, "X-Zigos-Icon=")) setStr(&it.icon, &it.icon_len, line[13..]);
    }
}

pub fn scan() void {
    n_items = 0;
    if (cfg.show_computer) {
        items[n_items] = .{ .kind = .computer };
        n_items += 1;
    }
    if (cfg.show_trash) {
        items[n_items] = .{ .kind = .trash };
        n_items += 1;
    }
    const first_user = n_items;
    var db: [256]u8 = undefined;
    const dpath = deskDir(&db);
    std.fs.cwd().makePath(dpath) catch {};
    var dir = std.fs.openDirAbsolute(dpath, .{ .iterate = true }) catch return;
    defer dir.close();
    var iter = dir.iterate();
    while (iter.next() catch null) |e| {
        if (n_items >= items.len) break;
        if (e.name.len == 0 or e.name[0] == '.') continue;
        var it: Item = .{ .kind = .file };
        setStr(&it.file, &it.file_len, e.name);
        setStr(&it.name, &it.name_len, e.name);
        if (dir.statFile(e.name)) |st| {
            it.mtime = st.mtime;
            it.size = st.size;
            if (st.kind == .directory) it.kind = .folder;
        } else |_| {}
        if (it.kind == .file and std.mem.endsWith(u8, e.name, ".desktop")) {
            it.kind = .shortcut;
            it.name_len = e.name.len - ".desktop".len;
            readShortcut(&it, dir, e.name);
        }
        items[n_items] = it;
        n_items += 1;
    }
    const Ctx = struct {
        fn lt(_: void, a: Item, b: Item) bool {
            switch (cfg.sort) {
                .name => {},
                .kind => {
                    const ra = rank(a);
                    const rb = rank(b);
                    if (ra != rb) return ra < rb;
                    const ea = ext(a.fileName());
                    const eb = ext(b.fileName());
                    if (!std.ascii.eqlIgnoreCase(ea, eb)) return std.ascii.lessThanIgnoreCase(ea, eb);
                },
                .date => if (a.mtime != b.mtime) return a.mtime > b.mtime,
            }
            return std.ascii.lessThanIgnoreCase(a.label(), b.label());
        }
        fn rank(a: Item) u8 {
            return switch (a.kind) {
                .folder => 0,
                .shortcut => 1,
                else => 2,
            };
        }
    };
    std.mem.sort(Item, items[first_user..n_items], {}, Ctx.lt);
}

// ------------------------------------------------------------------ layout + drawing

pub var widget: m.Widget = .{};
var hover_i: i32 = -1;
var sel_i: i32 = -1;
var last_click: i64 = 0;

fn iconPx() i32 {
    return switch (cfg.size) {
        .small => 40,
        .medium => 64,
        .large => 96,
    };
}
fn cellW() i32 {
    return iconPx() + if (cfg.size == .small) @as(i32, 64) else 60;
}
/// Label font follows the icon size, so "Recycle Bin" fits at Small icons.
fn labelFont() *gfx.Font {
    return if (cfg.size == .small) &m.font.tiny else &m.font.small;
}
fn cellH() i32 {
    return iconPx() + 36;
}
fn rowsPerCol() i32 {
    const avail = m.S.screen_h - 32 - m.dockSpace() - 24;
    return @max(1, @divTrunc(avail, cellH()));
}
fn cellPos(i: usize) [2]i32 {
    const r = rowsPerCol();
    const ii: i32 = @intCast(i);
    return .{ @divTrunc(ii, r) * cellW(), @mod(ii, r) * cellH() };
}

/// Scaled draw of a 64x64 BGRA icon file (bilinear), size px square at x,y.
fn blitScaled(cv: *gfx.Canvas, name: []const u8, x: i32, y: i32, size: i32) bool {
    var pb: [160]u8 = undefined;
    const path = std.fmt.bufPrint(&pb, "/usr/share/zigos/icons/{s}.bgra", .{name}) catch return false;
    const f = std.fs.openFileAbsolute(path, .{}) catch return false;
    defer f.close();
    var px: [64 * 64 * 4]u8 = undefined;
    if ((f.readAll(&px) catch 0) != px.len) return false;
    blitBuf(cv, &px, 64, x, y, size);
    return true;
}

fn blitBuf(cv: *gfx.Canvas, px: []const u8, src: i32, x: i32, y: i32, size: i32) void {
    const scale: f32 = @as(f32, @floatFromInt(src)) / @as(f32, @floatFromInt(size));
    var yy: i32 = 0;
    while (yy < size) : (yy += 1) {
        var xx: i32 = 0;
        while (xx < size) : (xx += 1) {
            const sx = @max(0, (@as(f32, @floatFromInt(xx)) + 0.5) * scale - 0.5);
            const sy = @max(0, (@as(f32, @floatFromInt(yy)) + 0.5) * scale - 0.5);
            const x0: i32 = @intFromFloat(sx);
            const y0: i32 = @intFromFloat(sy);
            const x1 = @min(src - 1, x0 + 1);
            const y1 = @min(src - 1, y0 + 1);
            const fx = sx - @as(f32, @floatFromInt(x0));
            const fy = sy - @as(f32, @floatFromInt(y0));
            var acc: [4]f32 = .{ 0, 0, 0, 0 };
            const pts = [_][3]f32{
                .{ @floatFromInt(x0), @floatFromInt(y0), (1 - fx) * (1 - fy) },
                .{ @floatFromInt(x1), @floatFromInt(y0), fx * (1 - fy) },
                .{ @floatFromInt(x0), @floatFromInt(y1), (1 - fx) * fy },
                .{ @floatFromInt(x1), @floatFromInt(y1), fx * fy },
            };
            for (pts) |p| {
                const o: usize = @intCast((@as(i32, @intFromFloat(p[1])) * src + @as(i32, @intFromFloat(p[0]))) * 4);
                const a: f32 = @floatFromInt(px[o + 3]);
                // weight colour by alpha so transparent edges don't darken
                acc[0] += @as(f32, @floatFromInt(px[o])) * a * p[2];
                acc[1] += @as(f32, @floatFromInt(px[o + 1])) * a * p[2];
                acc[2] += @as(f32, @floatFromInt(px[o + 2])) * a * p[2];
                acc[3] += a * p[2];
            }
            if (acc[3] < 1) continue;
            const b: u8 = @intFromFloat(@min(255, acc[0] / acc[3]));
            const g: u8 = @intFromFloat(@min(255, acc[1] / acc[3]));
            const r: u8 = @intFromFloat(@min(255, acc[2] / acc[3]));
            cv.blend(x + xx, y + yy, gfx.rgba(r, g, b, 255), @intFromFloat(@min(255, acc[3])));
        }
    }
}

fn drawFolder(cv: *gfx.Canvas, x: i32, y: i32, s: i32) void {
    const u = @divTrunc(s, 16);
    cv.roundRect(x + u, y + 3 * u, 6 * u, 3 * u, u, gfx.rgba(232, 176, 48, 255));
    cv.roundRect(x + u, y + 4 * u, s - 2 * u, s - 6 * u, u + 1, gfx.rgba(246, 196, 70, 255));
    cv.roundRect(x + u, y + 6 * u, s - 2 * u, s - 8 * u, u + 1, gfx.rgba(255, 214, 102, 255));
}

fn drawFile(cv: *gfx.Canvas, x: i32, y: i32, s: i32, name: []const u8) void {
    const u = @divTrunc(s, 16);
    cv.roundRect(x + 3 * u, y + u, s - 6 * u, s - 2 * u, u, gfx.rgba(245, 247, 250, 255));
    cv.rect(x + s - 6 * u, y + u, 3 * u, 3 * u, gfx.rgba(210, 215, 225, 255));
    var k: i32 = 0;
    while (k < 4) : (k += 1) cv.rect(x + 5 * u, y + 6 * u + k * 2 * u, s - 10 * u, @max(1, @divTrunc(u, 2)), gfx.rgba(170, 178, 192, 255));
    // file type tag
    var eb: [5]u8 = undefined;
    const e = ext(name);
    if (e.len > 0 and e.len <= 4 and s >= 40) {
        for (e, 0..) |ch, i| eb[i] = std.ascii.toUpper(ch);
        const t = eb[0..e.len];
        const tw = m.font.small.textWidth(t);
        const tx = x + @divTrunc(s - tw, 2);
        const ty = y + s - 5 * u - @divTrunc(m.font.small.h, 2);
        cv.roundRect(tx - 4, ty - 1, tw + 8, m.font.small.h + 2, 4, typeColor(e));
        m.font.small.draw(cv, tx, ty, t, m.text_col);
    }
}

fn typeColor(e: []const u8) gfx.Color {
    const eq = std.ascii.eqlIgnoreCase;
    if (eq(e, "pdf")) return gfx.rgba(210, 60, 60, 255);
    if (eq(e, "doc") or eq(e, "docx") or eq(e, "odt") or eq(e, "rtf")) return gfx.rgba(50, 110, 210, 255);
    if (eq(e, "xls") or eq(e, "xlsx") or eq(e, "ods") or eq(e, "csv")) return gfx.rgba(40, 150, 80, 255);
    if (eq(e, "ppt") or eq(e, "pptx") or eq(e, "odp")) return gfx.rgba(220, 110, 40, 255);
    if (eq(e, "png") or eq(e, "jpg") or eq(e, "jpeg") or eq(e, "gif") or eq(e, "webp")) return gfx.rgba(140, 80, 200, 255);
    return gfx.rgba(90, 100, 120, 255);
}

fn shortcutAction(name: []const u8) ?m.Action {
    return std.meta.stringToEnum(m.Action, name);
}

fn drawShortcut(cv: *gfx.Canvas, it: *const Item, x: i32, y: i32, s: i32) void {
    const icon = it.icon[0..it.icon_len];
    var drawn = false;
    if (shortcutAction(icon)) |a| {
        // the dock's 44 px drawings, centred and scaled by drawing at a bigger box
        if (a == .store and blitScaled(cv, "store-64", x, y, s)) {
            drawn = true;
        } else {
            const tile = gfx.rgba(255, 255, 255, 40);
            cv.roundRect(x, y, s, s, @divTrunc(s, 5), tile);
            const off = @divTrunc(s - 44, 2);
            m.drawIcon(cv, a, x + off, y + off, 44);
            drawn = true;
        }
    }
    if (!drawn) {
        // the app's own icon: flatpak:ID, or the program the shortcut starts
        var icon_key: []const u8 = icon;
        if (std.mem.startsWith(u8, icon, "flatpak:")) icon_key = icon[8..] else if (it.exec_len > 0) {
            const ex = it.exec[0..it.exec_len];
            const first = std.mem.sliceTo(ex, ' ');
            icon_key = std.fs.path.basename(first);
        }
        if (icon_key.len > 0 and m.icons.draw(cv, icon_key, x, y, s)) drawn = true;
    }
    if (!drawn) {
        // app tile with its first letter
        const nm = it.label();
        cv.roundRect(x + 2, y + 2, s - 4, s - 4, @divTrunc(s, 5), gfx.rgba(70, 110, 200, 255));
        if (nm.len > 0) {
            const t = nm[0..1];
            var up: [1]u8 = .{std.ascii.toUpper(t[0])};
            const fnt = if (s >= 56) &m.font.big else &m.font.small;
            const tw = fnt.textWidth(&up);
            fnt.draw(cv, x + @divTrunc(s - tw, 2), y + @divTrunc(s - fnt.h, 2), &up, m.text_col);
        }
    }
    // small shortcut arrow, like Windows
    const a = @max(12, @divTrunc(s, 4));
    cv.roundRect(x, y + s - a, a, a, 3, gfx.rgba(255, 255, 255, 235));
    const af: f32 = @floatFromInt(a);
    const ax: f32 = @floatFromInt(x);
    const ay: f32 = @floatFromInt(y + s - a);
    cv.line(ax + af * 0.3, ay + af * 0.72, ax + af * 0.72, ay + af * 0.3, 2, gfx.rgba(30, 90, 200, 255));
    cv.line(ax + af * 0.45, ay + af * 0.3, ax + af * 0.72, ay + af * 0.3, 2, gfx.rgba(30, 90, 200, 255));
    cv.line(ax + af * 0.72, ay + af * 0.3, ax + af * 0.72, ay + af * 0.57, 2, gfx.rgba(30, 90, 200, 255));
}

fn drawItemIcon(cv: *gfx.Canvas, it: *const Item, x: i32, y: i32, s: i32) void {
    switch (it.kind) {
        .computer => if (!blitScaled(cv, "computer", x, y, s)) drawFolder(cv, x, y, s),
        .trash => {
            const full = m.trashFull();
            if (!blitScaled(cv, if (full) "trash-full" else "trash-empty", x, y, s)) drawFile(cv, x, y, s, "");
        },
        .folder => drawFolder(cv, x, y, s),
        .file => drawFile(cv, x, y, s, it.fileName()),
        .shortcut => drawShortcut(cv, it, x, y, s),
    }
}

/// Fit text into w pixels, ending with ".." when cut.
fn fit(text: []const u8, w: i32, buf: []u8) []const u8 {
    return fitFont(&m.font.small, text, w, buf);
}
fn fitFont(fnt: *gfx.Font, text: []const u8, w: i32, buf: []u8) []const u8 {
    if (fnt.textWidth(text) <= w) return text;
    var n = text.len;
    while (n > 0) {
        n -= 1;
        while (n > 0 and (text[n] & 0xC0) == 0x80) n -= 1;
        const s = std.fmt.bufPrint(buf, "{s}..", .{text[0..n]}) catch return text;
        if (fnt.textWidth(s) <= w) return s;
    }
    return text;
}

pub fn draw() void {
    if (n_items == 0) {
        widget.hide();
        return;
    }
    const r = rowsPerCol();
    const ni: i32 = @intCast(n_items);
    const cols = @divTrunc(ni + r - 1, r);
    const rows = @min(ni, r);
    const cw = cellW();
    const ch = cellH();
    const s = iconPx();
    const pb = m.newPixBuf(cols * cw, rows * ch) catch return;
    for (items[0..n_items], 0..) |*it, i| {
        const p = cellPos(i);
        const ii: i32 = @intCast(i);
        if (sel_i == ii) {
            pb.canvas.roundRect(p[0] + 2, p[1] + 2, cw - 4, ch - 4, 10, gfx.rgba(90, 150, 255, 110));
        } else if (hover_i == ii) {
            pb.canvas.roundRect(p[0] + 2, p[1] + 2, cw - 4, ch - 4, 10, gfx.rgba(255, 255, 255, 50));
        }
        drawItemIcon(&pb.canvas, it, p[0] + @divTrunc(cw - s, 2), p[1] + 6, s);
        var lb: [160]u8 = undefined;
        const lf = labelFont();
        const text = fitFont(lf, it.label(), cw - 12, &lb);
        const tw = lf.textWidth(text);
        const tx = p[0] + @divTrunc(cw - tw, 2);
        const ty = p[1] + s + 12;
        pb.canvas.roundRect(tx - 5, ty - 2, tw + 10, lf.h + 4, 6, gfx.rgba(0, 0, 0, 110));
        lf.draw(&pb.canvas, tx, ty, text, m.text_col);
    }
    widget.show(m.S.bg_tree, pb, 16, 16);
}

fn itemAt(x: f64, y: f64) i32 {
    if (!widget.hit(x, y)) return -1;
    if (m.viewAtPublic(x, y)) return -1;
    const lx: i32 = @as(i32, @intFromFloat(x)) - widget.x;
    const ly: i32 = @as(i32, @intFromFloat(y)) - widget.y;
    const col = @divTrunc(lx, cellW());
    const row = @divTrunc(ly, cellH());
    const i = col * rowsPerCol() + row;
    return if (row < rowsPerCol() and i >= 0 and i < @as(i32, @intCast(n_items))) i else -1;
}

// ------------------------------------------------------------------ menus

const Cmd = enum {
    sep,
    view,
    sort,
    refresh,
    new,
    display,
    personalize,
    open,
    rename,
    delete,
    remove,
    empty_trash,
    properties,
    size_large,
    size_medium,
    size_small,
    sort_name,
    sort_kind,
    sort_date,
    new_folder,
    new_text,
    new_shortcut,
    cut,
    copy,
    paste,
};
const Entry = struct { label: []const u8, cmd: Cmd };

const desk_menu = [_]Entry{
    .{ .label = "View", .cmd = .view },
    .{ .label = "Sort by", .cmd = .sort },
    .{ .label = "Refresh", .cmd = .refresh },
    .{ .label = "", .cmd = .sep },
    .{ .label = "Paste", .cmd = .paste },
    .{ .label = "New", .cmd = .new },
    .{ .label = "", .cmd = .sep },
    .{ .label = "Display settings", .cmd = .display },
    .{ .label = "Personalize", .cmd = .personalize },
};
const view_menu = [_]Entry{
    .{ .label = "Large icons", .cmd = .size_large },
    .{ .label = "Medium icons", .cmd = .size_medium },
    .{ .label = "Small icons", .cmd = .size_small },
};
const sort_menu = [_]Entry{
    .{ .label = "Name", .cmd = .sort_name },
    .{ .label = "Type", .cmd = .sort_kind },
    .{ .label = "Date modified", .cmd = .sort_date },
};
const new_menu = [_]Entry{
    .{ .label = "Folder", .cmd = .new_folder },
    .{ .label = "Text document", .cmd = .new_text },
    .{ .label = "Shortcut...", .cmd = .new_shortcut },
};
const file_menu = [_]Entry{
    .{ .label = "Open", .cmd = .open },
    .{ .label = "", .cmd = .sep },
    .{ .label = "Cut", .cmd = .cut },
    .{ .label = "Copy", .cmd = .copy },
    .{ .label = "", .cmd = .sep },
    .{ .label = "Rename", .cmd = .rename },
    .{ .label = "Delete", .cmd = .delete },
    .{ .label = "", .cmd = .sep },
    .{ .label = "Properties", .cmd = .properties },
};
const computer_menu = [_]Entry{
    .{ .label = "Open", .cmd = .open },
    .{ .label = "", .cmd = .sep },
    .{ .label = "Rename", .cmd = .rename },
    .{ .label = "Remove from desktop", .cmd = .remove },
    .{ .label = "", .cmd = .sep },
    .{ .label = "Properties", .cmd = .properties },
};
const trash_menu = [_]Entry{
    .{ .label = "Open", .cmd = .open },
    .{ .label = "Empty Recycle Bin", .cmd = .empty_trash },
    .{ .label = "", .cmd = .sep },
    .{ .label = "Rename", .cmd = .rename },
    .{ .label = "Remove from desktop", .cmd = .remove },
    .{ .label = "", .cmd = .sep },
    .{ .label = "Properties", .cmd = .properties },
};

const menu_w = 236;
const mrow = 34;
const msep = 9;

const Menu = struct {
    w: m.Widget = .{},
    entries: []const Entry = &.{},
    hover: i32 = -1,
};
var menu: Menu = .{};
var sub: Menu = .{};
var sub_parent: i32 = -1;
var target: i32 = -1; // item the icon menu is for

fn rowH(e: Entry) i32 {
    return if (e.cmd == .sep) msep else mrow;
}
fn menuHeight(es: []const Entry) i32 {
    var h: i32 = 12;
    for (es) |e| h += rowH(e);
    return h;
}
fn hasSub(cmd: Cmd) ?[]const Entry {
    return switch (cmd) {
        .view => &view_menu,
        .sort => &sort_menu,
        .new => &new_menu,
        else => null,
    };
}
fn checked(cmd: Cmd) bool {
    return switch (cmd) {
        .size_large => cfg.size == .large,
        .size_medium => cfg.size == .medium,
        .size_small => cfg.size == .small,
        .sort_name => cfg.sort == .name,
        .sort_kind => cfg.sort == .kind,
        .sort_date => cfg.sort == .date,
        else => false,
    };
}

fn drawMenu(mn: *Menu, x: i32, y: i32) void {
    const h = menuHeight(mn.entries);
    const pb = m.newPixBuf(menu_w, h) catch return;
    pb.canvas.roundRect(0, 0, menu_w, h, 10, m.glass);
    var ry: i32 = 6;
    for (mn.entries, 0..) |e, i| {
        if (e.cmd == .sep) {
            pb.canvas.rect(12, ry + 4, menu_w - 24, 1, gfx.rgba(255, 255, 255, 40));
            ry += msep;
            continue;
        }
        const hot = mn.hover == @as(i32, @intCast(i)) or (mn == &menu and sub_parent == @as(i32, @intCast(i)) and sub.w.visible());
        if (hot) pb.canvas.roundRect(6, ry + 1, menu_w - 12, mrow - 2, 7, gfx.rgba(255, 255, 255, 45));
        if (checked(e.cmd)) pb.canvas.disc(20, @floatFromInt(ry + @divTrunc(mrow, 2)), 3.5, m.accent);
        const col = if (e.cmd == .delete) gfx.rgba(255, 180, 170, 255) else m.text_col;
        m.font.small.draw(&pb.canvas, 34, ry + @divTrunc(mrow - m.font.small.h, 2), e.label, col);
        if (hasSub(e.cmd) != null) {
            const cx: f32 = @floatFromInt(menu_w - 22);
            const cy: f32 = @floatFromInt(ry + @divTrunc(mrow, 2));
            pb.canvas.line(cx - 3, cy - 5, cx + 2, cy, 2, m.dim_col);
            pb.canvas.line(cx + 2, cy, cx - 3, cy + 5, 2, m.dim_col);
        }
        ry += mrow;
    }
    mn.w.show(m.S.ui_tree, pb, @max(0, @min(x, m.S.screen_w - menu_w)), @max(0, @min(y, m.S.screen_h - h)));
}

fn entryAt(mn: *const Menu, y: f64) i32 {
    var ry: i32 = mn.w.y + 6;
    const yy: i32 = @intFromFloat(y);
    for (mn.entries, 0..) |e, i| {
        const h = rowH(e);
        if (yy >= ry and yy < ry + h) return if (e.cmd == .sep) -1 else @intCast(i);
        ry += h;
    }
    return -1;
}
fn entryY(mn: *const Menu, idx: i32) i32 {
    var ry: i32 = mn.w.y + 6;
    for (mn.entries, 0..) |e, i| {
        if (@as(i32, @intCast(i)) == idx) return ry;
        ry += rowH(e);
    }
    return ry;
}

fn openSub(parent_idx: i32) void {
    const es = hasSub(menu.entries[@intCast(parent_idx)].cmd) orelse return;
    sub_parent = parent_idx;
    sub.entries = es;
    sub.hover = -1;
    var x = menu.w.x + menu_w - 4;
    if (x + menu_w > m.S.screen_w) x = menu.w.x - menu_w + 4;
    drawMenu(&sub, x, entryY(&menu, parent_idx) - 6);
    drawMenu(&menu, menu.w.x, menu.w.y);
}

fn closeSub() void {
    sub.w.hide();
    sub_parent = -1;
}

pub fn menusOpen() bool {
    return menu.w.visible() or picker.visible() or dialog.visible();
}

pub fn closeMenus() void {
    menu.w.hide();
    menu.hover = -1;
    closeSub();
    picker.hide();
    if (mode != .none) closeDialog();
}

fn openMenu(es: []const Entry, x: i32, y: i32) void {
    m.closePopupsPublic();
    menu.entries = es;
    menu.hover = -1;
    closeSub();
    drawMenu(&menu, x, y);
}

// ------------------------------------------------------------------ actions

fn itemPath(it: *const Item, buf: []u8) []const u8 {
    var db: [256]u8 = undefined;
    return std.fmt.bufPrint(buf, "{s}/{s}", .{ deskDir(&db), it.fileName() }) catch "";
}

/// Single-quote for sh.
fn shq(s: []const u8, buf: []u8) []const u8 {
    var w: usize = 0;
    buf[w] = '\'';
    w += 1;
    for (s) |ch| {
        if (w + 5 >= buf.len) break;
        if (ch == '\'') {
            @memcpy(buf[w .. w + 4], "'\\''");
            w += 4;
        } else {
            buf[w] = ch;
            w += 1;
        }
    }
    buf[w] = '\'';
    return buf[0 .. w + 1];
}

fn openItem(i: usize) void {
    const it = &items[i];
    switch (it.kind) {
        .computer => m.runPublic(.computer),
        .trash => m.runPublic(.trash),
        .folder, .file => {
            var pb: [512]u8 = undefined;
            var qb: [600]u8 = undefined;
            var cb: [700:0]u8 = undefined;
            const q = shq(itemPath(it, &pb), &qb);
            const cmd = if (it.kind == .folder)
                std.fmt.bufPrintZ(&cb, "/usr/bin/zfiles {s}", .{q}) catch return
            else
                std.fmt.bufPrintZ(&cb, "/usr/bin/zfiles --open {s}", .{q}) catch return;
            m.spawnPublic(cmd);
        },
        .shortcut => {
            const icon = it.icon[0..it.icon_len];
            if (shortcutAction(icon)) |a| {
                m.runPublic(a);
                return;
            }
            var cb: [300:0]u8 = undefined;
            // drop desktop-entry field codes (%U, %f ...)
            var w: usize = 0;
            const ex = it.exec[0..it.exec_len];
            var k: usize = 0;
            while (k < ex.len and w + 1 < cb.len) : (k += 1) {
                if (ex[k] == '%' and k + 1 < ex.len) {
                    k += 1;
                    continue;
                }
                cb[w] = ex[k];
                w += 1;
            }
            cb[w] = 0;
            if (w > 0) m.spawnPublic(cb[0..w :0]);
        },
    }
}

fn trashItem(it: *const Item) void {
    var pb: [512]u8 = undefined;
    const src = itemPath(it, &pb);
    var tb: [256]u8 = undefined;
    const tdir = m.trashPathPublic(&tb);
    std.fs.cwd().makePath(tdir) catch {};
    var ib: [256]u8 = undefined;
    const idir = std.fmt.bufPrint(&ib, "{s}/../info", .{tdir}) catch return;
    std.fs.cwd().makePath(idir) catch {};
    // unique name in the bin
    var nb: [512]u8 = undefined;
    var name: []const u8 = it.fileName();
    var dst = std.fmt.bufPrint(&nb, "{s}/{s}", .{ tdir, name }) catch return;
    var k: u32 = 2;
    var namebuf: [160]u8 = undefined;
    while (std.fs.cwd().access(dst, .{})) |_| : (k += 1) {
        name = std.fmt.bufPrint(&namebuf, "{s} ({d})", .{ it.fileName(), k }) catch return;
        dst = std.fmt.bufPrint(&nb, "{s}/{s}", .{ tdir, name }) catch return;
    } else |_| {}
    std.fs.renameAbsolute(src, dst) catch return;
    // freedesktop trash info so Files can restore it
    var fb: [600]u8 = undefined;
    const infop = std.fmt.bufPrint(&fb, "{s}/{s}.trashinfo", .{ idir, name }) catch return;
    const f = std.fs.createFileAbsolute(infop, .{}) catch return;
    defer f.close();
    var t: c.time_t = c.time(null);
    var tmv: c.struct_tm = undefined;
    _ = c.localtime_r(&t, &tmv);
    var ob: [800]u8 = undefined;
    const text = std.fmt.bufPrint(&ob, "[Trash Info]\nPath={s}\nDeletionDate={d}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}\n", .{
        src,                               @as(u32, @intCast(tmv.tm_year + 1900)), @as(u32, @intCast(tmv.tm_mon + 1)),
        @as(u32, @intCast(tmv.tm_mday)),   @as(u32, @intCast(tmv.tm_hour)),        @as(u32, @intCast(tmv.tm_min)),
        @as(u32, @intCast(tmv.tm_sec)),
    }) catch return;
    f.writeAll(text) catch {};
}

fn emptyTrash() void {
    var tb: [256]u8 = undefined;
    const tdir = m.trashPathPublic(&tb);
    std.fs.cwd().deleteTree(tdir) catch {};
    var ib: [300]u8 = undefined;
    std.fs.cwd().deleteTree(std.fmt.bufPrint(&ib, "{s}/../info", .{tdir}) catch return) catch {};
    std.fs.cwd().makePath(tdir) catch {};
}

fn uniqueName(base: []const u8, suffix: []const u8, buf: []u8) []const u8 {
    var db: [256]u8 = undefined;
    const d = deskDir(&db);
    var pb: [512]u8 = undefined;
    var k: u32 = 1;
    while (k < 100) : (k += 1) {
        const name = if (k == 1)
            std.fmt.bufPrint(buf, "{s}{s}", .{ base, suffix }) catch return base
        else
            std.fmt.bufPrint(buf, "{s} ({d}){s}", .{ base, k, suffix }) catch return base;
        const p = std.fmt.bufPrint(&pb, "{s}/{s}", .{ d, name }) catch return base;
        std.fs.cwd().access(p, .{}) catch return name;
    }
    return base;
}

pub fn refresh() void {
    scan();
    draw();
}

fn selectFile(name: []const u8) void {
    for (items[0..n_items], 0..) |*it, i| {
        if (it.kind != .computer and it.kind != .trash and std.mem.eql(u8, it.fileName(), name)) {
            sel_i = @intCast(i);
            return;
        }
    }
}

fn runCmd(cmd: Cmd) void {
    const ti = target;
    closeMenus();
    switch (cmd) {
        .size_large, .size_medium, .size_small => {
            cfg.size = switch (cmd) {
                .size_large => .large,
                .size_small => .small,
                else => .medium,
            };
            saveConfig();
            refresh();
        },
        .sort_name, .sort_kind, .sort_date => {
            cfg.sort = switch (cmd) {
                .sort_kind => .kind,
                .sort_date => .date,
                else => .name,
            };
            saveConfig();
            refresh();
        },
        .refresh => refresh(),
        .display => m.spawnPublic("/usr/bin/zsettings --page display"),
        .personalize => m.spawnPublic("/usr/bin/zsettings --page personalize"),
        .new_folder => {
            var nb: [128]u8 = undefined;
            const name = uniqueName("New folder", "", &nb);
            var db: [256]u8 = undefined;
            var pb: [512]u8 = undefined;
            const p = std.fmt.bufPrint(&pb, "{s}/{s}", .{ deskDir(&db), name }) catch return;
            std.fs.cwd().makePath(p) catch return;
            refresh();
            selectFile(name);
            draw();
            if (sel_i >= 0) startRename(@intCast(sel_i));
        },
        .new_text => {
            var nb: [128]u8 = undefined;
            const name = uniqueName("New text document", ".txt", &nb);
            var db: [256]u8 = undefined;
            var pb: [512]u8 = undefined;
            const p = std.fmt.bufPrint(&pb, "{s}/{s}", .{ deskDir(&db), name }) catch return;
            const f = std.fs.createFileAbsolute(p, .{ .exclusive = true }) catch return;
            f.close();
            refresh();
            selectFile(name);
            draw();
            if (sel_i >= 0) startRename(@intCast(sel_i));
        },
        .new_shortcut => picker.open(),
        .open => if (ti >= 0) openItem(@intCast(ti)),
        .rename => if (ti >= 0) startRename(@intCast(ti)),
        .delete => if (ti >= 0) {
            trashItem(&items[@intCast(ti)]);
            sel_i = -1;
            refresh();
        },
        .remove => if (ti >= 0) {
            switch (items[@intCast(ti)].kind) {
                .computer => cfg.show_computer = false,
                .trash => cfg.show_trash = false,
                else => {},
            }
            saveConfig();
            sel_i = -1;
            refresh();
        },
        .empty_trash => {
            emptyTrash();
            draw();
        },
        .properties => if (ti >= 0) showProps(@intCast(ti)),
        .cut, .copy => if (ti >= 0) {
            const it = &items[@intCast(ti)];
            if (it.kind == .file or it.kind == .folder or it.kind == .shortcut) {
                var pb: [512]u8 = undefined;
                setClipboard(cmd == .cut, itemPath(it, &pb));
            }
        },
        .paste => {
            var db: [256]u8 = undefined;
            var qb: [600]u8 = undefined;
            var cb: [700:0]u8 = undefined;
            const q = shq(deskDir(&db), &qb);
            const c2 = std.fmt.bufPrintZ(&cb, "/usr/bin/zfiles --paste-into {s}", .{q}) catch return;
            m.spawnPublic(c2);
        },
        else => {},
    }
}

/// The Files clipboard shared by every Files window and the desktop: first line copy|cut,
/// then one path per line ($XDG_RUNTIME_DIR/zigos-clipboard).
fn setClipboard(cut_: bool, path: []const u8) void {
    var pb: [256]u8 = undefined;
    const rt = std.posix.getenv("XDG_RUNTIME_DIR") orelse "/tmp";
    const p = std.fmt.bufPrint(&pb, "{s}/zigos-clipboard", .{rt}) catch return;
    const f = std.fs.createFileAbsolute(p, .{ .truncate = true, .mode = 0o600 }) catch return;
    defer f.close();
    var b: [600]u8 = undefined;
    const t2 = std.fmt.bufPrint(&b, "{s}\n{s}\n", .{ if (cut_) "cut" else "copy", path }) catch return;
    f.writeAll(t2) catch {};
}

// ------------------------------------------------------------------ dialog (rename + properties)

const DMode = enum { none, rename, props };
var mode: DMode = .none;
var dialog: m.Widget = .{};
var d_item: usize = 0;
var rtext: [128]u8 = undefined;
var rtext_len: usize = 0;
var all_sel = true;
var d_msg: []const u8 = "";
const dlg_w = 440;

pub fn wantsKeys() bool {
    return mode == .rename;
}

fn closeDialog() void {
    mode = .none;
    dialog.hide();
}

fn startRename(i: usize) void {
    d_item = i;
    const it = &items[i];
    setStr(&rtext, &rtext_len, it.label());
    // like Windows: the name is selected, the extension is not retyped by accident
    all_sel = true;
    d_msg = "";
    mode = .rename;
    drawDialog();
}

var props_lines: [8][2][96]u8 = undefined;
var props_lens: [8][2]usize = undefined;
var props_n: usize = 0;

fn addProp(k: []const u8, v: []const u8) void {
    if (props_n >= props_lines.len) return;
    setStr(&props_lines[props_n][0], &props_lens[props_n][0], k);
    setStr(&props_lines[props_n][1], &props_lens[props_n][1], v);
    props_n += 1;
}

fn human(bytes: u64, buf: []u8) []const u8 {
    const b: f64 = @floatFromInt(bytes);
    if (bytes < 1024) return std.fmt.bufPrint(buf, "{d} bytes", .{bytes}) catch "";
    if (bytes < 1024 * 1024) return std.fmt.bufPrint(buf, "{d:.1} KB", .{b / 1024}) catch "";
    if (bytes < 1024 * 1024 * 1024) return std.fmt.bufPrint(buf, "{d:.1} MB", .{b / 1048576}) catch "";
    return std.fmt.bufPrint(buf, "{d:.1} GB", .{b / 1073741824}) catch "";
}

fn readFirst(path: []const u8, prefix: []const u8, buf: []u8) []const u8 {
    const f = std.fs.openFileAbsolute(path, .{}) catch return "";
    defer f.close();
    var b: [8192]u8 = undefined;
    const n = f.readAll(&b) catch return "";
    var lines = std.mem.splitScalar(u8, b[0..n], '\n');
    while (lines.next()) |l| {
        if (std.mem.startsWith(u8, l, prefix)) {
            const colon = std.mem.indexOfScalar(u8, l, ':') orelse continue;
            const v = std.mem.trim(u8, l[colon + 1 ..], " \t");
            const k = @min(v.len, buf.len);
            @memcpy(buf[0..k], v[0..k]);
            return buf[0..k];
        }
    }
    return "";
}

fn showProps(i: usize) void {
    d_item = i;
    props_n = 0;
    const it = &items[i];
    var b: [256]u8 = undefined;
    switch (it.kind) {
        .computer => {
            var vb: [96]u8 = undefined;
            const f = std.fs.openFileAbsolute("/etc/zigos/version", .{}) catch null;
            if (f) |ff| {
                defer ff.close();
                const n = ff.readAll(&vb) catch 0;
                addProp("System", std.mem.trim(u8, vb[0..n], " \n"));
            }
            addProp("Processor", readFirst("/proc/cpuinfo", "model name", &b));
            var mb: [64]u8 = undefined;
            const mem = readFirst("/proc/meminfo", "MemTotal", &mb);
            const kb = std.fmt.parseInt(u64, std.mem.trim(u8, std.mem.trimRight(u8, mem, "kB"), " "), 10) catch 0;
            var hb: [32]u8 = undefined;
            addProp("Memory", human(kb * 1024, &hb));
            const un = std.posix.uname();
            addProp("Kernel", std.mem.sliceTo(&un.release, 0));
        },
        .trash => {
            addProp("Type", "Recycle Bin");
            addProp("Contents", if (m.trashFull()) "Has deleted items" else "Empty");
        },
        else => {
            addProp("Name", it.fileName());
            addProp("Type", switch (it.kind) {
                .folder => "Folder",
                .shortcut => "Shortcut",
                else => if (ext(it.fileName()).len > 0) ext(it.fileName()) else "File",
            });
            var db: [256]u8 = undefined;
            addProp("Location", deskDir(&db));
            if (it.kind == .file) addProp("Size", human(it.size, &b));
            if (it.kind == .shortcut) addProp("Opens", it.exec[0..it.exec_len]);
            const secs: c.time_t = @intCast(@divTrunc(it.mtime, std.time.ns_per_s));
            var tmv: c.struct_tm = undefined;
            _ = c.localtime_r(&secs, &tmv);
            var tb: [64]u8 = undefined;
            addProp("Modified", std.fmt.bufPrint(&tb, "{d}-{d:0>2}-{d:0>2}  {d:0>2}:{d:0>2}", .{
                @as(u32, @intCast(tmv.tm_year + 1900)), @as(u32, @intCast(tmv.tm_mon + 1)), @as(u32, @intCast(tmv.tm_mday)),
                @as(u32, @intCast(tmv.tm_hour)),        @as(u32, @intCast(tmv.tm_min)),
            }) catch "");
        },
    }
    mode = .props;
    drawDialog();
}

const btn_w = 96;
const btn_h = 32;

fn dlgHeight() i32 {
    return switch (mode) {
        .rename => 170,
        .props => 150 + @as(i32, @intCast(props_n)) * 26,
        .none => 0,
    };
}

fn drawButton(cv: *gfx.Canvas, x: i32, y: i32, label: []const u8, primary: bool) void {
    cv.roundRect(x, y, btn_w, btn_h, 8, if (primary) gfx.rgba(70, 130, 230, 255) else gfx.rgba(255, 255, 255, 40));
    const tw = m.font.small.textWidth(label);
    m.font.small.draw(cv, x + @divTrunc(btn_w - tw, 2), y + @divTrunc(btn_h - m.font.small.h, 2), label, m.text_col);
}

fn drawDialog() void {
    const h = dlgHeight();
    const pb = m.newPixBuf(dlg_w, h) catch return;
    const cv = &pb.canvas;
    cv.roundRect(0, 0, dlg_w, h, 14, gfx.rgba(24, 26, 34, 240));
    const it = &items[d_item];
    // icon + title
    drawItemIcon(cv, it, 20, 16, 40);
    var tb: [160]u8 = undefined;
    const title = if (mode == .rename)
        std.fmt.bufPrint(&tb, "Rename", .{}) catch ""
    else
        std.fmt.bufPrint(&tb, "{s} properties", .{fit(it.label(), 260, tb[100..])}) catch "";
    m.font.big.draw(cv, 72, 26, title, m.text_col);
    if (mode == .rename) {
        const by = 76;
        cv.roundRect(20, by, dlg_w - 40, 34, 8, gfx.rgba(255, 255, 255, 235));
        const t = rtext[0..rtext_len];
        const tw = m.font.small.textWidth(t);
        if (all_sel and rtext_len > 0) cv.roundRect(28, by + 7, tw + 4, 20, 3, gfx.rgba(90, 150, 255, 200));
        m.font.small.draw(cv, 30, by + @divTrunc(34 - m.font.small.h, 2), t, gfx.rgba(20, 22, 30, 255));
        if (!all_sel) cv.rect(31 + tw, by + 8, 2, 18, gfx.rgba(20, 22, 30, 255));
        if (d_msg.len > 0) m.font.small.draw(cv, 20, by + 44, d_msg, gfx.rgba(255, 170, 160, 255));
        drawButton(cv, dlg_w - 2 * btn_w - 32, h - btn_h - 16, "OK", true);
        drawButton(cv, dlg_w - btn_w - 20, h - btn_h - 16, "Cancel", false);
    } else {
        var y: i32 = 76;
        for (0..props_n) |k| {
            m.font.small.draw(cv, 24, y, props_lines[k][0][0..props_lens[k][0]], m.dim_col);
            var vb: [128]u8 = undefined;
            m.font.small.draw(cv, 130, y, fit(props_lines[k][1][0..props_lens[k][1]], dlg_w - 150, &vb), m.text_col);
            y += 26;
        }
        drawButton(cv, dlg_w - btn_w - 20, h - btn_h - 16, "Close", true);
    }
    dialog.show(m.S.ui_tree, pb, @divTrunc(m.S.screen_w - dlg_w, 2), @divTrunc(m.S.screen_h - h, 2) - 40);
}

fn validName(s: []const u8) bool {
    if (s.len == 0) return false;
    if (std.mem.eql(u8, s, ".") or std.mem.eql(u8, s, "..")) return false;
    return std.mem.indexOfScalar(u8, s, '/') == null;
}

fn commitRename() void {
    const it = &items[d_item];
    const new = std.mem.trim(u8, rtext[0..rtext_len], " ");
    if (!validName(new)) {
        d_msg = "A name can't be empty or contain /";
        drawDialog();
        return;
    }
    switch (it.kind) {
        .computer => setStr(&cfg.computer_label, &cfg.computer_label_len, new),
        .trash => setStr(&cfg.trash_label, &cfg.trash_label_len, new),
        .shortcut => {
            // rename the label inside the shortcut and its file
            var pb: [512]u8 = undefined;
            const old_path = itemPath(it, &pb);
            var nb: [160]u8 = undefined;
            const fname = std.fmt.bufPrint(&nb, "{s}.desktop", .{new}) catch return;
            var db: [256]u8 = undefined;
            var qb: [512]u8 = undefined;
            const new_path = std.fmt.bufPrint(&qb, "{s}/{s}", .{ deskDir(&db), fname }) catch return;
            writeShortcut(new_path, new, it.exec[0..it.exec_len], it.icon[0..it.icon_len]) catch return;
            if (!std.mem.eql(u8, old_path, new_path)) std.fs.deleteFileAbsolute(old_path) catch {};
        },
        else => {
            var pb: [512]u8 = undefined;
            const old_path = itemPath(it, &pb);
            var db: [256]u8 = undefined;
            var qb: [512]u8 = undefined;
            const new_path = std.fmt.bufPrint(&qb, "{s}/{s}", .{ deskDir(&db), new }) catch return;
            if (!std.mem.eql(u8, old_path, new_path)) {
                if (std.fs.cwd().access(new_path, .{})) |_| {
                    d_msg = "There is already an item with that name";
                    drawDialog();
                    return;
                } else |_| {}
                std.fs.renameAbsolute(old_path, new_path) catch {
                    d_msg = "Could not rename it";
                    drawDialog();
                    return;
                };
            }
        },
    }
    if (it.kind == .computer or it.kind == .trash) saveConfig();
    closeDialog();
    refresh();
}

pub fn key(kb: *c.struct_wlr_keyboard, keycode: u32, sym: c.xkb_keysym_t) void {
    switch (sym) {
        c.XKB_KEY_Return, c.XKB_KEY_KP_Enter => commitRename(),
        c.XKB_KEY_Escape => closeDialog(),
        c.XKB_KEY_Left, c.XKB_KEY_Right, c.XKB_KEY_End, c.XKB_KEY_Home => {
            all_sel = false;
            drawDialog();
        },
        c.XKB_KEY_BackSpace => {
            if (all_sel) {
                rtext_len = 0;
                all_sel = false;
            } else if (rtext_len > 0) {
                rtext_len -= 1;
                while (rtext_len > 0 and (rtext[rtext_len] & 0xC0) == 0x80) rtext_len -= 1;
            }
            drawDialog();
        },
        else => {
            var u: [8]u8 = undefined;
            const n = c.xkb_state_key_get_utf8(kb.xkb_state, keycode + 8, &u, u.len);
            if (n > 0 and u[0] >= 0x20 and u[0] != 0x7f) {
                if (all_sel) {
                    rtext_len = 0;
                    all_sel = false;
                }
                const k: usize = @intCast(n);
                if (rtext_len + k < rtext.len) {
                    @memcpy(rtext[rtext_len .. rtext_len + k], u[0..k]);
                    rtext_len += k;
                }
                d_msg = "";
                drawDialog();
            }
        },
    }
}

fn dialogClick(x: f64, y: f64) bool {
    if (mode == .none) return false;
    if (!dialog.hit(x, y)) {
        // a click outside: cancel, like Windows does for a rename box
        closeDialog();
        return true;
    }
    const lx: i32 = @as(i32, @intFromFloat(x)) - dialog.x;
    const ly: i32 = @as(i32, @intFromFloat(y)) - dialog.y;
    const by = dialog.h - btn_h - 16;
    if (ly >= by and ly < by + btn_h) {
        if (mode == .rename) {
            if (lx >= dlg_w - 2 * btn_w - 32 and lx < dlg_w - btn_w - 32) commitRename();
            if (lx >= dlg_w - btn_w - 20 and lx < dlg_w - 20) closeDialog();
        } else if (lx >= dlg_w - btn_w - 20 and lx < dlg_w - 20) closeDialog();
    } else if (mode == .rename and ly >= 76 and ly < 110) {
        all_sel = false;
        drawDialog();
    }
    return true;
}

// ------------------------------------------------------------------ New > Shortcut picker

fn writeShortcut(path: []const u8, name: []const u8, exec: []const u8, icon: []const u8) !void {
    const f = try std.fs.createFileAbsolute(path, .{});
    defer f.close();
    var b: [1024]u8 = undefined;
    try f.writeAll(try std.fmt.bufPrint(&b, "[Desktop Entry]\nType=Application\nName={s}\nExec={s}\nX-Zigos-Icon={s}\n", .{ name, exec, icon }));
}

const Builtin = struct { name: []const u8, icon: []const u8, exec: []const u8 };
const builtins = [_]Builtin{
    .{ .name = "Firefox", .icon = "firefox", .exec = "/usr/bin/firefox" },
    .{ .name = "Files", .icon = "files", .exec = "/usr/bin/zfiles" },
    .{ .name = "Terminal", .icon = "terminal", .exec = "foot" },
    .{ .name = "App Store", .icon = "store", .exec = "/usr/bin/zstore" },
    .{ .name = "Settings", .icon = "settings_app", .exec = "/usr/bin/zsettings" },
    .{ .name = "ZWeb browser", .icon = "zweb", .exec = "/usr/bin/zweb" },
    .{ .name = "Disks (GParted)", .icon = "disks", .exec = "zoo /usr/bin/zmount gparted" },
};

const picker = struct {
    var w: m.Widget = .{};
    var hov: i32 = -1;
    const pw = 320;
    const head = 46;

    fn count() usize {
        return builtins.len + apps.count;
    }
    fn visible() bool {
        return w.visible();
    }
    fn hide() void {
        w.hide();
    }
    fn open() void {
        apps.scan();
        hov = -1;
        drawIt();
    }
    fn rowsShown() usize {
        const max: usize = @intCast(@max(4, @divTrunc(m.S.screen_h - 200, mrow)));
        return @min(count(), max);
    }
    fn nameOf(i: usize) []const u8 {
        return if (i < builtins.len) builtins[i].name else apps.name(&apps.list[i - builtins.len]);
    }
    fn drawIt() void {
        const n = rowsShown();
        const h: i32 = head + @as(i32, @intCast(n)) * mrow + 12;
        const pb = m.newPixBuf(pw, h) catch return;
        pb.canvas.roundRect(0, 0, pw, h, 14, gfx.rgba(24, 26, 34, 240));
        m.font.big.draw(&pb.canvas, 18, 14, "Add a shortcut", m.text_col);
        m.font.small.draw(&pb.canvas, pw - 28, 16, "x", m.dim_col);
        for (0..n) |i| {
            const ry: i32 = head + @as(i32, @intCast(i)) * mrow;
            if (hov == @as(i32, @intCast(i))) pb.canvas.roundRect(8, ry + 1, pw - 16, mrow - 2, 7, gfx.rgba(255, 255, 255, 45));
            m.font.small.draw(&pb.canvas, 22, ry + @divTrunc(mrow - m.font.small.h, 2), nameOf(i), m.text_col);
        }
        w.show(m.S.ui_tree, pb, @divTrunc(m.S.screen_w - pw, 2), @max(20, @divTrunc(m.S.screen_h - h, 2) - 40));
    }
    fn rowAt(y: f64) i32 {
        const r: i32 = @intFromFloat(@floor((y - @as(f64, @floatFromInt(w.y + head))) / mrow));
        return if (r >= 0 and r < @as(i32, @intCast(rowsShown()))) r else -1;
    }
    fn click(x: f64, y: f64) bool {
        if (!w.visible()) return false;
        if (!w.hit(x, y)) {
            hide();
            return true;
        }
        const r = rowAt(y);
        if (r < 0) {
            if (y < @as(f64, @floatFromInt(w.y + head))) hide(); // header / close
            return true;
        }
        const i: usize = @intCast(r);
        var nb: [160]u8 = undefined;
        var eb: [256]u8 = undefined;
        var ib: [160]u8 = undefined;
        var name: []const u8 = undefined;
        var exec: []const u8 = undefined;
        var icon: []const u8 = undefined;
        if (i < builtins.len) {
            name = builtins[i].name;
            exec = builtins[i].exec;
            icon = builtins[i].icon;
        } else {
            const a = &apps.list[i - builtins.len];
            name = apps.name(a);
            var fb: [128]u8 = undefined;
            const fid = apps.flatpakId(a, &fb);
            var rb: [300]u8 = undefined;
            const local = apps.localPath(a);
            exec = if (local.len > 0)
                (std.fmt.bufPrint(&eb, "/usr/bin/zdesk --open-app '{s}'", .{local}) catch return true)
            else if (@import("addons.zig").runnerFor(fid, &rb)) |cmd|
                (std.fmt.bufPrint(&eb, "{s}", .{cmd}) catch return true)
            else
                (std.fmt.bufPrint(&eb, "/usr/bin/zstore --run {s}", .{fid}) catch return true);
            icon = std.fmt.bufPrint(&ib, "flatpak:{s}", .{apps.id(a)}) catch "";
        }
        const fname = uniqueName(name, ".desktop", &nb);
        var db: [256]u8 = undefined;
        var pb: [512]u8 = undefined;
        const p = std.fmt.bufPrint(&pb, "{s}/{s}", .{ deskDir(&db), fname }) catch return true;
        writeShortcut(p, name, exec, icon) catch {};
        hide();
        refresh();
        return true;
    }
    fn hoverAt(x: f64, y: f64) void {
        const r = if (w.hit(x, y)) rowAt(y) else -1;
        if (r != hov) {
            hov = r;
            drawIt();
        }
    }
};

// ------------------------------------------------------------------ input from main

/// Clicks on the desktop's own popups (menus, rename/properties box, shortcut picker).
pub fn clickOverlay(x: f64, y: f64, button: u32) bool {
    if (dialogClick(x, y)) return true;
    if (picker.click(x, y)) return true;
    if (sub.w.hit(x, y)) {
        const i = entryAt(&sub, y);
        if (i >= 0) runCmd(sub.entries[@intCast(i)].cmd);
        return true;
    }
    if (menu.w.hit(x, y)) {
        const i = entryAt(&menu, y);
        if (i >= 0) {
            const e = menu.entries[@intCast(i)];
            if (hasSub(e.cmd) != null) openSub(i) else runCmd(e.cmd);
        }
        return true;
    }
    if (menu.w.visible()) {
        closeMenus();
        // a right click elsewhere reopens a menu there
        if (button != c.BTN_RIGHT) return true;
    }
    return false;
}

/// Clicks on desktop icons (select, double-click to open, right-click menu).
pub fn clickIcon(x: f64, y: f64, button: u32) bool {
    const i = itemAt(x, y);
    if (i < 0) {
        if (sel_i >= 0) {
            sel_i = -1;
            draw();
        }
        return false;
    }
    if (button != c.BTN_RIGHT) m.closePopupsPublic();
    const now = std.time.milliTimestamp();
    if (button == c.BTN_LEFT and sel_i == i and now - last_click < 500) {
        sel_i = -1;
        draw();
        openItem(@intCast(i));
    } else {
        sel_i = i;
        last_click = now;
        draw();
        if (button == c.BTN_RIGHT) {
            const es: []const Entry = switch (items[@intCast(i)].kind) {
                .computer => &computer_menu,
                .trash => &trash_menu,
                else => &file_menu,
            };
            openMenu(es, @intFromFloat(x), @intFromFloat(y));
            target = i;
        }
    }
    return true;
}

/// Right-click on the bare desktop.
pub fn clickBare(x: f64, y: f64) void {
    target = -1;
    openMenu(&desk_menu, @intFromFloat(x), @intFromFloat(y));
}

pub fn hover(x: f64, y: f64) void {
    if (picker.visible()) picker.hoverAt(x, y);
    if (sub.w.visible()) {
        const h = if (sub.w.hit(x, y)) entryAt(&sub, y) else -1;
        if (h != sub.hover) {
            sub.hover = h;
            drawMenu(&sub, sub.w.x, sub.w.y);
        }
    }
    if (menu.w.visible()) {
        const h = if (menu.w.hit(x, y)) entryAt(&menu, y) else -1;
        if (h != menu.hover) {
            menu.hover = h;
            if (h >= 0) {
                if (hasSub(menu.entries[@intCast(h)].cmd) != null) {
                    if (sub_parent != h) openSub(h);
                } else if (sub.w.visible()) closeSub();
            }
            drawMenu(&menu, menu.w.x, menu.w.y);
        }
    }
    const dh = if (menusOpen()) hover_i else itemAt(x, y);
    if (dh != hover_i) {
        hover_i = dh;
        draw();
    }
}

// ------------------------------------------------------------------ live updates

var ino_fd: i32 = -1;

fn onInotify(fd: c_int, _: u32, _: ?*anyopaque) callconv(.c) c_int {
    var buf: [4096]u8 align(@alignOf(std.os.linux.inotify_event)) = undefined;
    while (true) {
        const n = std.posix.read(fd, &buf) catch break;
        if (n == 0) break;
    }
    if (mode == .none) refresh();
    return 0;
}

fn onSignal(_: c_int, _: ?*anyopaque) callconv(.c) c_int {
    reload();
    return 0;
}

/// Settings changed: re-read the config, wallpaper, icons; run a queued command.
pub fn reload() void {
    loadConfig();
    power.reload();
    m.drawWallpaperPublic();
    refresh();
    m.drawStatus();
    // commands from the Settings app: /run/zigos/zdesk-cmd (wifi | bluetooth | drivers | quit)
    var b: [64]u8 = undefined;
    const f = std.fs.openFileAbsolute("/run/zigos/zdesk-cmd", .{}) catch return;
    const n = f.readAll(&b) catch 0;
    f.close();
    std.fs.deleteFileAbsolute("/run/zigos/zdesk-cmd") catch {};
    const cmd = std.mem.trim(u8, b[0..n], " \n");
    if (std.mem.eql(u8, cmd, "wifi")) m.runPublic(.wifi);
    if (std.mem.eql(u8, cmd, "bluetooth")) m.runPublic(.bluetooth);
    if (std.mem.eql(u8, cmd, "drivers")) m.runPublic(.drivers);
    if (std.mem.eql(u8, cmd, "resolution")) m.applyResolution();
    if (std.mem.eql(u8, cmd, "quit")) c.wl_display_terminate(m.S.display); // zigos-desktop --switch
}

pub fn init() void {
    loadConfig();
    scan();
    const loop = c.wl_display_get_event_loop(m.S.display);
    _ = c.wl_event_loop_add_signal(loop, std.posix.SIG.USR1, onSignal, null);
    // pid file so the Settings app can signal us
    std.fs.cwd().makePath("/run/zigos") catch {};
    if (std.fs.createFileAbsolute("/run/zigos/zdesk.pid", .{})) |f| {
        defer f.close();
        var pb: [16]u8 = undefined;
        f.writeAll(std.fmt.bufPrint(&pb, "{d}\n", .{std.os.linux.getpid()}) catch "") catch {};
    } else |_| {}
    const fd = std.posix.inotify_init1(std.os.linux.IN.NONBLOCK | std.os.linux.IN.CLOEXEC) catch return;
    var db: [256]u8 = undefined;
    const dpath = deskDir(&db);
    _ = std.posix.inotify_add_watch(fd, dpath, std.os.linux.IN.CREATE | std.os.linux.IN.DELETE | std.os.linux.IN.MOVED_FROM | std.os.linux.IN.MOVED_TO | std.os.linux.IN.CLOSE_WRITE) catch {
        std.posix.close(fd);
        return;
    };
    ino_fd = fd;
    _ = c.wl_event_loop_add_fd(loop, fd, c.WL_EVENT_READABLE, onInotify, null);
}
