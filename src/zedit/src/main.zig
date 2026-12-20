//! zedit: the Zig OS Text Editor (GTK3 + GtkSourceView). Opens .txt, logs, notes, scripts.
//!   zedit [FILE | file:///URI]
//! File: New, Open, Save, Save As, Close. Edit: Undo, Redo, Cut, Copy, Paste, Select All.
//! View: Word wrap. Saving writes a temporary file next to the original and renames it,
//! so a full drive or a crash never leaves half a file.
const std = @import("std");

const W = anyopaque;
extern fn gtk_init(argc: ?*c_int, argv: ?*?[*]?[*:0]u8) void;
extern fn g_set_prgname(name: [*:0]const u8) void;
extern fn gtk_window_new(t: c_int) *W;
extern fn gtk_window_set_title(w: *W, t: [*:0]const u8) void;
extern fn gtk_window_set_default_size(w: *W, wd: c_int, h: c_int) void;
extern fn gtk_window_set_icon_name(w: *W, n: [*:0]const u8) void;
extern fn g_signal_connect_data(inst: *anyopaque, sig: [*:0]const u8, cb: *const anyopaque, data: ?*anyopaque, destroy: ?*const anyopaque, flags: c_int) c_ulong;
extern fn gtk_accel_group_new() *anyopaque;
extern fn gtk_window_add_accel_group(w: *W, g: *anyopaque) void;
extern fn gtk_menu_bar_new() *W;
extern fn gtk_menu_new() *W;
extern fn gtk_menu_set_accel_group(m: *W, g: *anyopaque) void;
extern fn gtk_menu_item_new_with_mnemonic(l: [*:0]const u8) *W;
extern fn gtk_menu_item_set_submenu(i: *W, m: *W) void;
extern fn gtk_menu_shell_append(m: *W, i: *W) void;
extern fn gtk_widget_add_accelerator(w: *W, sig: [*:0]const u8, g: *anyopaque, key: c_uint, mods: c_uint, flags: c_uint) void;
extern fn gtk_separator_menu_item_new() *W;
extern fn gtk_check_menu_item_new_with_mnemonic(l: [*:0]const u8) *W;
extern fn gtk_check_menu_item_set_active(i: *W, a: c_int) void;
extern fn gtk_check_menu_item_get_active(i: *W) c_int;
extern fn gtk_box_new(o: c_int, sp: c_int) *W;
extern fn gtk_box_pack_start(b: *W, c: *W, expand: c_int, fill: c_int, pad: c_uint) void;
extern fn gtk_scrolled_window_new(h: ?*anyopaque, v: ?*anyopaque) *W;
extern fn gtk_container_add(c: *W, w: *W) void;
extern fn gtk_widget_show_all(w: *W) void;
extern fn gtk_widget_grab_focus(w: *W) void;
extern fn gtk_widget_destroy(w: *W) void;
extern fn gtk_main() void;
extern fn gtk_main_quit() void;
extern fn gtk_text_view_set_wrap_mode(v: *W, m: c_int) void;
extern fn gtk_text_view_set_left_margin(v: *W, m: c_int) void;
extern fn gtk_text_view_set_right_margin(v: *W, m: c_int) void;
extern fn gtk_text_view_set_top_margin(v: *W, m: c_int) void;
extern fn gtk_text_view_set_monospace(v: *W, m: c_int) void;
extern fn gtk_text_buffer_get_modified(b: *anyopaque) c_int;
extern fn gtk_text_buffer_set_modified(b: *anyopaque, m: c_int) void;
extern fn gtk_text_buffer_set_text(b: *anyopaque, t: [*]const u8, len: c_int) void;
extern fn gtk_text_buffer_get_start_iter(b: *anyopaque, it: *TextIter) void;
extern fn gtk_text_buffer_get_bounds(b: *anyopaque, s: *TextIter, e: *TextIter) void;
extern fn gtk_text_buffer_get_text(b: *anyopaque, s: *const TextIter, e: *const TextIter, hidden: c_int) [*:0]u8;
extern fn gtk_text_buffer_place_cursor(b: *anyopaque, it: *const TextIter) void;
extern fn gtk_text_buffer_select_range(b: *anyopaque, a: *const TextIter, c: *const TextIter) void;
extern fn gtk_text_buffer_cut_clipboard(b: *anyopaque, cb: *anyopaque, editable: c_int) void;
extern fn gtk_text_buffer_copy_clipboard(b: *anyopaque, cb: *anyopaque) void;
extern fn gtk_text_buffer_paste_clipboard(b: *anyopaque, cb: *anyopaque, loc: ?*anyopaque, editable: c_int) void;
extern fn gtk_clipboard_get(sel: *anyopaque) *anyopaque;
extern fn gdk_atom_intern_static_string(s: [*:0]const u8) *anyopaque;
extern fn gtk_message_dialog_new(parent: ?*W, flags: c_int, t: c_int, buttons: c_int, fmt: [*:0]const u8, ...) *W;
extern fn gtk_message_dialog_format_secondary_text(d: *W, fmt: [*:0]const u8, ...) void;
extern fn gtk_dialog_add_button(d: *W, t: [*:0]const u8, r: c_int) *W;
extern fn gtk_dialog_set_default_response(d: *W, r: c_int) void;
extern fn gtk_dialog_run(d: *W) c_int;
extern fn gtk_file_chooser_dialog_new(title: [*:0]const u8, parent: ?*W, action: c_int, first: ?[*:0]const u8, ...) *W;
extern fn gtk_file_chooser_set_do_overwrite_confirmation(c: *W, b: c_int) void;
extern fn gtk_file_chooser_set_filename(c: *W, f: [*:0]const u8) c_int;
extern fn gtk_file_chooser_set_current_folder(c: *W, f: [*:0]const u8) c_int;
extern fn gtk_file_chooser_set_current_name(c: *W, n: [*:0]const u8) void;
extern fn gtk_file_chooser_get_filename(c: *W) ?[*:0]u8;
extern fn g_filename_from_uri(uri: [*:0]const u8, host: ?*anyopaque, err: ?*anyopaque) ?[*:0]u8;
extern fn g_utf8_validate(s: [*]const u8, len: isize, end: ?*anyopaque) c_int;
extern fn g_convert(s: [*]const u8, len: isize, to: [*:0]const u8, from: [*:0]const u8, r: ?*usize, w: *usize, err: ?*anyopaque) ?[*]u8;
extern fn g_free(p: ?*anyopaque) void;
extern fn g_get_home_dir() [*:0]const u8;
extern fn gtk_source_buffer_new(table: ?*anyopaque) *anyopaque;
extern fn gtk_source_buffer_set_highlight_matching_brackets(b: *anyopaque, h: c_int) void;
extern fn gtk_source_view_new_with_buffer(b: *anyopaque) *W;
extern fn gtk_source_buffer_begin_not_undoable_action(b: *anyopaque) void;
extern fn gtk_source_buffer_end_not_undoable_action(b: *anyopaque) void;
extern fn gtk_source_buffer_can_undo(b: *anyopaque) c_int;
extern fn gtk_source_buffer_undo(b: *anyopaque) void;
extern fn gtk_source_buffer_can_redo(b: *anyopaque) c_int;
extern fn gtk_source_buffer_redo(b: *anyopaque) void;

const TextIter = extern struct { d: [80]u8 align(8) };

const GTK_RESPONSE_ACCEPT: c_int = -3;
const GTK_RESPONSE_CANCEL: c_int = -6;
const GTK_RESPONSE_NO: c_int = -9;
const GTK_RESPONSE_YES: c_int = -8;
const CTRL: c_uint = 1 << 2;
const SHIFT: c_uint = 1 << 0;
const ACCEL_VISIBLE: c_uint = 1;

const alloc = std.heap.c_allocator;
var window: *W = undefined;
var view: *W = undefined;
var buf: *anyopaque = undefined;
var wrap_item: *W = undefined;
var path: ?[:0]u8 = null;

fn cb(f: anytype) *const anyopaque {
    return @ptrCast(&f);
}

fn baseName(p: []const u8) []const u8 {
    return std.fs.path.basename(p);
}

fn updateTitle() void {
    const name = if (path) |p| baseName(p) else "Untitled";
    const mod = gtk_text_buffer_get_modified(buf) != 0;
    var b: [512]u8 = undefined;
    const t = std.fmt.bufPrintZ(&b, "{s}{s} - Text Editor", .{ if (mod) "*" else "", name }) catch return;
    gtk_window_set_title(window, t.ptr);
}

fn onModified(_: *anyopaque, _: ?*anyopaque) callconv(.c) void {
    updateTitle();
}

fn message(title: [:0]const u8, detail: [:0]const u8) void {
    const d = gtk_message_dialog_new(window, 3, 3, 1, "%s", title.ptr); // modal+destroy, error, OK
    gtk_message_dialog_format_secondary_text(d, "%s", detail.ptr);
    _ = gtk_dialog_run(d);
    gtk_widget_destroy(d);
}

fn errText(e: anyerror) [:0]const u8 {
    return switch (e) {
        error.AccessDenied, error.PermissionDenied => "you are not allowed to write there",
        error.ReadOnlyFileSystem => "that drive is read-only",
        error.NoSpaceLeft => "the drive is full",
        else => @errorName(e),
    };
}

fn loadFile(p: []const u8) bool {
    const data = std.fs.cwd().readFileAlloc(alloc, p, 64 * 1024 * 1024) catch |e| {
        var b: [600]u8 = undefined;
        const t = std.fmt.bufPrintZ(&b, "Cannot open {s}", .{baseName(p)}) catch "Cannot open the file";
        var d: [200]u8 = undefined;
        message(t, std.fmt.bufPrintZ(&d, "({s})", .{errText(e)}) catch "");
        return false;
    };
    defer alloc.free(data);
    var text: []const u8 = data;
    var conv: ?[*]u8 = null;
    if (g_utf8_validate(data.ptr, @intCast(data.len), null) == 0) {
        // Old Windows text files: show them right instead of refusing
        var wn: usize = 0;
        conv = g_convert(data.ptr, @intCast(data.len), "UTF-8", "WINDOWS-1252", null, &wn, null);
        if (conv) |cv| text = cv[0..wn];
    }
    defer if (conv) |cv| g_free(cv);
    gtk_source_buffer_begin_not_undoable_action(buf);
    gtk_text_buffer_set_text(buf, text.ptr, @intCast(text.len));
    gtk_source_buffer_end_not_undoable_action(buf);
    var it: TextIter = undefined;
    gtk_text_buffer_get_start_iter(buf, &it);
    gtk_text_buffer_place_cursor(buf, &it);
    gtk_text_buffer_set_modified(buf, 0);
    if (path) |old| alloc.free(old);
    path = alloc.dupeZ(u8, p) catch null;
    updateTitle();
    return true;
}

fn saveTo(p: [:0]const u8) bool {
    var s: TextIter = undefined;
    var e: TextIter = undefined;
    gtk_text_buffer_get_bounds(buf, &s, &e);
    const t = gtk_text_buffer_get_text(buf, &s, &e, 1);
    defer g_free(t);
    const text = std.mem.span(t);
    const dir = std.fs.path.dirname(p) orelse ".";
    var tb: [4200]u8 = undefined;
    const tmp = std.fmt.bufPrint(&tb, "{s}/.{s}.zedit-tmp", .{ dir, baseName(p) }) catch return false;
    var mode: std.fs.File.Mode = 0o644;
    if (std.fs.cwd().statFile(p)) |st| mode = st.mode & 0o7777 else |_| {}
    const ok = blk: {
        const f = std.fs.cwd().createFile(tmp, .{ .mode = mode }) catch |er| break :blk er;
        defer f.close();
        f.writeAll(text) catch |er| {
            std.fs.cwd().deleteFile(tmp) catch {};
            break :blk er;
        };
        f.sync() catch {};
        std.fs.cwd().rename(tmp, p) catch |er| {
            std.fs.cwd().deleteFile(tmp) catch {};
            break :blk er;
        };
        break :blk {};
    };
    ok catch |er| {
        var b: [600]u8 = undefined;
        const title = std.fmt.bufPrintZ(&b, "Cannot save {s}", .{baseName(p)}) catch "Cannot save";
        var d: [300]u8 = undefined;
        message(title, std.fmt.bufPrintZ(&d, "({s}). Try Save As and pick another folder.", .{errText(er)}) catch "");
        return false;
    };
    if (path == null or !std.mem.eql(u8, path.?, p)) {
        if (path) |old| alloc.free(old);
        path = alloc.dupeZ(u8, p) catch null;
    }
    gtk_text_buffer_set_modified(buf, 0);
    updateTitle();
    return true;
}

fn chooseSavePath() ?[:0]u8 {
    const d = gtk_file_chooser_dialog_new("Save As", window, 1, "Cancel", GTK_RESPONSE_CANCEL, "Save", GTK_RESPONSE_ACCEPT, @as(?[*:0]const u8, null));
    defer gtk_widget_destroy(d);
    gtk_file_chooser_set_do_overwrite_confirmation(d, 1);
    if (path) |p| {
        _ = gtk_file_chooser_set_filename(d, p.ptr);
    } else {
        var b: [512]u8 = undefined;
        const docs = std.fmt.bufPrintZ(&b, "{s}/Documents", .{std.mem.span(g_get_home_dir())}) catch "/";
        _ = gtk_file_chooser_set_current_folder(d, docs.ptr);
        gtk_file_chooser_set_current_name(d, "Untitled.txt");
    }
    if (gtk_dialog_run(d) != GTK_RESPONSE_ACCEPT) return null;
    const f = gtk_file_chooser_get_filename(d) orelse return null;
    defer g_free(f);
    return alloc.dupeZ(u8, std.mem.span(f)) catch null;
}

fn save() bool {
    if (path) |p| return saveTo(p);
    return saveAs();
}

fn saveAs() bool {
    const p = chooseSavePath() orelse return false;
    defer alloc.free(p);
    return saveTo(p);
}

/// Unsaved changes: Save / Don't save / Cancel. True = go ahead.
fn confirmDiscard() bool {
    if (gtk_text_buffer_get_modified(buf) == 0) return true;
    const name = if (path) |p| baseName(p) else "Untitled";
    var b: [600]u8 = undefined;
    const t = std.fmt.bufPrintZ(&b, "Save changes to {s}?", .{name}) catch "Save changes?";
    const d = gtk_message_dialog_new(window, 3, 2, 0, "%s", t.ptr); // question, no buttons
    _ = gtk_dialog_add_button(d, "Don't save", GTK_RESPONSE_NO);
    _ = gtk_dialog_add_button(d, "Cancel", GTK_RESPONSE_CANCEL);
    _ = gtk_dialog_add_button(d, "Save", GTK_RESPONSE_YES);
    gtk_dialog_set_default_response(d, GTK_RESPONSE_YES);
    const r = gtk_dialog_run(d);
    gtk_widget_destroy(d);
    return switch (r) {
        GTK_RESPONSE_NO => true,
        GTK_RESPONSE_YES => save(),
        else => false,
    };
}

fn clipboard() *anyopaque {
    return gtk_clipboard_get(gdk_atom_intern_static_string("CLIPBOARD"));
}

fn mNew(_: *W, _: ?*anyopaque) callconv(.c) void {
    if (!confirmDiscard()) return;
    gtk_source_buffer_begin_not_undoable_action(buf);
    gtk_text_buffer_set_text(buf, "", 0);
    gtk_source_buffer_end_not_undoable_action(buf);
    gtk_text_buffer_set_modified(buf, 0);
    if (path) |p| alloc.free(p);
    path = null;
    updateTitle();
}
fn mOpen(_: *W, _: ?*anyopaque) callconv(.c) void {
    if (!confirmDiscard()) return;
    const d = gtk_file_chooser_dialog_new("Open", window, 0, "Cancel", GTK_RESPONSE_CANCEL, "Open", GTK_RESPONSE_ACCEPT, @as(?[*:0]const u8, null));
    defer gtk_widget_destroy(d);
    if (path) |p| {
        var b: [4200]u8 = undefined;
        const dir = std.fmt.bufPrintZ(&b, "{s}", .{std.fs.path.dirname(p) orelse "/"}) catch "/";
        _ = gtk_file_chooser_set_current_folder(d, dir.ptr);
    } else _ = gtk_file_chooser_set_current_folder(d, g_get_home_dir());
    if (gtk_dialog_run(d) != GTK_RESPONSE_ACCEPT) return;
    const f = gtk_file_chooser_get_filename(d) orelse return;
    defer g_free(f);
    _ = loadFile(std.mem.span(f));
}
fn mSave(_: *W, _: ?*anyopaque) callconv(.c) void {
    _ = save();
}
fn mSaveAs(_: *W, _: ?*anyopaque) callconv(.c) void {
    _ = saveAs();
}
fn mQuit(_: *W, _: ?*anyopaque) callconv(.c) void {
    if (confirmDiscard()) gtk_main_quit();
}
fn onDelete(_: *W, _: ?*anyopaque, _: ?*anyopaque) callconv(.c) c_int {
    if (confirmDiscard()) {
        gtk_main_quit();
        return 0;
    }
    return 1; // keep the window
}
fn mUndo(_: *W, _: ?*anyopaque) callconv(.c) void {
    if (gtk_source_buffer_can_undo(buf) != 0) gtk_source_buffer_undo(buf);
}
fn mRedo(_: *W, _: ?*anyopaque) callconv(.c) void {
    if (gtk_source_buffer_can_redo(buf) != 0) gtk_source_buffer_redo(buf);
}
fn mCut(_: *W, _: ?*anyopaque) callconv(.c) void {
    gtk_text_buffer_cut_clipboard(buf, clipboard(), 1);
}
fn mCopy(_: *W, _: ?*anyopaque) callconv(.c) void {
    gtk_text_buffer_copy_clipboard(buf, clipboard());
}
fn mPaste(_: *W, _: ?*anyopaque) callconv(.c) void {
    gtk_text_buffer_paste_clipboard(buf, clipboard(), null, 1);
}
fn mSelectAll(_: *W, _: ?*anyopaque) callconv(.c) void {
    var s: TextIter = undefined;
    var e: TextIter = undefined;
    gtk_text_buffer_get_bounds(buf, &s, &e);
    gtk_text_buffer_select_range(buf, &s, &e);
}
fn mWrap(_: *W, _: ?*anyopaque) callconv(.c) void {
    gtk_text_view_set_wrap_mode(view, if (gtk_check_menu_item_get_active(wrap_item) != 0) 3 else 0); // word-char / none
}

fn item(menu: *W, label: [*:0]const u8, f: *const anyopaque, ag: *anyopaque, key: c_uint, mods: c_uint) void {
    const it = gtk_menu_item_new_with_mnemonic(label);
    _ = g_signal_connect_data(it, "activate", f, null, null, 0);
    if (key != 0) gtk_widget_add_accelerator(it, "activate", ag, key, mods, ACCEL_VISIBLE);
    gtk_menu_shell_append(menu, it);
}

fn submenu(bar: *W, label: [*:0]const u8, ag: *anyopaque) *W {
    const top = gtk_menu_item_new_with_mnemonic(label);
    const m = gtk_menu_new();
    gtk_menu_set_accel_group(m, ag);
    gtk_menu_item_set_submenu(top, m);
    gtk_menu_shell_append(bar, top);
    return m;
}

pub fn main() u8 {
    g_set_prgname("zedit");
    gtk_init(null, null);
    window = gtk_window_new(0);
    gtk_window_set_default_size(window, 820, 600);
    gtk_window_set_icon_name(window, "accessories-text-editor");
    _ = g_signal_connect_data(window, "delete-event", cb(onDelete), null, null, 0);

    const ag = gtk_accel_group_new();
    gtk_window_add_accel_group(window, ag);
    const bar = gtk_menu_bar_new();
    const fm = submenu(bar, "_File", ag);
    item(fm, "_New", cb(mNew), ag, 'n', CTRL);
    item(fm, "_Open...", cb(mOpen), ag, 'o', CTRL);
    item(fm, "_Save", cb(mSave), ag, 's', CTRL);
    item(fm, "Save _As...", cb(mSaveAs), ag, 's', CTRL | SHIFT);
    gtk_menu_shell_append(fm, gtk_separator_menu_item_new());
    item(fm, "_Close", cb(mQuit), ag, 'w', CTRL);
    const em = submenu(bar, "_Edit", ag);
    item(em, "_Undo", cb(mUndo), ag, 'z', CTRL);
    item(em, "_Redo", cb(mRedo), ag, 'y', CTRL);
    gtk_menu_shell_append(em, gtk_separator_menu_item_new());
    item(em, "Cu_t", cb(mCut), ag, 0, 0);
    item(em, "_Copy", cb(mCopy), ag, 0, 0);
    item(em, "_Paste", cb(mPaste), ag, 0, 0);
    gtk_menu_shell_append(em, gtk_separator_menu_item_new());
    item(em, "Select _All", cb(mSelectAll), ag, 0, 0);
    const vm = submenu(bar, "_View", ag);
    wrap_item = gtk_check_menu_item_new_with_mnemonic("_Word wrap");
    gtk_check_menu_item_set_active(wrap_item, 1);
    _ = g_signal_connect_data(wrap_item, "toggled", cb(mWrap), null, null, 0);
    gtk_menu_shell_append(vm, wrap_item);

    buf = gtk_source_buffer_new(null);
    gtk_source_buffer_set_highlight_matching_brackets(buf, 0);
    view = gtk_source_view_new_with_buffer(buf);
    gtk_text_view_set_wrap_mode(view, 3);
    gtk_text_view_set_left_margin(view, 10);
    gtk_text_view_set_right_margin(view, 10);
    gtk_text_view_set_top_margin(view, 6);
    gtk_text_view_set_monospace(view, 1);
    _ = g_signal_connect_data(buf, "modified-changed", cb(onModified), null, null, 0);
    const sw = gtk_scrolled_window_new(null, null);
    gtk_container_add(sw, view);
    const box = gtk_box_new(1, 0);
    gtk_box_pack_start(box, bar, 0, 0, 0);
    gtk_box_pack_start(box, sw, 1, 1, 0);
    gtk_container_add(window, box);

    updateTitle();
    const args = std.os.argv;
    if (args.len > 1) {
        const a = std.mem.span(args[1]);
        if (std.mem.startsWith(u8, a, "file:")) {
            if (g_filename_from_uri(args[1], null, null)) |p| {
                defer g_free(p);
                _ = loadFile(std.mem.span(p));
            }
        } else if (std.fs.cwd().access(a, .{})) |_| {
            _ = loadFile(a);
        } else |_| {
            // a new file name: start empty, Save writes it there
            path = alloc.dupeZ(u8, a) catch null;
            updateTitle();
        }
    }
    gtk_widget_show_all(window);
    gtk_widget_grab_focus(view);
    gtk_main();
    return 0;
}
