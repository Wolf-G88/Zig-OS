// ZWeb: a small tabbed web browser for Zig OS.
// Browser UI (tabs, address bar, find, bookmarks, history, downloads, session)
// is Zig; page rendering is WebKitGTK 4.1 via @cImport (GTK3, Wayland).
const std = @import("std");
const c = @cImport({
    @cInclude("gtk/gtk.h");
    @cInclude("webkit2/webkit2.h");
    @cInclude("dlfcn.h");
});

const alloc = std.heap.c_allocator;
const SEARCH_URL = "https://duckduckgo.com/?q=";
const MAX_HISTORY = 5000;

// ---------------------------------------------------------------- helpers
fn as(comptime T: type, p: anytype) *T {
    return @ptrCast(@alignCast(p));
}
fn W(p: anytype) *c.GtkWidget {
    return as(c.GtkWidget, p);
}
fn connect(obj: anytype, sig: [*:0]const u8, cb: anytype, data: ?*anyopaque) void {
    _ = c.g_signal_connect_data(@ptrCast(obj), sig, @ptrCast(cb), data, null, 0);
}
fn connectAfter(obj: anytype, sig: [*:0]const u8, cb: anytype, data: ?*anyopaque) void {
    _ = c.g_signal_connect_data(@ptrCast(obj), sig, @ptrCast(cb), data, null, c.G_CONNECT_AFTER);
}
fn span(p: [*c]const u8) []const u8 {
    if (p == null) return "";
    return std.mem.span(@as([*:0]const u8, @ptrCast(p)));
}
fn dupZ(s: []const u8) [:0]u8 {
    return alloc.dupeZ(u8, s) catch @panic("oom");
}
fn printZ(comptime fmt: []const u8, args: anytype) [:0]u8 {
    return std.fmt.allocPrintSentinel(alloc, fmt, args, 0) catch @panic("oom");
}

// ---------------------------------------------------------------- state
const Item = struct { url: [:0]u8, title: [:0]u8 };

var window: *c.GtkWidget = undefined;
var notebook: *c.GtkNotebook = undefined;
var entry: *c.GtkEntry = undefined;
var back_btn: *c.GtkWidget = undefined;
var fwd_btn: *c.GtkWidget = undefined;
var reload_btn: *c.GtkWidget = undefined;
var reload_img: ?*c.GtkWidget = null;
var star_btn: *c.GtkWidget = undefined;
var menu: *c.GtkWidget = undefined;
var search_bar: *c.GtkWidget = undefined;
var find_entry: *c.GtkWidget = undefined;
var dl_window: ?*c.GtkWidget = null;
var dl_box: *c.GtkWidget = undefined;
var ctx: *c.WebKitWebContext = undefined;
var data_mgr: *c.WebKitWebsiteDataManager = undefined;
var comp_store: *c.GtkListStore = undefined;
var comp_seen: *c.GHashTable = undefined;
var data_dir: [:0]u8 = undefined;
var use_icons = false;
var quitting = false;

var bookmarks: std.ArrayList(Item) = .empty;
var history: std.ArrayList(Item) = .empty;
var closed_tabs: std.ArrayList([:0]u8) = .empty;

fn path(name: []const u8) [:0]u8 {
    return printZ("{s}/{s}", .{ data_dir, name });
}

// ---------------------------------------------------------------- storage
fn clean(s: []const u8) [:0]u8 {
    const out = dupZ(s);
    for (out) |*ch| {
        if (ch.* == '\t' or ch.* == '\n' or ch.* == '\r') ch.* = ' ';
    }
    return out;
}

fn loadList(name: []const u8, list: *std.ArrayList(Item)) void {
    const p = path(name);
    defer alloc.free(p);
    var contents: [*c]u8 = null;
    var len: usize = 0;
    if (c.g_file_get_contents(p.ptr, &contents, &len, null) == 0) return;
    defer c.g_free(contents);
    var it = std.mem.splitScalar(u8, contents[0..len], '\n');
    while (it.next()) |line| {
        if (line.len == 0) continue;
        var parts = std.mem.splitScalar(u8, line, '\t');
        const url = parts.next() orelse continue;
        const title = parts.next() orelse url;
        list.append(alloc, .{ .url = dupZ(url), .title = dupZ(title) }) catch {};
    }
}

fn saveList(name: []const u8, list: []const Item) void {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(alloc);
    for (list) |it| {
        buf.appendSlice(alloc, it.url) catch {};
        buf.append(alloc, '\t') catch {};
        buf.appendSlice(alloc, it.title) catch {};
        buf.append(alloc, '\n') catch {};
    }
    const p = path(name);
    defer alloc.free(p);
    _ = c.g_file_set_contents(p.ptr, buf.items.ptr, @intCast(buf.items.len), null);
}

fn appendLine(name: []const u8, line: []const u8) void {
    const p = path(name);
    defer alloc.free(p);
    const f = std.fs.cwd().openFile(p, .{ .mode = .write_only }) catch
        (std.fs.cwd().createFile(p, .{}) catch return);
    defer f.close();
    f.seekFromEnd(0) catch {};
    f.writeAll(line) catch {};
}

fn findBookmark(url: []const u8) ?usize {
    for (bookmarks.items, 0..) |b, i| {
        if (std.mem.eql(u8, b.url, url)) return i;
    }
    return null;
}

// ---------------------------------------------------------------- completion
fn addCompletion(url: [:0]const u8, title: [:0]const u8) void {
    if (c.g_hash_table_contains(comp_seen, url.ptr) != 0) return;
    _ = c.g_hash_table_add(comp_seen, c.g_strdup(url.ptr));
    var iter: c.GtkTreeIter = undefined;
    c.gtk_list_store_append(comp_store, &iter);
    c.gtk_list_store_set(comp_store, &iter, @as(c_int, 0), url.ptr, @as(c_int, 1), title.ptr, @as(c_int, -1));
}

fn completionMatch(comp: *c.GtkEntryCompletion, key: [*c]const u8, iter: *c.GtkTreeIter, _: ?*anyopaque) callconv(.c) c.gboolean {
    const model = c.gtk_entry_completion_get_model(comp);
    var url: [*c]u8 = null;
    var title: [*c]u8 = null;
    c.gtk_tree_model_get(model, iter, @as(c_int, 0), &url, @as(c_int, 1), &title, @as(c_int, -1));
    defer c.g_free(url);
    defer c.g_free(title);
    const k = span(key); // already lower-cased by GTK
    if (k.len == 0) return 0;
    const hit = std.ascii.indexOfIgnoreCase(span(url), k) != null or
        std.ascii.indexOfIgnoreCase(span(title), k) != null;
    return @intFromBool(hit);
}

fn completionSelected(_: *c.GtkEntryCompletion, model: *c.GtkTreeModel, iter: *c.GtkTreeIter, _: ?*anyopaque) callconv(.c) c.gboolean {
    var url: [*c]u8 = null;
    c.gtk_tree_model_get(model, iter, @as(c_int, 0), &url, @as(c_int, -1));
    defer c.g_free(url);
    if (currentView()) |v| c.webkit_web_view_load_uri(v, url);
    c.gtk_entry_set_text(entry, url);
    if (currentView()) |v| c.gtk_widget_grab_focus(W(v));
    return 1;
}

// ---------------------------------------------------------------- start page
fn escapeHtml(s: []const u8) [*c]u8 {
    const z = dupZ(s);
    defer alloc.free(z);
    return c.g_markup_escape_text(z.ptr, -1);
}

fn startPageHtml() [:0]u8 {
    var buf: std.ArrayList(u8) = .empty;
    buf.appendSlice(alloc,
        \\<!doctype html><html><head><meta charset="utf-8"><title>New Tab</title>
        \\<style>
        \\body{margin:0;font-family:DejaVu Sans,sans-serif;background:linear-gradient(160deg,#1b1530,#0e2a3a);color:#eee;min-height:100vh}
        \\.w{max-width:760px;margin:0 auto;padding:12vh 20px 40px;text-align:center}
        \\h1{font-weight:300;letter-spacing:2px;margin:0 0 24px;font-size:34px}
        \\h1 b{background:linear-gradient(90deg,#ff5f6d,#ffc371,#47e891,#3fa9f5,#b06ab3);-webkit-background-clip:text;color:transparent}
        \\form{display:flex;gap:8px}
        \\input{flex:1;font-size:18px;padding:12px 16px;border-radius:24px;border:0;outline:0;background:#fff;color:#111}
        \\button{font-size:16px;padding:0 20px;border-radius:24px;border:0;background:#3fa9f5;color:#fff}
        \\.g{display:grid;grid-template-columns:repeat(auto-fill,minmax(150px,1fr));gap:12px;margin-top:36px}
        \\.g a{display:block;padding:14px 10px;border-radius:14px;background:rgba(255,255,255,.08);color:#eee;text-decoration:none;overflow:hidden;text-overflow:ellipsis;white-space:nowrap;font-size:14px}
        \\.g a:hover{background:rgba(255,255,255,.18)}
        \\.g small{display:block;color:#9ab;font-size:11px;overflow:hidden;text-overflow:ellipsis}
        \\p.h{color:#8aa;font-size:13px;margin-top:30px}
        \\</style></head><body><div class="w"><h1><b>Zig OS</b> Web</h1>
        \\<form action="https://duckduckgo.com/" method="get"><input name="q" placeholder="Search the web" autofocus><button>Search</button></form>
        \\<div class="g">
    ) catch {};
    for (bookmarks.items) |b| {
        const u = escapeHtml(b.url);
        const t = escapeHtml(b.title);
        defer c.g_free(u);
        defer c.g_free(t);
        const host = blk: {
            const s = span(u);
            const start = if (std.mem.indexOf(u8, s, "://")) |i| i + 3 else 0;
            const rest = s[start..];
            const end = std.mem.indexOfScalar(u8, rest, '/') orelse rest.len;
            break :blk rest[0..end];
        };
        const line = std.fmt.allocPrint(alloc, "<a href=\"{s}\">{s}<small>{s}</small></a>", .{ span(u), span(t), host }) catch continue;
        defer alloc.free(line);
        buf.appendSlice(alloc, line) catch {};
    }
    buf.appendSlice(alloc, "</div>") catch {};
    if (bookmarks.items.len == 0)
        buf.appendSlice(alloc, "<p class=\"h\">Press Ctrl+D or the star on any page to pin it here.</p>") catch {};
    buf.appendSlice(alloc, "</div></body></html>") catch {};
    const out = dupZ(buf.items);
    buf.deinit(alloc);
    return out;
}

fn loadStartPage(v: *c.WebKitWebView) void {
    const html = startPageHtml();
    defer alloc.free(html);
    c.g_object_set_data(@ptrCast(v), "zw-start", @ptrFromInt(1));
    c.webkit_web_view_load_html(v, html.ptr, "about:blank");
}

fn isStartUri(u: []const u8) bool {
    return u.len == 0 or std.mem.eql(u8, u, "about:blank");
}

// ---------------------------------------------------------------- tabs
fn currentView() ?*c.WebKitWebView {
    const n = c.gtk_notebook_get_current_page(notebook);
    if (n < 0) return null;
    const w = c.gtk_notebook_get_nth_page(notebook, n) orelse return null;
    return as(c.WebKitWebView, w);
}

fn tabLabel(v: *c.WebKitWebView) *c.GtkLabel {
    return as(c.GtkLabel, c.g_object_get_data(@ptrCast(v), "zw-label"));
}

fn updateTabsVisible() void {
    c.gtk_notebook_set_show_tabs(notebook, @intFromBool(c.gtk_notebook_get_n_pages(notebook) > 1));
}

fn setButtonIcon(btn: *c.GtkWidget, icon: [*:0]const u8, fallback: [*:0]const u8) ?*c.GtkWidget {
    if (use_icons) {
        const img = c.gtk_image_new_from_icon_name(icon, c.GTK_ICON_SIZE_BUTTON);
        c.gtk_button_set_image(as(c.GtkButton, btn), img);
        return img;
    }
    c.gtk_button_set_label(as(c.GtkButton, btn), fallback);
    return null;
}

fn mkButton(icon: [*:0]const u8, fallback: [*:0]const u8, tip: [*:0]const u8, cb: anytype) *c.GtkWidget {
    const b = c.gtk_button_new();
    _ = setButtonIcon(b, icon, fallback);
    c.gtk_widget_set_tooltip_text(b, tip);
    c.gtk_widget_set_can_focus(b, 0);
    connect(b, "clicked", cb, null);
    return b;
}

fn updateChrome() void {
    const v = currentView() orelse return;
    c.gtk_widget_set_sensitive(back_btn, c.webkit_web_view_can_go_back(v));
    c.gtk_widget_set_sensitive(fwd_btn, c.webkit_web_view_can_go_forward(v));
    const loading = c.webkit_web_view_is_loading(v) != 0;
    if (use_icons) {
        if (reload_img) |img| c.gtk_image_set_from_icon_name(as(c.GtkImage, img), if (loading) "process-stop-symbolic" else "view-refresh-symbolic", c.GTK_ICON_SIZE_BUTTON);
    } else c.gtk_button_set_label(as(c.GtkButton, reload_btn), if (loading) "✕" else "↻");
    const uri = span(c.webkit_web_view_get_uri(v));
    if (c.gtk_widget_has_focus(W(entry)) == 0) {
        c.gtk_entry_set_text(entry, if (isStartUri(uri)) "" else c.webkit_web_view_get_uri(v));
    }
    const p = c.webkit_web_view_get_estimated_load_progress(v);
    c.gtk_entry_set_progress_fraction(entry, if (loading and p < 1.0) p else 0.0);
    const title = span(c.webkit_web_view_get_title(v));
    const wt = printZ("{s}{s}ZWeb", .{ title, if (title.len > 0) " - " else "" });
    defer alloc.free(wt);
    c.gtk_window_set_title(as(c.GtkWindow, window), wt.ptr);
    const marked = !isStartUri(uri) and findBookmark(uri) != null;
    c.gtk_button_set_label(as(c.GtkButton, star_btn), if (marked) "★" else "☆");
}

fn onTitle(v: *c.WebKitWebView, _: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {
    var t = c.webkit_web_view_get_title(v);
    if (t == null or t[0] == 0) t = "New Tab";
    c.gtk_label_set_text(tabLabel(v), t);
    c.gtk_widget_set_tooltip_text(W(tabLabel(v)), t);
    recordHistory(v);
    if (currentView() == v) updateChrome();
}

fn onNotify(v: *c.WebKitWebView, _: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {
    if (currentView() == v) updateChrome();
}

fn onLoadChanged(v: *c.WebKitWebView, ev: c.WebKitLoadEvent, _: ?*anyopaque) callconv(.c) void {
    if (ev == c.WEBKIT_LOAD_COMMITTED) {
        const u = span(c.webkit_web_view_get_uri(v));
        if (!isStartUri(u)) {
            c.g_object_set_data(@ptrCast(v), "zw-start", null);
            if (currentView() == v) c.gtk_entry_set_text(entry, c.webkit_web_view_get_uri(v));
        }
    }
    if (ev == c.WEBKIT_LOAD_STARTED) c.g_object_set_data(@ptrCast(v), "zw-failed", null);
    if (ev == c.WEBKIT_LOAD_FINISHED) {
        if (c.g_object_get_data(@ptrCast(v), "zw-failed") == null) {
            c.g_object_set_data(@ptrCast(v), "zw-hist", @ptrFromInt(1));
            recordHistory(v);
        }
        saveSession(); // keep tabs even if the power dies
    }
    if (currentView() == v) updateChrome();
}

fn recordHistory(v: *c.WebKitWebView) void {
    if (c.g_object_get_data(@ptrCast(v), "zw-hist") == null) return;
    const uri = span(c.webkit_web_view_get_uri(v));
    if (!(std.mem.startsWith(u8, uri, "http://") or std.mem.startsWith(u8, uri, "https://"))) return;
    const title = span(c.webkit_web_view_get_title(v));
    if (title.len == 0) return; // wait for notify::title
    c.g_object_set_data(@ptrCast(v), "zw-hist", null);
    const it = Item{ .url = clean(uri), .title = clean(title) };
    if (history.items.len > 0 and std.mem.eql(u8, history.items[history.items.len - 1].url, it.url)) return;
    history.append(alloc, it) catch {};
    const line = printZ("{s}\t{s}\n", .{ it.url, it.title });
    defer alloc.free(line);
    appendLine("history.tsv", line);
    addCompletion(it.url, it.title);
}

fn onLoadFailed(v: *c.WebKitWebView, _: c.WebKitLoadEvent, _: [*c]const u8, _: ?*anyopaque, _: ?*anyopaque) callconv(.c) c.gboolean {
    c.g_object_set_data(@ptrCast(v), "zw-failed", @ptrFromInt(1));
    return 0;
}

fn onCreate(v: *c.WebKitWebView, _: *c.WebKitNavigationAction, _: ?*anyopaque) callconv(.c) *c.GtkWidget {
    const nv = newTab(null, v, true);
    return W(nv);
}

fn onClose(v: *c.WebKitWebView, _: ?*anyopaque) callconv(.c) void {
    closeTab(v);
}

fn onCrash(v: *c.WebKitWebView, reason: c.WebKitWebProcessTerminationReason, _: ?*anyopaque) callconv(.c) void {
    const msg: []const u8 = if (reason == c.WEBKIT_WEB_PROCESS_EXCEEDED_MEMORY_LIMIT) "used too much memory" else "crashed";
    const html = printZ("<html><body style='font-family:sans-serif;padding:40px'><h2>This page {s}.</h2><p>Press Reload (Ctrl+R) to try again.</p></body></html>", .{msg});
    defer alloc.free(html);
    c.webkit_web_view_load_alternate_html(v, html.ptr, c.webkit_web_view_get_uri(v), null);
}

fn onDecidePolicy(_: *c.WebKitWebView, decision: *c.WebKitPolicyDecision, kind: c.WebKitPolicyDecisionType, _: ?*anyopaque) callconv(.c) c.gboolean {
    switch (kind) {
        c.WEBKIT_POLICY_DECISION_TYPE_RESPONSE => {
            const rd = as(c.WebKitResponsePolicyDecision, decision);
            if (c.webkit_response_policy_decision_is_mime_type_supported(rd) == 0) {
                c.webkit_policy_decision_download(decision);
                return 1;
            }
        },
        c.WEBKIT_POLICY_DECISION_TYPE_NAVIGATION_ACTION => {
            const nd = as(c.WebKitNavigationPolicyDecision, decision);
            const act = c.webkit_navigation_policy_decision_get_navigation_action(nd);
            const mods = c.webkit_navigation_action_get_modifiers(act);
            if (c.webkit_navigation_action_get_mouse_button(act) == 2 or
                (c.webkit_navigation_action_is_user_gesture(act) != 0 and (mods & c.GDK_CONTROL_MASK) != 0 and
                    c.webkit_navigation_action_get_navigation_type(act) == c.WEBKIT_NAVIGATION_TYPE_LINK_CLICKED))
            {
                const req = c.webkit_navigation_action_get_request(act);
                const u = c.webkit_uri_request_get_uri(req);
                const z = dupZ(span(u));
                defer alloc.free(z);
                _ = newTab(z, null, false);
                c.webkit_policy_decision_ignore(decision);
                return 1;
            }
        },
        else => {},
    }
    return 0;
}

fn onTabCloseClicked(_: *c.GtkButton, v: *c.WebKitWebView) callconv(.c) void {
    closeTab(v);
}

fn disableFeature(s: *c.WebKitSettings, id: [*:0]const u8) void {
    const list = c.webkit_settings_get_all_features() orelse return;
    defer c.webkit_feature_list_unref(list);
    var i: c.gsize = 0;
    while (i < c.webkit_feature_list_get_length(list)) : (i += 1) {
        const f = c.webkit_feature_list_get(list, i);
        if (c.g_strcmp0(c.webkit_feature_get_identifier(f), id) == 0)
            c.webkit_settings_set_feature_enabled(s, f, 0);
    }
}

fn newTab(url: ?[:0]const u8, related: ?*c.WebKitWebView, switch_to: bool) *c.WebKitWebView {
    const v: *c.WebKitWebView = if (related) |r|
        as(c.WebKitWebView, c.webkit_web_view_new_with_related_view(r))
    else
        as(c.WebKitWebView, c.g_object_new(c.webkit_web_view_get_type(), "web-context", ctx, @as(?*anyopaque, null)));
    if (related == null) {
        const s = c.webkit_web_view_get_settings(v);
        c.webkit_settings_set_enable_smooth_scrolling(s, 1);
        c.webkit_settings_set_enable_back_forward_navigation_gestures(s, 1);
        c.webkit_settings_set_javascript_can_open_windows_automatically(s, 0);
        c.webkit_settings_set_enable_developer_extras(s, 0);
        c.webkit_settings_set_default_font_family(s, "DejaVu Sans");
        if (c.g_getenv("ZWEB_SOFTWARE") != null) {
            c.webkit_settings_set_hardware_acceleration_policy(s, c.WEBKIT_HARDWARE_ACCELERATION_POLICY_NEVER);
            // WebKit 2.52 starts graphics mode for a view transition even when that is off, and
            // then crashes this process (its AcceleratedBackingStore is null). Pages just skip
            // the animation when the feature is missing.
            disableFeature(s, "ViewTransitions");
            disableFeature(s, "CrossDocumentViewTransitions");
        }
    }

    // tab label: [title  x]
    const box = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 4);
    const label = c.gtk_label_new("New Tab");
    c.gtk_label_set_ellipsize(as(c.GtkLabel, label), c.PANGO_ELLIPSIZE_END);
    c.gtk_label_set_width_chars(as(c.GtkLabel, label), 16);
    c.gtk_label_set_max_width_chars(as(c.GtkLabel, label), 16);
    c.gtk_label_set_xalign(as(c.GtkLabel, label), 0);
    const close = c.gtk_button_new();
    _ = setButtonIcon(close, "window-close-symbolic", "✕");
    c.gtk_button_set_relief(as(c.GtkButton, close), c.GTK_RELIEF_NONE);
    c.gtk_widget_set_can_focus(close, 0);
    connect(close, "clicked", &onTabCloseClicked, v);
    c.gtk_box_pack_start(as(c.GtkBox, box), label, 1, 1, 0);
    c.gtk_box_pack_start(as(c.GtkBox, box), close, 0, 0, 0);
    c.gtk_widget_show_all(box);
    c.g_object_set_data(@ptrCast(v), "zw-label", label);

    connect(v, "notify::title", &onTitle, null);
    connect(v, "notify::uri", &onNotify, null);
    connect(v, "notify::estimated-load-progress", &onNotify, null);
    connect(v, "load-changed", &onLoadChanged, null);
    connect(v, "load-failed", &onLoadFailed, null);
    connect(v, "create", &onCreate, null);
    connect(v, "close", &onClose, null);
    connect(v, "decide-policy", &onDecidePolicy, null);
    connect(v, "web-process-terminated", &onCrash, null);

    c.gtk_widget_show(W(v));
    const cur = c.gtk_notebook_get_current_page(notebook);
    const idx = c.gtk_notebook_insert_page(notebook, W(v), box, cur + 1);
    c.gtk_notebook_set_tab_reorderable(notebook, W(v), 1);
    updateTabsVisible();
    if (switch_to) c.gtk_notebook_set_current_page(notebook, idx);

    if (related == null) {
        if (url) |u| c.webkit_web_view_load_uri(v, u.ptr) else loadStartPage(v);
    }
    return v;
}

fn closeTab(v: *c.WebKitWebView) void {
    const uri = span(c.webkit_web_view_get_uri(v));
    if (!isStartUri(uri)) closed_tabs.append(alloc, dupZ(uri)) catch {};
    const n = c.gtk_notebook_page_num(notebook, W(v));
    if (n >= 0) c.gtk_notebook_remove_page(notebook, n);
    if (c.gtk_notebook_get_n_pages(notebook) == 0) {
        saveSession();
        quitting = true;
        c.gtk_main_quit();
        return;
    }
    updateTabsVisible();
    updateChrome();
}

fn onSwitchPage(_: *c.GtkNotebook, _: *c.GtkWidget, _: c.guint, _: ?*anyopaque) callconv(.c) void {
    // runs after the switch (connected AFTER)
    c.gtk_widget_grab_focus(W(entry)); // drop focus so updateChrome can rewrite the entry
    if (currentView()) |v| c.gtk_widget_grab_focus(W(v));
    updateChrome();
    if (currentView()) |v| {
        if (c.g_object_get_data(@ptrCast(v), "zw-start") != null) c.gtk_widget_grab_focus(W(entry));
    }
}

// ---------------------------------------------------------------- navigation
fn looksLikeUrl(t: []const u8) bool {
    if (std.mem.indexOfScalar(u8, t, ' ') != null) return false;
    if (std.mem.startsWith(u8, t, "localhost")) return true;
    const dot = std.mem.indexOfScalar(u8, t, '.') orelse return false;
    return dot > 0 and dot + 1 < t.len;
}

fn loadInput(text_c: [*c]const u8) void {
    const t = std.mem.trim(u8, span(text_c), " \t");
    if (t.len == 0) return;
    const v = currentView() orelse return;
    var target: [:0]u8 = undefined;
    if (std.mem.indexOf(u8, t, "://") != null or std.mem.startsWith(u8, t, "about:") or
        std.mem.startsWith(u8, t, "file:") or std.mem.startsWith(u8, t, "data:"))
    {
        target = dupZ(t);
    } else if (t[0] == '/') {
        target = printZ("file://{s}", .{t});
    } else if (looksLikeUrl(t)) {
        // local devices (router pages, localhost) usually speak plain http
        const local = std.mem.startsWith(u8, t, "localhost") or std.ascii.isDigit(t[0]);
        target = printZ("{s}{s}", .{ if (local) "http://" else "https://", t });
    } else {
        const tz = dupZ(t);
        defer alloc.free(tz);
        const esc = c.g_uri_escape_string(tz.ptr, null, 0);
        defer c.g_free(esc);
        target = printZ("{s}{s}", .{ SEARCH_URL, span(esc) });
    }
    defer alloc.free(target);
    c.webkit_web_view_load_uri(v, target.ptr);
    c.gtk_widget_grab_focus(W(v));
}

fn onEntryActivate(e: *c.GtkEntry, _: ?*anyopaque) callconv(.c) void {
    loadInput(c.gtk_entry_get_text(e));
}

fn onBack(_: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {
    if (currentView()) |v| c.webkit_web_view_go_back(v);
}
fn onForward(_: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {
    if (currentView()) |v| c.webkit_web_view_go_forward(v);
}
fn onReload(_: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {
    const v = currentView() orelse return;
    if (c.webkit_web_view_is_loading(v) != 0) {
        c.webkit_web_view_stop_loading(v);
    } else if (isStartUri(span(c.webkit_web_view_get_uri(v)))) {
        loadStartPage(v);
    } else c.webkit_web_view_reload(v);
}
fn onNewTab(_: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {
    _ = newTab(null, null, true);
    c.gtk_widget_grab_focus(W(entry));
}

// ---------------------------------------------------------------- bookmarks
fn toggleBookmark() void {
    const v = currentView() orelse return;
    const uri = span(c.webkit_web_view_get_uri(v));
    if (isStartUri(uri)) return;
    if (findBookmark(uri)) |i| {
        _ = bookmarks.orderedRemove(i);
    } else {
        const title = span(c.webkit_web_view_get_title(v));
        bookmarks.append(alloc, .{ .url = clean(uri), .title = clean(if (title.len > 0) title else uri) }) catch {};
        addCompletion(bookmarks.items[bookmarks.items.len - 1].url, bookmarks.items[bookmarks.items.len - 1].title);
    }
    saveList("bookmarks.tsv", bookmarks.items);
    updateChrome();
}
fn onStar(_: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {
    toggleBookmark();
}

// ---------------------------------------------------------------- find in page
fn findController() ?*c.WebKitFindController {
    const v = currentView() orelse return null;
    return c.webkit_web_view_get_find_controller(v);
}
fn onFindChanged(e: *c.GtkSearchEntry, _: ?*anyopaque) callconv(.c) void {
    const fc = findController() orelse return;
    const t = c.gtk_entry_get_text(as(c.GtkEntry, e));
    if (t == null or t[0] == 0) {
        c.webkit_find_controller_search_finish(fc);
        return;
    }
    c.webkit_find_controller_search(fc, t, c.WEBKIT_FIND_OPTIONS_CASE_INSENSITIVE | c.WEBKIT_FIND_OPTIONS_WRAP_AROUND, std.math.maxInt(c.guint));
}
fn onFindNext(_: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {
    if (findController()) |fc| c.webkit_find_controller_search_next(fc);
}
fn onFindPrev(_: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {
    if (findController()) |fc| c.webkit_find_controller_search_previous(fc);
}
fn onFindStop(_: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {
    if (findController()) |fc| c.webkit_find_controller_search_finish(fc);
    c.gtk_search_bar_set_search_mode(as(c.GtkSearchBar, search_bar), 0);
    if (currentView()) |v| c.gtk_widget_grab_focus(W(v));
}
fn showFind() void {
    c.gtk_search_bar_set_search_mode(as(c.GtkSearchBar, search_bar), 1);
    c.gtk_widget_grab_focus(find_entry);
}

// ---------------------------------------------------------------- downloads
fn ensureDownloadsWindow() void {
    if (dl_window != null) return;
    const w = c.gtk_window_new(c.GTK_WINDOW_TOPLEVEL);
    c.gtk_window_set_title(as(c.GtkWindow, w), "Downloads");
    c.gtk_window_set_default_size(as(c.GtkWindow, w), 460, 300);
    c.gtk_window_set_transient_for(as(c.GtkWindow, w), as(c.GtkWindow, window));
    const sw = c.gtk_scrolled_window_new(null, null);
    dl_box = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 8);
    c.gtk_container_set_border_width(as(c.GtkContainer, dl_box), 12);
    c.gtk_container_add(as(c.GtkContainer, sw), dl_box);
    c.gtk_container_add(as(c.GtkContainer, w), sw);
    _ = c.g_signal_connect_data(@ptrCast(w), "delete-event", @ptrCast(&c.gtk_widget_hide_on_delete), null, null, 0);
    connect(w, "key-press-event", &onKey, null);
    dl_window = w;
}
fn showDownloads() void {
    ensureDownloadsWindow();
    c.gtk_widget_show_all(dl_window.?);
    c.gtk_window_present(as(c.GtkWindow, dl_window.?));
}

fn dlBar(d: *c.WebKitDownload) *c.GtkProgressBar {
    return as(c.GtkProgressBar, c.g_object_get_data(@ptrCast(d), "zw-bar"));
}

fn onDlDecide(d: *c.WebKitDownload, suggested: [*c]const u8, _: ?*anyopaque) callconv(.c) c.gboolean {
    const dlg = c.gtk_file_chooser_dialog_new("Save File", as(c.GtkWindow, window), c.GTK_FILE_CHOOSER_ACTION_SAVE, "_Cancel", c.GTK_RESPONSE_CANCEL, "_Save", c.GTK_RESPONSE_ACCEPT, @as(?*anyopaque, null));
    const fc = as(c.GtkFileChooser, dlg);
    c.gtk_file_chooser_set_do_overwrite_confirmation(fc, 1);
    c.gtk_window_set_default_size(as(c.GtkWindow, dlg), 760, 480);
    const sd = c.g_get_user_special_dir(c.G_USER_DIRECTORY_DOWNLOAD);
    const dir = if (sd != null and !std.mem.eql(u8, span(sd), span(c.g_get_home_dir())))
        c.g_strdup(sd)
    else
        c.g_build_filename(c.g_get_home_dir(), "Downloads", @as(?*anyopaque, null));
    defer c.g_free(dir);
    _ = c.g_mkdir_with_parents(dir, 0o755);
    _ = c.gtk_file_chooser_set_current_folder(fc, dir);
    c.gtk_file_chooser_set_current_name(fc, if (suggested != null and suggested[0] != 0) suggested else "download");
    const resp = c.gtk_dialog_run(as(c.GtkDialog, dlg));
    if (resp == c.GTK_RESPONSE_ACCEPT) {
        const uri = c.gtk_file_chooser_get_uri(fc);
        c.webkit_download_set_destination(d, uri);
        c.g_free(uri);
        c.gtk_widget_destroy(dlg);
        showDownloads();
    } else {
        c.gtk_widget_destroy(dlg);
        c.g_object_set_data(@ptrCast(d), "zw-cancelled", @ptrFromInt(1));
        c.webkit_download_cancel(d);
    }
    return 1;
}

fn onDlCreated(d: *c.WebKitDownload, dest: [*c]const u8, _: ?*anyopaque) callconv(.c) void {
    const name = c.g_path_get_basename(dest);
    defer c.g_free(name);
    const lbl = as(c.GtkLabel, c.g_object_get_data(@ptrCast(d), "zw-name"));
    c.gtk_label_set_text(lbl, name);
}

fn onDlProgress(d: *c.WebKitDownload, _: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {
    const p = c.webkit_download_get_estimated_progress(d);
    const bar = dlBar(d);
    c.gtk_progress_bar_set_fraction(bar, p);
    const mb = @as(f64, @floatFromInt(c.webkit_download_get_received_data_length(d))) / 1048576.0;
    const t = printZ("{d:.1} MB", .{mb});
    defer alloc.free(t);
    c.gtk_progress_bar_set_text(bar, t.ptr);
}

fn onDlFailed(d: *c.WebKitDownload, err: *c.GError, _: ?*anyopaque) callconv(.c) void {
    c.g_object_set_data(@ptrCast(d), "zw-failed", @ptrFromInt(1));
    const cancelled = c.g_object_get_data(@ptrCast(d), "zw-cancelled") != null;
    if (c.g_object_get_data(@ptrCast(d), "zw-bar") == null) return;
    c.gtk_progress_bar_set_text(dlBar(d), if (cancelled) "Cancelled" else err.message);
}

fn onDlFinished(d: *c.WebKitDownload, _: ?*anyopaque) callconv(.c) void {
    if (c.g_object_get_data(@ptrCast(d), "zw-failed") != null) return;
    const bar = dlBar(d);
    c.gtk_progress_bar_set_fraction(bar, 1.0);
    c.gtk_progress_bar_set_text(bar, "Done");
    const btn = W(c.g_object_get_data(@ptrCast(d), "zw-open"));
    c.gtk_widget_set_sensitive(btn, 1);
}

fn onDlOpen(_: *c.GtkButton, d: *c.WebKitDownload) callconv(.c) void {
    const dest = c.webkit_download_get_destination(d);
    if (dest != null) _ = c.g_app_info_launch_default_for_uri(dest, null, null);
}

fn onDownloadStarted(_: *c.WebKitWebContext, d: *c.WebKitDownload, _: ?*anyopaque) callconv(.c) void {
    ensureDownloadsWindow();
    _ = c.g_object_ref(@ptrCast(d));
    const row = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 8);
    const col = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 2);
    const name = c.gtk_label_new("Starting…");
    c.gtk_label_set_xalign(as(c.GtkLabel, name), 0);
    c.gtk_label_set_ellipsize(as(c.GtkLabel, name), c.PANGO_ELLIPSIZE_MIDDLE);
    const bar = c.gtk_progress_bar_new();
    c.gtk_progress_bar_set_show_text(as(c.GtkProgressBar, bar), 1);
    const open = c.gtk_button_new_with_label("Open");
    c.gtk_widget_set_sensitive(open, 0);
    c.gtk_widget_set_valign(open, c.GTK_ALIGN_CENTER);
    connect(open, "clicked", &onDlOpen, d);
    c.gtk_box_pack_start(as(c.GtkBox, col), name, 0, 0, 0);
    c.gtk_box_pack_start(as(c.GtkBox, col), bar, 0, 0, 0);
    c.gtk_box_pack_start(as(c.GtkBox, row), col, 1, 1, 0);
    c.gtk_box_pack_start(as(c.GtkBox, row), open, 0, 0, 0);
    c.gtk_box_pack_start(as(c.GtkBox, dl_box), row, 0, 0, 0);
    c.gtk_box_reorder_child(as(c.GtkBox, dl_box), row, 0);
    c.gtk_widget_show_all(row);
    c.g_object_set_data(@ptrCast(d), "zw-bar", bar);
    c.g_object_set_data(@ptrCast(d), "zw-name", name);
    c.g_object_set_data(@ptrCast(d), "zw-open", open);
    connect(d, "decide-destination", &onDlDecide, null);
    connect(d, "created-destination", &onDlCreated, null);
    connect(d, "notify::estimated-progress", &onDlProgress, null);
    connect(d, "failed", &onDlFailed, null);
    connect(d, "finished", &onDlFinished, null);
}

// ---------------------------------------------------------------- menu
fn onMenuOpenUrl(item: *c.GtkMenuItem, _: ?*anyopaque) callconv(.c) void {
    const u: [*c]const u8 = @ptrCast(c.g_object_get_data(@ptrCast(item), "zw-url"));
    if (currentView()) |v| c.webkit_web_view_load_uri(v, u);
}

fn addItem(m: *c.GtkWidget, label: [*:0]const u8, cb: anytype) *c.GtkWidget {
    const it = c.gtk_menu_item_new_with_mnemonic(label);
    connect(it, "activate", cb, null);
    c.gtk_menu_shell_append(as(c.GtkMenuShell, m), it);
    return it;
}

fn addUrlItem(m: *c.GtkWidget, it_: Item) void {
    const t = std.mem.sliceTo(it_.title, 0);
    const short = if (t.len > 60) printZ("{s}…", .{t[0..57]}) else dupZ(t);
    defer alloc.free(short);
    const it = c.gtk_menu_item_new_with_label(short.ptr);
    c.gtk_widget_set_tooltip_text(it, it_.url.ptr);
    c.g_object_set_data_full(@ptrCast(it), "zw-url", c.g_strdup(it_.url.ptr), c.g_free);
    connect(it, "activate", &onMenuOpenUrl, null);
    c.gtk_menu_shell_append(as(c.GtkMenuShell, m), it);
}

fn submenu(label: [*:0]const u8) *c.GtkWidget {
    const it = c.gtk_menu_item_new_with_mnemonic(label);
    const sm = c.gtk_menu_new();
    c.gtk_menu_item_set_submenu(as(c.GtkMenuItem, it), sm);
    c.gtk_menu_shell_append(as(c.GtkMenuShell, menu), it);
    return sm;
}

fn sep() void {
    c.gtk_menu_shell_append(as(c.GtkMenuShell, menu), c.gtk_separator_menu_item_new());
}

fn cbNewTab(_: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {
    onNewTab(null, null);
}
fn cbBookmark(_: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {
    toggleBookmark();
}
fn cbFind(_: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {
    showFind();
}
fn cbDownloads(_: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {
    showDownloads();
}
fn zoomBy(d: f64) void {
    const v = currentView() orelse return;
    var z = c.webkit_web_view_get_zoom_level(v);
    z = if (d == 0) 1.0 else std.math.clamp(z + d, 0.3, 3.0);
    c.webkit_web_view_set_zoom_level(v, z);
}
fn cbZoomIn(_: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {
    zoomBy(0.1);
}
fn cbZoomOut(_: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {
    zoomBy(-0.1);
}
fn cbZoomReset(_: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {
    zoomBy(0);
}
fn cbPrint(_: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {
    const v = currentView() orelse return;
    const op = c.webkit_print_operation_new(v);
    _ = c.webkit_print_operation_run_dialog(op, as(c.GtkWindow, window));
    c.g_object_unref(op);
}
fn confirm(text: [*:0]const u8) bool {
    const d = c.gtk_message_dialog_new(as(c.GtkWindow, window), c.GTK_DIALOG_MODAL, c.GTK_MESSAGE_QUESTION, c.GTK_BUTTONS_YES_NO, "%s", text);
    const r = c.gtk_dialog_run(as(c.GtkDialog, d));
    c.gtk_widget_destroy(d);
    return r == c.GTK_RESPONSE_YES;
}
fn cbClearHistory(_: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {
    if (!confirm("Clear browsing history?")) return;
    history.clearRetainingCapacity();
    saveList("history.tsv", history.items);
}
fn cbClearData(_: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {
    if (!confirm("Clear cookies, saved sign-ins and site data?\nYou will be signed out of websites.")) return;
    c.webkit_website_data_manager_clear(data_mgr, c.WEBKIT_WEBSITE_DATA_ALL, 0, null, null, null);
}
fn cbQuit(_: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {
    saveSession();
    quitting = true;
    c.gtk_main_quit();
}

fn rebuildMenu() void {
    // clear
    const kids = c.gtk_container_get_children(as(c.GtkContainer, menu));
    var l = kids;
    while (l != null) : (l = l.*.next) c.gtk_widget_destroy(W(l.*.data));
    c.g_list_free(kids);

    _ = addItem(menu, "_New Tab\tCtrl+T", &cbNewTab);
    sep();
    const v = currentView();
    const marked = if (v) |vv| findBookmark(span(c.webkit_web_view_get_uri(vv))) != null else false;
    _ = addItem(menu, if (marked) "Remove _Bookmark\tCtrl+D" else "_Bookmark This Page\tCtrl+D", &cbBookmark);
    const bm = submenu("Book_marks");
    if (bookmarks.items.len == 0) {
        const e = c.gtk_menu_item_new_with_label("(none yet)");
        c.gtk_widget_set_sensitive(e, 0);
        c.gtk_menu_shell_append(as(c.GtkMenuShell, bm), e);
    }
    for (bookmarks.items) |b| addUrlItem(bm, b);
    const hm = submenu("_History");
    var shown: usize = 0;
    var i = history.items.len;
    var seen = c.g_hash_table_new(c.g_str_hash, c.g_str_equal);
    defer c.g_hash_table_destroy(seen);
    while (i > 0 and shown < 25) {
        i -= 1;
        const h = history.items[i];
        if (c.g_hash_table_contains(seen, h.url.ptr) != 0) continue;
        _ = c.g_hash_table_add(seen, @constCast(@ptrCast(h.url.ptr)));
        addUrlItem(hm, h);
        shown += 1;
    }
    if (shown == 0) {
        const e = c.gtk_menu_item_new_with_label("(empty)");
        c.gtk_widget_set_sensitive(e, 0);
        c.gtk_menu_shell_append(as(c.GtkMenuShell, hm), e);
    }
    c.gtk_menu_shell_append(as(c.GtkMenuShell, hm), c.gtk_separator_menu_item_new());
    _ = addItem(hm, "_Clear History…", &cbClearHistory);
    _ = addItem(menu, "_Downloads\tCtrl+J", &cbDownloads);
    sep();
    _ = addItem(menu, "_Find in Page\tCtrl+F", &cbFind);
    _ = addItem(menu, "_Print…\tCtrl+P", &cbPrint);
    _ = addItem(menu, "Zoom _In\tCtrl++", &cbZoomIn);
    _ = addItem(menu, "Zoom _Out\tCtrl+-", &cbZoomOut);
    _ = addItem(menu, "_Actual Size\tCtrl+0", &cbZoomReset);
    sep();
    _ = addItem(menu, "Clear Cookies and Site Data…", &cbClearData);
    _ = addItem(menu, "_Quit\tCtrl+Q", &cbQuit);
    c.gtk_widget_show_all(menu);
    seen = seen;
}

fn onMenuToggled(btn: *c.GtkToggleButton, _: ?*anyopaque) callconv(.c) void {
    if (c.gtk_toggle_button_get_active(btn) != 0) rebuildMenu();
}

// ---------------------------------------------------------------- session
fn saveSession() void {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(alloc);
    const n = c.gtk_notebook_get_n_pages(notebook);
    var i: c_int = 0;
    while (i < n) : (i += 1) {
        const v = as(c.WebKitWebView, c.gtk_notebook_get_nth_page(notebook, i));
        const u = span(c.webkit_web_view_get_uri(v));
        if (isStartUri(u) or std.mem.startsWith(u8, u, "data:")) continue;
        buf.appendSlice(alloc, u) catch {};
        buf.append(alloc, '\n') catch {};
    }
    const p = path("session.txt");
    defer alloc.free(p);
    _ = c.g_file_set_contents(p.ptr, buf.items.ptr, @intCast(buf.items.len), null);
}

fn restoreSession() bool {
    const p = path("session.txt");
    defer alloc.free(p);
    var contents: [*c]u8 = null;
    var len: usize = 0;
    if (c.g_file_get_contents(p.ptr, &contents, &len, null) == 0) return false;
    defer c.g_free(contents);
    var any = false;
    var it = std.mem.splitScalar(u8, contents[0..len], '\n');
    while (it.next()) |line| {
        if (line.len == 0) continue;
        const z = dupZ(line);
        defer alloc.free(z);
        _ = newTab(z, null, !any);
        any = true;
    }
    return any;
}

fn onDelete(_: ?*anyopaque, _: ?*anyopaque, _: ?*anyopaque) callconv(.c) c.gboolean {
    saveSession();
    quitting = true;
    c.gtk_main_quit();
    return 0;
}

// ---------------------------------------------------------------- keys
// GdkEvent is a C union with bitfields that Zig cannot translate; use opaque pointers.
extern "c" fn gdk_event_get_state(ev: *anyopaque, state: *c.GdkModifierType) c.gboolean;
extern "c" fn gdk_event_get_keyval(ev: *anyopaque, keyval: *c.guint) c.gboolean;
fn onKey(_: *c.GtkWidget, evp: ?*anyopaque, _: ?*anyopaque) callconv(.c) c.gboolean {
    const ev = evp.?;
    var state: c.GdkModifierType = 0;
    var keyval: c.guint = 0;
    _ = gdk_event_get_state(ev, &state);
    _ = gdk_event_get_keyval(ev, &keyval);
    const mods = state & (c.GDK_CONTROL_MASK | c.GDK_SHIFT_MASK | c.GDK_MOD1_MASK);
    const ctrl = (mods & c.GDK_CONTROL_MASK) != 0;
    const shift = (mods & c.GDK_SHIFT_MASK) != 0;
    const alt = (mods & c.GDK_MOD1_MASK) != 0;
    const k = c.gdk_keyval_to_lower(keyval);
    const v = currentView();
    if (ctrl and !alt) {
        switch (k) {
            c.GDK_KEY_t => {
                if (shift) {
                    if (closed_tabs.pop()) |u| {
                        _ = newTab(u, null, true);
                        alloc.free(u);
                    }
                } else onNewTab(null, null);
                return 1;
            },
            c.GDK_KEY_w => {
                if (v) |vv| closeTab(vv);
                return 1;
            },
            c.GDK_KEY_l => {
                c.gtk_widget_grab_focus(W(entry));
                return 1;
            },
            c.GDK_KEY_r => {
                onReload(null, null);
                return 1;
            },
            c.GDK_KEY_d => {
                toggleBookmark();
                return 1;
            },
            c.GDK_KEY_f => {
                showFind();
                return 1;
            },
            c.GDK_KEY_g => {
                if (shift) onFindPrev(null, null) else onFindNext(null, null);
                return 1;
            },
            c.GDK_KEY_j => {
                showDownloads();
                return 1;
            },
            c.GDK_KEY_p => {
                cbPrint(null, null);
                return 1;
            },
            c.GDK_KEY_q => {
                cbQuit(null, null);
                return 1;
            },
            c.GDK_KEY_plus, c.GDK_KEY_equal, c.GDK_KEY_KP_Add => {
                zoomBy(0.1);
                return 1;
            },
            c.GDK_KEY_minus, c.GDK_KEY_KP_Subtract => {
                zoomBy(-0.1);
                return 1;
            },
            c.GDK_KEY_0, c.GDK_KEY_KP_0 => {
                zoomBy(0);
                return 1;
            },
            c.GDK_KEY_Tab, c.GDK_KEY_ISO_Left_Tab, c.GDK_KEY_Page_Down, c.GDK_KEY_Page_Up => {
                const back = shift or k == c.GDK_KEY_ISO_Left_Tab or k == c.GDK_KEY_Page_Up;
                const n = c.gtk_notebook_get_n_pages(notebook);
                const cur = c.gtk_notebook_get_current_page(notebook);
                c.gtk_notebook_set_current_page(notebook, @mod(cur + (if (back) n - 1 else 1), n));
                return 1;
            },
            else => {},
        }
    }
    if (alt and !ctrl) {
        if (k == c.GDK_KEY_Left) {
            onBack(null, null);
            return 1;
        }
        if (k == c.GDK_KEY_Right) {
            onForward(null, null);
            return 1;
        }
        if (k == c.GDK_KEY_Home) {
            if (v) |vv| loadStartPage(vv);
            return 1;
        }
    }
    if (mods == 0) {
        if (k == c.GDK_KEY_F5) {
            onReload(null, null);
            return 1;
        }
        if (k == c.GDK_KEY_F6) {
            c.gtk_widget_grab_focus(W(entry));
            return 1;
        }
        if (k == c.GDK_KEY_F11) {
            const st = c.gdk_window_get_state(c.gtk_widget_get_window(window));
            if ((st & c.GDK_WINDOW_STATE_FULLSCREEN) != 0)
                c.gtk_window_unfullscreen(as(c.GtkWindow, window))
            else
                c.gtk_window_fullscreen(as(c.GtkWindow, window));
            return 1;
        }
        if (k == c.GDK_KEY_Escape and c.gtk_widget_has_focus(W(entry)) != 0) {
            updateChrome();
            if (v) |vv| c.gtk_widget_grab_focus(W(vv));
            return 1;
        }
    }
    return 0;
}

fn onEntryFocusOut(_: ?*anyopaque, _: ?*anyopaque, _: ?*anyopaque) callconv(.c) c.gboolean {
    return 0;
}

fn onEntryFocusIn(e: *c.GtkWidget, _: ?*anyopaque, _: ?*anyopaque) callconv(.c) c.gboolean {
    c.gtk_editable_select_region(as(c.GtkEditable, e), 0, -1);
    return 0;
}

// ---------------------------------------------------------------- graphics check
const EglDisplay = ?*anyopaque;

fn sym(comptime T: type, lib: ?*anyopaque, name: [*:0]const u8) ?T {
    return @ptrCast(@alignCast(c.dlsym(lib orelse return null, name) orelse return null));
}

/// True if EGL starts on this render node with a real driver and a chip that ZWeb can use well.
fn goodGpu(node: [*:0]const u8) bool {
    const fd = std.posix.openZ(node, .{ .ACCMODE = .RDWR, .CLOEXEC = true }, 0) catch return false;
    const gbm = c.dlopen("libgbm.so.1", c.RTLD_NOW);
    const egl = c.dlopen("libEGL.so.1", c.RTLD_NOW);
    const createDevice = sym(*const fn (c_int) callconv(.c) ?*anyopaque, gbm, "gbm_create_device") orelse return false;
    const getDisplay = sym(*const fn (c_uint, ?*anyopaque, ?*const anyopaque) callconv(.c) EglDisplay, egl, "eglGetPlatformDisplay") orelse return false;
    const initialize = sym(*const fn (EglDisplay, ?*c_int, ?*c_int) callconv(.c) c_uint, egl, "eglInitialize") orelse return false;
    const getProc = sym(*const fn ([*:0]const u8) callconv(.c) ?*anyopaque, egl, "eglGetProcAddress") orelse return false;
    const bindApi = sym(*const fn (c_uint) callconv(.c) c_uint, egl, "eglBindAPI") orelse return false;
    const createContext = sym(*const fn (EglDisplay, ?*anyopaque, ?*anyopaque, [*]const c_int) callconv(.c) ?*anyopaque, egl, "eglCreateContext") orelse return false;
    const EGL_PLATFORM_GBM = 0x31D7;
    const EGL_OPENGL_ES_API = 0x30A0;
    const dev = createDevice(fd) orelse return false;
    const dpy = getDisplay(EGL_PLATFORM_GBM, dev, null) orelse return false;
    if (initialize(dpy, null, null) == 0) return false;
    // Mesa's processor-only drivers are "swrast" and "kms_swrast"; no name = not Mesa, a real one
    if (getProc("eglGetDisplayDriverName")) |f| {
        const driverName: *const fn (EglDisplay) callconv(.c) [*c]const u8 = @ptrCast(@alignCast(f));
        if (std.mem.indexOf(u8, span(driverName(dpy)), "swrast") != null) return false;
    }
    // Chips without OpenGL ES 3 (Intel before 2011) can't decode web video either, and ZWeb is
    // only tested on them in processor mode
    const es3 = [_]c_int{ 0x3098, 3, 0x3038 }; // EGL_CONTEXT_CLIENT_VERSION, 3, EGL_NONE
    return bindApi(EGL_OPENGL_ES_API) != 0 and createContext(dpy, null, null, &es3) != null;
}

/// True if ZWeb should draw with the graphics chip. A render node alone isn't enough: the kernel
/// also makes one for chips that our Mesa has no driver for (AMD, NVIDIA), and EGL then quietly
/// draws on the processor. Runs in a child process, because software EGL would leave tens of MB
/// behind in this one, and a driver that crashes must not take ZWeb with it.
fn useGpu() bool {
    // the desktop fell back to the processor after its graphics driver kept crashing
    if (c.g_strcmp0(c.g_getenv("WLR_RENDERER"), "pixman") == 0) return false;
    const pid = std.posix.fork() catch return true;
    if (pid == 0) {
        var n: u32 = 128;
        while (n < 136) : (n += 1) {
            var buf: [32]u8 = undefined;
            const node = std.fmt.bufPrintZ(&buf, "/dev/dri/renderD{d}", .{n}) catch break;
            if (goodGpu(node)) std.c._exit(0);
        }
        std.c._exit(1);
    }
    const status = std.posix.waitpid(pid, 0).status;
    return std.posix.W.IFEXITED(status) and std.posix.W.EXITSTATUS(status) == 0;
}

// ---------------------------------------------------------------- main
pub fn main() void {
    var argc: c_int = @intCast(std.os.argv.len);
    var argv: [*c][*c]u8 = @ptrCast(std.os.argv.ptr);
    // Without a working graphics driver, WebKit's DMA-BUF renderer runs on software GL: hundreds
    // of MB extra and twice the processor work on video, so use the plain path.
    if (!useGpu()) {
        _ = c.g_setenv("WEBKIT_DISABLE_DMABUF_RENDERER", "1", 0);
        _ = c.g_setenv("ZWEB_SOFTWARE", "1", 0);
        // GTK would otherwise start software GL for its own window: another 250 MB
        _ = c.g_setenv("GDK_GL", "disable", 0);
    }
    c.g_set_prgname("zweb");
    c.g_set_application_name("ZWeb");
    c.gtk_init(&argc, &argv);

    // data directories (sign-ins and cookies persist here)
    data_dir = printZ("{s}/zweb", .{span(c.g_get_user_data_dir())});
    _ = c.g_mkdir_with_parents(data_dir.ptr, 0o700);
    const cache_dir = printZ("{s}/zweb", .{span(c.g_get_user_cache_dir())});
    _ = c.g_mkdir_with_parents(cache_dir.ptr, 0o700);

    data_mgr = as(c.WebKitWebsiteDataManager, c.webkit_website_data_manager_new(
        "base-data-directory",
        data_dir.ptr,
        "base-cache-directory",
        cache_dir.ptr,
        @as(?*anyopaque, null),
    ));
    // WebKit's page process only starts freeing old memory at 1 GB (a third of its 3 GB default
    // limit). Start at 400 MB instead, and look every 10 seconds, not every 30. The harder
    // cleanup, which also drops compiled scripts, waits until about 1 GB. Nothing is killed.
    const mem = c.webkit_memory_pressure_settings_new();
    c.webkit_memory_pressure_settings_set_memory_limit(mem, 1200);
    c.webkit_memory_pressure_settings_set_strict_threshold(mem, 0.85);
    c.webkit_memory_pressure_settings_set_poll_interval(mem, 10);
    ctx = as(c.WebKitWebContext, c.g_object_new(
        c.webkit_web_context_get_type(),
        "website-data-manager",
        data_mgr,
        "memory-pressure-settings",
        mem,
        @as(?*anyopaque, null),
    ));
    c.webkit_memory_pressure_settings_free(mem);
    const cookies = path("cookies.sqlite");
    c.webkit_cookie_manager_set_persistent_storage(c.webkit_website_data_manager_get_cookie_manager(data_mgr), cookies.ptr, c.WEBKIT_COOKIE_PERSISTENT_STORAGE_SQLITE);
    c.webkit_web_context_set_cache_model(ctx, c.WEBKIT_CACHE_MODEL_WEB_BROWSER);
    c.webkit_web_context_set_spell_checking_enabled(ctx, 1);
    var langs = [_][*c]const u8{ "en_US", null };
    c.webkit_web_context_set_spell_checking_languages(ctx, @ptrCast(&langs));
    connect(ctx, "download-started", &onDownloadStarted, null);

    // completion store (url, title) + saved lists
    comp_seen = c.g_hash_table_new_full(c.g_str_hash, c.g_str_equal, c.g_free, null).?;
    var types = [_]c.GType{ c.G_TYPE_STRING, c.G_TYPE_STRING };
    comp_store = c.gtk_list_store_newv(2, &types);
    loadList("bookmarks.tsv", &bookmarks);
    loadList("history.tsv", &history);
    if (history.items.len > MAX_HISTORY) {
        const drop = history.items.len - MAX_HISTORY;
        std.mem.copyForwards(Item, history.items[0..MAX_HISTORY], history.items[drop..]);
        history.shrinkRetainingCapacity(MAX_HISTORY);
        saveList("history.tsv", history.items);
    }
    for (bookmarks.items) |b| addCompletion(b.url, b.title);
    var hi = history.items.len;
    var added: usize = 0;
    while (hi > 0 and added < 1000) : (added += 1) {
        hi -= 1;
        addCompletion(history.items[hi].url, history.items[hi].title);
    }

    use_icons = c.gtk_icon_theme_has_icon(c.gtk_icon_theme_get_default(), "go-previous-symbolic") != 0;

    // window + header bar
    window = c.gtk_window_new(c.GTK_WINDOW_TOPLEVEL);
    c.gtk_window_set_default_size(as(c.GtkWindow, window), 1200, 700);
    c.gtk_window_set_icon_name(as(c.GtkWindow, window), "zweb");
    const hb = c.gtk_header_bar_new();
    c.gtk_header_bar_set_show_close_button(as(c.GtkHeaderBar, hb), 1);
    back_btn = mkButton("go-previous-symbolic", "←", "Back (Alt+Left)", &onBack);
    fwd_btn = mkButton("go-next-symbolic", "→", "Forward (Alt+Right)", &onForward);
    reload_btn = c.gtk_button_new();
    reload_img = setButtonIcon(reload_btn, "view-refresh-symbolic", "↻");
    c.gtk_widget_set_tooltip_text(reload_btn, "Reload (Ctrl+R)");
    c.gtk_widget_set_can_focus(reload_btn, 0);
    connect(reload_btn, "clicked", &onReload, null);
    const nav = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 0);
    c.gtk_style_context_add_class(c.gtk_widget_get_style_context(nav), "linked");
    c.gtk_box_pack_start(as(c.GtkBox, nav), back_btn, 0, 0, 0);
    c.gtk_box_pack_start(as(c.GtkBox, nav), fwd_btn, 0, 0, 0);
    c.gtk_header_bar_pack_start(as(c.GtkHeaderBar, hb), nav);
    c.gtk_header_bar_pack_start(as(c.GtkHeaderBar, hb), reload_btn);

    entry = as(c.GtkEntry, c.gtk_entry_new());
    c.gtk_entry_set_placeholder_text(entry, "Search or enter address");
    c.gtk_entry_set_input_purpose(entry, c.GTK_INPUT_PURPOSE_URL);
    c.gtk_entry_set_width_chars(entry, 30);
    c.gtk_entry_set_max_width_chars(entry, 200);
    c.gtk_widget_set_hexpand(W(entry), 1);
    connect(entry, "activate", &onEntryActivate, null);
    const comp = c.gtk_entry_completion_new();
    c.gtk_entry_completion_set_model(comp, @ptrCast(comp_store));
    c.gtk_entry_completion_set_text_column(comp, 0);
    c.gtk_entry_completion_set_minimum_key_length(comp, 2);
    c.gtk_entry_completion_set_match_func(comp, @ptrCast(&completionMatch), null, null);
    connect(comp, "match-selected", &completionSelected, null);
    c.gtk_entry_set_completion(entry, comp);
    c.gtk_header_bar_set_custom_title(as(c.GtkHeaderBar, hb), W(entry));

    menu = c.gtk_menu_new();
    const menu_btn = c.gtk_menu_button_new();
    c.gtk_menu_button_set_popup(as(c.GtkMenuButton, menu_btn), menu);
    if (use_icons) {
        c.gtk_button_set_image(as(c.GtkButton, menu_btn), c.gtk_image_new_from_icon_name("open-menu-symbolic", c.GTK_ICON_SIZE_BUTTON));
    } else {
        c.gtk_button_set_label(as(c.GtkButton, menu_btn), "☰");
    }
    c.gtk_widget_set_tooltip_text(menu_btn, "Menu");
    c.gtk_widget_set_can_focus(menu_btn, 0);
    connect(menu_btn, "toggled", &onMenuToggled, null);
    c.gtk_header_bar_pack_end(as(c.GtkHeaderBar, hb), menu_btn);
    const newtab_btn = mkButton("tab-new-symbolic", "+", "New Tab (Ctrl+T)", &onNewTab);
    c.gtk_header_bar_pack_end(as(c.GtkHeaderBar, hb), newtab_btn);
    star_btn = c.gtk_button_new_with_label("☆");
    c.gtk_widget_set_tooltip_text(star_btn, "Bookmark this page (Ctrl+D)");
    c.gtk_widget_set_can_focus(star_btn, 0);
    connect(star_btn, "clicked", &onStar, null);
    c.gtk_header_bar_pack_end(as(c.GtkHeaderBar, hb), star_btn);
    c.gtk_window_set_titlebar(as(c.GtkWindow, window), hb);

    // find bar + tabs
    const vbox = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 0);
    search_bar = c.gtk_search_bar_new();
    find_entry = c.gtk_search_entry_new();
    c.gtk_entry_set_width_chars(as(c.GtkEntry, find_entry), 30);
    const fbox = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 4);
    c.gtk_box_pack_start(as(c.GtkBox, fbox), find_entry, 0, 0, 0);
    c.gtk_box_pack_start(as(c.GtkBox, fbox), mkButton("go-up-symbolic", "↑", "Previous (Shift+Ctrl+G)", &onFindPrev), 0, 0, 0);
    c.gtk_box_pack_start(as(c.GtkBox, fbox), mkButton("go-down-symbolic", "↓", "Next (Ctrl+G)", &onFindNext), 0, 0, 0);
    c.gtk_container_add(as(c.GtkContainer, search_bar), fbox);
    c.gtk_search_bar_connect_entry(as(c.GtkSearchBar, search_bar), as(c.GtkEntry, find_entry));
    c.gtk_search_bar_set_show_close_button(as(c.GtkSearchBar, search_bar), 1);
    connect(find_entry, "search-changed", &onFindChanged, null);
    connect(find_entry, "activate", &onFindNext, null);
    connect(find_entry, "next-match", &onFindNext, null);
    connect(find_entry, "previous-match", &onFindPrev, null);
    connect(find_entry, "stop-search", &onFindStop, null);
    c.gtk_box_pack_start(as(c.GtkBox, vbox), search_bar, 0, 0, 0);

    notebook = as(c.GtkNotebook, c.gtk_notebook_new());
    c.gtk_notebook_set_scrollable(notebook, 1);
    c.gtk_notebook_set_show_border(notebook, 0);
    connectAfter(notebook, "switch-page", &onSwitchPage, null);
    c.gtk_box_pack_start(as(c.GtkBox, vbox), W(notebook), 1, 1, 0);
    c.gtk_container_add(as(c.GtkContainer, window), vbox);

    connect(window, "key-press-event", &onKey, null);
    connect(window, "delete-event", &onDelete, null);
    c.gtk_widget_show_all(window);

    // tabs: command-line URLs, else the saved session, else the start page
    var opened = restoreSession();
    var ai: usize = 1;
    while (ai < @as(usize, @intCast(argc))) : (ai += 1) {
        const a = span(argv[ai]);
        if (a.len == 0 or a[0] == '-') continue;
        const f = c.g_file_new_for_commandline_arg(argv[ai]);
        const u = if (std.mem.indexOf(u8, a, "://") != null or std.mem.startsWith(u8, a, "about:")) c.g_strdup(argv[ai]) else c.g_file_get_uri(f);
        c.g_object_unref(f);
        _ = newTab(dupZ(span(u)), null, !opened);
        c.g_free(u);
        opened = true;
    }
    if (!opened) {
        _ = newTab(null, null, true);
        c.gtk_widget_grab_focus(W(entry));
    }
    updateChrome();
    c.gtk_main();
}
