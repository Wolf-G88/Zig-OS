//! Tiny software drawing for the desktop's own UI: rounded rectangles, simple
//! icons and text from a PSF2 bitmap font. Pixels are ARGB8888 (premultiplied).
const std = @import("std");

pub const Color = u32; // 0xAARRGGBB

pub fn rgba(r: u8, g: u8, b: u8, a: u8) Color {
    return (@as(u32, a) << 24) | (@as(u32, r) << 16) | (@as(u32, g) << 8) | b;
}

pub const Canvas = struct {
    w: i32,
    h: i32,
    px: []u32,

    pub fn init(alloc: std.mem.Allocator, w: i32, h: i32) !Canvas {
        const px = try alloc.alloc(u32, @intCast(w * h));
        @memset(px, 0);
        return .{ .w = w, .h = h, .px = px };
    }

    pub fn clear(self: *Canvas) void {
        @memset(self.px, 0);
    }

    /// Blend `col` (straight alpha) at x,y with extra coverage 0..255.
    pub fn blend(self: *Canvas, x: i32, y: i32, col: Color, cover: u32) void {
        if (x < 0 or y < 0 or x >= self.w or y >= self.h) return;
        const a = ((col >> 24) * cover) / 255;
        if (a == 0) return;
        const i: usize = @intCast(y * self.w + x);
        const dst = self.px[i];
        const inv = 255 - a;
        var out: u32 = 0;
        inline for (.{ 0, 8, 16 }) |sh| {
            const sc = (col >> sh) & 0xff;
            const dc = (dst >> sh) & 0xff;
            out |= (((sc * a) / 255 + (dc * inv) / 255) & 0xff) << sh;
        }
        const da = (dst >> 24) & 0xff;
        out |= ((a + (da * inv) / 255) & 0xff) << 24;
        self.px[i] = out;
    }

    /// Filled rounded rectangle with soft (anti-aliased) corners.
    pub fn roundRect(self: *Canvas, x0: i32, y0: i32, w: i32, h: i32, r_in: i32, col: Color) void {
        const r = @min(r_in, @divTrunc(@min(w, h), 2));
        const rf: f32 = @floatFromInt(r);
        var y: i32 = 0;
        while (y < h) : (y += 1) {
            var x: i32 = 0;
            while (x < w) : (x += 1) {
                var cover: u32 = 255;
                const cx: i32 = if (x < r) r else if (x >= w - r) w - r - 1 else x;
                const cy: i32 = if (y < r) r else if (y >= h - r) h - r - 1 else y;
                if (cx != x or cy != y) {
                    const dx: f32 = @as(f32, @floatFromInt(x - cx));
                    const dy: f32 = @as(f32, @floatFromInt(y - cy));
                    const d = @sqrt(dx * dx + dy * dy);
                    if (d > rf + 0.5) continue;
                    if (d > rf - 0.5) cover = @intFromFloat((rf + 0.5 - d) * 255);
                }
                self.blend(x0 + x, y0 + y, col, cover);
            }
        }
    }

    pub fn rect(self: *Canvas, x0: i32, y0: i32, w: i32, h: i32, col: Color) void {
        var y: i32 = 0;
        while (y < h) : (y += 1) {
            var x: i32 = 0;
            while (x < w) : (x += 1) self.blend(x0 + x, y0 + y, col, 255);
        }
    }

    /// Ring segment (used for the Wi-Fi icon): points whose distance from (cx,cy)
    /// is within [r0,r1] and whose angle is within +-spread of straight up.
    pub fn arc(self: *Canvas, cx: f32, cy: f32, r0: f32, r1: f32, spread: f32, col: Color) void {
        const ri: i32 = @intFromFloat(r1 + 2);
        var y: i32 = -ri;
        while (y <= ri) : (y += 1) {
            var x: i32 = -ri;
            while (x <= ri) : (x += 1) {
                const fx: f32 = @floatFromInt(x);
                const fy: f32 = @floatFromInt(y);
                const d = @sqrt(fx * fx + fy * fy);
                if (d < r0 - 0.5 or d > r1 + 0.5) continue;
                if (fy > 0) continue;
                const ang = std.math.atan2(@abs(fx), -fy);
                if (ang > spread) continue;
                var cover: f32 = 1;
                if (d < r0 + 0.5) cover = @min(cover, d - (r0 - 0.5));
                if (d > r1 - 0.5) cover = @min(cover, (r1 + 0.5) - d);
                self.blend(@as(i32, @intFromFloat(cx)) + x, @as(i32, @intFromFloat(cy)) + y, col, @intFromFloat(@max(0, @min(1, cover)) * 255));
            }
        }
    }

    pub fn disc(self: *Canvas, cx: f32, cy: f32, r: f32, col: Color) void {
        self.arc(cx, cy, 0, r, std.math.pi, col);
        // lower half
        const ri: i32 = @intFromFloat(r + 1);
        var y: i32 = 1;
        while (y <= ri) : (y += 1) {
            var x: i32 = -ri;
            while (x <= ri) : (x += 1) {
                const fx: f32 = @floatFromInt(x);
                const fy: f32 = @floatFromInt(y);
                const d = @sqrt(fx * fx + fy * fy);
                if (d > r + 0.5) continue;
                const cover = @max(0, @min(1, r + 0.5 - d));
                self.blend(@as(i32, @intFromFloat(cx)) + x, @as(i32, @intFromFloat(cy)) + y, col, @intFromFloat(cover * 255));
            }
        }
    }

    /// Thick line, anti-aliased by distance to the segment.
    pub fn line(self: *Canvas, x0: f32, y0: f32, x1: f32, y1: f32, width: f32, col: Color) void {
        const minx: i32 = @intFromFloat(@min(x0, x1) - width - 1);
        const maxx: i32 = @intFromFloat(@max(x0, x1) + width + 1);
        const miny: i32 = @intFromFloat(@min(y0, y1) - width - 1);
        const maxy: i32 = @intFromFloat(@max(y0, y1) + width + 1);
        const dx = x1 - x0;
        const dy = y1 - y0;
        const len2 = dx * dx + dy * dy;
        var y = miny;
        while (y <= maxy) : (y += 1) {
            var x = minx;
            while (x <= maxx) : (x += 1) {
                const px: f32 = @floatFromInt(x);
                const py: f32 = @floatFromInt(y);
                var t = if (len2 > 0) ((px - x0) * dx + (py - y0) * dy) / len2 else 0;
                t = @max(0, @min(1, t));
                const qx = x0 + t * dx - px;
                const qy = y0 + t * dy - py;
                const d = @sqrt(qx * qx + qy * qy);
                const cover = @max(0, @min(1, width / 2 + 0.5 - d));
                if (cover > 0) self.blend(x, y, col, @intFromFloat(cover * 255));
            }
        }
    }
};

pub const Font = struct {
    glyphs: []const u8,
    bytes_per_glyph: u32,
    h: i32,
    w: i32,
    map: [0x2600]u16,

    pub fn load(data: []const u8) Font {
        const hdr = std.mem.bytesAsSlice(u32, data[0..32]);
        var f = Font{
            .glyphs = data[hdr[2]..],
            .bytes_per_glyph = hdr[5],
            .h = @intCast(hdr[6]),
            .w = @intCast(hdr[7]),
            .map = [_]u16{'?'} ** 0x2600,
        };
        const n = hdr[4];
        // Unicode table follows the glyphs: per glyph, UTF-8 code points, 0xFF ends.
        var i: usize = hdr[2] + n * hdr[5];
        var g: u16 = 0;
        while (i < data.len and g < n) {
            if (data[i] == 0xff) {
                g += 1;
                i += 1;
                continue;
            }
            if (data[i] == 0xfe) { // sequence entries: skip to end of glyph entry
                while (i < data.len and data[i] != 0xff) i += 1;
                continue;
            }
            const l = std.unicode.utf8ByteSequenceLength(data[i]) catch 1;
            if (i + l > data.len) break;
            const cp = std.unicode.utf8Decode(data[i .. i + l]) catch 0;
            if (cp < f.map.len) f.map[cp] = g;
            i += l;
        }
        return f;
    }

    pub fn textWidth(self: *const Font, s: []const u8) i32 {
        const n = std.unicode.utf8CountCodepoints(s) catch s.len;
        return @as(i32, @intCast(n)) * self.w;
    }

    pub fn draw(self: *const Font, c: *Canvas, x0: i32, y0: i32, s: []const u8, col: Color) void {
        const row_bytes: usize = @intCast(@divTrunc(self.w + 7, 8));
        var x = x0;
        var it = (std.unicode.Utf8View.init(s) catch return).iterator();
        while (it.nextCodepoint()) |cp| {
            const gi: usize = if (cp < self.map.len) self.map[cp] else '?';
            const g = self.glyphs[gi * self.bytes_per_glyph ..];
            var yy: i32 = 0;
            while (yy < self.h) : (yy += 1) {
                var xx: i32 = 0;
                while (xx < self.w) : (xx += 1) {
                    const byte = g[@as(usize, @intCast(yy)) * row_bytes + @as(usize, @intCast(@divTrunc(xx, 8)))];
                    const bit = @as(u8, 0x80) >> @intCast(@mod(xx, 8));
                    if (byte & bit != 0) c.blend(x + xx, y0 + yy, col, 255);
                }
            }
            x += self.w;
        }
    }
};
