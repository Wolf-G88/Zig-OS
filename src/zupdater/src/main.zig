//! zupdater: installs Zig OS updates with clicks only.
//!   zupdater FILE.zpatch   install a small update / add-on (double-click in Files)
//!   zupdater --stick       repair or update the installed Zig OS from this USB stick
//!   zupdater --online      download and install the newest Zig OS release
//!   zupdater --online --repair   download the newest release and reinstall it, even if it is
//!                          the version already installed (repairs a damaged system)
//! Files, accounts, passwords, saved Wi-Fi, settings, Firefox sign-ins and add-ons are kept.
//! Runs as admin: started by a normal account it asks through zoo first.
const std = @import("std");

const W = anyopaque;
extern fn gtk_init(argc: ?*c_int, argv: ?*?[*]?[*:0]u8) void;
extern fn g_set_prgname(name: [*:0]const u8) void;
extern fn gtk_css_provider_new() *anyopaque;
extern fn gtk_css_provider_load_from_data(p: *anyopaque, d: [*:0]const u8, len: isize, err: ?*anyopaque) c_int;
extern fn gdk_screen_get_default() *anyopaque;
extern fn gtk_style_context_add_provider_for_screen(s: *anyopaque, p: *anyopaque, prio: c_uint) void;
extern fn gtk_window_new(t: c_int) *W;
extern fn gtk_window_set_title(w: *W, t: [*:0]const u8) void;
extern fn gtk_window_set_default_size(w: *W, wd: c_int, h: c_int) void;
extern fn gtk_window_set_position(w: *W, p: c_int) void;
extern fn gtk_window_set_icon_name(w: *W, n: [*:0]const u8) void;
extern fn g_signal_connect_data(inst: *anyopaque, sig: [*:0]const u8, cb: *const anyopaque, data: ?*anyopaque, destroy: ?*const anyopaque, flags: c_int) c_ulong;
extern fn gtk_container_set_border_width(c: *W, w: c_uint) void;
extern fn gtk_container_add(c: *W, w: *W) void;
extern fn gtk_box_new(o: c_int, sp: c_int) *W;
extern fn gtk_box_pack_start(b: *W, c: *W, expand: c_int, fill: c_int, pad: c_uint) void;
extern fn gtk_box_pack_end(b: *W, c: *W, expand: c_int, fill: c_int, pad: c_uint) void;
extern fn gtk_label_new(t: ?[*:0]const u8) *W;
extern fn gtk_label_set_text(l: *W, t: [*:0]const u8) void;
extern fn gtk_label_set_xalign(l: *W, x: f32) void;
extern fn gtk_label_set_line_wrap(l: *W, w: c_int) void;
extern fn gtk_label_set_selectable(l: *W, s: c_int) void;
extern fn gtk_widget_get_style_context(w: *W) *anyopaque;
extern fn gtk_style_context_add_class(c: *anyopaque, n: [*:0]const u8) void;
extern fn gtk_style_context_remove_class(c: *anyopaque, n: [*:0]const u8) void;
extern fn gtk_progress_bar_new() *W;
extern fn gtk_progress_bar_pulse(p: *W) void;
extern fn gtk_progress_bar_set_pulse_step(p: *W, f: f64) void;
extern fn gtk_progress_bar_set_fraction(p: *W, f: f64) void;
extern fn gtk_text_view_new() *W;
extern fn gtk_text_view_set_editable(v: *W, e: c_int) void;
extern fn gtk_text_view_set_cursor_visible(v: *W, e: c_int) void;
extern fn gtk_text_view_set_wrap_mode(v: *W, m: c_int) void;
extern fn gtk_text_view_get_buffer(v: *W) *anyopaque;
extern fn gtk_text_view_scroll_mark_onscreen(v: *W, m: *anyopaque) void;
extern fn gtk_text_buffer_get_end_iter(b: *anyopaque, it: *TextIter) void;
extern fn gtk_text_buffer_insert(b: *anyopaque, it: *TextIter, t: [*]const u8, len: c_int) void;
extern fn gtk_text_buffer_get_insert(b: *anyopaque) *anyopaque;
extern fn gtk_text_buffer_place_cursor(b: *anyopaque, it: *const TextIter) void;
extern fn gtk_scrolled_window_new(h: ?*anyopaque, v: ?*anyopaque) *W;
extern fn gtk_widget_set_size_request(w: *W, wd: c_int, h: c_int) void;
extern fn gtk_expander_new(l: [*:0]const u8) *W;
extern fn gtk_expander_set_expanded(e: *W, x: c_int) void;
extern fn gtk_button_new_with_label(l: [*:0]const u8) *W;
extern fn gtk_button_set_label(b: *W, l: [*:0]const u8) void;
extern fn gtk_widget_set_sensitive(w: *W, s: c_int) void;
extern fn gtk_widget_show_all(w: *W) void;
extern fn gtk_widget_show(w: *W) void;
extern fn gtk_widget_hide(w: *W) void;
extern fn gtk_widget_grab_focus(w: *W) void;
extern fn gtk_main() void;
extern fn gtk_main_quit() void;
extern fn g_timeout_add(ms: c_uint, f: *const anyopaque, d: ?*anyopaque) c_uint;
extern fn g_idle_add(f: *const anyopaque, d: ?*anyopaque) c_uint;
extern fn g_filename_from_uri(uri: [*:0]const u8, host: ?*anyopaque, err: ?*anyopaque) ?[*:0]u8;

const TextIter = extern struct { d: [80]u8 align(8) };
const linux = std.os.linux;
const alloc = std.heap.c_allocator;

const Mode = enum { patch, stick, online, online_repair };
var mode: Mode = .patch;
var patch_path: [:0]const u8 = "";

var window: *W = undefined;
var title_l: *W = undefined;
var text_l: *W = undefined;
var status_l: *W = undefined;
var bar: *W = undefined;
var go_btn: *W = undefined;
var close_btn: *W = undefined;
var expander: *W = undefined;
var log_view: *W = undefined;
var log_buf: *anyopaque = undefined;

const State = enum { ready, running, done, failed };
var state: State = .ready;
var lock_fd: i32 = -1;

fn cb(f: anytype) *const anyopaque {
    return @ptrCast(&f);
}

const css =
    \\window { background: #f6f4fa; }
    \\label.title { font-size: 17px; font-weight: bold; }
    \\label.ok { color: #1f7a3a; font-weight: bold; }
    \\label.bad { color: #b3261e; font-weight: bold; }
    \\button.go { background: #6b4fd8; color: white; font-weight: bold; padding: 8px 22px; border-radius: 8px; border: none; }
    \\button.go:hover { background: #5a3fc6; }
    \\textview, textview text { font-family: monospace; font-size: 11px; }
;

// ------------------------------------------------------------------ log from the worker thread

var log_mutex: std.Thread.Mutex = .{};
var log_pending: std.ArrayList(u8) = .empty;
var finish_code: ?u8 = null;
var last_line: [200]u8 = undefined;
var last_line_len: usize = 0;

fn appendLog(t: []const u8) void {
    log_mutex.lock();
    defer log_mutex.unlock();
    log_pending.appendSlice(alloc, t) catch {};
}

/// Strip terminal colour codes and carriage-return progress lines.
fn cleanInto(dst: *std.ArrayList(u8), src: []const u8) void {
    var i: usize = 0;
    while (i < src.len) : (i += 1) {
        const ch = src[i];
        if (ch == 0x1b) {
            while (i < src.len and !std.ascii.isAlphabetic(src[i])) i += 1;
            continue;
        }
        if (ch == '\r') {
            // keep only the last state of a progress line
            if (std.mem.lastIndexOfScalar(u8, dst.items, '\n')) |nl| dst.shrinkRetainingCapacity(nl + 1) else dst.clearRetainingCapacity();
            continue;
        }
        dst.append(alloc, ch) catch {};
    }
}

fn onTick(_: ?*anyopaque) callconv(.c) c_int {
    var chunk: std.ArrayList(u8) = .empty;
    defer chunk.deinit(alloc);
    var code: ?u8 = null;
    {
        log_mutex.lock();
        defer log_mutex.unlock();
        cleanInto(&chunk, log_pending.items);
        log_pending.clearRetainingCapacity();
        code = finish_code;
    }
    if (chunk.items.len > 0) {
        var it: TextIter = undefined;
        gtk_text_buffer_get_end_iter(log_buf, &it);
        gtk_text_buffer_insert(log_buf, &it, chunk.items.ptr, @intCast(chunk.items.len));
        gtk_text_buffer_get_end_iter(log_buf, &it);
        gtk_text_buffer_place_cursor(log_buf, &it);
        gtk_text_view_scroll_mark_onscreen(log_view, gtk_text_buffer_get_insert(log_buf));
        // the newest non-empty line as the status under the bar
        var lines = std.mem.splitBackwardsScalar(u8, std.mem.trimRight(u8, chunk.items, "\n "), '\n');
        if (lines.next()) |l| {
            const t = std.mem.trim(u8, l, " ");
            if (t.len > 0) {
                const n = @min(t.len, last_line.len - 1);
                @memcpy(last_line[0..n], t[0..n]);
                last_line[n] = 0;
                last_line_len = n;
                gtk_label_set_text(status_l, @ptrCast(&last_line));
            }
        }
    }
    if (state == .running) {
        if (code) |c| {
            finished(c == 0);
            return 0;
        }
        gtk_progress_bar_pulse(bar);
        return 1;
    }
    return 0;
}

// ------------------------------------------------------------------ running the steps

fn runChild(argv: []const ?[*:0]const u8, input: []const u8, env_extra: ?[*:0]const u8) u8 {
    var out_pipe: [2]i32 = undefined;
    var in_pipe: [2]i32 = undefined;
    if (linux.pipe2(&out_pipe, .{ .CLOEXEC = true }) != 0) return 1;
    if (linux.pipe2(&in_pipe, .{ .CLOEXEC = true }) != 0) return 1;
    const pid = std.posix.fork() catch return 1;
    if (pid == 0) {
        _ = linux.dup2(in_pipe[0], 0);
        _ = linux.dup2(out_pipe[1], 1);
        _ = linux.dup2(out_pipe[1], 2);
        _ = linux.setpgid(0, 0);
        var envs: [64:null]?[*:0]const u8 = .{null} ** 64;
        var n: usize = 0;
        for (std.os.environ) |e| {
            if (n >= 60) break;
            const s = std.mem.span(e);
            if (std.mem.startsWith(u8, s, "PATH=")) continue;
            envs[n] = e;
            n += 1;
        }
        envs[n] = "PATH=/usr/local/bin:/bin:/sbin:/usr/bin:/usr/sbin";
        n += 1;
        if (env_extra) |x| {
            envs[n] = x;
            n += 1;
        }
        var av: [16:null]?[*:0]const u8 = .{null} ** 16;
        for (argv, 0..) |a, k| av[k] = a;
        _ = linux.execve(av[0].?, &av, &envs);
        linux.exit(127);
    }
    _ = linux.close(out_pipe[1]);
    _ = linux.close(in_pipe[0]);
    if (input.len > 0) _ = linux.write(in_pipe[1], input.ptr, input.len);
    _ = linux.close(in_pipe[1]);
    var b: [4096]u8 = undefined;
    while (true) {
        const rc = linux.read(out_pipe[0], &b, b.len);
        if (linux.E.init(rc) == .INTR) continue;
        if (linux.E.init(rc) != .SUCCESS or rc == 0) break;
        appendLog(b[0..rc]);
    }
    _ = linux.close(out_pipe[0]);
    const r = std.posix.waitpid(pid, 0);
    if (std.posix.W.IFEXITED(r.status)) return std.posix.W.EXITSTATUS(r.status);
    return 1;
}

fn exists(p: [*:0]const u8) bool {
    return linux.access(p, 0) == 0;
}

fn installPatch() u8 {
    const mnt = "/mnt";
    _ = linux.umount2(mnt, 0);
    appendLog("Opening the update file...\n");
    if (runChild(&.{ "/usr/bin/mount", "-t", "squashfs", "-o", "loop,ro", patch_path.ptr, mnt }, "", null) != 0) {
        appendLog("This file is not a Zig OS update, or it is damaged (it could not be opened).\n");
        return 1;
    }
    defer {
        _ = linux.umount2(mnt, 0);
    }
    if (!exists(mnt ++ "/install.sh")) {
        appendLog("This file is not a Zig OS update (it has no install.sh).\n");
        return 1;
    }
    // patches that update the system itself run the keep-your-files updater; answer it
    const rc = runChild(&.{ "/bin/sh", mnt ++ "/install.sh" }, "UPDATE\nUPDATE\n", "ZIGOS_CONFIRMED=1");
    linux.sync();
    return rc;
}

fn worker() void {
    const rc: u8 = switch (mode) {
        .patch => installPatch(),
        .stick => runChild(&.{ "/usr/sbin/zigos-install", "--update" }, "", "ZIGOS_CONFIRMED=1"),
        .online => runChild(&.{ "/usr/bin/zigos-update", "install" }, "", null),
        .online_repair => runChild(&.{ "/usr/bin/zigos-update", "install", "--repair" }, "", null),
    };
    linux.sync();
    log_mutex.lock();
    finish_code = rc;
    log_mutex.unlock();
}

fn finished(ok: bool) void {
    state = if (ok) .done else .failed;
    gtk_progress_bar_set_fraction(bar, if (ok) 1.0 else 0.0);
    const sc = gtk_widget_get_style_context(status_l);
    gtk_style_context_add_class(sc, if (ok) "ok" else "bad");
    if (ok) {
        gtk_label_set_text(status_l, if (mode == .patch) "Done. Restart the computer to use it." else "Done. Zig OS is updated; restart to use it.");
        gtk_button_set_label(go_btn, "Restart now");
        gtk_widget_set_sensitive(go_btn, 1);
        gtk_widget_show(go_btn);
    } else {
        gtk_label_set_text(status_l, "It did not finish. Nothing you saved was touched. See Details below.");
        gtk_expander_set_expanded(expander, 1);
        gtk_widget_hide(go_btn);
    }
    gtk_button_set_label(close_btn, "Close");
    gtk_widget_set_sensitive(close_btn, 1);
}

fn onGo(_: *W, _: ?*anyopaque) callconv(.c) void {
    switch (state) {
        .ready => {
            state = .running;
            gtk_widget_set_sensitive(go_btn, 0);
            gtk_widget_set_sensitive(close_btn, 0);
            gtk_label_set_text(status_l, "Working... Do not turn the computer off.");
            gtk_progress_bar_set_pulse_step(bar, 0.04);
            const t = std.Thread.spawn(.{}, worker, .{}) catch {
                finished(false);
                return;
            };
            t.detach();
            _ = g_timeout_add(150, cb(onTick), null);
        },
        .done => {
            linux.sync();
            _ = linux.reboot(.MAGIC1, .MAGIC2, .RESTART, null);
        },
        else => {},
    }
}

fn onClose(_: *W, _: ?*anyopaque) callconv(.c) void {
    if (state == .running) return;
    gtk_main_quit();
}
fn onDelete(_: *W, _: ?*anyopaque, _: ?*anyopaque) callconv(.c) c_int {
    if (state == .running) return 1; // can't stop half way
    gtk_main_quit();
    return 0;
}

// ------------------------------------------------------------------ setup

fn readSmall(path: []const u8, buf: []u8) []const u8 {
    const f = std.fs.openFileAbsolute(path, .{}) catch return "";
    defer f.close();
    const n = f.readAll(buf) catch return "";
    return std.mem.trim(u8, buf[0..n], " \t\r\n");
}

/// Not admin yet: run this again through zoo (it asks for the password, or y/n).
fn reexecAsAdmin() noreturn {
    var av: [8:null]?[*:0]const u8 = .{null} ** 8;
    av[0] = "/usr/bin/zoo";
    av[1] = "/usr/bin/zupdater";
    var k: usize = 2;
    for (std.os.argv[1..]) |a| {
        if (k >= 7) break;
        av[k] = a;
        k += 1;
    }
    const envp: [*:null]const ?[*:0]const u8 = @ptrCast(std.os.environ.ptr);
    _ = linux.execve("/usr/bin/zoo", &av, envp);
    linux.exit(1);
}

pub fn main() u8 {
    const args = std.os.argv;
    if (args.len < 2) {
        _ = linux.write(2, "usage: zupdater FILE.zpatch | --stick | --online [--repair]\n", 59);
        return 2;
    }
    const a1 = std.mem.span(args[1]);
    if (std.mem.eql(u8, a1, "--stick")) {
        mode = .stick;
    } else if (std.mem.eql(u8, a1, "--online")) {
        mode = .online;
        if (args.len > 2 and std.mem.eql(u8, std.mem.span(args[2]), "--repair")) mode = .online_repair;
    } else if (std.mem.startsWith(u8, a1, "file:")) {
        const p = g_filename_from_uri(args[1], null, null) orelse return 2;
        patch_path = std.mem.span(p);
    } else {
        // absolute path: the loop mount runs from another folder
        if (a1.len > 0 and a1[0] != '/') {
            var b: [4096]u8 = undefined;
            const cwd = std.posix.getcwd(&b) catch "/";
            patch_path = std.fmt.allocPrintSentinel(alloc, "{s}/{s}", .{ cwd, a1 }, 0) catch return 2;
        } else patch_path = args[1][0..a1.len :0];
    }
    if (linux.geteuid() != 0) reexecAsAdmin();

    g_set_prgname("zupdater");
    gtk_init(null, null);
    const prov = gtk_css_provider_new();
    _ = gtk_css_provider_load_from_data(prov, css, -1, null);
    gtk_style_context_add_provider_for_screen(gdk_screen_get_default(), prov, 600);

    // one at a time
    std.fs.makeDirAbsolute("/run/zigos") catch {};
    lock_fd = std.posix.open("/run/zigos/zupdater.lock", .{ .ACCMODE = .RDWR, .CREAT = true, .CLOEXEC = true }, 0o600) catch -1;
    const busy = lock_fd >= 0 and linux.E.init(linux.flock(lock_fd, std.posix.LOCK.EX | std.posix.LOCK.NB)) != .SUCCESS;

    window = gtk_window_new(0);
    gtk_window_set_default_size(window, 560, -1);
    gtk_window_set_position(window, 1);
    gtk_window_set_icon_name(window, "system-software-update");
    _ = g_signal_connect_data(window, "delete-event", cb(onDelete), null, null, 0);
    const box = gtk_box_new(1, 12);
    gtk_container_set_border_width(box, 22);
    gtk_container_add(window, box);

    var tb: [600]u8 = undefined;
    var body: [1200]u8 = undefined;
    var vb: [128]u8 = undefined;
    const ver = readSmall("/etc/zigos/version", &vb);
    var title: [:0]const u8 = "Update Zig OS";
    var text: [:0]const u8 = "";
    switch (mode) {
        .patch => {
            const name = std.fs.path.basename(patch_path);
            title = std.fmt.bufPrintZ(&tb, "Install {s}", .{name}) catch "Install update";
            text = "This adds or updates parts of Zig OS on this computer.\nYour files, accounts, passwords, saved Wi-Fi, settings and add-ons are kept.\n\nPress Install.";
        },
        .stick => {
            title = "Repair or update Zig OS";
            text = std.fmt.bufPrintZ(&body, "This puts the Zig OS from this USB stick ({s}) onto the Zig OS installed on this computer. Use it to update, or to repair an installed Zig OS that no longer works right.\n\nYour files, accounts, passwords, saved Wi-Fi, settings, Firefox sign-ins and add-ons are kept.\n\nPress Update. It takes a few minutes. Do not turn the computer off until it says Done.", .{if (ver.len > 0) ver else "this version"}) catch "";
        },
        .online, .online_repair => {
            var ub: [512]u8 = undefined;
            const avail = readSmall("/run/zigos/update-available", &ub);
            const tag = if (std.mem.indexOfScalar(u8, avail, '\n')) |i| avail[0..i] else avail;
            title = if (mode == .online_repair) "Repair Zig OS" else "Update Zig OS";
            text = std.fmt.bufPrintZ(&body, "{s}\n\nThis downloads Zig OS {s} (about 500 MB) and installs it over this system.\nYour files, accounts, passwords, saved Wi-Fi, settings, Firefox sign-ins and add-ons are kept.\n\nPress {s}. Keep the computer plugged in and on until it says Done.", .{
                if (mode == .online_repair) "Repair reinstalls the newest Zig OS over this one, for a system that no longer works right." else "A newer Zig OS is available.",
                if (tag.len > 0) tag else "(newest)",
                if (mode == .online_repair) "Repair" else "Update",
            }) catch "";
        },
    }
    gtk_window_set_title(window, title.ptr);
    title_l = gtk_label_new(title.ptr);
    gtk_label_set_xalign(title_l, 0);
    gtk_style_context_add_class(gtk_widget_get_style_context(title_l), "title");
    gtk_box_pack_start(box, title_l, 0, 0, 0);
    text_l = gtk_label_new(text.ptr);
    gtk_label_set_xalign(text_l, 0);
    gtk_label_set_line_wrap(text_l, 1);
    gtk_box_pack_start(box, text_l, 0, 0, 0);
    bar = gtk_progress_bar_new();
    gtk_box_pack_start(box, bar, 0, 0, 4);
    status_l = gtk_label_new(if (busy) "Another update is already running. Wait for it to finish." else "");
    gtk_label_set_xalign(status_l, 0);
    gtk_label_set_line_wrap(status_l, 1);
    gtk_label_set_selectable(status_l, 1);
    gtk_box_pack_start(box, status_l, 0, 0, 0);

    expander = gtk_expander_new("Details");
    log_view = gtk_text_view_new();
    gtk_text_view_set_editable(log_view, 0);
    gtk_text_view_set_cursor_visible(log_view, 0);
    gtk_text_view_set_wrap_mode(log_view, 3);
    log_buf = gtk_text_view_get_buffer(log_view);
    const sw = gtk_scrolled_window_new(null, null);
    gtk_widget_set_size_request(sw, -1, 200);
    gtk_container_add(sw, log_view);
    gtk_container_add(expander, sw);
    gtk_box_pack_start(box, expander, 1, 1, 0);

    const row = gtk_box_new(0, 8);
    go_btn = gtk_button_new_with_label(switch (mode) {
        .patch => "Install",
        .online_repair => "Repair",
        else => "Update",
    });
    gtk_style_context_add_class(gtk_widget_get_style_context(go_btn), "go");
    _ = g_signal_connect_data(go_btn, "clicked", cb(onGo), null, null, 0);
    close_btn = gtk_button_new_with_label("Cancel");
    _ = g_signal_connect_data(close_btn, "clicked", cb(onClose), null, null, 0);
    gtk_box_pack_end(row, go_btn, 0, 0, 0);
    gtk_box_pack_end(row, close_btn, 0, 0, 0);
    gtk_box_pack_start(box, row, 0, 0, 0);
    if (busy) gtk_widget_set_sensitive(go_btn, 0);

    gtk_widget_show_all(window);
    gtk_widget_grab_focus(go_btn);
    gtk_main();
    return 0;
}
