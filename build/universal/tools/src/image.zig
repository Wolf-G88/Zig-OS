//! Just enough picture handling for the art: 8-bit RGB/RGBA PNG in, Lanczos resize.
const std = @import("std");
const Allocator = std.mem.Allocator;

/// Part of a picture, in pixels; edges may fall inside a pixel.
pub const Box = struct { x0: f64, y0: f64, x1: f64, y1: f64 };

pub const Image = struct {
    w: usize,
    h: usize,
    px: [][4]u8, // RGBA

    pub fn init(gpa: Allocator, w: usize, h: usize) !Image {
        const px = try gpa.alloc([4]u8, w * h);
        @memset(px, .{ 0, 0, 0, 0 });
        return .{ .w = w, .h = h, .px = px };
    }

    pub fn fullBox(im: Image) Box {
        return .{ .x0 = 0, .y0 = 0, .x1 = @floatFromInt(im.w), .y1 = @floatFromInt(im.h) };
    }

    pub fn crop(im: Image, gpa: Allocator, x: usize, y: usize, w: usize, h: usize) !Image {
        const out = try init(gpa, w, h);
        for (0..h) |row| @memcpy(out.px[row * w ..][0..w], im.px[(y + row) * im.w + x ..][0..w]);
        return out;
    }

    /// Lanczos-3 resize of the part inside `box`, in 8-bit steps: first across, then down.
    /// Colours are weighted by alpha so transparent pixels do not bleed into the edges.
    pub fn resize(im: Image, gpa: Allocator, w: usize, h: usize, box: Box) !Image {
        const across = try kernel(gpa, im.w, box.x0, box.x1, w);
        const down = try kernel(gpa, im.h, box.y0, box.y1, h);
        const pre = try gpa.dupe([4]u8, im.px);
        for (pre) |*p| for (p[0..3]) |*c| {
            c.* = mulDiv255(c.*, p[3]);
        };
        const mid = try init(gpa, w, im.h);
        for (0..im.h) |y| for (across, 0..) |k, x| {
            mid.px[y * w + x] = k.apply(pre, y * im.w, 1);
        };
        const out = try init(gpa, w, h);
        for (down, 0..) |k, y| for (0..w) |x| {
            out.px[y * w + x] = k.apply(mid.px, x, w);
        };
        for (out.px) |*p| {
            const a: u32 = p[3];
            if (a == 0 or a == 255) continue;
            for (p[0..3]) |*c| c.* = @intCast(@min(255, 255 * @as(u32, c.*) / a));
        }
        return out;
    }
};

fn mulDiv255(a: u8, b: u8) u8 {
    const t = @as(u32, a) * b + 128;
    return @intCast(((t >> 8) + t) >> 8);
}

const fixed_bits = 22;

/// The source pixels one output pixel is made from, and their fixed-point weights.
const Weights = struct {
    first: usize,
    w: []i32,

    fn apply(k: Weights, px: []const [4]u8, base: usize, stride: usize) [4]u8 {
        var sum: @Vector(4, i32) = @splat(1 << (fixed_bits - 1));
        for (k.w, k.first..) |weight, i| {
            const p: @Vector(4, u8) = px[base + i * stride];
            sum += @as(@Vector(4, i32), p) * @as(@Vector(4, i32), @splat(weight));
        }
        const v = std.math.clamp(sum >> @splat(fixed_bits), @as(@Vector(4, i32), @splat(0)), @as(@Vector(4, i32), @splat(255)));
        return @as(@Vector(4, u8), @intCast(v));
    }
};

fn lanczos(x: f64) f64 {
    return if (x >= -3 and x < 3) sinc(x) * sinc(x / 3) else 0;
}

fn sinc(x: f64) f64 {
    return if (x == 0) 1 else @sin(x * std.math.pi) / (x * std.math.pi);
}

fn kernel(gpa: Allocator, in_len: usize, from: f64, to: f64, out_len: usize) ![]Weights {
    const scale = (to - from) / @as(f64, @floatFromInt(out_len));
    const stretch = @max(scale, 1); // when shrinking, the filter covers more source pixels
    const support = 3 * stretch;
    const out = try gpa.alloc(Weights, out_len);
    for (out, 0..) |*k, i| {
        const center = from + (@as(f64, @floatFromInt(i)) + 0.5) * scale;
        const first: usize = @intFromFloat(@max(0, center - support + 0.5));
        const last = @min(in_len, @as(usize, @intFromFloat(center + support + 0.5)));
        const raw = try gpa.alloc(f64, last - first);
        var total: f64 = 0;
        for (raw, first..) |*r, x| {
            r.* = lanczos((@as(f64, @floatFromInt(x)) - center + 0.5) / stretch);
            total += r.*;
        }
        k.* = .{ .first = first, .w = try gpa.alloc(i32, raw.len) };
        for (k.w, raw) |*w, r| w.* = @intFromFloat(@round(r / total * (1 << fixed_bits)));
    }
    return out;
}

/// Decodes the PNG kinds used for the art: 8 bits per channel, RGB or RGBA, not interlaced.
pub fn decodePng(gpa: Allocator, data: []const u8) !Image {
    if (!std.mem.startsWith(u8, data, "\x89PNG\r\n\x1a\n")) return error.NotPng;
    var width: usize = 0;
    var height: usize = 0;
    var bpp: usize = 0;
    var packed_px: std.ArrayList(u8) = .empty;
    var pos: usize = 8;
    while (true) {
        if (data.len - pos < 12) return error.TruncatedPng;
        const len = std.mem.readInt(u32, data[pos..][0..4], .big);
        if (len > data.len - pos - 12) return error.TruncatedPng;
        const kind = data[pos + 4 ..][0..4];
        const body = data[pos + 8 ..][0..len];
        const crc = std.mem.readInt(u32, data[pos + 8 + len ..][0..4], .big);
        if (std.hash.Crc32.hash(data[pos + 4 ..][0 .. 4 + len]) != crc) return error.DamagedPng;
        pos += 12 + len;
        if (std.mem.eql(u8, kind, "IHDR")) {
            if (len != 13) return error.DamagedPng;
            width = std.mem.readInt(u32, body[0..4], .big);
            height = std.mem.readInt(u32, body[4..8], .big);
            bpp = switch (body[9]) {
                2 => 3,
                6 => 4,
                else => return error.OnlyRgbOrRgbaPngSupported,
            };
            if (body[8] != 8) return error.Only8BitPngSupported;
            if (body[12] != 0) return error.InterlacedPngNotSupported;
        } else if (std.mem.eql(u8, kind, "IDAT")) {
            try packed_px.appendSlice(gpa, body);
        } else if (std.mem.eql(u8, kind, "IEND")) break;
    }
    if (width == 0 or height == 0) return error.DamagedPng;

    const stride = width * bpp;
    const raw = try gpa.alloc(u8, (stride + 1) * height); // each row starts with its filter type
    var in: std.Io.Reader = .fixed(packed_px.items);
    const window = try gpa.alloc(u8, std.compress.flate.max_window_len);
    var inflate: std.compress.flate.Decompress = .init(&in, .zlib, window);
    try inflate.reader.readSliceAll(raw);

    const im = try Image.init(gpa, width, height);
    const zero = try gpa.alloc(u8, stride);
    @memset(zero, 0);
    var above: []const u8 = zero;
    for (0..height) |y| {
        const row = raw[y * (stride + 1) ..][0 .. stride + 1];
        const cur = row[1..];
        try unfilter(row[0], cur, above, bpp);
        above = cur;
        for (im.px[y * width ..][0..width], 0..) |*p, x| {
            const c = cur[x * bpp ..];
            p.* = .{ c[0], c[1], c[2], if (bpp == 4) c[3] else 255 };
        }
    }
    return im;
}

fn unfilter(kind: u8, cur: []u8, above: []const u8, bpp: usize) !void {
    if (kind > 4) return error.DamagedPng;
    for (cur, above, 0..) |*c, up, i| {
        const left = if (i >= bpp) cur[i - bpp] else 0;
        const corner = if (i >= bpp) above[i - bpp] else 0;
        c.* +%= switch (kind) {
            0 => 0,
            1 => left,
            2 => up,
            3 => @intCast((@as(u16, left) + up) / 2),
            else => paeth(left, up, corner),
        };
    }
}

fn paeth(a: i16, b: i16, c: i16) u8 {
    const p = a + b - c;
    const da = @abs(p - a);
    const db = @abs(p - b);
    const dc = @abs(p - c);
    return @intCast(if (da <= db and da <= dc) a else if (db <= dc) b else c);
}

test "a flat colour stays flat, and transparent pixels do not tint it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const im = try Image.init(arena.allocator(), 100, 100);
    for (im.px, 0..) |*p, i| p.* = if (i % 100 < 50) .{ 200, 100, 50, 255 } else .{ 0, 255, 0, 0 };
    const out = try im.resize(arena.allocator(), 10, 10, im.fullBox());
    try std.testing.expectEqual([4]u8{ 200, 100, 50, 255 }, out.px[0]);
    try std.testing.expectEqual(0, out.px[9][3]);
    for (out.px) |p| if (p[3] > 16) try std.testing.expect(p[1] <= 110);
}
