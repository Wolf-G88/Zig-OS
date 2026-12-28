//! Installed apps for the "Your apps" panel beside the app menu: Flathub apps, and apps put
//! there by their own installer (sh install.sh), and the extra apps that come with Zig OS
//! (X-ZigOS-Menu=true in /usr/share/applications). Read from their .desktop files each time the
//! menu opens (a few small files).
const std = @import("std");

pub const max = 16;
pub const App = struct { id: [128]u8 = undefined, id_len: usize = 0, name: [64]u8 = undefined, name_len: usize = 0, path: [256]u8 = undefined, path_len: usize = 0 };
pub var list: [64]App = undefined;
pub var count: usize = 0;

pub fn id(a: *const App) []const u8 {
    return a.id[0..a.id_len];
}
pub fn name(a: *const App) []const u8 {
    return a.name[0..a.name_len];
}

/// The .desktop file of an app that came with its own installer; empty for a Flathub app.
pub fn localPath(a: *const App) []const u8 {
    return a.path[0..a.path_len];
}

const flatpak_dir = "/var/lib/flatpak/exports/share/applications";

pub fn scan() void {
    count = 0;
    scanDir(flatpak_dir, .flatpak);
    scanDir("/usr/local/share/applications", .local);
    var hb: [200]u8 = undefined;
    const home = std.posix.getenv("HOME") orelse "/root";
    if (std.fmt.bufPrint(&hb, "{s}/.local/share/applications", .{home})) |d| scanDir(d, .local) else |_| {}
    scanDir("/usr/share/applications", .marked); // last: a copy the user installed wins
    std.mem.sort(App, list[0..count], {}, struct {
        fn lt(_: void, x: App, y: App) bool {
            return std.ascii.lessThanIgnoreCase(x.name[0..x.name_len], y.name[0..y.name_len]);
        }
    }.lt);
}

/// Where a folder's apps come from. `marked`: only files that ask for a place in the panel.
const Source = enum { flatpak, local, marked };

fn listed(app_id: []const u8) bool {
    for (list[0..count]) |*a| if (std.mem.eql(u8, id(a), app_id)) return true;
    return false;
}

fn scanDir(dir_path: []const u8, source: Source) void {
    const local = source != .flatpak;
    var dir = std.fs.openDirAbsolute(dir_path, .{ .iterate = true }) catch return;
    defer dir.close();
    var it = dir.iterate();
    while (it.next() catch null) |e| {
        if (count >= list.len) break;
        if (!std.mem.endsWith(u8, e.name, ".desktop")) continue;
        var buf: [8192]u8 = undefined;
        const f = dir.openFile(e.name, .{}) catch continue;
        defer f.close();
        const n = f.readAll(&buf) catch continue;
        const text = buf[0..n];
        var nm: []const u8 = "";
        var hidden = false;
        var has_exec = false;
        var marked = false;
        var in_main = false;
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |raw| {
            const line = std.mem.trim(u8, raw, " \r");
            if (line.len > 0 and line[0] == '[') {
                in_main = std.mem.eql(u8, line, "[Desktop Entry]");
                continue;
            }
            if (!in_main) continue;
            if (nm.len == 0 and std.mem.startsWith(u8, line, "Name=")) nm = line[5..];
            if (std.mem.startsWith(u8, line, "Exec=")) has_exec = true;
            if (std.mem.eql(u8, line, "NoDisplay=true") or std.mem.eql(u8, line, "Hidden=true")) hidden = true;
            if (std.mem.eql(u8, line, "X-ZigOS-Menu=true")) marked = true;
        }
        if (source == .marked and !marked) continue;
        if (hidden or nm.len == 0 or (local and !has_exec)) continue;
        const app_id = e.name[0 .. e.name.len - ".desktop".len];
        if (source == .marked and listed(app_id)) continue;
        // the flatpak app id is the file name; extra launchers are "<id>.<something>.desktop"
        var a: App = .{};
        a.id_len = @min(app_id.len, a.id.len);
        @memcpy(a.id[0..a.id_len], app_id[0..a.id_len]);
        a.name_len = @min(nm.len, a.name.len);
        @memcpy(a.name[0..a.name_len], nm[0..a.name_len]);
        if (local) {
            // the path goes to the shell in single quotes
            if (std.mem.indexOfScalar(u8, e.name, '\'') != null) continue;
            const p = std.fmt.bufPrint(&a.path, "{s}/{s}", .{ dir_path, e.name }) catch continue;
            a.path_len = p.len;
        }
        list[count] = a;
        count += 1;
    }
}

/// `zdesk --open-app FILE.desktop`: starts what the file's Exec= says (in Path=, inside a
/// Terminal window if it asks for one). Only returns when that failed.
pub fn openDesktopFile(path: []const u8) void {
    var buf: [16384]u8 = undefined;
    const f = std.fs.cwd().openFile(path, .{}) catch return;
    const n = f.readAll(&buf) catch 0;
    f.close();
    var exec: []const u8 = "";
    var dir: []const u8 = "";
    var terminal = false;
    var in_main = false;
    var lines = std.mem.splitScalar(u8, buf[0..n], '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \r");
        if (line.len > 0 and line[0] == '[') in_main = std.mem.eql(u8, line, "[Desktop Entry]");
        if (!in_main) continue;
        if (exec.len == 0 and std.mem.startsWith(u8, line, "Exec=")) exec = line[5..];
        if (dir.len == 0 and std.mem.startsWith(u8, line, "Path=")) dir = line[5..];
        if (std.mem.eql(u8, line, "Terminal=true")) terminal = true;
    }
    var cb: [4096]u8 = undefined;
    const cmd = expandExec(exec, &cb) orelse return;
    if (dir.len > 0) std.posix.chdir(dir) catch {};
    const env: [*:null]const ?[*:0]const u8 = @ptrCast(std.c.environ);
    if (terminal) {
        const argv = [_:null]?[*:0]const u8{ "/usr/bin/zterm", "--hold", "-e", "/bin/sh", "-c", cmd.ptr };
        std.posix.execveZ("/usr/bin/zterm", &argv, env) catch {};
    } else {
        const argv = [_:null]?[*:0]const u8{ "/bin/sh", "-c", cmd.ptr };
        std.posix.execveZ("/bin/sh", &argv, env) catch {};
    }
}

/// Exec= without its field codes (%U, %f, ...); "%%" is a plain percent sign.
fn expandExec(exec: []const u8, out: []u8) ?[:0]const u8 {
    var w: usize = 0;
    var k: usize = 0;
    while (k < exec.len) : (k += 1) {
        if (exec[k] == '%') {
            k += 1;
            if (k >= exec.len or exec[k] != '%') continue;
        }
        if (w + 1 >= out.len) return null;
        out[w] = exec[k];
        w += 1;
    }
    if (w == 0) return null;
    out[w] = 0;
    return out[0..w :0];
}

test "field codes are dropped" {
    var b: [64]u8 = undefined;
    try std.testing.expectEqualStrings("\"/opt/a b/run\"  --x 5%", expandExec("\"/opt/a b/run\" %U --x 5%%", &b).?);
    try std.testing.expect(expandExec("", &b) == null);
}

/// Flatpak's app id for a desktop file name (strip a trailing launcher suffix only if
/// the app's own directory doesn't exist).
pub fn flatpakId(a: *const App, buf: []u8) []const u8 {
    var cur: []const u8 = id(a);
    while (true) {
        const p = std.fmt.bufPrint(buf, "/var/lib/flatpak/app/{s}", .{cur}) catch return id(a);
        if (std.fs.accessAbsolute(p, .{})) |_| return cur else |_| {}
        const dot = std.mem.lastIndexOfScalar(u8, cur, '.') orelse return id(a);
        cur = cur[0..dot];
    }
}
