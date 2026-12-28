//! Font discovery, glyph cache and text drawing.
const std = @import("std");
const gfx = @import("gfx.zig");
const gpa = std.heap.c_allocator;

extern fn dt_font(data: [*]const u8) ?*anyopaque;
extern fn dt_glyph(f: *anyopaque, cp: c_int) c_int;
extern fn dt_scale(f: *anyopaque, px: f32) f32;
extern fn dt_vmetrics(f: *anyopaque, asc: *c_int, desc: *c_int) void;
extern fn dt_advance(f: *anyopaque, g: c_int) c_int;
extern fn dt_bitmap(f: *anyopaque, s: f32, sub: f32, g: c_int, w: *c_int, h: *c_int, x: *c_int, y: *c_int) ?[*]u8;
extern fn dt_free(p: ?*anyopaque) void;

const Font = struct { h: *anyopaque, asc: f32, desc: f32, map: []align(std.heap.page_size_min) const u8 };
var want_name: []const u8 = "";
var want_path: ?[]const u8 = null;
const Key = packed struct(u64) { cp: u21, size: u12, sub: u2, bold: bool, pad: u28 = 0 };
const Glyph = struct { w: i32, h: i32, x: i32, y: i32, adv: f32, px: ?[*]u8 };

const max_fonts = 10;
var regular: ?Font = null;
var bold: ?Font = null;
var paths: [max_fonts]?[]const u8 = @splat(null); // fallbacks, opened on first use
var fallback: [max_fonts]?Font = @splat(null);
var tried: [max_fonts]bool = @splat(false);
var cache: std.AutoHashMapUnmanaged(Key, Glyph) = .empty;

/// Best first. Compared with the file name without its extension.
const wanted = [_][]const u8{
    "Inter-Regular", "InterVariable", "Inter", "SegoeUI", "NotoSans-Regular", "NotoSans[wdth,wght]", "NotoSans[wght]", "OpenSans-Regular",
    "Roboto-Regular", "Cantarell-Regular", "Cantarell-VF", "Ubuntu-R", "Ubuntu[wdth,wght]", "LiberationSans-Regular", "Arimo-Regular", "DejaVuSans", "FreeSans",
};
const wanted_bold = [_][]const u8{
    "Inter-SemiBold", "NotoSans-SemiBold", "NotoSans-Bold", "OpenSans-SemiBold", "OpenSans-Bold", "Roboto-Medium", "Cantarell-Bold", "Ubuntu-M", "Ubuntu-B", "LiberationSans-Bold", "DejaVuSans-Bold", "FreeSansBold",
};
const wanted_more = [max_fonts][]const u8{
    "DejaVuSans", "NotoSansCJK-Regular", "NotoSansCJKsc-Regular", "DroidSansFallbackFull", "wqy-microhei", "NotoSansArabic-Regular", "NotoSansThai-Regular", "NotoSansDevanagari-Regular", "NotoSansSymbols2-Regular", "FreeSans",
};

const Found = struct { reg: [wanted.len]?[]const u8 = @splat(null), bold: [wanted_bold.len]?[]const u8 = @splat(null) };

fn walk(root: []const u8, out: *Found, depth: u8) void {
    var d = std.fs.cwd().openDir(root, .{ .iterate = true }) catch return;
    defer d.close();
    var it = d.iterate();
    while (it.next() catch null) |e| {
        if (e.name[0] == '.') continue;
        const ext = std.fs.path.extension(e.name);
        const is_font = std.ascii.eqlIgnoreCase(ext, ".ttf") or std.ascii.eqlIgnoreCase(ext, ".otf") or std.ascii.eqlIgnoreCase(ext, ".ttc");
        if (!is_font) {
            if (e.kind == .file or depth == 0) continue;
            const p = std.fs.path.join(gpa, &.{ root, e.name }) catch return;
            defer gpa.free(p);
            walk(p, out, depth - 1);
            continue;
        }
        const stem = e.name[0 .. e.name.len - ext.len];
        if (want_name.len > 0 and want_path == null and (std.ascii.eqlIgnoreCase(stem, want_name) or std.ascii.eqlIgnoreCase(e.name, want_name)))
            want_path = std.fs.path.join(gpa, &.{ root, e.name }) catch null;
        inline for (.{ .{ &wanted, &out.reg }, .{ &wanted_bold, &out.bold }, .{ &wanted_more, &paths } }) |p| {
            for (p[0], p[1]) |w, *slot| {
                if (slot.* == null and std.mem.eql(u8, w, stem))
                    slot.* = std.fs.path.join(gpa, &.{ root, e.name }) catch null;
            }
        }
    }
}

/// Tells whether a file is a font this program can draw with.
pub fn usable(path: []const u8) bool {
    var f: ?Font = open(path);
    defer close(&f);
    return f != null and dt_glyph(f.?.h, 'A') != 0;
}

fn open(path: []const u8) ?Font {
    const file = std.fs.cwd().openFile(path, .{}) catch return null;
    defer file.close();
    const st = file.stat() catch return null;
    if (st.size < 100) return null;
    // Mapped, not read: only the pages with glyphs in use take memory.
    const m = std.posix.mmap(null, @intCast(st.size), std.posix.PROT.READ, .{ .TYPE = .PRIVATE }, file.handle, 0) catch return null;
    const h = dt_font(m.ptr) orelse {
        std.posix.munmap(m);
        return null;
    };
    var a: c_int = 0;
    var d: c_int = 0;
    dt_vmetrics(h, &a, &d);
    return .{ .h = h, .asc = @floatFromInt(a), .desc = @floatFromInt(d), .map = m };
}

/// Closes the current fonts. The old mappings go with them.
fn close(f: *?Font) void {
    if (f.*) |x| {
        dt_free(x.h);
        std.posix.munmap(x.map);
    }
    f.* = null;
}

/// `custom` is a font file, or the file name of an installed font.
/// Returns false when it could not be used and a default took its place.
pub fn init(custom: []const u8) !bool {
    var it = cache.valueIterator();
    while (it.next()) |g| dt_free(g.px);
    cache.clearAndFree(gpa);
    close(&regular);
    close(&bold);
    for (&fallback) |*x| close(x);
    tried = @splat(false);
    want_name = custom;
    want_path = null;
    var found: Found = .{};
    defer for ([_][]const ?[]const u8{ &found.reg, &found.bold }) |l| for (l) |p| if (p) |q| gpa.free(q);
    var hb: [512]u8 = undefined;
    if (std.posix.getenv("HOME")) |h| {
        for ([_][]const u8{ ".local/share/fonts", ".fonts" }) |s|
            walk(std.fmt.bufPrint(&hb, "{s}/{s}", .{ h, s }) catch continue, &found, 4);
    }
    for ([_][]const u8{ "/usr/share/fonts", "/usr/local/share/fonts", "/run/current-system/sw/share/X11/fonts" }) |r| walk(r, &found, 5);
    if (custom.len > 0) regular = if (custom[0] == '/') open(custom) else if (want_path) |p| open(p) else null;
    const ok = custom.len == 0 or regular != null;
    if (regular == null) for (found.reg) |p| {
        regular = open(p orelse continue) orelse continue;
        break;
    };
    for (found.bold) |p| {
        bold = open(p orelse continue) orelse continue;
        break;
    }
    if (regular == null) for (paths) |p| {
        regular = open(p orelse continue) orelse continue;
        break;
    };
    if (want_path) |p| gpa.free(p);
    if (regular == null) return error.NoFont;
    // A chosen font without a known bold cut is used for both.
    if (custom.len > 0 and ok) close(&bold);
    return ok;
}

fn glyph(cp: u21, size: i32, sub: u2, is_bold: bool) Glyph {
    const key: Key = .{ .cp = cp, .size = @intCast(size), .sub = sub, .bold = is_bold };
    if (cache.get(key)) |g| return g;
    if (cache.count() > 1500) {
        var it = cache.valueIterator();
        while (it.next()) |g| dt_free(g.px);
        cache.clearRetainingCapacity();
    }
    var font = if (is_bold) bold orelse regular.? else regular.?;
    var g = dt_glyph(font.h, cp);
    if (g == 0) for (0..max_fonts) |i| {
        if (!tried[i]) {
            tried[i] = true;
            if (paths[i]) |p| fallback[i] = open(p);
        }
        const fb = fallback[i] orelse continue;
        const n = dt_glyph(fb.h, cp);
        if (n != 0) {
            font = fb;
            g = n;
            break;
        }
    };
    const s = dt_scale(font.h, @floatFromInt(size));
    var w: c_int = 0;
    var h: c_int = 0;
    var x: c_int = 0;
    var y: c_int = 0;
    const px = dt_bitmap(font.h, s, @as(f32, @floatFromInt(sub)) / 4, g, &w, &h, &x, &y);
    const r: Glyph = .{ .w = w, .h = h, .x = x, .y = y, .adv = @as(f32, @floatFromInt(dt_advance(font.h, g))) * s, .px = px };
    cache.put(gpa, key, r) catch {};
    return r;
}

/// Decodes one character; broken bytes (legal in Linux names) become U+FFFD.
pub fn decode(s: []const u8, i: *usize) u21 {
    const n = std.unicode.utf8ByteSequenceLength(s[i.*]) catch {
        i.* += 1;
        return 0xfffd;
    };
    if (i.* + n > s.len) {
        i.* += 1;
        return 0xfffd;
    }
    const cp = std.unicode.utf8Decode(s[i.*..][0..n]) catch {
        i.* += 1;
        return 0xfffd;
    };
    i.* += n;
    return if (cp < 32) ' ' else cp;
}

pub fn width(s: []const u8, size: i32, b: bool) i32 {
    var i: usize = 0;
    var x: f32 = 0;
    while (i < s.len) x += glyph(decode(s, &i), size, 0, b).adv;
    return @intFromFloat(@ceil(x));
}

/// Byte offset of the character boundary closest to pixel `px`.
pub fn hit(s: []const u8, size: i32, px: i32) usize {
    var i: usize = 0;
    var x: f32 = 0;
    while (i < s.len) {
        const at = i;
        const a = glyph(decode(s, &i), size, 0, false).adv;
        if (@as(f32, @floatFromInt(px)) < x + a / 2) return at;
        x += a;
    }
    return s.len;
}

/// Draws text whose line box starts at `y` and is `h` tall. Cuts with an
/// ellipsis when wider than `max`.
pub fn draw(c: *gfx.Canvas, x0: i32, y: i32, h: i32, s: []const u8, size: i32, col: u32, b: bool, max: i32) void {
    // Rows outside this band cost nothing. Glyphs may reach a little past the box.
    if (max <= 0 or c.vis(.{ .x = 0, .y = y - size, .w = c.w, .h = h + 2 * size }).h == 0) return;
    const f = regular.?;
    const sc = dt_scale(f.h, @floatFromInt(size));
    const base = y + @as(i32, @intFromFloat(@round((@as(f32, @floatFromInt(h)) + (f.asc + f.desc) * sc) / 2)));
    var end = s.len;
    var dots = false;
    var i: usize = 0;
    {
        var x: f32 = 0;
        const el = glyph(0x2026, size, 0, b).adv;
        const lim: f32 = @floatFromInt(max);
        var fit: usize = 0;
        while (i < s.len) {
            x += glyph(decode(s, &i), size, 0, b).adv;
            if (x + el <= lim) fit = i;
            if (x > lim + 0.5) {
                end = fit;
                dots = true;
                break;
            }
        }
    }
    var x: f32 = @floatFromInt(x0);
    i = 0;
    while (i < end) x = put(c, x, base, decode(s, &i), size, col, b);
    if (dots) _ = put(c, x, base, 0x2026, size, col, b);
}

fn put(c: *gfx.Canvas, x: f32, base: i32, cp: u21, size: i32, col: u32, b: bool) f32 {
    const fl = @floor(x);
    const sub: u2 = @intFromFloat(@floor((x - fl) * 4));
    const g = glyph(cp, size, sub, b);
    if (g.px) |px| {
        const gx = @as(i32, @intFromFloat(fl)) + g.x;
        const gy = base + g.y;
        const r = c.vis(.{ .x = gx, .y = gy, .w = g.w, .h = g.h });
        var yy = r.y;
        while (yy < r.y + r.h) : (yy += 1) {
            const so: usize = @intCast((yy - gy) * g.w + (r.x - gx));
            const d = c.at(r.x, yy);
            if (r.w <= 0) break;
            for (px[so..][0..@intCast(r.w)], c.px[d..][0..@intCast(r.w)]) |a, *p| {
                if (a != 0) p.* = gfx.mix(p.*, col, @as(u32, a) + (a >> 7));
            }
        }
    }
    return x + g.adv;
}
