//! Battery, power saving and the laptop lid.
//!
//! desktop.conf keys (set from Settings > Power & battery):
//!   lid_battery / lid_ac       sleep | screenoff | nothing | poweroff     (default sleep)
//!   blank_battery / blank_ac   minutes until the screen turns off, 0 = never (5 / 10)
//!   sleep_battery / sleep_ac   minutes until sleep, 0 = never              (15 / 0)
//!   power_mode                 saver | balanced | performance              (balanced)
const std = @import("std");
const m = @import("main.zig");
const c = m.c;
const gfx = m.gfx;

pub const LidAction = enum { sleep, screenoff, nothing, poweroff };
pub const Mode = enum { saver, balanced, performance };

const Cfg = struct {
    lid_battery: LidAction = .sleep,
    lid_ac: LidAction = .sleep,
    blank_battery: u32 = 5,
    blank_ac: u32 = 10,
    sleep_battery: u32 = 15,
    sleep_ac: u32 = 0,
    mode: Mode = .balanced,
};
var cfg: Cfg = .{};

var last_input: i64 = 0;
var blanked = false;
var timer: ?*c.struct_wl_event_source = null;
var low_warned = false;
var lid_closed = false;

// ------------------------------------------------------------------ battery

var bat_dir: [64]u8 = undefined;
var bat_len: usize = 0;

fn findBattery() void {
    bat_len = 0;
    var d = std.fs.openDirAbsolute("/sys/class/power_supply", .{ .iterate = true }) catch return;
    defer d.close();
    var it = d.iterate();
    while (it.next() catch null) |e| {
        var pb: [128]u8 = undefined;
        var tb: [32]u8 = undefined;
        const t = m.readSys(std.fmt.bufPrint(&pb, "/sys/class/power_supply/{s}/type", .{e.name}) catch continue, &tb);
        if (!std.mem.eql(u8, t, "Battery")) continue;
        // skip mice/keyboards reporting a battery
        const sc = m.readSys(std.fmt.bufPrint(&pb, "/sys/class/power_supply/{s}/scope", .{e.name}) catch continue, &tb);
        if (std.mem.eql(u8, sc, "Device")) continue;
        const p = std.fmt.bufPrint(&bat_dir, "/sys/class/power_supply/{s}", .{e.name}) catch continue;
        bat_len = p.len;
        return;
    }
}

pub const Battery = struct { pct: u32, charging: bool, full: bool };

pub fn battery() ?Battery {
    if (bat_len == 0) return null;
    var pb: [128]u8 = undefined;
    var b1: [16]u8 = undefined;
    var b2: [32]u8 = undefined;
    const cap = m.readSys(std.fmt.bufPrint(&pb, "{s}/capacity", .{bat_dir[0..bat_len]}) catch return null, &b1);
    const pct = std.fmt.parseInt(u32, cap, 10) catch return null;
    const st = m.readSys(std.fmt.bufPrint(&pb, "{s}/status", .{bat_dir[0..bat_len]}) catch return null, &b2);
    return .{ .pct = @min(pct, 100), .charging = std.mem.eql(u8, st, "Charging"), .full = std.mem.eql(u8, st, "Full") or std.mem.eql(u8, st, "Not charging") };
}

pub fn onAC() bool {
    var d = std.fs.openDirAbsolute("/sys/class/power_supply", .{ .iterate = true }) catch return true;
    defer d.close();
    var it = d.iterate();
    var any_mains = false;
    while (it.next() catch null) |e| {
        var pb: [128]u8 = undefined;
        var tb: [32]u8 = undefined;
        const t = m.readSys(std.fmt.bufPrint(&pb, "/sys/class/power_supply/{s}/type", .{e.name}) catch continue, &tb);
        if (!std.mem.eql(u8, t, "Mains")) continue;
        any_mains = true;
        const on = m.readSys(std.fmt.bufPrint(&pb, "/sys/class/power_supply/{s}/online", .{e.name}) catch continue, &tb);
        if (std.mem.eql(u8, on, "1")) return true;
    }
    if (!any_mains) {
        // no charger reported: desktops are always on AC; laptops follow battery status
        const b = battery() orelse return true;
        return b.charging or b.full;
    }
    return false;
}

pub fn batteryText(buf: []u8) []const u8 {
    const b = battery() orelse return "No battery";
    if (b.charging) return std.fmt.bufPrint(buf, "Battery {d}%, charging", .{b.pct}) catch "";
    if (b.full or onAC()) return std.fmt.bufPrint(buf, "Battery {d}%, plugged in", .{b.pct}) catch "";
    // time left from the drain rate, when the battery reports it
    var pb: [128]u8 = undefined;
    var b1: [24]u8 = undefined;
    var b2: [24]u8 = undefined;
    const now = std.fmt.parseFloat(f64, m.readSys(std.fmt.bufPrint(&pb, "{s}/energy_now", .{bat_dir[0..bat_len]}) catch "", &b1)) catch
        (std.fmt.parseFloat(f64, m.readSys(std.fmt.bufPrint(&pb, "{s}/charge_now", .{bat_dir[0..bat_len]}) catch "", &b1)) catch 0);
    const rate = std.fmt.parseFloat(f64, m.readSys(std.fmt.bufPrint(&pb, "{s}/power_now", .{bat_dir[0..bat_len]}) catch "", &b2)) catch
        (std.fmt.parseFloat(f64, m.readSys(std.fmt.bufPrint(&pb, "{s}/current_now", .{bat_dir[0..bat_len]}) catch "", &b2)) catch 0);
    if (now > 0 and rate > 0) {
        const mins: u32 = @intFromFloat(@min(now / rate * 60, 24 * 60));
        return std.fmt.bufPrint(buf, "Battery {d}%, about {d} h {d:0>2} min left", .{ b.pct, mins / 60, mins % 60 }) catch "";
    }
    return std.fmt.bufPrint(buf, "Battery {d}%, on battery", .{b.pct}) catch "";
}

/// Small battery glyph (34 x 16) with the fill level; a bolt when charging.
pub fn drawBattery(cv: *gfx.Canvas, x: i32, y: i32) void {
    const b = battery() orelse return;
    const col = if (b.pct <= 10 and !b.charging) gfx.rgba(255, 110, 100, 255) else m.text_col;
    cv.roundRect(x, y, 24, 14, 3, col);
    cv.roundRect(x + 2, y + 2, 20, 10, 2, gfx.rgba(24, 26, 34, 255));
    cv.rect(x + 24, y + 4, 3, 6, col);
    const fill: i32 = @intCast(@max(1, (b.pct * 18) / 100));
    cv.rect(x + 3, y + 3, fill, 8, if (b.pct <= 20 and !b.charging) gfx.rgba(255, 110, 100, 255) else if (b.charging) gfx.rgba(120, 230, 140, 255) else col);
    if (b.charging) {
        const fx: f32 = @floatFromInt(x);
        const fy: f32 = @floatFromInt(y);
        cv.line(fx + 13, fy + 2, fx + 9, fy + 8, 2, gfx.rgba(255, 220, 90, 255));
        cv.line(fx + 9, fy + 8, fx + 15, fy + 6, 2, gfx.rgba(255, 220, 90, 255));
        cv.line(fx + 15, fy + 6, fx + 11, fy + 12, 2, gfx.rgba(255, 220, 90, 255));
    }
}
pub fn hasBattery() bool {
    return bat_len > 0;
}

// ------------------------------------------------------------------ config

pub fn loadConfig() void {
    cfg = .{};
    var pb: [256]u8 = undefined;
    const home = std.posix.getenv("HOME") orelse "/root";
    const path = std.fmt.bufPrint(&pb, "{s}/.config/zigos/desktop.conf", .{home}) catch return;
    const f = std.fs.openFileAbsolute(path, .{}) catch return;
    defer f.close();
    var buf: [4096]u8 = undefined;
    const n = f.readAll(&buf) catch return;
    var lines = std.mem.splitScalar(u8, buf[0..n], '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \r\t");
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        const k = line[0..eq];
        const v = line[eq + 1 ..];
        const num = std.fmt.parseInt(u32, v, 10) catch 0;
        if (std.mem.eql(u8, k, "lid_battery")) cfg.lid_battery = std.meta.stringToEnum(LidAction, v) orelse .sleep;
        if (std.mem.eql(u8, k, "lid_ac")) cfg.lid_ac = std.meta.stringToEnum(LidAction, v) orelse .sleep;
        if (std.mem.eql(u8, k, "blank_battery")) cfg.blank_battery = num;
        if (std.mem.eql(u8, k, "blank_ac")) cfg.blank_ac = num;
        if (std.mem.eql(u8, k, "sleep_battery")) cfg.sleep_battery = num;
        if (std.mem.eql(u8, k, "sleep_ac")) cfg.sleep_ac = num;
        if (std.mem.eql(u8, k, "power_mode")) cfg.mode = std.meta.stringToEnum(Mode, v) orelse .balanced;
    }
}

/// CPU power mode: Intel/AMD energy preference, else the cpufreq governor.
fn applyMode() void {
    const epp: []const u8 = switch (cfg.mode) {
        .saver => "power",
        .balanced => "balance_performance",
        .performance => "performance",
    };
    const gov: []const u8 = switch (cfg.mode) {
        .saver => "powersave",
        .balanced => "schedutil",
        .performance => "performance",
    };
    var cpu: u32 = 0;
    while (cpu < 256) : (cpu += 1) {
        var pb: [128]u8 = undefined;
        const base = std.fmt.bufPrint(&pb, "/sys/devices/system/cpu/cpu{d}/cpufreq", .{cpu}) catch break;
        std.fs.accessAbsolute(base, .{}) catch break;
        var fb: [160]u8 = undefined;
        if (writeSys(std.fmt.bufPrint(&fb, "{s}/energy_performance_preference", .{base}) catch break, epp)) continue;
        _ = writeSys(std.fmt.bufPrint(&fb, "{s}/scaling_governor", .{base}) catch break, gov);
    }
}

fn writeSys(path: []const u8, v: []const u8) bool {
    const f = std.fs.openFileAbsolute(path, .{ .mode = .write_only }) catch return false;
    defer f.close();
    f.writeAll(v) catch return false;
    return true;
}

// ------------------------------------------------------------------ actions

fn setScreens(on: bool) void {
    for (m.S.outputs) |o| if (o) |wo| {
        var st: c.struct_wlr_output_state = undefined;
        c.wlr_output_state_init(&st);
        c.wlr_output_state_set_enabled(&st, on);
        _ = c.wlr_output_commit_state(wo, &st);
        c.wlr_output_state_finish(&st);
    };
    blanked = !on;
}

pub fn suspendNow() void {
    _ = c.sync();
    m.closePopupsPublic();
    if (!writeSys("/sys/power/state", "mem")) _ = writeSys("/sys/power/state", "freeze");
    // back from sleep
    last_input = std.time.milliTimestamp();
    if (blanked) setScreens(true);
    m.drawStatus();
}

fn doAction(a: LidAction) void {
    switch (a) {
        .sleep => suspendNow(),
        .screenoff => setScreens(false),
        .nothing => {},
        .poweroff => {
            _ = c.sync();
            _ = c.reboot(c.RB_POWER_OFF);
        },
    }
}

/// Any key, click or pointer move.
pub fn activity() void {
    last_input = std.time.milliTimestamp();
    if (blanked and !lid_closed) setScreens(true);
}

pub fn lid(closed: bool) void {
    lid_closed = closed;
    if (closed) {
        doAction(if (onAC()) cfg.lid_ac else cfg.lid_battery);
    } else {
        last_input = std.time.milliTimestamp();
        if (blanked) setScreens(true);
    }
}

fn onTimer(_: ?*anyopaque) callconv(.c) c_int {
    _ = c.wl_event_source_timer_update(timer, 20000);
    if (bat_len == 0) findBattery();
    const ac = onAC();
    // low battery
    if (battery()) |b| {
        if (!b.charging and !ac) {
            if (b.pct <= 10 and !low_warned) {
                low_warned = true;
                var tb: [64]u8 = undefined;
                m.showOsdText(std.fmt.bufPrint(&tb, "Battery low ({d}%). Plug in the charger.", .{b.pct}) catch "Battery low");
            }
            if (b.pct <= 3) {
                suspendNow();
                return 0;
            }
        } else low_warned = false;
    }
    // a full-screen app (video) keeps the screen on
    if (m.anyFullscreen()) {
        last_input = std.time.milliTimestamp();
        return 0;
    }
    const idle_min = @divTrunc(std.time.milliTimestamp() - last_input, 60_000);
    const blank = if (ac) cfg.blank_ac else cfg.blank_battery;
    const slp = if (ac) cfg.sleep_ac else cfg.sleep_battery;
    if (slp > 0 and idle_min >= slp) {
        suspendNow();
        return 0;
    }
    if (blank > 0 and idle_min >= blank and !blanked) setScreens(false);
    m.drawStatus();
    return 0;
}

pub fn reload() void {
    loadConfig();
    applyMode();
}

pub fn init() void {
    findBattery();
    loadConfig();
    applyMode();
    last_input = std.time.milliTimestamp();
    timer = c.wl_event_loop_add_timer(c.wl_display_get_event_loop(m.S.display), onTimer, null);
    _ = c.wl_event_source_timer_update(timer, 20000);
}
