//! Asking the person things on the terminal: lines, yes/no, hidden passwords.
const std = @import("std");
const sys = @import("sys.zig");
const linux = sys.linux;

/// Terminal fds used for prompts (stdin/stdout by default; zoo uses /dev/tty).
pub var in_fd: i32 = 0;
pub var out_fd: i32 = 1;

pub fn say(s: []const u8) void {
    sys.writeAll(out_fd, s);
}
pub fn sayf(comptime fmt: []const u8, args: anytype) void {
    var buf: [2048]u8 = undefined;
    say(std.fmt.bufPrint(&buf, fmt, args) catch return);
}

/// Read one line (without newline). null on EOF.
pub fn readLine(buf: []u8) ?[]const u8 {
    var n: usize = 0;
    while (n < buf.len) {
        var c: [1]u8 = undefined;
        const rc = linux.read(in_fd, &c, 1);
        if (sys.errno(rc) == .INTR) continue;
        if (!sys.ok(rc) or rc == 0) return if (n == 0) null else buf[0..n];
        if (c[0] == '\n') break;
        if (c[0] == '\r') continue;
        // Backspace for raw-ish serial terminals.
        if (c[0] == 0x7f or c[0] == 0x08) {
            if (n > 0) n -= 1;
            continue;
        }
        buf[n] = c[0];
        n += 1;
    }
    return buf[0..n];
}

pub fn ask(prompt: []const u8, default: []const u8, buf: []u8) []const u8 {
    if (default.len > 0) sayf("{s} [{s}]: ", .{ prompt, default }) else sayf("{s}: ", .{prompt});
    const l = readLine(buf) orelse return default;
    const t = std.mem.trim(u8, l, " \t");
    return if (t.len == 0) default else t;
}

pub fn yesNo(prompt: []const u8, default_yes: bool) bool {
    var b: [64]u8 = undefined;
    sayf("{s} [{s}] ", .{ prompt, if (default_yes) "Y/n" else "y/N" });
    const l = readLine(&b) orelse return false;
    const t = std.mem.trim(u8, l, " \t");
    if (t.len == 0) return default_yes;
    return t[0] == 'y' or t[0] == 'Y';
}

fn setEcho(on: bool) ?linux.termios {
    var t: linux.termios = undefined;
    if (!sys.ok(linux.tcgetattr(in_fd, &t))) return null;
    const old = t;
    t.lflag.ECHO = on;
    t.lflag.ECHONL = false;
    _ = linux.tcsetattr(in_fd, .FLUSH, &t);
    return old;
}

/// Read a password with echo off. null on EOF.
pub fn readSecret(prompt: []const u8, buf: []u8) ?[]const u8 {
    say(prompt);
    const old = setEcho(false);
    const l = readLine(buf);
    if (old) |o| {
        var t = o;
        _ = linux.tcsetattr(in_fd, .FLUSH, &t);
        say("\n");
    }
    return l;
}

pub fn isTty(fd: i32) bool {
    var t: linux.termios = undefined;
    return sys.ok(linux.tcgetattr(fd, &t));
}
