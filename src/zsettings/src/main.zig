//! zsettings: the Zig OS Settings app. Zig + GTK3, click-only.
//!
//!   zsettings                    open Settings
//!   zsettings --page NAME        open at a page (personalize, display, sound, network,
//!                                bluetooth, drivers, fonts, time, accounts, update, about)
//!   zsettings --install-font F   copy a .ttf/.otf into ~/.local/share/fonts
//!
//! Desktop settings go to ~/.config/zigos/desktop.conf (shared with zdesk); zdesk gets
//! SIGUSR1 to re-read them. Wi-Fi, Bluetooth pairing and Drivers open zdesk's own panels
//! (one place for each job), via /run/zigos/zdesk-cmd.
const std = @import("std");
pub const c = @cImport({
    @cInclude("gtk/gtk.h");
    @cInclude("sys/statvfs.h");
    @cInclude("time.h");
});

const alloc = std.heap.c_allocator;
const art_dir = "/usr/share/zigos/settings";

// ---------------------------------------------------------------- helpers

fn sig(obj: anytype, name: [*:0]const u8, cb: anytype, data: ?*anyopaque) void {
    _ = c.g_signal_connect_data(@ptrCast(obj), name, @ptrCast(cb), data, null, 0);
}
fn W(x: anytype) *c.GtkWidget {
    return @ptrCast(@alignCast(x));
}
fn B(x: anytype) *c.GtkBox {
    return @ptrCast(@alignCast(x));
}
fn L(x: anytype) *c.GtkLabel {
    return @ptrCast(@alignCast(x));
}
fn addClass(w: anytype, cls: [*:0]const u8) void {
    c.gtk_style_context_add_class(c.gtk_widget_get_style_context(W(w)), cls);
}
fn dupZ(s: []const u8) [:0]u8 {
    return alloc.dupeZ(u8, s) catch @panic("oom");
}
fn fmtZ(comptime f: []const u8, args: anytype) [:0]u8 {
    return std.fmt.allocPrintSentinel(alloc, f, args, 0) catch @panic("oom");
}
fn span(p: ?[*:0]const u8) []const u8 {
    return if (p) |s| std.mem.span(s) else "";
}
fn label(text: []const u8, cls: ?[*:0]const u8) *c.GtkWidget {
    const z = dupZ(text);
    defer alloc.free(z);
    const l = c.gtk_label_new(z.ptr).?;
    c.gtk_label_set_xalign(L(l), 0);
    c.gtk_label_set_line_wrap(L(l), 1);
    if (cls) |k| addClass(l, k);
    return l;
}
fn setLabel(l: *c.GtkWidget, text: []const u8) void {
    const z = dupZ(text);
    defer alloc.free(z);
    c.gtk_label_set_text(L(l), z.ptr);
}
fn exists(p: []const u8) bool {
    std.fs.accessAbsolute(p, .{}) catch return false;
    return true;
}
fn home() []const u8 {
    return std.posix.getenv("HOME") orelse "/root";
}
fn readFile(path: []const u8, buf: []u8) []const u8 {
    const f = std.fs.openFileAbsolute(path, .{}) catch return "";
    defer f.close();
    // Raw read: some sysfs files (e.g. net/X/carrier while the link is down) fail with
    // EINVAL, which std.posix.read treats as unreachable and crashes the app.
    var n: usize = 0;
    while (n < buf.len) {
        const rc = std.os.linux.read(f.handle, buf[n..].ptr, buf.len - n);
        if (std.os.linux.E.init(rc) != .SUCCESS or rc == 0) break;
        n += rc;
    }
    return buf[0..n];
}
fn writeFile(path: []const u8, data: []const u8) bool {
    if (std.fs.path.dirname(path)) |d| std.fs.cwd().makePath(d) catch {};
    const f = std.fs.createFileAbsolute(path, .{}) catch return false;
    defer f.close();
    f.writeAll(data) catch return false;
    return true;
}
/// Value after "key:" in a "key: value" text (cpuinfo, meminfo, bluetoothctl).
fn field(text: []const u8, key: []const u8) []const u8 {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |l| {
        const t = std.mem.trim(u8, l, " \t");
        if (std.mem.startsWith(u8, t, key)) {
            const colon = std.mem.indexOfScalar(u8, t, ':') orelse continue;
            return std.mem.trim(u8, t[colon + 1 ..], " \t");
        }
    }
    return "";
}

/// Run a shell command and return its output (stdout + stderr), "" on failure.
fn capture(cmd: []const u8) []const u8 {
    const z = dupZ(cmd);
    defer alloc.free(z);
    const argv = [_:null]?[*:0]const u8{ "/bin/sh", "-c", z.ptr };
    var out: [*c]u8 = null;
    var err: [*c]u8 = null;
    var status: c_int = 0;
    if (c.g_spawn_sync(null, @ptrCast(@constCast(&argv)), null, c.G_SPAWN_DEFAULT, null, null, &out, &err, &status, null) == 0) return "";
    const s = std.fmt.allocPrint(alloc, "{s}{s}", .{ span(out), span(err) }) catch "";
    c.g_free(out);
    c.g_free(err);
    return s;
}
fn runBg(cmd: []const u8) void {
    const z = dupZ(cmd);
    defer alloc.free(z);
    const argv = [_:null]?[*:0]const u8{ "/bin/sh", "-c", z.ptr };
    _ = c.g_spawn_async(null, @ptrCast(@constCast(&argv)), null, c.G_SPAWN_DEFAULT, null, null, null, null);
}

// ---------------------------------------------------------------- desktop.conf + zdesk

fn confPath() [:0]u8 {
    return fmtZ("{s}/.config/zigos/desktop.conf", .{home()});
}
fn confGet(key: []const u8, buf: []u8) []const u8 {
    var fb: [4096]u8 = undefined;
    const text = readFile(confPath(), &fb);
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |l| {
        if (l.len > key.len and std.mem.startsWith(u8, l, key) and l[key.len] == '=') {
            const v = l[key.len + 1 ..];
            const n = @min(v.len, buf.len);
            @memcpy(buf[0..n], v[0..n]);
            return buf[0..n];
        }
    }
    return "";
}
fn confSet(key: []const u8, val: []const u8) void {
    var fb: [4096]u8 = undefined;
    const text = readFile(confPath(), &fb);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    var found = false;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |l| {
        if (l.len == 0) continue;
        if (l.len > key.len and std.mem.startsWith(u8, l, key) and l[key.len] == '=') {
            out.print(alloc, "{s}={s}\n", .{ key, val }) catch {};
            found = true;
        } else out.print(alloc, "{s}\n", .{l}) catch {};
    }
    if (!found) out.print(alloc, "{s}={s}\n", .{ key, val }) catch {};
    _ = writeFile(confPath(), out.items);
}

/// Tell the desktop to re-read its settings; with cmd, also open one of its panels.
fn pokeDesktop(cmd: ?[]const u8) void {
    if (cmd) |k| _ = writeFile("/run/zigos/zdesk-cmd", k);
    var b: [32]u8 = undefined;
    const pid = std.fmt.parseInt(i32, std.mem.trim(u8, readFile("/run/zigos/zdesk.pid", &b), " \n"), 10) catch return;
    std.posix.kill(pid, std.posix.SIG.USR1) catch {};
}

// ---------------------------------------------------------------- page scaffolding

var window: *c.GtkWidget = undefined;
var stack: *c.GtkWidget = undefined;
var side_btns: [16]*c.GtkWidget = undefined;
var page_names: [16][:0]const u8 = undefined;
var n_pages: usize = 0;

fn page(title: []const u8, sub: []const u8) *c.GtkWidget {
    const box = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 14).?;
    addClass(box, "page");
    c.gtk_box_pack_start(B(box), label(title, "title"), 0, 0, 0);
    if (sub.len > 0) c.gtk_box_pack_start(B(box), label(sub, "subtitle"), 0, 0, 0);
    return box;
}
fn card(parent: *c.GtkWidget, title: []const u8) *c.GtkWidget {
    const box = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 10).?;
    addClass(box, "card");
    if (title.len > 0) c.gtk_box_pack_start(B(box), label(title, "cardtitle"), 0, 0, 0);
    c.gtk_box_pack_start(B(parent), box, 0, 0, 0);
    return box;
}
/// One line in a card: text on the left, a control on the right.
fn row(parent: *c.GtkWidget, text: []const u8, hint: []const u8, control: ?*c.GtkWidget) *c.GtkWidget {
    const h = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 12).?;
    const v = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 2).?;
    c.gtk_box_pack_start(B(v), label(text, "rowtext"), 0, 0, 0);
    if (hint.len > 0) c.gtk_box_pack_start(B(v), label(hint, "hint"), 0, 0, 0);
    c.gtk_box_pack_start(B(h), v, 1, 1, 0);
    if (control) |ctl| {
        c.gtk_widget_set_valign(ctl, c.GTK_ALIGN_CENTER);
        c.gtk_box_pack_end(B(h), ctl, 0, 0, 0);
    }
    c.gtk_box_pack_start(B(parent), h, 0, 0, 0);
    return h;
}
fn button(text: [*:0]const u8, cb: anytype, data: ?*anyopaque, primary: bool) *c.GtkWidget {
    const b = c.gtk_button_new_with_label(text).?;
    addClass(b, if (primary) "primary" else "plain");
    sig(b, "clicked", cb, data);
    return b;
}
fn addPage(name: [:0]const u8, side: [*:0]const u8, content: *c.GtkWidget) void {
    const sc = c.gtk_scrolled_window_new(null, null).?;
    c.gtk_scrolled_window_set_policy(@ptrCast(sc), c.GTK_POLICY_NEVER, c.GTK_POLICY_AUTOMATIC);
    const clamp = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 0).?;
    c.gtk_widget_set_margin_start(content, 34);
    c.gtk_widget_set_margin_end(content, 34);
    c.gtk_widget_set_margin_top(content, 26);
    c.gtk_widget_set_margin_bottom(content, 30);
    c.gtk_box_pack_start(B(clamp), content, 0, 0, 0);
    c.gtk_container_add(@ptrCast(sc), clamp);
    c.gtk_stack_add_named(@ptrCast(stack), sc, name.ptr);
    const b = c.gtk_button_new_with_label(side).?;
    addClass(b, "side");
    c.gtk_widget_set_can_focus(b, 0);
    if (c.gtk_bin_get_child(@ptrCast(b))) |lb| c.gtk_label_set_xalign(@ptrCast(lb), 0);
    sig(b, "clicked", &onSide, @ptrFromInt(n_pages + 1));
    side_btns[n_pages] = b;
    page_names[n_pages] = name;
    n_pages += 1;
}
fn showPage(i: usize) void {
    c.gtk_stack_set_visible_child_name(@ptrCast(stack), page_names[i].ptr);
    for (side_btns[0..n_pages], 0..) |b, k| {
        const ctx = c.gtk_widget_get_style_context(b);
        if (k == i) c.gtk_style_context_add_class(ctx, "active") else c.gtk_style_context_remove_class(ctx, "active");
    }
    if (std.mem.eql(u8, page_names[i], "network")) refreshNetwork();
    if (std.mem.eql(u8, page_names[i], "sound")) refreshSound();
    if (std.mem.eql(u8, page_names[i], "bluetooth")) refreshBt();
}
fn onSide(_: *c.GtkWidget, data: ?*anyopaque) callconv(.c) void {
    showPage(@intFromPtr(data) - 1);
}

// ---------------------------------------------------------------- Personalize

var screen_w: i32 = 1366;
var screen_h: i32 = 768;
var wp_status: *c.GtkWidget = undefined;

/// Load an image scaled + centre-cropped to exactly w x h.
fn coverPixbuf(path: [*:0]const u8, w: i32, h: i32) ?*c.GdkPixbuf {
    var iw: c_int = 0;
    var ih: c_int = 0;
    if (c.gdk_pixbuf_get_file_info(path, &iw, &ih) == null or iw <= 0 or ih <= 0) return null;
    const s = @max(@as(f64, @floatFromInt(w)) / @as(f64, @floatFromInt(iw)), @as(f64, @floatFromInt(h)) / @as(f64, @floatFromInt(ih)));
    const sw: c_int = @max(w, @as(c_int, @intFromFloat(@ceil(@as(f64, @floatFromInt(iw)) * s))));
    const sh: c_int = @max(h, @as(c_int, @intFromFloat(@ceil(@as(f64, @floatFromInt(ih)) * s))));
    const full = c.gdk_pixbuf_new_from_file_at_scale(path, sw, sh, 0, null) orelse return null;
    defer c.g_object_unref(full);
    const subp = c.gdk_pixbuf_new_subpixbuf(full, @divTrunc(sw - w, 2), @divTrunc(sh - h, 2), w, h) orelse return null;
    defer c.g_object_unref(subp);
    return c.gdk_pixbuf_copy(subp);
}

fn setWallpaper(path: [*:0]const u8) void {
    const pb = coverPixbuf(path, screen_w, screen_h) orelse {
        setLabel(wp_status, "That picture could not be opened.");
        return;
    };
    defer c.g_object_unref(pb);
    const n_ch: usize = @intCast(c.gdk_pixbuf_get_n_channels(pb));
    const stride: usize = @intCast(c.gdk_pixbuf_get_rowstride(pb));
    const px = c.gdk_pixbuf_get_pixels(pb);
    const w: usize = @intCast(screen_w);
    const h: usize = @intCast(screen_h);
    const out = alloc.alloc(u8, w * h * 4) catch return;
    defer alloc.free(out);
    for (0..h) |y| for (0..w) |x| {
        const s = px + y * stride + x * n_ch;
        const o = (y * w + x) * 4;
        out[o] = s[2];
        out[o + 1] = s[1];
        out[o + 2] = s[0];
        out[o + 3] = 255;
    };
    const dst = fmtZ("{s}/.config/zigos/wallpaper.bgra", .{home()});
    if (!writeFile(dst, out)) {
        setLabel(wp_status, "Could not save the background.");
        return;
    }
    confSet("wallpaper", dst);
    var sb: [32]u8 = undefined;
    confSet("wallpaper_size", std.fmt.bufPrint(&sb, "{d}x{d}", .{ screen_w, screen_h }) catch "0x0");
    confSet("wallpaper_source", span(path));
    pokeDesktop(null);
    setLabel(wp_status, "Background changed.");
}

fn onThumb(_: *c.GtkWidget, data: ?*anyopaque) callconv(.c) void {
    setWallpaper(@ptrCast(data));
}

fn onBrowseWallpaper(_: *c.GtkWidget, _: ?*anyopaque) callconv(.c) void {
    const dlg = c.gtk_file_chooser_dialog_new("Choose a picture", @ptrCast(window), c.GTK_FILE_CHOOSER_ACTION_OPEN, "Cancel", c.GTK_RESPONSE_CANCEL, "Use this picture", c.GTK_RESPONSE_ACCEPT, @as(?*anyopaque, null)).?;
    const filt = c.gtk_file_filter_new();
    c.gtk_file_filter_set_name(filt, "Pictures");
    c.gtk_file_filter_add_pixbuf_formats(filt);
    c.gtk_file_chooser_add_filter(@ptrCast(dlg), filt);
    const pics = fmtZ("{s}/Pictures", .{home()});
    if (exists(pics)) _ = c.gtk_file_chooser_set_current_folder(@ptrCast(dlg), pics.ptr);
    if (c.gtk_dialog_run(@ptrCast(dlg)) == c.GTK_RESPONSE_ACCEPT) {
        const f = c.gtk_file_chooser_get_filename(@ptrCast(dlg));
        if (f != null) {
            setWallpaper(f);
            c.g_free(f);
        }
    }
    c.gtk_widget_destroy(dlg);
}

fn addThumbs(flow: *c.GtkWidget, dir: []const u8) void {
    var d = std.fs.openDirAbsolute(dir, .{ .iterate = true }) catch return;
    defer d.close();
    var it = d.iterate();
    var count: usize = 0;
    while (it.next() catch null) |e| {
        if (count >= 24) break;
        const lower = std.ascii.allocLowerString(alloc, e.name) catch continue;
        if (!(std.mem.endsWith(u8, lower, ".png") or std.mem.endsWith(u8, lower, ".jpg") or std.mem.endsWith(u8, lower, ".jpeg") or std.mem.endsWith(u8, lower, ".webp"))) continue;
        const path = fmtZ("{s}/{s}", .{ dir, e.name });
        const pb = coverPixbuf(path.ptr, 192, 108) orelse continue;
        const img = c.gtk_image_new_from_pixbuf(pb).?;
        c.g_object_unref(pb);
        const b = c.gtk_button_new().?;
        addClass(b, "thumb");
        c.gtk_widget_set_halign(b, c.GTK_ALIGN_START);
        c.gtk_container_add(@ptrCast(b), img);
        c.gtk_widget_set_tooltip_text(b, path.ptr);
        sig(b, "clicked", &onThumb, @ptrCast(path.ptr)); // path stays allocated for the app's life
        c.gtk_flow_box_insert(@ptrCast(flow), b, -1);
        count += 1;
    }
}

fn onIconSize(b: *c.GtkWidget, data: ?*anyopaque) callconv(.c) void {
    if (c.gtk_toggle_button_get_active(@ptrCast(b)) == 0) return;
    const v: [*:0]const u8 = @ptrCast(data);
    confSet("icon_size", span(v));
    pokeDesktop(null);
}
fn onShowIcon(b: *c.GtkWidget, data: ?*anyopaque) callconv(.c) void {
    const key: [*:0]const u8 = @ptrCast(data);
    confSet(span(key), if (c.gtk_switch_get_active(@ptrCast(b)) != 0) "1" else "0");
    pokeDesktop(null);
}
fn toggle(active: bool, cb: anytype, data: ?*anyopaque) *c.GtkWidget {
    const s = c.gtk_switch_new().?;
    c.gtk_switch_set_active(@ptrCast(s), @intFromBool(active));
    sig(s, "notify::active", cb, data);
    return s;
}

// Which desktop runs: zigos-desktop reads one word from ~/.config/zigos/desktop-choice.
const desktop_vals = [_][:0]const u8{ "original", "den-room" };
var desktop_btn: *c.GtkWidget = undefined;

fn choicePath() [:0]u8 {
    return fmtZ("{s}/.config/zigos/desktop-choice", .{home()});
}
fn roomRunning() bool {
    var b: [32]u8 = undefined;
    return std.mem.startsWith(u8, readFile("/run/zigos/desktop", &b), "den-room");
}
fn onDesktopChoice(w: *c.GtkWidget, _: ?*anyopaque) callconv(.c) void {
    const i = c.gtk_combo_box_get_active(@ptrCast(w));
    if (i < 0 or i >= desktop_vals.len) return;
    _ = writeFile(choicePath(), fmtZ("{s}\n", .{desktop_vals[@intCast(i)]}));
    c.gtk_widget_set_sensitive(desktop_btn, @intFromBool((i == 1) != roomRunning()));
}
fn onDesktopSwitch(_: *c.GtkWidget, _: ?*anyopaque) callconv(.c) void {
    const d = c.gtk_message_dialog_new(@ptrCast(window), c.GTK_DIALOG_MODAL, c.GTK_MESSAGE_QUESTION, c.GTK_BUTTONS_NONE, "Switch the desktop now?").?;
    c.gtk_message_dialog_format_secondary_text(@ptrCast(d), "All open programs will close. Save your work first.");
    _ = c.gtk_dialog_add_button(@ptrCast(d), "Not now", c.GTK_RESPONSE_CANCEL);
    _ = c.gtk_dialog_add_button(@ptrCast(d), "Switch now", c.GTK_RESPONSE_ACCEPT);
    const r = c.gtk_dialog_run(@ptrCast(d));
    c.gtk_widget_destroy(d);
    if (r == c.GTK_RESPONSE_ACCEPT) runBg("/usr/bin/zigos-desktop --switch");
}
fn desktopCard(p: *c.GtkWidget) void {
    if (!exists("/usr/bin/den-room-session")) return;
    const dc = card(p, "Desktop");
    var nb: [256]u8 = undefined;
    const note = std.mem.trim(u8, readFile("/run/zigos/desktop-note", &nb), " \n");
    if (note.len > 0) {
        c.gtk_box_pack_start(B(dc), label(note, "rowtext"), 0, 0, 0);
        std.fs.deleteFileAbsolute("/run/zigos/desktop-note") catch {};
    }
    const cb = c.gtk_combo_box_text_new().?;
    c.gtk_combo_box_text_append_text(@ptrCast(cb), "Zig OS (original)");
    c.gtk_combo_box_text_append_text(@ptrCast(cb), "Den Penthouse Room");
    var b: [32]u8 = undefined;
    const room = std.mem.startsWith(u8, readFile(choicePath(), &b), "den-room");
    c.gtk_combo_box_set_active(@ptrCast(cb), @intFromBool(room));
    _ = row(dc, "Desktop to use", "Room comes with Den Penthouse for files and Den Text Editor for text.", cb);
    desktop_btn = button("Switch now...", &onDesktopSwitch, null, false);
    c.gtk_widget_set_sensitive(desktop_btn, @intFromBool(room != roomRunning()));
    _ = row(dc, "Change it now", "Otherwise it changes the next time the computer starts.", desktop_btn);
    sig(cb, "changed", &onDesktopChoice, null);
}

fn buildPersonalize() *c.GtkWidget {
    const p = page("Personalize", "Desktop, background picture and desktop icons");
    desktopCard(p);
    const bg = card(p, "Background");
    const flow = c.gtk_flow_box_new().?;
    c.gtk_flow_box_set_selection_mode(@ptrCast(flow), c.GTK_SELECTION_NONE);
    c.gtk_flow_box_set_max_children_per_line(@ptrCast(flow), 4);
    c.gtk_flow_box_set_homogeneous(@ptrCast(flow), 0);
    c.gtk_widget_set_halign(flow, c.GTK_ALIGN_START);
    c.gtk_flow_box_set_column_spacing(@ptrCast(flow), 10);
    c.gtk_flow_box_set_row_spacing(@ptrCast(flow), 10);
    addThumbs(flow, "/usr/share/zigos/wallpapers");
    addThumbs(flow, std.fmt.allocPrint(alloc, "{s}/Pictures", .{home()}) catch "/root/Pictures");
    c.gtk_box_pack_start(B(bg), flow, 0, 0, 0);
    const h = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 12).?;
    c.gtk_box_pack_start(B(h), button("Browse for a picture...", &onBrowseWallpaper, null, false), 0, 0, 0);
    wp_status = label("Pictures in your Pictures folder show up here too.", "hint");
    c.gtk_box_pack_start(B(h), wp_status, 0, 0, 0);
    c.gtk_box_pack_start(B(bg), h, 0, 0, 0);

    const ic = card(p, "Desktop icons");
    var vb: [16]u8 = undefined;
    const cur = confGet("icon_size", &vb);
    const sizes = [_][*:0]const u8{ "small", "medium", "large" };
    const names = [_][*:0]const u8{ "Small", "Medium", "Large" };
    const hb = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 6).?;
    var group: ?*c.GtkWidget = null;
    for (sizes, names) |s, n| {
        const r = if (group) |g| c.gtk_radio_button_new_with_label_from_widget(@ptrCast(g), n).? else c.gtk_radio_button_new_with_label(null, n).?;
        group = r;
        c.gtk_toggle_button_set_mode(@ptrCast(r), 0); // look like a segmented button
        addClass(r, "seg");
        if (std.mem.eql(u8, span(s), if (cur.len > 0) cur else "medium")) c.gtk_toggle_button_set_active(@ptrCast(r), 1);
        sig(r, "toggled", &onIconSize, @ptrCast(@constCast(s)));
        c.gtk_box_pack_start(B(hb), r, 0, 0, 0);
    }
    _ = row(ic, "Icon size", "Also on the desktop: right-click > View", hb);
    var sb: [8]u8 = undefined;
    _ = row(ic, "Show My PC", "", toggle(!std.mem.eql(u8, confGet("show_computer", &sb), "0"), &onShowIcon, @ptrCast(@constCast("show_computer"))));
    _ = row(ic, "Show Recycle Bin", "", toggle(!std.mem.eql(u8, confGet("show_trash", &sb), "0"), &onShowIcon, @ptrCast(@constCast("show_trash"))));
    _ = row(ic, "Add, rename or remove icons", "Right-click the desktop for New > Folder or Shortcut. Right-click an icon to rename or delete it. Files you save in your Desktop folder show up there too.", null);
    return p;
}

// ---------------------------------------------------------------- Display

var bl_dir: []const u8 = "";
var bl_max: f64 = 1;

fn findBacklight() void {
    var d = std.fs.openDirAbsolute("/sys/class/backlight", .{ .iterate = true }) catch return;
    defer d.close();
    var it = d.iterate();
    while (it.next() catch null) |e| {
        const p = std.fmt.allocPrint(alloc, "/sys/class/backlight/{s}", .{e.name}) catch continue;
        if (bl_dir.len == 0 or std.mem.eql(u8, e.name, "intel_backlight")) bl_dir = p;
    }
    if (bl_dir.len == 0) return;
    var b: [32]u8 = undefined;
    bl_max = std.fmt.parseFloat(f64, std.mem.trim(u8, readFile(std.fmt.allocPrint(alloc, "{s}/max_brightness", .{bl_dir}) catch "", &b), " \n")) catch 1;
}
fn onBrightness(r: *c.GtkWidget, _: ?*anyopaque) callconv(.c) void {
    const v = c.gtk_range_get_value(@ptrCast(r));
    var b: [32]u8 = undefined;
    const raw: u64 = @intFromFloat(@max(bl_max * 0.05, bl_max * v / 100));
    _ = writeFile(std.fmt.allocPrint(alloc, "{s}/brightness", .{bl_dir}) catch return, std.fmt.bufPrint(&b, "{d}", .{raw}) catch return);
}
fn slider(val: f64, cb: anytype) *c.GtkWidget {
    const s = c.gtk_scale_new_with_range(c.GTK_ORIENTATION_HORIZONTAL, 0, 100, 1).?;
    c.gtk_scale_set_draw_value(@ptrCast(s), 0);
    c.gtk_range_set_value(@ptrCast(s), val);
    c.gtk_widget_set_size_request(s, 280, -1);
    sig(s, "value-changed", cb, null);
    return s;
}

fn buildDisplay() *c.GtkWidget {
    const p = page("Display", "");
    const cd = card(p, "Screen");
    findBacklight();
    if (bl_dir.len > 0) {
        var b: [32]u8 = undefined;
        const cur = std.fmt.parseFloat(f64, std.mem.trim(u8, readFile(std.fmt.allocPrint(alloc, "{s}/brightness", .{bl_dir}) catch "", &b), " \n")) catch bl_max;
        _ = row(cd, "Brightness", "The brightness keys on the keyboard work too", slider(cur * 100 / bl_max, &onBrightness));
    } else _ = row(cd, "Brightness", "This screen has no brightness control (desktop monitors use their own buttons)", null);
    var rb: [64]u8 = undefined;
    const rc = resolutionCombo();
    _ = row(cd, "Resolution", if (rc != null) "Recommended is the screen's own size; a lower one makes everything bigger" else std.fmt.bufPrint(&rb, "{d} x {d}", .{ screen_w, screen_h }) catch "", rc);
    const tx = card(p, "Text size");
    _ = row(tx, "Font and text size", "Change these on the Fonts page", button("Open Fonts", &onGoto, @ptrCast(@constCast("fonts")), false));
    return p;
}
// Resolution: zdesk lists the first screen's modes in /run/zigos/display-modes
// ("current WxH", "preferred WxH", then one WxH per line). The choice is saved as
// resolution=WxH (or auto) in desktop.conf; zdesk applies it now and at every start.
var res_vals: [48][:0]const u8 = undefined;
var n_res: usize = 0;
var res_combo: *c.GtkWidget = undefined;
var res_prev: [32]u8 = undefined;
var res_prev_len: usize = 0;
var res_dialog: ?*c.GtkWidget = null;
var res_secs: u32 = 0;
var res_label: *c.GtkWidget = undefined;

fn resolutionCombo() ?*c.GtkWidget {
    var buf: [8192]u8 = undefined;
    const t = readFile("/run/zigos/display-modes", &buf);
    if (t.len == 0) return null;
    var cur: []const u8 = "";
    var pref: []const u8 = "";
    const cb = c.gtk_combo_box_text_new().?;
    n_res = 0;
    var it = std.mem.splitScalar(u8, t, '\n');
    while (it.next()) |l| {
        if (std.mem.startsWith(u8, l, "current ")) {
            cur = l[8..];
            continue;
        }
        if (std.mem.startsWith(u8, l, "preferred ")) {
            pref = l[10..];
            res_vals[0] = "auto";
            c.gtk_combo_box_text_append_text(@ptrCast(cb), fmtZ("{s}  (recommended)", .{pref}).ptr);
            n_res = 1;
            continue;
        }
        if (l.len == 0 or n_res >= res_vals.len) continue;
        if (std.mem.eql(u8, l, pref)) continue;
        res_vals[n_res] = dupZ(l);
        c.gtk_combo_box_text_append_text(@ptrCast(cb), res_vals[n_res].ptr);
        n_res += 1;
    }
    if (n_res < 2) return null;
    var vb: [32]u8 = undefined;
    const saved = confGet("resolution", &vb);
    var active: usize = 0;
    for (res_vals[1..n_res], 1..) |v, i| if (std.mem.eql(u8, v, cur) and !std.mem.eql(u8, cur, pref)) {
        active = i;
    };
    _ = saved;
    refreshing = true;
    c.gtk_combo_box_set_active(@ptrCast(cb), @intCast(active));
    refreshing = false;
    res_combo = cb;
    sig(cb, "changed", &onResolution, null);
    return cb;
}

fn onResolution(cb: *c.GtkWidget, _: ?*anyopaque) callconv(.c) void {
    if (refreshing) return;
    const i = c.gtk_combo_box_get_active(@ptrCast(cb));
    if (i < 0 or @as(usize, @intCast(i)) >= n_res) return;
    var vb: [32]u8 = undefined;
    const prev = confGet("resolution", &vb);
    res_prev_len = @min(prev.len, res_prev.len);
    @memcpy(res_prev[0..res_prev_len], prev[0..res_prev_len]);
    if (res_prev_len == 0) {
        @memcpy(res_prev[0..4], "auto");
        res_prev_len = 4;
    }
    confSet("resolution", res_vals[@intCast(i)]);
    pokeDesktop("resolution");
    askKeepResolution();
}

fn askKeepResolution() void {
    if (res_dialog) |d| c.gtk_widget_destroy(d);
    const d = c.gtk_dialog_new().?;
    res_dialog = d;
    c.gtk_window_set_title(@ptrCast(d), "Display");
    c.gtk_window_set_transient_for(@ptrCast(d), @ptrCast(window));
    c.gtk_window_set_modal(@ptrCast(d), 1);
    _ = c.gtk_dialog_add_button(@ptrCast(d), "Revert", 0);
    _ = c.gtk_dialog_add_button(@ptrCast(d), "Keep changes", 1);
    const area = c.gtk_dialog_get_content_area(@ptrCast(d));
    res_secs = 15;
    res_label = c.gtk_label_new("").?;
    c.gtk_widget_set_margin_start(res_label, 20);
    c.gtk_widget_set_margin_end(res_label, 20);
    c.gtk_widget_set_margin_top(res_label, 16);
    c.gtk_widget_set_margin_bottom(res_label, 16);
    c.gtk_container_add(@ptrCast(area), res_label);
    updateKeepLabel();
    sig(d, "response", &onKeepResponse, null);
    c.gtk_widget_show_all(d);
    _ = c.g_timeout_add_seconds(1, &onKeepTick, null);
}
fn updateKeepLabel() void {
    c.gtk_label_set_text(@ptrCast(res_label), fmtZ("Keep this resolution?\nGoing back to the previous one in {d} seconds.", .{res_secs}).ptr);
}
fn onKeepTick(_: ?*anyopaque) callconv(.c) c.gboolean {
    if (res_dialog == null) return 0;
    if (res_secs <= 1) {
        revertResolution();
        return 0;
    }
    res_secs -= 1;
    updateKeepLabel();
    return 1;
}
fn onKeepResponse(_: *c.GtkWidget, resp: c.gint, _: ?*anyopaque) callconv(.c) void {
    if (resp == 1) {
        if (res_dialog) |d| c.gtk_widget_destroy(d);
        res_dialog = null;
    } else revertResolution();
}
fn revertResolution() void {
    if (res_dialog) |d| c.gtk_widget_destroy(d);
    res_dialog = null;
    confSet("resolution", res_prev[0..res_prev_len]);
    pokeDesktop("resolution");
    refreshing = true;
    var active: usize = 0;
    for (res_vals[0..n_res], 0..) |v, i| if (std.mem.eql(u8, v, res_prev[0..res_prev_len])) {
        active = i;
    };
    c.gtk_combo_box_set_active(@ptrCast(res_combo), @intCast(active));
    refreshing = false;
}

fn onGoto(_: *c.GtkWidget, data: ?*anyopaque) callconv(.c) void {
    const name = span(@ptrCast(data));
    for (page_names[0..n_pages], 0..) |n, i| if (std.mem.eql(u8, n, name)) showPage(i);
}

// ---------------------------------------------------------------- Sound

var vol_scale: *c.GtkWidget = undefined;
var mic_scale: *c.GtkWidget = undefined;
var out_box: *c.GtkWidget = undefined;
var in_box: *c.GtkWidget = undefined;
var snd_status: *c.GtkWidget = undefined;
var refreshing = false;

fn wpVolume(target: []const u8) ?f64 {
    const o = capture(std.fmt.allocPrint(alloc, "wpctl get-volume {s}", .{target}) catch return null);
    // "Volume: 0.40" (+ " [MUTED]")
    const i = std.mem.indexOf(u8, o, "Volume:") orelse return null;
    const rest = std.mem.trim(u8, o[i + 7 ..], " \n");
    const sp = std.mem.indexOfAny(u8, rest, " \n") orelse rest.len;
    return std.fmt.parseFloat(f64, rest[0..sp]) catch null;
}
fn onVol(r: *c.GtkWidget, _: ?*anyopaque) callconv(.c) void {
    if (refreshing) return;
    const v = c.gtk_range_get_value(@ptrCast(r));
    runBg(std.fmt.allocPrint(alloc, "wpctl set-mute @DEFAULT_AUDIO_SINK@ 0; wpctl set-volume @DEFAULT_AUDIO_SINK@ {d:.2}", .{v / 100}) catch return);
}
fn onMic(r: *c.GtkWidget, _: ?*anyopaque) callconv(.c) void {
    if (refreshing) return;
    const v = c.gtk_range_get_value(@ptrCast(r));
    runBg(std.fmt.allocPrint(alloc, "wpctl set-mute @DEFAULT_AUDIO_SOURCE@ 0; wpctl set-volume @DEFAULT_AUDIO_SOURCE@ {d:.2}", .{v / 100}) catch return);
}

const Dev = struct { id: u32, name: []const u8, default: bool };

/// Parse the Audio > Sinks / Sources part of `wpctl status`.
fn wpDevices(want: []const u8, out: []Dev) usize {
    const text = capture("wpctl status");
    var lines = std.mem.splitScalar(u8, text, '\n');
    var in_audio = false;
    var in_sec = false;
    var n: usize = 0;
    while (lines.next()) |raw| {
        if (std.mem.startsWith(u8, raw, "Audio")) in_audio = true;
        if (std.mem.startsWith(u8, raw, "Video") or std.mem.startsWith(u8, raw, "Settings")) in_audio = false;
        if (!in_audio) continue;
        if (std.mem.indexOf(u8, raw, "Sinks:") != null or std.mem.indexOf(u8, raw, "Sources:") != null or std.mem.indexOf(u8, raw, "Filters:") != null or std.mem.indexOf(u8, raw, "Streams:") != null or std.mem.indexOf(u8, raw, "Devices:") != null) {
            in_sec = std.mem.indexOf(u8, raw, want) != null;
            continue;
        }
        if (!in_sec) continue;
        // " │  *   47. Built-in Audio Analog Stereo     [vol: 0.40]"
        var l = std.mem.trim(u8, raw, " \t");
        // drop box-drawing characters (UTF-8, 3 bytes each) and spaces
        while (l.len > 0 and (l[0] == ' ' or l[0] >= 0x80)) l = l[1..];
        const def = l.len > 0 and l[0] == '*';
        if (def) l = std.mem.trimLeft(u8, l[1..], " ");
        const dot = std.mem.indexOfScalar(u8, l, '.') orelse {
            if (l.len == 0) in_sec = false;
            continue;
        };
        const id = std.fmt.parseInt(u32, l[0..dot], 10) catch continue;
        var name = std.mem.trim(u8, l[dot + 1 ..], " ");
        if (std.mem.indexOf(u8, name, "[vol:")) |v| name = std.mem.trim(u8, name[0..v], " ");
        if (n < out.len) {
            out[n] = .{ .id = id, .name = name, .default = def };
            n += 1;
        }
    }
    return n;
}

fn onDevPick(b: *c.GtkWidget, data: ?*anyopaque) callconv(.c) void {
    if (refreshing or c.gtk_toggle_button_get_active(@ptrCast(b)) == 0) return;
    runBg(std.fmt.allocPrint(alloc, "wpctl set-default {d}", .{@intFromPtr(data)}) catch return);
}

fn fillDevices(box: *c.GtkWidget, want: []const u8, empty: []const u8) void {
    const kids = c.gtk_container_get_children(@ptrCast(box));
    var k = kids;
    while (k != null) : (k = k.*.next) c.gtk_widget_destroy(@ptrCast(@alignCast(k.*.data)));
    c.g_list_free(kids);
    var devs: [12]Dev = undefined;
    const n = wpDevices(want, &devs);
    if (n == 0) {
        c.gtk_box_pack_start(B(box), label(empty, "hint"), 0, 0, 0);
    }
    var group: ?*c.GtkWidget = null;
    for (devs[0..n]) |d| {
        const nz = dupZ(d.name);
        const r = if (group) |g| c.gtk_radio_button_new_with_label_from_widget(@ptrCast(g), nz.ptr).? else c.gtk_radio_button_new_with_label(null, nz.ptr).?;
        group = r;
        if (d.default) c.gtk_toggle_button_set_active(@ptrCast(r), 1);
        sig(r, "toggled", &onDevPick, @ptrFromInt(d.id));
        c.gtk_box_pack_start(B(box), r, 0, 0, 0);
    }
    c.gtk_widget_show_all(box);
}

fn refreshSound() void {
    refreshing = true;
    defer refreshing = false;
    _ = capture("zigos-sound wait"); // sound starts when first needed
    if (wpVolume("@DEFAULT_AUDIO_SINK@")) |v| c.gtk_range_set_value(@ptrCast(vol_scale), v * 100);
    if (wpVolume("@DEFAULT_AUDIO_SOURCE@")) |v| c.gtk_range_set_value(@ptrCast(mic_scale), v * 100);
    fillDevices(out_box, "Sinks:", "No speakers or headphones found. Check Drivers.");
    fillDevices(in_box, "Sources:", "No microphone found.");
}

/// A short two-tone chime as a WAV in /tmp, so the test needs no sound files.
fn writeChime(path: []const u8) bool {
    const rate = 48000;
    const n = rate * 9 / 10;
    var data = alloc.alloc(u8, 44 + n * 2) catch return false;
    defer alloc.free(data);
    const hdr = "RIFF\x00\x00\x00\x00WAVEfmt \x10\x00\x00\x00\x01\x00\x01\x00\x80\xbb\x00\x00\x00\x77\x01\x00\x02\x00\x10\x00data\x00\x00\x00\x00";
    @memcpy(data[0..44], hdr);
    std.mem.writeInt(u32, data[4..8], @intCast(36 + n * 2), .little);
    std.mem.writeInt(u32, data[40..44], @intCast(n * 2), .little);
    for (0..n) |i| {
        const t: f64 = @as(f64, @floatFromInt(i)) / rate;
        const f: f64 = if (t < 0.45) 660 else 880;
        const seg = if (t < 0.45) t else t - 0.45;
        const env = @min(1.0, seg * 40) * @exp(-seg * 6);
        const v: i16 = @intFromFloat(std.math.sin(2 * std.math.pi * f * t) * env * 12000);
        std.mem.writeInt(i16, data[44 + i * 2 ..][0..2], v, .little);
    }
    return writeFile(path, data);
}
fn onTestSound(_: *c.GtkWidget, _: ?*anyopaque) callconv(.c) void {
    if (writeChime("/tmp/zsettings-chime.wav")) runBg("pw-play /tmp/zsettings-chime.wav");
    setLabel(snd_status, "Playing a test sound...");
}
fn onTestMic(_: *c.GtkWidget, _: ?*anyopaque) callconv(.c) void {
    setLabel(snd_status, "Recording 4 seconds: say something, then you will hear it back.");
    runBg("rm -f /tmp/zsettings-mic.wav; timeout 4 pw-record /tmp/zsettings-mic.wav; pw-play /tmp/zsettings-mic.wav");
}

fn buildSound() *c.GtkWidget {
    const p = page("Sound", "");
    const o = card(p, "Output");
    vol_scale = slider(50, &onVol);
    _ = row(o, "Volume", "", vol_scale);
    out_box = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 4).?;
    _ = row(o, "Play sound through", "", null);
    c.gtk_box_pack_start(B(o), out_box, 0, 0, 0);
    const i = card(p, "Input");
    mic_scale = slider(50, &onMic);
    _ = row(i, "Microphone volume", "", mic_scale);
    in_box = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 4).?;
    _ = row(i, "Microphone", "", null);
    c.gtk_box_pack_start(B(i), in_box, 0, 0, 0);
    const t = card(p, "Test");
    const h = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 10).?;
    c.gtk_box_pack_start(B(h), button("Play test sound", &onTestSound, null, true), 0, 0, 0);
    c.gtk_box_pack_start(B(h), button("Test microphone", &onTestMic, null, false), 0, 0, 0);
    c.gtk_box_pack_start(B(t), h, 0, 0, 0);
    snd_status = label("", "hint");
    c.gtk_box_pack_start(B(t), snd_status, 0, 0, 0);
    return p;
}

// ---------------------------------------------------------------- Network

var net_box: *c.GtkWidget = undefined;

fn netKind(name: []const u8, buf: []u8) []const u8 {
    if (exists(std.fmt.bufPrint(buf, "/sys/class/net/{s}/wireless", .{name}) catch "")) return "Wi-Fi";
    const drv = std.posix.readlink(std.fmt.bufPrint(buf, "/sys/class/net/{s}/device/driver", .{name}) catch "", buf[200..]) catch return "Network cable";
    const base = std.fs.path.basename(drv);
    if (std.mem.indexOf(u8, base, "rndis") != null or std.mem.indexOf(u8, base, "cdc") != null or std.mem.indexOf(u8, base, "ipheth") != null)
        return "Phone (USB tethering)";
    return "Network cable";
}

fn refreshNetwork() void {
    const kids = c.gtk_container_get_children(@ptrCast(net_box));
    var k = kids;
    while (k != null) : (k = k.*.next) c.gtk_widget_destroy(@ptrCast(@alignCast(k.*.data)));
    c.g_list_free(kids);
    const ifc = capture("ifconfig");
    var d = std.fs.openDirAbsolute("/sys/class/net", .{ .iterate = true }) catch return;
    defer d.close();
    var it = d.iterate();
    var any = false;
    while (it.next() catch null) |e| {
        if (std.mem.eql(u8, e.name, "lo")) continue;
        // virtual interfaces (sit0 tunnels, hwsim0...) have no device link: not worth showing
        if (!exists(std.fmt.allocPrint(alloc, "/sys/class/net/{s}/device", .{e.name}) catch "")) continue;
        var kb: [400]u8 = undefined;
        const kind = netKind(e.name, &kb);
        // ifconfig lines: "eth0     up    10.0.2.15"
        var ip: []const u8 = "";
        var lines = std.mem.splitScalar(u8, ifc, '\n');
        while (lines.next()) |l| {
            var f = std.mem.tokenizeScalar(u8, l, ' ');
            const nm = f.next() orelse continue;
            if (!std.mem.eql(u8, nm, e.name)) continue;
            _ = f.next();
            ip = f.next() orelse "";
        }
        var cb: [8]u8 = undefined;
        const carrier = std.mem.trim(u8, readFile(std.fmt.allocPrint(alloc, "/sys/class/net/{s}/carrier", .{e.name}) catch "", &cb), " \n");
        const state = if (ip.len > 0 and !std.mem.eql(u8, ip, "-"))
            std.fmt.allocPrint(alloc, "Connected  ({s})", .{ip}) catch ""
        else if (std.mem.eql(u8, carrier, "1")) "Getting an address..." else "Not connected";
        _ = row(net_box, std.fmt.allocPrint(alloc, "{s}  -  {s}", .{ kind, e.name }) catch "", state, null);
        any = true;
    }
    if (!any) _ = row(net_box, "No network hardware found", "Open Drivers to see if a driver is missing.", null);
    c.gtk_widget_show_all(net_box);
}
fn onPanel(_: *c.GtkWidget, data: ?*anyopaque) callconv(.c) void {
    pokeDesktop(span(@ptrCast(data)));
}
fn onRefreshNet(_: *c.GtkWidget, _: ?*anyopaque) callconv(.c) void {
    refreshNetwork();
}

fn buildNetwork() *c.GtkWidget {
    const p = page("Network", "");
    const w = card(p, "Wi-Fi");
    _ = row(w, "Connect to a Wi-Fi network", "Opens the network list at the top right of the screen", button("Choose network", &onPanel, @ptrCast(@constCast("wifi")), true));
    const s = card(p, "Connections");
    net_box = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 8).?;
    c.gtk_box_pack_start(B(s), net_box, 0, 0, 0);
    c.gtk_box_pack_start(B(s), button("Refresh", &onRefreshNet, null, false), 0, 0, 0);
    const t = card(p, "No Wi-Fi driver yet?");
    _ = row(t, "Plug in a network cable, or connect your phone with a USB cable and turn on USB tethering in the phone's settings.", "Zig OS connects to these by itself. Then open Drivers to download what's missing.", null);
    return p;
}

// ---------------------------------------------------------------- Bluetooth

var bt_switch: *c.GtkWidget = undefined;
var bt_status: *c.GtkWidget = undefined;

fn refreshBt() void {
    refreshing = true;
    defer refreshing = false;
    runBg("zigos-sound wait"); // headphones and speakers can only connect while sound runs
    const o = capture("bluetoothctl show");
    const powered = std.mem.eql(u8, field(o, "Powered"), "yes");
    const present = std.mem.indexOf(u8, o, "Controller") != null;
    c.gtk_switch_set_active(@ptrCast(bt_switch), @intFromBool(powered));
    c.gtk_widget_set_sensitive(bt_switch, @intFromBool(present));
    setLabel(bt_status, if (!present) "No Bluetooth adapter found. Open Drivers to check." else if (powered) "On" else "Off");
}
fn onBtSwitch(s: *c.GtkWidget, _: ?*anyopaque) callconv(.c) void {
    if (refreshing) return;
    const on = c.gtk_switch_get_active(@ptrCast(s)) != 0;
    _ = capture(if (on) "rfkill unblock bluetooth 2>/dev/null; bluetoothctl power on" else "bluetoothctl power off");
    refreshBt();
}

fn buildBluetooth() *c.GtkWidget {
    const p = page("Bluetooth", "");
    const cd = card(p, "");
    bt_switch = toggle(false, &onBtSwitch, null);
    const r = row(cd, "Bluetooth", "", bt_switch);
    _ = r;
    bt_status = label("", "hint");
    c.gtk_box_pack_start(B(cd), bt_status, 0, 0, 0);
    _ = row(cd, "Add a mouse, headphones or speaker", "Opens the device list at the top right of the screen", button("Add a device", &onPanel, @ptrCast(@constCast("bluetooth")), true));
    return p;
}

// ---------------------------------------------------------------- Drivers

fn buildDrivers() *c.GtkWidget {
    const p = page("Drivers", "Zig OS finds and loads drivers by itself.");
    const cd = card(p, "");
    _ = row(cd, "See every device and its driver", "If something needs extra files (for example Wi-Fi firmware), the list offers to download them.", button("Open Drivers", &onPanel, @ptrCast(@constCast("drivers")), true));
    return p;
}

// ---------------------------------------------------------------- Fonts

var font_status: *c.GtkWidget = undefined;
var font_list: *c.GtkWidget = undefined;

fn gtkIni() [:0]u8 {
    return fmtZ("{s}/.config/gtk-3.0/settings.ini", .{home()});
}
fn currentFont() [:0]const u8 {
    var name: [*c]u8 = null;
    c.g_object_get(c.gtk_settings_get_default(), "gtk-font-name", &name, @as(?*anyopaque, null));
    return if (name != null) dupZ(span(name)) else "Sans 10";
}
fn onFontSet(b: *c.GtkWidget, _: ?*anyopaque) callconv(.c) void {
    const f = c.gtk_font_chooser_get_font(@ptrCast(b));
    if (f == null) return;
    defer c.g_free(f);
    // keep other settings in the file
    var fb: [4096]u8 = undefined;
    const old = readFile(gtkIni(), &fb);
    var out: std.ArrayList(u8) = .empty;
    out.appendSlice(alloc, "[Settings]\n") catch {};
    var lines = std.mem.splitScalar(u8, old, '\n');
    while (lines.next()) |l| {
        if (l.len == 0 or std.mem.startsWith(u8, l, "[Settings]") or std.mem.startsWith(u8, l, "gtk-font-name")) continue;
        out.print(alloc, "{s}\n", .{l}) catch {};
    }
    out.print(alloc, "gtk-font-name={s}\n", .{span(f)}) catch {};
    _ = writeFile(gtkIni(), out.items);
    c.g_object_set(c.gtk_settings_get_default(), "gtk-font-name", f, @as(?*anyopaque, null));
    setLabel(font_status, "Font changed. Apps you open from now on use it.");
}

fn installFont(path: []const u8) bool {
    const lower = std.ascii.allocLowerString(alloc, path) catch return false;
    if (!(std.mem.endsWith(u8, lower, ".ttf") or std.mem.endsWith(u8, lower, ".otf") or std.mem.endsWith(u8, lower, ".ttc"))) return false;
    const dir = std.fmt.allocPrint(alloc, "{s}/.local/share/fonts", .{home()}) catch return false;
    std.fs.cwd().makePath(dir) catch return false;
    const dst = std.fmt.allocPrint(alloc, "{s}/{s}", .{ dir, std.fs.path.basename(path) }) catch return false;
    std.fs.copyFileAbsolute(path, dst, .{}) catch return false;
    _ = capture("fc-cache -f");
    return true;
}
fn onInstallFont(_: *c.GtkWidget, _: ?*anyopaque) callconv(.c) void {
    const dlg = c.gtk_file_chooser_dialog_new("Choose a font file", @ptrCast(window), c.GTK_FILE_CHOOSER_ACTION_OPEN, "Cancel", c.GTK_RESPONSE_CANCEL, "Install", c.GTK_RESPONSE_ACCEPT, @as(?*anyopaque, null)).?;
    const filt = c.gtk_file_filter_new();
    c.gtk_file_filter_set_name(filt, "Fonts (.ttf, .otf)");
    c.gtk_file_filter_add_pattern(filt, "*.[tT][tT][fF]");
    c.gtk_file_filter_add_pattern(filt, "*.[oO][tT][fF]");
    c.gtk_file_filter_add_pattern(filt, "*.[tT][tT][cC]");
    c.gtk_file_chooser_add_filter(@ptrCast(dlg), filt);
    c.gtk_file_chooser_set_select_multiple(@ptrCast(dlg), 1);
    if (c.gtk_dialog_run(@ptrCast(dlg)) == c.GTK_RESPONSE_ACCEPT) {
        const files = c.gtk_file_chooser_get_filenames(@ptrCast(dlg));
        var ok: usize = 0;
        var l = files;
        while (l != null) : (l = l.*.next) {
            const p: [*:0]u8 = @ptrCast(l.*.data);
            if (installFont(span(p))) ok += 1;
            c.g_free(l.*.data);
        }
        c.g_slist_free(files);
        setLabel(font_status, if (ok > 0) "Font installed. Apps you open from now on can use it." else "That file is not a font Zig OS can install.");
        fillFontList();
    }
    c.gtk_widget_destroy(dlg);
}

fn fillFontList() void {
    const kids = c.gtk_container_get_children(@ptrCast(font_list));
    var k = kids;
    while (k != null) : (k = k.*.next) c.gtk_widget_destroy(@ptrCast(@alignCast(k.*.data)));
    c.g_list_free(kids);
    const ctx = c.gtk_widget_get_pango_context(window);
    var fams: [*c]?*c.PangoFontFamily = null;
    var n: c_int = 0;
    c.pango_context_list_families(ctx, @ptrCast(&fams), &n);
    var names: std.ArrayList([]const u8) = .empty;
    for (0..@intCast(n)) |i| {
        const nm = span(c.pango_font_family_get_name(fams[i]));
        if (std.mem.eql(u8, nm, "Monospace") or std.mem.eql(u8, nm, "Sans") or std.mem.eql(u8, nm, "Serif") or std.mem.eql(u8, nm, "System-ui")) continue;
        names.append(alloc, nm) catch {};
    }
    c.g_free(@ptrCast(fams));
    std.mem.sort([]const u8, names.items, {}, struct {
        fn lt(_: void, a: []const u8, b: []const u8) bool {
            return std.ascii.lessThanIgnoreCase(a, b);
        }
    }.lt);
    for (names.items) |nm| {
        const esc = c.g_markup_escape_text(nm.ptr, @intCast(nm.len));
        const mk = fmtZ("<span font_family=\"{s}\" size=\"large\">{s}</span>   <span alpha=\"60%\" font_family=\"{s}\">The quick brown fox jumps over the lazy dog</span>", .{ span(esc), span(esc), span(esc) });
        c.g_free(esc);
        const l = c.gtk_label_new(null).?;
        c.gtk_label_set_markup(@ptrCast(l), mk.ptr);
        c.gtk_label_set_xalign(@ptrCast(l), 0);
        c.gtk_label_set_ellipsize(@ptrCast(l), c.PANGO_ELLIPSIZE_END);
        addClass(l, "fontrow");
        c.gtk_box_pack_start(B(font_list), l, 0, 0, 0);
    }
    c.gtk_widget_show_all(font_list);
}

fn buildFonts() *c.GtkWidget {
    const p = page("Fonts", "");
    const cd = card(p, "Font for menus and windows");
    const fb = c.gtk_font_button_new_with_font(currentFont().ptr).?;
    c.gtk_font_button_set_use_font(@ptrCast(fb), 1);
    c.gtk_font_button_set_use_size(@ptrCast(fb), 0);
    c.gtk_font_chooser_set_level(@ptrCast(fb), c.GTK_FONT_CHOOSER_LEVEL_FAMILY | c.GTK_FONT_CHOOSER_LEVEL_SIZE);
    sig(fb, "font-set", &onFontSet, null);
    _ = row(cd, "Font and size", "Pick a bigger size to make text easier to read", fb);
    font_status = label("", "hint");
    c.gtk_box_pack_start(B(cd), font_status, 0, 0, 0);
    const inst = card(p, "Installed fonts");
    _ = row(inst, "Add a font", "Downloaded .ttf or .otf files", button("Install a font...", &onInstallFont, null, true));
    font_list = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 2).?;
    c.gtk_box_pack_start(B(inst), font_list, 0, 0, 0);
    return p;
}

// ---------------------------------------------------------------- Date & time

var tz_combo: *c.GtkWidget = undefined;
var time_label: *c.GtkWidget = undefined;
var tz_list: std.ArrayList([:0]const u8) = .empty;

fn scanZones(dir: []const u8, prefix: []const u8) void {
    var d = std.fs.openDirAbsolute(dir, .{ .iterate = true }) catch return;
    defer d.close();
    var it = d.iterate();
    while (it.next() catch null) |e| {
        if (e.name[0] < 'A' or e.name[0] > 'Z') continue;
        const name = std.fmt.allocPrint(alloc, "{s}{s}", .{ prefix, e.name }) catch continue;
        if (e.kind == .directory) {
            if (prefix.len == 0 and !(std.mem.eql(u8, e.name, "Africa") or std.mem.eql(u8, e.name, "America") or std.mem.eql(u8, e.name, "Antarctica") or std.mem.eql(u8, e.name, "Asia") or std.mem.eql(u8, e.name, "Atlantic") or std.mem.eql(u8, e.name, "Australia") or std.mem.eql(u8, e.name, "Europe") or std.mem.eql(u8, e.name, "Indian") or std.mem.eql(u8, e.name, "Pacific"))) continue;
            scanZones(std.fmt.allocPrint(alloc, "{s}/{s}", .{ dir, e.name }) catch continue, std.fmt.allocPrint(alloc, "{s}/", .{name}) catch continue);
        } else if (prefix.len > 0 or std.mem.eql(u8, e.name, "UTC")) {
            tz_list.append(alloc, dupZ(name)) catch {};
        }
    }
}
fn currentZone() []const u8 {
    var b: [256]u8 = undefined;
    const t = std.posix.readlink("/etc/localtime", &b) catch return "UTC";
    const i = std.mem.indexOf(u8, t, "zoneinfo/") orelse return "UTC";
    return alloc.dupe(u8, t[i + 9 ..]) catch "UTC";
}
fn onZone(cb: *c.GtkWidget, _: ?*anyopaque) callconv(.c) void {
    if (refreshing) return;
    const z = c.gtk_combo_box_text_get_active_text(@ptrCast(cb));
    if (z == null) return;
    defer c.g_free(z);
    const target = std.fmt.allocPrint(alloc, "/usr/share/zoneinfo/{s}", .{span(z)}) catch return;
    std.fs.deleteFileAbsolute("/etc/localtime") catch {};
    std.posix.symlink(target, "/etc/localtime") catch {
        _ = capture(std.fmt.allocPrint(alloc, "zoo ln -sf {s} /etc/localtime", .{target}) catch return);
    };
    _ = writeFile("/etc/timezone", std.fmt.allocPrint(alloc, "{s}\n", .{span(z)}) catch "");
    c.tzset();
    pokeDesktop(null);
    updateTime();
}
fn on24(s: *c.GtkWidget, _: ?*anyopaque) callconv(.c) void {
    confSet("clock24", if (c.gtk_switch_get_active(@ptrCast(s)) != 0) "1" else "0");
    pokeDesktop(null);
    updateTime();
}
fn updateTime() void {
    // re-read the zone after a change
    _ = c.setenv("TZ", ":/etc/localtime", 1);
    c.tzset();
    _ = c.unsetenv("TZ");
    c.tzset();
    var t: c.time_t = c.time(null);
    var tmv: c.struct_tm = undefined;
    _ = c.localtime_r(&t, &tmv);
    var b: [64]u8 = undefined;
    const n = c.strftime(&b, b.len, "%A %d %B %Y,  %H:%M", &tmv);
    setLabel(time_label, b[0..n]);
}
fn onTick(_: ?*anyopaque) callconv(.c) c.gboolean {
    updateTime();
    return 1;
}

fn buildTime() *c.GtkWidget {
    const p = page("Date & time", "");
    const cd = card(p, "");
    time_label = label("", "bigtime");
    c.gtk_box_pack_start(B(cd), time_label, 0, 0, 0);
    tz_combo = c.gtk_combo_box_text_new().?;
    scanZones("/usr/share/zoneinfo", "");
    std.mem.sort([:0]const u8, tz_list.items, {}, struct {
        fn lt(_: void, a: [:0]const u8, b: [:0]const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lt);
    const cur = currentZone();
    refreshing = true;
    for (tz_list.items, 0..) |z, i| {
        c.gtk_combo_box_text_append_text(@ptrCast(tz_combo), z.ptr);
        if (std.mem.eql(u8, z, cur)) c.gtk_combo_box_set_active(@ptrCast(tz_combo), @intCast(i));
    }
    refreshing = false;
    c.gtk_combo_box_set_wrap_width(@ptrCast(tz_combo), 3);
    sig(tz_combo, "changed", &onZone, null);
    _ = row(cd, "Time zone", if (tz_list.items.len == 0) "Time zone files are missing on this build" else "", tz_combo);
    var b: [4]u8 = undefined;
    _ = row(cd, "24-hour clock", "", toggle(std.mem.eql(u8, confGet("clock24", &b), "1"), &on24, null));
    updateTime();
    _ = c.g_timeout_add_seconds(20, &onTick, null);
    return p;
}


// ---------------------------------------------------------------- Power & battery

const ConfCombo = struct { key: [:0]const u8, vals: []const [:0]const u8 };
var conf_combos: [12]ConfCombo = undefined;
var n_conf_combos: usize = 0;

fn onConfCombo(w: *c.GtkWidget, data: ?*anyopaque) callconv(.c) void {
    if (refreshing) return;
    const cc: *ConfCombo = @ptrCast(@alignCast(data));
    const i = c.gtk_combo_box_get_active(@ptrCast(w));
    if (i < 0 or @as(usize, @intCast(i)) >= cc.vals.len) return;
    confSet(cc.key, cc.vals[@intCast(i)]);
    pokeDesktop(null);
}

/// A drop-down that stores one desktop.conf key.
fn confCombo(key: [:0]const u8, vals: []const [:0]const u8, names: []const [*:0]const u8, def: []const u8) *c.GtkWidget {
    const cc = &conf_combos[n_conf_combos];
    n_conf_combos += 1;
    cc.* = .{ .key = key, .vals = vals };
    const cb = c.gtk_combo_box_text_new().?;
    var vb: [32]u8 = undefined;
    const curv = confGet(key, &vb);
    const cur = if (curv.len > 0) curv else def;
    refreshing = true;
    for (vals, names, 0..) |v, n, i| {
        c.gtk_combo_box_text_append_text(@ptrCast(cb), n);
        if (std.mem.eql(u8, v, cur)) c.gtk_combo_box_set_active(@ptrCast(cb), @intCast(i));
    }
    refreshing = false;
    sig(cb, "changed", &onConfCombo, cc);
    return cb;
}

var bat_label: *c.GtkWidget = undefined;
var bat_dir: []const u8 = "";

fn findBatteryDir() void {
    var d = std.fs.openDirAbsolute("/sys/class/power_supply", .{ .iterate = true }) catch return;
    defer d.close();
    var it = d.iterate();
    while (it.next() catch null) |e| {
        var tb: [32]u8 = undefined;
        const t = std.mem.trim(u8, readFile(fmtZ("/sys/class/power_supply/{s}/type", .{e.name}), &tb), " \n");
        if (!std.mem.eql(u8, t, "Battery")) continue;
        const sc = std.mem.trim(u8, readFile(fmtZ("/sys/class/power_supply/{s}/scope", .{e.name}), &tb), " \n");
        if (std.mem.eql(u8, sc, "Device")) continue;
        bat_dir = std.fmt.allocPrint(alloc, "/sys/class/power_supply/{s}", .{e.name}) catch return;
        return;
    }
}

fn updateBattery() void {
    if (bat_dir.len == 0) return;
    var b1: [16]u8 = undefined;
    var b2: [32]u8 = undefined;
    var b3: [32]u8 = undefined;
    var b4: [32]u8 = undefined;
    const cap = std.mem.trim(u8, readFile(fmtZ("{s}/capacity", .{bat_dir}), &b1), " \n");
    const st = std.mem.trim(u8, readFile(fmtZ("{s}/status", .{bat_dir}), &b2), " \n");
    // health: full charge now vs. when new
    const fullv = std.mem.trim(u8, readFile(fmtZ("{s}/energy_full", .{bat_dir}), &b3), " \n");
    const design = std.mem.trim(u8, readFile(fmtZ("{s}/energy_full_design", .{bat_dir}), &b4), " \n");
    var health: []const u8 = "";
    var hb: [64]u8 = undefined;
    const f = std.fmt.parseFloat(f64, fullv) catch 0;
    const dz = std.fmt.parseFloat(f64, design) catch 0;
    if (f > 0 and dz > 0) health = std.fmt.bufPrint(&hb, "    Battery health {d:.0}%", .{@min(100.0, f / dz * 100)}) catch "";
    const word = if (std.mem.eql(u8, st, "Charging")) "charging" else if (std.mem.eql(u8, st, "Full") or std.mem.eql(u8, st, "Not charging")) "plugged in" else "on battery";
    setLabel(bat_label, fmtZ("{s}%  ({s}){s}", .{ cap, word, health }));
}
fn onBatTick(_: ?*anyopaque) callconv(.c) c.gboolean {
    updateBattery();
    return 1;
}

fn buildPower() *c.GtkWidget {
    const p = page("Power & battery", "");
    findBatteryDir();
    if (bat_dir.len > 0) {
        const cd = card(p, "Battery");
        bat_label = label("", "bigtime");
        c.gtk_box_pack_start(B(cd), bat_label, 0, 0, 0);
        updateBattery();
        _ = c.g_timeout_add_seconds(20, &onBatTick, null);
    }

    const md = card(p, "Power mode");
    const modes = [_][:0]const u8{ "saver", "balanced", "performance" };
    const mnames = [_][*:0]const u8{ "Battery saver", "Balanced", "Best performance" };
    _ = row(md, "Power mode", "Battery saver makes the battery last longer; Best performance is faster but uses more power.", confCombo("power_mode", &modes, &mnames, "balanced"));

    const lids = [_][:0]const u8{ "sleep", "screenoff", "nothing", "poweroff" };
    const lnames = [_][*:0]const u8{ "Sleep", "Turn off the screen", "Do nothing", "Shut down" };
    const blanks = [_][:0]const u8{ "1", "2", "5", "10", "15", "30", "0" };
    const bnames = [_][*:0]const u8{ "1 minute", "2 minutes", "5 minutes", "10 minutes", "15 minutes", "30 minutes", "Never" };
    const sleeps = [_][:0]const u8{ "5", "10", "15", "30", "60", "0" };
    const snames = [_][*:0]const u8{ "5 minutes", "10 minutes", "15 minutes", "30 minutes", "1 hour", "Never" };

    if (bat_dir.len > 0) {
        const lc = card(p, "When I close the lid");
        _ = row(lc, "On battery", "", confCombo("lid_battery", &lids, &lnames, "sleep"));
        _ = row(lc, "Plugged in", "", confCombo("lid_ac", &lids, &lnames, "sleep"));
        const sb = card(p, "On battery");
        _ = row(sb, "Turn off the screen after", "", confCombo("blank_battery", &blanks, &bnames, "5"));
        _ = row(sb, "Sleep after", "", confCombo("sleep_battery", &sleeps, &snames, "15"));
    }
    const ac = card(p, if (bat_dir.len > 0) "Plugged in" else "Screen and sleep");
    _ = row(ac, "Turn off the screen after", "", confCombo("blank_ac", &blanks, &bnames, "10"));
    _ = row(ac, "Sleep after", "Videos playing full screen keep the screen on.", confCombo("sleep_ac", &sleeps, &snames, "0"));
    return p;
}

// ---------------------------------------------------------------- Accounts

var pw1: *c.GtkWidget = undefined;
var pw2: *c.GtkWidget = undefined;
var acct_status: *c.GtkWidget = undefined;
var acct_name: []const u8 = "root";

fn setPassword(pw: []const u8) bool {
    const argv = [_][]const u8{ "/usr/sbin/zadmin", "passwd", "--stdin", acct_name };
    var ch = std.process.Child.init(&argv, alloc);
    ch.stdin_behavior = .Pipe;
    ch.stdout_behavior = .Ignore;
    ch.stderr_behavior = .Ignore;
    ch.spawn() catch return false;
    ch.stdin.?.writeAll(pw) catch {};
    ch.stdin.?.writeAll("\n") catch {};
    ch.stdin.?.close();
    ch.stdin = null;
    const r = ch.wait() catch return false;
    return r == .Exited and r.Exited == 0;
}
fn onSetPw(_: *c.GtkWidget, _: ?*anyopaque) callconv(.c) void {
    const a = span(c.gtk_entry_get_text(@ptrCast(pw1)));
    const b = span(c.gtk_entry_get_text(@ptrCast(pw2)));
    if (a.len == 0) {
        setLabel(acct_status, "Type a new password, or use \"Sign in automatically\".");
        return;
    }
    if (!std.mem.eql(u8, a, b)) {
        setLabel(acct_status, "The two passwords are different. Type them again.");
        return;
    }
    setLabel(acct_status, if (setPassword(a)) "Password changed." else "Could not change the password.");
    c.gtk_entry_set_text(@ptrCast(pw1), "");
    c.gtk_entry_set_text(@ptrCast(pw2), "");
}
fn onNoPw(_: *c.GtkWidget, _: ?*anyopaque) callconv(.c) void {
    setLabel(acct_status, if (setPassword("")) "No password now: Zig OS starts straight to the desktop." else "Could not change the password.");
}
fn pwEntry(ph: [*:0]const u8) *c.GtkWidget {
    const e = c.gtk_entry_new().?;
    c.gtk_entry_set_visibility(@ptrCast(e), 0);
    c.gtk_entry_set_placeholder_text(@ptrCast(e), ph);
    c.gtk_widget_set_size_request(e, 260, -1);
    return e;
}

fn buildAccounts() *c.GtkWidget {
    const p = page("Accounts", "");
    var b: [64]u8 = undefined;
    const u = std.mem.trim(u8, readFile("/etc/zigos/user", &b), " \n");
    if (u.len > 0) acct_name = alloc.dupe(u8, u) catch "root";
    const cd = card(p, "Your account");
    _ = row(cd, std.fmt.allocPrint(alloc, "Signed in as {s}", .{acct_name}) catch "", "", null);
    const pc = card(p, "Password");
    pw1 = pwEntry("New password");
    pw2 = pwEntry("Type it again");
    _ = row(pc, "New password", "", pw1);
    _ = row(pc, "Confirm", "", pw2);
    const h = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 10).?;
    c.gtk_box_pack_start(B(h), button("Change password", &onSetPw, null, true), 0, 0, 0);
    c.gtk_box_pack_start(B(h), button("Sign in automatically (no password)", &onNoPw, null, false), 0, 0, 0);
    c.gtk_box_pack_start(B(pc), h, 0, 0, 0);
    acct_status = label("Without a password, admin tasks ask a simple yes/no instead.", "hint");
    c.gtk_box_pack_start(B(pc), acct_status, 0, 0, 0);
    return p;
}

// ---------------------------------------------------------------- Update

fn isLive() bool {
    return exists("/run/zigos-media/zigos/usr.sqfs");
}
fn installedOnDisk() bool {
    var d = std.fs.openDirAbsolute("/sys/class/block", .{ .iterate = true }) catch return false;
    defer d.close();
    var it = d.iterate();
    while (it.next() catch null) |e| {
        var b: [512]u8 = undefined;
        if (std.mem.indexOf(u8, readFile(fmtZ("/sys/class/block/{s}/uevent", .{e.name}), &b), "PARTNAME=zigos-root") != null) return true;
    }
    return false;
}
fn onUpdate(_: *c.GtkWidget, _: ?*anyopaque) callconv(.c) void {
    runBg(if (isLive()) "/usr/bin/zupdater --stick" else "/usr/bin/zupdater --online");
}
fn onRepair(_: *c.GtkWidget, _: ?*anyopaque) callconv(.c) void {
    runBg("/usr/bin/zupdater --online --repair");
}

var upd_title: *c.GtkWidget = undefined;
var upd_hint: *c.GtkWidget = undefined;
var upd_btn: *c.GtkWidget = undefined;
var chk_btn: *c.GtkWidget = undefined;

fn refreshUpdate() void {
    var b: [1024]u8 = undefined;
    const t = readFile("/run/zigos/update-available", &b);
    if (t.len > 0) {
        var it = std.mem.splitScalar(u8, t, '\n');
        const tag = it.next() orelse "";
        _ = it.next();
        _ = it.next();
        const size = std.fmt.parseInt(u64, std.mem.trim(u8, it.next() orelse "0", " \r"), 10) catch 0;
        setLabel(upd_title, fmtZ("Zig OS {s} is available", .{tag}));
        setLabel(upd_hint, if (size > 0) fmtZ("Download size {d} MB. Your files, settings and Wi-Fi are kept. Restart when it is done.", .{size >> 20}) else "Your files, settings and Wi-Fi are kept. Restart when it is done.");
        c.gtk_widget_set_visible(upd_btn, 1);
    } else {
        setLabel(upd_title, "Zig OS is up to date");
        setLabel(upd_hint, "Zig OS checks for updates on its own every few hours.");
        c.gtk_widget_set_visible(upd_btn, 0);
    }
}
fn onCheckDone(pid: c.GPid, _: c.gint, _: ?*anyopaque) callconv(.c) void {
    c.g_spawn_close_pid(pid);
    c.gtk_widget_set_sensitive(chk_btn, 1);
    c.gtk_button_set_label(@ptrCast(chk_btn), "Check for updates");
    refreshUpdate();
}
fn onCheck(_: *c.GtkWidget, _: ?*anyopaque) callconv(.c) void {
    const argv = [_:null]?[*:0]const u8{ "/usr/bin/zigos-update", "check" };
    var pid: c.GPid = 0;
    if (c.g_spawn_async(null, @ptrCast(@constCast(&argv)), null, c.G_SPAWN_DO_NOT_REAP_CHILD | c.G_SPAWN_STDOUT_TO_DEV_NULL | c.G_SPAWN_STDERR_TO_DEV_NULL, null, null, &pid, null) == 0) return;
    c.gtk_widget_set_sensitive(chk_btn, 0);
    c.gtk_button_set_label(@ptrCast(chk_btn), "Checking...");
    _ = c.g_child_watch_add(pid, &onCheckDone, null);
}

fn buildUpdate() *c.GtkWidget {
    const p = page("Update", "");
    var b: [128]u8 = undefined;
    const ver = std.mem.trim(u8, readFile("/etc/zigos/version", &b), " \n");
    var tb: [64]u8 = undefined;
    const tag = std.mem.trim(u8, readFile("/etc/zigos/release-tag", &tb), " \n");
    const cd = card(p, "");
    _ = row(cd, "Installed version", if (ver.len > 0) (if (tag.len > 0) fmtZ("{s}  ({s})", .{ ver, tag }) else ver) else "unknown", null);
    if (isLive()) {
        if (installedOnDisk()) {
            _ = row(cd, "Repair or update the Zig OS on this computer", "Puts the Zig OS from this USB stick onto the installed one. Use it to update, or to fix an installed Zig OS that doesn't work right. Files, settings, Wi-Fi and Firefox sign-ins are kept.", button("Repair or update", &onUpdate, null, true));
        } else {
            _ = row(cd, "Running from the USB stick", "Updates are offered once Zig OS is installed.", null);
        }
        return p;
    }
    const st = card(p, "");
    const h = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 12).?;
    const v = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 2).?;
    upd_title = label("", "rowtext");
    upd_hint = label("", "hint");
    c.gtk_box_pack_start(B(v), upd_title, 0, 0, 0);
    c.gtk_box_pack_start(B(v), upd_hint, 0, 0, 0);
    c.gtk_box_pack_start(B(h), v, 1, 1, 0);
    upd_btn = button("Download and install", &onUpdate, null, true);
    chk_btn = button("Check for updates", &onCheck, null, false);
    c.gtk_widget_set_valign(upd_btn, c.GTK_ALIGN_CENTER);
    c.gtk_widget_set_valign(chk_btn, c.GTK_ALIGN_CENTER);
    c.gtk_widget_set_no_show_all(upd_btn, 1);
    c.gtk_box_pack_end(B(h), upd_btn, 0, 0, 0);
    c.gtk_box_pack_end(B(h), chk_btn, 0, 0, 0);
    c.gtk_box_pack_start(B(st), h, 0, 0, 0);
    // Recovery: reinstall the newest Zig OS over this one, keeping files
    const rc = card(p, "");
    _ = row(rc, "Repair Zig OS", "If Zig OS doesn't work right, this downloads the newest version and puts it back over this one. Your files, accounts, Wi-Fi, settings and Firefox sign-ins are kept. No internet? Start from the Zig OS USB stick and choose Repair or update Zig OS.", button("Repair", &onRepair, null, false));
    refreshUpdate();
    return p;
}

// ---------------------------------------------------------------- About

var report_status: *c.GtkWidget = undefined;

fn onReport(_: *c.GtkWidget, _: ?*anyopaque) callconv(.c) void {
    const o = capture("report");
    setLabel(report_status, std.mem.trim(u8, if (o.len > 0) o else "Could not save the report.", " \n"));
}

fn human(bytes: u64) []const u8 {
    const b: f64 = @floatFromInt(bytes);
    if (bytes >= 1 << 30) return std.fmt.allocPrint(alloc, "{d:.1} GB", .{b / (1 << 30)}) catch "";
    return std.fmt.allocPrint(alloc, "{d:.0} MB", .{b / (1 << 20)}) catch "";
}

fn gpuName() []const u8 {
    var b: [256]u8 = undefined;
    const drv = std.posix.readlink("/sys/class/drm/card0/device/driver", &b) catch return "Basic display";
    const n = std.fs.path.basename(drv);
    if (std.mem.eql(u8, n, "i915") or std.mem.eql(u8, n, "xe")) return "Intel graphics";
    if (std.mem.eql(u8, n, "amdgpu") or std.mem.eql(u8, n, "radeon")) return "AMD graphics";
    if (std.mem.eql(u8, n, "nouveau")) return "NVIDIA graphics";
    return alloc.dupe(u8, n) catch "";
}

fn buildAbout() *c.GtkWidget {
    const p = page("About", "");
    var b: [8192]u8 = undefined;
    var vb: [128]u8 = undefined;
    var eb: [64]u8 = undefined;
    const ver = std.mem.trim(u8, readFile("/etc/zigos/version", &vb), " \n");
    const ed = std.mem.trim(u8, readFile("/etc/zigos/edition", &eb), " \n");
    const cd = card(p, "Zig OS");
    _ = row(cd, "Version", if (ver.len > 0) ver else "unknown", null);
    if (ed.len > 0) _ = row(cd, "Edition", ed, null);
    const un = std.posix.uname();
    _ = row(cd, "Kernel", alloc.dupe(u8, std.mem.sliceTo(&un.release, 0)) catch "", null);
    const hw = card(p, "This computer");
    _ = row(hw, "Processor", alloc.dupe(u8, field(readFile("/proc/cpuinfo", &b), "model name")) catch "", null);
    const memkb = std.fmt.parseInt(u64, std.mem.trim(u8, std.mem.trimRight(u8, field(readFile("/proc/meminfo", &b), "MemTotal"), "kB"), " "), 10) catch 0;
    _ = row(hw, "Memory", human(memkb * 1024), null);
    _ = row(hw, "Graphics", gpuName(), null);
    var st: c.struct_statvfs = undefined;
    if (c.statvfs("/", &st) == 0) {
        const total = @as(u64, st.f_blocks) * st.f_frsize;
        const free = @as(u64, st.f_bavail) * st.f_frsize;
        _ = row(hw, "Storage", std.fmt.allocPrint(alloc, "{s} free of {s}", .{ human(free), human(total) }) catch "", null);
    }
    const rp = card(p, "Help");
    _ = row(rp, "Hardware report", "Saves zigos-report.txt to a USB stick, for help with drivers", button("Save report to USB", &onReport, null, false));
    report_status = label("", "hint");
    c.gtk_box_pack_start(B(rp), report_status, 0, 0, 0);
    return p;
}

// ---------------------------------------------------------------- window

const css =
    \\window.main { background-color: #0b1530; background-image: url("file:///usr/share/zigos/settings/background.png"); background-size: cover; background-position: center; }
    \\.sidebar { background-color: rgba(4, 10, 26, 0.78); border-right: 1px solid rgba(120, 170, 255, 0.18); padding: 14px 10px; }
    \\.brand { color: #ffffff; font-size: 20px; font-weight: 700; margin: 6px 12px 14px 12px; }
    \\button.side { background: transparent; border: none; box-shadow: none; color: #c9d6f2; padding: 9px 14px; border-radius: 10px; }
    \\button.side:hover { background-color: rgba(120, 170, 255, 0.14); }
    \\button.side.active { background-color: rgba(80, 140, 255, 0.32); color: #ffffff; }
    \\scrolledwindow, viewport { background: transparent; }
    \\.title { color: #ffffff; font-size: 26px; font-weight: 700; }
    \\.subtitle { color: #b9c8e6; }
    \\.card { background-color: rgba(6, 14, 36, 0.84); border: 1px solid rgba(120, 170, 255, 0.22); border-radius: 12px; padding: 16px 18px; }
    \\.cardtitle { color: #8fb8ff; font-weight: 700; }
    \\.rowtext { color: #ffffff; }
    \\.hint { color: #9fb0d0; font-size: 90%; }
    \\.bigtime { color: #ffffff; font-size: 22px; }
    \\.fontrow { color: #e8eefc; padding: 3px 0; }
    \\label { color: #e8eefc; }
    \\radiobutton label, checkbutton label { color: #e8eefc; }
    \\button.primary { background-image: none; background-color: #3a7bec; color: #ffffff; border: none; border-radius: 8px; padding: 6px 16px; box-shadow: none; text-shadow: none; }
    \\button.primary:hover { background-color: #4b8bfa; }
    \\button.primary label { color: #ffffff; }
    \\button.plain { background-image: none; background-color: rgba(255,255,255,0.10); color: #ffffff; border: 1px solid rgba(255,255,255,0.18); border-radius: 8px; padding: 6px 14px; box-shadow: none; text-shadow: none; }
    \\button.plain:hover { background-color: rgba(255,255,255,0.18); }
    \\button.seg { background-image: none; background-color: rgba(255,255,255,0.08); border: 1px solid rgba(255,255,255,0.18); color: #ffffff; padding: 5px 14px; box-shadow: none; }
    \\button.seg:checked { background-color: #3a7bec; }
    \\button.thumb { padding: 3px; border-radius: 8px; background: rgba(255,255,255,0.06); border: 1px solid rgba(255,255,255,0.12); box-shadow: none; }
    \\button.thumb:hover { border-color: #6aa3ff; background: rgba(106,163,255,0.2); }
;

fn buildWindow(start: []const u8) void {
    window = c.gtk_window_new(c.GTK_WINDOW_TOPLEVEL).?;
    addClass(window, "main");
    c.gtk_window_set_default_size(@ptrCast(window), 980, 640);
    c.gtk_window_set_title(@ptrCast(window), "Settings");
    c.gtk_window_set_icon_name(@ptrCast(window), "preferences-system");
    sig(window, "destroy", &c.gtk_main_quit, null);

    c.g_object_set(c.gtk_settings_get_default(), "gtk-application-prefer-dark-theme", @as(c.gboolean, 1), @as(?*anyopaque, null));
    const prov = c.gtk_css_provider_new();
    var css_text: [:0]const u8 = css;
    if (std.posix.getenv("ZSETTINGS_ART")) |art| css_text = dupZ(std.mem.replaceOwned(u8, alloc, css, art_dir, art) catch css);
    _ = c.gtk_css_provider_load_from_data(prov, css_text.ptr, @intCast(css_text.len), null);
    c.gtk_style_context_add_provider_for_screen(c.gdk_screen_get_default(), @ptrCast(prov), c.GTK_STYLE_PROVIDER_PRIORITY_APPLICATION);

    // the real screen size, for wallpapers
    if (c.gdk_display_get_default()) |dpy| if (c.gdk_display_get_monitor(dpy, 0)) |mon| {
        var g: c.GdkRectangle = undefined;
        c.gdk_monitor_get_geometry(mon, &g);
        const sc = c.gdk_monitor_get_scale_factor(mon);
        if (g.width > 0) {
            screen_w = g.width * sc;
            screen_h = g.height * sc;
        }
    };

    const hbox = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 0).?;
    const side = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 2).?;
    addClass(side, "sidebar");
    c.gtk_widget_set_size_request(side, 210, -1);
    c.gtk_box_pack_start(B(side), label("Settings", "brand"), 0, 0, 0);
    stack = c.gtk_stack_new().?;
    c.gtk_stack_set_transition_type(@ptrCast(stack), c.GTK_STACK_TRANSITION_TYPE_CROSSFADE);
    c.gtk_stack_set_transition_duration(@ptrCast(stack), 120);

    addPage("personalize", "Personalize", buildPersonalize());
    addPage("display", "Display", buildDisplay());
    addPage("sound", "Sound", buildSound());
    addPage("network", "Network", buildNetwork());
    addPage("bluetooth", "Bluetooth", buildBluetooth());
    if (exists("/usr/bin/zigos-drivers")) addPage("drivers", "Drivers", buildDrivers());
    addPage("fonts", "Fonts", buildFonts());
    addPage("power", "Power & battery", buildPower());
    addPage("time", "Date & time", buildTime());
    addPage("accounts", "Accounts", buildAccounts());
    addPage("update", "Update", buildUpdate());
    addPage("about", "About", buildAbout());
    for (side_btns[0..n_pages]) |b| c.gtk_box_pack_start(B(side), b, 0, 0, 0);

    c.gtk_box_pack_start(B(hbox), side, 0, 0, 0);
    c.gtk_box_pack_start(B(hbox), stack, 1, 1, 0);
    c.gtk_container_add(@ptrCast(window), hbox);
    c.gtk_widget_show_all(window);
    fillFontList();
    var first: usize = 0;
    for (page_names[0..n_pages], 0..) |n, i| if (std.mem.eql(u8, n, start)) {
        first = i;
    };
    showPage(first);
}

pub fn main() !void {
    var start: []const u8 = "personalize";
    var args = std.process.args();
    _ = args.next();
    while (args.next()) |a| {
        if (std.mem.eql(u8, a, "--page")) start = args.next() orelse start;
        if (std.mem.eql(u8, a, "--install-font")) {
            const f = args.next() orelse return;
            std.process.exit(if (installFont(f)) 0 else 1);
        }
    }
    c.g_set_prgname("zsettings");
    c.gtk_init(null, null);
    buildWindow(start);
    c.gtk_main();
}
