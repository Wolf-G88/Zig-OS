//! zfiles: the Zig OS file manager. Zig + GTK3 (the same GTK Firefox already brings),
//! Wayland only. Built for a non-technical user: pictures, documents, USB sticks.
//!
//!   zfiles [FOLDER|FILE]      open a folder (default: home), or open a file/picture
//!   zoo-ask [--password] TEXT  (argv[0] = zoo-ask, or `zfiles ask ...`) yes/no or password prompt
//!                              for the zoo admin command; exit 0 = yes, 1 = no/cancel
//!
//! Drives are found and mounted through the `zmount` helper (static Zig, never touches
//! the internal eMMC). Thumbnails are made on a worker thread and cached in
//! ~/.cache/zfiles/thumbs. Delete moves to the Trash; the Trash can restore.
const std = @import("std");
pub const c = @cImport({
    @cInclude("gtk/gtk.h");
    @cInclude("glib-unix.h");
    @cInclude("glib/gstdio.h");
});

const alloc = std.heap.c_allocator;

// GdkEvent is a union that translate-c can't size (GdkEventKey has bitfields), so
// these take events as opaque pointers.
extern fn gdk_event_get_keyval(ev: ?*const anyopaque, kv: *c.guint) c.gboolean;
extern fn gdk_event_get_state(ev: ?*const anyopaque, st: *c.GdkModifierType) c.gboolean;
extern fn gtk_menu_popup_at_pointer(menu: ?*anyopaque, ev: ?*const anyopaque) void;
extern fn gtk_widget_event(w: ?*anyopaque, ev: ?*const anyopaque) c.gboolean;
extern fn gtk_get_current_event() ?*anyopaque;
extern fn gdk_event_free(ev: ?*anyopaque) void;
extern fn gtk_menu_popup_at_widget(menu: ?*anyopaque, w: ?*anyopaque, wa: c.GdkGravity, ma: c.GdkGravity, ev: ?*const anyopaque) void;

// ---------------------------------------------------------------- GLib/GTK helpers

const G_TYPE_BOOLEAN: c.GType = 5 << 2;
const G_TYPE_INT: c.GType = 6 << 2;
const G_TYPE_INT64: c.GType = 10 << 2;
const G_TYPE_STRING: c.GType = 16 << 2;

fn sig(obj: anytype, name: [*:0]const u8, cb: anytype, data: ?*anyopaque) void {
    _ = c.g_signal_connect_data(@ptrCast(obj), name, @ptrCast(cb), data, null, 0);
}

fn W(x: anytype) *c.GtkWidget {
    return @ptrCast(@alignCast(x));
}
fn C(x: anytype) *c.GtkContainer {
    return @ptrCast(@alignCast(x));
}
fn B(x: anytype) *c.GtkBox {
    return @ptrCast(@alignCast(x));
}

fn label(text: [*:0]const u8) *c.GtkWidget {
    return c.gtk_label_new(text).?;
}

fn addClass(w: *c.GtkWidget, cls: [*:0]const u8) void {
    c.gtk_style_context_add_class(c.gtk_widget_get_style_context(w), cls);
}

fn dupZ(s: []const u8) [:0]u8 {
    return alloc.dupeZ(u8, s) catch @panic("oom");
}

fn fmtZ(comptime f: []const u8, args: anytype) [:0]u8 {
    return std.fmt.allocPrintSentinel(alloc, f, args, 0) catch @panic("oom");
}

fn joinZ(a: []const u8, b: []const u8) [:0]u8 {
    if (std.mem.eql(u8, a, "/")) return fmtZ("/{s}", .{b});
    return fmtZ("{s}/{s}", .{ a, b });
}

fn span(p: ?[*:0]const u8) []const u8 {
    return if (p) |s| std.mem.span(s) else "";
}

fn baseName(p: []const u8) []const u8 {
    const t = std.mem.trimRight(u8, p, "/");
    if (t.len == 0) return "/";
    return if (std.mem.lastIndexOfScalar(u8, t, '/')) |i| t[i + 1 ..] else t;
}

fn dirName(p: []const u8) []const u8 {
    const t = std.mem.trimRight(u8, p, "/");
    const i = std.mem.lastIndexOfScalar(u8, t, '/') orelse return "/";
    return if (i == 0) "/" else t[0..i];
}

fn isUnder(path: []const u8, dir: []const u8) bool {
    if (std.mem.eql(u8, path, dir)) return true;
    if (std.mem.eql(u8, dir, "/")) return true;
    return std.mem.startsWith(u8, path, dir) and path.len > dir.len and path[dir.len] == '/';
}

fn extLower(name: []const u8, buf: []u8) []const u8 {
    const dot = std.mem.lastIndexOfScalar(u8, name, '.') orelse return "";
    if (dot == 0) return "";
    const e = name[dot + 1 ..];
    if (e.len > buf.len) return "";
    return std.ascii.lowerString(buf[0..e.len], e);
}

fn humanSize(bytes: u64, buf: []u8) []const u8 {
    const b: f64 = @floatFromInt(bytes);
    if (bytes < 1000) return std.fmt.bufPrint(buf, "{d} bytes", .{bytes}) catch "";
    if (bytes < 1_000_000) return std.fmt.bufPrint(buf, "{d:.0} KB", .{b / 1e3}) catch "";
    if (bytes < 1_000_000_000) return std.fmt.bufPrint(buf, "{d:.1} MB", .{b / 1e6}) catch "";
    return std.fmt.bufPrint(buf, "{d:.1} GB", .{b / 1e9}) catch "";
}

// ---------------------------------------------------------------- state

const COL_ICON = 0;
const COL_NAME = 1;
const COL_PATH = 2;
const COL_ISDIR = 3;
const COL_SIZE = 4;
const COL_MTIME = 5;
const COL_KIND = 6;

const Kind = enum(c_int) { dir = 0, image = 1, other = 2 };
const SortMode = enum { name, date, size };

var window: *c.GtkWidget = undefined;
var header: *c.GtkWidget = undefined;
var store: *c.GtkListStore = undefined;
var filter_model: *c.GtkTreeModel = undefined;
var iconview: *c.GtkIconView = undefined;
var sidebar: *c.GtkListBox = undefined;
var status_label: *c.GtkWidget = undefined;
var free_label: *c.GtkWidget = undefined;
var progress_box: *c.GtkWidget = undefined;
var progress_bar: *c.GtkWidget = undefined;
var search_entry: *c.GtkWidget = undefined;
var back_btn: *c.GtkWidget = undefined;
var up_btn: *c.GtkWidget = undefined;
var empty_label: *c.GtkWidget = undefined;
var view_stack: *c.GtkWidget = undefined;
var trash_bar: *c.GtkWidget = undefined;
var computer_bar: *c.GtkWidget = undefined;
var computer_eject_box: *c.GtkWidget = undefined;
var computer_hint: *c.GtkWidget = undefined;
var home_big: *c.GdkPixbuf = undefined;
var computer_small: *c.GdkPixbuf = undefined;

var cwd: [:0]u8 = undefined;
var home: [:0]u8 = undefined;
var trash_files: [:0]u8 = undefined;
var trash_info: [:0]u8 = undefined;
var history: std.ArrayList([:0]u8) = .empty;
var show_hidden = false;
var sort_mode: SortMode = .name;
var clipboard: std.ArrayList([:0]u8) = .empty;
var clip_cut = false;
/// zfiles --paste-into DIR (desktop Paste): the window closes itself when the copy is done
var paste_only = false;
/// zfiles --open FILE (desktop double-click): no Files window, just the file's app
var open_only = false;
var monitor: ?*c.GFileMonitor = null;
var refresh_pending: c.guint = 0;
var search_text: [:0]u8 = undefined;
var zmount_path: ?[:0]u8 = null;

var image_exts: std.StringHashMap(void) = undefined;

const COMPUTER = "computer:";
fn inComputer() bool {
    return std.mem.eql(u8, cwd, COMPUTER);
}

fn inTrash() bool {
    return isUnder(cwd, trash_files);
}

// ---------------------------------------------------------------- icons (drawn with cairo)

const Rgb = struct { r: f64, g: f64, b: f64 };
fn rgb(hex: u24) Rgb {
    return .{
        .r = @as(f64, @floatFromInt((hex >> 16) & 0xff)) / 255.0,
        .g = @as(f64, @floatFromInt((hex >> 8) & 0xff)) / 255.0,
        .b = @as(f64, @floatFromInt(hex & 0xff)) / 255.0,
    };
}

fn roundRect(cr: *c.cairo_t, x: f64, y: f64, w: f64, h: f64, r: f64) void {
    c.cairo_new_sub_path(cr);
    c.cairo_arc(cr, x + w - r, y + r, r, -std.math.pi / 2.0, 0);
    c.cairo_arc(cr, x + w - r, y + h - r, r, 0, std.math.pi / 2.0);
    c.cairo_arc(cr, x + r, y + h - r, r, std.math.pi / 2.0, std.math.pi);
    c.cairo_arc(cr, x + r, y + r, r, std.math.pi, 3.0 * std.math.pi / 2.0);
    c.cairo_close_path(cr);
}

fn setRgb(cr: *c.cairo_t, col: Rgb, shade: f64) void {
    c.cairo_set_source_rgb(cr, @min(1.0, col.r * shade), @min(1.0, col.g * shade), @min(1.0, col.b * shade));
}

fn surfaceToPixbuf(s: *c.cairo_surface_t, size: c_int) *c.GdkPixbuf {
    c.cairo_surface_flush(s);
    const pb = c.gdk_pixbuf_get_from_surface(s, 0, 0, size, size).?;
    c.cairo_surface_destroy(s);
    return pb;
}

fn drawFolder(size: c_int, col: Rgb) *c.GdkPixbuf {
    const s = c.cairo_image_surface_create(c.CAIRO_FORMAT_ARGB32, size, size).?;
    const cr = c.cairo_create(s).?;
    const f: f64 = @floatFromInt(size);
    // tab
    setRgb(cr, col, 0.8);
    roundRect(cr, f * 0.08, f * 0.16, f * 0.38, f * 0.2, f * 0.04);
    c.cairo_fill(cr);
    // back
    setRgb(cr, col, 0.85);
    roundRect(cr, f * 0.08, f * 0.22, f * 0.84, f * 0.62, f * 0.06);
    c.cairo_fill(cr);
    // front
    setRgb(cr, col, 1.0);
    roundRect(cr, f * 0.08, f * 0.32, f * 0.84, f * 0.52, f * 0.06);
    c.cairo_fill(cr);
    c.cairo_destroy(cr);
    return surfaceToPixbuf(s, size);
}

fn drawFile(size: c_int, col: Rgb, ext: []const u8) *c.GdkPixbuf {
    const s = c.cairo_image_surface_create(c.CAIRO_FORMAT_ARGB32, size, size).?;
    const cr = c.cairo_create(s).?;
    const f: f64 = @floatFromInt(size);
    const x0 = f * 0.2;
    const x1 = f * 0.8;
    const y0 = f * 0.08;
    const y1 = f * 0.92;
    const fold = f * 0.18;
    // page
    c.cairo_move_to(cr, x0, y0);
    c.cairo_line_to(cr, x1 - fold, y0);
    c.cairo_line_to(cr, x1, y0 + fold);
    c.cairo_line_to(cr, x1, y1);
    c.cairo_line_to(cr, x0, y1);
    c.cairo_close_path(cr);
    c.cairo_set_source_rgb(cr, 0.98, 0.98, 0.98);
    c.cairo_fill_preserve(cr);
    c.cairo_set_source_rgb(cr, 0.70, 0.72, 0.75);
    c.cairo_set_line_width(cr, @max(1.0, f / 48.0));
    c.cairo_stroke(cr);
    // fold
    c.cairo_move_to(cr, x1 - fold, y0);
    c.cairo_line_to(cr, x1 - fold, y0 + fold);
    c.cairo_line_to(cr, x1, y0 + fold);
    c.cairo_close_path(cr);
    c.cairo_set_source_rgb(cr, 0.85, 0.86, 0.88);
    c.cairo_fill_preserve(cr);
    c.cairo_set_source_rgb(cr, 0.70, 0.72, 0.75);
    c.cairo_stroke(cr);
    // text lines
    c.cairo_set_source_rgb(cr, 0.82, 0.83, 0.85);
    var y = y0 + fold + f * 0.06;
    while (y < f * 0.55) : (y += f * 0.07) {
        c.cairo_rectangle(cr, x0 + f * 0.08, y, (x1 - x0) - f * 0.16, f * 0.025);
        c.cairo_fill(cr);
    }
    // colored band with the file type
    if (ext.len > 0) {
        setRgb(cr, col, 1.0);
        roundRect(cr, f * 0.12, f * 0.6, f * 0.76, f * 0.22, f * 0.04);
        c.cairo_fill(cr);
        var eb: [8]u8 = undefined;
        const n = @min(ext.len, 5);
        const up = std.ascii.upperString(eb[0..n], ext[0..n]);
        eb[n] = 0;
        _ = up;
        c.cairo_select_font_face(cr, "DejaVu Sans", c.CAIRO_FONT_SLANT_NORMAL, c.CAIRO_FONT_WEIGHT_BOLD);
        c.cairo_set_font_size(cr, if (n <= 3) f * 0.15 else f * 0.12);
        var ext_t: c.cairo_text_extents_t = undefined;
        c.cairo_text_extents(cr, @ptrCast(&eb), &ext_t);
        c.cairo_move_to(cr, f * 0.5 - ext_t.width / 2.0 - ext_t.x_bearing, f * 0.71 - ext_t.height / 2.0 - ext_t.y_bearing);
        c.cairo_set_source_rgb(cr, 1, 1, 1);
        c.cairo_show_text(cr, @ptrCast(&eb));
    }
    c.cairo_destroy(cr);
    return surfaceToPixbuf(s, size);
}

fn drawDrive(size: c_int, kind: []const u8) *c.GdkPixbuf {
    const s = c.cairo_image_surface_create(c.CAIRO_FORMAT_ARGB32, size, size).?;
    const cr = c.cairo_create(s).?;
    const f: f64 = @floatFromInt(size);
    if (std.mem.eql(u8, kind, "sd")) {
        // SD card: notched corner
        c.cairo_move_to(cr, f * 0.25, f * 0.1);
        c.cairo_line_to(cr, f * 0.65, f * 0.1);
        c.cairo_line_to(cr, f * 0.8, f * 0.25);
        c.cairo_line_to(cr, f * 0.8, f * 0.9);
        c.cairo_line_to(cr, f * 0.25, f * 0.9);
        c.cairo_close_path(cr);
        setRgb(cr, rgb(0x3d6fb6), 1.0);
        c.cairo_fill(cr);
        c.cairo_set_source_rgb(cr, 0.95, 0.8, 0.3);
        var x = f * 0.32;
        while (x < f * 0.7) : (x += f * 0.1) {
            c.cairo_rectangle(cr, x, f * 0.14, f * 0.05, f * 0.14);
            c.cairo_fill(cr);
        }
    } else if (std.mem.eql(u8, kind, "cd")) {
        // disc
        c.cairo_set_source_rgb(cr, 0.78, 0.8, 0.85);
        c.cairo_arc(cr, f * 0.5, f * 0.5, f * 0.42, 0, 2 * std.math.pi);
        c.cairo_fill(cr);
        setRgb(cr, rgb(0x6b7280), 1.0);
        c.cairo_arc(cr, f * 0.5, f * 0.5, f * 0.12, 0, 2 * std.math.pi);
        c.cairo_fill(cr);
    } else if (std.mem.eql(u8, kind, "usb")) {
        // USB stick: plug + body
        c.cairo_set_source_rgb(cr, 0.75, 0.77, 0.8);
        c.cairo_rectangle(cr, f * 0.35, f * 0.06, f * 0.3, f * 0.24);
        c.cairo_fill(cr);
        setRgb(cr, rgb(0x2f8f5b), 1.0);
        roundRect(cr, f * 0.25, f * 0.28, f * 0.5, f * 0.64, f * 0.08);
        c.cairo_fill(cr);
    } else {
        setRgb(cr, rgb(0x6b7280), 1.0);
        roundRect(cr, f * 0.1, f * 0.25, f * 0.8, f * 0.5, f * 0.08);
        c.cairo_fill(cr);
        c.cairo_set_source_rgb(cr, 0.4, 0.9, 0.5);
        c.cairo_arc(cr, f * 0.75, f * 0.6, f * 0.05, 0, 2 * std.math.pi);
        c.cairo_fill(cr);
    }
    c.cairo_destroy(cr);
    return surfaceToPixbuf(s, size);
}

fn drawTrash(size: c_int) *c.GdkPixbuf {
    const s = c.cairo_image_surface_create(c.CAIRO_FORMAT_ARGB32, size, size).?;
    const cr = c.cairo_create(s).?;
    const f: f64 = @floatFromInt(size);
    c.cairo_set_source_rgb(cr, 0.45, 0.48, 0.52);
    c.cairo_rectangle(cr, f * 0.15, f * 0.18, f * 0.7, f * 0.1);
    c.cairo_fill(cr);
    c.cairo_rectangle(cr, f * 0.4, f * 0.08, f * 0.2, f * 0.1);
    c.cairo_fill(cr);
    c.cairo_move_to(cr, f * 0.22, f * 0.32);
    c.cairo_line_to(cr, f * 0.78, f * 0.32);
    c.cairo_line_to(cr, f * 0.72, f * 0.92);
    c.cairo_line_to(cr, f * 0.28, f * 0.92);
    c.cairo_close_path(cr);
    c.cairo_fill(cr);
    c.cairo_destroy(cr);
    return surfaceToPixbuf(s, size);
}

const ICON = 96;
var icon_cache: std.StringHashMap(*c.GdkPixbuf) = undefined;

fn typeColor(ext: []const u8) Rgb {
    const groups = .{
        .{ 0xd64541, "pdf" },
        .{ 0x2b6cc4, "doc docx odt rtf" },
        .{ 0x2f8f4e, "xls xlsx ods csv" },
        .{ 0xd9792b, "ppt pptx odp key" },
        .{ 0x8e5bc8, "jpg jpeg png gif bmp webp heic heif tif tiff svg ico" },
        .{ 0xc2417f, "mp3 m4a ogg opus wav flac aac" },
        .{ 0x374151, "mp4 mkv webm avi mov m4v" },
        .{ 0x9a6b3d, "zip tar gz xz zst 7z rar" },
        .{ 0x4b8f8c, "html htm xml json" },
    };
    inline for (groups) |g| {
        var it = std.mem.tokenizeScalar(u8, g[1], ' ');
        while (it.next()) |e| if (std.mem.eql(u8, e, ext)) return rgb(g[0]);
    }
    return rgb(0x7b8794);
}

fn fileIcon(ext: []const u8) *c.GdkPixbuf {
    if (icon_cache.get(ext)) |p| return p;
    const p = drawFile(ICON, typeColor(ext), ext);
    icon_cache.put(alloc.dupe(u8, ext) catch @panic("oom"), p) catch {};
    return p;
}

var folder_icon: *c.GdkPixbuf = undefined;
var folder_small: *c.GdkPixbuf = undefined;
var home_small: *c.GdkPixbuf = undefined;
var trash_small: *c.GdkPixbuf = undefined;

// ---------------------------------------------------------------- thumbnails (worker thread)

const ThumbJob = struct {
    gen: u32,
    path: [:0]u8,
    key: [:0]u8,
    iter: c.GtkTreeIter,
    pixbuf: ?*c.GdkPixbuf = null,
};

var thumb_queue: *c.GAsyncQueue = undefined;
var thumb_gen = std.atomic.Value(u32).init(0);
var thumb_dir: [:0]u8 = undefined;

fn thumbWorker() void {
    while (true) {
        const job: *ThumbJob = @ptrCast(@alignCast(c.g_async_queue_pop(thumb_queue).?));
        if (job.gen != thumb_gen.load(.acquire)) {
            _ = c.g_idle_add(thumbDone, job); // free it on the main thread
            continue;
        }
        const cache = joinZ(thumb_dir, job.key);
        defer alloc.free(cache);
        job.pixbuf = c.gdk_pixbuf_new_from_file(cache.ptr, null);
        if (job.pixbuf == null) {
            if (loadScaled(job.path.ptr, ICON)) |raw| {
                // Phone photos store rotation in EXIF.
                const pb = c.gdk_pixbuf_apply_embedded_orientation(raw) orelse raw;
                if (pb != raw) c.g_object_unref(raw);
                job.pixbuf = pb;
                _ = c.gdk_pixbuf_save(pb, cache.ptr, "png", null, @as(?*anyopaque, null));
            }
        }
        _ = c.g_idle_add(thumbDone, job);
    }
}

/// Load a picture no bigger than `max` px on its longest side (never enlarged).
fn loadScaled(path: [*:0]const u8, max: c_int) ?*c.GdkPixbuf {
    var w: c_int = 0;
    var h: c_int = 0;
    if (c.gdk_pixbuf_get_file_info(path, &w, &h) == null) return null;
    if (w <= max and h <= max) return c.gdk_pixbuf_new_from_file(path, null);
    return c.gdk_pixbuf_new_from_file_at_scale(path, max, max, 1, null);
}

fn thumbDone(data: ?*anyopaque) callconv(.c) c.gboolean {
    const job: *ThumbJob = @ptrCast(@alignCast(data.?));
    if (job.pixbuf) |pb| {
        if (job.gen == thumb_gen.load(.acquire)) {
            c.gtk_list_store_set(store, &job.iter, @as(c_int, COL_ICON), pb, @as(c_int, -1));
        }
        c.g_object_unref(pb);
    }
    alloc.free(job.path);
    alloc.free(job.key);
    alloc.destroy(job);
    return 0;
}

fn queueThumb(path: []const u8, size: u64, mtime: i64, iter: *c.GtkTreeIter) void {
    const keysrc = fmtZ("{s}|{d}|{d}", .{ path, size, mtime });
    defer alloc.free(keysrc);
    const md5 = c.g_compute_checksum_for_string(c.G_CHECKSUM_MD5, keysrc.ptr, -1);
    defer c.g_free(md5);
    const job = alloc.create(ThumbJob) catch return;
    job.* = .{
        .gen = thumb_gen.load(.acquire),
        .path = dupZ(path),
        .key = fmtZ("{s}.png", .{span(md5)}),
        .iter = iter.*,
    };
    c.g_async_queue_push(thumb_queue, job);
}

// ---------------------------------------------------------------- folder listing

const Entry = struct {
    name: [:0]u8,
    is_dir: bool,
    size: u64,
    mtime: i64,
};

fn entryLess(_: void, a: Entry, b: Entry) bool {
    if (a.is_dir != b.is_dir) return a.is_dir;
    switch (sort_mode) {
        .date => if (a.mtime != b.mtime) return a.mtime > b.mtime,
        .size => if (a.size != b.size) return a.size > b.size,
        .name => {},
    }
    return naturalLess(a.name, b.name);
}

/// Case-insensitive, numbers compared by value ("IMG_2" before "IMG_10").
fn naturalLess(a: []const u8, b: []const u8) bool {
    var i: usize = 0;
    var j: usize = 0;
    while (i < a.len and j < b.len) {
        if (std.ascii.isDigit(a[i]) and std.ascii.isDigit(b[j])) {
            var ie = i;
            while (ie < a.len and std.ascii.isDigit(a[ie])) ie += 1;
            var je = j;
            while (je < b.len and std.ascii.isDigit(b[je])) je += 1;
            const an = std.mem.trimLeft(u8, a[i..ie], "0");
            const bn = std.mem.trimLeft(u8, b[j..je], "0");
            if (an.len != bn.len) return an.len < bn.len;
            switch (std.mem.order(u8, an, bn)) {
                .lt => return true,
                .gt => return false,
                .eq => {},
            }
            i = ie;
            j = je;
            continue;
        }
        const ca = std.ascii.toLower(a[i]);
        const cb = std.ascii.toLower(b[j]);
        if (ca != cb) return ca < cb;
        i += 1;
        j += 1;
    }
    return a.len - i < b.len - j;
}

fn kindOf(name: []const u8, is_dir: bool) Kind {
    if (is_dir) return .dir;
    var eb: [16]u8 = undefined;
    const e = extLower(name, &eb);
    if (e.len > 0 and image_exts.contains(e)) return .image;
    return .other;
}

fn displayName(name: []const u8) [:0]u8 {
    // Trash entries keep their original names; everything else is shown as is.
    // Invalid UTF-8 (old FAT sticks) is made safe for GTK.
    const z = dupZ(name);
    defer alloc.free(z);
    const d = c.g_filename_display_name(z.ptr);
    defer c.g_free(d);
    return dupZ(span(d));
}

fn loadFolder() void {
    _ = thumb_gen.fetchAdd(1, .acq_rel);
    c.gtk_icon_view_set_model(iconview, null);
    c.gtk_list_store_clear(store);
    if (inComputer()) return loadComputer();
    c.gtk_widget_hide(computer_bar);

    var entries: std.ArrayList(Entry) = .empty;
    defer {
        for (entries.items) |e| alloc.free(e.name);
        entries.deinit(alloc);
    }
    var err_text: ?[]const u8 = null;
    if (std.fs.openDirAbsolute(cwd, .{ .iterate = true })) |d_| {
        var d = d_;
        defer d.close();
        var it = d.iterate();
        while (it.next() catch null) |e| {
            if (!show_hidden and e.name.len > 0 and e.name[0] == '.') continue;
            var is_dir = e.kind == .directory;
            var size: u64 = 0;
            var mtime: i64 = 0;
            if (d.statFile(e.name)) |st| {
                is_dir = st.kind == .directory;
                size = st.size;
                mtime = @intCast(@divTrunc(st.mtime, std.time.ns_per_s));
            } else |_| {}
            entries.append(alloc, .{ .name = dupZ(e.name), .is_dir = is_dir, .size = size, .mtime = mtime }) catch break;
        }
    } else |e| {
        err_text = switch (e) {
            error.AccessDenied, error.PermissionDenied => "You don't have permission to open this folder.",
            error.FileNotFound => "This folder doesn't exist anymore.",
            else => "This folder can't be opened.",
        };
    }
    std.mem.sort(Entry, entries.items, {}, entryLess);

    for (entries.items) |e| {
        const path = joinZ(cwd, e.name);
        defer alloc.free(path);
        const disp = displayName(e.name);
        defer alloc.free(disp);
        const k = kindOf(e.name, e.is_dir);
        var eb: [16]u8 = undefined;
        const icon = if (e.is_dir) folder_icon else fileIcon(extLower(e.name, &eb));
        var iter: c.GtkTreeIter = undefined;
        c.gtk_list_store_insert_with_values(store, &iter, -1, @as(c_int, COL_ICON), icon, @as(c_int, COL_NAME), disp.ptr, @as(c_int, COL_PATH), path.ptr, @as(c_int, COL_ISDIR), @as(c_int, @intFromBool(e.is_dir)), @as(c_int, COL_SIZE), @as(i64, @intCast(e.size)), @as(c_int, COL_MTIME), e.mtime, @as(c_int, COL_KIND), @as(c_int, @intFromEnum(k)), @as(c_int, -1));
        if (k == .image) queueThumb(path, e.size, e.mtime, &iter);
    }
    c.gtk_icon_view_set_model(iconview, filter_model);

    if (err_text) |t| {
        c.gtk_label_set_text(@ptrCast(empty_label), t.ptr);
        c.gtk_stack_set_visible_child_name(@ptrCast(view_stack), "empty");
    } else if (entries.items.len == 0) {
        c.gtk_label_set_text(@ptrCast(empty_label), if (inTrash()) "The Trash is empty." else "This folder is empty.");
        c.gtk_stack_set_visible_child_name(@ptrCast(view_stack), "empty");
    } else {
        c.gtk_stack_set_visible_child_name(@ptrCast(view_stack), "files");
    }
    updateTitle();
    updateStatus();
    updateFree();
    c.gtk_widget_set_visible(trash_bar, @intFromBool(inTrash()));
    watchFolder();
}

/// "My Computer": the main folders plus every plugged-in drive with its free space.
fn loadComputer() void {
    const add = struct {
        fn row(icon: *c.GdkPixbuf, name: []const u8, path: []const u8) void {
            const n = dupZ(name);
            defer alloc.free(n);
            const p = dupZ(path);
            defer alloc.free(p);
            var iter: c.GtkTreeIter = undefined;
            c.gtk_list_store_insert_with_values(store, &iter, -1, @as(c_int, COL_ICON), icon, @as(c_int, COL_NAME), n.ptr, @as(c_int, COL_PATH), p.ptr, @as(c_int, COL_ISDIR), @as(c_int, 1), @as(c_int, COL_SIZE), @as(i64, 0), @as(c_int, COL_MTIME), @as(i64, 0), @as(c_int, COL_KIND), @as(c_int, @intFromEnum(Kind.dir)), @as(c_int, -1));
        }
    };
    add.row(home_big, "Home", home);
    for ([_][]const u8{ "Documents", "Pictures", "Downloads" }) |d| {
        const p = joinZ(home, d);
        defer alloc.free(p);
        add.row(folder_icon, d, p);
    }
    // the computer's own disk (not on the live USB, where / is in memory)
    if (std.fs.accessAbsolute("/etc/zigos/live", .{})) |_| {} else |_| {
        const icon = drawDrive(ICON, "disk");
        defer c.g_object_unref(icon);
        var fb: [32]u8 = undefined;
        var tb: [32]u8 = undefined;
        const n = fmtZ("Local disk (Zig OS)\n{s} free of {s}", .{ humanSize(freeSpace("/"), &fb), humanSize(totalSpace("/"), &tb) });
        defer alloc.free(n);
        add.row(icon, n, "/");
    }
    // Clear old eject buttons.
    const kids = c.gtk_container_get_children(@ptrCast(computer_eject_box));
    var k = kids;
    while (k) |node| : (k = node.*.next) c.gtk_widget_destroy(@ptrCast(@alignCast(node.*.data.?)));
    c.g_list_free(kids);
    var mounted: usize = 0;
    for (drives.items) |*d| {
        const icon = drawDrive(ICON, d.kind);
        defer c.g_object_unref(icon);
        const title = driveTitle(d);
        defer alloc.free(title);
        var name: [:0]u8 = undefined;
        if (d.mountpoint.len > 0) {
            var hb: [32]u8 = undefined;
            name = if (std.mem.eql(u8, d.kind, "cd")) fmtZ("{s}\ndisc (read-only)", .{title}) else fmtZ("{s}\n{s} free", .{ title, humanSize(freeSpace(d.mountpoint), &hb) });
            mounted += 1;
            const lbl = fmtZ("⏏  {s}", .{title});
            defer alloc.free(lbl);
            const b = c.gtk_button_new_with_label(lbl.ptr).?;
            c.gtk_widget_set_tooltip_text(b, "Safely remove this drive");
            c.g_object_set_data_full(@ptrCast(b), "dev", c.g_strdup(d.dev.ptr), c.g_free);
            sig(b, "clicked", &onEject, null);
            c.gtk_box_pack_start(@ptrCast(computer_eject_box), b, 0, 0, 0);
        } else name = fmtZ("{s}\ndouble-click to open", .{title});
        defer alloc.free(name);
        const path = fmtZ("drive:{s}", .{d.dev});
        defer alloc.free(path);
        add.row(icon, name, path);
    }
    c.gtk_icon_view_set_model(iconview, filter_model);
    c.gtk_stack_set_visible_child_name(@ptrCast(view_stack), "files");
    c.gtk_label_set_text(@ptrCast(computer_hint), if (drives.items.len == 0) "Plug in a USB stick or SD card and it shows up here." else if (mounted > 0) "Safely remove before unplugging:" else "Double-click a drive to open it.");
    c.gtk_widget_show_all(computer_bar);
    c.gtk_widget_hide(trash_bar);
    updateTitle();
    updateStatus();
    c.gtk_label_set_text(@ptrCast(free_label), "");
    watchFolder();
}

fn totalSpace(path: []const u8) u64 {
    const pz = dupZ(path);
    defer alloc.free(pz);
    const f = c.g_file_new_for_path(pz.ptr);
    defer c.g_object_unref(f);
    const info = c.g_file_query_filesystem_info(f, "filesystem::size", null, null) orelse return 0;
    defer c.g_object_unref(info);
    return c.g_file_info_get_attribute_uint64(info, "filesystem::size");
}

fn freeSpace(path: []const u8) u64 {
    const pz = dupZ(path);
    defer alloc.free(pz);
    const f = c.g_file_new_for_path(pz.ptr);
    defer c.g_object_unref(f);
    const info = c.g_file_query_filesystem_info(f, "filesystem::free", null, null) orelse return 0;
    defer c.g_object_unref(info);
    return c.g_file_info_get_attribute_uint64(info, "filesystem::free");
}

fn friendlyTitle(path: []const u8) [:0]u8 {
    if (std.mem.eql(u8, path, COMPUTER)) return dupZ("My Computer");
    if (std.mem.eql(u8, path, home)) return dupZ("Home");
    if (std.mem.eql(u8, path, trash_files)) return dupZ("Trash");
    if (std.mem.eql(u8, path, "/")) return dupZ("Computer");
    return displayName(baseName(path));
}

fn updateTitle() void {
    const t = friendlyTitle(cwd);
    defer alloc.free(t);
    c.gtk_header_bar_set_title(@ptrCast(header), t.ptr);
    // Subtitle: the path, with the home folder shown as "Home".
    const sub = if (inComputer())
        dupZ("Your folders and drives")
    else if (isUnder(cwd, home) and !std.mem.eql(u8, cwd, home))
        fmtZ("Home{s}", .{cwd[home.len..]})
    else
        dupZ(cwd);
    defer alloc.free(sub);
    const disp = displayName(sub);
    defer alloc.free(disp);
    c.gtk_header_bar_set_subtitle(@ptrCast(header), disp.ptr);
    c.gtk_widget_set_sensitive(back_btn, @intFromBool(history.items.len > 0));
    c.gtk_widget_set_sensitive(up_btn, @intFromBool(!std.mem.eql(u8, cwd, "/") and !inComputer()));
    selectSidebarFor(cwd);
}

fn updateFree() void {
    const f = c.g_file_new_for_path(cwd.ptr);
    defer c.g_object_unref(f);
    const info = c.g_file_query_filesystem_info(f, "filesystem::free", null, null) orelse {
        c.gtk_label_set_text(@ptrCast(free_label), "");
        return;
    };
    defer c.g_object_unref(info);
    const free_b = c.g_file_info_get_attribute_uint64(info, "filesystem::free");
    var hb: [32]u8 = undefined;
    const t = fmtZ("{s} free", .{humanSize(free_b, &hb)});
    defer alloc.free(t);
    c.gtk_label_set_text(@ptrCast(free_label), t.ptr);
}

fn onMonitorChanged(_: ?*c.GFileMonitor, _: ?*c.GFile, _: ?*c.GFile, _: c.GFileMonitorEvent, _: ?*anyopaque) callconv(.c) void {
    if (refresh_pending != 0) return;
    refresh_pending = c.g_timeout_add(400, refreshTimeout, null);
}

fn refreshTimeout(_: ?*anyopaque) callconv(.c) c.gboolean {
    refresh_pending = 0;
    if (op_running) return 0; // refreshed at the end of the operation
    refresh();
    return 0;
}

fn watchFolder() void {
    if (monitor) |m| {
        _ = c.g_file_monitor_cancel(m);
        c.g_object_unref(m);
        monitor = null;
    }
    if (inComputer()) return;
    const f = c.g_file_new_for_path(cwd.ptr);
    defer c.g_object_unref(f);
    monitor = c.g_file_monitor_directory(f, c.G_FILE_MONITOR_WATCH_MOVES, null, null);
    if (monitor) |m| sig(m, "changed", &onMonitorChanged, null);
}

/// Reload the folder but keep the selection and scroll position where possible.
fn refresh() void {
    const sel = selectedPaths();
    defer freePaths(sel);
    const adj = c.gtk_scrollable_get_vadjustment(@ptrCast(iconview));
    const pos = c.gtk_adjustment_get_value(adj);
    loadFolder();
    for (sel) |p| selectPath(p);
    c.gtk_adjustment_set_value(adj, pos);
}

fn navigate(path: []const u8, remember: bool) void {
    const new = dupZ(path);
    if (remember and !std.mem.eql(u8, new, cwd)) {
        history.append(alloc, cwd) catch {};
    } else alloc.free(cwd);
    cwd = new;
    c.gtk_entry_set_text(@ptrCast(search_entry), "");
    loadFolder();
    const adj = c.gtk_scrollable_get_vadjustment(@ptrCast(iconview));
    c.gtk_adjustment_set_value(adj, 0);
}

fn goBack() void {
    const prev = history.pop() orelse return;
    defer alloc.free(prev);
    navigate(prev, false);
}

fn goUp() void {
    if (std.mem.eql(u8, cwd, "/") or inComputer()) return;
    const child = dupZ(cwd);
    defer alloc.free(child);
    navigate(dirName(cwd), true);
    selectPath(child);
}

// ---------------------------------------------------------------- selection

fn selectedPaths() [][:0]u8 {
    var list: std.ArrayList([:0]u8) = .empty;
    const sel = c.gtk_icon_view_get_selected_items(iconview);
    var l = sel;
    while (l) |node| : (l = node.*.next) {
        const tp: *c.GtkTreePath = @ptrCast(@alignCast(node.*.data.?));
        var iter: c.GtkTreeIter = undefined;
        if (c.gtk_tree_model_get_iter(filter_model, &iter, tp) != 0) {
            var p: [*c]u8 = null;
            c.gtk_tree_model_get(filter_model, &iter, @as(c_int, COL_PATH), &p, @as(c_int, -1));
            if (p != null) {
                list.append(alloc, dupZ(std.mem.span(p))) catch {};
                c.g_free(p);
            }
        }
    }
    c.g_list_free_full(sel, @ptrCast(&c.gtk_tree_path_free));
    return list.toOwnedSlice(alloc) catch &.{};
}

fn freePaths(p: [][:0]u8) void {
    for (p) |s| alloc.free(s);
    alloc.free(p);
}

fn selectPath(path: []const u8) void {
    var iter: c.GtkTreeIter = undefined;
    var ok: c.gboolean = if (open_only) 0 else c.gtk_tree_model_get_iter_first(filter_model, &iter);
    while (ok != 0) : (ok = c.gtk_tree_model_iter_next(filter_model, &iter)) {
        var p: [*c]u8 = null;
        c.gtk_tree_model_get(filter_model, &iter, @as(c_int, COL_PATH), &p, @as(c_int, -1));
        defer c.g_free(p);
        if (p != null and std.mem.eql(u8, std.mem.span(p), path)) {
            const tp = c.gtk_tree_model_get_path(filter_model, &iter);
            defer c.gtk_tree_path_free(tp);
            c.gtk_icon_view_select_path(iconview, tp);
            c.gtk_icon_view_scroll_to_path(iconview, tp, 0, 0, 0);
            return;
        }
    }
}

fn updateStatus() void {
    const sel = selectedPaths();
    defer freePaths(sel);
    const total = c.gtk_tree_model_iter_n_children(filter_model, null);
    var t: [:0]u8 = undefined;
    if (sel.len == 0) {
        t = fmtZ("{d} item{s}", .{ total, if (total == 1) "" else "s" });
    } else if (sel.len == 1) {
        const st = std.fs.cwd().statFile(sel[0]) catch null;
        const disp = displayName(baseName(sel[0]));
        defer alloc.free(disp);
        if (st) |s| {
            if (s.kind == .directory) {
                t = fmtZ("\"{s}\" selected (folder)", .{disp});
            } else {
                var hb: [32]u8 = undefined;
                const secs: i64 = @intCast(@divTrunc(s.mtime, std.time.ns_per_s));
                const dt = c.g_date_time_new_from_unix_local(secs);
                defer if (dt != null) c.g_date_time_unref(dt);
                const ds = if (dt != null) c.g_date_time_format(dt, "%e %b %Y, %H:%M") else null;
                defer c.g_free(ds);
                t = fmtZ("\"{s}\" selected, {s}, changed {s}", .{ disp, humanSize(s.size, &hb), std.mem.trim(u8, span(ds), " ") });
            }
        } else t = fmtZ("\"{s}\" selected", .{disp});
    } else {
        var bytes: u64 = 0;
        var dirs: usize = 0;
        for (sel) |p| {
            const s = std.fs.cwd().statFile(p) catch continue;
            if (s.kind == .directory) dirs += 1 else bytes += s.size;
        }
        var hb: [32]u8 = undefined;
        t = if (dirs == sel.len)
            fmtZ("{d} folders selected", .{sel.len})
        else
            fmtZ("{d} items selected ({s})", .{ sel.len, humanSize(bytes, &hb) });
    }
    defer alloc.free(t);
    c.gtk_label_set_text(@ptrCast(status_label), t.ptr);
}

fn onSelectionChanged(_: ?*c.GtkIconView, _: ?*anyopaque) callconv(.c) void {
    updateStatus();
}

// ---------------------------------------------------------------- search filter

fn filterVisible(model: ?*c.GtkTreeModel, iter: ?*c.GtkTreeIter, _: ?*anyopaque) callconv(.c) c.gboolean {
    if (search_text.len == 0) return 1;
    var name: [*c]u8 = null;
    c.gtk_tree_model_get(model, iter, @as(c_int, COL_NAME), &name, @as(c_int, -1));
    defer c.g_free(name);
    if (name == null) return 0;
    const folded = c.g_utf8_casefold(name, -1);
    defer c.g_free(folded);
    return @intFromBool(std.mem.indexOf(u8, span(folded), search_text) != null);
}

fn onSearchChanged(e: ?*c.GtkEntry, _: ?*anyopaque) callconv(.c) void {
    alloc.free(search_text);
    const f = c.g_utf8_casefold(c.gtk_entry_get_text(e), -1);
    defer c.g_free(f);
    search_text = dupZ(span(f));
    c.gtk_tree_model_filter_refilter(@ptrCast(@alignCast(filter_model)));
    updateStatus();
}

// ---------------------------------------------------------------- opening files

fn onItemActivated(_: ?*c.GtkIconView, tp: ?*c.GtkTreePath, _: ?*anyopaque) callconv(.c) void {
    var iter: c.GtkTreeIter = undefined;
    if (c.gtk_tree_model_get_iter(filter_model, &iter, tp) == 0) return;
    var p: [*c]u8 = null;
    var kind: c_int = 0;
    c.gtk_tree_model_get(filter_model, &iter, @as(c_int, COL_PATH), &p, @as(c_int, COL_KIND), &kind, @as(c_int, -1));
    defer c.g_free(p);
    if (p == null) return;
    openPath(std.mem.span(p), @enumFromInt(kind));
}

fn openPath(path: []const u8, kind: Kind) void {
    if (std.mem.startsWith(u8, path, "drive:")) return openDrive(path[6..]);
    switch (kind) {
        .dir => navigate(path, true),
        .image => openViewer(path),
        .other => openExternal(path),
    }
}

fn findFirefox() ?[:0]u8 {
    if (c.g_find_program_in_path("firefox")) |p| {
        defer c.g_free(p);
        return dupZ(std.mem.span(p));
    }
    for ([_][]const u8{ "/opt/firefox/firefox", "/usr/lib/firefox/firefox", "/usr/local/bin/firefox" }) |p| {
        std.fs.accessAbsolute(p, .{}) catch continue;
        return dupZ(p);
    }
    return null;
}

/// Types Firefox shows by itself: PDFs, pictures, text, web pages, audio and video.
fn firefoxCanShow(path: []const u8, ctype: []const u8) bool {
    var eb: [16]u8 = undefined;
    const e = extLower(baseName(path), &eb);
    const exts = "pdf txt log md html htm xhtml svg json xml csv jpg jpeg png gif webp bmp ico avif mp3 ogg oga opus wav flac m4a aac mp4 webm ogv m4v";
    var it = std.mem.tokenizeScalar(u8, exts, ' ');
    while (it.next()) |x| if (std.mem.eql(u8, x, e)) return true;
    return std.mem.startsWith(u8, ctype, "text/") or std.mem.eql(u8, ctype, "application/pdf");
}

fn haveProgram(p: []const u8) bool {
    std.fs.accessAbsolute(p, .{}) catch return false;
    return true;
}

fn isTextFile(path: []const u8, ctype: []const u8) bool {
    var eb: [16]u8 = undefined;
    const e = extLower(baseName(path), &eb);
    const exts = "txt text log md markdown csv tsv ini conf cfg sh json xml yaml yml nfo readme diz srt";
    var it = std.mem.tokenizeScalar(u8, exts, ' ');
    while (it.next()) |x| if (std.mem.eql(u8, x, e)) return true;
    if (std.mem.eql(u8, ctype, "text/html") or std.mem.eql(u8, ctype, "text/xml+svg") or std.mem.eql(u8, ctype, "image/svg+xml")) return false;
    return std.mem.startsWith(u8, ctype, "text/") or std.mem.eql(u8, ctype, "application/x-shellscript") or
        std.mem.eql(u8, ctype, "application/json") or std.mem.eql(u8, ctype, "application/x-desktop");
}

fn spawnArgs(argv: []const [:0]const u8) bool {
    var ptrs: [8:null]?[*:0]const u8 = .{null} ** 8;
    for (argv, 0..) |a, i| ptrs[i] = a.ptr;
    var err: ?*c.GError = null;
    const ok = c.g_spawn_async(null, @ptrCast(&ptrs), null, c.G_SPAWN_SEARCH_PATH, null, null, null, &err);
    if (ok == 0) {
        if (err) |e| c.g_error_free(e);
        return false;
    }
    return true;
}

fn openInFirefox(path: []const u8) bool {
    const ff = findFirefox() orelse return false;
    defer alloc.free(ff);
    const pz = dupZ(path);
    defer alloc.free(pz);
    const uri = c.g_filename_to_uri(pz.ptr, null, null) orelse return false;
    defer c.g_free(uri);
    return spawnArgs(&.{ ff, std.mem.span(uri) });
}

fn openExternal(path: []const u8) void {
    const pz = dupZ(path);
    defer alloc.free(pz);
    var uncertain: c.gboolean = 0;
    const ct = c.g_content_type_guess(pz.ptr, null, 0, &uncertain);
    defer c.g_free(ct);
    const ctype = span(ct);
    // programs (.sh, .AppImage, executables): ask, then run
    if (isProgram(path)) return runProgram(path);
    // Plain text, notes, logs, install instructions: the Text Editor (not Firefox)
    if (isTextFile(path, ctype) and haveProgram("/usr/bin/zedit")) {
        if (spawnArgs(&.{ "/usr/bin/zedit", pz })) return;
    }
    // .zip, .tar.gz, ...: unpack into a new folder next to it
    if (isArchive(path) and haveProgram(bsdtar)) return extractArchive(path);
    // Zig OS updates: the updater window
    if (std.mem.endsWith(u8, path, ".zpatch") and haveProgram("/usr/bin/zupdater")) {
        if (spawnArgs(&.{ "/usr/bin/zupdater", pz })) return;
    }
    // Ask GIO for an app registered for this type (/usr/share/applications MimeType=),
    // but don't let it pick us (folders) or nothing.
    if (c.g_app_info_get_default_for_type(ct, 0)) |app| {
        defer c.g_object_unref(app);
        const id = span(c.g_app_info_get_id(app));
        if (!std.mem.startsWith(u8, id, "zfiles")) {
            const f = c.g_file_new_for_path(pz.ptr);
            defer c.g_object_unref(f);
            var l = c.GList{ .data = f, .next = null, .prev = null };
            if (c.g_app_info_launch(app, &l, null, null) != 0) return;
        }
    }
    if (firefoxCanShow(path, ctype) and openInFirefox(path)) return;

    var eb: [16]u8 = undefined;
    const e = extLower(baseName(path), &eb);
    const office = "doc docx odt rtf xls xlsx ods ppt pptx odp";
    var it = std.mem.tokenizeScalar(u8, office, ' ');
    while (it.next()) |x| if (std.mem.eql(u8, x, e)) {
        message("No app on this computer opens this kind of document yet.", "Tip: open Firefox and upload it to Google Drive or Office.com to view and edit it.");
        return;
    };
    if (findFirefox() == null and firefoxCanShow(path, ctype)) {
        message("Firefox isn't installed yet.", "Files like this open in Firefox.");
        return;
    }
    const disp = displayName(baseName(path));
    defer alloc.free(disp);
    const t = fmtZ("Don't know how to open \"{s}\".", .{disp});
    defer alloc.free(t);
    message(t, "There is no app on this computer for this kind of file.");
}

// ---------------------------------------------------------------- terminal, programs

const zterm = "/usr/bin/zterm";

/// Starts ARGV with DIR as its working folder.
fn spawnIn(dir: [:0]const u8, argv: []const ?[*:0]const u8, env: ?[*:null]const ?[*:0]const u8) bool {
    var ptrs: [10:null]?[*:0]const u8 = .{null} ** 10;
    for (argv, 0..) |a, i| ptrs[i] = a;
    var err: ?*c.GError = null;
    if (c.g_spawn_async(dir.ptr, @ptrCast(&ptrs), @ptrCast(@constCast(env)), c.G_SPAWN_SEARCH_PATH, null, null, null, &err) == 0) {
        if (err) |e| c.g_error_free(e);
        return false;
    }
    return true;
}

fn openTerminalIn(dir: []const u8) void {
    const dz = dupZ(dir);
    defer alloc.free(dz);
    if (!spawnIn(dz, &.{zterm}, null)) message("Couldn't open the Terminal.", "");
}

/// A file to run rather than open: shell scripts, AppImages, and files marked executable
/// that start like a program (ELF or #!).
fn isProgram(path: []const u8) bool {
    var eb: [16]u8 = undefined;
    const e = extLower(baseName(path), &eb);
    if (std.mem.eql(u8, e, "sh") or std.mem.eql(u8, e, "appimage")) return true;
    const st = std.fs.cwd().statFile(path) catch return false;
    if (st.kind != .file or st.mode & 0o111 == 0) return false;
    const f = std.fs.cwd().openFile(path, .{}) catch return false;
    defer f.close();
    var head: [4]u8 = undefined;
    const n = f.readAll(&head) catch return false;
    return (n == 4 and std.mem.eql(u8, &head, "\x7fELF")) or (n >= 2 and std.mem.eql(u8, head[0..2], "#!"));
}

/// Asks first, then runs the program from its own folder. Scripts run in a Terminal window that
/// stays open so their messages can be read; AppImages and programs open by themselves.
fn runProgram(path: []const u8) void {
    const disp = displayName(baseName(path));
    defer alloc.free(disp);
    const t = fmtZ("Run \"{s}\"?", .{disp});
    defer alloc.free(t);
    if (!confirm(t, "Only run programs you trust. Programs can change files in your folders.", "Run")) return;
    const pz = dupZ(path);
    defer alloc.free(pz);
    const dz = dupZ(dirName(path));
    defer alloc.free(dz);
    var eb: [16]u8 = undefined;
    const e = extLower(baseName(path), &eb);
    const st = std.fs.cwd().statFile(path) catch return message("Couldn't run this program.", "The file can't be read.");
    const executable = st.mode & 0o111 != 0;
    if (std.mem.eql(u8, e, "appimage")) {
        // downloaded files are not marked runnable; AppImages unpack themselves instead of
        // needing FUSE
        if (!executable) _ = std.os.linux.chmod(pz.ptr, @intCast((st.mode & 0o7777) | 0o755));
        _ = c.g_setenv("APPIMAGE_EXTRACT_AND_RUN", "1", 1);
        if (!spawnIn(dz, &.{pz.ptr}, null)) message("Couldn't run this program.", "");
        return;
    }
    const f = std.fs.cwd().openFile(path, .{}) catch return;
    var head: [128]u8 = undefined;
    const n = f.readAll(&head) catch 0;
    f.close();
    const has_bang = n >= 2 and std.mem.eql(u8, head[0..2], "#!");
    const script = std.mem.eql(u8, e, "sh") or has_bang;
    if (script) {
        // shell scripts (#!/bin/sh, #!/bin/bash, #!/usr/bin/env bash, or none) run with bash,
        // which runs what Linux apps' launch scripts expect; other #! lines (python, ...) as written
        const line = if (has_bang) std.mem.sliceTo(head[2..n], '\n') else "";
        const shell_script = !has_bang or std.mem.endsWith(u8, std.mem.trimRight(u8, line, " \r"), "sh") or
            std.mem.indexOf(u8, line, "bash") != null;
        const ok = if (shell_script and haveProgram("/usr/bin/bash"))
            spawnIn(dz, &.{ zterm, "--hold", "-e", "/usr/bin/bash", pz.ptr }, null)
        else if (executable)
            spawnIn(dz, &.{ zterm, "--hold", "-e", pz.ptr }, null)
        else
            spawnIn(dz, &.{ zterm, "--hold", "-e", "/bin/sh", pz.ptr }, null);
        if (!ok) message("Couldn't run this program.", "");
        return;
    }
    if (!spawnIn(dz, &.{pz.ptr}, null)) message("Couldn't run this program.", "It may be made for a different kind of computer.");
}

// ---------------------------------------------------------------- archives

const bsdtar = "/usr/bin/bsdtar";
const archive_exts = [_][]const u8{ ".tar.gz", ".tar.xz", ".tar.zst", ".tar.bz2", ".tgz", ".txz", ".tbz2", ".tar", ".zip", ".7z", ".rar" };

/// The archive ending of a file name (".tar.gz", ".zip", ...), or null.
fn archiveExt(path: []const u8) ?[]const u8 {
    const name = baseName(path);
    var buf: [256]u8 = undefined;
    if (name.len > buf.len) return null;
    const low = std.ascii.lowerString(buf[0..name.len], name);
    for (archive_exts) |e| if (low.len > e.len and std.mem.endsWith(u8, low, e)) return e;
    return null;
}
fn isArchive(path: []const u8) bool {
    return archiveExt(path) != null;
}

/// Unpacks PATH into a new folder beside it named like the archive ("game.tar.gz" -> "game",
/// "game (2)" if that exists). Runs in the background; the folder shows up when it is done.
fn extractArchive(path: []const u8) void {
    const e = archiveExt(path) orelse return;
    const dir = dirName(path);
    const stem = baseName(path)[0 .. baseName(path).len - e.len];
    var dest = fmtZ("{s}/{s}", .{ dir, stem });
    var n: usize = 2;
    while (std.fs.cwd().access(dest, .{})) |_| : (n += 1) {
        alloc.free(dest);
        dest = fmtZ("{s}/{s} ({d})", .{ dir, stem, n });
    } else |_| {}
    defer alloc.free(dest);
    std.fs.cwd().makePath(dest) catch return message("Couldn't extract here.", "This folder can't be written to.");
    const pz = dupZ(path);
    defer alloc.free(pz);
    var argv = [_:null]?[*:0]const u8{ bsdtar, "-xf", pz.ptr, "-C", dest.ptr, null };
    var pid: c.GPid = 0;
    var err: ?*c.GError = null;
    if (c.g_spawn_async(null, @ptrCast(&argv), null, c.G_SPAWN_DO_NOT_REAP_CHILD, null, null, &pid, &err) == 0) {
        if (err) |x| c.g_error_free(x);
        return message("Couldn't extract this file.", "The unpacking tool is missing.");
    }
    _ = c.g_child_watch_add(pid, &extractDone, null);
}
fn extractDone(pid: c.GPid, status: c_int, _: ?*anyopaque) callconv(.c) void {
    c.g_spawn_close_pid(pid);
    refresh();
    if (status != 0) message("Some files couldn't be extracted.", "The archive may be damaged, password-protected or not fully downloaded.");
}

fn message(title: [:0]const u8, detail: [:0]const u8) void {
    if (test_mode) {
        std.debug.print("TEST message: {s} / {s}\n", .{ title, detail });
        return;
    }
    const d = c.gtk_message_dialog_new(if (open_only) null else @ptrCast(window), c.GTK_DIALOG_MODAL | c.GTK_DIALOG_DESTROY_WITH_PARENT, c.GTK_MESSAGE_INFO, c.GTK_BUTTONS_OK, "%s", title.ptr);
    c.gtk_message_dialog_format_secondary_text(@ptrCast(d), "%s", detail.ptr);
    _ = c.gtk_dialog_run(@ptrCast(d));
    c.gtk_widget_destroy(d);
}

/// Folder size: total bytes and item count (stops counting after 200,000 items).
fn folderSize(path: []const u8, bytes: *u64, items: *u64) void {
    var d = std.fs.cwd().openDir(path, .{ .iterate = true }) catch return;
    defer d.close();
    var w = d.walk(alloc) catch return;
    defer w.deinit();
    while (w.next() catch null) |e| {
        items.* += 1;
        if (items.* > 200000) return;
        if (e.kind == .file) {
            const st = e.dir.statFile(e.basename) catch continue;
            bytes.* += st.size;
        }
    }
}

/// Right-click > Properties: what it is, where, how big, when changed; for files, whether
/// it may run as a program.
fn showProperties(path: []const u8) void {
    const st = std.fs.cwd().statFile(path) catch return message("Couldn't read this item.", "");
    const disp = displayName(baseName(path));
    defer alloc.free(disp);
    var sb: [32]u8 = undefined;
    var info: [:0]u8 = undefined;
    const secs: i64 = @intCast(@divTrunc(st.mtime, std.time.ns_per_s));
    var t: c.time_t = @intCast(secs);
    var tmv: c.struct_tm = undefined;
    _ = c.localtime_r(&t, &tmv);
    var db: [64]u8 = undefined;
    const dn = c.strftime(&db, db.len, "%Y-%m-%d %H:%M", &tmv);
    const when = db[0..dn];
    if (st.kind == .directory) {
        var bytes: u64 = 0;
        var items: u64 = 0;
        folderSize(path, &bytes, &items);
        info = fmtZ("Type: Folder\nLocation: {s}\nSize: {s} ({d} items)\nModified: {s}", .{ dirName(path), humanSize(bytes, &sb), items, when });
    } else {
        var eb: [16]u8 = undefined;
        const e = extLower(baseName(path), &eb);
        info = fmtZ("Type: {s}{s}\nLocation: {s}\nSize: {s}\nModified: {s}", .{ if (e.len > 0) e else "File", if (e.len > 0) " file" else "", dirName(path), humanSize(st.size, &sb), when });
    }
    defer alloc.free(info);
    const d = c.gtk_message_dialog_new(@ptrCast(window), c.GTK_DIALOG_MODAL | c.GTK_DIALOG_DESTROY_WITH_PARENT, c.GTK_MESSAGE_OTHER, c.GTK_BUTTONS_CLOSE, "%s", disp.ptr);
    c.gtk_message_dialog_format_secondary_text(@ptrCast(d), "%s", info.ptr);
    var check: ?*c.GtkWidget = null;
    if (st.kind == .file) {
        check = c.gtk_check_button_new_with_label("Allow running this file as a program");
        c.gtk_toggle_button_set_active(@ptrCast(check), @intFromBool(st.mode & 0o111 != 0));
        c.gtk_box_pack_start(@ptrCast(c.gtk_message_dialog_get_message_area(@ptrCast(d))), check, 0, 0, 6);
        c.gtk_widget_show(check);
    }
    _ = c.gtk_dialog_run(@ptrCast(d));
    if (check) |cb| {
        const want = c.gtk_toggle_button_get_active(@ptrCast(cb)) != 0;
        if (want != (st.mode & 0o111 != 0)) {
            const pz = dupZ(path);
            defer alloc.free(pz);
            const mode: u32 = @intCast(st.mode & 0o7777);
            _ = std.os.linux.chmod(pz.ptr, if (want) mode | 0o755 else mode & ~@as(u32, 0o111));
        }
    }
    c.gtk_widget_destroy(d);
}

fn confirm(title: [:0]const u8, detail: [:0]const u8, yes: [:0]const u8) bool {
    if (test_mode) {
        std.debug.print("TEST confirm: {s} -> yes\n", .{title});
        return true;
    }
    const d = c.gtk_message_dialog_new(if (open_only) null else @ptrCast(window), c.GTK_DIALOG_MODAL | c.GTK_DIALOG_DESTROY_WITH_PARENT, c.GTK_MESSAGE_QUESTION, c.GTK_BUTTONS_NONE, "%s", title.ptr);
    c.gtk_message_dialog_format_secondary_text(@ptrCast(d), "%s", detail.ptr);
    _ = c.gtk_dialog_add_button(@ptrCast(d), "Cancel", c.GTK_RESPONSE_CANCEL);
    const b = c.gtk_dialog_add_button(@ptrCast(d), yes.ptr, c.GTK_RESPONSE_ACCEPT);
    addClass(b, "destructive-action");
    const r = c.gtk_dialog_run(@ptrCast(d));
    c.gtk_widget_destroy(d);
    return r == c.GTK_RESPONSE_ACCEPT;
}

/// One-line text prompt (rename, new folder). Returns null on cancel.
fn askText(title: [:0]const u8, initial: [:0]const u8, button: [:0]const u8, select_stem: bool) ?[:0]u8 {
    const d = c.gtk_dialog_new_with_buttons(title.ptr, @ptrCast(window), c.GTK_DIALOG_MODAL | c.GTK_DIALOG_DESTROY_WITH_PARENT, "Cancel", c.GTK_RESPONSE_CANCEL, button.ptr, c.GTK_RESPONSE_ACCEPT, @as(?*anyopaque, null));
    c.gtk_dialog_set_default_response(@ptrCast(d), c.GTK_RESPONSE_ACCEPT);
    const area = c.gtk_dialog_get_content_area(@ptrCast(d));
    c.gtk_container_set_border_width(@ptrCast(area), 12);
    const e = c.gtk_entry_new();
    c.gtk_entry_set_text(@ptrCast(e), initial.ptr);
    c.gtk_entry_set_activates_default(@ptrCast(e), 1);
    c.gtk_entry_set_width_chars(@ptrCast(e), 36);
    c.gtk_container_add(@ptrCast(area), e);
    c.gtk_widget_show_all(d);
    c.gtk_widget_grab_focus(e);
    if (select_stem) {
        const chars = c.g_utf8_strlen(initial.ptr, -1);
        var stem: c_int = @intCast(chars);
        if (std.mem.lastIndexOfScalar(u8, initial, '.')) |dot| {
            if (dot > 0) stem = @intCast(c.g_utf8_strlen(initial.ptr, @intCast(dot)));
        }
        c.gtk_editable_select_region(@ptrCast(e), 0, stem);
    }
    const r = c.gtk_dialog_run(@ptrCast(d));
    const out = if (r == c.GTK_RESPONSE_ACCEPT) dupZ(std.mem.trim(u8, span(c.gtk_entry_get_text(@ptrCast(e))), " ")) else null;
    c.gtk_widget_destroy(d);
    if (out) |o| if (o.len == 0) {
        alloc.free(o);
        return null;
    };
    return out;
}

fn badName(n: []const u8) bool {
    return std.mem.indexOfScalar(u8, n, '/') != null or std.mem.eql(u8, n, ".") or std.mem.eql(u8, n, "..");
}

// ---------------------------------------------------------------- picture viewer

const Viewer = struct {
    win: *c.GtkWidget,
    area: *c.GtkWidget,
    hb: *c.GtkWidget,
    images: std.ArrayList([:0]u8),
    index: usize,
    pixbuf: ?*c.GdkPixbuf = null,
};

fn openViewer(path: []const u8) void {
    const v = alloc.create(Viewer) catch return;
    v.* = .{ .win = undefined, .area = undefined, .hb = undefined, .images = .empty, .index = 0 };
    // All pictures in this folder, in the order shown.
    const dir = dirName(path);
    var iter: c.GtkTreeIter = undefined;
    var ok = c.gtk_tree_model_get_iter_first(filter_model, &iter);
    while (ok != 0) : (ok = c.gtk_tree_model_iter_next(filter_model, &iter)) {
        var p: [*c]u8 = null;
        var kind: c_int = 0;
        c.gtk_tree_model_get(filter_model, &iter, @as(c_int, COL_PATH), &p, @as(c_int, COL_KIND), &kind, @as(c_int, -1));
        defer c.g_free(p);
        if (p == null or kind != @intFromEnum(Kind.image)) continue;
        if (!std.mem.eql(u8, dirName(std.mem.span(p)), dir)) continue;
        if (std.mem.eql(u8, std.mem.span(p), path)) v.index = v.images.items.len;
        v.images.append(alloc, dupZ(std.mem.span(p))) catch {};
    }
    if (v.images.items.len == 0) v.images.append(alloc, dupZ(path)) catch {};

    v.win = c.gtk_window_new(c.GTK_WINDOW_TOPLEVEL).?;
    c.gtk_window_set_default_size(@ptrCast(v.win), 1000, 680);
    if (!open_only) c.gtk_window_set_transient_for(@ptrCast(v.win), @ptrCast(window));
    v.hb = c.gtk_header_bar_new().?;
    c.gtk_header_bar_set_show_close_button(@ptrCast(v.hb), 1);
    const prev = c.gtk_button_new_from_icon_name("go-previous", c.GTK_ICON_SIZE_BUTTON).?;
    const next = c.gtk_button_new_from_icon_name("go-next", c.GTK_ICON_SIZE_BUTTON).?;
    c.gtk_widget_set_tooltip_text(prev, "Previous picture (Left arrow)");
    c.gtk_widget_set_tooltip_text(next, "Next picture (Right arrow)");
    c.gtk_header_bar_pack_start(@ptrCast(v.hb), prev);
    c.gtk_header_bar_pack_start(@ptrCast(v.hb), next);
    const rot = c.gtk_button_new_with_label("Rotate").?;
    c.gtk_widget_set_tooltip_text(rot, "Turn the picture (R). Saves a turned copy is not needed: the file is not changed.");
    c.gtk_widget_set_tooltip_text(rot, "Turn the picture on screen (R)");
    c.gtk_header_bar_pack_end(@ptrCast(v.hb), rot);
    c.gtk_window_set_titlebar(@ptrCast(v.win), v.hb);
    v.area = c.gtk_drawing_area_new().?;
    addClass(v.area, "viewer");
    c.gtk_container_add(@ptrCast(v.win), v.area);
    sig(v.area, "draw", &viewerDraw, v);
    sig(prev, "clicked", &viewerPrev, v);
    sig(next, "clicked", &viewerNext, v);
    sig(rot, "clicked", &viewerRotate, v);
    sig(v.win, "key-press-event", &viewerKey, v);
    sig(v.win, "destroy", &viewerDestroy, v);
    c.gtk_widget_add_events(v.area, c.GDK_BUTTON_PRESS_MASK);
    sig(v.area, "button-press-event", &viewerClick, v);
    viewerLoad(v);
    c.gtk_widget_show_all(v.win);
}

fn viewerLoad(v: *Viewer) void {
    if (v.pixbuf) |p| c.g_object_unref(p);
    v.pixbuf = null;
    const path = v.images.items[v.index];
    // Decode at most 2560 px wide: plenty for the 1366x768 screen, and phone
    // photos (4000x3000) stay small in memory.
    if (loadScaled(path.ptr, 2560)) |raw| {
        v.pixbuf = c.gdk_pixbuf_apply_embedded_orientation(raw);
        c.g_object_unref(raw);
    }
    const disp = displayName(baseName(path));
    defer alloc.free(disp);
    c.gtk_header_bar_set_title(@ptrCast(v.hb), disp.ptr);
    const sub = if (v.pixbuf) |p|
        fmtZ("{d} of {d}  ·  {d} × {d}", .{ v.index + 1, v.images.items.len, c.gdk_pixbuf_get_width(p), c.gdk_pixbuf_get_height(p) })
    else
        fmtZ("{d} of {d}  ·  can't show this picture", .{ v.index + 1, v.images.items.len });
    defer alloc.free(sub);
    c.gtk_header_bar_set_subtitle(@ptrCast(v.hb), sub.ptr);
    c.gtk_widget_queue_draw(v.area);
}

fn viewerDraw(w: ?*c.GtkWidget, cr: ?*c.cairo_t, data: ?*anyopaque) callconv(.c) c.gboolean {
    const v: *Viewer = @ptrCast(@alignCast(data.?));
    const aw: f64 = @floatFromInt(c.gtk_widget_get_allocated_width(w));
    const ah: f64 = @floatFromInt(c.gtk_widget_get_allocated_height(w));
    c.cairo_set_source_rgb(cr, 0.11, 0.11, 0.12);
    c.cairo_paint(cr);
    const p = v.pixbuf orelse return 1;
    const iw: f64 = @floatFromInt(c.gdk_pixbuf_get_width(p));
    const ih: f64 = @floatFromInt(c.gdk_pixbuf_get_height(p));
    const s = @min(1.0, @min(aw / iw, ah / ih));
    c.cairo_translate(cr, (aw - iw * s) / 2.0, (ah - ih * s) / 2.0);
    c.cairo_scale(cr, s, s);
    c.gdk_cairo_set_source_pixbuf(cr, p, 0, 0);
    c.cairo_pattern_set_filter(c.cairo_get_source(cr), c.CAIRO_FILTER_GOOD);
    c.cairo_paint(cr);
    return 1;
}

fn viewerStep(v: *Viewer, fwd: bool) void {
    const n = v.images.items.len;
    v.index = if (fwd) (v.index + 1) % n else (v.index + n - 1) % n;
    viewerLoad(v);
}
fn viewerPrev(_: ?*c.GtkButton, d: ?*anyopaque) callconv(.c) void {
    viewerStep(@ptrCast(@alignCast(d.?)), false);
}
fn viewerNext(_: ?*c.GtkButton, d: ?*anyopaque) callconv(.c) void {
    viewerStep(@ptrCast(@alignCast(d.?)), true);
}
fn viewerRotate(_: ?*c.GtkButton, d: ?*anyopaque) callconv(.c) void {
    const v: *Viewer = @ptrCast(@alignCast(d.?));
    const p = v.pixbuf orelse return;
    v.pixbuf = c.gdk_pixbuf_rotate_simple(p, c.GDK_PIXBUF_ROTATE_CLOCKWISE);
    c.g_object_unref(p);
    c.gtk_widget_queue_draw(v.area);
}
fn viewerKey(w: ?*c.GtkWidget, ev: ?*c.GdkEventKey, d: ?*anyopaque) callconv(.c) c.gboolean {
    const v: *Viewer = @ptrCast(@alignCast(d.?));
    var kv: c.guint = 0;
    _ = gdk_event_get_keyval(ev, &kv);
    switch (kv) {
        c.GDK_KEY_Left, c.GDK_KEY_Page_Up, c.GDK_KEY_BackSpace => viewerStep(v, false),
        c.GDK_KEY_Right, c.GDK_KEY_Page_Down, c.GDK_KEY_space => viewerStep(v, true),
        c.GDK_KEY_Escape, c.GDK_KEY_q => c.gtk_widget_destroy(w),
        c.GDK_KEY_r, c.GDK_KEY_R => viewerRotate(null, d),
        c.GDK_KEY_F11, c.GDK_KEY_f => toggleFullscreen(@ptrCast(w)),
        else => return 0,
    }
    return 1;
}
fn viewerClick(_: ?*c.GtkWidget, ev: ?*c.GdkEventButton, d: ?*anyopaque) callconv(.c) c.gboolean {
    const v: *Viewer = @ptrCast(@alignCast(d.?));
    if (ev.?.type == c.GDK_2BUTTON_PRESS) toggleFullscreen(@ptrCast(v.win));
    return 0;
}
fn toggleFullscreen(w: *c.GtkWindow) void {
    const gw = c.gtk_widget_get_window(@ptrCast(w));
    if (gw != null and (c.gdk_window_get_state(gw) & c.GDK_WINDOW_STATE_FULLSCREEN) != 0)
        c.gtk_window_unfullscreen(w)
    else
        c.gtk_window_fullscreen(w);
}
fn viewerDestroy(_: ?*c.GtkWidget, d: ?*anyopaque) callconv(.c) void {
    const v: *Viewer = @ptrCast(@alignCast(d.?));
    if (open_only) c.gtk_main_quit();
    if (v.pixbuf) |p| c.g_object_unref(p);
    for (v.images.items) |s| alloc.free(s);
    v.images.deinit(alloc);
    alloc.destroy(v);
}

// ---------------------------------------------------------------- copy / move / delete (worker thread)

const OpKind = enum { copy, move, trash, delete, empty_trash };

const Op = struct {
    kind: OpKind,
    sources: [][:0]u8,
    dest: [:0]u8,
    cancel: *c.GCancellable,
    total_bytes: u64 = 0,
    done_bytes: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    file_done: u64 = 0, // bytes of finished files
    errors: std.ArrayList(u8) = .empty,
    first_new: ?[:0]u8 = null,
};

var op_running = false;
var current_op: ?*Op = null;
var op_timer: c.guint = 0;

fn startOp(kind: OpKind, sources: [][:0]u8, dest: []const u8) void {
    if (op_running) {
        message("Please wait.", "Another copy or move is still running.");
        freePaths(sources);
        return;
    }
    const op = alloc.create(Op) catch return;
    op.* = .{ .kind = kind, .sources = sources, .dest = dupZ(dest), .cancel = c.g_cancellable_new().? };
    op_running = true;
    current_op = op;
    const verb: [:0]const u8 = switch (kind) {
        .copy => "Copying…",
        .move => "Moving…",
        .trash => "Moving to Trash…",
        .delete, .empty_trash => "Deleting…",
    };
    c.gtk_progress_bar_set_text(@ptrCast(progress_bar), verb.ptr);
    c.gtk_progress_bar_set_fraction(@ptrCast(progress_bar), 0);
    c.gtk_widget_show(progress_box);
    op_timer = c.g_timeout_add(150, opTick, op);
    const t = std.Thread.spawn(.{}, opThread, .{op}) catch {
        op_running = false;
        return;
    };
    t.detach();
}

fn opTick(data: ?*anyopaque) callconv(.c) c.gboolean {
    const op: *Op = @ptrCast(@alignCast(data.?));
    if (op.total_bytes > 0) {
        const f = @as(f64, @floatFromInt(op.done_bytes.load(.monotonic))) / @as(f64, @floatFromInt(op.total_bytes));
        c.gtk_progress_bar_set_fraction(@ptrCast(progress_bar), @min(1.0, f));
    } else c.gtk_progress_bar_pulse(@ptrCast(progress_bar));
    return 1;
}

fn onCancelOp(_: ?*c.GtkButton, _: ?*anyopaque) callconv(.c) void {
    if (current_op) |op| c.g_cancellable_cancel(op.cancel);
}

fn opError(op: *Op, what: []const u8, path: []const u8, err: ?*c.GError) void {
    if (op.errors.items.len > 1500) return;
    const msg = if (err) |e| span(e.message) else "failed";
    op.errors.writer(alloc).print("{s} \"{s}\": {s}\n", .{ what, baseName(path), msg }) catch {};
}

fn treeSize(path: []const u8) u64 {
    const st = std.fs.cwd().statFile(path) catch return 0;
    if (st.kind != .directory) return st.size;
    var total: u64 = 0;
    var d = std.fs.openDirAbsolute(path, .{ .iterate = true }) catch return 0;
    defer d.close();
    var w = d.walk(alloc) catch return 0;
    defer w.deinit();
    while (w.next() catch null) |e| {
        if (e.kind == .file) total += (e.dir.statFile(e.basename) catch continue).size;
    }
    return total;
}

/// "photo.jpg" -> "photo (2).jpg" until the name is free in `dir`.
fn freeName(dir: []const u8, name: []const u8) [:0]u8 {
    const first = joinZ(dir, name);
    std.fs.accessAbsolute(first, .{}) catch return first;
    alloc.free(first);
    var stem = name;
    var ext: []const u8 = "";
    if (std.mem.lastIndexOfScalar(u8, name, '.')) |dot| {
        if (dot > 0) {
            stem = name[0..dot];
            ext = name[dot..];
        }
    }
    var i: u32 = 2;
    while (true) : (i += 1) {
        const p = fmtZ("{s}/{s} ({d}){s}", .{ if (std.mem.eql(u8, dir, "/")) "" else dir, stem, i, ext });
        std.fs.accessAbsolute(p, .{}) catch return p;
        alloc.free(p);
    }
}

fn progressCb(cur: c.goffset, _: c.goffset, data: ?*anyopaque) callconv(.c) void {
    const op: *Op = @ptrCast(@alignCast(data.?));
    op.done_bytes.store(op.file_done + @as(u64, @intCast(cur)), .monotonic);
}

fn copyTree(op: *Op, src: [:0]const u8, dst: [:0]const u8) bool {
    if (c.g_cancellable_is_cancelled(op.cancel) != 0) return false;
    const sf = c.g_file_new_for_path(src.ptr);
    defer c.g_object_unref(sf);
    const df = c.g_file_new_for_path(dst.ptr);
    defer c.g_object_unref(df);
    const st = std.fs.cwd().statFile(src) catch {
        opError(op, "Can't read", src, null);
        return false;
    };
    var err: ?*c.GError = null;
    if (st.kind == .directory) {
        if (c.g_file_make_directory(df, op.cancel, &err) == 0) {
            opError(op, "Can't create folder", dst, err);
            if (err) |e| c.g_error_free(e);
            return false;
        }
        var d = std.fs.openDirAbsolute(src, .{ .iterate = true }) catch return false;
        defer d.close();
        var it = d.iterate();
        var ok = true;
        while (it.next() catch null) |e| {
            const s2 = joinZ(src, e.name);
            defer alloc.free(s2);
            const d2 = joinZ(dst, e.name);
            defer alloc.free(d2);
            if (!copyTree(op, s2, d2)) ok = false;
            if (c.g_cancellable_is_cancelled(op.cancel) != 0) return false;
        }
        return ok;
    }
    const flags = c.G_FILE_COPY_NOFOLLOW_SYMLINKS | c.G_FILE_COPY_ALL_METADATA;
    if (c.g_file_copy(sf, df, flags, op.cancel, progressCb, op, &err) == 0) {
        // FAT/exFAT can't keep owners/permissions: retry without metadata.
        if (err) |e| {
            c.g_error_free(e);
            err = null;
        }
        if (c.g_file_copy(sf, df, c.G_FILE_COPY_NOFOLLOW_SYMLINKS, op.cancel, progressCb, op, &err) == 0) {
            if (c.g_cancellable_is_cancelled(op.cancel) == 0) opError(op, "Can't copy", src, err);
            if (err) |e| c.g_error_free(e);
            return false;
        }
    }
    op.file_done += st.size;
    op.done_bytes.store(op.file_done, .monotonic);
    return true;
}

fn deleteTree(op: *Op, path: [:0]const u8) bool {
    var d = std.fs.openDirAbsolute(dirName(path), .{}) catch return false;
    defer d.close();
    d.deleteTree(baseName(path)) catch {
        opError(op, "Can't delete", path, null);
        return false;
    };
    return true;
}

fn trashInfoPath(name: []const u8) [:0]u8 {
    return fmtZ("{s}/{s}.trashinfo", .{ trash_info, name });
}

fn opThread(op: *Op) void {
    switch (op.kind) {
        .copy, .move => {
            for (op.sources) |s| op.total_bytes += treeSize(s);
            for (op.sources) |src| {
                if (c.g_cancellable_is_cancelled(op.cancel) != 0) break;
                if (isUnder(op.dest, src)) {
                    op.errors.writer(alloc).print("Can't put the folder \"{s}\" inside itself.\n", .{baseName(src)}) catch {};
                    continue;
                }
                const same_dir = std.mem.eql(u8, dirName(src), op.dest);
                if (op.kind == .move and same_dir) continue;
                const dst = freeName(op.dest, baseName(src));
                var done = false;
                if (op.kind == .move) {
                    // Same drive: a rename, instant. Other drive: copy, then delete.
                    if (std.fs.renameAbsolute(src, dst)) |_| {
                        done = true;
                        op.file_done += treeSize(dst);
                        op.done_bytes.store(op.file_done, .monotonic);
                    } else |_| {}
                }
                if (!done) {
                    if (copyTree(op, src, dst)) {
                        if (op.kind == .move) _ = deleteTree(op, src);
                    } else if (c.g_cancellable_is_cancelled(op.cancel) != 0) {
                        // Don't leave half a file behind.
                        _ = deleteTree(op, dst);
                    }
                }
                if (op.first_new == null) op.first_new = dst else alloc.free(dst);
            }
        },
        .trash => {
            for (op.sources) |src| {
                const f = c.g_file_new_for_path(src.ptr);
                defer c.g_object_unref(f);
                var err: ?*c.GError = null;
                if (c.g_file_trash(f, op.cancel, &err) == 0) {
                    // No trash on this drive (some USB sticks): tell the UI to ask.
                    op.errors.writer(alloc).print("NOTRASH\x00{s}\n", .{src}) catch {};
                    if (err) |e| c.g_error_free(e);
                }
            }
        },
        .delete => {
            for (op.sources) |src| {
                _ = deleteTree(op, src);
                if (isUnder(src, trash_files)) {
                    const info = trashInfoPath(baseName(src));
                    defer alloc.free(info);
                    std.fs.deleteFileAbsolute(info) catch {};
                }
            }
        },
        .empty_trash => {
            for ([_][]const u8{ trash_files, trash_info }) |dir| {
                var d = std.fs.openDirAbsolute(dir, .{ .iterate = true }) catch continue;
                defer d.close();
                var names: std.ArrayList([:0]u8) = .empty;
                defer {
                    for (names.items) |n| alloc.free(n);
                    names.deinit(alloc);
                }
                var it = d.iterate();
                while (it.next() catch null) |e| names.append(alloc, dupZ(e.name)) catch {};
                for (names.items) |n| d.deleteTree(n) catch {};
            }
        },
    }
    _ = c.g_idle_add(opFinished, op);
}

fn opFinished(data: ?*anyopaque) callconv(.c) c.gboolean {
    const op: *Op = @ptrCast(@alignCast(data.?));
    _ = c.g_source_remove(op_timer);
    c.gtk_widget_hide(progress_box);
    op_running = false;
    current_op = null;
    if (op.kind == .move and clip_cut) {
        clearClipboard();
        clearSharedClipboard();
    }
    const quit_after = paste_only and op.errors.items.len == 0;
    refresh();
    if (op.first_new) |p| {
        if (std.mem.eql(u8, dirName(p), cwd)) {
            c.gtk_icon_view_unselect_all(iconview);
            selectPath(p);
        }
        alloc.free(p);
    }
    // Trash not possible on this drive: offer to delete for good.
    if (op.kind == .trash and op.errors.items.len > 0) {
        var again: std.ArrayList([:0]u8) = .empty;
        var lines = std.mem.splitScalar(u8, op.errors.items, '\n');
        while (lines.next()) |l| {
            if (std.mem.startsWith(u8, l, "NOTRASH\x00")) again.append(alloc, dupZ(l[8..])) catch {};
        }
        const n = again.items.len;
        const t = if (n == 1) fmtZ("Delete \"{s}\" for good?", .{baseName(again.items[0])}) else fmtZ("Delete {d} items for good?", .{n});
        defer alloc.free(t);
        if (n > 0 and confirm(t, "This drive has no Trash, so they can't be brought back.", "Delete")) {
            const s: [][:0]u8 = again.toOwnedSlice(alloc) catch &.{};
            finishOp(op);
            startOp(.delete, s, "");
            return 0;
        }
        for (again.items) |s| alloc.free(s);
        again.deinit(alloc);
    } else if (op.errors.items.len > 0 and c.g_cancellable_is_cancelled(op.cancel) == 0) {
        const t = dupZ(op.errors.items);
        defer alloc.free(t);
        message("Some files couldn't be finished.", t);
    }
    finishOp(op);
    if (quit_after) c.gtk_main_quit();
    return 0;
}

fn finishOp(op: *Op) void {
    freePaths(op.sources);
    alloc.free(op.dest);
    op.errors.deinit(alloc);
    c.g_object_unref(op.cancel);
    alloc.destroy(op);
}

fn clearClipboard() void {
    for (clipboard.items) |s| alloc.free(s);
    clipboard.clearRetainingCapacity();
}

/// The clipboard is shared by every Files window and the desktop: a small file in the
/// session's runtime folder (first line copy|cut, then one path per line).
fn clipFile() [:0]u8 {
    return fmtZ("{s}/zigos-clipboard", .{std.posix.getenv("XDG_RUNTIME_DIR") orelse "/tmp"});
}

fn saveSharedClipboard() void {
    const p = clipFile();
    defer alloc.free(p);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    out.appendSlice(alloc, if (clip_cut) "cut\n" else "copy\n") catch return;
    for (clipboard.items) |s| {
        out.appendSlice(alloc, s) catch return;
        out.append(alloc, '\n') catch return;
    }
    const f = std.fs.createFileAbsolute(p, .{ .truncate = true, .mode = 0o600 }) catch return;
    defer f.close();
    f.writeAll(out.items) catch {};
}

/// Pick up what another window or the desktop copied.
fn loadSharedClipboard() void {
    const p = clipFile();
    defer alloc.free(p);
    const data = std.fs.cwd().readFileAlloc(alloc, p, 1 << 20) catch return;
    defer alloc.free(data);
    var lines = std.mem.splitScalar(u8, data, '\n');
    const head = lines.next() orelse return;
    if (!std.mem.eql(u8, head, "copy") and !std.mem.eql(u8, head, "cut")) return;
    for (clipboard.items) |s| alloc.free(s);
    clipboard.clearRetainingCapacity();
    clip_cut = std.mem.eql(u8, head, "cut");
    while (lines.next()) |l| {
        if (l.len == 0 or l[0] != '/') continue;
        std.fs.accessAbsolute(l, .{}) catch continue; // moved or deleted since
        clipboard.append(alloc, dupZ(l)) catch {};
    }
}

fn clearSharedClipboard() void {
    const p = clipFile();
    defer alloc.free(p);
    std.fs.deleteFileAbsolute(p) catch {};
}

fn doCopy(cut: bool) void {
    if (inComputer()) return;
    const sel = selectedPaths();
    defer alloc.free(sel);
    if (sel.len == 0) {
        return;
    }
    clearClipboard();
    for (sel) |p| clipboard.append(alloc, p) catch {};
    clip_cut = cut;
    saveSharedClipboard();
    const t = fmtZ("{d} item{s} {s}. Open a folder and choose Paste.", .{ sel.len, if (sel.len == 1) "" else "s", if (cut) "cut" else "copied" });
    defer alloc.free(t);
    c.gtk_label_set_text(@ptrCast(status_label), t.ptr);
}

fn doPaste(dest: []const u8) void {
    loadSharedClipboard();
    if (clipboard.items.len == 0 or inTrash() or inComputer()) return;
    var srcs = alloc.alloc([:0]u8, clipboard.items.len) catch return;
    for (clipboard.items, 0..) |s, i| srcs[i] = dupZ(s);
    startOp(if (clip_cut) .move else .copy, srcs, dest);
}

fn doTrash(permanent: bool) void {
    if (inComputer()) return;
    const sel = selectedPaths();
    if (sel.len == 0) return freePaths(sel);
    if (permanent or inTrash()) {
        const t = if (sel.len == 1) fmtZ("Delete \"{s}\" for good?", .{baseName(sel[0])}) else fmtZ("Delete {d} items for good?", .{sel.len});
        defer alloc.free(t);
        if (!confirm(t, "They can't be brought back.", "Delete")) return freePaths(sel);
        startOp(.delete, sel, "");
        return;
    }
    startOp(.trash, sel, "");
}

fn doRename() void {
    if (inComputer()) return;
    const sel = selectedPaths();
    defer freePaths(sel);
    if (sel.len != 1) return;
    const old = sel[0];
    const disp = displayName(baseName(old));
    defer alloc.free(disp);
    const new = askText("Rename", disp, "Rename", true) orelse return;
    defer alloc.free(new);
    if (std.mem.eql(u8, new, disp)) return;
    if (badName(new)) return message("That name can't be used.", "Names can't contain \"/\".");
    const target = joinZ(dirName(old), new);
    defer alloc.free(target);
    if (std.fs.accessAbsolute(target, .{})) |_| {
        return message("That name is already taken.", "Pick a different name.");
    } else |_| {}
    std.fs.renameAbsolute(old, target) catch |e| {
        const t = fmtZ("Can't rename: {s}", .{@errorName(e)});
        defer alloc.free(t);
        return message("Rename failed.", t);
    };
    refresh();
    c.gtk_icon_view_unselect_all(iconview);
    selectPath(target);
}

fn doNewFolder() void {
    if (inTrash() or inComputer()) return;
    const n = askText("New Folder", "New Folder", "Create", false) orelse return;
    defer alloc.free(n);
    if (badName(n)) return message("That name can't be used.", "Names can't contain \"/\".");
    const p = freeName(cwd, n);
    defer alloc.free(p);
    std.fs.makeDirAbsolute(p) catch |e| {
        const t = fmtZ("Can't create the folder: {s}", .{@errorName(e)});
        defer alloc.free(t);
        return message("New folder failed.", t);
    };
    refresh();
    c.gtk_icon_view_unselect_all(iconview);
    selectPath(p);
}

/// Put trashed items back where they came from (Path= in the .trashinfo file).
fn doRestore() void {
    const sel = selectedPaths();
    defer freePaths(sel);
    var failed: usize = 0;
    for (sel) |p| {
        const info = trashInfoPath(baseName(p));
        defer alloc.free(info);
        const kf = c.g_key_file_new();
        defer c.g_key_file_free(kf);
        if (c.g_key_file_load_from_file(kf, info.ptr, 0, null) == 0) {
            failed += 1;
            continue;
        }
        const raw = c.g_key_file_get_string(kf, "Trash Info", "Path", null);
        defer c.g_free(raw);
        const orig = c.g_uri_unescape_string(raw, null);
        defer c.g_free(orig);
        if (orig == null) {
            failed += 1;
            continue;
        }
        const o = std.mem.span(orig);
        std.fs.cwd().makePath(dirName(o)) catch {};
        const dst = freeName(dirName(o), baseName(o));
        defer alloc.free(dst);
        std.fs.renameAbsolute(p, dst) catch {
            failed += 1;
            continue;
        };
        std.fs.deleteFileAbsolute(info) catch {};
    }
    refresh();
    if (failed > 0) message("Some items couldn't be restored.", "Their original folder may be on a drive that isn't plugged in.");
}

fn doEmptyTrash() void {
    if (!confirm("Empty the Trash?", "Everything in the Trash will be deleted for good.", "Empty Trash")) return;
    startOp(.empty_trash, &.{}, "");
}

// ---------------------------------------------------------------- right-click menus

fn menuItem(menu: *c.GtkWidget, text: [*:0]const u8, cb: anytype, sensitive: bool) void {
    const it = c.gtk_menu_item_new_with_mnemonic(text).?;
    c.gtk_widget_set_sensitive(it, @intFromBool(sensitive));
    sig(it, "activate", cb, null);
    c.gtk_menu_shell_append(@ptrCast(menu), it);
}
fn menuSep(menu: *c.GtkWidget) void {
    c.gtk_menu_shell_append(@ptrCast(menu), c.gtk_separator_menu_item_new());
}

fn mEjectSel(_: ?*c.GtkMenuItem, _: ?*anyopaque) callconv(.c) void {
    const sel = selectedPaths();
    defer freePaths(sel);
    if (sel.len == 1 and std.mem.startsWith(u8, sel[0], "drive:")) ejectDev(sel[0][6..]);
}
fn mOpen(_: ?*c.GtkMenuItem, _: ?*anyopaque) callconv(.c) void {
    const sel = selectedPaths();
    defer freePaths(sel);
    for (sel) |p| {
        if (std.mem.startsWith(u8, p, "drive:")) return openDrive(p[6..]);
        const st = std.fs.cwd().statFile(p) catch continue;
        openPath(p, if (st.kind == .directory) .dir else kindOf(baseName(p), false));
        if (st.kind == .directory) break;
    }
}
fn mOpenFirefox(_: ?*c.GtkMenuItem, _: ?*anyopaque) callconv(.c) void {
    const sel = selectedPaths();
    defer freePaths(sel);
    for (sel) |p| if (!openInFirefox(p)) return message("Firefox isn't installed yet.", "");
}
fn mExtract(_: ?*c.GtkMenuItem, _: ?*anyopaque) callconv(.c) void {
    const sel = selectedPaths();
    defer freePaths(sel);
    for (sel) |p| if (isArchive(p)) extractArchive(p);
}
fn mProperties(_: ?*c.GtkMenuItem, _: ?*anyopaque) callconv(.c) void {
    const sel = selectedPaths();
    defer freePaths(sel);
    if (sel.len >= 1) showProperties(sel[0]);
}
fn mTerminalHere(_: ?*c.GtkMenuItem, _: ?*anyopaque) callconv(.c) void {
    const sel = selectedPaths();
    defer freePaths(sel);
    if (sel.len == 1) {
        if (std.fs.cwd().statFile(sel[0])) |st| {
            if (st.kind == .directory) return openTerminalIn(sel[0]);
        } else |_| {}
    }
    openTerminalIn(cwd);
}
fn mTerminalCwd(_: ?*c.GtkMenuItem, _: ?*anyopaque) callconv(.c) void {
    openTerminalIn(cwd);
}
fn mCut(_: ?*c.GtkMenuItem, _: ?*anyopaque) callconv(.c) void {
    doCopy(true);
}
fn mCopy(_: ?*c.GtkMenuItem, _: ?*anyopaque) callconv(.c) void {
    doCopy(false);
}
fn mPaste(_: ?*c.GtkMenuItem, _: ?*anyopaque) callconv(.c) void {
    doPaste(cwd);
}
fn mPasteInto(_: ?*c.GtkMenuItem, _: ?*anyopaque) callconv(.c) void {
    const sel = selectedPaths();
    defer freePaths(sel);
    if (sel.len == 1) doPaste(sel[0]);
}
fn mRename(_: ?*c.GtkMenuItem, _: ?*anyopaque) callconv(.c) void {
    doRename();
}
fn mTrash(_: ?*c.GtkMenuItem, _: ?*anyopaque) callconv(.c) void {
    doTrash(false);
}
fn mDelete(_: ?*c.GtkMenuItem, _: ?*anyopaque) callconv(.c) void {
    doTrash(true);
}
fn mRestore(_: ?*c.GtkMenuItem, _: ?*anyopaque) callconv(.c) void {
    doRestore();
}
fn mNewFolder(_: ?*c.GtkMenuItem, _: ?*anyopaque) callconv(.c) void {
    doNewFolder();
}
fn mSelectAll(_: ?*c.GtkMenuItem, _: ?*anyopaque) callconv(.c) void {
    c.gtk_icon_view_select_all(iconview);
}
fn mEmptyTrash(_: ?*c.GtkMenuItem, _: ?*anyopaque) callconv(.c) void {
    doEmptyTrash();
}
fn mSortName(_: ?*c.GtkMenuItem, _: ?*anyopaque) callconv(.c) void {
    sort_mode = .name;
    refresh();
}
fn mSortDate(_: ?*c.GtkMenuItem, _: ?*anyopaque) callconv(.c) void {
    sort_mode = .date;
    refresh();
}
fn mSortSize(_: ?*c.GtkMenuItem, _: ?*anyopaque) callconv(.c) void {
    sort_mode = .size;
    refresh();
}
fn mHidden(_: ?*c.GtkMenuItem, _: ?*anyopaque) callconv(.c) void {
    show_hidden = !show_hidden;
    refresh();
}
fn mRefresh(_: ?*c.GtkMenuItem, _: ?*anyopaque) callconv(.c) void {
    refresh();
    refreshDrives();
}
fn mGparted(_: ?*c.GtkMenuItem, _: ?*anyopaque) callconv(.c) void {
    launchGparted();
}
fn mSetWallpaper(_: ?*c.GtkMenuItem, _: ?*anyopaque) callconv(.c) void {
    const sel = selectedPaths();
    defer freePaths(sel);
    if (sel.len != 1) return;
    // The desktop reads its wallpaper from this link.
    const cfg = fmtZ("{s}/.config/zigos", .{home});
    defer alloc.free(cfg);
    std.fs.cwd().makePath(cfg) catch {};
    const link = fmtZ("{s}/wallpaper", .{cfg});
    defer alloc.free(link);
    std.fs.deleteFileAbsolute(link) catch {};
    std.fs.symLinkAbsolute(sel[0], link, .{}) catch return message("Couldn't set the wallpaper.", "");
    c.gtk_label_set_text(@ptrCast(status_label), "Wallpaper set.");
}

fn launchGparted() void {
    const gp = "/usr/libexec/gpartedbin";
    std.fs.accessAbsolute(gp, .{}) catch return message("GParted isn't installed.", "");
    // Through zmount, so the stick Zig OS runs from is never offered for formatting.
    const zm = zmount_path orelse return message("GParted can't start: zmount is missing.", "");
    if (c.g_find_program_in_path("zoo")) |z| {
        defer c.g_free(z);
        if (spawnArgs(&.{ std.mem.span(z), zm, "gparted" })) return;
    }
    if (!spawnArgs(&.{ zm, "gparted" })) message("Couldn't start GParted.", "");
}

fn showItemMenu(ev: ?*const anyopaque) void {
    const sel = selectedPaths();
    defer freePaths(sel);
    const menu = c.gtk_menu_new().?;
    var one_dir = false;
    var one_image = false;
    if (sel.len == 1) {
        if (std.fs.cwd().statFile(sel[0])) |st| {
            one_dir = st.kind == .directory;
            one_image = !one_dir and kindOf(baseName(sel[0]), false) == .image;
        } else |_| {}
    }
    if (inComputer()) {
        menuItem(menu, "_Open", &mOpen, true);
        if (sel.len == 1 and std.mem.startsWith(u8, sel[0], "drive:")) {
            const d = findDrive(sel[0][6..]);
            menuItem(menu, "_Safely remove", &mEjectSel, d != null and d.?.mountpoint.len > 0);
        }
    } else if (inTrash()) {
        menuItem(menu, "_Restore", &mRestore, true);
        menuSep(menu);
        menuItem(menu, "_Delete for good", &mDelete, true);
    } else {
        menuItem(menu, "_Open", &mOpen, true);
        if (!one_dir) menuItem(menu, "Open in _Firefox", &mOpenFirefox, findFirefox() != null);
        var any_archive = false;
        for (sel) |p| any_archive = any_archive or isArchive(p);
        if (any_archive) menuItem(menu, "E_xtract here", &mExtract, haveProgram(bsdtar));
        menuSep(menu);
        menuItem(menu, "Cu_t", &mCut, true);
        menuItem(menu, "_Copy", &mCopy, true);
        if (one_dir) menuItem(menu, "_Paste into folder", &mPasteInto, clipboard.items.len > 0);
        if (one_dir) menuItem(menu, "Open _Terminal here", &mTerminalHere, haveProgram(zterm));
        menuSep(menu);
        menuItem(menu, "Re_name…", &mRename, sel.len == 1);
        if (one_image) menuItem(menu, "Set as _wallpaper", &mSetWallpaper, true);
        menuSep(menu);
        menuItem(menu, "Move to _Trash", &mTrash, true);
        menuSep(menu);
        menuItem(menu, "P_roperties", &mProperties, sel.len == 1);
    }
    c.gtk_widget_show_all(menu);
    gtk_menu_popup_at_pointer(menu, ev);
}

fn showBackgroundMenu(ev: ?*const anyopaque) void {
    const menu = c.gtk_menu_new().?;
    if (inComputer()) {
        menuItem(menu, "_Refresh", &mRefresh, true);
        c.gtk_widget_show_all(menu);
        gtk_menu_popup_at_pointer(menu, ev);
        return;
    }
    if (inTrash()) {
        menuItem(menu, "_Empty Trash", &mEmptyTrash, true);
    } else {
        menuItem(menu, "New _Folder…", &mNewFolder, true);
        menuItem(menu, "_Paste", &mPaste, clipboard.items.len > 0);
        menuItem(menu, "Open _Terminal here", &mTerminalCwd, haveProgram(zterm));
        menuSep(menu);
        menuItem(menu, "Select _All", &mSelectAll, true);
    }
    menuSep(menu);
    menuItem(menu, "Sort by _name", &mSortName, sort_mode != .name);
    menuItem(menu, "Sort by _date (newest first)", &mSortDate, sort_mode != .date);
    menuItem(menu, "Sort by _size (biggest first)", &mSortSize, sort_mode != .size);
    menuSep(menu);
    menuItem(menu, if (show_hidden) "Hide hidden files" else "Show hidden files", &mHidden, true);
    menuItem(menu, "_Refresh", &mRefresh, true);
    c.gtk_widget_show_all(menu);
    gtk_menu_popup_at_pointer(menu, ev);
}

fn onIconPress(_: ?*c.GtkWidget, ev: ?*c.GdkEventButton, _: ?*anyopaque) callconv(.c) c.gboolean {
    const e = ev.?;
    if (e.type != c.GDK_BUTTON_PRESS) return 0;
    if (e.button == 8) { // mouse "back" button
        goBack();
        return 1;
    }
    if (e.button != 3) return 0;
    const tp = c.gtk_icon_view_get_path_at_pos(iconview, @intFromFloat(e.x), @intFromFloat(e.y));
    if (tp) |p| {
        defer c.gtk_tree_path_free(p);
        if (c.gtk_icon_view_path_is_selected(iconview, p) == 0) {
            c.gtk_icon_view_unselect_all(iconview);
            c.gtk_icon_view_select_path(iconview, p);
        }
        showItemMenu(e);
    } else {
        c.gtk_icon_view_unselect_all(iconview);
        showBackgroundMenu(e);
    }
    return 1;
}

/// Shift+F10 / Menu key: menu for the selection.
fn onPopupMenu(_: ?*c.GtkWidget, _: ?*anyopaque) callconv(.c) c.gboolean {
    const sel = selectedPaths();
    defer freePaths(sel);
    const ev = gtk_get_current_event();
    defer if (ev != null) gdk_event_free(ev);
    if (sel.len > 0) showItemMenu(ev) else showBackgroundMenu(ev);
    return 1;
}

// ---------------------------------------------------------------- keyboard

fn onKey(_: ?*c.GtkWidget, ev: ?*c.GdkEventKey, _: ?*anyopaque) callconv(.c) c.gboolean {
    const e = ev.?;
    var kv: c.guint = 0;
    var state: c.GdkModifierType = 0;
    _ = gdk_event_get_keyval(e, &kv);
    _ = gdk_event_get_state(e, &state);
    const ctrl = (state & c.GDK_CONTROL_MASK) != 0;
    const shift = (state & c.GDK_SHIFT_MASK) != 0;
    const alt = (state & c.GDK_MOD1_MASK) != 0;
    const in_search = c.gtk_widget_has_focus(search_entry) != 0;
    if (in_search) {
        if (kv == c.GDK_KEY_Escape) {
            c.gtk_entry_set_text(@ptrCast(search_entry), "");
            c.gtk_widget_grab_focus(W(iconview));
            return 1;
        }
        if (kv == c.GDK_KEY_Down or kv == c.GDK_KEY_Return) {
            c.gtk_widget_grab_focus(W(iconview));
            return 1;
        }
        return 0;
    }
    if (ctrl) switch (kv) {
        c.GDK_KEY_c => doCopy(false),
        c.GDK_KEY_x => doCopy(true),
        c.GDK_KEY_v => doPaste(cwd),
        c.GDK_KEY_a => c.gtk_icon_view_select_all(iconview),
        c.GDK_KEY_h => mHidden(null, null),
        c.GDK_KEY_f => c.gtk_widget_grab_focus(search_entry),
        c.GDK_KEY_r => mRefresh(null, null),
        c.GDK_KEY_N, c.GDK_KEY_n => if (shift) doNewFolder() else return 0,
        c.GDK_KEY_w, c.GDK_KEY_q => c.gtk_widget_destroy(window),
        else => return 0,
    } else if (alt) switch (kv) {
        c.GDK_KEY_Left => goBack(),
        c.GDK_KEY_Up => goUp(),
        c.GDK_KEY_Home => navigate(home, true),
        else => return 0,
    } else switch (kv) {
        c.GDK_KEY_Delete, c.GDK_KEY_KP_Delete => doTrash(shift),
        c.GDK_KEY_F2 => doRename(),
        c.GDK_KEY_F5 => mRefresh(null, null),
        c.GDK_KEY_BackSpace => goBack(),
        else => {
            // Typing starts a search.
            const ch = c.gdk_keyval_to_unicode(kv);
            if (ch > 32 and ch != 127) {
                c.gtk_widget_grab_focus(search_entry);
                c.gtk_editable_set_position(@ptrCast(search_entry), -1);
                return gtk_widget_event(search_entry, e);
            }
            return 0;
        },
    }
    return 1;
}

// ---------------------------------------------------------------- sidebar: places and drives

const Drive = struct {
    dev: [:0]u8,
    disk: [:0]u8,
    bytes: u64,
    fstype: [:0]u8,
    label: [:0]u8,
    mountpoint: [:0]u8,
    kind: [:0]u8,
    model: [:0]u8,
};

var drives: std.ArrayList(Drive) = .empty;
var known_devs: std.StringHashMap(void) = undefined;
var drive_rows: std.ArrayList(*c.GtkWidget) = .empty;
var drives_header: *c.GtkWidget = undefined;

fn sidebarRow(icon: *c.GdkPixbuf, text: []const u8, path: ?[]const u8) *c.GtkWidget {
    const row = c.gtk_list_box_row_new().?;
    const box = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 8).?;
    c.gtk_container_set_border_width(@ptrCast(box), 6);
    c.gtk_box_pack_start(@ptrCast(box), c.gtk_image_new_from_pixbuf(icon), 0, 0, 0);
    const tz = dupZ(text);
    defer alloc.free(tz);
    const l = label(tz.ptr);
    c.gtk_label_set_xalign(@ptrCast(l), 0);
    c.gtk_label_set_ellipsize(@ptrCast(l), c.PANGO_ELLIPSIZE_END);
    c.gtk_box_pack_start(@ptrCast(box), l, 1, 1, 0);
    c.gtk_container_add(@ptrCast(row), box);
    if (path) |p| c.g_object_set_data_full(@ptrCast(row), "path", c.g_strndup(p.ptr, p.len), c.g_free);
    return row;
}

fn sectionHeader(text: [*:0]const u8) *c.GtkWidget {
    const row = c.gtk_list_box_row_new().?;
    const l = label(text);
    c.gtk_label_set_xalign(@ptrCast(l), 0);
    addClass(l, "sidebar-heading");
    c.gtk_container_add(@ptrCast(row), l);
    c.gtk_list_box_row_set_selectable(@ptrCast(row), 0);
    c.gtk_list_box_row_set_activatable(@ptrCast(row), 0);
    return row;
}

fn addPlace(icon: *c.GdkPixbuf, text: []const u8, path: []const u8) void {
    c.gtk_container_add(@ptrCast(sidebar), sidebarRow(icon, text, path));
}

fn selectSidebarFor(path: []const u8) void {
    // Highlight the closest sidebar place that contains `path`.
    var best: ?*c.GtkListBoxRow = null;
    var best_len: usize = 0;
    var i: c_int = 0;
    while (c.gtk_list_box_get_row_at_index(sidebar, i)) |row| : (i += 1) {
        const p = c.g_object_get_data(@ptrCast(row), "path") orelse continue;
        const ps = span(@ptrCast(p));
        if (isUnder(path, ps) and ps.len >= best_len) {
            best = row;
            best_len = ps.len;
        }
    }
    if (best) |b| c.gtk_list_box_select_row(sidebar, b) else c.gtk_list_box_unselect_all(sidebar);
}

fn onSidebarActivated(_: ?*c.GtkListBox, row: ?*c.GtkListBoxRow, _: ?*anyopaque) callconv(.c) void {
    if (c.g_object_get_data(@ptrCast(row), "dev")) |dev| {
        openDrive(span(@ptrCast(dev)));
        return;
    }
    const p = c.g_object_get_data(@ptrCast(row), "path") orelse return;
    navigate(span(@ptrCast(p)), true);
}

fn runZmount(args: []const []const u8, out: *?[:0]u8, err_out: *?[:0]u8) bool {
    const zm = zmount_path orelse return false;
    var argv: [6:null]?[*:0]const u8 = .{null} ** 6;
    argv[0] = zm.ptr;
    var tmp: [4][:0]u8 = undefined;
    for (args, 0..) |a, i| {
        tmp[i] = dupZ(a);
        argv[i + 1] = tmp[i].ptr;
    }
    defer for (args, 0..) |_, i| alloc.free(tmp[i]);
    var so: [*c]u8 = null;
    var se: [*c]u8 = null;
    var status: c_int = 0;
    if (c.g_spawn_sync(null, @ptrCast(&argv), null, 0, null, null, &so, &se, &status, null) == 0) return false;
    defer c.g_free(so);
    defer c.g_free(se);
    out.* = dupZ(std.mem.trim(u8, span(so), "\n"));
    err_out.* = dupZ(std.mem.trim(u8, span(se), "\n"));
    return status == 0;
}

fn driveTitle(d: *const Drive) [:0]u8 {
    var sb: [32]u8 = undefined;
    const size = humanSize(d.bytes, &sb);
    if (std.mem.eql(u8, d.kind, "cd")) {
        if (d.bytes == 0) return dupZ("DVD drive (no disc)");
        if (d.label.len > 0) return fmtZ("DVD: {s}", .{d.label});
        return dupZ("DVD drive");
    }
    if (d.label.len > 0) return fmtZ("{s} ({s})", .{ d.label, size });
    if (std.mem.eql(u8, d.kind, "sd")) return fmtZ("SD card ({s})", .{size});
    if (d.model.len > 0) return fmtZ("{s} ({s})", .{ d.model, size });
    return fmtZ("{s} drive ({s})", .{ if (std.mem.eql(u8, d.kind, "usb")) "USB" else "External", size });
}

fn freeDrives() void {
    for (drives.items) |d| {
        inline for (.{ "dev", "disk", "fstype", "label", "mountpoint", "kind", "model" }) |f| alloc.free(@field(d, f));
    }
    drives.clearRetainingCapacity();
}

fn refreshDrives() void {
    var out: ?[:0]u8 = null;
    var err: ?[:0]u8 = null;
    const ok = runZmount(&.{"list"}, &out, &err);
    defer if (out) |o| alloc.free(o);
    defer if (err) |e| alloc.free(e);
    freeDrives();
    if (ok) {
        var lines = std.mem.splitScalar(u8, out.?, '\n');
        while (lines.next()) |line| {
            if (line.len == 0) continue;
            var f: [8][]const u8 = .{""} ** 8;
            var it = std.mem.splitScalar(u8, line, '\t');
            var i: usize = 0;
            while (it.next()) |x| : (i += 1) {
                if (i < 8) f[i] = x;
            }
            if (i < 8) continue;
            drives.append(alloc, .{
                .dev = dupZ(f[0]),
                .disk = dupZ(f[1]),
                .bytes = std.fmt.parseInt(u64, f[2], 10) catch 0,
                .fstype = dupZ(f[3]),
                .label = dupZ(f[4]),
                .mountpoint = dupZ(f[5]),
                .kind = dupZ(f[6]),
                .model = dupZ(f[7]),
            }) catch {};
        }
    }
    // Rebuild the drive rows.
    for (drive_rows.items) |r| c.gtk_widget_destroy(r);
    drive_rows.clearRetainingCapacity();
    c.gtk_widget_set_visible(drives_header, @intFromBool(drives.items.len > 0));
    for (drives.items) |*d| {
        const icon = drawDrive(20, d.kind);
        defer c.g_object_unref(icon);
        const title = driveTitle(d);
        defer alloc.free(title);
        const row = sidebarRow(icon, title, if (d.mountpoint.len > 0) d.mountpoint else null);
        c.g_object_set_data_full(@ptrCast(row), "dev", c.g_strdup(d.dev.ptr), c.g_free);
        const box = c.gtk_bin_get_child(@ptrCast(row));
        if (d.mountpoint.len > 0) {
            const ej = c.gtk_button_new_with_label("⏏").?;
            c.gtk_button_set_relief(@ptrCast(ej), c.GTK_RELIEF_NONE);
            c.gtk_widget_set_tooltip_text(ej, "Safely remove");
            c.g_object_set_data_full(@ptrCast(ej), "dev", c.g_strdup(d.dev.ptr), c.g_free);
            sig(ej, "clicked", &onEject, null);
            c.gtk_box_pack_end(@ptrCast(box), ej, 0, 0, 0);
        }
        c.gtk_widget_show_all(row);
        c.gtk_container_add(@ptrCast(sidebar), row);
        drive_rows.append(alloc, row) catch {};
    }
    selectSidebarFor(cwd);
    if (inComputer()) loadFolder();
}

fn findDrive(dev: []const u8) ?*Drive {
    for (drives.items) |*d| if (std.mem.eql(u8, d.dev, dev)) return d;
    return null;
}

/// Mount (if needed) and open a drive.
fn openDrive(dev: []const u8) void {
    const devz = dupZ(dev);
    defer alloc.free(devz);
    var out: ?[:0]u8 = null;
    var err: ?[:0]u8 = null;
    const ok = runZmount(&.{ "mount", devz }, &out, &err);
    defer if (out) |o| alloc.free(o);
    defer if (err) |e| alloc.free(e);
    if (!ok or out == null or out.?.len == 0) {
        const detail = if (err) |e| fmtZ("{s}", .{e}) else dupZ("The drive couldn't be read.");
        defer alloc.free(detail);
        message("This drive can't be opened.", detail);
        refreshDrives();
        return;
    }
    const mp = dupZ(out.?);
    defer alloc.free(mp);
    refreshDrives();
    navigate(mp, true);
}

fn onEject(btn: ?*c.GtkButton, _: ?*anyopaque) callconv(.c) void {
    const devp = c.g_object_get_data(@ptrCast(btn), "dev") orelse return;
    const dev = dupZ(span(@ptrCast(devp)));
    defer alloc.free(dev);
    // Rebuild after the click returns: the button itself may be destroyed by a refresh.
    ejectDev(dev);
}

fn ejectDev(dev_in: []const u8) void {
    const dev = dupZ(dev_in);
    defer alloc.free(dev);
    const d = findDrive(dev) orelse return;
    const title = driveTitle(d);
    defer alloc.free(title);
    // Leave the drive's folders first, or the drive stays busy.
    var leave = false;
    for (drives.items) |*o| {
        if (std.mem.eql(u8, o.disk, d.disk) and o.mountpoint.len > 0 and isUnder(cwd, o.mountpoint)) leave = true;
    }
    if (leave) navigate(home, true);
    if (monitor) |m| {
        _ = c.g_file_monitor_cancel(m);
        c.g_object_unref(m);
        monitor = null;
    }
    if (op_running) return message("Please wait.", "Files are still being copied.");
    c.gtk_label_set_text(@ptrCast(status_label), "Finishing writing to the drive…");
    while (c.gtk_events_pending() != 0) _ = c.gtk_main_iteration();
    var out: ?[:0]u8 = null;
    var err: ?[:0]u8 = null;
    const ok = runZmount(&.{ "eject", dev }, &out, &err);
    defer if (out) |o| alloc.free(o);
    defer if (err) |e| alloc.free(e);
    watchFolder();
    refreshDrives();
    if (ok) {
        const t = fmtZ("You can now unplug {s}.", .{title});
        defer alloc.free(t);
        c.gtk_label_set_text(@ptrCast(status_label), t.ptr);
    } else {
        const busy = err != null and std.mem.indexOf(u8, err.?, "busy") != null;
        message("The drive can't be removed yet.", if (busy) "A file on it is still open. Close it (for example in Firefox) and try again." else "Something went wrong. Wait a moment and try again.");
    }
}

// Hot-plug: the kernel announces new disks on a netlink socket (no udev needed).
var uevent_timer: c.guint = 0;

fn onUevent(fd: c_int, _: c.GIOCondition, _: ?*anyopaque) callconv(.c) c.gboolean {
    var buf: [8192]u8 = undefined;
    var block = false;
    while (true) {
        const n = std.posix.recv(fd, &buf, 0) catch break;
        if (n == 0) break;
        if (std.mem.indexOf(u8, buf[0..n], "SUBSYSTEM=block") != null) block = true;
    }
    if (block and uevent_timer == 0) uevent_timer = c.g_timeout_add(800, onDrivesChanged, null);
    return 1;
}

fn onDrivesChanged(_: ?*anyopaque) callconv(.c) c.gboolean {
    uevent_timer = 0;
    refreshDrives();
    // Open newly plugged-in drives right away (mount only; don't jump away from
    // what she's looking at, unless she's at Home).
    var newest: ?[:0]u8 = null;
    for (drives.items) |*d| {
        if (known_devs.contains(d.dev)) continue;
        known_devs.put(alloc.dupe(u8, d.dev) catch continue, {}) catch {};
        if (d.mountpoint.len == 0 and d.fstype.len > 0) {
            var out: ?[:0]u8 = null;
            var err: ?[:0]u8 = null;
            if (runZmount(&.{ "mount", d.dev }, &out, &err)) {
                if (newest) |n| alloc.free(n);
                newest = out;
            } else if (out) |o| alloc.free(o);
            if (err) |e| alloc.free(e);
        }
    }
    if (newest) |n| {
        defer alloc.free(n);
        refreshDrives();
        const t = fmtZ("Drive connected: {s}", .{baseName(n)});
        defer alloc.free(t);
        c.gtk_label_set_text(@ptrCast(status_label), t.ptr);
        if (std.mem.eql(u8, cwd, home)) navigate(n, true);
    }
    // Forget unplugged drives so they auto-open again next time.
    var it = known_devs.keyIterator();
    var gone: std.ArrayList([]const u8) = .empty;
    defer gone.deinit(alloc);
    while (it.next()) |k| if (findDrive(k.*) == null) gone.append(alloc, k.*) catch {};
    for (gone.items) |k| {
        _ = known_devs.remove(k);
        alloc.free(k);
    }
    // If the folder we're in disappeared (drive pulled out), go home.
    if (!inComputer()) std.fs.accessAbsolute(cwd, .{}) catch navigate(home, false);
    return 0;
}

fn watchUevents() void {
    const fd = std.posix.socket(std.os.linux.AF.NETLINK, std.os.linux.SOCK.DGRAM | std.os.linux.SOCK.CLOEXEC | std.os.linux.SOCK.NONBLOCK, 15) catch return;
    var addr = std.os.linux.sockaddr.nl{ .pid = 0, .groups = 1 };
    std.posix.bind(fd, @ptrCast(&addr), @sizeOf(@TypeOf(addr))) catch {
        std.posix.close(fd);
        return;
    };
    _ = c.g_unix_fd_add(fd, c.G_IO_IN, onUevent, null);
}

// ---------------------------------------------------------------- window

const css =
    \\.sidebar { background-color: #f3f4f6; }
    \\.sidebar row { border-radius: 8px; margin: 1px 6px; }
    \\.sidebar row:selected { background-color: #dbe7fb; color: #1d3f7a; }
    \\.sidebar-heading { font-weight: bold; font-size: 0.85em; color: #6b7280; margin: 12px 12px 2px 12px; }
    \\iconview { background-color: #ffffff; }
    \\iconview:selected { background-color: #dbe7fb; color: #1d3f7a; border-radius: 8px; }
    \\.statusbar { padding: 4px 10px; border-top: 1px solid #e5e7eb; background-color: #fafafa; }
    \\.empty { font-size: 1.2em; color: #9ca3af; }
    \\.trashbar { padding: 6px 10px; background-color: #fff7e6; border-bottom: 1px solid #f0d9a8; }
;

fn onBack(_: ?*c.GtkButton, _: ?*anyopaque) callconv(.c) void {
    goBack();
}
fn onUp(_: ?*c.GtkButton, _: ?*anyopaque) callconv(.c) void {
    goUp();
}
fn onEmptyTrashBtn(_: ?*c.GtkButton, _: ?*anyopaque) callconv(.c) void {
    doEmptyTrash();
}
fn onMenuBtn(btn: ?*c.GtkButton, _: ?*anyopaque) callconv(.c) void {
    const menu = c.gtk_menu_new().?;
    menuItem(menu, "New _Folder…", &mNewFolder, !inTrash());
    menuItem(menu, "_Paste", &mPaste, clipboard.items.len > 0 and !inTrash());
    menuItem(menu, "Open _Terminal here", &mTerminalCwd, !inTrash() and !inComputer() and haveProgram(zterm));
    menuSep(menu);
    menuItem(menu, "Sort by _name", &mSortName, sort_mode != .name);
    menuItem(menu, "Sort by _date (newest first)", &mSortDate, sort_mode != .date);
    menuItem(menu, "Sort by _size (biggest first)", &mSortSize, sort_mode != .size);
    menuItem(menu, if (show_hidden) "Hide hidden files" else "Show hidden files", &mHidden, true);
    menuSep(menu);
    menuItem(menu, "_Disks and formatting (GParted)…", &mGparted, true);
    c.gtk_widget_show_all(menu);
    gtk_menu_popup_at_widget(menu, btn, c.GDK_GRAVITY_SOUTH_EAST, c.GDK_GRAVITY_NORTH_EAST, null);
}

fn ensureUserDirs() void {
    for ([_][]const u8{ "Documents", "Pictures", "Downloads", "Music", "Videos" }) |d| {
        const p = joinZ(home, d);
        defer alloc.free(p);
        std.fs.makeDirAbsolute(p) catch {};
    }
    std.fs.cwd().makePath(trash_files) catch {};
    std.fs.cwd().makePath(trash_info) catch {};
    std.fs.cwd().makePath(thumb_dir) catch {};
}

fn buildWindow() void {
    window = c.gtk_window_new(c.GTK_WINDOW_TOPLEVEL).?;
    c.gtk_window_set_default_size(@ptrCast(window), 1040, 640);
    c.gtk_window_set_icon_name(@ptrCast(window), "zfiles");
    sig(window, "destroy", &c.gtk_main_quit, null);
    sig(window, "key-press-event", &onKey, null);

    const prov = c.gtk_css_provider_new();
    _ = c.gtk_css_provider_load_from_data(prov, css, css.len, null);
    c.gtk_style_context_add_provider_for_screen(c.gdk_screen_get_default(), @ptrCast(prov), c.GTK_STYLE_PROVIDER_PRIORITY_APPLICATION);

    // Title bar: back, up | folder name + path | search, menu
    header = c.gtk_header_bar_new().?;
    c.gtk_header_bar_set_show_close_button(@ptrCast(header), 1);
    back_btn = c.gtk_button_new_from_icon_name("go-previous", c.GTK_ICON_SIZE_BUTTON).?;
    up_btn = c.gtk_button_new_from_icon_name("go-up", c.GTK_ICON_SIZE_BUTTON).?;
    c.gtk_widget_set_tooltip_text(back_btn, "Back");
    c.gtk_widget_set_tooltip_text(up_btn, "Up to the folder that holds this one");
    sig(back_btn, "clicked", &onBack, null);
    sig(up_btn, "clicked", &onUp, null);
    c.gtk_header_bar_pack_start(@ptrCast(header), back_btn);
    c.gtk_header_bar_pack_start(@ptrCast(header), up_btn);
    const menu_btn = c.gtk_button_new_from_icon_name("open-menu-symbolic", c.GTK_ICON_SIZE_BUTTON).?;
    c.gtk_widget_set_tooltip_text(menu_btn, "More");
    sig(menu_btn, "clicked", &onMenuBtn, null);
    c.gtk_header_bar_pack_end(@ptrCast(header), menu_btn);
    search_entry = c.gtk_search_entry_new().?;
    c.gtk_entry_set_placeholder_text(@ptrCast(search_entry), "Find in this folder");
    c.gtk_entry_set_width_chars(@ptrCast(search_entry), 20);
    sig(search_entry, "changed", &onSearchChanged, null);
    c.gtk_header_bar_pack_end(@ptrCast(header), search_entry);
    c.gtk_window_set_titlebar(@ptrCast(window), header);

    const paned = c.gtk_paned_new(c.GTK_ORIENTATION_HORIZONTAL).?;

    // Sidebar
    sidebar = @ptrCast(c.gtk_list_box_new().?);
    addClass(W(sidebar), "sidebar");
    sig(sidebar, "row-activated", &onSidebarActivated, null);
    c.gtk_container_add(@ptrCast(sidebar), sectionHeader("Places"));
    addPlace(computer_small, "My Computer", COMPUTER);
    addPlace(home_small, "Home", home);
    const places = [_][2][]const u8{ .{ "Documents", "Documents" }, .{ "Pictures", "Pictures" }, .{ "Downloads", "Downloads" }, .{ "Music", "Music" }, .{ "Videos", "Videos" } };
    for (places) |pl| {
        const p = joinZ(home, pl[1]);
        defer alloc.free(p);
        addPlace(folder_small, pl[0], p);
    }
    addPlace(trash_small, "Trash", trash_files);
    drives_header = sectionHeader("Drives");
    c.gtk_container_add(@ptrCast(sidebar), drives_header);
    const side_scroll = c.gtk_scrolled_window_new(null, null).?;
    c.gtk_scrolled_window_set_policy(@ptrCast(side_scroll), c.GTK_POLICY_NEVER, c.GTK_POLICY_AUTOMATIC);
    c.gtk_container_add(@ptrCast(side_scroll), W(sidebar));
    c.gtk_widget_set_size_request(side_scroll, 190, -1);
    addClass(side_scroll, "sidebar");
    c.gtk_paned_pack1(@ptrCast(paned), side_scroll, 0, 0);

    // Files
    const types = [_]c.GType{ c.gdk_pixbuf_get_type(), G_TYPE_STRING, G_TYPE_STRING, G_TYPE_BOOLEAN, G_TYPE_INT64, G_TYPE_INT64, G_TYPE_INT };
    store = c.gtk_list_store_newv(types.len, @constCast(&types)).?;
    filter_model = c.gtk_tree_model_filter_new(@ptrCast(store), null).?;
    c.gtk_tree_model_filter_set_visible_func(@ptrCast(@alignCast(filter_model)), filterVisible, null, null);
    iconview = @ptrCast(c.gtk_icon_view_new_with_model(filter_model).?);
    c.gtk_icon_view_set_pixbuf_column(iconview, COL_ICON);
    c.gtk_icon_view_set_text_column(iconview, COL_NAME);
    c.gtk_icon_view_set_selection_mode(iconview, c.GTK_SELECTION_MULTIPLE);
    c.gtk_icon_view_set_item_width(iconview, 112);
    c.gtk_icon_view_set_column_spacing(iconview, 6);
    c.gtk_icon_view_set_row_spacing(iconview, 6);
    c.gtk_icon_view_set_margin(iconview, 12);
    sig(iconview, "item-activated", &onItemActivated, null);
    sig(iconview, "selection-changed", &onSelectionChanged, null);
    sig(iconview, "button-press-event", &onIconPress, null);
    sig(iconview, "popup-menu", &onPopupMenu, null);
    const scroll = c.gtk_scrolled_window_new(null, null).?;
    c.gtk_container_add(@ptrCast(scroll), W(iconview));

    empty_label = label("");
    addClass(empty_label, "empty");
    const empty_ev = c.gtk_event_box_new().?;
    c.gtk_container_add(@ptrCast(empty_ev), empty_label);
    sig(empty_ev, "button-press-event", &onEmptyPress, null);
    view_stack = c.gtk_stack_new().?;
    c.gtk_stack_add_named(@ptrCast(view_stack), scroll, "files");
    c.gtk_stack_add_named(@ptrCast(view_stack), empty_ev, "empty");

    trash_bar = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 8).?;
    addClass(trash_bar, "trashbar");
    const tl = label("Items in the Trash can be restored with a right-click.");
    c.gtk_label_set_xalign(@ptrCast(tl), 0);
    c.gtk_box_pack_start(@ptrCast(trash_bar), tl, 1, 1, 0);
    const empty_btn = c.gtk_button_new_with_label("Empty Trash").?;
    sig(empty_btn, "clicked", &onEmptyTrashBtn, null);
    c.gtk_box_pack_end(@ptrCast(trash_bar), empty_btn, 0, 0, 0);

    // Status bar: info | progress + cancel | free space
    const status = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 10).?;
    addClass(status, "statusbar");
    status_label = label("");
    c.gtk_label_set_xalign(@ptrCast(status_label), 0);
    c.gtk_label_set_ellipsize(@ptrCast(status_label), c.PANGO_ELLIPSIZE_MIDDLE);
    c.gtk_box_pack_start(@ptrCast(status), status_label, 1, 1, 0);
    progress_box = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 6).?;
    progress_bar = c.gtk_progress_bar_new().?;
    c.gtk_progress_bar_set_show_text(@ptrCast(progress_bar), 1);
    c.gtk_widget_set_size_request(progress_bar, 220, -1);
    c.gtk_widget_set_valign(progress_bar, c.GTK_ALIGN_CENTER);
    const cancel = c.gtk_button_new_with_label("Cancel").?;
    sig(cancel, "clicked", &onCancelOp, null);
    c.gtk_box_pack_start(@ptrCast(progress_box), progress_bar, 0, 0, 0);
    c.gtk_box_pack_start(@ptrCast(progress_box), cancel, 0, 0, 0);
    c.gtk_box_pack_start(@ptrCast(status), progress_box, 0, 0, 0);
    free_label = label("");
    c.gtk_box_pack_end(@ptrCast(status), free_label, 0, 0, 0);

    const right = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 0).?;
    c.gtk_box_pack_start(@ptrCast(right), trash_bar, 0, 0, 0);
    computer_bar = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 8).?;
    addClass(computer_bar, "trashbar");
    computer_hint = label("");
    c.gtk_box_pack_start(@ptrCast(computer_bar), computer_hint, 0, 0, 0);
    computer_eject_box = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 6).?;
    c.gtk_box_pack_start(@ptrCast(computer_bar), computer_eject_box, 1, 1, 0);
    c.gtk_box_pack_start(@ptrCast(right), computer_bar, 0, 0, 0);
    c.gtk_box_pack_start(@ptrCast(right), view_stack, 1, 1, 0);
    c.gtk_box_pack_start(@ptrCast(right), status, 0, 0, 0);
    c.gtk_paned_pack2(@ptrCast(paned), right, 1, 0);
    c.gtk_container_add(@ptrCast(window), paned);

    c.gtk_widget_show_all(window);
    c.gtk_widget_hide(progress_box);
    c.gtk_widget_hide(trash_bar);
    c.gtk_widget_hide(computer_bar);
}

fn onEmptyPress(_: ?*c.GtkWidget, ev: ?*c.GdkEventButton, _: ?*anyopaque) callconv(.c) c.gboolean {
    if (ev.?.button == 3) showBackgroundMenu(ev);
    return 1;
}

// ---------------------------------------------------------------- zoo-ask

fn zooAsk(args: []const [:0]const u8) u8 {
    var password = false;
    var question: [:0]const u8 = "Allow this program to make changes to the computer?";
    for (args) |a| {
        if (std.mem.eql(u8, a, "--password")) password = true else question = a;
    }
    const d = c.gtk_dialog_new().?;
    c.gtk_window_set_title(@ptrCast(d), if (password) "Password needed" else "Allow changes?");
    c.gtk_window_set_keep_above(@ptrCast(d), 1);
    c.gtk_window_set_position(@ptrCast(d), c.GTK_WIN_POS_CENTER);
    c.gtk_window_set_resizable(@ptrCast(d), 0);
    const area = c.gtk_dialog_get_content_area(@ptrCast(d));
    c.gtk_container_set_border_width(@ptrCast(area), 18);
    c.gtk_box_set_spacing(@ptrCast(area), 12);
    const q = label(question.ptr);
    c.gtk_label_set_line_wrap(@ptrCast(q), 1);
    c.gtk_label_set_max_width_chars(@ptrCast(q), 48);
    c.gtk_label_set_xalign(@ptrCast(q), 0);
    addClass(q, "title");
    c.gtk_container_add(@ptrCast(area), q);
    var entry: ?*c.GtkWidget = null;
    if (password) {
        const e = c.gtk_entry_new().?;
        c.gtk_entry_set_visibility(@ptrCast(e), 0);
        c.gtk_entry_set_input_purpose(@ptrCast(e), c.GTK_INPUT_PURPOSE_PASSWORD);
        c.gtk_entry_set_activates_default(@ptrCast(e), 1);
        c.gtk_entry_set_placeholder_text(@ptrCast(e), "Password");
        c.gtk_container_add(@ptrCast(area), e);
        entry = e;
    }
    _ = c.gtk_dialog_add_button(@ptrCast(d), if (password) "Cancel" else "No", c.GTK_RESPONSE_CANCEL);
    const yes = c.gtk_dialog_add_button(@ptrCast(d), if (password) "OK" else "Yes", c.GTK_RESPONSE_ACCEPT);
    addClass(yes, "suggested-action");
    c.gtk_dialog_set_default_response(@ptrCast(d), c.GTK_RESPONSE_ACCEPT);
    c.gtk_widget_show_all(d);
    if (entry) |e| c.gtk_widget_grab_focus(e);
    snapshotLater();
    const r = c.gtk_dialog_run(@ptrCast(d));
    if (r != c.GTK_RESPONSE_ACCEPT) return 1;
    if (entry) |e| {
        const pw = span(c.gtk_entry_get_text(@ptrCast(e)));
        var w = std.fs.File.stdout().writer(&.{});
        w.interface.print("{s}\n", .{pw}) catch return 1;
    }
    return 0;
}

// ---------------------------------------------------------------- testing hook

/// ZFILES_SNAPSHOT=/tmp/x.png: after ZFILES_SNAPSHOT_DELAY ms (default 1500), save
/// every window as PNG (x.png, x-1.png, ...) and quit. Used for headless tests.
fn snapshotLater() void {
    if (std.posix.getenv("ZFILES_SNAPSHOT") == null) return;
    const delay = std.fmt.parseInt(c.guint, std.posix.getenv("ZFILES_SNAPSHOT_DELAY") orelse "1500", 10) catch 1500;
    _ = c.g_timeout_add(delay, snapshotNow, null);
}

fn snapshotNow(_: ?*anyopaque) callconv(.c) c.gboolean {
    const base = std.posix.getenv("ZFILES_SNAPSHOT").?;
    const list = c.gtk_window_list_toplevels();
    defer c.g_list_free(list);
    var l = list;
    var i: usize = 0;
    while (l) |node| : (l = node.*.next) {
        const w: *c.GtkWidget = @ptrCast(@alignCast(node.*.data.?));
        if (c.gtk_widget_get_visible(w) == 0 or c.gtk_widget_get_mapped(w) == 0) continue;
        if (c.gtk_window_get_window_type(@ptrCast(w)) != c.GTK_WINDOW_TOPLEVEL) continue;
        const aw = c.gtk_widget_get_allocated_width(w);
        const ah = c.gtk_widget_get_allocated_height(w);
        const s = c.cairo_image_surface_create(c.CAIRO_FORMAT_ARGB32, aw, ah);
        const cr = c.cairo_create(s);
        c.gtk_widget_draw(w, cr);
        c.cairo_destroy(cr);
        const name = if (i == 0) fmtZ("{s}", .{base}) else fmtZ("{s}-{d}.png", .{ base[0 .. base.len - 4], i });
        defer alloc.free(name);
        _ = c.cairo_surface_write_to_png(s, name.ptr);
        c.cairo_surface_destroy(s);
        i += 1;
    }
    // Optional scripted step before the next snapshot (ZFILES_TEST=menu|viewer).
    std.process.exit(0);
}

// ---------------------------------------------------------------- scripted self-test

var test_mode = false;
var test_step: usize = 0;

fn testCheck(ok: bool, what: []const u8) void {
    std.debug.print("TEST {s}: {s}\n", .{ if (ok) "ok  " else "FAIL", what });
    if (!ok) test_failed = true;
}
var test_failed = false;

fn exists(p: []const u8) bool {
    std.fs.accessAbsolute(p, .{}) catch return false;
    return true;
}

/// ZFILES_TEST=1: copy, cut/paste, rename-free names, trash, restore, empty trash, folder copy.
fn testTick(_: ?*anyopaque) callconv(.c) c.gboolean {
    if (op_running) return 1;
    const pics = joinZ(home, "Pictures");
    defer alloc.free(pics);
    const docs = joinZ(home, "Documents");
    defer alloc.free(docs);
    const p = struct {
        fn in(dir: []const u8, n: []const u8) [:0]u8 {
            return joinZ(dir, n);
        }
    };
    test_step += 1;
    switch (test_step) {
        1 => {
            navigate(pics, true);
            selectPath(p.in(pics, "IMG_1.jpg"));
            selectPath(p.in(pics, "Trip"));
            doCopy(false);
            navigate(docs, true);
            doPaste(cwd);
        },
        2 => {
            testCheck(exists(p.in(docs, "IMG_1.jpg")), "copy file");
            testCheck(exists(p.in(docs, "Trip/phone-rotated.jpg")), "copy folder recursively");
            doPaste(cwd); // again: must not overwrite
        },
        3 => {
            testCheck(exists(p.in(docs, "IMG_1 (2).jpg")), "paste twice makes 'IMG_1 (2).jpg'");
            testCheck(exists(p.in(docs, "Trip (2)")), "paste folder twice makes 'Trip (2)'");
            c.gtk_icon_view_unselect_all(iconview);
            selectPath(p.in(docs, "IMG_1 (2).jpg"));
            doCopy(true);
            navigate(pics, true);
            doPaste(cwd);
        },
        4 => {
            testCheck(exists(p.in(pics, "IMG_1 (2).jpg")) and !exists(p.in(docs, "IMG_1 (2).jpg")), "cut + paste moves");
            testCheck(clipboard.items.len == 0, "clipboard cleared after move");
            c.gtk_icon_view_unselect_all(iconview);
            selectPath(p.in(pics, "IMG_1 (2).jpg"));
            doTrash(false);
        },
        5 => {
            testCheck(!exists(p.in(pics, "IMG_1 (2).jpg")), "trash removes from folder");
            testCheck(exists(p.in(trash_files, "IMG_1 (2).jpg")), "item is in Trash");
            navigate(trash_files, true);
            selectPath(p.in(trash_files, "IMG_1 (2).jpg"));
            doRestore();
            testCheck(exists(p.in(pics, "IMG_1 (2).jpg")), "restore puts it back");
            navigate(pics, true);
            c.gtk_icon_view_unselect_all(iconview);
            selectPath(p.in(pics, "IMG_1 (2).jpg"));
            doTrash(false);
        },
        6 => {
            navigate(trash_files, true);
            doEmptyTrash();
        },
        7 => {
            var d = std.fs.openDirAbsolute(trash_files, .{ .iterate = true }) catch unreachable;
            defer d.close();
            var it = d.iterate();
            testCheck((it.next() catch null) == null, "empty trash");
            navigate(docs, true);
            c.gtk_icon_view_unselect_all(iconview);
            selectPath(p.in(docs, "Trip (2)"));
            doTrash(true); // permanent delete (auto-confirmed in test)
        },
        8 => {
            testCheck(!exists(p.in(docs, "Trip (2)")), "delete for good");
            // copy folder into itself must be refused
            navigate(pics, true);
            c.gtk_icon_view_unselect_all(iconview);
            selectPath(p.in(pics, "Trip"));
            doCopy(false);
            const trip = p.in(pics, "Trip");
            doPaste(trip);
        },
        9 => {
            testCheck(!exists(p.in(pics, "Trip/Trip")), "no folder copied into itself");
            c.gtk_entry_set_text(@ptrCast(search_entry), "img_1");
            const n = c.gtk_tree_model_iter_n_children(filter_model, null);
            testCheck(n == 3, "search 'img_1' shows IMG_1, IMG_10, IMG_11");
            c.gtk_entry_set_text(@ptrCast(search_entry), "");
            std.debug.print("TEST done: {s}\n", .{if (test_failed) "FAILED" else "all passed"});
            std.process.exit(if (test_failed) 1 else 0);
        },
        else => {},
    }
    return 1;
}

// ---------------------------------------------------------------- main

pub fn main() u8 {
    var args_list: std.ArrayList([:0]const u8) = .empty;
    var ai = std.process.args();
    while (ai.next()) |a| args_list.append(alloc, a) catch {};
    const args = args_list.items;
    if (args.len > 2 and std.mem.eql(u8, args[1], "--render-icon")) {
        // Build-time: the app icon (a folder) as a 128 px PNG for the dock.
        const pb = drawFolder(128, rgb(0x5b9bd5));
        return if (c.gdk_pixbuf_save(pb, args[2].ptr, "png", null, @as(?*anyopaque, null)) != 0) 0 else 1;
    }
    var argc: c_int = 0;
    // Wayland app_id: the desktop matches Files windows by "zfiles".
    c.g_set_prgname(if (std.mem.eql(u8, baseName(args[0]), "zoo-ask")) "zoo-ask" else "zfiles");
    c.gtk_init(&argc, null);

    const prog = baseName(args[0]);
    if (std.mem.eql(u8, prog, "zoo-ask")) return zooAsk(args[1..]);
    if (args.len > 1 and std.mem.eql(u8, args[1], "ask")) return zooAsk(args[2..]);

    home = dupZ(std.posix.getenv("HOME") orelse "/root");
    const data_home = if (std.posix.getenv("XDG_DATA_HOME")) |x| dupZ(x) else fmtZ("{s}/.local/share", .{home});
    trash_files = fmtZ("{s}/Trash/files", .{data_home});
    trash_info = fmtZ("{s}/Trash/info", .{data_home});
    thumb_dir = fmtZ("{s}/.cache/zfiles/thumbs", .{home});
    search_text = dupZ("");
    ensureUserDirs();

    if (c.g_find_program_in_path("zmount")) |z| {
        zmount_path = dupZ(std.mem.span(z));
        c.g_free(z);
    }

    // Image types this system can show: whatever gdk-pixbuf has loaders for.
    image_exts = std.StringHashMap(void).init(alloc);
    const formats = c.gdk_pixbuf_get_formats();
    var fl = formats;
    while (fl) |node| : (fl = node.*.next) {
        const fmt: *c.GdkPixbufFormat = @ptrCast(node.*.data.?);
        const exts = c.gdk_pixbuf_format_get_extensions(fmt);
        defer c.g_strfreev(exts);
        var i: usize = 0;
        while (exts[i] != null) : (i += 1) {
            const e = span(exts[i]);
            // Skip formats that aren't photos/pictures people have.
            if (std.mem.eql(u8, e, "ani") or std.mem.eql(u8, e, "xpm") or std.mem.eql(u8, e, "xbm") or std.mem.eql(u8, e, "pnm") or std.mem.eql(u8, e, "pbm") or std.mem.eql(u8, e, "pgm") or std.mem.eql(u8, e, "ppm") or std.mem.eql(u8, e, "tga") or std.mem.eql(u8, e, "qtif") or std.mem.eql(u8, e, "qif") or std.mem.eql(u8, e, "icns")) continue;
            image_exts.put(alloc.dupe(u8, e) catch continue, {}) catch {};
        }
    }
    c.g_slist_free(formats);

    icon_cache = std.StringHashMap(*c.GdkPixbuf).init(alloc);
    known_devs = std.StringHashMap(void).init(alloc);
    folder_icon = drawFolder(ICON, rgb(0x5b9bd5));
    folder_small = drawFolder(20, rgb(0x5b9bd5));
    home_small = drawFolder(20, rgb(0xe0a63b));
    trash_small = drawTrash(20);
    home_big = drawFolder(ICON, rgb(0xe0a63b));
    computer_small = drawDrive(20, "disk");

    thumb_queue = c.g_async_queue_new().?;
    // Two decoders: the N4020 has two cores; the UI stays on the main thread.
    for (0..2) |_| {
        const t = std.Thread.spawn(.{}, thumbWorker, .{}) catch break;
        t.detach();
    }

    // Start folder (or file) from the command line, e.g. Exec=zfiles %U.
    var start: []const u8 = home;
    var open_file: ?[:0]u8 = null;
    var paste_dir: ?[:0]u8 = null;
    if (args.len > 2 and std.mem.eql(u8, args[1], "--open")) {
        // open the file with its app, no Files window
        open_only = true;
        const abs = std.fs.cwd().realpathAlloc(alloc, args[2]) catch {
            message("That file is gone.", "It may have been moved or deleted.");
            return 1;
        };
        const kind = kindOf(baseName(abs), false);
        const st = std.fs.cwd().statFile(abs) catch null;
        if (st != null and st.?.kind == .directory) {
            open_only = false;
            start = abs;
        } else if (kind == .image) {
            openViewer(abs);
            c.gtk_main();
            return 0;
        } else {
            openExternal(abs);
            return 0;
        }
    } else if (args.len > 2 and std.mem.eql(u8, args[1], "--paste-into")) {
        paste_dir = dupZ(args[2]);
        start = args[2];
        paste_only = true;
    } else if (args.len > 1) {
        var a: []const u8 = args[1];
        if (std.mem.eql(u8, a, COMPUTER) or std.mem.eql(u8, a, "computer:///")) start = COMPUTER;
        if (std.mem.startsWith(u8, a, "file://")) {
            const u = c.g_filename_from_uri(args[1].ptr, null, null);
            if (u != null) a = dupZ(std.mem.span(u));
        }
        const st = std.fs.cwd().statFile(a) catch null;
        if (st) |s| {
            const abs = std.fs.cwd().realpathAlloc(alloc, a) catch null;
            if (abs) |p| {
                if (s.kind == .directory) start = p else {
                    start = dirName(p);
                    open_file = dupZ(p);
                }
            }
        }
    }
    cwd = dupZ(start);
    buildWindow();
    loadFolder();
    refreshDrives();
    for (drives.items) |*d| known_devs.put(alloc.dupe(u8, d.dev) catch continue, {}) catch {};
    watchUevents();
    c.gtk_widget_grab_focus(W(iconview));
    if (open_file) |f| {
        selectPath(f);
        openPath(f, kindOf(baseName(f), false));
    }
    snapshotLater();
    if (paste_dir) |d| {
        doPaste(d);
        if (!op_running) return 0; // nothing to paste
    }
    if (std.posix.getenv("ZFILES_TEST") != null) {
        test_mode = true;
        _ = c.g_timeout_add(400, testTick, null);
    }
    c.gtk_main();
    return 0;
}
