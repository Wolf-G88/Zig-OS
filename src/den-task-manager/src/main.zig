//! Den Task Manager: a small, fast task manager for Linux.
//! This file turns window events into actions and decides when to measure.
const std = @import("std");
const posix = std.posix;
const linux = std.os.linux;
const win = @import("win.zig");
const text = @import("text.zig");
const sys = @import("sys.zig");
const cfg = @import("config.zig");
const apps = @import("apps.zig");
const act = @import("act.zig");
const single = @import("single.zig");
const ui = @import("ui.zig");
const options = @import("options");
const gpa = std.heap.c_allocator;
const K = win.K;

const help =
    \\Den Task Manager, a small and fast task manager
    \\
    \\  den-task-manager                     open the window, or bring the
    \\                                       open one to the front
    \\  den-task-manager --page NAME         open on processes, performance, applications,
    \\                                       services, resources, settings or about
    \\  den-task-manager --check-skin DIR    say whether a skin folder can be used
    \\  den-task-manager --version
    \\
    \\Set DEN_DISPLAY=x11 to use X11 on a Wayland desktop.
    \\
;

fn print(comptime f: []const u8, args: anytype) void {
    var b: [4096]u8 = undefined;
    const s = std.fmt.bufPrint(&b, f, args) catch return;
    _ = posix.write(1, s) catch {};
}

var size: [2]i32 = .{ 0, 0 };
var win_scale: f32 = 1;
var dirty = true;
var running = true;
var hidden = false;
var over: ?usize = null;
var dragging = false;
var drag_from: f32 = 0;
var edge: win.Edge = .none;
var last_sample: i64 = 0;
var pending_kill: act.What = .end;

pub fn main() u8 {
    return realMain() catch |e| {
        std.debug.print("den-task-manager: {s}\n", .{switch (e) {
            error.NoDisplay, error.CannotConnect => "no display found",
            error.Refused => "the display refused the connection",
            error.Disconnected, error.BrokenPipe, error.ConnectionResetByPeer => "the display closed the connection",
            error.NoFont => "no usable font found. Install fonts-dejavu-core or fonts-noto-core",
            else => @errorName(e),
        }});
        return 1;
    };
}

fn realMain() !u8 {
    const t0 = std.time.microTimestamp();
    const args = try std.process.argsAlloc(gpa);
    var asked: []const u8 = "";
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--version")) {
            print("Den Task Manager {s}\n", .{options.version});
            return 0;
        }
        if (std.mem.eql(u8, a, "--help") or std.mem.eql(u8, a, "-h")) {
            print("{s}", .{help});
            return 0;
        }
        if (std.mem.eql(u8, a, "--check-skin") and i + 1 < args.len) {
            const k = cfg.openSkin(args[i + 1]) catch {
                print("Not usable: {s}\n", .{cfg.skin_error});
                return 1;
            };
            print("OK: {s}\n", .{if (k.name.len > 0) k.name else args[i + 1]});
            return 0;
        }
        if (std.mem.eql(u8, a, "--page") and i + 1 < args.len) {
            i += 1;
            asked = args[i];
            ui.page = std.meta.stringToEnum(ui.Page, asked) orelse ui.page;
        }
    }
    posix.sigaction(posix.SIG.PIPE, &.{ .handler = .{ .handler = posix.SIG.IGN }, .mask = posix.sigemptyset(), .flags = 0 }, null);
    if (single.handOver(asked)) return 0;
    cfg.load();
    ui.sort = std.meta.stringToEnum(ui.Key, cfg.s.sort) orelse .cpu;
    ui.down = cfg.s.descending;
    sys.kernel_threads = cfg.s.kernel_threads;
    sys.init();
    try setFont();
    ui.resetIcons();
    win.open(cfg.s.width, cfg.s.height, "Den Task Manager") catch |e| return e;
    if (!win.wayland) {
        win_scale = dpiScale();
        try x11Start();
    } else win_scale = win.w.scale;
    updateScale();
    sample();
    enter(ui.page);

    // Percentages need two readings, so the second one comes quickly.
    var next: i64 = std.time.milliTimestamp() + 250;
    var traced = false;
    while (running) {
        while (try win.next()) |e| try event(e);
        if (!running) break;
        const now = std.time.milliTimestamp();
        if (now >= next) {
            sample();
            next = @max(now + 100, next + interval());
            if (next < now) next = now + interval();
            if (!hidden) dirty = true;
        }
        if (dirty and !hidden and size[0] > 0 and win.ready()) {
            try render();
            if (!traced and posix.getenv("DEN_TRACE") != null) std.debug.print("first frame after {d:.1} ms\n", .{@as(f64, @floatFromInt(std.time.microTimestamp() - t0)) / 1000});
            traced = true;
        }
        try win.flush();
        var p: [4]posix.pollfd = undefined;
        p[0] = .{ .fd = win.fd(), .events = posix.POLL.IN, .revents = 0 };
        p[3] = .{ .fd = single.fd, .events = posix.POLL.IN, .revents = 0 };
        for (act.jobs, p[1..3]) |j, *q| q.* = .{ .fd = j.fd, .events = posix.POLL.IN, .revents = 0 };
        var wait: i64 = @max(0, next - std.time.milliTimestamp());
        if (win.repeatIn(std.time.milliTimestamp())) |r| wait = @min(wait, r);
        _ = try posix.poll(&p, @intCast(@min(wait, 60_000)));
        for (0..2) |j| if (p[1 + j].revents != 0 and act.readJob(j)) {
            ui.rebuild();
            dirty = true;
        };
        if (p[3].revents != 0) if (single.take()) |c| {
            if (std.meta.stringToEnum(ui.Page, c.page())) |g| enter(g);
            win.raise(c.token());
        };
    }
    cfg.s.width = @intFromFloat(@as(f32, @floatFromInt(size[0])) / win_scale);
    cfg.s.height = @intFromFloat(@as(f32, @floatFromInt(size[1])) / win_scale);
    if (ui.maximized) {
        cfg.s.width = 1180;
        cfg.s.height = 780;
    }
    cfg.s.sort = @tagName(ui.sort);
    cfg.s.descending = ui.down;
    cfg.save();
    return 0;
}

/// In a minimized window only the four whole-machine files are read, and only
/// every five seconds, so the graphs have no hole.
fn interval() i64 {
    const v: i64 = @intFromFloat(cfg.s.refresh * 1000);
    return if (hidden) @max(v, 5000) else v;
}

var samples: u32 = 0;
fn sample() void {
    last_sample = std.time.milliTimestamp();
    samples +%= 1;
    sys.sampleSystem();
    if (act.reap() and ui.page == .services) act.listServices();
    if (hidden) return;
    const lists = ui.page == .processes or ui.page == .applications;
    sys.want_io = lists;
    if (lists or samples <= 2 or ui.page == .about) {
        sys.sampleProcs();
        if (lists) sys.sampleSockets();
        ui.rebuild();
    }
    if (ui.page == .resources) {
        sys.readTemps();
        if (samples % 5 == 0) sys.readMounts();
    }
}

fn enter(p: ui.Page) void {
    if (ui.page == .services and p != .services) act.dropServices();
    if (ui.page == .about and p != .about) ui.dropBigLogo();
    if (ui.page == .settings and p != .settings) ui.dropFound();
    if (ui.page != p) {
        ui.search.set("");
        ui.focus = .none;
        act.msg = "";
    }
    ui.page = p;
    switch (p) {
        .services => act.listServices(),
        .resources => {
            sys.loadInfo();
            sys.readMounts();
            sys.readTemps();
        },
        .settings => ui.findChoices(),
        .processes, .applications, .about => {
            sys.want_io = p != .about;
            sys.sampleProcs();
        },
        else => {},
    }
    ui.rebuild();
    dirty = true;
}

// ---------------------------------------------------------------- drawing

var band: []u32 = &.{};
var hashes: []u64 = &.{};
var laid: [2]i32 = .{ 0, 0 };
const tile_w = 128;
const band_h = 64;

/// Draws band by band and sends only the tiles whose pixels changed.
fn render() !void {
    const w = size[0];
    const h = size[1];
    dirty = false;
    const cols: usize = @intCast(@divTrunc(w + tile_w - 1, tile_w));
    const rows: usize = @intCast(@divTrunc(h + band_h - 1, band_h));
    if (laid[0] != w or laid[1] != h) {
        gpa.free(band);
        gpa.free(hashes);
        band = try gpa.alloc(u32, @intCast(w * band_h));
        hashes = try gpa.alloc(u64, cols * rows);
        @memset(hashes, 0);
        laid = .{ w, h };
    }
    if (try win.begin(w, h)) @memset(hashes, 0);
    for (0..rows) |r| {
        const y: i32 = @as(i32, @intCast(r)) * band_h;
        const n = @min(band_h, h - y);
        ui.draw(band, w, h, y, n);
        var run: i32 = -1;
        for (0..cols + 1) |k| {
            const x0 = @as(i32, @intCast(k)) * tile_w;
            var changed = false;
            if (k < cols) {
                const tw: usize = @intCast(@min(tile_w, w - x0));
                var hs = std.hash.Wyhash.init(1);
                var j: i32 = 0;
                while (j < n) : (j += 1) hs.update(std.mem.sliceAsBytes(band[@intCast(j * w + x0)..][0..tw]));
                const v = hs.final();
                changed = hashes[r * cols + k] != v;
                hashes[r * cols + k] = v;
            }
            if (changed and run < 0) run = x0;
            if (!changed and run >= 0) {
                try win.tile(band, w, run, @min(x0, w) - run, n, y);
                run = -1;
            }
        }
    }
    try win.end();
    over = ui.hitAt(ui.mx, ui.my);
}

fn updateScale() void {
    ui.scale = if (cfg.s.scale > 0) cfg.s.scale else win_scale;
    ui.resetScene();
    dirty = true;
}
fn dpiScale() f32 {
    const p = (win.x.getProp(win.x.root, 23, false) catch null) orelse return 1; // RESOURCE_MANAGER
    defer gpa.free(p.data);
    const i = std.mem.indexOf(u8, p.data, "Xft.dpi:") orelse return 1;
    const r = p.data[i + 8 ..];
    const v = std.mem.trim(u8, r[0 .. std.mem.indexOfScalar(u8, r, '\n') orelse r.len], " \t");
    return std.math.clamp((std.fmt.parseFloat(f32, v) catch 96) / 96, 1, 4);
}
fn x11Start() !void {
    const x = &win.x;
    const w: i32 = @min(@as(i32, @intFromFloat(@as(f32, @floatFromInt(cfg.s.width)) * win_scale)), x.screen_w);
    const h: i32 = @min(@as(i32, @intFromFloat(@as(f32, @floatFromInt(cfg.s.height)) * win_scale)), x.screen_h);
    x.req(12, 0, &.{ x.win, 4 | 8, @intCast(w), @intCast(h) }, ""); // ConfigureWindow
    if (apps.fit(ui.logo_icon, 64)) |im| {
        defer gpa.free(im.px);
        const d = try gpa.alloc(u32, im.px.len + 2);
        defer gpa.free(d);
        d[0] = @intCast(im.w);
        d[1] = @intCast(im.h);
        @memcpy(d[2..], im.px);
        x.setIcon(d);
    }
    x.map();
    size = .{ w, h };
}

fn setFont() !void {
    font_ok = try text.init(cfg.fontPath());
}
var font_ok = true;

// ---------------------------------------------------------------- events

fn event(e: win.Event) !void {
    switch (e) {
        .close => running = false,
        .expose => {
            @memset(hashes, 0);
            dirty = true;
        },
        .resize => |r| if (r[0] != size[0] or r[1] != size[1]) {
            size = r;
            dirty = true;
        },
        .scale => |v| {
            win_scale = v;
            updateScale();
        },
        .hidden => |v| if (v != hidden) {
            hidden = v;
            if (!v) {
                sample();
                dirty = true;
            }
        },
        .maximized => |v| {
            ui.maximized = v;
            dirty = true;
        },
        .leave => {
            if (dragging) return;
            ui.mx = -1;
            ui.my = -1;
            dirty = dirty or over != null;
        },
        .motion => |m| motion(m[0], m[1]),
        .scroll => |n| {
            if (ui.menu != null or ui.ask != null) return;
            ui.scroll[@intFromEnum(ui.page)] += n * @as(f32, @floatFromInt(ui.rowH()));
            dirty = true;
        },
        .button => |b| if (b.down) press(b.n, b.double) else {
            dragging = false;
        },
        .key => |k| key(k),
    }
}

fn motion(x: i32, y: i32) void {
    ui.mx = x;
    ui.my = y;
    if (dragging) return dragBar();
    const z = ui.S(5);
    const l = x < z;
    const r = x >= size[0] - z;
    const t = y < z;
    const b = y >= size[1] - z;
    edge = if (ui.maximized) .none else if (t and l) .top_left else if (t and r) .top_right else if (b and l) .bottom_left else if (b and r) .bottom_right else if (t) .top else if (b) .bottom else if (l) .left else if (r) .right else .none;
    const h = ui.hitAt(x, y);
    win.setCursor(switch (edge) {
        .top, .bottom => .ns,
        .left, .right => .ew,
        .top_left, .bottom_right => .nwse,
        .top_right, .bottom_left => .nesw,
        .none => if (h) |i| switch (ui.hits.items[i].act) {
            .search => .text,
            else => .arrow,
        } else .arrow,
    });
    if (h != over) dirty = true;
    over = h;
}

fn dragBar() void {
    const p = &ui.scroll[@intFromEnum(ui.page)];
    const total: f32 = @floatFromInt(ui.content_h);
    const shown: f32 = @floatFromInt(ui.view_h);
    p.* = drag_from + @as(f32, @floatFromInt(ui.my - drag_y)) * total / @max(1, shown);
    dirty = true;
}
var drag_y: i32 = 0;

fn targets(buf: *std.ArrayList(act.Target)) []const u8 {
    if (ui.page == .applications) {
        const g = ui.selectedGroup() orelse return "";
        for (sys.procs.items) |*p| if (p.app == g.app and p.app_known) buf.append(gpa, .{ .pid = p.pid, .start = p.start }) catch {};
        return apps.list.items[@intCast(g.app)].name;
    }
    const p = ui.selected() orelse return "";
    buf.append(gpa, .{ .pid = p.pid, .start = p.start }) catch {};
    return p.name();
}

fn doIt(what: act.What) void {
    var l: std.ArrayList(act.Target) = .empty;
    defer l.deinit(gpa);
    const n = targets(&l);
    if (l.items.len == 0) return;
    act.run(l.items, what, n);
    refreshSoon();
}
/// Shows the effect of an action without waiting for the next turn. The
/// percentages stay as they are, a few milliseconds are too short to measure.
fn refreshSoon() void {
    std.Thread.sleep(15 * std.time.ns_per_ms);
    if (std.time.milliTimestamp() - last_sample > 200) sample() else for (sys.procs.items) |*p| {
        var b: [1024]u8 = undefined;
        var pb: [32]u8 = undefined;
        const s = sys.slurp(posix.AT.FDCWD, std.fmt.bufPrintZ(&pb, "/proc/{d}/stat", .{p.pid}) catch continue, &b) orelse continue;
        if (std.mem.lastIndexOfScalar(u8, s, ')')) |z| if (z + 2 < s.len) {
            p.state = s[z + 2];
        };
    }
    ui.rebuild();
    dirty = true;
}

fn askEnd(what: act.What) void {
    var l: std.ArrayList(act.Target) = .empty;
    defer l.deinit(gpa);
    const n = targets(&l);
    if (l.items.len == 0) return;
    if (!cfg.s.confirm) return doIt(what);
    pending_kill = what;
    var a: ui.Ask = .{
        .detail = if (what == .kill) "It is stopped at once. Unsaved work is lost." else "It is asked to close. Unsaved work may be lost.",
        .yes = if (what == .kill) "Force end" else "End",
    };
    const t = std.fmt.bufPrint(&a.title, "End {s}{s}?", .{ n[0..@min(n.len, 50)], if (l.items.len > 1) " and all its processes" else "" }) catch return;
    a.tn = t.len;
    ui.ask = a;
}

const nice_items = [_]ui.Item{
    .{ .label = "Highest (nice -20)", .cmd = .nice, .v = -20 },
    .{ .label = "High (nice -10)", .cmd = .nice, .v = -10 },
    .{ .label = "Normal (nice 0)", .cmd = .nice, .v = 0 },
    .{ .label = "Low (nice 10)", .cmd = .nice, .v = 10 },
    .{ .label = "Lowest (nice 19)", .cmd = .nice, .v = 19 },
};
var items: [12]ui.Item = undefined;
fn openMenu(x: i32, y: i32, full: bool) void {
    const stopped = if (ui.page == .applications) (if (ui.selectedGroup()) |g| g.stopped == g.n else return) else (if (ui.selected()) |p| p.state == 'T' else return);
    const nice: i32 = if (ui.page == .processes) ui.selected().?.nice else 99;
    var n: usize = 0;
    if (full) {
        items[0] = .{ .label = if (stopped) "Resume" else "Suspend", .cmd = if (stopped) .cont else .pause };
        items[1] = .{ .label = "Open file location", .cmd = .location };
        items[2] = .{ .label = "End", .cmd = .end };
        items[3] = .{ .label = "Force end", .cmd = .kill };
        n = 4;
    }
    for (nice_items, 0..) |q, i| {
        items[n] = q;
        items[n].sep = full and i == 0;
        items[n].on = q.v == nice;
        n += 1;
    }
    ui.menu = .{ .x = x, .y = y, .items = items[0..n] };
    dirty = true;
}

fn openLocation() void {
    if (ui.page == .processes) {
        if (ui.selected()) |p| act.location(p.pid, p.name());
        return;
    }
    const g = ui.selectedGroup() orelse return;
    for (sys.procs.items) |*p| if (p.app == g.app and p.app_known) return act.location(p.pid, p.name());
}

fn select(i: usize) void {
    if (i >= ui.view.items.len) return;
    const v = ui.view.items[i];
    switch (ui.page) {
        .processes => {
            const p = &sys.procs.items[v];
            ui.sel = .{ .pid = p.pid, .start = p.start };
        },
        .applications => ui.sel_app = ui.groups.items[v].app,
        .services => {
            ui.sel_svc.set(act.services.items[v].unit);
            ui.sel_svc_user = act.services.items[v].user;
        },
        else => {},
    }
    dirty = true;
}

fn press(n: u8, double: bool) void {
    dirty = true;
    if (n == 1 and edge != .none) return win.drag(edge);
    const i = ui.hitAt(ui.mx, ui.my) orelse {
        ui.focus = .none;
        return;
    };
    const h = ui.hits.items[i];
    if (h.act != .search and h.act != .field) ui.focus = .none;
    if (ui.menu) |m| {
        if (h.act == .menu_item) {
            const q = m.items[h.i];
            ui.menu = null;
            switch (q.cmd) {
                .end => askEnd(.end),
                .kill => askEnd(.kill),
                .pause => doIt(.pause),
                .cont => doIt(.cont),
                .nice => doIt(.{ .nice = q.v }),
                .location => openLocation(),
            }
        } else if (h.act == .dismiss) ui.menu = null;
        return;
    }
    if (ui.ask != null) {
        if (h.act == .yes) answer();
        if (h.act == .no) ui.ask = null;
        return;
    }
    if (n == 3) {
        if (h.act == .row and ui.page != .services) {
            select(h.i);
            openMenu(ui.mx, ui.my, true);
        }
        return;
    }
    if (n != 1) return;
    switch (h.act) {
        .title => if (double) win.toggleMax() else win.drag(.none),
        .min => win.minimize(),
        .max => win.toggleMax(),
        .close => running = false,
        .page => enter(@enumFromInt(h.i)),
        .options => enter(.settings),
        .end => askEnd(.end),
        .pause => {
            const stopped = if (ui.page == .applications) (if (ui.selectedGroup()) |g| g.stopped == g.n else false) else (if (ui.selected()) |p| p.state == 'T' else false);
            doIt(if (stopped) .cont else .pause);
        },
        .priority => openMenu(h.r.x, h.r.y + h.r.h + ui.S(2), false),
        .refresh => refresh(),
        .search => ui.focus = .search,
        .header => sortBy(@enumFromInt(h.i)),
        .row => {
            select(h.i);
            if (double and ui.page != .services) openLocation();
        },
        .scrollbar => {
            // A click beside the handle goes there, then it can be dragged.
            const p = &ui.scroll[@intFromEnum(ui.page)];
            const at = @as(f32, @floatFromInt(ui.my - ui.bar.y)) / @as(f32, @floatFromInt(@max(1, ui.bar.h)));
            const total: f32 = @floatFromInt(ui.content_h);
            const shown: f32 = @floatFromInt(ui.view_h);
            if (at * total < p.* or at * total > p.* + shown) p.* = at * total - shown / 2;
            p.* = std.math.clamp(p.*, 0, @max(0, total - shown));
            drag_from = p.*;
            drag_y = ui.my;
            dragging = true;
        },
        .svc_start, .svc_stop, .svc_restart => if (ui.selectedService()) |s| {
            act.service(switch (h.act) {
                .svc_start => "start",
                .svc_stop => "stop",
                else => "restart",
            }, s.unit, s.name, s.user);
        },
        .none, .table, .menu, .menu_item, .dismiss, .yes, .no => {},
        else => setting(h),
    }
}

fn answer() void {
    ui.ask = null;
    doIt(pending_kill);
}

fn refresh() void {
    act.msg = "";
    if (ui.page == .services) act.listServices();
    if (ui.page == .resources) sys.readMounts();
    if (std.time.milliTimestamp() - last_sample > 200) sample();
}

fn sortBy(k: ui.Key) void {
    const by, const desc = switch (ui.page) {
        .applications => .{ &ui.app_sort, &ui.app_down },
        .services => .{ &ui.svc_sort, &ui.svc_down },
        else => .{ &ui.sort, &ui.down },
    };
    if (by.* == k) desc.* = !desc.* else {
        by.* = k;
        desc.* = switch (k) {
            .name, .pid, .user, .unit, .state, .kind => false,
            else => true,
        };
    }
    ui.rebuild();
}

// ---------------------------------------------------------------- settings

fn chosen(l: []const ui.Found, i: usize) []const u8 {
    return cfg.dupe(l[i].name);
}
fn setting(h: ui.Hit) void {
    const s = &cfg.s;
    switch (h.act) {
        .skin => {
            s.skin = if (h.i == 0) "" else chosen(ui.skins.items, h.i - 1);
            cfg.apply();
            // A new skin brings everything it has. Each part can then be changed
            // on its own.
            const k = cfg.skin;
            s.colors = if (k != null) "skin" else if (std.mem.eql(u8, s.colors, "skin")) "wolf" else s.colors;
            inline for (.{ .{ "font", "" }, .{ "icons", "line" }, .{ "scene", "wolf" } }) |p| {
                if (k != null and @field(k.?, p[0]).len > 0) @field(s, p[0]) = "skin" else if (std.mem.eql(u8, @field(s, p[0]), "skin")) @field(s, p[0]) = p[1];
            }
            ui.findChoices();
            look();
        },
        .colors => {
            s.colors = chosen(ui.color_files.items, h.i);
            look();
        },
        .icons => {
            s.icons = chosen(ui.icon_sets.items, h.i);
            ui.resetIcons();
        },
        .scene => {
            s.scene = chosen(ui.scenes.items, h.i);
            ui.resetScene();
        },
        .font => {
            s.font = if (h.i == 0) "" else "skin";
            setFont() catch {};
        },
        .size => s.font_size = std.math.clamp(s.font_size + @as(i32, if (h.i == 0) -1 else 1), 9, 24),
        .scale => {
            s.scale = ([_]f32{ 0, 1, 1.25, 1.5, 2 })[h.i];
            updateScale();
        },
        .interval => s.refresh = ui.intervals[h.i],
        .degrees => s.fahrenheit = h.i == 1,
        .toggle => {
            if (h.i == 0) s.confirm = !s.confirm else s.kernel_threads = !s.kernel_threads;
            sys.kernel_threads = s.kernel_threads;
            sys.sampleProcs();
        },
        .unset_color => {
            cfg.own = @splat(null);
            cfg.apply();
        },
        .folder => {
            for ([_][]const u8{ "skins", "colors", "icons", "scenes" }) |d| {
                const p = cfg.join(&.{ cfg.dir, d });
                defer gpa.free(p);
                std.fs.cwd().makePath(p) catch {};
            }
            const z = gpa.dupeZ(u8, cfg.dir) catch return;
            defer gpa.free(z);
            _ = apps.spawn(&.{ if (apps.inPath("penthouse")) "penthouse" else "xdg-open", z }, false);
        },
        .field => {
            if (h.i >= 100) {
                ui.focus = .color;
                ui.focus_color = h.i - 100;
                ui.edit.set(std.fmt.bufPrint(&hex_buf, "#{x:0>6}", .{cfg.c[ui.focus_color]}) catch "");
            } else {
                ui.focus = @enumFromInt(h.i);
                ui.edit.set(if (ui.focus == .font) s.font else if (s.scene.len > 0 and s.scene[0] == '/') s.scene else "");
            }
            return;
        },
        else => return,
    }
    cfg.save();
}
var hex_buf: [8]u8 = undefined;

fn look() void {
    cfg.apply();
    ui.resetIcons();
    ui.resetScene();
    setFont() catch {};
}

fn commit() void {
    const t = ui.edit.text();
    switch (ui.focus) {
        .color => {
            const v = cfg.hex(t) orelse return act.say(true, "A color looks like #5bbcff", .{});
            const i = ui.focus_color;
            const was = cfg.own[i];
            cfg.own[i] = v;
            cfg.apply();
            if (cfg.contrast(cfg.col(.text), cfg.col(.background)) < 1.5) {
                cfg.own[i] = was;
                cfg.apply();
                return act.say(true, "With that color the text could not be read", .{});
            }
        },
        .font => {
            const old = cfg.s.font;
            cfg.s.font = cfg.dupe(t);
            setFont() catch {};
            if (!font_ok) {
                act.say(true, "No font \"{s}\" that works here", .{t[0..@min(t.len, 80)]});
                cfg.s.font = old;
                setFont() catch {};
                return;
            }
        },
        .scene => {
            if (t.len == 0 or t[0] != '/') return act.say(true, "Type the full path, starting with /", .{});
            cfg.checkImage(t, 4096) catch return act.say(true, "{s}", .{cfg.skin_error});
            cfg.s.scene = cfg.dupe(t);
            ui.resetScene();
        },
        else => return,
    }
    act.msg = "";
    ui.focus = .none;
    cfg.save();
}

// ---------------------------------------------------------------- keyboard

fn key(k: win.Key) void {
    dirty = true;
    if (ui.ask != null) {
        if (k.sym == K.enter or k.sym == K.kp_enter) answer();
        if (k.sym == K.esc) ui.ask = null;
        return;
    }
    if (ui.menu != null) {
        if (k.sym == K.esc) ui.menu = null;
        return;
    }
    if (k.ctrl) {
        switch (k.sym) {
            'f' => if (ui.page == .processes or ui.page == .applications or ui.page == .services) {
                ui.focus = .search;
            },
            'q', 'w' => running = false,
            '1'...'7' => enter(@enumFromInt(k.sym - '1')),
            'r' => refresh(),
            'u' => if (ui.focus != .none) {
                (if (ui.focus == .search) &ui.search else &ui.edit).set("");
                if (ui.focus == .search) ui.rebuild();
            },
            else => {},
        }
        return;
    }
    if (ui.focus != .none) {
        const e = if (ui.focus == .search) &ui.search else &ui.edit;
        var changed = true;
        switch (k.sym) {
            K.back => e.erase(false),
            K.del => e.erase(true),
            K.left => e.left(),
            K.right => e.right(),
            K.home => e.cur = 0,
            K.end => e.cur = e.n,
            K.esc => {
                if (ui.focus == .search) e.set("");
                ui.focus = .none;
            },
            K.enter, K.kp_enter => if (ui.focus == .search) {
                ui.focus = .none;
                select(0);
            } else commit(),
            K.up, K.down, K.pgup, K.pgdn => return move(k.sym),
            K.f5 => refresh(),
            else => if (k.text >= 32 and k.text != 127) {
                var b: [4]u8 = undefined;
                e.insert(b[0 .. std.unicode.utf8Encode(k.text, &b) catch return]);
            } else {
                changed = false;
            },
        }
        if (changed and e == &ui.search) {
            ui.scroll[@intFromEnum(ui.page)] = 0;
            ui.rebuild();
        }
        return;
    }
    switch (k.sym) {
        K.f5 => refresh(),
        K.del => if (ui.page == .processes or ui.page == .applications) askEnd(if (k.shift) .kill else .end),
        K.up, K.down, K.pgup, K.pgdn, K.home, K.end => move(k.sym),
        K.enter, K.kp_enter => if (ui.page == .processes or ui.page == .applications) openLocation(),
        K.esc => act.msg = "",
        else => if (k.text > 32 and k.text != 127 and (ui.page == .processes or ui.page == .applications or ui.page == .services)) {
            ui.focus = .search;
            key(k);
        },
    }
}

fn move(sym: u32) void {
    const p = &ui.scroll[@intFromEnum(ui.page)];
    const rh: f32 = @floatFromInt(ui.rowH());
    const count: i64 = @intCast(ui.view.items.len);
    if (ui.page != .processes and ui.page != .applications and ui.page != .services) {
        p.* += switch (sym) {
            K.up => -rh,
            K.down => rh,
            K.pgup => -rh * 10,
            K.pgdn => rh * 10,
            K.home => -1e6,
            else => 1e6,
        };
        return;
    }
    if (count == 0) return;
    var at: i64 = -1;
    for (ui.view.items, 0..) |v, i| {
        const me = switch (ui.page) {
            .processes => sys.procs.items[v].pid == ui.sel.pid,
            .applications => ui.groups.items[v].app == ui.sel_app,
            else => std.mem.eql(u8, act.services.items[v].unit, ui.sel_svc.text()) and act.services.items[v].user == ui.sel_svc_user,
        };
        if (me) at = @intCast(i);
    }
    const to = switch (sym) {
        K.up => at - 1,
        K.down => at + 1,
        K.pgup => at - ui.rows_fit,
        K.pgdn => at + ui.rows_fit,
        K.home => 0,
        else => count - 1,
    };
    const i = std.math.clamp(to, 0, count - 1);
    select(@intCast(i));
    // Keep the row on screen.
    const y = @as(f32, @floatFromInt(i)) * rh;
    if (y < p.*) p.* = y;
    if (y + rh > p.* + @as(f32, @floatFromInt(ui.view_h))) p.* = y + rh - @as(f32, @floatFromInt(ui.view_h));
}
