//! Wi-Fi panel: opened from the top-right drop-down. Lists networks (via `wifi list`),
//! click one, type the password in a small box, Enter to connect (via `wifi connect`).
//! Runs the zigbox wifi tool as a child process and reads its output on the event loop,
//! so the desktop never blocks.
const std = @import("std");
const m = @import("main.zig");
const c = m.c;
const gfx = m.gfx;

const panel_w = 340;
const head_h = 48;
const row = 40;
const max_rows = 9;

const Net = struct { name: [96]u8 = undefined, len: usize = 0, level: i32 = 0, secure: bool = true, saved: bool = false };

const Mode = enum { hidden, scanning, list, password, connecting, done };

var mode: Mode = .hidden;
pub var widget: m.Widget = .{};
var nets: [32]Net = undefined;
var n_nets: usize = 0;
var connected: [96]u8 = undefined;
var connected_len: usize = 0;
var sel: Net = .{};
var pass: [64]u8 = undefined;
var pass_len: usize = 0;
var show_pass = false;
var message: []const u8 = "";
var message_bad = false;

// child process plumbing
const Job = enum { list, connect, join, report };
var job: Job = .list;
var child_pid: std.posix.pid_t = 0;
var child_fd: std.posix.fd_t = -1;
var child_src: ?*c.struct_wl_event_source = null;
var out_buf: [8192]u8 = undefined;
var out_len: usize = 0;
var last_code: u32 = 0;
var connect_waiting = false; // clicked while a scan was still running: connect when it ends
var hide_timer: ?*c.struct_wl_event_source = null;

pub fn visible() bool {
    return mode != .hidden;
}

/// True while the password box wants the keyboard.
pub fn wantsKeys() bool {
    return mode == .password;
}

var title: []const u8 = "Wi-Fi";

/// "Save report" from the menu: writes zigos-report.txt to the stick, shows the result here.
pub fn saveReport() void {
    title = "Report";
    mode = .connecting;
    message = "Saving report to the USB stick...";
    startJob(.report, &.{"report"});
    draw();
}

var refreshing = false;
var hover_row: i32 = -1; // list row, or 100 = Refresh, 200 = Cancel, 201 = Connect, 202 = Show

/// Opens with the last known list (and the connected network) right away;
/// a fresh scan runs in the background and updates it.
pub fn open() void {
    title = "Wi-Fi";
    message = "";
    mode = if (n_nets > 0) .list else .scanning;
    refreshing = true;
    startJob(.list, &.{ "wifi", "list" });
    draw();
}

pub fn hover(x: f64, y: f64) void {
    var h: i32 = -1;
    if (widget.hit(x, y) and (mode == .list or mode == .password)) {
        const lx: i32 = @as(i32, @intFromFloat(x)) - widget.x;
        const ly: i32 = @as(i32, @intFromFloat(y)) - widget.y;
        if (mode == .list) {
            if (ly < head_h) {
                if (lx > panel_w - 110) h = 100;
            } else {
                const r = @divFloor(ly - head_h - 8, row);
                if (r >= 0 and r < @as(i32, @intCast(listRows()))) h = r;
            }
        } else {
            if (ly >= widget.h - 52) h = if (lx < panel_w / 2) 200 else 201;
            if (ly >= head_h + 4 and ly < head_h + 48 and lx > panel_w - 90) h = 202;
        }
    }
    if (h != hover_row) {
        hover_row = h;
        draw();
    }
}

pub fn close() void {
    if (mode == .hidden) return;
    mode = .hidden;
    @memset(&pass, 0);
    pass_len = 0;
    widget.hide();
}

fn startJob(j: Job, argv: []const []const u8) void {
    if (child_src != null) return; // one at a time
    const fds = std.posix.pipe2(.{ .CLOEXEC = true }) catch return;
    var args: [6:null]?[*:0]const u8 = .{null} ** 6;
    var store: [6][128:0]u8 = undefined;
    for (argv, 0..) |a, i| {
        const l = @min(a.len, 127);
        @memcpy(store[i][0..l], a[0..l]);
        store[i][l] = 0;
        args[i] = &store[i];
    }
    const pid = std.posix.fork() catch {
        std.posix.close(fds[0]);
        std.posix.close(fds[1]);
        return;
    };
    if (pid == 0) {
        std.posix.dup2(fds[1], 1) catch {};
        const log = std.posix.openZ("/var/log/wifi.log", .{ .ACCMODE = .WRONLY, .CREAT = true, .APPEND = true }, 0o644) catch 1;
        std.posix.dup2(log, 2) catch {};
        const env = [_:null]?[*:0]const u8{ "PATH=/bin:/sbin:/usr/bin:/usr/sbin", null };
        _ = std.posix.execveZ("/bin/zigbox", &args, &env) catch {};
        std.posix.exit(127);
    }
    std.posix.close(fds[1]);
    job = j;
    child_pid = pid;
    child_fd = fds[0];
    out_len = 0;
    child_src = c.wl_event_loop_add_fd(c.wl_display_get_event_loop(m.S.display), child_fd, c.WL_EVENT_READABLE, onChild, null);
}

fn onChild(fd: c_int, _: u32, _: ?*anyopaque) callconv(.c) c_int {
    const n = std.posix.read(fd, out_buf[out_len..]) catch 0;
    if (n > 0 and out_len + n < out_buf.len) {
        out_len += n;
        return 0;
    }
    // EOF: collect the exit status and act on the output
    _ = c.wl_event_source_remove(child_src);
    child_src = null;
    std.posix.close(child_fd);
    const res = std.posix.waitpid(child_pid, 0);
    const code: u32 = if (std.posix.W.IFEXITED(res.status)) std.posix.W.EXITSTATUS(res.status) else 255;
    const ok = code == 0;
    last_code = code;
    switch (job) {
        .list => parseList(),
        .connect => connectDone(ok),
        .join => {
            // the saved password no longer works: ask for it
            if (!ok and last_code != 2) sel.saved = false;
            connectDone(ok);
        },
        .report => {
            mode = .done;
            title = "Report";
            message = if (ok) "Saved zigos-report.txt to the USB stick" else "No USB stick found to save to";
            message_bad = !ok;
            draw();
            if (hide_timer == null) hide_timer = c.wl_event_loop_add_timer(c.wl_display_get_event_loop(m.S.display), onHide, null);
            _ = c.wl_event_source_timer_update(hide_timer, 4000);
        },
    }
    if (connect_waiting) {
        connect_waiting = false;
        if (mode == .connecting) connectSel();
    }
    return 0;
}

fn parseList() void {
    refreshing = false;
    n_nets = 0;
    connected_len = 0;
    var known: [16][]const u8 = undefined; // names with a saved password (they point into out_buf)
    var n_known: usize = 0;
    var lines = std.mem.splitScalar(u8, out_buf[0..out_len], '\n');
    while (lines.next()) |l| {
        var f = std.mem.splitScalar(u8, l, '\t');
        const a = f.next() orelse continue;
        const b = f.next() orelse continue;
        if (std.mem.eql(u8, a, "connected")) {
            connected_len = @min(b.len, connected.len);
            @memcpy(connected[0..connected_len], b[0..connected_len]);
            continue;
        }
        if (std.mem.eql(u8, a, "saved")) {
            if (n_known < known.len) {
                known[n_known] = b;
                n_known += 1;
            }
            continue;
        }
        const name = f.next() orelse continue;
        if (n_nets == nets.len or name.len == 0) continue;
        var e = &nets[n_nets];
        e.len = @min(name.len, e.name.len);
        @memcpy(e.name[0..e.len], name[0..e.len]);
        e.level = std.fmt.parseInt(i32, a, 10) catch -90;
        e.secure = !std.mem.eql(u8, b, "open");
        e.saved = false;
        for (known[0..n_known]) |k| {
            if (std.mem.eql(u8, k, name)) e.saved = true;
        }
        n_nets += 1;
    }
    for (nets[0..n_nets], 0..) |e, k| {
        if (k > 0 and connected_len == e.len and std.mem.eql(u8, connected[0..connected_len], e.name[0..e.len])) {
            std.mem.copyBackwards(Net, nets[1 .. k + 1], nets[0..k]);
            nets[0] = e;
            break;
        }
    }
    if (mode == .scanning or mode == .list) {
        mode = .list;
        message = if (n_nets == 0) "No networks found yet. Tap Refresh." else "";
        draw();
    }
}

fn connectDone(ok: bool) void {
    @memset(&pass, 0);
    pass_len = 0;
    if (ok) {
        mode = .done;
        title = "Wi-Fi";
        message = "Connected";
        message_bad = false;
        connected_len = sel.len;
        @memcpy(connected[0..sel.len], sel.name[0..sel.len]);
        draw();
        m.drawStatus();
        if (hide_timer == null) hide_timer = c.wl_event_loop_add_timer(c.wl_display_get_event_loop(m.S.display), onHide, null);
        _ = c.wl_event_source_timer_update(hide_timer, 1500);
    } else {
        mode = if (sel.secure and !sel.saved) .password else .list;
        message = if (last_code == 2) "Joined, but the router gave no address." else if (sel.secure) "Wrong password? Please try again." else "Could not connect to this network.";
        message_bad = true;
        draw();
    }
}

fn onHide(_: ?*anyopaque) callconv(.c) c_int {
    if (mode == .done) close();
    return 0;
}

fn connectSel() void {
    mode = .connecting;
    message = "";
    message_bad = false;
    const name = sel.name[0..sel.len];
    if (child_src != null) {
        connect_waiting = true;
    } else if (sel.saved) {
        startJob(.join, &.{ "wifi", "join", name });
    } else if (sel.secure) {
        startJob(.connect, &.{ "wifi", "connect", name, pass[0..pass_len] });
    } else {
        startJob(.connect, &.{ "wifi", "connect", name });
    }
    draw();
}

// ------------------------------------------------------------------ drawing

fn bars(cv: *gfx.Canvas, x: i32, y: i32, level: i32, col: gfx.Color) void {
    const strength: i32 = if (level >= -55) 4 else if (level >= -65) 3 else if (level >= -75) 2 else 1;
    var i: i32 = 0;
    while (i < 4) : (i += 1) {
        const h = 5 + i * 4;
        cv.roundRect(x + i * 6, y + 18 - h, 4, h, 1, if (i < strength) col else m.dim_dark);
    }
}

fn lock(cv: *gfx.Canvas, x: i32, y: i32, col: gfx.Color) void {
    const fx: f32 = @floatFromInt(x);
    const fy: f32 = @floatFromInt(y);
    cv.arc(fx + 6, fy + 7, 3, 4.6, std.math.pi / 2.0, col);
    cv.roundRect(x, y + 6, 12, 10, 2, col);
}

fn button(cv: *gfx.Canvas, x: i32, y: i32, w: i32, label: []const u8, primary: bool) void {
    cv.roundRect(x, y, w, 36, 18, if (primary) m.accent else m.glass_hi);
    const tw = m.font.small.textWidth(label);
    m.font.small.draw(cv, x + @divTrunc(w - tw, 2), y + @divTrunc(36 - m.font.small.h, 2), label, if (primary) gfx.rgba(10, 20, 40, 255) else m.text_col);
}

fn panelX() i32 {
    return m.S.screen_w - panel_w - 10;
}
const panel_y = 8 + m.status_h + 6;

fn listRows() usize {
    return @min(n_nets, max_rows);
}

fn draw() void {
    const h: i32 = switch (mode) {
        .hidden => return,
        .scanning, .connecting, .done => head_h + 70,
        .list => head_h + @as(i32, @intCast(@max(listRows(), 1))) * row + 16 + (if (message.len > 0 and n_nets > 0) @as(i32, 30) else 0),
        .password => head_h + 170,
    };
    const pb = m.newPixBuf(panel_w, h) catch return;
    const cv = &pb.canvas;
    cv.roundRect(0, 0, panel_w, h, 16, m.glass);
    const sf = &m.font.small;
    const ty = @divTrunc(head_h - sf.h, 2);
    switch (mode) {
        .hidden => {},
        .scanning => {
            sf.draw(cv, 20, ty, "Wi-Fi", m.text_col);
            sf.draw(cv, 20, head_h + 14, "Looking for networks...", m.dim_col);
        },
        .list => {
            sf.draw(cv, 20, ty, "Wi-Fi", m.text_col);
            const rl = if (refreshing) "Searching..." else "Refresh";
            if (hover_row == 100 and !refreshing) cv.roundRect(panel_w - 30 - sf.textWidth(rl), 8, sf.textWidth(rl) + 20, head_h - 16, 10, gfx.rgba(255, 255, 255, 40));
            sf.draw(cv, panel_w - 20 - sf.textWidth(rl), ty, rl, if (refreshing) m.dim_col else m.accent);
            cv.rect(16, head_h - 1, panel_w - 32, 1, gfx.rgba(255, 255, 255, 40));
            if (n_nets == 0) sf.draw(cv, 20, head_h + 12, message, m.dim_col);
            var i: usize = 0;
            while (i < listRows()) : (i += 1) {
                const e = &nets[i];
                const ry: i32 = head_h + 8 + @as(i32, @intCast(i)) * row;
                const is_conn = connected_len == e.len and std.mem.eql(u8, connected[0..connected_len], e.name[0..e.len]);
                if (is_conn) cv.roundRect(8, ry, panel_w - 16, row, 10, m.glass_hi);
                if (hover_row == @as(i32, @intCast(i))) cv.roundRect(8, ry, panel_w - 16, row, 10, gfx.rgba(255, 255, 255, 45));
                bars(cv, 20, ry + 10, e.level, m.text_col);
                var nm = e.name[0..e.len];
                while (nm.len > 1 and sf.textWidth(nm) > panel_w - 150) nm = nm[0 .. nm.len - 1];
                sf.draw(cv, 56, ry + @divTrunc(row - sf.h, 2), nm, m.text_col);
                if (is_conn) sf.draw(cv, panel_w - 20 - sf.textWidth("Connected"), ry + @divTrunc(row - sf.h, 2), "Connected", m.accent) else if (e.secure) lock(cv, panel_w - 34, ry + 11, m.dim_col);
            }
            if (message.len > 0 and n_nets > 0) sf.draw(cv, 20, h - 34, message, gfx.rgba(255, 170, 160, 255));
        },
        .password => {
            sf.draw(cv, 20, ty, "Password for", m.dim_col);
            var nm = sel.name[0..sel.len];
            while (nm.len > 1 and sf.textWidth(nm) > panel_w - 40 - sf.textWidth("Password for ")) nm = nm[0 .. nm.len - 1];
            sf.draw(cv, 20 + sf.textWidth("Password for "), ty, nm, m.text_col);
            // field
            const fy = head_h + 4;
            cv.roundRect(16, fy, panel_w - 32, 44, 12, gfx.rgba(255, 255, 255, 235));
            var shown: [64 * 3]u8 = undefined;
            var txt: []const u8 = pass[0..pass_len];
            if (!show_pass) {
                var k: usize = 0;
                while (k < pass_len) : (k += 1) shown[k] = '*';
                txt = shown[0..pass_len];
            }
            while (txt.len > 0 and sf.textWidth(txt) > panel_w - 110) txt = txt[1..];
            const tx = 28;
            sf.draw(cv, tx, fy + @divTrunc(44 - sf.h, 2), txt, gfx.rgba(20, 22, 30, 255));
            cv.rect(tx + sf.textWidth(txt) + 1, fy + 10, 2, 24, gfx.rgba(40, 90, 200, 255)); // caret
            const sh = if (show_pass) "Hide" else "Show";
            sf.draw(cv, panel_w - 30 - sf.textWidth(sh), fy + @divTrunc(44 - sf.h, 2), sh, gfx.rgba(40, 90, 200, 255));
            if (message.len > 0) sf.draw(cv, 20, fy + 54, message, gfx.rgba(255, 170, 160, 255)) else sf.draw(cv, 20, fy + 54, "Type the password, then press Enter", m.dim_col);
            button(cv, 16, h - 52, 140, "Cancel", false);
            button(cv, panel_w - 16 - 140, h - 52, 140, "Connect", true);
            if (hover_row == 200) cv.roundRect(16, h - 52, 140, 36, 18, gfx.rgba(255, 255, 255, 40));
            if (hover_row == 201) cv.roundRect(panel_w - 16 - 140, h - 52, 140, 36, 18, gfx.rgba(255, 255, 255, 60));
        },
        .connecting => {
            sf.draw(cv, 20, ty, title, m.text_col);
            sf.draw(cv, 20, head_h + 14, if (message.len > 0) message else "Connecting...", m.dim_col);
        },
        .done => {
            sf.draw(cv, 20, ty, title, m.text_col);
            sf.draw(cv, 20, head_h + 14, message, if (message_bad) gfx.rgba(255, 170, 160, 255) else m.accent);
        },
    }
    widget.show(m.S.ui_tree, pb, panelX(), panel_y);
}

// ------------------------------------------------------------------ input

pub fn click(x: f64, y: f64) bool {
    if (!widget.hit(x, y)) return false;
    const lx: i32 = @as(i32, @intFromFloat(x)) - widget.x;
    const ly: i32 = @as(i32, @intFromFloat(y)) - widget.y;
    switch (mode) {
        .list => {
            if (ly < head_h) {
                if (lx > panel_w - 110 and !refreshing) open(); // Refresh
                return true;
            }
            const i_signed = @divFloor(ly - head_h - 8, row);
            if (i_signed < 0) return true;
            const i: usize = @intCast(i_signed);
            if (i >= listRows()) return true;
            sel = nets[i];
            message = "";
            if (sel.secure and !sel.saved) {
                mode = .password;
                pass_len = 0;
                show_pass = false;
                draw();
            } else connectSel();
        },
        .password => {
            const fy = head_h + 4;
            if (ly >= fy and ly < fy + 44 and lx > panel_w - 90) {
                show_pass = !show_pass;
                draw();
            } else if (ly >= widget.h - 52) {
                if (lx < panel_w / 2) {
                    mode = .list;
                    message = "";
                    @memset(&pass, 0);
                    pass_len = 0;
                    draw();
                } else if (pass_len > 0) connectSel();
            }
        },
        else => {},
    }
    return true;
}

/// Key press while the password box is open. Returns true (always eats the key).
pub fn key(kb: *c.struct_wlr_keyboard, keycode: u32, sym: c.xkb_keysym_t) bool {
    switch (sym) {
        c.XKB_KEY_Return, c.XKB_KEY_KP_Enter => if (pass_len > 0) connectSel(),
        c.XKB_KEY_Escape => {
            mode = .list;
            message = "";
            pass_len = 0;
            draw();
        },
        c.XKB_KEY_BackSpace => {
            if (pass_len > 0) {
                pass_len -= 1;
                while (pass_len > 0 and (pass[pass_len] & 0xC0) == 0x80) pass_len -= 1; // whole UTF-8 char
                draw();
            }
        },
        else => {
            var u: [8]u8 = undefined;
            const n = c.xkb_state_key_get_utf8(kb.xkb_state, keycode + 8, &u, u.len);
            if (n > 0 and u[0] >= 0x20 and u[0] != 0x7f and pass_len + @as(usize, @intCast(n)) < pass.len) {
                @memcpy(pass[pass_len .. pass_len + @as(usize, @intCast(n))], u[0..@intCast(n)]);
                pass_len += @intCast(n);
                message = "";
                draw();
            }
        },
    }
    return true;
}
