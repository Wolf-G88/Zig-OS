//! Volume (PipeWire via wpctl), screen brightness (sysfs backlight) and
//! airplane mode (/dev/rfkill) for the desktop's keys, sliders and indicator.
const std = @import("std");
const m = @import("main.zig");
const c = m.c;

pub var volume: f32 = 0.5;
pub var muted = false;

/// Run a shell command and return what it printed (blocks; used for quick wpctl calls).
fn capture(cmd: [:0]const u8, buf: []u8) []const u8 {
    var fds: [2]c_int = undefined;
    if (c.pipe(&fds) != 0) return "";
    const pid = c.fork();
    if (pid == 0) {
        _ = c.dup2(fds[1], 1);
        _ = c.close(fds[0]);
        _ = c.close(fds[1]);
        const argv = [_:null]?[*:0]const u8{ "/bin/sh", "-c", cmd.ptr };
        _ = c.execv("/bin/sh", @ptrCast(&argv));
        c._exit(127);
    }
    _ = c.close(fds[1]);
    var n: usize = 0;
    while (n < buf.len) {
        const r = c.read(fds[0], buf[n..].ptr, buf.len - n);
        if (r <= 0) break;
        n += @intCast(r);
    }
    _ = c.close(fds[0]);
    if (pid > 0) _ = std.posix.waitpid(pid, 0);
    return buf[0..n];
}

/// Parses wpctl's "Volume: 0.40 [MUTED]".
fn parseVolume(out: []const u8) void {
    const at = std.mem.indexOf(u8, out, "Volume: ") orelse return;
    var rest = out[at + 8 ..];
    var end: usize = 0;
    while (end < rest.len and (std.ascii.isDigit(rest[end]) or rest[end] == '.')) end += 1;
    volume = std.fmt.parseFloat(f32, rest[0..end]) catch return;
    rest = rest[end..];
    muted = std.mem.indexOf(u8, rest, "MUTED") != null;
}

const sink = "@DEFAULT_AUDIO_SINK@";

pub fn refreshVolume() void {
    var b: [128]u8 = undefined;
    parseVolume(capture("wpctl get-volume " ++ sink ++ " 2>/dev/null", &b));
}

pub fn stepVolume(up: bool) void {
    var b: [128]u8 = undefined;
    parseVolume(capture(if (up)
        "wpctl set-mute " ++ sink ++ " 0; wpctl set-volume -l 1.0 " ++ sink ++ " 5%+; wpctl get-volume " ++ sink
    else
        "wpctl set-volume " ++ sink ++ " 5%-; wpctl get-volume " ++ sink, &b));
}

pub fn toggleMute() void {
    var b: [128]u8 = undefined;
    parseVolume(capture("wpctl set-mute " ++ sink ++ " toggle; wpctl get-volume " ++ sink, &b));
}

pub fn toggleMicMute() bool {
    var b: [128]u8 = undefined;
    const out = capture("wpctl set-mute @DEFAULT_AUDIO_SOURCE@ toggle; wpctl get-volume @DEFAULT_AUDIO_SOURCE@", &b);
    return std.mem.indexOf(u8, out, "MUTED") != null;
}

pub fn setVolume(v: f32) void {
    var cb: [200:0]u8 = undefined;
    var b: [128]u8 = undefined;
    const cmd = std.fmt.bufPrintZ(&cb, "wpctl set-mute " ++ sink ++ " 0; wpctl set-volume -l 1.0 " ++ sink ++ " {d:.2}; wpctl get-volume " ++ sink, .{std.math.clamp(v, 0, 1)}) catch return;
    parseVolume(capture(cmd, &b));
}

// ------------------------------------------------------------------ brightness

/// The backlight to drive: the GPU's own one first (intel_backlight), else the first listed.
fn backlightDir(buf: []u8) ?[]const u8 {
    var d = std.fs.openDirAbsolute("/sys/class/backlight", .{ .iterate = true }) catch return null;
    defer d.close();
    var it = d.iterate();
    var first: ?[]const u8 = null;
    while (it.next() catch null) |e| {
        if (std.mem.eql(u8, e.name, "intel_backlight"))
            return std.fmt.bufPrint(buf, "/sys/class/backlight/{s}", .{e.name}) catch null;
        if (first == null) first = std.fmt.bufPrint(buf, "/sys/class/backlight/{s}", .{e.name}) catch null;
    }
    return first;
}

fn readInt(path: []const u8) ?i64 {
    var b: [32]u8 = undefined;
    const s = m.readSys(path, &b);
    return std.fmt.parseInt(i64, s, 10) catch null;
}

pub fn hasBacklight() bool {
    var b: [128]u8 = undefined;
    return backlightDir(&b) != null;
}

/// 0..1, or null when there is no backlight (e.g. in a virtual machine).
pub fn brightness() ?f32 {
    var b: [128]u8 = undefined;
    var p1: [160]u8 = undefined;
    var p2: [160]u8 = undefined;
    const dir = backlightDir(&b) orelse return null;
    const max = readInt(std.fmt.bufPrint(&p1, "{s}/max_brightness", .{dir}) catch return null) orelse return null;
    const cur = readInt(std.fmt.bufPrint(&p2, "{s}/brightness", .{dir}) catch return null) orelse return null;
    if (max <= 0) return null;
    return @as(f32, @floatFromInt(cur)) / @as(f32, @floatFromInt(max));
}

pub fn setBrightness(v: f32) void {
    var b: [128]u8 = undefined;
    var p: [160]u8 = undefined;
    const dir = backlightDir(&b) orelse return;
    const max = readInt(std.fmt.bufPrint(&p, "{s}/max_brightness", .{dir}) catch return) orelse return;
    // never fully dark: keep at least 5%
    const f = std.math.clamp(v, 0.05, 1.0);
    const val: i64 = @max(1, @as(i64, @intFromFloat(@round(f * @as(f32, @floatFromInt(max))))));
    const path = std.fmt.bufPrint(&p, "{s}/brightness", .{dir}) catch return;
    const file = std.fs.openFileAbsolute(path, .{ .mode = .write_only }) catch return;
    defer file.close();
    var nb: [24]u8 = undefined;
    file.writeAll(std.fmt.bufPrint(&nb, "{d}", .{val}) catch return) catch {};
}

pub fn stepBrightness(up: bool) ?f32 {
    const cur = brightness() orelse return null;
    // steps of 10%, landing on round numbers
    var next = @round(cur * 10) / 10 + (if (up) @as(f32, 0.1) else -0.1);
    next = std.math.clamp(next, 0.05, 1.0);
    setBrightness(next);
    return brightness();
}

// ------------------------------------------------------------------ airplane mode

/// True when every Wi-Fi and Bluetooth radio is switched off.
pub fn airplaneOn() bool {
    var d = std.fs.openDirAbsolute("/sys/class/rfkill", .{ .iterate = true }) catch return false;
    defer d.close();
    var it = d.iterate();
    var radios: u32 = 0;
    while (it.next() catch null) |e| {
        var p: [128]u8 = undefined;
        var b: [16]u8 = undefined;
        const t = m.readSys(std.fmt.bufPrint(&p, "/sys/class/rfkill/{s}/type", .{e.name}) catch continue, &b);
        if (!std.mem.eql(u8, t, "wlan") and !std.mem.eql(u8, t, "bluetooth")) continue;
        radios += 1;
        var b2: [8]u8 = undefined;
        var b3: [8]u8 = undefined;
        const soft = m.readSys(std.fmt.bufPrint(&p, "/sys/class/rfkill/{s}/soft", .{e.name}) catch continue, &b2);
        const soft_on = std.mem.eql(u8, soft, "1");
        const hard = m.readSys(std.fmt.bufPrint(&p, "/sys/class/rfkill/{s}/hard", .{e.name}) catch continue, &b3);
        if (!soft_on and !std.mem.eql(u8, hard, "1")) return false;
    }
    return radios > 0;
}

/// Block or unblock all radios (struct rfkill_event: idx u32, type u8, op u8, soft u8, hard u8).
pub fn setAirplane(on: bool) void {
    const f = std.fs.openFileAbsolute("/dev/rfkill", .{ .mode = .write_only }) catch return;
    defer f.close();
    const ev = [8]u8{ 0, 0, 0, 0, 0, 3, @intFromBool(on), 0 }; // type ALL, op CHANGE_ALL
    f.writeAll(&ev) catch {};
}
