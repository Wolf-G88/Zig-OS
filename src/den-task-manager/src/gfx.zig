//! Software drawing: anti-aliased shapes and icons into a 0x00RRGGBB buffer.
//! The window is drawn in horizontal bands, so memory does not grow with its
//! size: `px` holds only the rows in `band`, while all coordinates are the
//! window's own.
const std = @import("std");

pub const Rect = struct {
    x: i32 = 0,
    y: i32 = 0,
    w: i32 = 0,
    h: i32 = 0,

    pub fn has(r: Rect, px: i32, py: i32) bool {
        return px >= r.x and py >= r.y and px < r.x + r.w and py < r.y + r.h;
    }
    pub fn cut(a: Rect, b: Rect) Rect {
        const x = @max(a.x, b.x);
        const y = @max(a.y, b.y);
        return .{ .x = x, .y = y, .w = @max(0, @min(a.x + a.w, b.x + b.w) - x), .h = @max(0, @min(a.y + a.h, b.y + b.h) - y) };
    }
    pub fn inset(r: Rect, d: i32) Rect {
        return .{ .x = r.x + d, .y = r.y + d, .w = r.w - 2 * d, .h = r.h - 2 * d };
    }
};

fn f(v: anytype) f32 {
    return @floatFromInt(v);
}

/// t runs from 0 (all a) to 256 (all b).
pub fn mix(a: u32, b: u32, t: u32) u32 {
    const rb = ((a & 0xff00ff) * (256 - t) + (b & 0xff00ff) * t) >> 8;
    const g = ((a & 0x00ff00) * (256 - t) + (b & 0x00ff00) * t) >> 8;
    return (rb & 0xff00ff) | (g & 0x00ff00);
}

pub const Image = struct { w: i32 = 0, h: i32 = 0, px: []u32 = &.{} };

pub const Canvas = struct {
    px: []u32,
    w: i32,
    h: i32,
    band: Rect,
    clip: Rect,

    pub fn init(px: []u32, w: i32, h: i32, y0: i32, rows: i32) Canvas {
        return .{ .px = px, .w = w, .h = h, .band = .{ .y = y0, .w = w, .h = rows }, .clip = .{ .w = w, .h = h } };
    }
    /// The part of `r` that this band can show.
    pub fn vis(c: *const Canvas, r: Rect) Rect {
        return r.cut(c.clip).cut(c.band);
    }
    pub fn at(c: *const Canvas, x: i32, y: i32) usize {
        return @intCast((y - c.band.y) * c.w + x);
    }
    /// Narrows the clip and returns the old one for restoring.
    pub fn push(c: *Canvas, r: Rect) Rect {
        const old = c.clip;
        c.clip = old.cut(r);
        return old;
    }

    pub fn fill(c: *Canvas, r0: Rect, col: u32) void {
        const r = c.vis(r0);
        if (r.w <= 0) return;
        var y = r.y;
        while (y < r.y + r.h) : (y += 1) @memset(c.px[c.at(r.x, y)..][0..@intCast(r.w)], col);
    }

    pub fn shade(c: *Canvas, r0: Rect, col: u32, alpha: u32) void {
        const r = c.vis(r0);
        if (r.w <= 0) return;
        var y = r.y;
        while (y < r.y + r.h) : (y += 1) {
            for (c.px[c.at(r.x, y)..][0..@intCast(r.w)]) |*p| p.* = mix(p.*, col, alpha);
        }
    }

    inline fn dot(c: *Canvas, x: i32, y: i32, col: u32, cov: f32) void {
        if (cov <= 0) return;
        const p = &c.px[c.at(x, y)];
        p.* = mix(p.*, col, @intFromFloat(@min(cov, 1) * 256));
    }

    /// Rounded box whose colour runs through `top`, `mid` and `low`.
    pub fn sheen(c: *Canvas, r: Rect, rad_in: i32, top: u32, mid: u32, low: u32) void {
        const v = c.vis(r);
        if (v.w <= 0) return;
        const rad = @max(0, @min(rad_in, @divTrunc(@min(r.w, r.h), 2)));
        var y = v.y;
        while (y < v.y + v.h) : (y += 1) {
            const t: u32 = @intCast(@divTrunc((y - r.y) * 512, @max(1, r.h)));
            const col = if (t < 256) mix(top, mid, t) else mix(mid, low, t - 256);
            const j = @min(y - r.y, r.y + r.h - 1 - y);
            const ins = if (j < rad) rad else 0;
            c.fill(.{ .x = r.x + ins, .y = y, .w = r.w - 2 * ins, .h = 1 }, col);
            if (ins == 0) continue;
            var i: i32 = 0;
            const dy = f(rad - j) - 0.5;
            while (i < rad) : (i += 1) {
                const dx = f(rad - i) - 0.5;
                const cov = f(rad) + 0.5 - @sqrt(dx * dx + dy * dy);
                if (cov <= 0) continue;
                if (v.has(r.x + i, y)) c.dot(r.x + i, y, col, cov);
                if (v.has(r.x + r.w - 1 - i, y)) c.dot(r.x + r.w - 1 - i, y, col, cov);
            }
        }
    }
    pub fn round(c: *Canvas, r: Rect, rad: i32, col: u32) void {
        c.sheen(r, rad, col, col, col);
    }
    pub fn frame(c: *Canvas, r: Rect, rad: i32, border: u32, inner: u32) void {
        c.round(r, rad, border);
        c.round(r.inset(1), rad - 1, inner);
    }

    /// Thick line with round ends.
    pub fn line(c: *Canvas, x0: f32, y0: f32, x1: f32, y1: f32, width: f32, col: u32) void {
        const hw = width / 2;
        const box = c.vis(.{
            .x = @intFromFloat(@floor(@min(x0, x1) - hw - 1)),
            .y = @intFromFloat(@floor(@min(y0, y1) - hw - 1)),
            .w = @intFromFloat(@ceil(@abs(x1 - x0) + width + 3)),
            .h = @intFromFloat(@ceil(@abs(y1 - y0) + width + 3)),
        });
        if (box.w <= 0) return;
        const dx = x1 - x0;
        const dy = y1 - y0;
        const len2 = @max(dx * dx + dy * dy, 0.0001);
        var y = box.y;
        while (y < box.y + box.h) : (y += 1) {
            var x = box.x;
            while (x < box.x + box.w) : (x += 1) {
                const px = f(x) + 0.5 - x0;
                const py = f(y) + 0.5 - y0;
                const t = std.math.clamp((px * dx + py * dy) / len2, 0, 1);
                const ex = px - t * dx;
                const ey = py - t * dy;
                c.dot(x, y, col, hw + 0.5 - @sqrt(ex * ex + ey * ey));
            }
        }
    }

    pub fn ring(c: *Canvas, cx: f32, cy: f32, rad: f32, width: f32, col: u32) void {
        const box = c.vis(.{ .x = @intFromFloat(cx - rad - width - 1), .y = @intFromFloat(cy - rad - width - 1), .w = @intFromFloat(2 * (rad + width) + 3), .h = @intFromFloat(2 * (rad + width) + 3) });
        if (box.w <= 0) return;
        var y = box.y;
        while (y < box.y + box.h) : (y += 1) {
            var x = box.x;
            while (x < box.x + box.w) : (x += 1) {
                const d = @sqrt((f(x) + 0.5 - cx) * (f(x) + 0.5 - cx) + (f(y) + 0.5 - cy) * (f(y) + 0.5 - cy));
                c.dot(x, y, col, width / 2 + 0.5 - @abs(d - rad));
            }
        }
    }
    pub fn disc(c: *Canvas, cx: f32, cy: f32, rad: f32, col: u32) void {
        c.ring(cx, cy, rad / 2, rad, col);
    }

    /// Draws an image (0xAARRGGBB, straight alpha) at x,y without scaling.
    pub fn image(c: *Canvas, x0: i32, y0: i32, im: Image) void {
        const r = c.vis(.{ .x = x0, .y = y0, .w = im.w, .h = im.h });
        if (r.w <= 0) return;
        var y = r.y;
        while (y < r.y + r.h) : (y += 1) {
            const s: usize = @intCast((y - y0) * im.w + (r.x - x0));
            for (im.px[s..][0..@intCast(r.w)], c.px[c.at(r.x, y)..][0..@intCast(r.w)]) |a, *p| {
                const al = a >> 24;
                p.* = if (al == 255) a & 0xffffff else mix(p.*, a & 0xffffff, al + (al >> 7));
            }
        }
    }

    /// History graph, oldest value first, each 0..1. Filled below when asked.
    pub fn graph(c: *Canvas, r: Rect, vals: []const f32, start: usize, col: u32, filled: bool, width: f32) void {
        const old = c.push(r);
        defer c.clip = old;
        const v = c.vis(r);
        if (v.w <= 0 or vals.len < 2) return;
        const n = vals.len;
        const step = f(r.w) / f(n - 1);
        const pad = width;
        const hh = f(r.h) - 2 * pad;
        const yOf = struct {
            fn y(rr: Rect, p: f32, h: f32, val: f32) f32 {
                return f(rr.y) + p + h * (1 - std.math.clamp(val, 0, 1));
            }
        }.y;
        if (filled) {
            var x = v.x;
            while (x < v.x + v.w) : (x += 1) {
                const p = (f(x - r.x) + 0.5) / step;
                const i: usize = @min(n - 2, @as(usize, @intFromFloat(p)));
                const t = std.math.clamp(p - f(i), 0, 1);
                const val = vals[(start + i) % n] * (1 - t) + vals[(start + i + 1) % n] * t;
                const y0: i32 = @intFromFloat(yOf(r, pad, hh, val));
                var y = @max(v.y, y0);
                while (y < v.y + v.h) : (y += 1) {
                    const a: u32 = @intCast(30 + @divTrunc((r.y + r.h - y) * 80, @max(1, r.h)));
                    const q = &c.px[c.at(x, y)];
                    q.* = mix(q.*, col, a);
                }
            }
        }
        for (0..n - 1) |i| {
            c.line(f(r.x) + f(i) * step, yOf(r, pad, hh, vals[(start + i) % n]), f(r.x) + f(i + 1) * step, yOf(r, pad, hh, vals[(start + i + 1) % n]), width, col);
        }
    }
};

/// Area-averaged scaling to exactly w by h, cutting `src` to `from` first.
/// Returns null when out of memory.
pub fn resample(gpa: std.mem.Allocator, rgba: []const u8, sw: i32, from: Rect, w: i32, h: i32) ?Image {
    if (w <= 0 or h <= 0 or from.w <= 0 or from.h <= 0) return null;
    const out = gpa.alloc(u32, @intCast(w * h)) catch return null;
    const kx = f(from.w) / f(w);
    const ky = f(from.h) / f(h);
    var y: i32 = 0;
    while (y < h) : (y += 1) {
        const y0 = f(y) * ky;
        const y1 = @min(f(from.h), y0 + @max(ky, 1));
        var x: i32 = 0;
        while (x < w) : (x += 1) {
            const x0 = f(x) * kx;
            const x1 = @min(f(from.w), x0 + @max(kx, 1));
            var sum: [4]f32 = @splat(0);
            var tot: f32 = 0;
            var j: i32 = @intFromFloat(y0);
            while (f(j) < y1) : (j += 1) {
                const wy = @min(y1, f(j + 1)) - @max(y0, f(j));
                var i: i32 = @intFromFloat(x0);
                while (f(i) < x1) : (i += 1) {
                    const wt = wy * (@min(x1, f(i + 1)) - @max(x0, f(i)));
                    const s: usize = @intCast(((from.y + j) * sw + from.x + i) * 4);
                    const a = f(rgba[s + 3]) * wt;
                    for (0..3) |k| sum[k] += f(rgba[s + k]) * a;
                    sum[3] += a;
                    tot += wt;
                }
            }
            var v: u32 = @as(u32, @intFromFloat(@round(sum[3] / @max(tot, 0.0001)))) << 24;
            if (sum[3] > 0) for (0..3) |k| {
                v |= @as(u32, @intFromFloat(@min(255, @round(sum[k] / sum[3])))) << @intCast(16 - 8 * k);
            };
            out[@intCast(y * w + x)] = v;
        }
    }
    return .{ .w = w, .h = h, .px = out };
}

pub const Icon = enum { pulse, bars, grid, gear, chip, sliders, info, search, stop, pause, play, refresh, flag, folder, close, max, min, app, term, check, warn, start };

/// Line icons are lists of segments on a 24 by 24 grid.
fn strokes(i: Icon) []const [4]f32 {
    return switch (i) {
        .pulse => &.{ .{ 2, 13, 6, 13 }, .{ 6, 13, 9, 5 }, .{ 9, 5, 13, 20 }, .{ 13, 20, 16, 10 }, .{ 16, 10, 18, 13 }, .{ 18, 13, 22, 13 } },
        .bars => &.{ .{ 4, 20, 4, 15 }, .{ 9.3, 20, 9.3, 11 }, .{ 14.6, 20, 14.6, 7 }, .{ 20, 20, 20, 3 } },
        .grid => &.{ .{ 4, 4, 10, 4 }, .{ 10, 4, 10, 10 }, .{ 10, 10, 4, 10 }, .{ 4, 10, 4, 4 }, .{ 14, 4, 20, 4 }, .{ 20, 4, 20, 10 }, .{ 20, 10, 14, 10 }, .{ 14, 10, 14, 4 }, .{ 4, 14, 10, 14 }, .{ 10, 14, 10, 20 }, .{ 10, 20, 4, 20 }, .{ 4, 20, 4, 14 }, .{ 14, 14, 20, 14 }, .{ 20, 14, 20, 20 }, .{ 20, 20, 14, 20 }, .{ 14, 20, 14, 14 } },
        .gear => &.{ .{ 12, 2, 12, 5 }, .{ 12, 19, 12, 22 }, .{ 2, 12, 5, 12 }, .{ 19, 12, 22, 12 }, .{ 5, 5, 7, 7 }, .{ 17, 17, 19, 19 }, .{ 5, 19, 7, 17 }, .{ 17, 7, 19, 5 } },
        .chip => &.{ .{ 6, 6, 18, 6 }, .{ 18, 6, 18, 18 }, .{ 18, 18, 6, 18 }, .{ 6, 18, 6, 6 }, .{ 10, 10, 14, 10 }, .{ 14, 10, 14, 14 }, .{ 14, 14, 10, 14 }, .{ 10, 14, 10, 10 }, .{ 9, 2, 9, 6 }, .{ 15, 2, 15, 6 }, .{ 9, 18, 9, 22 }, .{ 15, 18, 15, 22 }, .{ 2, 9, 6, 9 }, .{ 2, 15, 6, 15 }, .{ 18, 9, 22, 9 }, .{ 18, 15, 22, 15 } },
        .sliders => &.{ .{ 3, 6, 21, 6 }, .{ 3, 12, 21, 12 }, .{ 3, 18, 21, 18 }, .{ 8, 4, 8, 8 }, .{ 16, 10, 16, 14 }, .{ 6, 16, 6, 20 } },
        .info => &.{ .{ 12, 11, 12, 17 }, .{ 12, 7, 12, 7.2 } },
        .search => &.{.{ 15, 15, 21, 21 }},
        .stop => &.{ .{ 8, 8, 16, 16 }, .{ 16, 8, 8, 16 } },
        .pause => &.{ .{ 8, 5, 8, 19 }, .{ 16, 5, 16, 19 } },
        .play, .start => &.{ .{ 7, 4, 19, 12 }, .{ 19, 12, 7, 20 }, .{ 7, 20, 7, 4 } },
        .refresh => &.{ .{ 19, 12, 17, 7 }, .{ 17, 7, 12, 5 }, .{ 12, 5, 7, 7 }, .{ 7, 7, 5, 12 }, .{ 5, 12, 7, 17 }, .{ 7, 17, 12, 19 }, .{ 12, 19, 17, 17 }, .{ 19, 5, 19, 12 }, .{ 19, 12, 13, 11 } },
        .flag => &.{ .{ 5, 3, 5, 21 }, .{ 5, 4, 19, 4 }, .{ 19, 4, 15, 9 }, .{ 15, 9, 19, 14 }, .{ 19, 14, 5, 14 } },
        .folder => &.{ .{ 3, 5, 10, 5 }, .{ 10, 5, 12, 8 }, .{ 12, 8, 21, 8 }, .{ 21, 8, 21, 19 }, .{ 21, 19, 3, 19 }, .{ 3, 19, 3, 5 } },
        .close => &.{ .{ 6, 6, 18, 18 }, .{ 18, 6, 6, 18 } },
        .max => &.{ .{ 6, 6, 18, 6 }, .{ 18, 6, 18, 18 }, .{ 18, 18, 6, 18 }, .{ 6, 18, 6, 6 } },
        .min => &.{.{ 6, 15, 18, 15 }},
        .app => &.{ .{ 4, 5, 20, 5 }, .{ 20, 5, 20, 19 }, .{ 20, 19, 4, 19 }, .{ 4, 19, 4, 5 }, .{ 4, 9, 20, 9 } },
        .term => &.{ .{ 3, 5, 21, 5 }, .{ 21, 5, 21, 19 }, .{ 21, 19, 3, 19 }, .{ 3, 19, 3, 5 }, .{ 7, 9, 10, 12 }, .{ 10, 12, 7, 15 }, .{ 12, 15, 17, 15 } },
        .check => &.{ .{ 5, 13, 10, 18 }, .{ 10, 18, 20, 6 } },
        .warn => &.{ .{ 12, 3, 22, 20 }, .{ 22, 20, 2, 20 }, .{ 2, 20, 12, 3 }, .{ 12, 9, 12, 14 }, .{ 12, 17, 12, 17.2 } },
    };
}

pub fn icon(c: *Canvas, i: Icon, x: i32, y: i32, size: i32, weight: f32, col: u32) void {
    if (c.vis(.{ .x = x, .y = y, .w = size, .h = size }).w == 0) return;
    const s = f(size) / 24;
    const ox = f(x);
    const oy = f(y);
    const w = @max(1.2, weight * s);
    for (strokes(i)) |l| c.line(ox + l[0] * s, oy + l[1] * s, ox + l[2] * s, oy + l[3] * s, w, col);
    switch (i) {
        .search => c.ring(ox + 10 * s, oy + 10 * s, 6 * s, w, col),
        .info, .stop => c.ring(ox + 12 * s, oy + 12 * s, 9.5 * s, w, col),
        .gear => {
            c.ring(ox + 12 * s, oy + 12 * s, 6.5 * s, w, col);
            c.ring(ox + 12 * s, oy + 12 * s, 2.5 * s, w, col);
        },
        else => {},
    }
}

/// The den's paw print, on a 24 by 24 grid.
pub fn paw(c: *Canvas, x: i32, y: i32, size: i32, col: u32) void {
    const s = f(size) / 24;
    const ox = f(x);
    const oy = f(y);
    c.disc(ox + 12 * s, oy + 15.5 * s, 4.6 * s, col);
    c.disc(ox + 8.6 * s, oy + 18 * s, 3 * s, col);
    c.disc(ox + 15.4 * s, oy + 18 * s, 3 * s, col);
    for ([_][2]f32{ .{ 4, 10.5 }, .{ 9, 5.5 }, .{ 15, 5.5 }, .{ 20, 10.5 } }) |t|
        c.line(ox + t[0] * s, oy + (t[1] - 1) * s, ox + t[0] * s, oy + (t[1] + 1) * s, 4.2 * s, col);
}
