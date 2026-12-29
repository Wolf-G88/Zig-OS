//! Which processes belong to which installed application, their pictures, and
//! helper programs started on request.
const std = @import("std");
const posix = std.posix;
const sys = @import("sys.zig");
const gfx = @import("gfx.zig");
const gpa = std.heap.c_allocator;

extern fn dt_image(d: [*]const u8, n: c_int, w: *c_int, h: *c_int) ?[*]u8;
extern fn dt_free(p: ?*anyopaque) void;
extern fn fork() c_int;
extern fn execvp(file: [*:0]const u8, argv: [*:null]const ?[*:0]const u8) c_int;
extern fn _exit(code: c_int) noreturn;
extern fn setsid() c_int;

// ---------------------------------------------------------------- helpers

/// Starts a program. With `read` the caller gets its output.
pub fn spawn(argv: []const [:0]const u8, read: bool) ?struct { pid: i32, fd: posix.fd_t } {
    var a: [16:null]?[*:0]const u8 = @splat(null);
    if (argv.len > 15) return null;
    for (argv, 0..) |s, i| a[i] = s.ptr;
    var p: [2]posix.fd_t = .{ -1, -1 };
    if (read) p = posix.pipe2(.{ .CLOEXEC = true }) catch return null;
    const nul = posix.openZ("/dev/null", .{ .ACCMODE = .RDWR, .CLOEXEC = true }, 0) catch return null;
    defer posix.close(nul);
    const pid = fork();
    if (pid == 0) {
        posix.dup2(nul, 0) catch {};
        posix.dup2(if (read) p[1] else nul, 1) catch {};
        posix.dup2(nul, 2) catch {};
        _ = setsid();
        posix.sigaction(posix.SIG.PIPE, &.{ .handler = .{ .handler = posix.SIG.DFL }, .mask = posix.sigemptyset(), .flags = 0 }, null);
        _ = execvp(a[0].?, &a);
        _exit(127);
    }
    if (read) posix.close(p[1]);
    if (pid < 0) {
        if (read) posix.close(p[0]);
        return null;
    }
    return .{ .pid = pid, .fd = p[0] };
}

pub fn inPath(name: []const u8) bool {
    var it = std.mem.tokenizeScalar(u8, posix.getenv("PATH") orelse "/usr/bin:/bin", ':');
    var b: [512]u8 = undefined;
    while (it.next()) |d| {
        const p = std.fmt.bufPrintZ(&b, "{s}/{s}", .{ d, name }) catch continue;
        posix.accessZ(p, posix.X_OK) catch continue;
        return true;
    }
    return false;
}

// ---------------------------------------------------------------- applications

pub const App = struct {
    id: []const u8,
    name: []const u8,
    exec: []const u8,
    icon: []const u8,
    shown: bool,
    term: bool,
};
pub var list: std.ArrayList(App) = .empty;
var strings = std.heap.ArenaAllocator.init(gpa);
var loaded = false;

pub fn load() void {
    if (loaded) return;
    loaded = true;
    var b: [512]u8 = undefined;
    const home = posix.getenv("HOME") orelse "/";
    if (posix.getenv("XDG_DATA_HOME")) |x| scan(std.fmt.bufPrint(&b, "{s}/applications", .{x}) catch return, 2);
    scan(std.fmt.bufPrint(&b, "{s}/.local/share/applications", .{home}) catch return, 2);
    scan(std.fmt.bufPrint(&b, "{s}/.local/share/flatpak/exports/share/applications", .{home}) catch return, 0);
    for ([_][]const u8{ "/usr/local/share/applications", "/usr/share/applications", "/var/lib/flatpak/exports/share/applications", "/var/lib/snapd/desktop/applications" }) |p| scan(p, 2);
}

fn scan(path: []const u8, depth: u8) void {
    var d = std.fs.cwd().openDir(path, .{ .iterate = true }) catch return;
    defer d.close();
    var it = d.iterate();
    while (it.next() catch null) |e| {
        if (e.kind == .directory and depth > 0) {
            const p = std.fs.path.join(gpa, &.{ path, e.name }) catch return;
            defer gpa.free(p);
            scan(p, depth - 1);
            continue;
        }
        if (!std.mem.endsWith(u8, e.name, ".desktop")) continue;
        const id = e.name[0 .. e.name.len - 8];
        if (byId(id) != null) continue; // the person's own copy wins
        var b: [16384]u8 = undefined;
        const f = d.openFile(e.name, .{}) catch continue;
        defer f.close();
        const n = f.readAll(&b) catch continue;
        parse(id, b[0..n]);
    }
}

fn parse(id: []const u8, d: []const u8) void {
    const a = strings.allocator();
    var x: App = .{ .id = "", .name = "", .exec = "", .icon = "", .shown = true, .term = false };
    var in = false;
    var it = std.mem.splitScalar(u8, d, '\n');
    while (it.next()) |l| {
        if (l.len > 0 and l[0] == '[') {
            if (in) break;
            in = std.mem.startsWith(u8, l, "[Desktop Entry]");
            continue;
        }
        if (!in) continue;
        const eq = std.mem.indexOfScalar(u8, l, '=') orelse continue;
        const k = std.mem.trim(u8, l[0..eq], " ");
        const v = std.mem.trim(u8, l[eq + 1 ..], " \r");
        if (std.mem.eql(u8, k, "Name")) x.name = v;
        if (std.mem.eql(u8, k, "Icon")) x.icon = v;
        if (std.mem.eql(u8, k, "Exec")) x.exec = program(v);
        if (std.mem.eql(u8, k, "Type") and !std.mem.eql(u8, v, "Application")) return;
        if ((std.mem.eql(u8, k, "NoDisplay") or std.mem.eql(u8, k, "Hidden")) and std.mem.eql(u8, v, "true")) x.shown = false;
        if (std.mem.eql(u8, k, "Terminal") and std.mem.eql(u8, v, "true")) x.term = true;
    }
    if (x.name.len == 0) return;
    // Launchers would claim every script on the system.
    for ([_][]const u8{ "sh", "bash", "env", "python3", "python", "perl", "flatpak", "snap", "java", "gjs", "node", "pkexec", "sudo", "xdg-open", "kcmshell6", "kcmshell5", "systemsettings-open", "electron", "wine" }) |g| if (std.mem.eql(u8, x.exec, g)) {
        x.exec = "";
    };
    list.append(gpa, .{
        .id = a.dupe(u8, id) catch return,
        .name = a.dupe(u8, x.name) catch return,
        .exec = a.dupe(u8, x.exec) catch return,
        .icon = a.dupe(u8, x.icon) catch return,
        .shown = x.shown,
        .term = x.term,
    }) catch {};
}

/// The program's file name in an Exec line.
fn program(v: []const u8) []const u8 {
    if (v.len > 0 and v[0] == '"') {
        const e = std.mem.indexOfScalarPos(u8, v, 1, '"') orelse v.len;
        return std.fs.path.basename(v[1..e]);
    }
    var it = std.mem.tokenizeScalar(u8, v, ' ');
    while (it.next()) |w| {
        if (std.mem.eql(u8, w, "env") or std.mem.indexOfScalar(u8, w, '=') != null) continue;
        return std.fs.path.basename(w);
    }
    return "";
}

fn byId(id: []const u8) ?i32 {
    for (list.items, 0..) |a, i| if (std.ascii.eqlIgnoreCase(a.id, id)) return @intCast(i);
    return null;
}

/// Desktops start each application in a control group named after it.
fn fromGroup(line: []const u8) ?i32 {
    const g = std.fs.path.basename(line);
    if (!std.mem.startsWith(u8, g, "app-")) return null;
    var n = g[4..];
    if (std.mem.endsWith(u8, n, "@autostart.service")) return null;
    if (std.mem.lastIndexOfScalar(u8, n, '.')) |i| n = n[0..i];
    const scope = std.mem.endsWith(u8, g, ".scope");
    if (std.mem.indexOfScalar(u8, n, '@')) |i| n = n[0..i] else if (scope) if (std.mem.lastIndexOfScalar(u8, n, '-')) |i| {
        n = n[0..i];
    };
    // systemd writes a dash inside a name as \x2d
    var b: [128]u8 = undefined;
    if (n.len > b.len) return null;
    var k: usize = 0;
    var i: usize = 0;
    while (i < n.len) : (k += 1) {
        if (n[i] == '\\' and i + 4 <= n.len and n[i + 1] == 'x') {
            b[k] = std.fmt.parseInt(u8, n[i + 2 ..][0..2], 16) catch '?';
            i += 4;
        } else {
            b[k] = n[i];
            i += 1;
        }
    }
    var id = b[0..k];
    if (byId(id)) |x| return x;
    while (std.mem.indexOfScalar(u8, id, '-')) |j| { // app-gnome-NAME-123.scope
        id = id[j + 1 ..];
        if (byId(id)) |x| return x;
    }
    return null;
}

fn direct(p: *sys.Proc) i32 {
    if (p.kernel) return -1;
    var pb: [32]u8 = undefined;
    var b: [512]u8 = undefined;
    const path = std.fmt.bufPrintZ(&pb, "/proc/{d}/cgroup", .{p.pid}) catch return -1;
    if (sys.slurpLine(path, &b)) |s| if (fromGroup(s)) |x| return x;
    const nm = p.name();
    if (nm.len == 0) return -1;
    for (list.items, 0..) |a, i| if (a.shown and !a.term and std.mem.eql(u8, a.exec, nm)) return @intCast(i);
    return -1;
}

/// The application a process belongs to, by itself or through its parents.
pub fn of(p: *sys.Proc) ?*const App {
    if (!p.app_known) {
        p.app_known = true;
        p.app = direct(p);
        if (p.app < 0 and p.ppid > 1 and p.uid == sys.me and !p.kernel) {
            if (sys.find(p.ppid)) |q| if (q.start <= p.start and q.uid == p.uid and q != p) {
                _ = of(q);
                p.app = q.app;
            };
        }
    }
    return if (p.app >= 0) &list.items[@intCast(p.app)] else null;
}

// ---------------------------------------------------------------- pictures

const Pic = struct { app: usize, im: gfx.Image };
var pics: std.ArrayList(Pic) = .empty;
var pic_size: i32 = 0;

/// Decodes a PNG or JPEG file and scales it to fit a square, keeping its shape.
pub fn loadFit(path: []const u8, size: i32) ?gfx.Image {
    const d = std.fs.cwd().readFileAlloc(gpa, path, 8 << 20) catch return null;
    defer gpa.free(d);
    return fit(d, size);
}
pub fn fit(d: []const u8, size: i32) ?gfx.Image {
    var w: c_int = 0;
    var h: c_int = 0;
    const px = dt_image(d.ptr, @intCast(d.len), &w, &h) orelse return null;
    defer dt_free(px);
    const m = @max(w, h);
    return gfx.resample(gpa, px[0..@intCast(w * h * 4)], w, .{ .w = w, .h = h }, @max(1, @divTrunc(w * size, m)), @max(1, @divTrunc(h * size, m)));
}
/// Fills the whole box; what sticks out at the sides is cut.
pub fn cover(d: []const u8, bw: i32, bh: i32) ?gfx.Image {
    var w: c_int = 0;
    var h: c_int = 0;
    const px = dt_image(d.ptr, @intCast(d.len), &w, &h) orelse return null;
    defer dt_free(px);
    var from: gfx.Rect = .{ .w = w, .h = h };
    if (@as(i64, w) * bh > @as(i64, h) * bw) {
        from.w = @max(1, @divTrunc(h * bw, bh));
        from.x = @divTrunc(w - from.w, 2);
    } else {
        from.h = @max(1, @divTrunc(w * bh, bw));
        from.y = @divTrunc(h - from.h, 3);
    }
    return gfx.resample(gpa, px[0..@intCast(w * h * 4)], w, from, bw, bh);
}

pub fn picture(a: *const App, size: i32) ?*const gfx.Image {
    const n = (@intFromPtr(a) - @intFromPtr(list.items.ptr)) / @sizeOf(App);
    if (size != pic_size or pics.items.len > 64) {
        for (pics.items) |p| gpa.free(p.im.px);
        pics.clearRetainingCapacity();
        pic_size = size;
    }
    for (pics.items) |*p| if (p.app == n) return if (p.im.w > 0) &p.im else null;
    const im = find(a.icon, size) orelse gfx.Image{};
    pics.append(gpa, .{ .app = n, .im = im }) catch return null;
    const p = &pics.items[pics.items.len - 1];
    return if (p.im.w > 0) &p.im else null;
}

fn find(icon: []const u8, size: i32) ?gfx.Image {
    if (icon.len == 0) return null;
    if (icon[0] == '/') return if (std.mem.endsWith(u8, icon, ".png")) loadFit(icon, size) else null;
    var hb: [256]u8 = undefined;
    const home = std.fmt.bufPrint(&hb, "{s}/.local/share", .{posix.getenv("HOME") orelse "/"}) catch return null;
    var b: [512]u8 = undefined;
    for ([_][]const u8{ home, "/usr/local/share", "/usr/share", "/var/lib/flatpak/exports/share" }) |root| {
        for ([_][]const u8{ "48x48", "64x64", "32x32", "128x128", "256x256", "24x24" }) |s| {
            if (loadFit(std.fmt.bufPrint(&b, "{s}/icons/hicolor/{s}/apps/{s}.png", .{ root, s, icon }) catch continue, size)) |im| return im;
        }
        if (loadFit(std.fmt.bufPrint(&b, "{s}/pixmaps/{s}.png", .{ root, icon }) catch continue, size)) |im| return im;
    }
    return null;
}

test "control group names" {
    parse("org.kde.konsole", "[Desktop Entry]\nType=Application\nName=Konsole\nExec=konsole\n");
    parse("firefox-esr", "[Desktop Entry]\nType=Application\nName=Firefox\nExec=/usr/lib/firefox-esr/firefox-esr %u\n");
    try std.testing.expectEqual(0, fromGroup("0::/user.slice/app.slice/app-org.kde.konsole-1234.scope").?);
    try std.testing.expectEqual(1, fromGroup("0::/user.slice/app.slice/app-firefox\\x2desr@0abc.service").?);
    try std.testing.expectEqual(0, fromGroup("0::/user.slice/app-gnome-org.kde.konsole-77.scope").?);
    try std.testing.expectEqual(null, fromGroup("0::/user.slice/app.slice/app-org.kde.konsole@autostart.service"));
    try std.testing.expectEqualStrings("firefox-esr", list.items[1].exec);
}
