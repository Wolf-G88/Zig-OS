//! zterm: the Zig OS terminal. One GTK3 window with a VTE terminal running the shell.
//! Right-click gives Copy / Paste / Select all. Ctrl+V and Ctrl+Shift+V paste,
//! Ctrl+Shift+C copies (Ctrl+C copies too while text is selected, else it stops the program).
//!   zterm [--title TEXT] [--hold] [-e COMMAND ARGS...]
const std = @import("std");

const GtkWidget = anyopaque;
const GdkEvent = anyopaque;
const GError = extern struct { domain: u32, code: c_int, message: [*:0]const u8 };

extern fn gtk_init(argc: ?*c_int, argv: ?*?[*]?[*:0]u8) void;
extern fn g_set_prgname(name: [*:0]const u8) void;
extern fn gtk_window_new(t: c_int) *GtkWidget;
extern fn gtk_window_set_title(w: *GtkWidget, t: [*:0]const u8) void;
extern fn gtk_window_set_default_size(w: *GtkWidget, wd: c_int, h: c_int) void;
extern fn gtk_window_set_icon_name(w: *GtkWidget, n: [*:0]const u8) void;
extern fn g_signal_connect_data(inst: *anyopaque, sig: [*:0]const u8, cb: *const anyopaque, data: ?*anyopaque, destroy: ?*const anyopaque, flags: c_int) c_ulong;
extern fn gtk_scrolled_window_new(h: ?*anyopaque, v: ?*anyopaque) *GtkWidget;
extern fn gtk_scrolled_window_set_policy(sw: *GtkWidget, h: c_int, v: c_int) void;
extern fn gtk_container_add(c: *GtkWidget, w: *GtkWidget) void;
extern fn gtk_widget_show_all(w: *GtkWidget) void;
extern fn gtk_widget_grab_focus(w: *GtkWidget) void;
extern fn gtk_widget_set_sensitive(w: *GtkWidget, s: c_int) void;
extern fn gtk_main() void;
extern fn gtk_main_quit() void;
extern fn gtk_menu_new() *GtkWidget;
extern fn gtk_menu_item_new_with_label(l: [*:0]const u8) *GtkWidget;
extern fn gtk_separator_menu_item_new() *GtkWidget;
extern fn gtk_menu_shell_append(m: *GtkWidget, i: *GtkWidget) void;
extern fn gtk_menu_attach_to_widget(m: *GtkWidget, w: *GtkWidget, d: ?*anyopaque) void;
extern fn gtk_menu_popup_at_pointer(m: *GtkWidget, e: ?*const GdkEvent) void;
extern fn gdk_event_get_button(e: *const GdkEvent, b: *c_uint) c_int;
extern fn gdk_event_get_event_type(e: *const GdkEvent) c_int;
extern fn gdk_event_get_state(e: *const GdkEvent, s: *c_uint) c_int;
extern fn gdk_event_get_keyval(e: *const GdkEvent, k: *c_uint) c_int;
extern fn gdk_keyval_to_lower(k: c_uint) c_uint;
extern fn pango_font_description_from_string(s: [*:0]const u8) *anyopaque;
extern fn gdk_rgba_parse(rgba: *GdkRGBA, spec: [*:0]const u8) c_int;
extern fn g_get_home_dir() [*:0]const u8;

extern fn vte_terminal_new() *GtkWidget;
extern fn vte_terminal_set_font(t: *GtkWidget, f: *anyopaque) void;
extern fn vte_terminal_set_scrollback_lines(t: *GtkWidget, n: c_long) void;
extern fn vte_terminal_set_mouse_autohide(t: *GtkWidget, b: c_int) void;
extern fn vte_terminal_set_cursor_blink_mode(t: *GtkWidget, m: c_int) void;
extern fn vte_terminal_set_colors(t: *GtkWidget, fg: *const GdkRGBA, bg: *const GdkRGBA, pal: ?[*]const GdkRGBA, n: usize) void;
extern fn vte_terminal_spawn_async(t: *GtkWidget, pty_flags: c_int, wd: ?[*:0]const u8, argv: [*]const ?[*:0]const u8, envv: ?[*]const ?[*:0]const u8, spawn_flags: c_int, setup: ?*anyopaque, setup_data: ?*anyopaque, setup_destroy: ?*anyopaque, timeout: c_int, cancellable: ?*anyopaque, cb: ?*const anyopaque, user_data: ?*anyopaque) void;
extern fn vte_terminal_feed(t: *GtkWidget, data: [*]const u8, len: isize) void;
extern fn vte_terminal_get_has_selection(t: *GtkWidget) c_int;
extern fn vte_terminal_copy_clipboard_format(t: *GtkWidget, fmt: c_int) void;
extern fn vte_terminal_paste_clipboard(t: *GtkWidget) void;
extern fn vte_terminal_select_all(t: *GtkWidget) void;
extern fn vte_terminal_get_window_title(t: *GtkWidget) ?[*:0]const u8;

const GdkRGBA = extern struct { r: f64, g: f64, b: f64, a: f64 };

const GDK_BUTTON_PRESS = 4;
const GDK_CONTROL_MASK: c_uint = 1 << 2;
const GDK_SHIFT_MASK: c_uint = 1 << 0;
const G_SPAWN_SEARCH_PATH = 1 << 2;
const VTE_FORMAT_TEXT = 1;

var window: *GtkWidget = undefined;
var term: *GtkWidget = undefined;
var hold = false;
var fixed_title = false;

fn cb(f: anytype) *const anyopaque {
    return @ptrCast(&f);
}

fn onDestroy(_: *GtkWidget, _: ?*anyopaque) callconv(.c) void {
    gtk_main_quit();
}

fn onChildExited(_: *GtkWidget, _: c_int, _: ?*anyopaque) callconv(.c) void {
    if (hold) {
        const msg = "\r\n[Finished. You can close this window.]\r\n";
        vte_terminal_feed(term, msg, msg.len);
        return;
    }
    gtk_main_quit();
}

fn onTitle(_: *GtkWidget, _: ?*anyopaque) callconv(.c) void {
    if (fixed_title) return;
    if (vte_terminal_get_window_title(term)) |t| {
        if (std.mem.span(t).len > 0) gtk_window_set_title(window, t);
    }
}

fn onSpawned(_: *GtkWidget, pid: c_int, err: ?*GError, _: ?*anyopaque) callconv(.c) void {
    if (pid == -1) {
        var b: [512]u8 = undefined;
        const m = std.fmt.bufPrint(&b, "Cannot start the program: {s}\r\n", .{if (err) |e| std.mem.span(e.message) else "unknown error"}) catch return;
        vte_terminal_feed(term, m.ptr, @intCast(m.len));
        hold = true;
    }
}

fn doCopy(_: *GtkWidget, _: ?*anyopaque) callconv(.c) void {
    vte_terminal_copy_clipboard_format(term, VTE_FORMAT_TEXT);
}
fn doPaste(_: *GtkWidget, _: ?*anyopaque) callconv(.c) void {
    vte_terminal_paste_clipboard(term);
}
fn doSelectAll(_: *GtkWidget, _: ?*anyopaque) callconv(.c) void {
    vte_terminal_select_all(term);
}

fn addItem(menu: *GtkWidget, label: [*:0]const u8, f: *const anyopaque, sensitive: bool) void {
    const it = gtk_menu_item_new_with_label(label);
    _ = g_signal_connect_data(it, "activate", f, null, null, 0);
    gtk_widget_set_sensitive(it, @intFromBool(sensitive));
    gtk_menu_shell_append(menu, it);
}

fn onButton(_: *GtkWidget, ev: *const GdkEvent, _: ?*anyopaque) callconv(.c) c_int {
    var btn: c_uint = 0;
    _ = gdk_event_get_button(ev, &btn);
    if (gdk_event_get_event_type(ev) != GDK_BUTTON_PRESS or btn != 3) return 0;
    const menu = gtk_menu_new();
    addItem(menu, "Copy", cb(doCopy), vte_terminal_get_has_selection(term) != 0);
    addItem(menu, "Paste", cb(doPaste), true);
    gtk_menu_shell_append(menu, gtk_separator_menu_item_new());
    addItem(menu, "Select all", cb(doSelectAll), true);
    gtk_widget_show_all(menu);
    gtk_menu_attach_to_widget(menu, term, null);
    gtk_menu_popup_at_pointer(menu, ev);
    return 1;
}

fn onKey(_: *GtkWidget, ev: *const GdkEvent, _: ?*anyopaque) callconv(.c) c_int {
    var state: c_uint = 0;
    var kv: c_uint = 0;
    _ = gdk_event_get_state(ev, &state);
    _ = gdk_event_get_keyval(ev, &kv);
    if (state & GDK_CONTROL_MASK == 0) return 0;
    const k = gdk_keyval_to_lower(kv);
    const shift = state & GDK_SHIFT_MASK != 0;
    if (k == 'v') {
        vte_terminal_paste_clipboard(term);
        return 1;
    }
    if (k == 'c' and (shift or vte_terminal_get_has_selection(term) != 0)) {
        vte_terminal_copy_clipboard_format(term, VTE_FORMAT_TEXT);
        return 1;
    }
    if (k == 'a' and shift) {
        vte_terminal_select_all(term);
        return 1;
    }
    return 0;
}

pub fn main() u8 {
    g_set_prgname("zterm");
    gtk_init(null, null);

    const args = std.os.argv;
    var title: [*:0]const u8 = "Terminal";
    var cmd: [64]?[*:0]const u8 = .{null} ** 64;
    var n: usize = 0;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const a = std.mem.span(args[i]);
        if ((std.mem.eql(u8, a, "--title") or std.mem.eql(u8, a, "-T")) and i + 1 < args.len) {
            i += 1;
            title = args[i];
            fixed_title = true;
        } else if (std.mem.eql(u8, a, "--hold") or std.mem.eql(u8, a, "-H")) {
            hold = true;
        } else if (std.mem.eql(u8, a, "-e") or std.mem.eql(u8, a, "--")) {
            i += 1;
            while (i < args.len and n < 63) : (i += 1) {
                cmd[n] = args[i];
                n += 1;
            }
        }
    }
    if (n == 0) {
        // bash when it is there (scripts, loops and everything Linux guides show), else $SHELL
        cmd[0] = if (std.fs.accessAbsolute("/usr/bin/bash", .{})) |_| "/usr/bin/bash" else |_| std.posix.getenv("SHELL") orelse "/bin/sh";
        n = 1;
    }

    window = gtk_window_new(0);
    gtk_window_set_title(window, title);
    gtk_window_set_default_size(window, 820, 500);
    gtk_window_set_icon_name(window, "utilities-terminal");
    _ = g_signal_connect_data(window, "destroy", cb(onDestroy), null, null, 0);

    term = vte_terminal_new();
    vte_terminal_set_font(term, pango_font_description_from_string("DejaVu Sans Mono 11"));
    vte_terminal_set_scrollback_lines(term, 10000);
    vte_terminal_set_mouse_autohide(term, 1);
    vte_terminal_set_cursor_blink_mode(term, 2); // off
    var fg: GdkRGBA = undefined;
    var bg: GdkRGBA = undefined;
    _ = gdk_rgba_parse(&fg, "#dcdccc");
    _ = gdk_rgba_parse(&bg, "#1e2128");
    // VTE's own blue is too dark to read on this background (folders in ls, the prompt)
    const palette = [16][*:0]const u8{
        "#2e3440", "#e06c75", "#98c379", "#e5c07b", "#61afef", "#c678dd", "#56b6c2", "#dcdccc",
        "#6b7383", "#ff7b86", "#b5e08d", "#ffd88a", "#82c4ff", "#dd9cf0", "#7fd6e0", "#ffffff",
    };
    var pal: [16]GdkRGBA = undefined;
    for (palette, &pal) |spec, *p| _ = gdk_rgba_parse(p, spec);
    vte_terminal_set_colors(term, &fg, &bg, &pal, pal.len);
    _ = g_signal_connect_data(term, "child-exited", cb(onChildExited), null, null, 0);
    _ = g_signal_connect_data(term, "window-title-changed", cb(onTitle), null, null, 0);
    _ = g_signal_connect_data(term, "button-press-event", cb(onButton), null, null, 0);
    _ = g_signal_connect_data(term, "key-press-event", cb(onKey), null, null, 0);

    const sw = gtk_scrolled_window_new(null, null);
    gtk_scrolled_window_set_policy(sw, 2, 0); // never horizontal, automatic vertical
    gtk_container_add(sw, term);
    gtk_container_add(window, sw);

    var cwd_b: [4096]u8 = undefined;
    const cwd: [*:0]const u8 = if (std.posix.getcwd(&cwd_b)) |c| blk: {
        cwd_b[c.len] = 0;
        break :blk @ptrCast(c.ptr);
    } else |_| g_get_home_dir();
    vte_terminal_spawn_async(term, 0, cwd, &cmd, null, G_SPAWN_SEARCH_PATH, null, null, null, -1, null, cb(onSpawned), null);

    gtk_widget_show_all(window);
    gtk_widget_grab_focus(term);
    gtk_main();
    return 0;
}
