//! Wolf's artwork -> the raw BGRA pictures zdesk loads.
const std = @import("std");
const files = @import("files.zig");
const image = @import("image.zig");
const Allocator = std.mem.Allocator;
const Image = image.Image;

const icon_size = 64;

/// Reads wallpaper.png, my-pc-icon.png and recycle-bins-empty-full.png; writes wallpaper.bgra
/// (1920x1080) and computer, trash-empty and trash-full.bgra (64x64).
pub fn convertAll(gpa: Allocator, src_path: []const u8, out_path: []const u8) !void {
    var src = try std.fs.cwd().openDir(src_path, .{});
    defer src.close();
    var out = try std.fs.cwd().makeOpenPath(out_path, .{});
    defer out.close();

    const wallpaper = try load(gpa, src, "wallpaper.png");
    try save(gpa, out, "wallpaper.bgra", try wallpaper.resize(gpa, 1920, 1080, coverBox(wallpaper, 1920, 1080)));

    // My PC: a badge with rounded corners
    const pc_art = try load(gpa, src, "my-pc-icon.png");
    const pc = try pc_art.resize(gpa, 256, 256, pc_art.fullBox());
    roundCorners(pc, 56);
    try save(gpa, out, "computer.bgra", try pc.resize(gpa, icon_size, icon_size, pc.fullBox()));

    // recycle bins: left half empty, right half full
    const bins = try load(gpa, src, "recycle-bins-empty-full.png");
    const half = bins.w / 2;
    try saveBin(gpa, out, "trash-empty.bgra", try bins.crop(gpa, 0, 0, half, bins.h));
    try saveBin(gpa, out, "trash-full.bgra", try bins.crop(gpa, half, 0, bins.w - half, bins.h));
    try files.print("art ok\n", .{});
}

pub fn convertIcon(gpa: Allocator, in: []const u8, out: []const u8) !void {
    const im = try load(gpa, std.fs.cwd(), in);
    try save(gpa, std.fs.cwd(), out, try im.resize(gpa, icon_size, icon_size, im.fullBox()));
}

fn load(gpa: Allocator, dir: std.fs.Dir, name: []const u8) !Image {
    return image.decodePng(gpa, try dir.readFileAlloc(gpa, name, 256 << 20)) catch |err| {
        std.debug.print("{s}: {s}\n", .{ name, @errorName(err) });
        return err;
    };
}

fn save(gpa: Allocator, dir: std.fs.Dir, name: []const u8, im: Image) !void {
    const bgra = try gpa.dupe([4]u8, im.px);
    for (bgra) |*p| std.mem.swap(u8, &p[0], &p[2]);
    try dir.writeFile(.{ .sub_path = name, .data = std.mem.sliceAsBytes(bgra) });
}

/// The centred part of the picture that fills w x h without stretching.
fn coverBox(im: Image, w: f64, h: f64) image.Box {
    const iw: f64 = @floatFromInt(im.w);
    const ih: f64 = @floatFromInt(im.h);
    const cw = @min(iw, ih * w / h);
    const ch = @min(ih, iw * h / w);
    return .{ .x0 = (iw - cw) / 2, .y0 = (ih - ch) / 2, .x1 = (iw + cw) / 2, .y1 = (ih + ch) / 2 };
}

fn roundCorners(im: Image, radius: usize) void {
    for (0..im.h) |y| for (0..im.w) |x| {
        const dx = radius -| @min(x, im.w - 1 - x);
        const dy = radius -| @min(y, im.h - 1 - y);
        if (dx * dx + dy * dy > radius * radius + radius) im.px[y * im.w + x][3] = 0;
    };
}

/// Trims the empty border, centres the bin on a square and saves it as an icon.
fn saveBin(gpa: Allocator, out: std.fs.Dir, name: []const u8, im: Image) !void {
    var x0 = im.w;
    var y0 = im.h;
    var x1: usize = 0;
    var y1: usize = 0;
    for (0..im.h) |y| for (0..im.w) |x| {
        if (im.px[y * im.w + x][3] <= 24) continue; // faint glow counts as empty
        x0 = @min(x0, x);
        y0 = @min(y0, y);
        x1 = @max(x1, x + 1);
        y1 = @max(y1, y + 1);
    };
    if (x1 == 0) return error.EmptyPicture;
    const bin = try im.crop(gpa, x0, y0, x1 - x0, y1 - y0);
    const side = @max(bin.w, bin.h);
    const square = try Image.init(gpa, side, side);
    const left = (side - bin.w) / 2;
    const top = (side - bin.h) / 2;
    for (0..bin.h) |y| @memcpy(square.px[(top + y) * side + left ..][0..bin.w], bin.px[y * bin.w ..][0..bin.w]);
    try save(gpa, out, name, try square.resize(gpa, icon_size, icon_size, square.fullBox()));
}

test {
    _ = image;
}
