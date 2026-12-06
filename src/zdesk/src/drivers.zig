//! Drivers panel: what hardware this PC has and whether it works. Devices whose driver
//! wants firmware that is not on the stick get a "Download" button that fetches it from
//! linux-firmware over the internet and restarts the driver. Click-only.
//! Talks to /usr/bin/zigos-drivers (list | fetch), run as a child on the event loop.
const std = @import("std");
const m = @import("main.zig");
const c = m.c;
const gfx = m.gfx;

const panel_w = 600;
const head_h = 56;
const row = 40;
const max_rows = 11;
const foot_h = 56;

const Status = enum { needs_files, no_driver, working };
const Dev = struct {
    kind: [24]u8 = undefined,
    kind_len: usize = 0,
    name: [80]u8 = undefined,
    name_len: usize = 0,
    driver: [32]u8 = undefined,
    driver_len: usize = 0,
    status: Status = .working,
    fn kindS(d: *const Dev) []const u8 {
        return d.kind[0..d.kind_len];
    }
    fn nameS(d: *const Dev) []const u8 {
        return d.name[0..d.name_len];
    }
    fn driverS(d: *const Dev) []const u8 {
        return d.driver[0..d.driver_len];
    }
};

const Mode = enum { hidden, list };
var mode: Mode = .hidden;
pub var widget: m.Widget = .{};
var devs: [40]Dev = undefined;
var n_devs: usize = 0;
var n_needs: usize = 0;
var is_online = false;
var loading = false;
var fetching = false;
var message: [160]u8 = undefined;
var message_len: usize = 0;
var message_bad = false;
var hover_row: i32 = -1; // 100 = main button, 101 = close

const Job = enum { list, fetch };
var job: Job = .list;
var child_pid: std.posix.pid_t = 0;
var child_fd: std.posix.fd_t = -1;
var child_src: ?*c.struct_wl_event_source = null;
var out_buf: [32768]u8 = undefined;
var out_len: usize = 0;

pub fn visible() bool {
    return mode != .hidden;
}

pub fn open() void {
    if (mode == .hidden) setMsg("", false);
    mode = .list;
    refresh();
    draw();
}

pub fn close() void {
    if (mode == .hidden) return;
    mode = .hidden;
    widget.hide();
}

fn setMsg(s: []const u8, bad: bool) void {
    const n = @min(s.len, message.len);
    @memcpy(message[0..n], s[0..n]);
    message_len = n;
    message_bad = bad;
}

fn refresh() void {
    if (child_src != null) return;
    loading = true;
    startJob(.list, "/usr/bin/zigos-drivers list");
}

fn startJob(j: Job, cmd: []const u8) void {
    if (child_src != null) return;
    const fds = std.posix.pipe2(.{ .CLOEXEC = true }) catch return;
    var store: [512:0]u8 = undefined;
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
        const log = std.posix.openZ("/var/log/drivers-ui.log", .{ .ACCMODE = .WRONLY, .CREAT = true, .APPEND = true }, 0o644) catch 1;
        std.posix.dup2(log, 2) catch {};
        const args = [_:null]?[*:0]const u8{ "/bin/sh", "-c", &store, null };
        var envb: [256:0]u8 = undefined;
        const fwu = std.posix.getenv("ZIGOS_FW_URL");
        const env_fw: ?[*:0]const u8 = if (fwu) |u| (std.fmt.bufPrintZ(&envb, "ZIGOS_FW_URL={s}", .{u}) catch null) else null;
        const env = [_:null]?[*:0]const u8{ "PATH=/bin:/sbin:/usr/bin:/usr/sbin", env_fw, null };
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
        if (job == .fetch) showProgress(out_buf[0..out_len]);
        return 0;
    }
    _ = c.wl_event_source_remove(child_src);
    child_src = null;
    std.posix.close(child_fd);
    _ = std.posix.waitpid(child_pid, 0);
    const out = out_buf[0..out_len];
    switch (job) {
        .list => parseList(out),
        .fetch => fetchDone(out),
    }
    return 0;
}

fn copyField(dst: []u8, src: []const u8) usize {
    const n = @min(dst.len, src.len);
    @memcpy(dst[0..n], src[0..n]);
    return n;
}

fn parseList(out: []const u8) void {
    loading = false;
    n_devs = 0;
    n_needs = 0;
    var lines = std.mem.splitScalar(u8, out, '\n');
    while (lines.next()) |l| {
        var f = std.mem.splitScalar(u8, l, '|');
        const tag = f.next() orelse continue;
        if (std.mem.eql(u8, tag, "online")) {
            is_online = std.mem.eql(u8, f.next() orelse "", "yes");
            continue;
        }
        if (!std.mem.eql(u8, tag, "dev") or n_devs == devs.len) continue;
        const kind = f.next() orelse continue;
        _ = f.next(); // bus
        _ = f.next(); // id
        const name = f.next() orelse continue;
        const drv = f.next() orelse continue;
        const st = f.next() orelse continue;
        var d = &devs[n_devs];
        d.* = .{};
        d.kind_len = copyField(&d.kind, kind);
        d.name_len = copyField(&d.name, name);
        d.driver_len = copyField(&d.driver, drv);
        d.status = if (std.mem.eql(u8, st, "needs-files")) .needs_files else if (std.mem.eql(u8, st, "no-driver")) .no_driver else .working;
        if (d.status == .needs_files) n_needs += 1;
        n_devs += 1;
    }
    // problems first, then by kind so Wi-Fi, graphics and sound sit together
    std.mem.sort(Dev, devs[0..n_devs], {}, struct {
        fn lt(_: void, a: Dev, b: Dev) bool {
            if (a.status != b.status) return @intFromEnum(a.status) < @intFromEnum(b.status);
            return std.mem.order(u8, a.kind[0..a.kind_len], b.kind[0..b.kind_len]) == .lt;
        }
    }.lt);
    if (mode == .list) draw();
}

fn showProgress(out: []const u8) void {
    // last "progress|i|n|file" line
    var last: []const u8 = "";
    var lines = std.mem.splitScalar(u8, out, '\n');
    while (lines.next()) |l| if (std.mem.startsWith(u8, l, "progress|")) {
        last = l;
    };
    if (last.len == 0) return;
    var f = std.mem.splitScalar(u8, last, '|');
    _ = f.next();
    const i = f.next() orelse return;
    const n = f.next() orelse return;
    var b: [160]u8 = undefined;
    setMsg(std.fmt.bufPrint(&b, "Downloading file {s} of {s}...", .{ i, n }) catch return, false);
    draw();
}

fn fetchDone(out: []const u8) void {
    fetching = false;
    var got: []const u8 = "0";
    var offline = false;
    var lines = std.mem.splitScalar(u8, out, '\n');
    while (lines.next()) |l| if (std.mem.startsWith(u8, l, "done|")) {
        var f = std.mem.splitScalar(u8, l, '|');
        _ = f.next();
        got = f.next() orelse "0";
        _ = f.next();
        offline = std.mem.eql(u8, f.next() orelse "", "offline");
    };
    var b: [160]u8 = undefined;
    if (offline) {
        setMsg("Could not reach the internet. Check Wi-Fi and try again.", true);
    } else if (std.mem.eql(u8, got, "0")) {
        setMsg("Nothing new was needed.", false);
    } else {
        setMsg(std.fmt.bufPrint(&b, "Downloaded {s} file(s) and restarted the drivers.", .{got}) catch "Done.", false);
    }
    // drivers take a moment to come back up
    _ = c.wl_event_source_timer_update(timer(), 2500);
    draw();
}

var refresh_timer: ?*c.struct_wl_event_source = null;
fn timer() ?*c.struct_wl_event_source {
    if (refresh_timer == null)
        refresh_timer = c.wl_event_loop_add_timer(c.wl_display_get_event_loop(m.S.display), onTimer, null);
    return refresh_timer;
}
fn onTimer(_: ?*anyopaque) callconv(.c) c_int {
    if (mode != .hidden) refresh();
    return 0;
}

fn download() void {
    if (child_src != null) return;
    if (!is_online) {
        setMsg("Connect to Wi-Fi or a network cable first (top-right corner).", true);
        draw();
        return;
    }
    fetching = true;
    setMsg("Looking for the files online...", false);
    startJob(.fetch, "/usr/bin/zigos-drivers fetch");
    draw();
}

// ------------------------------------------------------------------ drawing

fn panelH() i32 {
    const rows: i32 = @intCast(@max(@min(n_devs, max_rows), 1));
    return head_h + 34 + 8 + rows * row + 8 + foot_h + (if (message_len > 0) @as(i32, 30) else 0);
}
fn panelX() i32 {
    return @divTrunc(m.S.screen_w - panel_w, 2);
}
fn panelY() i32 {
    return @max(10, @divTrunc(m.S.screen_h - panelH(), 2) - 20);
}

const warn_col = gfx.rgba(255, 196, 120, 255);
const bad_col = gfx.rgba(255, 170, 160, 255);

fn mainButton() ?[]const u8 {
    if (fetching) return null;
    if (n_needs > 0) return "Download missing files";
    return "Check again";
}

fn draw() void {
    if (mode == .hidden) return;
    const h = panelH();
    const pb = m.newPixBuf(panel_w, h) catch return;
    const cv = &pb.canvas;
    cv.roundRect(0, 0, panel_w, h, 18, m.glass);
    const sf = &m.font.small;
    const bf = &m.font.big;
    bf.draw(cv, 24, @divTrunc(head_h - bf.h, 2) + 2, "Drivers", m.text_col);
    // close "x"
    const cx: i32 = panel_w - 44;
    if (hover_row == 101) cv.roundRect(cx - 4, 10, 36, 36, 12, gfx.rgba(255, 255, 255, 45));
    sf.draw(cv, cx + 9, @divTrunc(head_h - sf.h, 2), "x", m.text_col);
    // summary
    var sb: [160]u8 = undefined;
    const summary: []const u8 = if (loading and n_devs == 0) "Checking this computer's hardware..." else if (n_needs > 0)
        (std.fmt.bufPrint(&sb, "{d} device(s) need files from the internet to work fully.", .{n_needs}) catch "")
    else
        "All drivers are installed and running.";
    sf.draw(cv, 24, head_h + 4, summary, if (n_needs > 0) warn_col else m.dim_col);
    cv.rect(16, head_h + 34, panel_w - 32, 1, gfx.rgba(255, 255, 255, 40));
    var i: usize = 0;
    const top = head_h + 34 + 8;
    while (i < @min(n_devs, max_rows)) : (i += 1) {
        const d = &devs[i];
        const ry: i32 = top + @as(i32, @intCast(i)) * row;
        if (d.status == .needs_files) cv.roundRect(8, ry, panel_w - 16, row, 10, gfx.rgba(255, 196, 120, 30));
        const ty = ry + @divTrunc(row - sf.h, 2);
        sf.draw(cv, 24, ty, d.kindS(), m.dim_col);
        const right: []const u8 = switch (d.status) {
            .working => "Working",
            .needs_files => "Needs files",
            .no_driver => "No driver",
        };
        const rw = sf.textWidth(right);
        var nm = d.nameS();
        const name_x: i32 = 170;
        while (nm.len > 1 and sf.textWidth(nm) > panel_w - name_x - rw - 44) nm = nm[0 .. nm.len - 1];
        sf.draw(cv, name_x, ty, nm, m.text_col);
        sf.draw(cv, panel_w - 24 - rw, ty, right, switch (d.status) {
            .working => m.accent,
            .needs_files => warn_col,
            .no_driver => m.dim_col,
        });
    }
    const fy = h - foot_h - (if (message_len > 0) @as(i32, 30) else 0);
    if (message_len > 0) sf.draw(cv, 24, h - 34, message[0..message_len], if (message_bad) bad_col else m.accent);
    if (mainButton()) |label| {
        const bw = sf.textWidth(label) + 40;
        const bx = @divTrunc(panel_w - bw, 2);
        const primary = n_needs > 0;
        cv.roundRect(bx, fy + 8, bw, foot_h - 16, 14, if (primary) m.accent else gfx.rgba(255, 255, 255, if (hover_row == 100) 60 else 30));
        if (hover_row == 100 and primary) cv.roundRect(bx, fy + 8, bw, foot_h - 16, 14, gfx.rgba(255, 255, 255, 50));
        sf.draw(cv, bx + 20, fy + @divTrunc(foot_h - sf.h, 2), label, m.text_col);
    } else {
        sf.draw(cv, 24, fy + @divTrunc(foot_h - sf.h, 2), "Working...", m.dim_col);
    }
    widget.show(m.S.ui_tree, pb, panelX(), panelY());
}

// ------------------------------------------------------------------ input

fn hitAt(x: f64, y: f64) i32 {
    if (!widget.hit(x, y)) return -1;
    const lx: i32 = @as(i32, @intFromFloat(x)) - widget.x;
    const ly: i32 = @as(i32, @intFromFloat(y)) - widget.y;
    if (ly < head_h and lx > panel_w - 52) return 101;
    const fy = widget.h - foot_h - (if (message_len > 0) @as(i32, 30) else 0);
    if (ly >= fy and ly < fy + foot_h) {
        const label = mainButton() orelse return -1;
        const bw = m.font.small.textWidth(label) + 40;
        const bx = @divTrunc(panel_w - bw, 2);
        if (lx >= bx and lx < bx + bw) return 100;
    }
    return -1;
}

pub fn hover(x: f64, y: f64) void {
    if (mode == .hidden) return;
    const h = hitAt(x, y);
    if (h != hover_row) {
        hover_row = h;
        draw();
    }
}

pub fn click(x: f64, y: f64) bool {
    if (mode == .hidden or !widget.hit(x, y)) return false;
    const h = hitAt(x, y);
    if (h == 101) close() else if (h == 100) {
        if (n_needs > 0) download() else {
            setMsg("", false);
            refresh();
            draw();
        }
    }
    return true;
}
