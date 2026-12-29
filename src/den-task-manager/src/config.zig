//! Settings: one plain text file. Colors, font, icons and scene are separate
//! choices; a skin is a folder that offers all four and is checked before use.
const std = @import("std");
const text = @import("text.zig");
const gpa = std.heap.c_allocator;

extern fn dt_image_info(d: [*]const u8, n: c_int, w: *c_int, h: *c_int) c_int;

pub const Role = enum { background, panel, raised, line, text, dim, accent, selected, danger, icon, cpu, memory, disk, network, good };
pub const roles = std.enums.values(Role);
pub const role_names = [_][]const u8{ "Background", "Panels", "Buttons, headers", "Lines", "Text", "Quiet text", "Accent", "Selected row", "Danger", "Icons", "CPU", "Memory", "Disk", "Network", "All is well" };
pub const Colors = [roles.len]u32;

/// Sky blue, deep blue, crimson and charcoal.
const wolf: Colors = .{ 0x14171c, 0x1a1e25, 0x262c36, 0x34475f, 0xeaf1f8, 0x93a3b6, 0x5bbcff, 0x0d4596, 0xc4163a, 0x5bbcff, 0x5bbcff, 0x2f74e8, 0xe0234c, 0xaab6c4, 0x5bbcff };
/// The colors of the dashboard picture.
const neon: Colors = .{ 0x030814, 0x060e1f, 0x0a1a38, 0x1c5fb4, 0xeaf4ff, 0x8aa6cc, 0x1ea0ff, 0x0a4cc0, 0xe0284a, 0x1ea0ff, 0x17d4ff, 0x8d4dff, 0x12f04a, 0xff9c12, 0x12f04a };
pub const presets = [_]struct { name: []const u8, c: Colors }{ .{ .name = "wolf", .c = wolf }, .{ .name = "neon", .c = neon } };

pub const Settings = struct {
    skin: []const u8 = "",
    colors: []const u8 = "wolf",
    font: []const u8 = "",
    font_size: i32 = 13,
    icons: []const u8 = "line",
    scene: []const u8 = "wolf",
    scale: f32 = 0, // 0 follows the desktop
    refresh: f32 = 2,
    kernel_threads: bool = false,
    confirm: bool = true,
    fahrenheit: bool = false,
    sort: []const u8 = "cpu",
    descending: bool = true,
    width: i32 = 1180,
    height: i32 = 780,
};
pub var s: Settings = .{};
/// Colors the person changed one by one, on top of everything else.
pub var own: [roles.len]?u32 = @splat(null);
pub var c: Colors = wolf;
pub var dir: []const u8 = "";
pub var skin: ?Skin = null;
/// Why the chosen skin is not in use, for the Settings page.
pub var skin_error: []const u8 = "";

pub fn col(r: Role) u32 {
    return c[@intFromEnum(r)];
}

const head =
    \\# Den Task Manager settings. Edit freely while the program is closed.
    \\# colors: wolf, neon, or a file in the colors folder (without .conf)
    \\# font: a font file, or the file name of an installed font. Empty picks one.
    \\# icons: line, bold, or a folder in the icons folder
    \\# scene: wolf, none, or a picture in the scenes folder (or a full path)
    \\# skin: a folder in the skins folder; it fills in whatever says "skin"
    \\# scale 0 follows the desktop. refresh is in seconds.
    \\# color.NAME = #rrggbb changes one color.
    \\
;

pub fn join(parts: []const []const u8) []const u8 {
    return std.fs.path.join(gpa, parts) catch "";
}
pub fn dupe(v: []const u8) []const u8 {
    return gpa.dupe(u8, v) catch "";
}

pub fn load() void {
    var b: [std.fs.max_path_bytes]u8 = undefined;
    const exe = std.fs.selfExeDirPath(&b) catch "/";
    const x = std.posix.getenv("XDG_CONFIG_HOME") orelse "";
    const beside = join(&.{ exe, "den-task-manager.conf" });
    defer gpa.free(beside);
    if (std.fs.cwd().access(beside, .{})) {
        dir = dupe(exe);
    } else |_| {
        dir = if (x.len > 0) join(&.{ x, "den-task-manager" }) else join(&.{ std.posix.getenv("HOME") orelse "/tmp", ".config", "den-task-manager" });
    }
    const p = join(&.{ dir, "den-task-manager.conf" });
    defer gpa.free(p);
    if (std.fs.cwd().readFileAlloc(gpa, p, 1 << 20)) |d| {
        defer gpa.free(d);
        parse(d);
    } else |_| {}
    apply();
}

pub fn hex(v: []const u8) ?u32 {
    const t = std.mem.trimLeft(u8, v, "#");
    if (t.len != 6) return null;
    return std.fmt.parseInt(u24, t, 16) catch null;
}

const Line = struct { k: []const u8, v: []const u8 };
fn pair(l0: []const u8) ?Line {
    const l = std.mem.trim(u8, l0, " \t\r");
    if (l.len == 0 or l[0] == '#') return null;
    const eq = std.mem.indexOfScalar(u8, l, '=') orelse return .{ .k = l, .v = "" };
    return .{ .k = std.mem.trim(u8, l[0..eq], " \t"), .v = std.mem.trim(u8, l[eq + 1 ..], " \t") };
}

fn parse(d: []const u8) void {
    var it = std.mem.splitScalar(u8, d, '\n');
    while (it.next()) |l| {
        const p = pair(l) orelse continue;
        if (std.mem.startsWith(u8, p.k, "color.")) {
            const r = std.meta.stringToEnum(Role, p.k[6..]) orelse continue;
            own[@intFromEnum(r)] = hex(p.v);
            continue;
        }
        inline for (std.meta.fields(Settings)) |f| if (std.mem.eql(u8, p.k, f.name)) {
            const q = &@field(s, f.name);
            switch (@typeInfo(f.type)) {
                .bool => q.* = std.mem.eql(u8, p.v, "yes"),
                .float => q.* = std.fmt.parseFloat(f.type, p.v) catch q.*,
                .int => q.* = std.fmt.parseInt(f.type, p.v, 10) catch q.*,
                else => q.* = dupe(p.v),
            }
        };
    }
    s.width = std.math.clamp(s.width, 640, 16000);
    s.height = std.math.clamp(s.height, 420, 16000);
    s.font_size = std.math.clamp(s.font_size, 9, 24);
    if (!(s.scale >= 0.5 and s.scale <= 4)) s.scale = 0;
    if (!(s.refresh >= 0.5 and s.refresh <= 60)) s.refresh = 2;
}

pub fn save() void {
    var o: std.ArrayList(u8) = .empty;
    defer o.deinit(gpa);
    write(&o) catch return;
    std.fs.cwd().makePath(dir) catch return;
    // Written beside and renamed, so a crash never leaves half a file.
    const p = join(&.{ dir, "den-task-manager.conf" });
    defer gpa.free(p);
    const t = std.mem.concat(gpa, u8, &.{ p, ".new" }) catch return;
    defer gpa.free(t);
    std.fs.cwd().writeFile(.{ .sub_path = t, .data = o.items }) catch return;
    std.fs.cwd().rename(t, p) catch {};
}
fn write(o: *std.ArrayList(u8)) !void {
    try o.appendSlice(gpa, head);
    inline for (std.meta.fields(Settings)) |f| {
        const v = @field(s, f.name);
        switch (@typeInfo(f.type)) {
            .bool => try o.print(gpa, "{s} = {s}\n", .{ f.name, if (v) "yes" else "no" }),
            .float, .int => try o.print(gpa, "{s} = {d}\n", .{ f.name, v }),
            else => try o.print(gpa, "{s} = {s}\n", .{ f.name, v }),
        }
    }
    for (own, roles) |v, r| if (v) |x| try o.print(gpa, "color.{s} = #{x:0>6}\n", .{ @tagName(r), x });
}

// ---------------------------------------------------------------- skins

pub const Skin = struct {
    name: []const u8 = "",
    author: []const u8 = "",
    colors: Colors = wolf,
    font: []const u8 = "", // full path or empty
    icons: []const u8 = "", // full path or empty
    scene: []const u8 = "", // full path or empty

    fn deinit(k: *Skin) void {
        for ([_][]const u8{ k.name, k.author, k.font, k.icons, k.scene }) |x| if (x.len > 0) gpa.free(x);
    }
};

pub var problem_buf: [200]u8 = undefined;
fn bad(comptime f: []const u8, a: anytype) error{Bad} {
    skin_error = std.fmt.bufPrint(&problem_buf, f, a) catch "something is wrong with it";
    return error.Bad;
}

fn brightness(v: u32) f32 {
    var l: f32 = 0;
    for ([_]u5{ 16, 8, 0 }, [_]f32{ 0.2126, 0.7152, 0.0722 }) |sh, k| {
        const x = @as(f32, @floatFromInt((v >> sh) & 255)) / 255;
        l += k * (if (x <= 0.04045) x / 12.92 else std.math.pow(f32, (x + 0.055) / 1.055, 2.4));
    }
    return l;
}
pub fn contrast(a: u32, b: u32) f32 {
    const x = brightness(a);
    const y = brightness(b);
    return (@max(x, y) + 0.05) / (@min(x, y) + 0.05);
}

/// Colors from "role = #rrggbb" lines. Other keys go to `k`, or are an error.
fn readColors(d: []const u8, out: *Colors, k: ?*Skin, folder: []const u8) error{Bad}!void {
    var it = std.mem.splitScalar(u8, d, '\n');
    var n: usize = 0;
    while (it.next()) |l| {
        n += 1;
        const p = pair(l) orelse continue;
        if (std.meta.stringToEnum(Role, p.k)) |r| {
            out[@intFromEnum(r)] = hex(p.v) orelse return bad("line {d}: {s} needs a color like #5bbcff", .{ n, p.k });
            continue;
        }
        const x = k orelse return bad("line {d}: unknown setting \"{s}\"", .{ n, p.k[0..@min(p.k.len, 40)] });
        inline for (.{ "name", "author" }) |f| if (std.mem.eql(u8, p.k, f)) {
            @field(x, f) = dupe(p.v[0..@min(p.v.len, 60)]);
        };
        inline for (.{ "font", "icons", "scene" }) |f| if (std.mem.eql(u8, p.k, f) and p.v.len > 0) {
            // A skin can only use what is inside its own folder.
            if (std.mem.indexOfScalar(u8, p.v, '/') != null or p.v[0] == '.') return bad("line {d}: {s} must be a name inside the skin's folder", .{ n, f });
            @field(x, f) = join(&.{ folder, p.v });
        };
        if (std.mem.indexOf(u8, " name author font icons scene ", p.k) == null) return bad("line {d}: unknown setting \"{s}\"", .{ n, p.k[0..@min(p.k.len, 40)] });
    }
    if (contrast(out[@intFromEnum(Role.text)], out[@intFromEnum(Role.background)]) < 3) return bad("the text can't be read on this background", .{});
    if (contrast(out[@intFromEnum(Role.text)], out[@intFromEnum(Role.selected)]) < 2) return bad("the text can't be read on the selected row", .{});
}

/// Header check only: right kind of picture and a sane size.
pub fn checkImage(path: []const u8, max: c_int) error{Bad}!void {
    const f = std.fs.cwd().openFile(path, .{}) catch return bad("{s} is missing", .{std.fs.path.basename(path)});
    defer f.close();
    const st = f.stat() catch return bad("{s} can't be read", .{std.fs.path.basename(path)});
    if (st.kind != .file or st.size > 8 << 20) return bad("{s} is bigger than 8 MB", .{std.fs.path.basename(path)});
    const d = f.readToEndAlloc(gpa, 8 << 20) catch return bad("{s} can't be read", .{std.fs.path.basename(path)});
    defer gpa.free(d);
    var w: c_int = 0;
    var h: c_int = 0;
    if (dt_image_info(d.ptr, @intCast(d.len), &w, &h) == 0) return bad("{s} is not a PNG or JPEG picture", .{std.fs.path.basename(path)});
    if (w > max or h > max) return bad("{s} is larger than {d} pixels", .{ std.fs.path.basename(path), max });
}

/// Reads a skin folder and checks every part of it. `skin_error` says what is wrong.
pub fn openSkin(folder: []const u8) error{Bad}!Skin {
    skin_error = "";
    const p = join(&.{ folder, "skin.conf" });
    defer gpa.free(p);
    const d = std.fs.cwd().readFileAlloc(gpa, p, 64 << 10) catch return bad("no skin.conf in the folder", .{});
    defer gpa.free(d);
    if (!std.unicode.utf8ValidateSlice(d)) return bad("skin.conf is not plain text", .{});
    var k: Skin = .{};
    errdefer k.deinit();
    try readColors(d, &k.colors, &k, folder);
    if (k.scene.len > 0) try checkImage(k.scene, 4096);
    if (k.font.len > 0 and !text.usable(k.font)) return bad("{s} is not a font that works here", .{std.fs.path.basename(k.font)});
    if (k.icons.len > 0) {
        var i = std.fs.cwd().openDir(k.icons, .{ .iterate = true }) catch return bad("the icons folder is missing", .{});
        defer i.close();
        var it = i.iterate();
        var n: usize = 0;
        while (it.next() catch null) |e| : (n += 1) {
            if (n > 200) return bad("too many files in the icons folder", .{});
            const q = join(&.{ k.icons, e.name });
            defer gpa.free(q);
            try checkImage(q, 512);
        }
    }
    return k;
}

/// Works out the colors in use from the settings.
pub fn apply() void {
    if (skin) |*k| k.deinit();
    skin = null;
    skin_error = "";
    if (s.skin.len > 0) {
        const f = join(&.{ dir, "skins", s.skin });
        defer gpa.free(f);
        skin = openSkin(f) catch null;
    }
    c = wolf;
    for (presets) |p| if (std.mem.eql(u8, p.name, s.colors)) {
        c = p.c;
    };
    if (std.mem.eql(u8, s.colors, "skin")) {
        if (skin) |k| c = k.colors;
    } else {
        const f = std.fmt.allocPrint(gpa, "{s}/colors/{s}.conf", .{ dir, s.colors }) catch return;
        defer gpa.free(f);
        if (std.fs.cwd().readFileAlloc(gpa, f, 64 << 10)) |d| {
            defer gpa.free(d);
            var t = c;
            if (readColors(d, &t, null, "")) c = t else |_| {}
        } else |_| {}
    }
    for (own, &c) |v, *x| if (v) |y| {
        x.* = y;
    };
}
pub fn fontPath() []const u8 {
    if (!std.mem.eql(u8, s.font, "skin")) return s.font;
    return if (skin) |k| k.font else "";
}
/// Folder with icon pictures, or empty for the drawn ones.
pub fn iconDir() []const u8 {
    if (std.mem.eql(u8, s.icons, "line") or std.mem.eql(u8, s.icons, "bold")) return "";
    if (std.mem.eql(u8, s.icons, "skin")) return dupe(if (skin) |k| k.icons else "");
    return join(&.{ dir, "icons", s.icons });
}
/// Full path of the scene picture, or empty.
pub fn scenePath() []const u8 {
    if (std.mem.eql(u8, s.scene, "skin")) return dupe(if (skin) |k| k.scene else "");
    if (s.scene.len > 0 and s.scene[0] == '/') return dupe(s.scene);
    return join(&.{ dir, "scenes", s.scene });
}

test "settings survive a round trip" {
    s = .{ .colors = "neon", .refresh = 5, .confirm = false, .font = "Inter" };
    own[2] = 0x123456;
    var o: std.ArrayList(u8) = .empty;
    defer o.deinit(gpa);
    try write(&o);
    s = .{};
    own = @splat(null);
    parse(o.items);
    try std.testing.expectEqualStrings("neon", s.colors);
    try std.testing.expect(s.refresh == 5 and !s.confirm and own[2].? == 0x123456 and own[3] == null);
    s = .{};
    own = @splat(null);
}

test "skins are checked" {
    var t = std.testing.tmpDir(.{});
    defer t.cleanup();
    const p = try t.dir.realpathAlloc(std.testing.allocator, ".");
    defer std.testing.allocator.free(p);
    try std.testing.expectError(error.Bad, openSkin(p));
    const cases = [_]struct { []const u8, bool }{
        .{ "name = Good\naccent = #ff0000\n", true },
        .{ "accent = red\n", false },
        .{ "sparkle = #ff0000\n", false },
        .{ "scene = ../../etc/passwd\n", false },
        .{ "scene = missing.png\n", false },
        .{ "scene = skin.conf\n", false },
        .{ "text = #000000\nbackground = #000000\n", false },
        .{ "\xff\xfe", false },
    };
    for (cases) |x| {
        try t.dir.writeFile(.{ .sub_path = "skin.conf", .data = x[0] });
        if (openSkin(p)) |k0| {
            var k = k0;
            k.deinit();
            try std.testing.expect(x[1]);
        } else |_| try std.testing.expect(!x[1] and skin_error.len > 0);
    }
}
