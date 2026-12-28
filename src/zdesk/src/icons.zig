//! App icons for the dock (open windows of other apps), desktop shortcuts and the "Your apps"
//! panel: app id -> .desktop file -> Icon= -> PNG/SVG in the icon themes, loaded and scaled
//! with gdk-pixbuf (its SVG loader comes with the system). Results are cached per id and size;
//! when nothing is found the caller draws its lettered tile.
const std = @import("std");
const gfx = @import("gfx.zig");

extern fn gdk_pixbuf_new_from_file_at_scale(path: [*:0]const u8, w: c_int, h: c_int, keep_aspect: c_int, err: ?*?*anyopaque) ?*anyopaque;
extern fn gdk_pixbuf_get_pixels(p: *anyopaque) [*]u8;
extern fn gdk_pixbuf_get_rowstride(p: *anyopaque) c_int;
extern fn gdk_pixbuf_get_n_channels(p: *anyopaque) c_int;
extern fn gdk_pixbuf_get_width(p: *anyopaque) c_int;
extern fn gdk_pixbuf_get_height(p: *anyopaque) c_int;
extern fn g_object_unref(p: *anyopaque) void;

const Entry = struct {
    key: [96]u8 = undefined,
    key_len: usize = 0,
    size: i32 = 0,
    w: i32 = 0,
    h: i32 = 0,
    px: ?[]u8 = null, // RGBA, straight alpha; null = no icon found
};

var cache: [48]Entry = [_]Entry{.{}} ** 48;
var next_slot: usize = 0;
const alloc = std.heap.c_allocator;

fn home() []const u8 {
    return std.posix.getenv("HOME") orelse "/root";
}

fn exists(p: []const u8) bool {
    std.fs.accessAbsolute(p, .{}) catch return false;
    return true;
}

/// Icon= of a desktop file (first [Desktop Entry] one).
fn iconFromDesktop(path: []const u8, out: []u8) ?[]const u8 {
    const f = std.fs.openFileAbsolute(path, .{}) catch return null;
    defer f.close();
    var b: [8192]u8 = undefined;
    const n = f.readAll(&b) catch return null;
    var it = std.mem.splitScalar(u8, b[0..n], '\n');
    var in_main = false;
    while (it.next()) |raw| {
        const l = std.mem.trim(u8, raw, " \r\t");
        if (l.len > 0 and l[0] == '[') in_main = std.mem.eql(u8, l, "[Desktop Entry]");
        if (!in_main or !std.mem.startsWith(u8, l, "Icon=")) continue;
        const v = std.mem.trim(u8, l[5..], " ");
        if (v.len == 0 or v.len > out.len) return null;
        @memcpy(out[0..v.len], v);
        return out[0..v.len];
    }
    return null;
}

fn appDirs(buf: *[6][160]u8) [6][]const u8 {
    var r: [6][]const u8 = undefined;
    r[0] = "/usr/share/applications";
    r[1] = "/var/lib/flatpak/exports/share/applications";
    r[2] = std.fmt.bufPrint(&buf[2], "{s}/.local/share/flatpak/exports/share/applications", .{home()}) catch "";
    r[3] = std.fmt.bufPrint(&buf[3], "{s}/.local/share/applications", .{home()}) catch "";
    r[4] = "/opt/zigos-games/share/applications";
    r[5] = "/usr/local/share/applications";
    return r;
}

/// The icon name (or path) for an app id or flatpak id.
fn iconName(id: []const u8, out: []u8) []const u8 {
    var db: [6][160]u8 = undefined;
    const dirs = appDirs(&db);
    // exact <id>.desktop
    for (dirs) |d| {
        if (d.len == 0) continue;
        var pb: [320]u8 = undefined;
        const p = std.fmt.bufPrint(&pb, "{s}/{s}.desktop", .{ d, id }) catch continue;
        if (iconFromDesktop(p, out)) |n| return n;
    }
    // a desktop file whose name contains the id (org.foo.Bar for "bar"), any case
    for (dirs) |d| {
        if (d.len == 0) continue;
        var dir = std.fs.openDirAbsolute(d, .{ .iterate = true }) catch continue;
        defer dir.close();
        var it = dir.iterate();
        while (it.next() catch null) |e| {
            if (!std.mem.endsWith(u8, e.name, ".desktop")) continue;
            if (std.ascii.indexOfIgnoreCase(e.name, id) == null) continue;
            var pb: [320]u8 = undefined;
            const p = std.fmt.bufPrint(&pb, "{s}/{s}", .{ d, e.name }) catch continue;
            if (iconFromDesktop(p, out)) |n| return n;
        }
    }
    const n = @min(id.len, out.len);
    @memcpy(out[0..n], id[0..n]);
    return out[0..n];
}

fn findIconFile(name: []const u8, out: []u8) ?[:0]const u8 {
    if (name.len > 0 and name[0] == '/') {
        if (!exists(name)) return null;
        return std.fmt.bufPrintZ(out, "{s}", .{name}) catch null;
    }
    var rb: [160]u8 = undefined;
    var lb: [160]u8 = undefined;
    const roots = [_][]const u8{
        "/usr/share/icons",
        "/var/lib/flatpak/exports/share/icons",
        std.fmt.bufPrint(&rb, "{s}/.local/share/flatpak/exports/share/icons", .{home()}) catch "",
        std.fmt.bufPrint(&lb, "{s}/.local/share/icons", .{home()}) catch "",
        "/usr/local/share/icons",
    };
    const themes = [_][]const u8{ "Yaru", "hicolor", "Adwaita" };
    const sizes = [_][]const u8{ "scalable", "256x256", "128x128", "96x96", "64x64", "48x48", "512x512", "32x32", "256x256@2x", "48x48@2x" };
    const cats = [_][]const u8{ "apps", "devices", "places", "mimetypes", "categories", "status", "legacy" };
    const exts = [_][]const u8{ ".svg", ".png" };
    for (roots) |r| {
        if (r.len == 0) continue;
        for (themes) |t| for (sizes) |sz| for (cats) |cat| for (exts) |x| {
            const p = std.fmt.bufPrintZ(out, "{s}/{s}/{s}/{s}/{s}{s}", .{ r, t, sz, cat, name, x }) catch continue;
            if (exists(p)) return p;
        };
    }
    for ([_][]const u8{ ".png", ".svg", ".xpm" }) |x| {
        const p = std.fmt.bufPrintZ(out, "/usr/share/pixmaps/{s}{s}", .{ name, x }) catch continue;
        if (exists(p)) return p;
    }
    return null;
}

fn load(e: *Entry, id: []const u8, size: i32) void {
    var nb: [256]u8 = undefined;
    const name = iconName(id, &nb);
    var pb: [512]u8 = undefined;
    const path = findIconFile(name, &pb) orelse return;
    const pix = gdk_pixbuf_new_from_file_at_scale(path.ptr, size, size, 1, null) orelse return;
    defer g_object_unref(pix);
    const w = gdk_pixbuf_get_width(pix);
    const h = gdk_pixbuf_get_height(pix);
    const nch = gdk_pixbuf_get_n_channels(pix);
    const stride: usize = @intCast(gdk_pixbuf_get_rowstride(pix));
    const src = gdk_pixbuf_get_pixels(pix);
    const buf = alloc.alloc(u8, @intCast(w * h * 4)) catch return;
    var y: usize = 0;
    while (y < h) : (y += 1) {
        var x: usize = 0;
        while (x < w) : (x += 1) {
            const s = y * stride + x * @as(usize, @intCast(nch));
            const d = (y * @as(usize, @intCast(w)) + x) * 4;
            buf[d] = src[s];
            buf[d + 1] = src[s + 1];
            buf[d + 2] = src[s + 2];
            buf[d + 3] = if (nch == 4) src[s + 3] else 255;
        }
    }
    e.px = buf;
    e.w = w;
    e.h = h;
}

fn lookup(id: []const u8, size: i32) *Entry {
    for (&cache) |*e| if (e.size == size and e.key_len == id.len and std.mem.eql(u8, e.key[0..e.key_len], id)) return e;
    const e = &cache[next_slot];
    next_slot = (next_slot + 1) % cache.len;
    if (e.px) |p| alloc.free(p);
    e.* = .{};
    const n = @min(id.len, e.key.len);
    @memcpy(e.key[0..n], id[0..n]);
    e.key_len = n;
    e.size = size;
    if (id.len > 0) load(e, id, size);
    return e;
}

/// Draw the icon of app `id` into a size x size box. False when there is none.
pub fn draw(cv: *gfx.Canvas, id: []const u8, x: i32, y: i32, size: i32) bool {
    const e = lookup(id, size);
    const px = e.px orelse return false;
    const ox = x + @divTrunc(size - e.w, 2);
    const oy = y + @divTrunc(size - e.h, 2);
    var yy: i32 = 0;
    while (yy < e.h) : (yy += 1) {
        var xx: i32 = 0;
        while (xx < e.w) : (xx += 1) {
            const o: usize = @intCast((yy * e.w + xx) * 4);
            const a = px[o + 3];
            if (a == 0) continue;
            cv.blend(ox + xx, oy + yy, gfx.rgba(px[o], px[o + 1], px[o + 2], 255), a);
        }
    }
    return true;
}

/// Forget cached results (new apps installed, icon theme changed).
pub fn reset() void {
    for (&cache) |*e| {
        if (e.px) |p| alloc.free(p);
        e.* = .{};
    }
}
