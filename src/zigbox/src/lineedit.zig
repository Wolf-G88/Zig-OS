//! Line editing for the interactive shell: arrow keys, Home/End, Delete, Ctrl-A/E/U/L/C/D,
//! and Up/Down history (kept in ~/.sh_history, last 200 lines).
const std = @import("std");
const linux = std.os.linux;
const sys = @import("sys.zig");

const hist_max = 200;
var hist_store: [hist_max][256]u8 = undefined;
var hist_len: [hist_max]usize = undefined;
var hist_n: usize = 0; // number stored (ring not needed: we shift)
var hist_loaded = false;
var hist_path_buf: [256]u8 = undefined;
var hist_path: ?[*:0]const u8 = null;

fn histAdd(line: []const u8) void {
    if (line.len == 0 or line.len >= 256) return;
    if (hist_n > 0 and std.mem.eql(u8, hist_store[hist_n - 1][0..hist_len[hist_n - 1]], line)) return;
    if (hist_n == hist_max) {
        var i: usize = 1;
        while (i < hist_max) : (i += 1) {
            hist_store[i - 1] = hist_store[i];
            hist_len[i - 1] = hist_len[i];
        }
        hist_n -= 1;
    }
    @memcpy(hist_store[hist_n][0..line.len], line);
    hist_len[hist_n] = line.len;
    hist_n += 1;
}

fn histLoad(home: ?[]const u8) void {
    hist_loaded = true;
    const h = home orelse return;
    hist_path = (std.fmt.bufPrintZ(&hist_path_buf, "{s}/.sh_history", .{h}) catch return).ptr;
    var b: [64 * 1024]u8 = undefined;
    const data = sys.readFile(hist_path.?, &b) orelse return;
    var it = std.mem.splitScalar(u8, data, '\n');
    while (it.next()) |l| histAdd(l);
}

fn histSave(line: []const u8) void {
    const p = hist_path orelse return;
    const fd = sys.open(p, .{ .ACCMODE = .WRONLY, .CREAT = true, .APPEND = true, .CLOEXEC = true }, 0o600) orelse return;
    defer _ = linux.close(fd);
    sys.writeAll(fd, line);
    sys.writeAll(fd, "\n");
}

fn isTty() bool {
    var t: linux.termios = undefined;
    return linux.tcgetattr(0, &t) == 0;
}

pub const Result = enum { line, eof, cancel };

/// Read one line into buf. `prompt` redraws the prompt. Falls back to plain reads when
/// stdin is not a terminal.
pub fn readLine(buf: []u8, out_len: *usize, home: ?[]const u8, prompt: *const fn () usize) Result {
    if (!hist_loaded) histLoad(home);
    if (!isTty()) return plain(buf, out_len);
    var old: linux.termios = undefined;
    _ = linux.tcgetattr(0, &old);
    var raw = old;
    raw.lflag.ICANON = false;
    raw.lflag.ECHO = false;
    raw.lflag.ISIG = false;
    raw.iflag.ICRNL = false;
    raw.iflag.IXON = false;
    raw.cc[@intFromEnum(linux.V.MIN)] = 1;
    raw.cc[@intFromEnum(linux.V.TIME)] = 0;
    _ = linux.tcsetattr(0, .NOW, &raw);
    defer _ = linux.tcsetattr(0, .NOW, &old);

    var len: usize = 0;
    var cur: usize = 0;
    var hpos: usize = hist_n; // hist_n = the line being edited
    var saved: [256]u8 = undefined;
    var saved_len: usize = 0;
    const plen = prompt();
    var ws: std.posix.winsize = undefined;
    var cols: usize = if (linux.ioctl(0, linux.T.IOCGWINSZ, @intFromPtr(&ws)) == 0 and ws.col > 0) ws.col else 80;
    var shown_cur: usize = 0; // cursor position (in chars after the prompt) on screen now
    while (true) {
        var ch: [1]u8 = undefined;
        const rc = linux.read(0, &ch, 1);
        if (!sys.ok(rc)) {
            if (sys.errno(rc) == .INTR) continue;
            return .eof;
        }
        if (rc == 0) return .eof;
        switch (ch[0]) {
            '\r', '\n' => {
                sys.out("\r\n");
                out_len.* = len;
                histAdd(buf[0..len]);
                if (len > 0 and len < 256) histSave(buf[0..len]);
                return .line;
            },
            3 => { // Ctrl-C
                sys.out("^C\r\n");
                return .cancel;
            },
            4 => if (len == 0) return .eof, // Ctrl-D
            1 => cur = 0, // Ctrl-A
            5 => cur = len, // Ctrl-E
            21 => { // Ctrl-U
                len = 0;
                cur = 0;
            },
            12 => sys.out("\x1b[H\x1b[2J"), // Ctrl-L
            127, 8 => if (cur > 0) { // Backspace
                std.mem.copyForwards(u8, buf[cur - 1 .. len - 1], buf[cur..len]);
                cur -= 1;
                len -= 1;
            },
            27 => { // escape sequences
                var s: [3]u8 = undefined;
                if (!sys.ok(linux.read(0, s[0..1], 1))) continue;
                if (s[0] != '[' and s[0] != 'O') continue;
                if (!sys.ok(linux.read(0, s[1..2], 1))) continue;
                switch (s[1]) {
                    'A', 'B' => { // Up / Down: history
                        if (hpos == hist_n) {
                            saved_len = @min(len, saved.len);
                            @memcpy(saved[0..saved_len], buf[0..saved_len]);
                        }
                        if (s[1] == 'A' and hpos > 0) hpos -= 1 else if (s[1] == 'B' and hpos < hist_n) hpos += 1 else continue;
                        const src = if (hpos == hist_n) saved[0..saved_len] else hist_store[hpos][0..hist_len[hpos]];
                        len = @min(src.len, buf.len);
                        @memcpy(buf[0..len], src[0..len]);
                        cur = len;
                    },
                    'C' => if (cur < len) {
                        cur += 1;
                    },
                    'D' => if (cur > 0) {
                        cur -= 1;
                    },
                    'H' => cur = 0,
                    'F' => cur = len,
                    '1', '7' => { // ESC[1~ / ESC[7~ = Home
                        _ = linux.read(0, s[2..3], 1);
                        cur = 0;
                    },
                    '4', '8' => { // End
                        _ = linux.read(0, s[2..3], 1);
                        cur = len;
                    },
                    '3' => { // ESC[3~ = Delete
                        _ = linux.read(0, s[2..3], 1);
                        if (cur < len) {
                            std.mem.copyForwards(u8, buf[cur .. len - 1], buf[cur + 1 .. len]);
                            len -= 1;
                        }
                    },
                    else => {},
                }
            },
            else => |b| {
                if (b < 32 or len + 1 >= buf.len) continue;
                std.mem.copyBackwards(u8, buf[cur + 1 .. len + 1], buf[cur..len]);
                buf[cur] = b;
                cur += 1;
                len += 1;
            },
        }
        // redraw: go to the prompt's first row, reprint, clear below, place the cursor
        // the terminal may have been resized since (a new window gets its real size
        // only after the shell started, and foot reflows), so use the current width
        if (linux.ioctl(0, linux.T.IOCGWINSZ, @intFromPtr(&ws)) == 0 and ws.col > 0) cols = ws.col;
        const up = (plen + shown_cur) / cols;
        if (up > 0) sys.print("\x1b[{d}A", .{up});
        sys.out("\r");
        _ = prompt();
        sys.out(buf[0..len]);
        if ((plen + len) % cols == 0 and len > 0) sys.out(" \r"); // force the pending wrap
        sys.out("\x1b[J");
        const end_row = (plen + len) / cols;
        const cur_row = (plen + cur) / cols;
        if (end_row > cur_row) sys.print("\x1b[{d}A", .{end_row - cur_row});
        sys.out("\r");
        const col = (plen + cur) % cols;
        if (col > 0) sys.print("\x1b[{d}C", .{col});
        shown_cur = cur;
    }
}

fn plain(buf: []u8, out_len: *usize) Result {
    var len: usize = 0;
    while (len < buf.len) {
        const rc = linux.read(0, buf[len..].ptr, 1);
        if (!sys.ok(rc)) {
            if (sys.errno(rc) == .INTR) return .cancel;
            break;
        }
        if (rc == 0) {
            if (len == 0) return .eof;
            break;
        }
        if (buf[len] == '\n') break;
        len += 1;
    }
    out_len.* = len;
    return .line;
}
