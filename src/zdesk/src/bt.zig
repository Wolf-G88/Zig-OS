//! Bluetooth panel: opened from the top-right drop-down or the Bluetooth icon.
//! On/off switch, a list of nearby and paired devices, click to pair + connect,
//! click a connected one to disconnect, "Forget" to remove a paired one.
//! Talks to BlueZ through `bluetoothctl`, run as a child process on the event loop.
const std = @import("std");
const m = @import("main.zig");
const c = m.c;
const gfx = m.gfx;

const panel_w = 360;
const head_h = 48;
const row = 40;
const max_rows = 8;
const foot_h = 44;

const State = enum { new, paired, connected };
const Dev = struct { mac: [17]u8 = undefined, name: [64]u8 = undefined, len: usize = 0, state: State = .new };

const Mode = enum { hidden, list, busy, done };
var mode: Mode = .hidden;
pub var widget: m.Widget = .{};
var devs: [24]Dev = undefined;
var n_devs: usize = 0;
var powered = true;
var searching = false;
var message: []const u8 = "";
var message_bad = false;
var sel: Dev = .{};
var hover_row: i32 = -1; // list row, 100 = switch, 101 = search again, 300+i = Forget on row i

const Job = enum { list, pair, connect, disconnect, forget, power };
var job: Job = .list;
var child_pid: std.posix.pid_t = 0;
var child_fd: std.posix.fd_t = -1;
var child_src: ?*c.struct_wl_event_source = null;
var out_buf: [16384]u8 = undefined;
var out_len: usize = 0;
var hide_timer: ?*c.struct_wl_event_source = null;

pub fn visible() bool {
    return mode != .hidden;
}

pub fn open() void {
    message = "";
    mode = .list;
    @import("hwctl.zig").wakeSound(); // headphones and speakers can only connect while sound runs
    search();
    draw();
}

fn search() void {
    if (child_src != null) return;
    searching = true;
    // look around for 8 s, then list what is paired, connected and nearby
    startJob(.list, "echo ==SHOW; bluetoothctl show; bluetoothctl --timeout 8 scan on > /dev/null; echo ==PAIRED; bluetoothctl devices Paired; echo ==CONN; bluetoothctl devices Connected; echo ==ALL; bluetoothctl devices");
}

pub fn close() void {
    if (mode == .hidden) return;
    mode = .hidden;
    widget.hide();
}

fn startJob(j: Job, cmd: []const u8) void {
    if (child_src != null) return; // one at a time
    const fds = std.posix.pipe2(.{ .CLOEXEC = true }) catch return;
    var store: [1024:0]u8 = undefined;
    const l = @min(cmd.len, store.len - 1);
    @memcpy(store[0..l], cmd[0..l]);
    store[l] = 0;
    const pid = std.posix.fork() catch {
        std.posix.close(fds[0]);
        std.posix.close(fds[1]);
        return;
    };
    if (pid == 0) {
        std.posix.dup2(fds[1], 1) catch {};
        const log = std.posix.openZ("/var/log/bluetooth-ui.log", .{ .ACCMODE = .WRONLY, .CREAT = true, .APPEND = true }, 0o644) catch 1;
        std.posix.dup2(log, 2) catch {};
        const args = [_:null]?[*:0]const u8{ "/bin/sh", "-c", &store, null };
        const env = [_:null]?[*:0]const u8{ "PATH=/bin:/sbin:/usr/bin:/usr/sbin", null };
        _ = std.posix.execveZ("/bin/sh", &args, &env) catch {};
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
    _ = c.wl_event_source_remove(child_src);
    child_src = null;
    std.posix.close(child_fd);
    _ = std.posix.waitpid(child_pid, 0);
    const out = out_buf[0..out_len];
    switch (job) {
        .list => parseList(out),
        .pair, .connect => {
            const ok = std.mem.indexOf(u8, out, "Connection successful") != null;
            if (ok) {
                finish(if (job == .pair) "Paired and connected" else "Connected", false);
            } else if (job == .pair and std.mem.indexOf(u8, out, "Pairing successful") != null) {
                finish("Paired", false);
            } else {
                finish("Failed. Is it in pairing mode?", true);
            }
        },
        .disconnect => finish("Disconnected", false),
        .forget => finish("Forgotten", false),
        .power => {
            searching = false;
            if (powered) search() else {
                n_devs = 0;
                mode = .list;
                draw();
            }
            m.drawStatus();
        },
    }
    return 0;
}

fn finish(msg: []const u8, bad: bool) void {
    message = msg;
    message_bad = bad;
    mode = .list;
    search(); // refresh states
    draw();
    m.drawStatus();
}

fn isMacLike(s: []const u8) bool {
    // BlueZ uses the address (with dashes) as the name of devices that sent none
    return s.len == 17 and s[2] == '-' and s[5] == '-';
}

fn findDev(mac: []const u8) ?*Dev {
    for (devs[0..n_devs]) |*d| if (std.mem.eql(u8, &d.mac, mac)) return d;
    return null;
}

fn parseList(out: []const u8) void {
    searching = false;
    n_devs = 0;
    var section: u8 = 0;
    var lines = std.mem.splitScalar(u8, out, '\n');
    while (lines.next()) |raw| {
        const l = std.mem.trim(u8, raw, " \r\t");
        if (std.mem.eql(u8, l, "==SHOW")) section = 'S' else if (std.mem.eql(u8, l, "==PAIRED")) section = 'P' else if (std.mem.eql(u8, l, "==CONN")) section = 'C' else if (std.mem.eql(u8, l, "==ALL")) section = 'A' else if (section == 'S') {
            if (std.mem.startsWith(u8, l, "Powered:")) powered = std.mem.indexOf(u8, l, "yes") != null;
        } else if (std.mem.startsWith(u8, l, "Device ") and l.len >= 7 + 17) {
            const mac = l[7 .. 7 + 17];
            const name = std.mem.trim(u8, l[7 + 17 ..], " ");
            if (findDev(mac)) |d| {
                if (section == 'C') d.state = .connected;
                continue;
            }
            if (section == 'A' and (name.len == 0 or isMacLike(name))) continue; // nameless strangers
            if (n_devs == devs.len) continue;
            var d = &devs[n_devs];
            @memcpy(&d.mac, mac);
            d.len = @min(name.len, d.name.len);
            @memcpy(d.name[0..d.len], name[0..d.len]);
            d.state = switch (section) {
                'P' => .paired,
                'C' => .connected,
                else => .new,
            };
            n_devs += 1;
        }
    }
    // connected first, then paired, then the rest
    std.mem.sort(Dev, devs[0..n_devs], {}, struct {
        fn lt(_: void, a: Dev, b: Dev) bool {
            return @intFromEnum(a.state) > @intFromEnum(b.state);
        }
    }.lt);
    if (mode == .list) draw();
}

fn act(d: Dev) void {
    sel = d;
    var b: [512]u8 = undefined;
    const mac = &d.mac;
    const cmd: []const u8 = switch (d.state) {
        .new => std.fmt.bufPrint(&b, "bluetoothctl --timeout 5 scan on > /dev/null; bluetoothctl --agent NoInputNoOutput --timeout 30 pair {s}; bluetoothctl trust {s}; bluetoothctl --timeout 15 connect {s}", .{ mac, mac, mac }) catch return,
        .paired => std.fmt.bufPrint(&b, "bluetoothctl --timeout 15 connect {s}", .{mac}) catch return,
        .connected => std.fmt.bufPrint(&b, "bluetoothctl disconnect {s}", .{mac}) catch return,
    };
    if (child_src != null) return;
    message = switch (d.state) {
        .new => "Pairing...",
        .paired => "Connecting...",
        .connected => "Disconnecting...",
    };
    message_bad = false;
    mode = .busy;
    startJob(switch (d.state) {
        .new => .pair,
        .paired => .connect,
        .connected => .disconnect,
    }, cmd);
    draw();
}

fn forget(d: Dev) void {
    if (child_src != null) return;
    sel = d;
    var b: [128]u8 = undefined;
    message = "Forgetting...";
    message_bad = false;
    mode = .busy;
    startJob(.forget, std.fmt.bufPrint(&b, "bluetoothctl remove {s}", .{&d.mac}) catch return);
    draw();
}

pub fn isOn() bool {
    return powered;
}

fn togglePower() void {
    if (child_src != null) return;
    powered = !powered;
    message = "";
    startJob(.power, if (powered) "bluetoothctl power on" else "bluetoothctl power off");
    draw();
}

// ------------------------------------------------------------------ drawing

fn panelX() i32 {
    return m.S.screen_w - panel_w - 10;
}
const panel_y = 8 + m.status_h + 6;

fn listRows() usize {
    return @min(n_devs, max_rows);
}

fn draw() void {
    if (mode == .hidden) return;
    const rows: i32 = @intCast(@max(listRows(), 1));
    const h: i32 = switch (mode) {
        .busy, .done => head_h + 70,
        else => head_h + 8 + rows * row + foot_h + (if (message.len > 0) @as(i32, 28) else 0),
    };
    const pb = m.newPixBuf(panel_w, h) catch return;
    const cv = &pb.canvas;
    cv.roundRect(0, 0, panel_w, h, 16, m.glass);
    const sf = &m.font.small;
    const ty = @divTrunc(head_h - sf.h, 2);
    sf.draw(cv, 20, ty, "Bluetooth", m.text_col);
    if (mode == .busy or mode == .done) {
        var nm = sel.name[0..sel.len];
        while (nm.len > 1 and sf.textWidth(nm) > panel_w - 40) nm = nm[0 .. nm.len - 1];
        sf.draw(cv, 20, head_h + 4, nm, m.text_col);
        sf.draw(cv, 20, head_h + 32, message, if (message_bad) gfx.rgba(255, 170, 160, 255) else m.dim_col);
        widget.show(m.S.ui_tree, pb, panelX(), panel_y);
        return;
    }
    // on/off switch
    const tx: i32 = panel_w - 64;
    const sy: i32 = @divTrunc(head_h - 22, 2);
    if (hover_row == 100) cv.roundRect(tx - 6, sy - 4, 56, 30, 14, gfx.rgba(255, 255, 255, 40));
    cv.roundRect(tx, sy, 44, 22, 11, if (powered) m.accent else gfx.rgba(90, 95, 110, 255));
    cv.disc(@floatFromInt(if (powered) tx + 33 else tx + 11), @floatFromInt(sy + 11), 8, m.text_col);
    cv.rect(16, head_h - 1, panel_w - 32, 1, gfx.rgba(255, 255, 255, 40));
    if (!powered) {
        sf.draw(cv, 20, head_h + 12, "Bluetooth is off", m.dim_col);
    } else if (n_devs == 0) {
        sf.draw(cv, 20, head_h + 12, if (searching) "Looking for devices..." else "No devices found", m.dim_col);
    }
    var i: usize = 0;
    while (powered and i < listRows()) : (i += 1) {
        const d = &devs[i];
        const ry: i32 = head_h + 8 + @as(i32, @intCast(i)) * row;
        if (d.state == .connected) cv.roundRect(8, ry, panel_w - 16, row, 10, m.glass_hi);
        if (hover_row == @as(i32, @intCast(i))) cv.roundRect(8, ry, panel_w - 16, row, 10, gfx.rgba(255, 255, 255, 45));
        const right: []const u8 = switch (d.state) {
            .connected => "Connected",
            .paired => "Forget",
            .new => "Pair",
        };
        const rw = sf.textWidth(right);
        var nm = d.name[0..d.len];
        while (nm.len > 1 and sf.textWidth(nm) > panel_w - 60 - rw) nm = nm[0 .. nm.len - 1];
        sf.draw(cv, 20, ry + @divTrunc(row - sf.h, 2), nm, m.text_col);
        if (d.state == .paired and hover_row == 300 + @as(i32, @intCast(i))) cv.roundRect(panel_w - 30 - rw, ry + 4, rw + 20, row - 8, 10, gfx.rgba(255, 140, 130, 60));
        sf.draw(cv, panel_w - 20 - rw, ry + @divTrunc(row - sf.h, 2), right, switch (d.state) {
            .connected => m.accent,
            .paired => gfx.rgba(255, 170, 160, 255),
            .new => m.dim_col,
        });
    }
    const fy = h - foot_h - (if (message.len > 0) @as(i32, 28) else 0);
    if (message.len > 0) sf.draw(cv, 20, h - 30, message, if (message_bad) gfx.rgba(255, 170, 160, 255) else m.accent);
    if (powered) {
        const fl = if (searching) "Searching..." else "Search again";
        if (hover_row == 101 and !searching) cv.roundRect(12, fy + 4, sf.textWidth(fl) + 16, foot_h - 8, 10, gfx.rgba(255, 255, 255, 40));
        sf.draw(cv, 20, fy + @divTrunc(foot_h - sf.h, 2), fl, if (searching) m.dim_col else m.accent);
    }
    widget.show(m.S.ui_tree, pb, panelX(), panel_y);
}

// ------------------------------------------------------------------ input

fn hitAt(x: f64, y: f64) i32 {
    if (!widget.hit(x, y) or mode != .list) return -1;
    const lx: i32 = @as(i32, @intFromFloat(x)) - widget.x;
    const ly: i32 = @as(i32, @intFromFloat(y)) - widget.y;
    if (ly < head_h) return if (lx > panel_w - 80) 100 else -1;
    const fy = widget.h - foot_h - (if (message.len > 0) @as(i32, 28) else 0);
    if (ly >= fy and ly < fy + foot_h) return if (lx < 170) 101 else -1;
    if (!powered) return -1;
    const r = @divFloor(ly - head_h - 8, row);
    if (r < 0 or r >= @as(i32, @intCast(listRows()))) return -1;
    if (devs[@intCast(r)].state == .paired and lx > panel_w - 100) return 300 + r;
    return r;
}

pub fn hover(x: f64, y: f64) void {
    const h = hitAt(x, y);
    if (h != hover_row) {
        hover_row = h;
        draw();
    }
}

pub fn click(x: f64, y: f64) bool {
    if (!widget.hit(x, y)) return false;
    const h = hitAt(x, y);
    if (h == 100) togglePower() else if (h == 101) {
        if (!searching) {
            message = "";
            search();
            draw();
        }
    } else if (h >= 300) forget(devs[@intCast(h - 300)]) else if (h >= 0) act(devs[@intCast(h)]);
    return true;
}
