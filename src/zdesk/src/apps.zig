//! Installed Flathub apps for the "Your apps" panel beside the app menu. Read from the
//! .desktop files Flatpak exports, each time the menu opens (a few small files).
const std = @import("std");

pub const max = 16;
pub const App = struct { id: [128]u8 = undefined, id_len: usize = 0, name: [64]u8 = undefined, name_len: usize = 0 };
pub var list: [64]App = undefined;
pub var count: usize = 0;

pub fn id(a: *const App) []const u8 {
    return a.id[0..a.id_len];
}
pub fn name(a: *const App) []const u8 {
    return a.name[0..a.name_len];
}

const dir_path = "/var/lib/flatpak/exports/share/applications";

pub fn scan() void {
    count = 0;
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
            if (std.mem.eql(u8, line, "NoDisplay=true") or std.mem.eql(u8, line, "Hidden=true")) hidden = true;
        }
        if (hidden or nm.len == 0) continue;
        const app_id = e.name[0 .. e.name.len - ".desktop".len];
        // the flatpak app id is the file name; extra launchers are "<id>.<something>.desktop"
        var a: App = .{};
        a.id_len = @min(app_id.len, a.id.len);
        @memcpy(a.id[0..a.id_len], app_id[0..a.id_len]);
        a.name_len = @min(nm.len, a.name.len);
        @memcpy(a.name[0..a.name_len], nm[0..a.name_len]);
        list[count] = a;
        count += 1;
    }
    std.mem.sort(App, list[0..count], {}, struct {
        fn lt(_: void, x: App, y: App) bool {
            return std.ascii.lessThanIgnoreCase(x.name[0..x.name_len], y.name[0..y.name_len]);
        }
    }.lt);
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
