//! Draws the window and records what can be clicked. The window is drawn in
//! bands, so everything here runs once per band and must not change state
//! except in the first one.
const std = @import("std");
const gfx = @import("gfx.zig");
const text = @import("text.zig");
const sys = @import("sys.zig");
const cfg = @import("config.zig");
const apps = @import("apps.zig");
const act = @import("act.zig");
const options = @import("options");
const Rect = gfx.Rect;
const Icon = gfx.Icon;
const gpa = std.heap.c_allocator;

pub const Page = enum { processes, performance, applications, services, resources, settings, about };
const nav = [_]struct { []const u8, Icon }{ .{ "Processes", .pulse }, .{ "Performance", .bars }, .{ "Applications", .grid }, .{ "Services", .gear }, .{ "Resources", .chip }, .{ "Settings", .sliders }, .{ "About", .info } };

pub const Act = enum { none, title, min, max, close, page, options, end, pause, refresh, priority, search, header, row, scrollbar, table, menu, menu_item, dismiss, yes, no, skin, colors, icons, scene, font, field, unset_color, size, scale, interval, toggle, degrees, folder, svc_start, svc_stop, svc_restart };
pub const Hit = struct { r: Rect, act: Act, i: usize = 0 };
pub var hits: std.ArrayList(Hit) = .empty;

/// One line of text being typed.
pub const Edit = struct {
    b: [256]u8 = undefined,
    n: usize = 0,
    cur: usize = 0,
    pub fn text(e: *const Edit) []const u8 {
        return e.b[0..e.n];
    }
    pub fn set(e: *Edit, s: []const u8) void {
        e.n = @min(s.len, e.b.len);
        @memcpy(e.b[0..e.n], s[0..e.n]);
        e.cur = e.n;
    }
    pub fn insert(e: *Edit, s: []const u8) void {
        if (e.n + s.len > e.b.len) return;
        std.mem.copyBackwards(u8, e.b[e.cur + s.len .. e.n + s.len], e.b[e.cur..e.n]);
        @memcpy(e.b[e.cur..][0..s.len], s);
        e.n += s.len;
        e.cur += s.len;
    }
    pub fn left(e: *Edit) void {
        while (e.cur > 0) {
            e.cur -= 1;
            if (e.b[e.cur] & 0xc0 != 0x80) break;
        }
    }
    pub fn right(e: *Edit) void {
        while (e.cur < e.n) {
            e.cur += 1;
            if (e.cur == e.n or e.b[e.cur] & 0xc0 != 0x80) break;
        }
    }
    pub fn erase(e: *Edit, forward: bool) void {
        const from = e.cur;
        if (forward) e.right() else e.left();
        const a = @min(from, e.cur);
        const z = @max(from, e.cur);
        std.mem.copyForwards(u8, e.b[a..], e.b[z..e.n]);
        e.n -= z - a;
        e.cur = a;
    }
};

pub const Focus = enum { none, search, font, scene, color };
pub var focus: Focus = .none;
pub var focus_color: usize = 0;
pub var search: Edit = .{};
pub var edit: Edit = .{};

pub var page: Page = .processes;
pub var c: gfx.Canvas = undefined;
var first = true;
pub var scale: f32 = 1;
pub var mx: i32 = -1;
pub var my: i32 = -1;
pub var maximized = false;

pub const Key = enum { name, pid, cpu, memory, read, write, network, user, threads, count, unit, state, kind };
pub var sort: Key = .cpu;
pub var down = true;
pub var app_sort: Key = .cpu;
pub var app_down = true;
pub var svc_sort: Key = .unit;
pub var svc_down = false;

/// Rows on screen: positions in sys.procs, groups or act.services.
pub var view: std.ArrayList(u32) = .empty;
pub var scroll: [7]f32 = @splat(0);
pub var rows_fit: i32 = 1;
pub var content_h: i32 = 0;
pub var view_h: i32 = 0;
pub var bar: Rect = .{};
pub var row_top: i32 = 0;

pub var sel: act.Target = .{ .pid = 0, .start = 0 };
pub var sel_app: i32 = -1;
pub var sel_svc: Edit = .{};
pub var sel_svc_user = false;

pub const Group = struct { app: i32, cpu: f32 = 0, mem: u64 = 0, rd: f32 = 0, wr: f32 = 0, net: f32 = 0, n: u32 = 0, stopped: u32 = 0 };
pub var groups: std.ArrayList(Group) = .empty;

pub const Item = struct { label: []const u8, cmd: enum { end, kill, pause, cont, location, nice }, v: i32 = 0, sep: bool = false, on: bool = false };
pub var menu: ?struct { x: i32, y: i32, items: []const Item } = null;
pub const Ask = struct { title: [96]u8 = undefined, tn: usize = 0, detail: []const u8, yes: []const u8 };
pub var ask: ?Ask = null;

pub fn S(v: i32) i32 {
    return @intFromFloat(@round(@as(f32, @floatFromInt(v)) * scale));
}
fn col(r: cfg.Role) u32 {
    return cfg.col(r);
}
fn fs() i32 {
    return S(cfg.s.font_size);
}

// ---------------------------------------------------------------- small pieces

var tmp_buf: [8192]u8 = undefined;
var tmp_at: usize = 0;
/// Text that lives until the next band.
pub fn tmp(comptime f: []const u8, a: anytype) []const u8 {
    const s = std.fmt.bufPrint(tmp_buf[tmp_at..], f, a) catch blk: {
        tmp_at = 0;
        break :blk std.fmt.bufPrint(&tmp_buf, f, a) catch "";
    };
    tmp_at += s.len;
    return s;
}
pub fn bytes(v: u64) []const u8 {
    const x: f64 = @floatFromInt(v);
    if (v >= 1 << 40) return tmp("{d:.1} TB", .{x / (1 << 40)});
    if (v >= 1 << 30) return tmp("{d:.1} GB", .{x / (1 << 30)});
    if (v >= 1 << 20) return tmp("{d:.1} MB", .{x / (1 << 20)});
    return tmp("{d:.0} KB", .{x / 1024});
}
pub fn rate(v: f32) []const u8 {
    if (v >= 1 << 30) return tmp("{d:.1} GB/s", .{v / (1 << 30)});
    if (v >= 1 << 20) return tmp("{d:.1} MB/s", .{v / (1 << 20)});
    if (v > 0 and v < 1024) return "<1 KB/s";
    return tmp("{d:.0} KB/s", .{v / 1024});
}

fn hit(r: Rect, a: Act, i: usize) void {
    if (!first) return;
    const v = r.cut(c.clip);
    if (v.w > 0 and v.h > 0) hits.append(gpa, .{ .r = v, .act = a, .i = i }) catch {};
}
var modal = false;
fn hot(r: Rect) bool {
    return !modal and r.cut(c.clip).has(mx, my);
}
pub fn hitAt(x: i32, y: i32) ?usize {
    var i = hits.items.len;
    while (i > 0) {
        i -= 1;
        if (hits.items[i].r.has(x, y)) return i;
    }
    return null;
}
fn label(x: i32, y: i32, h: i32, s: []const u8, k: u32, max: i32) void {
    text.draw(&c, x, y, h, s, fs(), k, false, max);
}
fn strong(x: i32, y: i32, h: i32, s: []const u8, k: u32, max: i32) void {
    text.draw(&c, x, y, h, s, fs(), k, true, max);
}
fn small(x: i32, y: i32, h: i32, s: []const u8, k: u32, max: i32) void {
    text.draw(&c, x, y, h, s, fs() - S(1), k, false, max);
}
fn rightText(r: Rect, s: []const u8, k: u32) void {
    const w = text.width(s, fs(), false);
    label(@max(r.x, r.x + r.w - w), r.y, r.h, s, k, r.w);
}
fn centered(r: Rect, s: []const u8, k: u32) void {
    const w = @min(text.width(s, fs(), false), r.w);
    label(r.x + @divTrunc(r.w - w, 2), r.y, r.h, s, k, r.w);
}
fn on(bg: u32) u32 {
    return if (cfg.contrast(0xffffff, bg) >= 3) 0xffffff else 0x10141a;
}
/// Metallic look: light on top, full colour in the middle, darker below.
fn metal(r: Rect, rad: i32, k: u32, lit: bool) void {
    c.sheen(r, rad, gfx.mix(k, 0xffffff, if (lit) 110 else 78), k, gfx.mix(k, 0, 90));
}

const IconImage = struct { icon: Icon, size: i32, im: gfx.Image };
var icon_images: std.ArrayList(IconImage) = .empty;
var icon_dir: []const u8 = "";
pub fn resetIcons() void {
    for (icon_images.items) |i| if (i.im.px.len > 0) gpa.free(i.im.px);
    icon_images.clearRetainingCapacity();
    if (icon_dir.len > 0) gpa.free(icon_dir);
    icon_dir = cfg.iconDir();
}
fn icon(i: Icon, x: i32, y: i32, z: i32, k: u32) void {
    if (icon_dir.len > 0) {
        if (c.vis(.{ .x = x, .y = y, .w = z, .h = z }).w == 0) return;
        const im = for (icon_images.items) |*q| {
            if (q.icon == i and q.size == z) break q.im;
        } else blk: {
            const p = std.fmt.allocPrint(gpa, "{s}/{s}.png", .{ icon_dir, @tagName(i) }) catch return;
            defer gpa.free(p);
            const im = apps.loadFit(p, z) orelse gfx.Image{};
            icon_images.append(gpa, .{ .icon = i, .size = z, .im = im }) catch {};
            break :blk im;
        };
        if (im.w > 0) return c.image(x + @divTrunc(z - im.w, 2), y + @divTrunc(z - im.h, 2), im);
    }
    gfx.icon(&c, i, x, y, z, if (std.mem.eql(u8, cfg.s.icons, "bold")) 3 else 1.8, k);
}

/// The logo in a square with empty space above and below, for the desktop.
pub const logo_icon = @embedFile("logo_icon");
const Logo = struct { size: i32 = 0, im: gfx.Image = .{} };
var logos: [3]Logo = .{ .{}, .{}, .{} }; // title bar, About page, its own row
/// The logo is only ever scaled as a whole: no cutting, no recoloring.
/// `z` is the side of the square it is centered in.
fn logo(slot: usize, x: i32, y: i32, z: i32) void {
    const l = &logos[slot];
    if (l.size != z) {
        if (l.im.px.len > 0) gpa.free(l.im.px);
        l.* = .{ .size = z, .im = apps.fit(if (slot == 1) @embedFile("logo_large") else @embedFile("logo_small"), z) orelse .{} };
    }
    c.image(x + @divTrunc(z - l.im.w, 2), y + @divTrunc(z - l.im.h, 2), l.im);
}
pub fn dropBigLogo() void {
    if (logos[1].im.px.len > 0) gpa.free(logos[1].im.px);
    logos[1] = .{};
}

var scene_im: gfx.Image = .{};
var scene_for: [2]i32 = .{ 0, 0 };
pub fn resetScene() void {
    if (scene_im.px.len > 0) gpa.free(scene_im.px);
    scene_im = .{};
    scene_for = .{ 0, 0 };
}
fn scene(r: Rect) void {
    if (scene_for[0] != r.w or scene_for[1] != r.h) {
        resetScene();
        scene_for = .{ r.w, r.h };
        if (std.mem.eql(u8, cfg.s.scene, "wolf")) {
            scene_im = apps.cover(@embedFile("scene"), r.w, r.h) orelse .{};
        } else {
            const p = cfg.scenePath();
            defer gpa.free(p);
            if (std.fs.cwd().readFileAlloc(gpa, p, 8 << 20)) |d| {
                defer gpa.free(d);
                scene_im = apps.cover(d, r.w, r.h) orelse .{};
            } else |_| {}
        }
    }
    c.image(r.x, r.y, scene_im);
}

// ---------------------------------------------------------------- lists

pub fn rebuild() void {
    view.clearRetainingCapacity();
    const q = search.text();
    switch (page) {
        .processes => {
            for (sys.procs.items, 0..) |*p, i| {
                if (p.kernel and !cfg.s.kernel_threads) continue;
                if (q.len > 0) {
                    var b: [16]u8 = undefined;
                    const pid = std.fmt.bufPrint(&b, "{d}", .{p.pid}) catch "";
                    if (std.ascii.indexOfIgnoreCase(p.name(), q) == null and !std.mem.startsWith(u8, pid, q) and !std.ascii.eqlIgnoreCase(sys.user(p.uid), q)) continue;
                }
                view.append(gpa, @intCast(i)) catch return;
            }
            std.sort.pdq(u32, view.items, {}, lessProc);
        },
        .applications => {
            apps.load();
            groups.clearRetainingCapacity();
            for (sys.procs.items) |*p| {
                if (p.kernel) continue;
                const a = apps.of(p) orelse continue;
                if (!a.shown) continue;
                const g = for (groups.items) |*g| {
                    if (g.app == p.app) break g;
                } else blk: {
                    if (q.len > 0 and std.ascii.indexOfIgnoreCase(a.name, q) == null) continue;
                    groups.append(gpa, .{ .app = p.app }) catch return;
                    break :blk &groups.items[groups.items.len - 1];
                };
                g.cpu += p.cpu;
                g.mem += p.mem;
                g.rd += p.rd;
                g.wr += p.wr;
                g.net += p.net;
                g.n += 1;
                if (p.state == 'T') g.stopped += 1;
            }
            for (0..groups.items.len) |i| view.append(gpa, @intCast(i)) catch return;
            std.sort.pdq(u32, view.items, {}, lessGroup);
        },
        .services => {
            for (act.services.items, 0..) |s, i| {
                if (q.len > 0 and std.ascii.indexOfIgnoreCase(s.name, q) == null and std.ascii.indexOfIgnoreCase(s.desc, q) == null) continue;
                view.append(gpa, @intCast(i)) catch return;
            }
            std.sort.pdq(u32, view.items, {}, lessService);
        },
        else => {},
    }
}
fn order(a: anytype, b: anytype, desc: bool) ?bool {
    if (a == b) return null;
    return if (desc) a > b else a < b;
}
fn lessProc(_: void, i: u32, j: u32) bool {
    const a = &sys.procs.items[i];
    const b = &sys.procs.items[j];
    const r: ?bool = switch (sort) {
        .name => switch (std.ascii.orderIgnoreCase(a.name(), b.name())) {
            .eq => null,
            .lt => !down,
            .gt => down,
        },
        .cpu => order(a.cpu, b.cpu, down) orelse order(a.mem, b.mem, down),
        .memory => order(a.mem, b.mem, down),
        .read => order(a.rd, b.rd, down),
        .write => order(a.wr, b.wr, down),
        .network => order(a.net, b.net, down),
        .user => order(a.uid, b.uid, down),
        .threads => order(a.threads, b.threads, down),
        else => order(a.pid, b.pid, down),
    };
    return r orelse (a.pid < b.pid);
}
fn lessGroup(_: void, i: u32, j: u32) bool {
    const a = &groups.items[i];
    const b = &groups.items[j];
    const r: ?bool = switch (app_sort) {
        .cpu => order(a.cpu, b.cpu, app_down) orelse order(a.mem, b.mem, app_down),
        .memory => order(a.mem, b.mem, app_down),
        .read => order(a.rd, b.rd, app_down),
        .write => order(a.wr, b.wr, app_down),
        .network => order(a.net, b.net, app_down),
        .count => order(a.n, b.n, app_down),
        else => switch (std.ascii.orderIgnoreCase(apps.list.items[@intCast(a.app)].name, apps.list.items[@intCast(b.app)].name)) {
            .eq => null,
            .lt => !app_down,
            .gt => app_down,
        },
    };
    return r orelse (a.app < b.app);
}
fn lessService(_: void, i: u32, j: u32) bool {
    const a = &act.services.items[i];
    const b = &act.services.items[j];
    const o = switch (svc_sort) {
        .state => std.mem.order(u8, a.sub, b.sub),
        .kind => std.math.order(@intFromBool(a.user), @intFromBool(b.user)),
        .name => std.ascii.orderIgnoreCase(a.desc, b.desc),
        else => std.math.Order.eq,
    };
    if (o != .eq) return (o == .lt) != svc_down;
    const u = std.ascii.orderIgnoreCase(a.name, b.name);
    if (u == .eq) return i < j;
    return (u == .lt) != (svc_down and svc_sort == .unit);
}
pub fn selected() ?*sys.Proc {
    const p = sys.find(sel.pid) orelse return null;
    return if (p.start == sel.start) p else null;
}
pub fn selectedGroup() ?*Group {
    for (groups.items) |*g| if (g.app == sel_app) return g;
    return null;
}
pub fn selectedService() ?*act.Service {
    for (act.services.items) |*s| if (s.user == sel_svc_user and std.mem.eql(u8, s.unit, sel_svc.text())) return s;
    return null;
}
pub fn rowH() i32 {
    return fs() + S(17);
}

// ---------------------------------------------------------------- the window

pub fn draw(px: []u32, w: i32, h: i32, y0: i32, rows: i32) void {
    c = .init(px, w, h, y0, rows);
    first = y0 == 0;
    tmp_at = 0;
    if (first) {
        hits.clearRetainingCapacity();
        bar = .{};
    }
    modal = menu != null or ask != null;
    c.fill(c.clip, col(.background));

    const top = S(48);
    const side = S(224);
    title(.{ .w = w, .h = top });
    sidebar(.{ .y = top, .w = side, .h = h - top });
    const body: Rect = .{ .x = side + 1, .y = top, .w = w - side - 1, .h = h - top };
    const foot = S(30);
    const inner: Rect = .{ .x = body.x + S(12), .y = body.y + S(56), .w = body.w - S(24), .h = body.h - S(56) - foot };
    toolbar(.{ .x = body.x, .y = body.y, .w = body.w, .h = S(56) });
    switch (page) {
        .processes => {
            const ch = std.math.clamp(@divTrunc(inner.h, 3), S(118), S(178));
            cards(.{ .x = inner.x, .y = inner.y, .w = inner.w, .h = ch });
            processes(.{ .x = inner.x, .y = inner.y + ch + S(10), .w = inner.w, .h = inner.h - ch - S(10) });
        },
        .performance => performance(inner),
        .applications => applications(inner),
        .services => services(inner),
        .resources => resources(inner),
        .settings => settings(inner),
        .about => about(inner),
    }
    status(.{ .x = body.x, .y = h - foot, .w = body.w, .h = foot });
    // Frame, as in the dashboard picture.
    const k = col(.line);
    for ([_]Rect{ .{ .w = w, .h = 1 }, .{ .y = h - 1, .w = w, .h = 1 }, .{ .w = 1, .h = h }, .{ .x = w - 1, .w = 1, .h = h } }) |r| c.fill(r, k);
    modal = false;
    drawMenu(w, h);
    drawAsk(w, h);
}

fn title(r: Rect) void {
    c.fill(r, col(.panel));
    c.fill(.{ .y = r.h - 1, .w = r.w, .h = 1 }, col(.line));
    hit(r, .title, 0);
    logo(0, S(10), S(-3), S(54)); // 54 x 36
    text.draw(&c, S(76), 0, r.h, "Den Task Manager", fs() + S(6), col(.text), true, r.w - S(248));
    const Button = struct { Icon, Act };
    const buttons = if (options.zigos) [_]Button{ .{ .close, .close }, .{ .min, .min } } else [_]Button{ .{ .close, .close }, .{ .max, .max }, .{ .min, .min } };
    for (buttons, 0..) |b, i| {
        const q: Rect = .{ .x = r.w - S(46) - @as(i32, @intCast(i)) * S(44), .y = S(8), .w = S(38), .h = S(32) };
        const h = hot(q);
        if (h and b[1] == .close) metal(q, S(4), col(.danger), true) else c.frame(q, S(4), col(.line), if (h) col(.raised) else col(.panel));
        icon(b[0], q.x + S(10), q.y + S(7), S(18), if (h and b[1] == .close) on(col(.danger)) else col(.text));
        hit(q, b[1], 0);
    }
}

fn sidebar(r: Rect) void {
    c.fill(r, col(.panel));
    c.fill(.{ .x = r.w, .y = r.y, .w = 1, .h = r.h }, col(.line));
    const ih = S(42);
    const foot = S(76);
    const list_h = ih * @as(i32, nav.len) + S(16);
    const room = r.h - list_h - foot;
    var y = r.y;
    if (!std.mem.eql(u8, cfg.s.scene, "none") and room >= S(90)) {
        const sh = @min(room, @divTrunc(r.w * 11, 10));
        scene(.{ .x = 1, .y = y, .w = r.w - 1, .h = sh });
        y += sh;
        c.fill(.{ .y = y, .w = r.w, .h = 1 }, col(.line));
    }
    y += S(8);
    for (nav, 0..) |n, i| {
        const q: Rect = .{ .x = S(6), .y = y, .w = r.w - S(12), .h = ih - S(2) };
        const active = @intFromEnum(page) == i;
        if (active) {
            c.frame(q, S(5), col(.accent), col(.selected));
            c.round(.{ .x = q.x, .y = q.y, .w = S(4), .h = q.h }, S(2), col(.accent));
        } else if (hot(q)) c.round(q, S(5), col(.raised));
        icon(n[1], q.x + S(16), q.y + @divTrunc(q.h - S(22), 2), S(22), if (active) on(col(.selected)) else col(.icon));
        label(q.x + S(54), q.y, q.h, n[0], if (active) on(col(.selected)) else col(.text), q.w - S(60));
        if (i == 0) rightText(.{ .x = q.x + S(120), .y = q.y, .w = q.w - S(132), .h = q.h }, tmp("({d})", .{procCount()}), if (active) on(col(.selected)) else col(.dim));
        hit(q, .page, i);
        y += ih;
    }
    if (r.y + r.h - y < foot) return;
    const f: Rect = .{ .x = 0, .y = r.y + r.h - foot, .w = r.w, .h = foot };
    c.fill(.{ .x = S(14), .y = f.y, .w = r.w - S(28), .h = 1 }, col(.line));
    gfx.paw(&c, S(16), f.y + S(18), S(40), col(.accent));
    strong(S(68), f.y + S(17), S(22), "Den Task Manager", col(.accent), r.w - S(74));
    small(S(68), f.y + S(38), S(20), "by Wolf Tech", col(.dim), r.w - S(74));
}
fn procCount() usize {
    if (cfg.s.kernel_threads) return sys.procs.items.len;
    var n: usize = 0;
    for (sys.procs.items) |p| n += @intFromBool(!p.kernel);
    return n;
}

fn tool(x: *i32, y: i32, i: Icon, s: []const u8, a: Act, ok: bool, red: bool, end: i32) void {
    const w = text.width(s, fs(), false) + S(48);
    if (x.* + w > end) return;
    const r: Rect = .{ .x = x.*, .y = y, .w = w, .h = S(36) };
    x.* += w + S(6);
    const h = hot(r) and ok;
    var k = if (ok) col(.text) else gfx.mix(col(.background), col(.dim), 130);
    if (red and ok) {
        metal(r, S(5), col(.danger), h);
        k = on(col(.danger));
    } else c.frame(r, S(5), if (ok) col(.line) else col(.raised), if (h) gfx.mix(col(.raised), col(.accent), 40) else if (ok) col(.raised) else col(.background));
    icon(i, r.x + S(10), r.y + S(8), S(20), if (ok and !red) col(.icon) else k);
    label(r.x + S(37), r.y, r.h, s, k, w);
    if (ok) hit(r, a, 0);
}

fn toolbar(r: Rect) void {
    const y = r.y + S(10);
    var x = r.x + S(12);
    const has_search = page == .processes or page == .applications or page == .services;
    const sw = if (has_search) std.math.clamp(@divTrunc(r.w, 4), S(130), S(250)) else 0;
    const end = r.x + r.w - S(16) - sw;
    if (page == .settings) {
        text.draw(&c, x + S(4), y, S(36), "Settings", fs() + S(4), col(.text), true, S(300));
    } else if (page == .services) {
        const s = selectedService();
        const run = s != null and std.mem.eql(u8, s.?.active, "active");
        tool(&x, y, .start, "Start", .svc_start, s != null and !run, false, end);
        tool(&x, y, .stop, "Stop", .svc_stop, run, true, end);
        tool(&x, y, .refresh, "Restart", .svc_restart, run, false, end);
    } else {
        tool(&x, y, .gear, "Options", .options, true, false, end);
        if (page == .processes or page == .applications) {
            const is_app = page == .applications;
            const some = if (is_app) selectedGroup() != null else selected() != null;
            const stopped = if (is_app) (if (selectedGroup()) |g| g.stopped == g.n else false) else (if (selected()) |p| p.state == 'T' else false);
            tool(&x, y, .stop, if (is_app) "End application" else "End process", .end, some, true, end);
            tool(&x, y, if (stopped) .play else .pause, if (stopped) "Resume" else "Suspend", .pause, some, false, end);
            tool(&x, y, .flag, "Priority", .priority, some, false, end);
        }
    }
    if (page != .settings and page != .about) tool(&x, y, .refresh, "Refresh", .refresh, true, false, end);
    if (has_search) {
        const q: Rect = .{ .x = r.x + r.w - S(12) - sw, .y = y, .w = sw, .h = S(36) };
        c.frame(q, S(5), if (focus == .search) col(.accent) else col(.line), col(.panel));
        icon(.search, q.x + S(9), q.y + S(8), S(20), col(.icon));
        field(.{ .x = q.x + S(34), .y = q.y, .w = q.w - S(40), .h = q.h }, &search, focus == .search, switch (page) {
            .processes => "Search processes",
            .applications => "Search applications",
            else => "Search services",
        });
        hit(q, .search, 0);
    }
}

fn field(r: Rect, e: *const Edit, focused: bool, hint: []const u8) void {
    const old = c.push(r);
    defer c.clip = old;
    if (e.n == 0) label(r.x + S(2), r.y, r.h, hint, col(.dim), r.w);
    const cw = text.width(e.b[0..e.cur], fs(), false);
    const off = @max(0, cw - r.w + S(6));
    label(r.x + S(2) - off, r.y, r.h, e.text(), col(.text), 1 << 20);
    if (focused) c.fill(.{ .x = r.x + S(2) - off + cw, .y = r.y + S(8), .w = @max(1, S(1)), .h = r.h - S(16) }, col(.accent));
}

fn status(r: Rect) void {
    c.fill(.{ .x = r.x, .y = r.y, .w = r.w, .h = 1 }, col(.line));
    const mem_full = sys.mem.total > 0 and sys.memUsed() * 10 > sys.mem.total * 9;
    const busy = sys.cpu > 90 or mem_full;
    const right = tmp("Uptime: {s}    Processes: {d}  |  Threads: {d}", .{ uptime(), procCount(), sys.threads });
    const rw = text.width(right, fs(), false);
    const room = r.w - S(44);
    const bad = act.msg.len > 0 and act.msg_bad;
    c.disc(@floatFromInt(r.x + S(20)), @as(f32, @floatFromInt(r.y)) + @as(f32, @floatFromInt(r.h)) / 2, @as(f32, @floatFromInt(S(9))) / 2, if (busy or bad) col(.danger) else col(.good));
    const s = if (act.msg.len > 0) act.msg else if (mem_full) "Memory is almost full" else if (busy) "Processor is at its limit" else "System running smoothly";
    const lw = text.width(s, fs(), false);
    label(r.x + S(34), r.y, r.h, s, if (bad) col(.text) else col(.dim), room);
    if (lw + rw + S(20) < room) label(r.x + r.w - rw - S(14), r.y, r.h, right, col(.dim), rw + 1);
}
fn uptime() []const u8 {
    const u = sys.uptime();
    if (u >= 86400) return tmp("{d}d {d:0>2}:{d:0>2}:{d:0>2}", .{ u / 86400, u / 3600 % 24, u / 60 % 60, u % 60 });
    return tmp("{d:0>2}:{d:0>2}:{d:0>2}", .{ u / 3600, u / 60 % 60, u % 60 });
}

// ---------------------------------------------------------------- processes

fn panel(r: Rect) void {
    c.frame(r, S(7), col(.line), col(.panel));
}
fn grid(r: Rect) void {
    const k = gfx.mix(col(.panel), col(.line), 70);
    var i: i32 = 1;
    while (i < 10) : (i += 1) c.fill(.{ .x = r.x + @divTrunc(r.w * i, 10), .y = r.y, .w = 1, .h = r.h }, k);
    i = 1;
    while (i < 4) : (i += 1) c.fill(.{ .x = r.x, .y = r.y + @divTrunc(r.h * i, 4), .w = r.w, .h = 1 }, k);
}
/// Graph of one or two histories on a shared scale with a sensible minimum.
fn chart(r: Rect, a: *const sys.Hist, b: ?*const sys.Hist, ka: u32, kb: u32, top: f32) void {
    if (c.vis(r).h == 0) return;
    grid(r);
    var v: [sys.hist_len]f32 = undefined;
    if (b) |q| {
        for (&v, q.v) |*x, y| x.* = y / top;
        c.graph(r, &v, q.i, kb, false, @floatFromInt(@max(1, S(1))));
    }
    for (&v, a.v) |*x, y| x.* = y / top;
    c.graph(r, &v, a.i, ka, true, 1.6 * scale);
}
/// Next round figure at or above the highest value: 100 KB, 200 KB, 500 KB, 1 MB ...
fn ceiling(m: f32) f32 {
    var t: f32 = 100 * 1024;
    while (true) {
        inline for (.{ 1, 2, 5 }) |k| if (t * k >= m) return t * k;
        t *= 10;
    }
}

fn cards(r: Rect) void {
    const gap = S(10);
    const w = @divTrunc(r.w - 3 * gap, 4);
    const big = fs() + S(13);
    const names = [_][]const u8{ "CPU Usage", "Memory Usage", "Disk I/O", "Network" };
    const ks = [_]cfg.Role{ .cpu, .memory, .disk, .network };
    for (names, ks, 0..) |n, k, i| {
        const q: Rect = .{ .x = r.x + @as(i32, @intCast(i)) * (w + gap), .y = r.y, .w = w, .h = r.h };
        panel(q);
        const old = c.push(q.inset(S(8)));
        defer c.clip = old;
        const x = q.x + S(12);
        const tw = w - S(24);
        const g: Rect = .{ .x = q.x + S(8), .y = q.y + S(88), .w = w - S(16), .h = q.h - S(96) };
        switch (i) {
            0 => chart(g, &sys.cpu_hist, null, col(k), 0, 1),
            1 => chart(g, &sys.mem_hist, null, col(k), 0, 1),
            2 => chart(g, &sys.rd_hist, &sys.wr_hist, col(k), col(.text), ceiling(@max(sys.rd_hist.max(), sys.wr_hist.max()))),
            else => chart(g, &sys.rx_hist, &sys.tx_hist, col(k), col(.text), ceiling(@max(sys.rx_hist.max(), sys.tx_hist.max()))),
        }
        label(x, q.y + S(8), S(22), n, col(.text), tw);
        const v = switch (i) {
            0 => tmp("{d:.0}%", .{sys.cpu}),
            1 => tmp("{d:.0}%", .{@as(f32, @floatFromInt(sys.memUsed())) * 100 / @as(f32, @floatFromInt(@max(1, sys.mem.total)))}),
            2 => tmp("{d:.0}%", .{sys.disk_pct}),
            else => rate(sys.net_rx + sys.net_tx),
        };
        text.draw(&c, x, q.y + S(29), S(34), v, big, gfx.mix(col(k), col(.text), if (cfg.contrast(col(k), col(.panel)) < 4) 80 else 0), true, tw);
        const d = switch (i) {
            0 => tmp("{d} cores", .{sys.cores.items.len}),
            1 => tmp("{s} / {s}", .{ bytes(sys.memUsed()), bytes(sys.mem.total) }),
            2 => tmp("R {s}  W {s}", .{ rate(sys.disk_rd), rate(sys.disk_wr) }),
            else => tmp("↓ {s}  ↑ {s}", .{ rate(sys.net_rx), rate(sys.net_tx) }),
        };
        small(x, q.y + S(63), S(20), d, col(.dim), tw);
    }
}

const Col = struct { title: []const u8, w: i32, key: Key };
const proc_cols = [_]Col{ .{ .title = "Name", .w = 0, .key = .name }, .{ .title = "PID", .w = 72, .key = .pid }, .{ .title = "CPU %", .w = 68, .key = .cpu }, .{ .title = "Memory", .w = 88, .key = .memory }, .{ .title = "Disk Read", .w = 92, .key = .read }, .{ .title = "Disk Write", .w = 92, .key = .write }, .{ .title = "Network", .w = 92, .key = .network }, .{ .title = "User", .w = 92, .key = .user }, .{ .title = "Threads", .w = 72, .key = .threads } };
const app_cols = [_]Col{ .{ .title = "Application", .w = 0, .key = .name }, .{ .title = "CPU %", .w = 74, .key = .cpu }, .{ .title = "Memory", .w = 96, .key = .memory }, .{ .title = "Disk Read", .w = 96, .key = .read }, .{ .title = "Disk Write", .w = 96, .key = .write }, .{ .title = "Network", .w = 96, .key = .network }, .{ .title = "Processes", .w = 92, .key = .count } };
const svc_cols = [_]Col{ .{ .title = "Service", .w = 0, .key = .unit }, .{ .title = "State", .w = 100, .key = .state }, .{ .title = "Owner", .w = 90, .key = .kind }, .{ .title = "Description", .w = 330, .key = .name } };

/// Draws frame, header and scroll bar. Returns the area for rows and how many
/// columns fit; `xs` gets each column's place.
fn table(r: Rect, cols: []const Col, by: Key, desc: bool, xs: *[9]Rect) struct { r: Rect, n: usize } {
    panel(r);
    const hh = rowH() + S(4);
    // Leave out columns from the right until the name has room.
    var n = cols.len;
    var used: i32 = 0;
    const font_k = @as(f32, @floatFromInt(cfg.s.font_size)) / 13;
    const cw = struct {
        fn f(v: i32, k: f32) i32 {
            return S(@intFromFloat(@as(f32, @floatFromInt(v)) * k));
        }
    }.f;
    for (cols) |q| used += cw(q.w, font_k);
    while (n > 2 and r.w - S(34) - used < S(170)) {
        n -= 1;
        used -= cw(cols[n].w, font_k);
    }
    var x = r.x + S(12);
    for (cols[0..n], 0..) |q, i| {
        const w = if (i == 0) r.w - S(34) - used else cw(q.w, font_k);
        xs[i] = .{ .x = x, .y = 0, .w = w, .h = rowH() };
        const h: Rect = .{ .x = x, .y = r.y + 1, .w = w, .h = hh };
        if (hot(h)) c.fill(h, col(.raised));
        const me = q.key == by;
        strong(x + S(if (i == 0) 4 else 8), h.y, h.h, q.title, if (me) col(.accent) else col(.text), w - S(8));
        if (me) {
            const ax: f32 = @floatFromInt(x + S(if (i == 0) 4 else 8) + text.width(q.title, fs(), true) + S(9));
            const ay: f32 = @floatFromInt(h.y + @divTrunc(h.h, 2));
            const z = 3.5 * scale;
            const d: f32 = if (desc) 1 else -1;
            c.line(ax - z, ay - d * z / 2, ax, ay + d * z / 2, 1.5 * scale, col(.accent));
            c.line(ax, ay + d * z / 2, ax + z, ay - d * z / 2, 1.5 * scale, col(.accent));
        }
        if (i > 0) c.fill(.{ .x = x, .y = h.y + S(6), .w = 1, .h = h.h - S(12) }, col(.line));
        hit(h, .header, @intFromEnum(q.key));
        x += w;
    }
    c.fill(.{ .x = r.x + 1, .y = r.y + hh, .w = r.w - 2, .h = 1 }, col(.line));
    const a: Rect = .{ .x = r.x + S(6), .y = r.y + hh + S(3), .w = r.w - S(22), .h = r.h - hh - S(6) };
    hit(a, .table, 0);
    rows_fit = @max(1, @divTrunc(a.h, rowH()));
    row_top = a.y;
    scrollbar(.{ .x = r.x + r.w - S(13), .y = a.y, .w = S(8), .h = a.h }, @intCast(view.items.len * @as(usize, @intCast(rowH()))), a.h);
    return .{ .r = a, .n = n };
}
fn scrollbar(r: Rect, total: i32, shown: i32) void {
    const p = &scroll[@intFromEnum(page)];
    if (first) {
        content_h = total;
        view_h = shown;
        p.* = std.math.clamp(p.*, 0, @as(f32, @floatFromInt(@max(0, total - shown))));
    }
    if (total <= shown or r.h <= 0) return;
    c.round(r, S(4), col(.background));
    const th = @max(S(28), @as(i32, @intCast(@divTrunc(@as(i64, r.h) * shown, total))));
    const ty: i32 = @intFromFloat(p.* * @as(f32, @floatFromInt(r.h - th)) / @as(f32, @floatFromInt(total - shown)));
    c.round(.{ .x = r.x, .y = r.y + ty, .w = r.w, .h = th }, S(4), gfx.mix(col(.accent), col(.panel), if (hot(r)) 40 else 110));
    if (first) bar = r;
    hit(.{ .x = r.x - S(4), .y = r.y, .w = r.w + S(8), .h = r.h }, .scrollbar, 0);
}
/// Walks the rows that are on screen.
const Rows = struct {
    a: Rect,
    i: usize,
    y: i32,
    fn init(a: Rect) Rows {
        const off: i32 = @intFromFloat(scroll[@intFromEnum(page)]);
        const i = @divTrunc(off, rowH());
        return .{ .a = a, .i = @intCast(i), .y = a.y - off + i * rowH() };
    }
    fn next(s: *Rows) ?struct { r: Rect, i: usize } {
        while (s.i < view.items.len and s.y < s.a.y + s.a.h) {
            const r: Rect = .{ .x = s.a.x, .y = s.y, .w = s.a.w, .h = rowH() };
            defer {
                s.i += 1;
                s.y += rowH();
            }
            if (first or c.vis(r).h > 0) return .{ .r = r, .i = s.i };
        }
        return null;
    }
};
fn rowBack(r: Rect, i: usize, is_sel: bool) void {
    if (is_sel) {
        const k = col(.selected);
        c.sheen(r, S(4), gfx.mix(k, 0xffffff, 26), k, k);
    } else if (hot(r)) c.round(r, S(4), col(.raised)) else c.fill(.{ .x = r.x, .y = r.y + r.h - 1, .w = r.w, .h = 1 }, gfx.mix(col(.panel), col(.line), 90));
    hit(r, .row, i);
}
fn appIcon(a: ?*const apps.App, kernel: bool, term: bool, x: i32, y: i32, k: u32) void {
    const z = S(20);
    if (a) |q| {
        if (c.vis(.{ .x = x, .y = y, .w = z, .h = z }).w == 0) return;
        if (apps.picture(q, z)) |im| return c.image(x + @divTrunc(z - im.w, 2), y + @divTrunc(z - im.h, 2), im.*);
        return icon(.app, x, y, z, k);
    }
    icon(if (kernel) .chip else if (term) .term else .gear, x, y, z, k);
}
fn nums(xs: *const [9]Rect, n: usize, i: usize, r: Rect, s: []const u8, k: u32) void {
    if (i >= n) return;
    label(xs[i].x + S(8), r.y, r.h, s, k, xs[i].w - S(10));
}
fn quiet(v: f32, k: u32, d: u32) u32 {
    return if (v > 0) k else d;
}

fn processes(r: Rect) void {
    var xs: [9]Rect = undefined;
    const t = table(r, &proc_cols, sort, down, &xs);
    const old = c.push(t.r);
    defer c.clip = old;
    apps.load();
    var it = Rows.init(t.r);
    while (it.next()) |q| {
        const p = &sys.procs.items[view.items[q.i]];
        const me = p.pid == sel.pid and p.start == sel.start;
        rowBack(q.r, q.i, me);
        const k = if (me) on(col(.selected)) else col(.text);
        const d = if (me) k else col(.dim);
        const own_it = std.mem.eql(u8, p.name(), "den-task-manager");
        const iy = q.r.y + @divTrunc(q.r.h - S(20), 2);
        if (p.state == 'T') icon(.pause, xs[0].x + S(4), iy, S(20), if (me) k else col(.icon)) else if (own_it) logo(2, xs[0].x + S(3), iy - S(2), S(24)) else appIcon(apps.of(p), p.kernel, isShell(p.name()), xs[0].x + S(4), iy, if (me) k else col(.icon));
        label(xs[0].x + S(34), q.r.y, q.r.h, if (p.state == 'T') tmp("{s} (suspended)", .{p.name()}) else if (p.state == 'Z') tmp("{s} (ended)", .{p.name()}) else p.name(), k, xs[0].w - S(40));
        nums(&xs, t.n, 1, q.r, tmp("{d}", .{p.pid}), d);
        nums(&xs, t.n, 2, q.r, tmp("{d:.1}%", .{p.cpu}), quiet(p.cpu, k, d));
        nums(&xs, t.n, 3, q.r, if (p.kernel) "–" else bytes(p.mem), k);
        const none = "–"; // other users' files are private to them
        nums(&xs, t.n, 4, q.r, if (p.io_known) rate(p.rd) else none, quiet(p.rd, k, d));
        nums(&xs, t.n, 5, q.r, if (p.io_known) rate(p.wr) else none, quiet(p.wr, k, d));
        nums(&xs, t.n, 6, q.r, if (p.uid == sys.me or sys.me == 0) rate(p.net) else none, quiet(p.net, k, d));
        nums(&xs, t.n, 7, q.r, sys.user(p.uid), d);
        nums(&xs, t.n, 8, q.r, tmp("{d}", .{p.threads}), d);
    }
    if (view.items.len == 0) centered(t.r, "No process matches", col(.dim));
}
fn isShell(n: []const u8) bool {
    for ([_][]const u8{ "bash", "zsh", "fish", "sh", "dash", "tmux", "nu" }) |x| if (std.mem.eql(u8, n, x)) return true;
    return false;
}

fn applications(r: Rect) void {
    var xs: [9]Rect = undefined;
    const t = table(r, &app_cols, app_sort, app_down, &xs);
    const old = c.push(t.r);
    defer c.clip = old;
    var it = Rows.init(t.r);
    while (it.next()) |q| {
        const g = &groups.items[view.items[q.i]];
        const a = &apps.list.items[@intCast(g.app)];
        const me = g.app == sel_app;
        rowBack(q.r, q.i, me);
        const k = if (me) on(col(.selected)) else col(.text);
        const d = if (me) k else col(.dim);
        appIcon(a, false, false, xs[0].x + S(4), q.r.y + @divTrunc(q.r.h - S(20), 2), if (me) k else col(.icon));
        label(xs[0].x + S(34), q.r.y, q.r.h, if (g.stopped == g.n) tmp("{s} (suspended)", .{a.name}) else a.name, k, xs[0].w - S(40));
        nums(&xs, t.n, 1, q.r, tmp("{d:.1}%", .{g.cpu}), quiet(g.cpu, k, d));
        nums(&xs, t.n, 2, q.r, bytes(g.mem), k);
        nums(&xs, t.n, 3, q.r, rate(g.rd), quiet(g.rd, k, d));
        nums(&xs, t.n, 4, q.r, rate(g.wr), quiet(g.wr, k, d));
        nums(&xs, t.n, 5, q.r, rate(g.net), quiet(g.net, k, d));
        nums(&xs, t.n, 6, q.r, tmp("{d}", .{g.n}), d);
    }
    if (view.items.len == 0) centered(t.r, if (search.n > 0) "No application matches" else "No application is open", col(.dim));
}

fn services(r: Rect) void {
    var xs: [9]Rect = undefined;
    const t = table(r, &svc_cols, svc_sort, svc_down, &xs);
    const old = c.push(t.r);
    defer c.clip = old;
    var it = Rows.init(t.r);
    while (it.next()) |q| {
        const s = &act.services.items[view.items[q.i]];
        const me = s.user == sel_svc_user and std.mem.eql(u8, s.unit, sel_svc.text());
        rowBack(q.r, q.i, me);
        const k = if (me) on(col(.selected)) else col(.text);
        const d = if (me) k else col(.dim);
        const run = std.mem.eql(u8, s.active, "active");
        const bad = std.mem.eql(u8, s.active, "failed");
        c.disc(@floatFromInt(xs[0].x + S(12)), @floatFromInt(q.r.y + @divTrunc(q.r.h, 2)), 4 * scale, if (bad) col(.danger) else if (run) col(.good) else gfx.mix(col(.panel), col(.dim), 110));
        label(xs[0].x + S(28), q.r.y, q.r.h, s.name, k, xs[0].w - S(34));
        nums(&xs, t.n, 1, q.r, s.sub, if (run) k else d);
        nums(&xs, t.n, 2, q.r, if (s.user) "you" else "system", d);
        nums(&xs, t.n, 3, q.r, s.desc, d);
    }
    if (view.items.len == 0) centered(t.r, if (act.service_note.len > 0) act.service_note else "No service matches", col(.dim));
}

// ---------------------------------------------------------------- performance

fn hbar(r: Rect, v: f32, k: u32) void {
    c.round(r, S(4), gfx.mix(col(.background), 0, 60));
    const w: i32 = @intFromFloat(@as(f32, @floatFromInt(r.w)) * std.math.clamp(v, 0, 1));
    if (w > 0) metal(.{ .x = r.x, .y = r.y, .w = @max(w, @min(r.w, S(3))), .h = r.h }, S(4), k, false);
}
fn frac(a: u64, b: u64) f32 {
    return if (b == 0) 0 else @as(f32, @floatFromInt(a)) / @as(f32, @floatFromInt(b));
}
fn meter(x: i32, y: i32, w: i32, name: []const u8, v: f32, value: []const u8, k: u32) void {
    label(x, y, S(22), name, col(.text), @divTrunc(w, 2));
    rightText(.{ .x = x + @divTrunc(w, 3), .y = y, .w = w - @divTrunc(w, 3), .h = S(22) }, value, col(.dim));
    hbar(.{ .x = x, .y = y + S(23), .w = w, .h = S(12) }, v, k);
}

/// Starts a page that scrolls; returns the y where its content begins.
fn scrolled(r: Rect) i32 {
    return r.y - @as(i32, @intFromFloat(scroll[@intFromEnum(page)]));
}

fn performance(r: Rect) void {
    const old = c.push(r);
    defer c.clip = old;
    const w = r.w - S(14);
    const gap = S(10);
    var y = scrolled(r);
    const y0 = y;
    const n: i32 = @intCast(sys.cores.items.len);
    const cols = @min(@max(1, @divTrunc(w - S(24), S(170))), @max(n, 1));
    const rows = @divTrunc(n + cols - 1, cols);
    {
        const q: Rect = .{ .x = r.x, .y = y, .w = w, .h = S(44) + rows * S(28) + S(4) };
        panel(q);
        strong(q.x + S(12), y + S(8), S(24), "Processor cores", col(.text), S(200));
        rightText(.{ .x = q.x + S(200), .y = y + S(8), .w = w - S(212), .h = S(24) }, tmp("{d:.0}% in total", .{sys.cpu}), col(.dim));
        const cw = @divTrunc(w - S(24) + gap, cols);
        for (sys.cores.items, 0..) |k, i| {
            const cx = q.x + S(12) + @rem(@as(i32, @intCast(i)), cols) * cw;
            const cy = y + S(40) + @divTrunc(@as(i32, @intCast(i)), cols) * S(28);
            small(cx, cy, S(20), tmp("Core {d}", .{i}), col(.dim), S(52));
            hbar(.{ .x = cx + S(54), .y = cy + S(4), .w = cw - gap - S(96), .h = S(13) }, k.pct / 100, if (k.pct > 90) col(.danger) else col(.cpu));
            rightText(.{ .x = cx + cw - gap - S(40), .y = cy, .w = S(40), .h = S(20) }, tmp("{d:.0}%", .{k.pct}), col(.text));
        }
        y += q.h + gap;
    }
    {
        const m = &sys.mem;
        const q: Rect = .{ .x = r.x, .y = y, .w = w, .h = S(136) };
        panel(q);
        strong(q.x + S(12), y + S(8), S(24), "Memory", col(.text), S(200));
        const hw = @divTrunc(w - S(24) - S(24), 2);
        const cache = m.cached + m.buffers + m.sreclaim -| m.shmem;
        const x2 = q.x + S(12) + hw + S(24);
        meter(q.x + S(12), y + S(36), hw, "In use", frac(sys.memUsed(), m.total), tmp("{s} of {s}", .{ bytes(sys.memUsed()), bytes(m.total) }), col(.memory));
        meter(x2, y + S(36), hw, "File cache, given back when needed", frac(cache, m.total), bytes(cache), gfx.mix(col(.memory), col(.dim), 110));
        meter(q.x + S(12), y + S(84), hw, "Available", frac(m.avail, m.total), bytes(m.avail), gfx.mix(col(.memory), col(.accent), 110));
        meter(x2, y + S(84), hw, "Swap", frac(m.swap_total -| m.swap_free, m.swap_total), if (m.swap_total == 0) "none" else tmp("{s} of {s}", .{ bytes(m.swap_total -| m.swap_free), bytes(m.swap_total) }), col(.danger));
        y += q.h + gap;
    }
    {
        const h = @max(S(190), r.h - (y - y0));
        const hw = @divTrunc(w - gap, 2);
        for (0..2) |i| {
            const q: Rect = .{ .x = r.x + @as(i32, @intCast(i)) * (hw + gap), .y = y, .w = hw, .h = h };
            panel(q);
            const a = if (i == 0) &sys.rd_hist else &sys.rx_hist;
            const b = if (i == 0) &sys.wr_hist else &sys.tx_hist;
            const k = if (i == 0) col(.disk) else col(.network);
            const top = ceiling(@max(a.max(), b.max()));
            strong(q.x + S(12), y + S(8), S(24), if (i == 0) "Disk I/O" else "Network", col(.text), S(120));
            rightText(.{ .x = q.x + S(100), .y = y + S(8), .w = hw - S(112), .h = S(24) }, if (i == 0) tmp("busy {d:.0}%", .{sys.disk_pct}) else "", col(.dim));
            const names = if (i == 0) [2][]const u8{ "Read", "Write" } else [2][]const u8{ "Down", "Up" };
            const vals = if (i == 0) [2]f32{ sys.disk_rd, sys.disk_wr } else [2]f32{ sys.net_rx, sys.net_tx };
            for (names, vals, [_]u32{ k, col(.text) }, 0..) |nm, v, kk, j| {
                const lx = q.x + S(12) + @as(i32, @intCast(j)) * @divTrunc(hw - S(24), 2);
                c.round(.{ .x = lx, .y = y + S(44), .w = S(12), .h = S(4) }, S(2), kk);
                label(lx + S(18), y + S(35), S(22), tmp("{s} {s}", .{ nm, rate(v) }), col(.text), @divTrunc(hw, 2) - S(30));
            }
            const g: Rect = .{ .x = q.x + S(10), .y = y + S(64), .w = hw - S(20), .h = h - S(74) };
            chart(g, a, b, k, col(.text), top);
            small(g.x + S(4), g.y + S(2), S(18), tmp("{s} at the top", .{rate(top)}), col(.dim), g.w);
        }
        y += h;
    }
    scrollbar(.{ .x = r.x + r.w - S(8), .y = r.y, .w = S(8), .h = r.h }, y - y0, r.h);
}

// ---------------------------------------------------------------- resources

fn fact(x: i32, y: *i32, w: i32, k: []const u8, v: []const u8) void {
    label(x, y.*, S(26), k, col(.dim), S(96));
    label(x + S(100), y.*, S(26), v, col(.text), w - S(100));
    y.* += S(26);
}
fn degrees(v: f32) []const u8 {
    return if (cfg.s.fahrenheit) tmp("{d:.0} °F", .{v * 1.8 + 32}) else tmp("{d:.0} °C", .{v});
}
fn resources(r: Rect) void {
    const old = c.push(r);
    defer c.clip = old;
    const w = r.w - S(14);
    const gap = S(10);
    const y0 = scrolled(r);
    const hw = @divTrunc(w - gap, 2);
    const x = r.x + S(14);
    const i = &sys.info;
    const hl = S(44) + 10 * S(26);
    panel(.{ .x = r.x, .y = y0, .w = hw, .h = hl });
    strong(x, y0 + S(8), S(24), "System", col(.text), hw);
    var y = y0 + S(38);
    const iw = hw - S(26);
    fact(x, &y, iw, "OS", i.os);
    fact(x, &y, iw, "Kernel", i.kernel);
    fact(x, &y, iw, "Computer", i.host);
    fact(x, &y, iw, "Desktop", i.desktop);
    fact(x, &y, iw, "Uptime", uptime());
    fact(x, &y, iw, "CPU", if (i.cpu.len > 0) i.cpu else "unknown");
    fact(x, &y, iw, "Cores", if (sys.mhz() > 0) tmp("{d}, now at {d} MHz", .{ sys.cores.items.len, sys.mhz() }) else tmp("{d}", .{sys.cores.items.len}));
    fact(x, &y, iw, "RAM", tmp("{s}, {s} in use", .{ bytes(sys.mem.total), bytes(sys.memUsed()) }));
    fact(x, &y, iw, "Swap", if (sys.mem.swap_total == 0) "none" else tmp("{s}, {s} in use", .{ bytes(sys.mem.swap_total), bytes(sys.mem.swap_total -| sys.mem.swap_free) }));
    fact(x, &y, iw, "Load", tmp("{d:.0}% CPU, {d} threads", .{ sys.cpu, sys.threads }));

    const rx = r.x + hw + gap;
    const t: i32 = @intCast(@max(1, sys.temps.items.len));
    const hr = @max(hl, S(44) + t * S(28) + S(6));
    panel(.{ .x = rx, .y = y0, .w = hw, .h = hr });
    strong(rx + S(14), y0 + S(8), S(24), "Temperatures", col(.text), hw);
    y = y0 + S(38);
    if (sys.temps.items.len == 0) label(rx + S(14), y, S(26), "This computer reports none", col(.dim), iw);
    for (sys.temps.items) |*q| {
        label(rx + S(14), y, S(26), q.name[0..q.len], col(.text), @divTrunc(iw, 2) - S(8));
        hbar(.{ .x = rx + S(14) + @divTrunc(iw, 2), .y = y + S(7), .w = @divTrunc(iw, 2) - S(60), .h = S(12) }, q.c / 100, if (q.c >= 85) col(.danger) else col(.accent));
        rightText(.{ .x = rx + S(14) + iw - S(54), .y = y, .w = S(54), .h = S(26) }, degrees(q.c), if (q.c >= 85) col(.danger) else col(.text));
        y += S(28);
    }

    y = y0 + hr + gap;
    const m: i32 = @intCast(@max(1, sys.mounts.items.len));
    const hd = S(42) + m * S(48);
    panel(.{ .x = r.x, .y = y, .w = w, .h = hd });
    strong(x, y + S(8), S(24), "Disks", col(.text), hw);
    var my2 = y + S(36);
    if (sys.mounts.items.len == 0) label(x, my2, S(26), "No local disk is mounted", col(.dim), iw);
    for (sys.mounts.items) |*q| {
        const v = frac(q.used, q.used + q.avail);
        meter(x, my2, w - S(28), tmp("{s}   {s}", .{ q.path[0..q.len], q.dev[0..q.dlen] }), v, tmp("{s} free of {s}", .{ bytes(q.avail), bytes(q.total) }), if (v > 0.9) col(.danger) else col(.memory));
        my2 += S(48);
    }
    scrollbar(.{ .x = r.x + r.w - S(8), .y = r.y, .w = S(8), .h = r.h }, y + hd - y0, r.h);
}

// ---------------------------------------------------------------- settings

/// Things a person can choose from, found in the settings folder.
pub const Found = struct { name: []const u8, bad: []const u8 = "" };
pub var skins: std.ArrayList(Found) = .empty;
pub var color_files: std.ArrayList(Found) = .empty;
pub var icon_sets: std.ArrayList(Found) = .empty;
pub var scenes: std.ArrayList(Found) = .empty;
var found = std.heap.ArenaAllocator.init(gpa);

pub fn dropFound() void {
    for ([_]*std.ArrayList(Found){ &skins, &color_files, &icon_sets, &scenes }) |l| l.clearAndFree(gpa);
    _ = found.reset(.free_all);
}
pub fn findChoices() void {
    dropFound();
    const a = found.allocator();
    const add = struct {
        fn f(l: *std.ArrayList(Found), n: []const u8, bad: []const u8) void {
            const al = found.allocator();
            l.append(gpa, .{ .name = al.dupe(u8, n) catch return, .bad = al.dupe(u8, bad) catch return }) catch {};
        }
    }.f;
    for (cfg.presets) |p| add(&color_files, p.name, "");
    if (cfg.skin != null) {
        add(&color_files, "skin", "");
        if (cfg.skin.?.icons.len > 0) add(&icon_sets, "skin", "");
        if (cfg.skin.?.scene.len > 0) add(&scenes, "skin", "");
    }
    add(&icon_sets, "line", "");
    add(&icon_sets, "bold", "");
    add(&scenes, "wolf", "");
    add(&scenes, "none", "");
    const keep = cfg.skin_error;
    var kb: [200]u8 = undefined;
    @memcpy(kb[0..keep.len], keep);
    for ([_][]const u8{ "skins", "colors", "icons", "scenes" }, 0..) |sub, i| {
        var d = std.fs.cwd().openDir(cfg.join(&.{ cfg.dir, sub }), .{ .iterate = true }) catch continue;
        defer d.close();
        var it = d.iterate();
        while (it.next() catch null) |e| {
            if (e.name[0] == '.') continue;
            const p = std.fs.path.join(a, &.{ cfg.dir, sub, e.name }) catch return;
            switch (i) {
                0 => if (cfg.openSkin(p)) |_| add(&skins, e.name, "") else |_| add(&skins, e.name, cfg.skin_error),
                1 => if (std.mem.endsWith(u8, e.name, ".conf")) add(&color_files, e.name[0 .. e.name.len - 5], ""),
                2 => add(&icon_sets, e.name, ""),
                else => if (cfg.checkImage(p, 4096)) add(&scenes, e.name, "") else |_| {},
            }
        }
    }
    @memcpy(cfg.problem_buf[0..keep.len], kb[0..keep.len]);
    cfg.skin_error = cfg.problem_buf[0..keep.len];
}

const Flow = struct { x0: i32, x: i32, y: i32, end: i32 };
fn chip(f: *Flow, s: []const u8, active: bool, a: Act, i: usize) void {
    const w = text.width(s, fs(), false) + S(24);
    if (f.x + w > f.end and f.x > f.x0) {
        f.x = f.x0;
        f.y += S(36);
    }
    const r: Rect = .{ .x = f.x, .y = f.y, .w = w, .h = S(30) };
    c.frame(r, S(5), if (active) col(.accent) else col(.line), if (active) col(.selected) else if (hot(r)) gfx.mix(col(.raised), col(.accent), 40) else col(.raised));
    centered(r, s, if (active) on(col(.selected)) else col(.text));
    hit(r, a, i);
    f.x += w + S(8);
}
fn section(x: i32, y: *i32, name: []const u8, w: i32) Flow {
    strong(x, y.*, S(30), name, col(.text), S(110));
    return .{ .x0 = x + S(118), .x = x + S(118), .y = y.*, .end = x + w };
}
fn note(f: *Flow, s: []const u8, k: u32) void {
    f.y += S(31);
    small(f.x0, f.y, S(22), s, k, f.end - f.x0);
    f.y -= S(8);
}
fn typed(f: *Flow, w: i32, what: Focus, current: []const u8, hint: []const u8) void {
    if (f.x + w > f.end) {
        f.x = f.x0;
        f.y += S(36);
    }
    const r: Rect = .{ .x = f.x, .y = f.y, .w = @min(w, f.end - f.x), .h = S(30) };
    const me = focus == what;
    c.frame(r, S(5), if (me) col(.accent) else col(.line), col(.background));
    var e: Edit = .{};
    if (!me) e.set(current);
    field(.{ .x = r.x + S(8), .y = r.y, .w = r.w - S(14), .h = r.h }, if (me) &edit else &e, me, hint);
    hit(r, .field, @intFromEnum(what));
    f.x += r.w + S(8);
}

pub const intervals = [_]f32{ 1, 2, 5, 10 };
fn settings(r: Rect) void {
    const old = c.push(r);
    defer c.clip = old;
    const y0 = scrolled(r);
    var y = y0 + S(2);
    const x = r.x + S(4);
    const w = r.w - S(24);
    {
        var f = section(x, &y, "Skin", w);
        chip(&f, "No skin", cfg.s.skin.len == 0, .skin, 0);
        for (skins.items, 0..) |k, i| chip(&f, k.name, std.mem.eql(u8, cfg.s.skin, k.name), .skin, i + 1);
        if (cfg.s.skin.len > 0 and cfg.skin == null) {
            note(&f, tmp("{s} is not in use: {s}", .{ cfg.s.skin, cfg.skin_error }), col(.text));
        } else if (cfg.skin) |k| {
            note(&f, tmp("{s}{s}{s}. Checked, everything in it works.", .{ if (k.name.len > 0) k.name else cfg.s.skin, if (k.author.len > 0) " by " else "", k.author }), col(.dim));
        } else note(&f, "A skin is a folder with colors, font, icons and scene. It is checked before it is used.", col(.dim));
        y = f.y + S(44);
    }
    {
        var f = section(x, &y, "Colors", w);
        for (color_files.items, 0..) |k, i| chip(&f, k.name, std.mem.eql(u8, cfg.s.colors, k.name), .colors, i);
        f.y += S(40);
        const cw = @max(S(190), @divTrunc(f.end - f.x0, @max(1, @divTrunc(f.end - f.x0, S(210)))));
        var cx = f.x0;
        for (cfg.role_names, cfg.c, 0..) |n, v, i| {
            if (cx + cw > f.end + S(4)) {
                cx = f.x0;
                f.y += S(32);
            }
            c.frame(.{ .x = cx, .y = f.y + S(3), .w = S(22), .h = S(22) }, S(4), col(.text), v);
            const me = focus == .color and focus_color == i;
            const q: Rect = .{ .x = cx, .y = f.y, .w = cw - S(8), .h = S(28) };
            if (me) {
                const er: Rect = .{ .x = cx + S(28), .y = f.y, .w = S(90), .h = S(28) };
                c.frame(er, S(4), col(.accent), col(.background));
                field(er.inset(S(5)), &edit, true, "#rrggbb");
            } else {
                if (hot(q)) c.round(.{ .x = cx + S(26), .y = f.y, .w = q.w - S(26), .h = q.h }, S(4), col(.raised));
                label(cx + S(30), f.y, S(28), n, if (cfg.own[i] != null) col(.accent) else col(.text), cw - S(98));
                small(cx + cw - S(68), f.y, S(28), tmp("#{x:0>6}", .{v}), col(.dim), S(62));
            }
            hit(q, .field, 100 + i);
            cx += cw;
        }
        f.x = f.x0;
        f.y += S(36);
        var any = false;
        for (cfg.own) |v| any = any or v != null;
        if (any) {
            chip(&f, "Drop my changes", false, .unset_color, 0);
            f.y += S(40);
        }
        y = f.y + S(6);
    }
    {
        var f = section(x, &y, "Font", w);
        chip(&f, "Automatic", cfg.s.font.len == 0, .font, 0);
        if (cfg.skin) |k| if (k.font.len > 0) chip(&f, "skin", std.mem.eql(u8, cfg.s.font, "skin"), .font, 1);
        typed(&f, S(250), .font, cfg.s.font, "Font name or file, then Enter");
        chip(&f, "−", false, .size, 0);
        label(f.x, f.y, S(30), tmp("{d}", .{cfg.s.font_size}), col(.text), S(30));
        f.x += S(28);
        chip(&f, "+", false, .size, 1);
        y = f.y + S(44);
    }
    {
        var f = section(x, &y, "Icons", w);
        for (icon_sets.items, 0..) |k, i| chip(&f, k.name, std.mem.eql(u8, cfg.s.icons, k.name), .icons, i);
        y = f.y + S(44);
    }
    {
        var f = section(x, &y, "Scene", w);
        for (scenes.items, 0..) |k, i| chip(&f, k.name, std.mem.eql(u8, cfg.s.scene, k.name), .scene, i);
        typed(&f, S(330), .scene, if (cfg.s.scene.len > 0 and cfg.s.scene[0] == '/') cfg.s.scene else "", "Full path of a picture, then Enter");
        y = f.y + S(44);
    }
    {
        var f = section(x, &y, "Size", w);
        for ([_][]const u8{ "Like the desktop", "100%", "125%", "150%", "200%" }, [_]f32{ 0, 1, 1.25, 1.5, 2 }, 0..) |n, v, i| chip(&f, n, cfg.s.scale == v, .scale, i);
        y = f.y + S(44);
    }
    {
        var f = section(x, &y, "Refresh", w);
        for (intervals, 0..) |v, i| chip(&f, tmp("{d} s", .{v}), cfg.s.refresh == v, .interval, i);
        y = f.y + S(44);
    }
    {
        var f = section(x, &y, "Processes", w);
        chip(&f, "Ask before ending", cfg.s.confirm, .toggle, 0);
        chip(&f, "Show kernel threads", cfg.s.kernel_threads, .toggle, 1);
        y = f.y + S(44);
    }
    {
        var f = section(x, &y, "Temperature", w);
        chip(&f, "Celsius", !cfg.s.fahrenheit, .degrees, 0);
        chip(&f, "Fahrenheit", cfg.s.fahrenheit, .degrees, 1);
        y = f.y + S(44);
    }
    {
        var f = section(x, &y, "Files", w);
        chip(&f, "Open the settings folder", false, .folder, 0);
        note(&f, tmp("{s}: put skins, colors, icons and scenes in the folders with those names.", .{cfg.dir}), col(.dim));
        y = f.y + S(44);
    }
    scrollbar(.{ .x = r.x + r.w - S(8), .y = r.y, .w = S(8), .h = r.h }, y - y0, r.h);
}

fn about(r: Rect) void {
    const z = @min(S(360), @divTrunc(r.h, 2)); // the picture is 3:2
    const zh = @divTrunc(z * 2, 3);
    const cx = r.x + @divTrunc(r.w, 2);
    var y = r.y + S(20);
    logo(1, cx - @divTrunc(z, 2), y - @divTrunc(z - zh, 2), z);
    y += zh + S(16);
    const t = "Den Task Manager";
    const big = fs() + S(10);
    text.draw(&c, cx - @divTrunc(text.width(t, big, true), 2), y, S(34), t, big, col(.text), true, r.w);
    y += S(40);
    const me = sys.find(@intCast(std.os.linux.getpid()));
    const now = if (me) |p| tmp("This window right now: {s} of memory, {d:.2}% CPU", .{ bytes(p.mem), p.cpu }) else "";
    const wl = if (@import("win.zig").wayland) "Wayland" else "X11";
    for ([_][]const u8{
        tmp("Version {s}, running on {s}", .{ options.version, wl }),
        "Made by Wolf Tech. Open source under the MIT license.",
        "",
        now,
        "Measured by the kernel, the same way as every other process in the list.",
        "",
        "Network per process counts TCP. Linux keeps no such counter for UDP.",
        "Fonts and pictures are read with stb_truetype and stb_image by Sean Barrett.",
    }, 0..) |s, i| {
        centered(.{ .x = r.x, .y = y, .w = r.w, .h = S(24) }, s, if (i == 3) col(.accent) else if (i < 2) col(.text) else col(.dim));
        y += S(24);
    }
}

// ---------------------------------------------------------------- on top

fn drawMenu(w: i32, h: i32) void {
    const m = menu orelse return;
    hit(.{ .w = w, .h = h }, .dismiss, 0);
    const ih = S(30);
    var mw: i32 = S(180);
    for (m.items) |i| mw = @max(mw, text.width(i.label, fs(), false) + S(56));
    var mh = S(10);
    for (m.items) |i| mh += ih + (if (i.sep) S(9) else 0);
    const r: Rect = .{ .x = @max(0, @min(m.x, w - mw - S(4))), .y = @max(0, @min(m.y, h - mh - S(4))), .w = mw, .h = mh };
    c.shade(.{ .x = r.x + S(4), .y = r.y + S(4), .w = r.w, .h = r.h }, 0, 110);
    c.frame(r, S(6), col(.line), col(.panel));
    hit(r, .none, 0);
    var y = r.y + S(5);
    for (m.items, 0..) |q, i| {
        if (q.sep) {
            c.fill(.{ .x = r.x + S(8), .y = y + S(4), .w = r.w - S(16), .h = 1 }, col(.line));
            y += S(9);
        }
        const e: Rect = .{ .x = r.x + S(5), .y = y, .w = r.w - S(10), .h = ih };
        const lit = hot(e);
        const red = q.cmd == .end or q.cmd == .kill;
        if (lit) if (red) metal(e, S(4), col(.danger), false) else c.round(e, S(4), col(.selected));
        const k = if (lit) on(if (red) col(.danger) else col(.selected)) else col(.text);
        if (q.on) icon(.check, e.x + S(7), e.y + S(7), S(16), k);
        label(e.x + S(30), e.y, e.h, q.label, k, e.w - S(34));
        hit(e, .menu_item, i);
        y += ih;
    }
}

fn drawAsk(w: i32, h: i32) void {
    const a = &(ask orelse return);
    c.shade(.{ .w = w, .h = h }, 0, 120);
    hit(.{ .w = w, .h = h }, .no, 0);
    const bw = @min(w - S(40), S(460));
    const r: Rect = .{ .x = @divTrunc(w - bw, 2), .y = @divTrunc(h - S(160), 2), .w = bw, .h = S(160) };
    c.frame(r, S(8), col(.line), col(.panel));
    hit(r, .none, 0);
    strong(r.x + S(20), r.y + S(18), S(26), a.title[0..a.tn], col(.text), bw - S(40));
    label(r.x + S(20), r.y + S(50), S(26), a.detail, col(.dim), bw - S(40));
    const yw = @max(S(110), text.width(a.yes, fs(), false) + S(30));
    const y: Rect = .{ .x = r.x + r.w - yw - S(20), .y = r.y + r.h - S(52), .w = yw, .h = S(34) };
    const n: Rect = .{ .x = y.x - S(110), .y = y.y, .w = S(100), .h = S(34) };
    metal(y, S(5), col(.danger), hot(y));
    centered(y, a.yes, on(col(.danger)));
    hit(y, .yes, 0);
    c.frame(n, S(5), col(.line), if (hot(n)) gfx.mix(col(.raised), col(.accent), 40) else col(.raised));
    centered(n, "Cancel", col(.text));
    hit(n, .no, 0);
}
