const std = @import("std");
const as = @import("appstream.zig");
pub const c = @cImport({
    @cInclude("gtk/gtk.h");
    @cInclude("flatpak/flatpak.h");
    @cInclude("zlib.h");
});

const alloc = std.heap.c_allocator;
const REMOTE = "flathub";
const DEFAULT_REPO_URL = "https://dl.flathub.org/repo/flathub.flatpakrepo";
const ARCH = "x86_64";

// ---------------------------------------------------------------- small helpers

fn sig(obj: anytype, name: [*:0]const u8, cb: anytype, data: ?*anyopaque) void {
    _ = c.g_signal_connect_data(@ptrCast(obj), name, @ptrCast(cb), data, null, 0);
}
fn W(x: anytype) *c.GtkWidget {
    return @ptrCast(@alignCast(x));
}
fn C(x: anytype) *c.GtkContainer {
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
    if (cls) |k| addClass(l, k);
    return l;
}
fn humanSize(bytes: u64, buf: []u8) []const u8 {
    const b: f64 = @floatFromInt(bytes);
    if (bytes < 1_000_000) return std.fmt.bufPrint(buf, "{d:.0} KB", .{b / 1e3}) catch "";
    if (bytes < 1_000_000_000) return std.fmt.bufPrint(buf, "{d:.0} MB", .{b / 1e6}) catch "";
    return std.fmt.bufPrint(buf, "{d:.1} GB", .{b / 1e9}) catch "";
}
fn gerrMsg(err: ?*c.GError) []const u8 {
    return if (err) |e| span(e.message) else "unknown error";
}
fn exists(p: []const u8) bool {
    std.fs.accessAbsolute(p, .{}) catch return false;
    return true;
}

// ---------------------------------------------------------------- app launching

/// Chromium/Electron apps refuse to start as root unless told --no-sandbox (Flatpak's
/// own sandbox still applies). The Zig OS session runs as root, so find those apps.
fn isChromiumBased(files_dir: []const u8) bool {
    var dir = std.fs.openDirAbsolute(files_dir, .{ .iterate = true }) catch return false;
    defer dir.close();
    var walker = dir.walk(alloc) catch return false;
    defer walker.deinit();
    var n: usize = 0;
    while (walker.next() catch null) |e| {
        n += 1;
        if (n > 20000) break;
        if (std.mem.eql(u8, e.basename, "chrome_100_percent.pak") or std.mem.eql(u8, e.basename, "chrome-sandbox") or
            std.mem.eql(u8, e.basename, "zypak-wrapper") or std.mem.eql(u8, e.basename, "zypak-wrapper.sh")) return true;
    }
    return false;
}

fn runApp(id: []const u8) u8 {
    const inst = c.flatpak_installation_new_system(null, null) orelse return 1;
    defer c.g_object_unref(inst);
    const idz = dupZ(id);
    const ref = c.flatpak_installation_get_current_installed_app(inst, idz.ptr, null, null) orelse return 1;
    defer c.g_object_unref(ref);
    var extra: ?[*:0]const u8 = null;
    if (std.posix.geteuid() == 0) {
        const dd = span(c.flatpak_installed_ref_get_deploy_dir(ref));
        const files = fmtZ("{s}/files", .{dd});
        // extra-data apps (e.g. browsers downloaded at install) keep their payload in files/extra
        if (isChromiumBased(files)) extra = "--no-sandbox";
    }
    var argv = [_:null]?[*:0]const u8{ "/usr/bin/flatpak", "run", idz.ptr, extra, null };
    if (extra == null) argv[3] = null;
    std.posix.execveZ("/usr/bin/flatpak", @ptrCast(&argv), @ptrCast(std.c.environ)) catch {};
    return 1;
}

fn launch(id: []const u8) void {
    const self = std.fs.selfExePathAlloc(alloc) catch return;
    const selfz = dupZ(self);
    const idz = dupZ(id);
    var argv = [_:null]?[*:0]const u8{ selfz.ptr, "--run", idz.ptr, null };
    _ = c.g_spawn_async(null, @ptrCast(&argv), null, 0, null, null, null, null);
}

// ---------------------------------------------------------------- worker thread

const JobKind = enum { setup, refresh, install, remove, update, check_updates };
const Job = struct { kind: JobKind, id: [:0]const u8 = "", ref: [:0]const u8 = "" };

const Msg = union(enum) {
    progress: struct { id: [:0]const u8, pct: i32, text: [:0]const u8 },
    done: struct { id: [:0]const u8, kind: JobKind, ok: bool, err: [:0]const u8 },
    catalog: *as.Catalog,
    setup_failed: [:0]const u8,
    updates: [][:0]const u8,
    status: [:0]const u8,
};

const Q = struct {
    var mutex: std.Thread.Mutex = .{};
    var cond: std.Thread.Condition = .{};
    var jobs: std.ArrayList(Job) = .empty;
};

fn enqueue(j: Job) void {
    Q.mutex.lock();
    defer Q.mutex.unlock();
    Q.jobs.append(alloc, j) catch return;
    Q.cond.signal();
}

fn post(m: Msg) void {
    const p = alloc.create(Msg) catch return;
    p.* = m;
    _ = c.g_idle_add(onMsg, p);
}

var repo_url: [:0]const u8 = DEFAULT_REPO_URL;
var debug = false;

// state of the job running on the worker (worker thread only)
const Cur = struct {
    var id: [:0]const u8 = "";
    var verb: []const u8 = "Installing";
    var n_ops: i32 = 1;
    var op_index: i32 = -1;
    var last_pct: i32 = -1;
    var err: ?[:0]u8 = null;
};

fn onProgressChanged(p: ?*c.FlatpakTransactionProgress, _: ?*anyopaque) callconv(.c) void {
    const pr = c.flatpak_transaction_progress_get_progress(p);
    const total = @divTrunc(@max(Cur.op_index, 0) * 100 + pr, @max(Cur.n_ops, 1));
    if (total == Cur.last_pct) return;
    Cur.last_pct = total;
    post(.{ .progress = .{ .id = Cur.id, .pct = total, .text = fmtZ("{s}…  {d}%", .{ Cur.verb, total }) } });
}

fn onNewOperation(t: ?*c.FlatpakTransaction, op: ?*c.FlatpakTransactionOperation, p: ?*c.FlatpakTransactionProgress, _: ?*anyopaque) callconv(.c) void {
    Cur.op_index += 1;
    const ops = c.flatpak_transaction_get_operations(t);
    Cur.n_ops = @intCast(c.g_list_length(ops));
    c.g_list_free_full(ops, c.g_object_unref);
    _ = op;
    c.flatpak_transaction_progress_set_update_frequency(p, 300);
    sig(p, "changed", &onProgressChanged, null);
    onProgressChanged(p, null);
}

fn onOpError(_: ?*c.FlatpakTransaction, _: ?*c.FlatpakTransactionOperation, err: ?*c.GError, details: c.gint, _: ?*anyopaque) callconv(.c) c.gboolean {
    if (details & c.FLATPAK_TRANSACTION_ERROR_DETAILS_NON_FATAL != 0) return 1;
    if (Cur.err == null) Cur.err = dupZ(gerrMsg(err));
    return 0;
}
fn onReady(_: ?*c.FlatpakTransaction, _: ?*anyopaque) callconv(.c) c.gboolean {
    return 1;
}
fn onChooseRemote(_: ?*c.FlatpakTransaction, _: [*c]const u8, _: [*c]const u8, _: [*c]const [*c]const u8, _: ?*anyopaque) callconv(.c) c.gint {
    return 0;
}

fn runTransaction(inst: *c.FlatpakInstallation, job: Job) ?[:0]u8 {
    var err: ?*c.GError = null;
    const t = c.flatpak_transaction_new_for_installation(inst, null, &err) orelse return dupZ(gerrMsg(err));
    defer c.g_object_unref(t);
    sig(t, "new-operation", &onNewOperation, null);
    sig(t, "operation-error", &onOpError, null);
    sig(t, "ready", &onReady, null);
    sig(t, "choose-remote-for-ref", &onChooseRemote, null);
    Cur.op_index = -1;
    Cur.n_ops = 1;
    Cur.last_pct = -1;
    Cur.err = null;
    const ok = switch (job.kind) {
        .install => c.flatpak_transaction_add_install(t, REMOTE, job.ref.ptr, null, &err),
        .remove => c.flatpak_transaction_add_uninstall(t, job.ref.ptr, &err),
        .update => blk: {
            if (job.ref.len > 0) break :blk c.flatpak_transaction_add_update(t, job.ref.ptr, null, null, &err);
            // update everything that has an update (apps, runtimes, drivers)
            const list = c.flatpak_installation_list_installed_refs_for_update(inst, null, &err) orelse break :blk 0;
            defer c.g_ptr_array_unref(list);
            var any: c.gboolean = 1;
            var i: c.guint = 0;
            while (i < list.*.len) : (i += 1) {
                const r: *c.FlatpakRef = @ptrCast(@alignCast(list.*.pdata[i]));
                const f = c.flatpak_ref_format_ref(r);
                defer c.g_free(f);
                if (c.flatpak_transaction_add_update(t, f, null, null, null) == 0) any = 0;
            }
            break :blk any;
        },
        else => 1,
    };
    if (ok == 0) return dupZ(gerrMsg(err));
    if (c.flatpak_transaction_is_empty(t) != 0) return null;
    if (c.flatpak_transaction_run(t, null, &err) == 0) {
        if (Cur.err) |e| return e;
        return dupZ(gerrMsg(err));
    }
    return null;
}

/// After a remove: drop runtimes nothing uses any more, so space comes back.
fn removeUnused(inst: *c.FlatpakInstallation) void {
    const list = c.flatpak_installation_list_unused_refs(inst, null, null, null) orelse return;
    defer c.g_ptr_array_unref(list);
    if (list.*.len == 0) return;
    const t = c.flatpak_transaction_new_for_installation(inst, null, null) orelse return;
    defer c.g_object_unref(t);
    var i: c.guint = 0;
    while (i < list.*.len) : (i += 1) {
        const f = c.flatpak_ref_format_ref(@ptrCast(@alignCast(list.*.pdata[i])));
        defer c.g_free(f);
        _ = c.flatpak_transaction_add_uninstall(t, f, null);
    }
    _ = c.flatpak_transaction_run(t, null, null);
}

fn hasRemote(inst: *c.FlatpakInstallation) bool {
    const r = c.flatpak_installation_get_remote_by_name(inst, REMOTE, null, null) orelse return false;
    c.g_object_unref(r);
    return true;
}

fn addRemote() ?[:0]u8 {
    var argv = [_:null]?[*:0]const u8{ "/usr/bin/flatpak", "remote-add", "--system", "--if-not-exists", REMOTE, repo_url.ptr, null };
    var status: c.gint = 0;
    var serr: [*c]u8 = null;
    var err: ?*c.GError = null;
    if (c.g_spawn_sync(null, @ptrCast(&argv), null, c.G_SPAWN_STDOUT_TO_DEV_NULL, null, null, null, &serr, &status, &err) == 0)
        return dupZ(gerrMsg(err));
    defer c.g_free(serr);
    if (status != 0) return dupZ(std.mem.trim(u8, span(serr), " \n"));
    return null;
}

fn appstreamDir(inst: *c.FlatpakInstallation) ?[:0]u8 {
    const r = c.flatpak_installation_get_remote_by_name(inst, REMOTE, null, null) orelse return null;
    defer c.g_object_unref(r);
    const f = c.flatpak_remote_get_appstream_dir(r, ARCH) orelse return null;
    defer c.g_object_unref(f);
    const p = c.g_file_get_path(f) orelse return null;
    defer c.g_free(p);
    return dupZ(span(p));
}

fn readGz(path: [:0]const u8) ?[]u8 {
    const gz = c.gzopen(path.ptr, "rb") orelse return null;
    defer _ = c.gzclose(gz);
    var out: std.ArrayList(u8) = .empty;
    var buf: [65536]u8 = undefined;
    while (true) {
        const n = c.gzread(gz, &buf, buf.len);
        if (n <= 0) break;
        out.appendSlice(alloc, buf[0..@intCast(n)]) catch return null;
    }
    return out.items;
}

fn loadCatalog(inst: *c.FlatpakInstallation) ?*as.Catalog {
    const dir = appstreamDir(inst) orelse return null;
    const xml_path = fmtZ("{s}/appstream.xml.gz", .{dir});
    const xml = readGz(xml_path) orelse return null;
    defer alloc.free(xml);
    return as.parse(xml) catch null;
}

/// Catalog older than this gets refreshed when the store opens.
const STALE_S = 3600;

fn catalogAge(inst: *c.FlatpakInstallation) ?i64 {
    const dir = appstreamDir(inst) orelse return null;
    const p = fmtZ("{s}/appstream.xml.gz", .{dir});
    const st = std.fs.cwd().statFile(p) catch return null;
    return std.time.timestamp() - @as(i64, @intCast(@divTrunc(st.mtime, std.time.ns_per_s)));
}

fn workerSetup(inst: *c.FlatpakInstallation, force: bool) void {
    if (!hasRemote(inst)) {
        post(.{ .status = dupZ("Connecting to Flathub…") });
        if (addRemote()) |e| {
            post(.{ .setup_failed = e });
            return;
        }
        _ = c.flatpak_installation_drop_caches(inst, null, null);
    }
    const age = catalogAge(inst);
    // show what we have at once; refresh in the background when it's getting old
    var shown = false;
    if (age != null and !force) {
        if (loadCatalog(inst)) |cat| {
            post(.{ .catalog = cat });
            shown = true;
        }
    }
    if (force or age == null or age.? > STALE_S) {
        if (!shown) post(.{ .status = dupZ("Getting the list of apps…") });
        var err: ?*c.GError = null;
        var changed: c.gboolean = 0;
        if (c.flatpak_installation_update_appstream_full_sync(inst, REMOTE, ARCH, null, null, &changed, null, &err) == 0) {
            if (debug) std.debug.print("zgames: appstream refresh failed: {s}\n", .{gerrMsg(err)});
            if (!shown and age == null) {
                post(.{ .setup_failed = dupZ(gerrMsg(err)) });
                return;
            }
            if (shown) return;
        } else if (shown and changed == 0) return;
    } else if (shown) return;
    if (loadCatalog(inst)) |cat| post(.{ .catalog = cat }) else post(.{ .setup_failed = dupZ("The app list could not be read.") });
}

fn workerCheckUpdates(inst: *c.FlatpakInstallation) void {
    var ids: std.ArrayList([:0]const u8) = .empty;
    if (c.flatpak_installation_list_installed_refs_for_update(inst, null, null)) |list| {
        defer c.g_ptr_array_unref(list);
        var i: c.guint = 0;
        while (i < list.*.len) : (i += 1) {
            const r: *c.FlatpakRef = @ptrCast(@alignCast(list.*.pdata[i]));
            // runtimes and drivers are updated along with "Update all"; list them under one name
            if (c.flatpak_ref_get_kind(r) == c.FLATPAK_REF_KIND_APP)
                ids.append(alloc, dupZ(span(c.flatpak_ref_get_name(r)))) catch {}
            else
                ids.append(alloc, dupZ("")) catch {};
        }
    }
    post(.{ .updates = ids.items });
}

fn worker() void {
    var inst_err: ?*c.GError = null;
    const inst = c.flatpak_installation_new_system(null, &inst_err) orelse {
        post(.{ .setup_failed = dupZ(gerrMsg(inst_err)) });
        return;
    };
    while (true) {
        Q.mutex.lock();
        while (Q.jobs.items.len == 0) Q.cond.wait(&Q.mutex);
        const job = Q.jobs.orderedRemove(0);
        Q.mutex.unlock();
        _ = c.flatpak_installation_drop_caches(inst, null, null);
        if (debug) std.debug.print("zgames: job start {s} {s} {s}\n", .{ @tagName(job.kind), job.id, job.ref });
        switch (job.kind) {
            .setup => workerSetup(inst, false),
            .refresh => workerSetup(inst, true),
            .check_updates => workerCheckUpdates(inst),
            .install, .remove, .update => {
                Cur.id = job.id;
                Cur.verb = switch (job.kind) {
                    .install => "Installing",
                    .remove => "Removing",
                    else => "Updating",
                };
                post(.{ .progress = .{ .id = job.id, .pct = 0, .text = fmtZ("{s}…", .{Cur.verb}) } });
                const e = runTransaction(inst, job);
                if (debug) std.debug.print("zgames: job {s} {s} -> {s}\n", .{ @tagName(job.kind), job.id, e orelse "ok" });
                if (job.kind == .remove and e == null) removeUnused(inst);
                if (debug) std.debug.print("zgames: unused cleanup done\n", .{});
                post(.{ .done = .{ .id = job.id, .kind = job.kind, .ok = e == null, .err = e orelse "" } });
            },
        }
    }
}

// ---------------------------------------------------------------- main-thread state

var catalog: ?*as.Catalog = null;
var main_inst: *c.FlatpakInstallation = undefined;
var installed: std.StringHashMap([:0]const u8) = undefined; // id -> display name
var updates: std.StringHashMap(void) = undefined;
var other_updates: usize = 0; // runtimes/drivers with updates
var updates_checked = false;

const Busy = struct { kind: JobKind, pct: i32 = -1, text: [:0]const u8 = "Waiting…" };
var busy: std.StringHashMap(Busy) = undefined;

fn refreshInstalled() void {
    installed.clearRetainingCapacity();
    _ = c.flatpak_installation_drop_caches(main_inst, null, null);
    const list = c.flatpak_installation_list_installed_refs_by_kind(main_inst, c.FLATPAK_REF_KIND_APP, null, null) orelse return;
    defer c.g_ptr_array_unref(list);
    var i: c.guint = 0;
    while (i < list.*.len) : (i += 1) {
        const r: *c.FlatpakInstalledRef = @ptrCast(@alignCast(list.*.pdata[i]));
        const id = span(c.flatpak_ref_get_name(@ptrCast(r)));
        var name = span(c.flatpak_installed_ref_get_appdata_name(r));
        if (name.len == 0) name = id;
        installed.put(dupZ(id), dupZ(name)) catch {};
    }
}

fn isInstalled(id: []const u8) bool {
    return installed.contains(id);
}

fn appName(id: []const u8) []const u8 {
    if (catalog) |cat| if (cat.find(id)) |a| return a.name;
    return installed.get(id) orelse id;
}

fn refFor(id: []const u8) [:0]u8 {
    if (catalog) |cat| if (cat.find(id)) |a| return dupZ(a.bundle);
    return fmtZ("app/{s}/" ++ ARCH ++ "/stable", .{id});
}

fn installedRef(id: []const u8) ?[:0]u8 {
    const idz = dupZ(id);
    defer alloc.free(idz);
    const r = c.flatpak_installation_get_current_installed_app(main_inst, idz.ptr, null, null) orelse return null;
    defer c.g_object_unref(r);
    const f = c.flatpak_ref_format_ref(@ptrCast(r));
    defer c.g_free(f);
    return dupZ(span(f));
}

fn startJob(kind: JobKind, id: []const u8) void {
    if (busy.contains(id) and id.len > 0) return;
    if (debug) std.debug.print("zgames: startJob {s} {s}\n", .{ @tagName(kind), id });
    const idz = dupZ(id);
    const ref: [:0]const u8 = switch (kind) {
        .install => refFor(id),
        .remove => installedRef(id) orelse return,
        .update => if (id.len == 0) "" else (installedRef(id) orelse return),
        else => "",
    };
    busy.put(idz, .{ .kind = kind }) catch {};
    enqueue(.{ .kind = kind, .id = idz, .ref = ref });
    refreshActions(id);
    updateTabs();
}

// ---------------------------------------------------------------- action areas (buttons on cards/details)

const Area = struct {
    id: [:0]const u8,
    big: bool,
    stack: *c.GtkWidget,
    progress: *c.GtkWidget,
    ptext: *c.GtkWidget,
    remove_btn: ?*c.GtkWidget = null,
    update_btn: ?*c.GtkWidget = null,
    open_btn: *c.GtkWidget,
};
var areas: std.ArrayList(*Area) = .empty;

fn onAreaDestroy(_: ?*c.GtkWidget, data: ?*anyopaque) callconv(.c) void {
    const a: *Area = @ptrCast(@alignCast(data.?));
    for (areas.items, 0..) |x, i| if (x == a) {
        _ = areas.swapRemove(i);
        break;
    };
    alloc.destroy(a);
}

fn idOf(data: ?*anyopaque) []const u8 {
    return std.mem.span(@as([*:0]const u8, @ptrCast(data.?)));
}
fn onInstall(_: ?*c.GtkButton, data: ?*anyopaque) callconv(.c) void {
    startJob(.install, idOf(data));
}
fn onOpen(_: ?*c.GtkButton, data: ?*anyopaque) callconv(.c) void {
    launch(idOf(data));
}
fn onUpdateOne(_: ?*c.GtkButton, data: ?*anyopaque) callconv(.c) void {
    startJob(.update, idOf(data));
}
fn onRemove(_: ?*c.GtkButton, data: ?*anyopaque) callconv(.c) void {
    const id = idOf(data);
    const name = appName(id);
    const q = fmtZ("Remove {s}?", .{name});
    defer alloc.free(q);
    const d = c.gtk_message_dialog_new(@ptrCast(window), c.GTK_DIALOG_MODAL | c.GTK_DIALOG_DESTROY_WITH_PARENT, c.GTK_MESSAGE_QUESTION, c.GTK_BUTTONS_NONE, "%s", q.ptr);
    c.gtk_message_dialog_format_secondary_text(@ptrCast(d), "Your documents and files stay where they are. You can install it again any time.");
    _ = c.gtk_dialog_add_button(@ptrCast(d), "Cancel", c.GTK_RESPONSE_CANCEL);
    const rb = c.gtk_dialog_add_button(@ptrCast(d), "Remove", c.GTK_RESPONSE_ACCEPT);
    addClass(rb, "destructive-action");
    c.gtk_dialog_set_default_response(@ptrCast(d), c.GTK_RESPONSE_CANCEL);
    last_dialog = d;
    const r = c.gtk_dialog_run(@ptrCast(d));
    last_dialog = null;
    c.gtk_widget_destroy(d);
    if (debug) std.debug.print("zgames: remove dialog answer {d}\n", .{r});
    if (r == c.GTK_RESPONSE_ACCEPT) startJob(.remove, id);
}
var last_dialog: ?*c.GtkWidget = null;

fn actionArea(id: []const u8, big: bool) *c.GtkWidget {
    const a = alloc.create(Area) catch @panic("oom");
    const idz = dupZ(id);
    const stack = c.gtk_stack_new().?;
    c.gtk_stack_set_transition_type(@ptrCast(stack), c.GTK_STACK_TRANSITION_TYPE_CROSSFADE);
    c.gtk_stack_set_hhomogeneous(@ptrCast(stack), @intFromBool(big));
    c.gtk_stack_set_vhomogeneous(@ptrCast(stack), 0);
    c.gtk_widget_set_valign(stack, c.GTK_ALIGN_CENTER);
    c.gtk_widget_set_halign(stack, if (big) c.GTK_ALIGN_START else c.GTK_ALIGN_END);

    const inst_btn = c.gtk_button_new_with_label("Install").?;
    addClass(inst_btn, "install");
    sig(inst_btn, "clicked", &onInstall, @constCast(idz.ptr));
    c.gtk_stack_add_named(@ptrCast(stack), inst_btn, "install");

    const open_row = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 8).?;
    const open_btn = c.gtk_button_new_with_label("Open").?;
    addClass(open_btn, "open");
    sig(open_btn, "clicked", &onOpen, @constCast(idz.ptr));
    c.gtk_box_pack_start(B(open_row), open_btn, 0, 0, 0);
    var rem: ?*c.GtkWidget = null;
    const upd: ?*c.GtkWidget = c.gtk_button_new_with_label("Update");
    addClass(upd.?, "install");
    c.gtk_widget_set_no_show_all(upd.?, 1);
    sig(upd.?, "clicked", &onUpdateOne, @constCast(idz.ptr));
    c.gtk_box_pack_start(B(open_row), upd.?, 0, 0, 0);
    if (big) {
        rem = c.gtk_button_new_with_label("Remove");
        addClass(rem.?, "remove");
        sig(rem.?, "clicked", &onRemove, @constCast(idz.ptr));
        c.gtk_box_pack_start(B(open_row), rem.?, 0, 0, 0);
    }
    c.gtk_stack_add_named(@ptrCast(stack), open_row, "open");

    const busy_box = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 4).?;
    const prog = c.gtk_progress_bar_new().?;
    c.gtk_widget_set_size_request(prog, if (big) 200 else 104, -1);
    const pt = label("", "ptext");
    c.gtk_label_set_ellipsize(L(pt), c.PANGO_ELLIPSIZE_END);
    c.gtk_box_pack_start(B(busy_box), pt, 0, 0, 0);
    c.gtk_box_pack_start(B(busy_box), prog, 0, 0, 0);
    c.gtk_widget_set_valign(busy_box, c.GTK_ALIGN_CENTER);
    c.gtk_stack_add_named(@ptrCast(stack), busy_box, "busy");

    a.* = .{ .id = idz, .big = big, .stack = stack, .progress = prog, .ptext = pt, .remove_btn = rem, .update_btn = upd, .open_btn = open_btn };
    areas.append(alloc, a) catch {};
    sig(stack, "destroy", &onAreaDestroy, a);
    c.gtk_widget_show_all(stack);
    syncArea(a);
    return stack;
}

fn syncArea(a: *Area) void {
    if (busy.get(a.id)) |b| {
        c.gtk_stack_set_visible_child_name(@ptrCast(a.stack), "busy");
        c.gtk_label_set_text(L(a.ptext), b.text.ptr);
        if (b.pct >= 0) c.gtk_progress_bar_set_fraction(@ptrCast(a.progress), @as(f64, @floatFromInt(b.pct)) / 100.0) else c.gtk_progress_bar_pulse(@ptrCast(a.progress));
    } else if (isInstalled(a.id)) {
        c.gtk_stack_set_visible_child_name(@ptrCast(a.stack), "open");
        const has_update = updates.contains(a.id);
        if (a.update_btn) |u| c.gtk_widget_set_visible(u, @intFromBool(has_update));
        // on small cards the Update button takes Open's place
        if (!a.big) c.gtk_widget_set_visible(a.open_btn, @intFromBool(!has_update));
    } else {
        c.gtk_stack_set_visible_child_name(@ptrCast(a.stack), "install");
    }
}

fn refreshActions(id: []const u8) void {
    for (areas.items) |a| if (id.len == 0 or std.mem.eql(u8, a.id, id)) syncArea(a);
}

// ---------------------------------------------------------------- icons

fn iconPixbuf(id: []const u8, size: c_int) ?*c.GdkPixbuf {
    var path: ?[:0]u8 = null;
    defer if (path) |p| alloc.free(p);
    if (catalog) |cat| if (cat.find(id)) |a| if (a.icon.len > 0) {
        if (appstream_dir) |d| {
            for ([_][]const u8{ "128x128", "64x64" }) |sz| {
                const p = fmtZ("{s}/icons/{s}/{s}", .{ d, sz, a.icon });
                if (exists(p)) {
                    path = p;
                    break;
                }
                alloc.free(p);
            }
        }
    };
    if (path == null) {
        for ([_][]const u8{ "128x128/apps/{s}.png", "scalable/apps/{s}.svg", "64x64/apps/{s}.png", "256x256/apps/{s}.png" }) |pat| {
            var buf: [512]u8 = undefined;
            const rel = std.fmt.bufPrint(&buf, "/var/lib/flatpak/exports/share/icons/hicolor/" ++ "{s}", .{pat}) catch continue;
            const p = std.mem.replaceOwned(u8, alloc, rel, "{s}", id) catch continue;
            defer alloc.free(p);
            if (exists(p)) {
                path = dupZ(p);
                break;
            }
        }
    }
    if (path) |p| {
        if (c.gdk_pixbuf_new_from_file_at_size(p.ptr, size, size, null)) |pb| return pb;
    }
    return null;
}

fn appIcon(id: []const u8, size: c_int) *c.GtkWidget {
    if (iconPixbuf(id, size)) |pb| {
        defer c.g_object_unref(pb);
        const img = c.gtk_image_new_from_pixbuf(pb).?;
        return img;
    }
    const img = c.gtk_image_new_from_icon_name("application-x-executable", c.GTK_ICON_SIZE_DIALOG).?;
    c.gtk_image_set_pixel_size(@ptrCast(img), size);
    return img;
}

// ---------------------------------------------------------------- cards

fn onCardClicked(_: ?*c.GtkButton, data: ?*anyopaque) callconv(.c) void {
    showDetails(idOf(data));
}

/// A tile: icon, name, one-line summary, and the Install/Open button.
fn card(id: []const u8, name: []const u8, summary: []const u8, verified: bool) *c.GtkWidget {
    const outer = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 0).?;
    addClass(outer, "card");
    c.gtk_widget_set_size_request(outer, 360, 92);
    const btn = c.gtk_button_new().?;
    addClass(btn, "cardbtn");
    c.gtk_button_set_relief(@ptrCast(btn), c.GTK_RELIEF_NONE);
    const row = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 14).?;
    c.gtk_box_pack_start(B(row), appIcon(id, 56), 0, 0, 0);
    const texts = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 3).?;
    c.gtk_widget_set_valign(texts, c.GTK_ALIGN_CENTER);
    const nrow = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 6).?;
    const nl = label(name, "cardname");
    c.gtk_label_set_ellipsize(L(nl), c.PANGO_ELLIPSIZE_END);
    c.gtk_box_pack_start(B(nrow), nl, 0, 0, 0);
    if (verified) {
        const v = label("✓", "verified");
        c.gtk_widget_set_tooltip_text(v, "Verified: published by the app's own developer");
        c.gtk_box_pack_start(B(nrow), v, 0, 0, 0);
    }
    c.gtk_box_pack_start(B(texts), nrow, 0, 0, 0);
    const sl = label(summary, "cardsum");
    c.gtk_label_set_ellipsize(L(sl), c.PANGO_ELLIPSIZE_END);
    c.gtk_label_set_lines(L(sl), 2);
    c.gtk_label_set_line_wrap(L(sl), 1);
    c.gtk_label_set_max_width_chars(L(sl), 28);
    c.gtk_box_pack_start(B(texts), sl, 0, 0, 0);
    c.gtk_box_pack_start(B(row), texts, 1, 1, 0);
    c.gtk_container_add(C(btn), row);
    const idz = dupZ(id);
    sig(btn, "clicked", &onCardClicked, @constCast(idz.ptr));
    c.gtk_box_pack_start(B(outer), btn, 1, 1, 0);
    const act = actionArea(id, false);
    c.gtk_widget_set_margin_end(act, 14);
    c.gtk_box_pack_end(B(outer), act, 0, 0, 0);
    return outer;
}

fn flow() *c.GtkWidget {
    const f = c.gtk_flow_box_new().?;
    c.gtk_flow_box_set_selection_mode(@ptrCast(f), c.GTK_SELECTION_NONE);
    c.gtk_flow_box_set_homogeneous(@ptrCast(f), 1);
    c.gtk_flow_box_set_min_children_per_line(@ptrCast(f), 1);
    c.gtk_flow_box_set_max_children_per_line(@ptrCast(f), 3);
    c.gtk_flow_box_set_column_spacing(@ptrCast(f), 14);
    c.gtk_flow_box_set_row_spacing(@ptrCast(f), 14);
    c.gtk_widget_set_valign(f, c.GTK_ALIGN_START);
    return f;
}

fn flowAdd(f: *c.GtkWidget, w: *c.GtkWidget) void {
    c.gtk_container_add(C(f), w);
    // flow box children can't take focus/hover themselves
    const child = c.gtk_widget_get_parent(w);
    if (child) |ch| c.gtk_widget_set_can_focus(ch, 0);
}

fn clear(box: *c.GtkWidget) void {
    const kids = c.gtk_container_get_children(C(box));
    defer c.g_list_free(kids);
    var l = kids;
    while (l) |n| : (l = n.*.next) c.gtk_widget_destroy(@ptrCast(@alignCast(n.*.data.?)));
}

fn scrolled(child: *c.GtkWidget) *c.GtkWidget {
    const sw = c.gtk_scrolled_window_new(null, null).?;
    c.gtk_scrolled_window_set_policy(@ptrCast(sw), c.GTK_POLICY_NEVER, c.GTK_POLICY_AUTOMATIC);
    const clamp = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 0).?;
    addClass(clamp, "page");
    c.gtk_box_pack_start(B(clamp), child, 0, 0, 0);
    c.gtk_container_add(C(sw), clamp);
    return sw;
}


var size_req: u32 = 0;
const SizeMsg = struct { req: u32, text: [:0]u8 };

fn sizeThread(ref: [:0]u8, req: u32) void {
    const inst = c.flatpak_installation_new_system(null, null) orelse return;
    defer c.g_object_unref(inst);
    const fr = c.flatpak_ref_parse(ref.ptr, null) orelse return;
    defer c.g_object_unref(fr);
    const rr = c.flatpak_installation_fetch_remote_ref_sync(inst, REMOTE, c.FLATPAK_REF_KIND_APP, c.flatpak_ref_get_name(fr), c.flatpak_ref_get_arch(fr), c.flatpak_ref_get_branch(fr), null, null) orelse return;
    defer c.g_object_unref(rr);
    var b1: [32]u8 = undefined;
    var b2: [32]u8 = undefined;
    const t = fmtZ("{s} download, {s} on disk (plus shared parts the first time)", .{
        humanSize(c.flatpak_remote_ref_get_download_size(rr), &b1),
        humanSize(c.flatpak_remote_ref_get_installed_size(rr), &b2),
    });
    const m = alloc.create(SizeMsg) catch return;
    m.* = .{ .req = req, .text = t };
    _ = c.g_idle_add(onSize, m);
}
var size_label: ?*c.GtkWidget = null;
fn onSize(data: ?*anyopaque) callconv(.c) c.gboolean {
    const m: *SizeMsg = @ptrCast(@alignCast(data.?));
    defer alloc.destroy(m);
    if (m.req == size_req) if (size_label) |l| c.gtk_label_set_text(L(l), m.text.ptr);
    return 0;
}
fn onSizeLabelGone(_: ?*c.GtkWidget, _: ?*anyopaque) callconv(.c) void {
    size_label = null;
}

fn onHomepage(_: ?*c.GtkButton, data: ?*anyopaque) callconv(.c) void {
    var argv = [_:null]?[*:0]const u8{ "firefox", @ptrCast(data.?), null };
    _ = c.g_spawn_async(null, @ptrCast(&argv), null, c.G_SPAWN_SEARCH_PATH, null, null, null, null);
}

// ================================================================ Game Store UI
// Everything above this line is the App Store's Flatpak engine (same code as zstore);
// what follows is the Game Store: tabs from games.catalog, the GPU setup page, the news.

const cat_mod = @import("catalog");
const news = @import("news.zig");

const ADDON = "/opt/zigos-games";
var games: cat_mod.Catalog = .{};
var gpu_tool: [:0]const u8 = ADDON ++ "/bin/zigos-gpu";

var window: *c.GtkWidget = undefined;
var pages: *c.GtkWidget = undefined; // GtkStack: one page per tab + "details"
var appstream_dir: ?[:0]u8 = null;
var details_box: *c.GtkWidget = undefined;
var details_id: ?[:0]u8 = null;
var prev_page: [:0]const u8 = "apps";
var toast: *c.GtkWidget = undefined;
var toast_label: *c.GtkWidget = undefined;
var flathub_ok = true; // false after "can't reach Flathub"

const Tab = struct { id: [:0]const u8, title: [:0]const u8, summary: []const u8, btn: *c.GtkWidget = undefined, box: *c.GtkWidget = undefined };
var tabs: std.ArrayList(Tab) = .empty;
var current_tab: usize = 0;

fn entryFor(id: []const u8) ?*const cat_mod.Entry {
    for (games.entries.items) |*e| if (e.kind == .flatpak and std.mem.eql(u8, e.id, id)) return e;
    return null;
}

/// Name shown for an app: the Game Store's own title first (short and plain).
fn gameName(id: []const u8) []const u8 {
    if (entryFor(id)) |e| if (e.get("title")) |t| return t;
    return appName(id);
}

// ---------------------------------------------------------------- pages and tabs

fn showPage(name: [:0]const u8) void {
    const cur = span(c.gtk_stack_get_visible_child_name(@ptrCast(pages)));
    if (!std.mem.eql(u8, cur, "details") and !std.mem.eql(u8, cur, name)) prev_page = dupZ(cur);
    c.gtk_stack_set_visible_child_name(@ptrCast(pages), name.ptr);
}

fn setTab(i: usize) void {
    current_tab = i;
    for (tabs.items, 0..) |t, k| {
        const ctx = c.gtk_widget_get_style_context(t.btn);
        if (k == i) c.gtk_style_context_add_class(ctx, "active") else c.gtk_style_context_remove_class(ctx, "active");
    }
    const t = tabs.items[i];
    if (std.mem.eql(u8, t.id, "setup")) {
        if (!gpu.running and !gpu.detecting) startDetect();
    } else if (std.mem.eql(u8, t.id, "news")) {
        if (!news_state.loaded and !news_state.running) startNews();
    } else buildAppTab(i);
    showPage(t.id);
}

fn tabIndex(id: []const u8) ?usize {
    for (tabs.items, 0..) |t, i| if (std.mem.eql(u8, t.id, id)) return i;
    return null;
}

fn onTab(_: ?*c.GtkButton, data: ?*anyopaque) callconv(.c) void {
    setTab(@intFromPtr(data) - 1);
}

fn onBack(_: ?*c.GtkButton, _: ?*anyopaque) callconv(.c) void {
    showPage(prev_page);
}

fn updateTabs() void {}

fn showToast(text: []const u8) void {
    const z = dupZ(text);
    defer alloc.free(z);
    c.gtk_label_set_text(L(toast_label), z.ptr);
    c.gtk_revealer_set_reveal_child(@ptrCast(toast), 1);
    _ = c.g_timeout_add(6000, hideToast, null);
}
fn hideToast(_: ?*anyopaque) callconv(.c) c.gboolean {
    c.gtk_revealer_set_reveal_child(@ptrCast(toast), 0);
    return 0;
}
fn onToastClose(_: ?*c.GtkButton, _: ?*anyopaque) callconv(.c) void {
    _ = hideToast(null);
}

fn hero(box: *c.GtkWidget, title: []const u8, sub: []const u8) void {
    const h = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 4).?;
    addClass(h, "hero");
    c.gtk_box_pack_start(B(h), label(title, "herotitle"), 0, 0, 0);
    const s = label(sub, "herosub");
    c.gtk_label_set_line_wrap(L(s), 1);
    c.gtk_box_pack_start(B(h), s, 0, 0, 0);
    c.gtk_box_pack_start(B(box), h, 0, 0, 0);
}

// ---------------------------------------------------------------- app tabs (Apps, Emulators, Capture)

fn onGoSetup(_: ?*c.GtkButton, _: ?*anyopaque) callconv(.c) void {
    if (tabIndex("setup")) |i| setTab(i);
}
fn onRetry(_: ?*c.GtkButton, _: ?*anyopaque) callconv(.c) void {
    flathub_ok = true;
    enqueue(.{ .kind = .setup });
    buildAppTab(current_tab);
}

fn gpuReady() bool {
    return exists("/var/lib/zigos/gpu/state");
}

fn buildAppTab(i: usize) void {
    const t = tabs.items[i];
    clear(t.box);
    hero(t.box, t.title, t.summary);
    var list: std.ArrayList(*const cat_mod.Entry) = .empty;
    defer list.deinit(alloc);
    games.onTab(t.id, &list, alloc) catch {};
    if (!flathub_ok) {
        const row = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 12).?;
        addClass(row, "note");
        const l = label("Can't reach Flathub right now. Check that Wi-Fi is connected, then try again.", null);
        c.gtk_label_set_line_wrap(L(l), 1);
        c.gtk_box_pack_start(B(row), l, 1, 1, 0);
        const b = c.gtk_button_new_with_label("Try again").?;
        addClass(b, "install");
        sig(b, "clicked", &onRetry, null);
        c.gtk_box_pack_end(B(row), b, 0, 0, 0);
        c.gtk_box_pack_start(B(t.box), row, 0, 0, 0);
    } else {
        var wants_gpu = false;
        for (list.items) |e| if (std.mem.eql(u8, e.get("needs") orelse "", "gpu")) {
            wants_gpu = true;
        };
        if (wants_gpu and !gpuReady() and !gpu.nothing_to_do and tabIndex("setup") != null) {
            const row = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 12).?;
            addClass(row, "note");
            const l = label("Games run best once your graphics card is set up. It takes one click.", null);
            c.gtk_label_set_line_wrap(L(l), 1);
            c.gtk_box_pack_start(B(row), l, 1, 1, 0);
            const b = c.gtk_button_new_with_label("Go to Setup").?;
            addClass(b, "open");
            sig(b, "clicked", &onGoSetup, null);
            c.gtk_box_pack_end(B(row), b, 0, 0, 0);
            c.gtk_box_pack_start(B(t.box), row, 0, 0, 0);
        }
    }
    const f = flow();
    for (list.items) |e| {
        if (e.kind != .flatpak) continue;
        const title = e.get("title") orelse e.id;
        const summary = e.get("summary") orelse "";
        const shown = if (e.get("system")) |s| fmtZ("{s}  ·  {s}", .{ s, summary }) else dupZ(summary);
        const verified = if (catalog) |cat| (if (cat.find(e.id)) |a| a.verified else false) else false;
        flowAdd(f, card(e.id, title, shown, verified));
    }
    c.gtk_box_pack_start(B(t.box), f, 0, 0, 0);
    c.gtk_widget_show_all(t.box);
}

fn rebuildVisibleAppTab() void {
    const cur = span(c.gtk_stack_get_visible_child_name(@ptrCast(pages)));
    for (tabs.items, 0..) |t, i| {
        if (std.mem.eql(u8, t.id, "setup") or std.mem.eql(u8, t.id, "news")) continue;
        if (std.mem.eql(u8, cur, t.id)) buildAppTab(i);
    }
}

// ---------------------------------------------------------------- details

fn infoRow(grid: *c.GtkWidget, row: c_int, k: []const u8, v: *c.GtkWidget) void {
    c.gtk_grid_attach(@ptrCast(grid), label(k, "infokey"), 0, row, 1, 1);
    c.gtk_grid_attach(@ptrCast(grid), v, 1, row, 1, 1);
}

fn onLinkActivate(_: ?*c.GtkLinkButton, data: ?*anyopaque) callconv(.c) c.gboolean {
    onHomepage(null, data);
    return 1;
}

fn showDetails(id: []const u8) void {
    clear(details_box);
    details_id = dupZ(id);
    const app: ?*const as.App = if (catalog) |cat| cat.find(id) else null;
    const e = entryFor(id);
    const name = gameName(id);

    const back = c.gtk_button_new_with_label("‹  Back").?;
    addClass(back, "open");
    c.gtk_widget_set_halign(back, c.GTK_ALIGN_START);
    sig(back, "clicked", &onBack, null);
    c.gtk_box_pack_start(B(details_box), back, 0, 0, 0);

    const top = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 24).?;
    addClass(top, "dtop");
    c.gtk_box_pack_start(B(top), appIcon(id, 128), 0, 0, 0);
    const col = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 6).?;
    c.gtk_widget_set_valign(col, c.GTK_ALIGN_CENTER);
    c.gtk_box_pack_start(B(col), label(name, "dname"), 0, 0, 0);
    if (e) |x| if (x.get("system")) |s| c.gtk_box_pack_start(B(col), label(s, "dsys"), 0, 0, 0);
    if (app) |a| {
        const dev = if (a.developer.len > 0) a.developer else "Flathub";
        const by = if (a.verified) fmtZ("{s}   ✓ Verified", .{dev}) else fmtZ("{s}", .{dev});
        defer alloc.free(by);
        c.gtk_box_pack_start(B(col), label(by, if (a.verified) "ddevv" else "ddev"), 0, 0, 0);
    }
    const sum = if (e) |x| (x.get("summary") orelse "") else if (app) |a| a.summary else "";
    const s = label(sum, "dsum");
    c.gtk_label_set_line_wrap(L(s), 1);
    c.gtk_box_pack_start(B(col), s, 0, 0, 0);
    const act = actionArea(id, true);
    c.gtk_widget_set_margin_top(act, 8);
    c.gtk_box_pack_start(B(col), act, 0, 0, 0);
    c.gtk_box_pack_start(B(top), col, 1, 1, 0);
    c.gtk_box_pack_start(B(details_box), top, 0, 0, 0);

    if (e) |x| if (x.get("bring")) |br| {
        const row = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 4).?;
        addClass(row, "note");
        c.gtk_box_pack_start(B(row), label("You bring", "notetitle"), 0, 0, 0);
        var bb: [512]u8 = undefined;
        const first = std.ascii.toUpper(br[0]);
        const txt = std.fmt.bufPrint(&bb, "{c}{s}. The Game Store never downloads games or BIOS files for you.", .{ first, br[1..] }) catch br;
        const l = label(txt, null);
        c.gtk_label_set_line_wrap(L(l), 1);
        c.gtk_box_pack_start(B(row), l, 0, 0, 0);
        c.gtk_box_pack_start(B(details_box), row, 0, 0, 0);
    };

    if (app) |a| if (a.desc.len > 0) {
        const d = label(a.desc, "ddesc");
        c.gtk_label_set_line_wrap(L(d), 1);
        c.gtk_label_set_selectable(L(d), 1);
        c.gtk_box_pack_start(B(details_box), d, 0, 0, 0);
    };
    const grid = c.gtk_grid_new().?;
    addClass(grid, "info");
    c.gtk_grid_set_row_spacing(@ptrCast(grid), 8);
    c.gtk_grid_set_column_spacing(@ptrCast(grid), 24);
    var r: c_int = 0;
    const sl = label("Checking size…", "infoval");
    size_label = sl;
    sig(sl, "destroy", &onSizeLabelGone, null);
    infoRow(grid, r, "Size", sl);
    r += 1;
    if (app) |a| {
        if (a.license.len > 0) {
            const lic = if (std.mem.startsWith(u8, a.license, "LicenseRef-proprietary")) "Proprietary (free to use, closed source)" else a.license;
            infoRow(grid, r, "License", label(lic, "infoval"));
            r += 1;
        }
        if (a.homepage.len > 0) {
            const hb = c.gtk_link_button_new_with_label(dupZ(a.homepage).ptr, "Open the app's website").?;
            c.gtk_widget_set_halign(hb, c.GTK_ALIGN_START);
            sig(hb, "activate-link", &onLinkActivate, @constCast(dupZ(a.homepage).ptr));
            infoRow(grid, r, "Website", hb);
            r += 1;
        }
    }
    infoRow(grid, r, "Source", label("Flathub  ·  runs in its own sandbox", "infoval"));
    c.gtk_box_pack_start(B(details_box), grid, 0, 0, 0);
    size_req +%= 1;
    const th = std.Thread.spawn(.{}, sizeThread, .{ refFor(id), size_req }) catch null;
    if (th) |tt| tt.detach();
    c.gtk_widget_show_all(details_box);
    showPage("details");
}

// ---------------------------------------------------------------- Setup tab (zigos-gpu)

const GpuLine = struct { line: [:0]u8, final: bool = false, detect: bool = false };

const gpu = struct {
    var running = false;
    var detecting = false;
    var box: *c.GtkWidget = undefined; // page content
    var list_box: *c.GtkWidget = undefined;
    var plan_label: *c.GtkWidget = undefined;
    var state_label: *c.GtkWidget = undefined;
    var button: *c.GtkWidget = undefined;
    var prog_box: *c.GtkWidget = undefined;
    var step_label: *c.GtkWidget = undefined;
    var bar: *c.GtkWidget = undefined;
    var log_label: *c.GtkWidget = undefined;
    var result_box: *c.GtkWidget = undefined;
    var result_label: *c.GtkWidget = undefined;
    var restart_btn: *c.GtkWidget = undefined;
    var log: std.ArrayList(u8) = .empty;
    var detect_lines: std.ArrayList([:0]u8) = .empty;
    var step_total: u32 = 1;
    var step_n: u32 = 0;
    var finished_kind: [:0]const u8 = "";
    var nothing_to_do = false; // no card that needs a driver (virtual machine)
};

fn postGpu(l: GpuLine) void {
    const p = alloc.create(GpuLine) catch return;
    p.* = l;
    _ = c.g_idle_add(onGpuLine, p);
}

/// Runs zigos-gpu and passes each output line to the main thread.
fn gpuThread(cmd: [:0]const u8, detect: bool) void {
    var child = std.process.Child.init(&.{ gpu_tool, cmd }, alloc);
    child.stdout_behavior = .Pipe;
    child.stderr_behavior = .Ignore;
    child.spawn() catch {
        postGpu(.{ .line = dupZ("error|The graphics setup tool is missing. Reinstall the Game Store."), .detect = detect });
        postGpu(.{ .line = dupZ(""), .final = true, .detect = detect });
        return;
    };
    var acc: std.ArrayList(u8) = .empty;
    var buf: [4096]u8 = undefined;
    while (true) {
        const n = child.stdout.?.read(&buf) catch break;
        if (n == 0) break;
        acc.appendSlice(alloc, buf[0..n]) catch break;
        while (std.mem.indexOfScalar(u8, acc.items, '\n')) |nl| {
            postGpu(.{ .line = dupZ(acc.items[0..nl]), .detect = detect });
            const rest = acc.items[nl + 1 ..];
            std.mem.copyForwards(u8, acc.items[0..rest.len], rest);
            acc.shrinkRetainingCapacity(rest.len);
        }
    }
    _ = child.wait() catch {};
    postGpu(.{ .line = dupZ(""), .final = true, .detect = detect });
}

fn startDetect() void {
    gpu.detecting = true;
    for (gpu.detect_lines.items) |l| alloc.free(l);
    gpu.detect_lines.clearRetainingCapacity();
    c.gtk_label_set_text(L(gpu.plan_label), "Looking at your graphics hardware…");
    const th = std.Thread.spawn(.{}, gpuThread, .{ @as([:0]const u8, "detect"), true }) catch return;
    th.detach();
}

fn onSetupClicked(_: ?*c.GtkButton, _: ?*anyopaque) callconv(.c) void {
    if (gpu.running) return;
    gpu.running = true;
    gpu.log.clearRetainingCapacity();
    gpu.step_n = 0;
    gpu.finished_kind = "";
    c.gtk_widget_set_sensitive(gpu.button, 0);
    c.gtk_button_set_label(@ptrCast(gpu.button), "Setting up…");
    c.gtk_widget_hide(gpu.result_box);
    c.gtk_label_set_text(L(gpu.step_label), "Starting…");
    c.gtk_label_set_text(L(gpu.log_label), "");
    c.gtk_progress_bar_set_fraction(@ptrCast(gpu.bar), 0);
    reveal(gpu.prog_box);
    const th = std.Thread.spawn(.{}, gpuThread, .{ @as([:0]const u8, "setup"), false }) catch return;
    th.detach();
}

/// Shows a box that was kept hidden when the window first appeared (no-show-all).
fn reveal(w: *c.GtkWidget) void {
    c.gtk_widget_set_no_show_all(w, 0);
    c.gtk_widget_show_all(w);
}

fn onRestart(_: ?*c.GtkButton, _: ?*anyopaque) callconv(.c) void {
    std.posix.sync();
    _ = std.os.linux.reboot(.MAGIC1, .MAGIC2, .RESTART, null);
}

fn vendorWord(id: []const u8) []const u8 {
    if (std.mem.eql(u8, id, "10de")) return "NVIDIA";
    if (std.mem.eql(u8, id, "1002")) return "AMD";
    if (std.mem.eql(u8, id, "8086")) return "Intel";
    return "";
}

fn driverWord(d: []const u8) []const u8 {
    if (d.len == 0) return "no driver yet";
    if (std.mem.eql(u8, d, "nvidia")) return "NVIDIA driver";
    if (std.mem.eql(u8, d, "nouveau")) return "open driver (nouveau)";
    if (std.mem.eql(u8, d, "amdgpu") or std.mem.eql(u8, d, "radeon")) return "AMD open driver";
    if (std.mem.eql(u8, d, "i915") or std.mem.eql(u8, d, "xe")) return "Intel driver";
    return d;
}

/// "nvidia-580 580.95.05" -> "NVIDIA driver 580.95.05"; "mesa 25.2" -> "Mesa 25.2 for games".
fn stateWords(s: []const u8, buf: []u8) []const u8 {
    if (s.len == 0 or std.mem.eql(u8, s, "nothing")) return "Not set up yet.";
    var it = std.mem.tokenizeScalar(u8, s, ' ');
    const drv = it.next() orelse "";
    const ver = it.rest();
    if (std.mem.startsWith(u8, drv, "nvidia")) return std.fmt.bufPrint(buf, "Set up: NVIDIA driver {s}.", .{ver}) catch "";
    if (std.mem.startsWith(u8, drv, "mesa")) return std.fmt.bufPrint(buf, "Set up: Mesa graphics for games{s}{s}.", .{ if (ver.len > 0) " " else "", ver }) catch "";
    return std.fmt.bufPrint(buf, "Set up: {s}.", .{s}) catch "";
}

fn fields(line: []const u8, out: *[8][]const u8) usize {
    var n: usize = 0;
    var it = std.mem.splitScalar(u8, line, '|');
    while (it.next()) |f| {
        if (n == out.len) break;
        out[n] = f;
        n += 1;
    }
    return n;
}

fn gpuRow(name: []const u8, vendor: []const u8, driver: []const u8, boot: bool) *c.GtkWidget {
    const row = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 14).?;
    addClass(row, "gpurow");
    const badge = label(if (vendor.len > 0) vendor else "GPU", "gpubadge");
    c.gtk_label_set_xalign(L(badge), 0.5);
    c.gtk_widget_set_size_request(badge, 78, -1);
    c.gtk_widget_set_valign(badge, c.GTK_ALIGN_CENTER);
    c.gtk_box_pack_start(B(row), badge, 0, 0, 0);
    const col = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 2).?;
    c.gtk_box_pack_start(B(col), label(name, "cardname"), 0, 0, 0);
    var b: [160]u8 = undefined;
    const d = std.fmt.bufPrint(&b, "Uses: {s}{s}", .{ driverWord(driver), if (boot) "  ·  shows your desktop" else "" }) catch "";
    c.gtk_box_pack_start(B(col), label(d, "cardsum"), 0, 0, 0);
    c.gtk_box_pack_start(B(row), col, 1, 1, 0);
    return row;
}

fn applyDetect() void {
    clear(gpu.list_box);
    var plan: []const u8 = "";
    var state: []const u8 = "";
    var online = true;
    var n_gpu: usize = 0;
    for (gpu.detect_lines.items) |l| {
        var f: [8][]const u8 = undefined;
        const n = fields(l, &f);
        if (n == 0) continue;
        if (std.mem.eql(u8, f[0], "gpu") and n >= 7) {
            c.gtk_box_pack_start(B(gpu.list_box), gpuRow(f[4], vendorWord(f[2]), f[5], std.mem.eql(u8, f[6], "1")), 0, 0, 0);
            n_gpu += 1;
        } else if (std.mem.eql(u8, f[0], "plan")) {
            plan = l;
        } else if (std.mem.eql(u8, f[0], "state") and n >= 2) {
            state = f[1];
        } else if (std.mem.eql(u8, f[0], "online") and n >= 2) {
            online = std.mem.eql(u8, f[1], "yes");
        } else if (std.mem.eql(u8, f[0], "error") and n >= 2) {
            c.gtk_box_pack_start(B(gpu.list_box), label(f[1], "warntext"), 0, 0, 0);
        }
    }
    if (n_gpu == 0) c.gtk_box_pack_start(B(gpu.list_box), label("No graphics card found.", "muted"), 0, 0, 0);
    c.gtk_widget_show_all(gpu.list_box);
    var f: [8][]const u8 = undefined;
    const n = fields(plan, &f);
    const what: []const u8 = if (n >= 2 and std.mem.eql(u8, f[1], "nvidia"))
        "Set up my GPU installs NVIDIA's driver (the newest one your card supports, signed so it works with Secure Boot) and the matching graphics parts for games. You restart once at the end."
    else if (n >= 2 and std.mem.eql(u8, f[1], "mesa"))
        "Set up my GPU adds any missing firmware and the newest Mesa graphics (OpenGL and Vulkan) that Steam and the other game apps use. No restart needed."
    else if (n >= 2 and std.mem.eql(u8, f[1], "none"))
        "This computer has no graphics card that needs a driver (for example a virtual machine). Nothing to set up."
    else
        "";
    c.gtk_label_set_text(L(gpu.plan_label), dupZ(what).ptr);
    var sb: [256]u8 = undefined;
    const st = stateWords(state, &sb);
    const extra = if (!online) "  You are offline: connect to Wi-Fi before you press the button." else "";
    const z = fmtZ("{s}{s}", .{ st, extra });
    c.gtk_label_set_text(L(gpu.state_label), z.ptr);
    const nothing = n >= 2 and std.mem.eql(u8, f[1], "none");
    gpu.nothing_to_do = nothing;
    c.gtk_widget_set_sensitive(gpu.button, @intFromBool(!nothing and !gpu.running));
    if (std.mem.eql(u8, gpu.finished_kind, "")) c.gtk_button_set_label(@ptrCast(gpu.button), if (gpuReady()) "Set up my GPU again" else "Set up my GPU");
}

fn appendLog(text: []const u8, cls: []const u8) void {
    _ = cls;
    if (gpu.log.items.len > 0) gpu.log.append(alloc, '\n') catch {};
    gpu.log.appendSlice(alloc, text) catch {};
    const z = dupZ(gpu.log.items);
    defer alloc.free(z);
    c.gtk_label_set_text(L(gpu.log_label), z.ptr);
}

fn onGpuLine(data: ?*anyopaque) callconv(.c) c.gboolean {
    const m: *GpuLine = @ptrCast(@alignCast(data.?));
    defer alloc.destroy(m);
    if (m.detect) {
        if (m.final) {
            gpu.detecting = false;
            applyDetect();
        } else gpu.detect_lines.append(alloc, m.line) catch {};
        return 0;
    }
    if (m.final) {
        gpu.running = false;
        c.gtk_widget_set_sensitive(gpu.button, 1);
        if (gpu.finished_kind.len == 0) {
            // the tool stopped without saying why
            c.gtk_label_set_text(L(gpu.result_label), "The setup stopped unexpectedly. Nothing changed for the desktop. Press the button to try again.");
            addClass(gpu.result_box, "bad");
            reveal(gpu.result_box);
            c.gtk_widget_hide(gpu.restart_btn);
            c.gtk_button_set_label(@ptrCast(gpu.button), "Try again");
        }
        startDetect();
        return 0;
    }
    var f: [8][]const u8 = undefined;
    const n = fields(m.line, &f);
    defer alloc.free(m.line);
    if (n < 2) return 0;
    const k = f[0];
    if (std.mem.eql(u8, k, "step") and n >= 4) {
        gpu.step_n = std.fmt.parseInt(u32, f[1], 10) catch 0;
        gpu.step_total = @max(1, std.fmt.parseInt(u32, f[2], 10) catch 1);
        const t = fmtZ("Step {d} of {d}:  {s}", .{ gpu.step_n, gpu.step_total, f[3] });
        defer alloc.free(t);
        c.gtk_label_set_text(L(gpu.step_label), t.ptr);
        const frac = @as(f64, @floatFromInt(gpu.step_n - @min(gpu.step_n, 1))) / @as(f64, @floatFromInt(gpu.step_total));
        c.gtk_progress_bar_set_fraction(@ptrCast(gpu.bar), frac);
    } else if (std.mem.eql(u8, k, "dl") and n >= 4) {
        const now = std.fmt.parseInt(u64, f[1], 10) catch 0;
        const total = std.fmt.parseInt(u64, f[2], 10) catch 0;
        if (total > 0) {
            const part = @as(f64, @floatFromInt(now)) / @as(f64, @floatFromInt(total));
            const base = @as(f64, @floatFromInt(gpu.step_n - @min(gpu.step_n, 1)));
            c.gtk_progress_bar_set_fraction(@ptrCast(gpu.bar), (base + part) / @as(f64, @floatFromInt(gpu.step_total)));
            var b1: [32]u8 = undefined;
            var b2: [32]u8 = undefined;
            const t = fmtZ("Step {d} of {d}:  Downloading {s}  ({s} of {s})", .{ gpu.step_n, gpu.step_total, f[3], humanSize(now, &b1), humanSize(total, &b2) });
            defer alloc.free(t);
            c.gtk_label_set_text(L(gpu.step_label), t.ptr);
        }
    } else if (std.mem.eql(u8, k, "info") or std.mem.eql(u8, k, "warn")) {
        appendLog(f[1], k);
    } else if (std.mem.eql(u8, k, "plan") and n >= 4 and std.mem.eql(u8, f[1], "nvidia")) {
        const t = fmtZ("Installing NVIDIA driver {s}.", .{f[3]});
        defer alloc.free(t);
        appendLog(t, "info");
    } else if (std.mem.eql(u8, k, "error")) {
        gpu.finished_kind = "error";
        c.gtk_label_set_text(L(gpu.result_label), dupZ(f[1]).ptr);
        const ctx = c.gtk_widget_get_style_context(gpu.result_box);
        c.gtk_style_context_remove_class(ctx, "good");
        c.gtk_style_context_add_class(ctx, "bad");
        reveal(gpu.result_box);
        c.gtk_widget_hide(gpu.restart_btn);
        c.gtk_widget_hide(gpu.prog_box);
        c.gtk_button_set_label(@ptrCast(gpu.button), "Try again");
    } else if (std.mem.eql(u8, k, "done") and n >= 3) {
        gpu.finished_kind = dupZ(f[1]);
        c.gtk_progress_bar_set_fraction(@ptrCast(gpu.bar), 1);
        c.gtk_label_set_text(L(gpu.result_label), dupZ(f[2]).ptr);
        const ctx = c.gtk_widget_get_style_context(gpu.result_box);
        c.gtk_style_context_remove_class(ctx, "bad");
        c.gtk_style_context_add_class(ctx, "good");
        reveal(gpu.result_box);
        c.gtk_widget_set_visible(gpu.restart_btn, @intFromBool(std.mem.eql(u8, f[1], "restart")));
        c.gtk_widget_hide(gpu.prog_box);
        c.gtk_button_set_label(@ptrCast(gpu.button), "Set up my GPU again");
        // the Apps tab hint goes away now
        rebuildVisibleAppTab();
    }
    return 0;
}

fn buildSetupPage(t: Tab) void {
    const box = t.box;
    gpu.box = box;
    hero(box, t.title, t.summary);
    const panel = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 12).?;
    addClass(panel, "info");
    c.gtk_box_pack_start(B(panel), label("Your graphics", "notetitle"), 0, 0, 0);
    gpu.list_box = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 10).?;
    c.gtk_box_pack_start(B(panel), gpu.list_box, 0, 0, 0);
    gpu.state_label = label("", "statetext");
    c.gtk_label_set_line_wrap(L(gpu.state_label), 1);
    c.gtk_box_pack_start(B(panel), gpu.state_label, 0, 0, 0);
    c.gtk_box_pack_start(B(box), panel, 0, 0, 0);

    gpu.plan_label = label("", "plantext");
    c.gtk_label_set_line_wrap(L(gpu.plan_label), 1);
    c.gtk_label_set_max_width_chars(L(gpu.plan_label), 90);
    c.gtk_widget_set_margin_top(gpu.plan_label, 20);
    c.gtk_box_pack_start(B(box), gpu.plan_label, 0, 0, 0);

    gpu.button = c.gtk_button_new_with_label(if (gpuReady()) "Set up my GPU again" else "Set up my GPU").?;
    addClass(gpu.button, "install");
    addClass(gpu.button, "bigbtn");
    c.gtk_widget_set_halign(gpu.button, c.GTK_ALIGN_START);
    c.gtk_widget_set_margin_top(gpu.button, 16);
    sig(gpu.button, "clicked", &onSetupClicked, null);
    c.gtk_box_pack_start(B(box), gpu.button, 0, 0, 0);

    gpu.prog_box = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 8).?;
    c.gtk_widget_set_margin_top(gpu.prog_box, 18);
    gpu.step_label = label("", "steptext");
    gpu.bar = c.gtk_progress_bar_new().?;
    c.gtk_widget_set_size_request(gpu.bar, 520, -1);
    c.gtk_widget_set_halign(gpu.bar, c.GTK_ALIGN_START);
    c.gtk_box_pack_start(B(gpu.prog_box), gpu.step_label, 0, 0, 0);
    c.gtk_box_pack_start(B(gpu.prog_box), gpu.bar, 0, 0, 0);
    c.gtk_box_pack_start(B(box), gpu.prog_box, 0, 0, 0);
    c.gtk_widget_set_no_show_all(gpu.prog_box, 1);

    gpu.log_label = label("", "muted");
    c.gtk_label_set_line_wrap(L(gpu.log_label), 1);
    c.gtk_widget_set_margin_top(gpu.log_label, 10);
    c.gtk_box_pack_start(B(box), gpu.log_label, 0, 0, 0);

    gpu.result_box = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 14).?;
    addClass(gpu.result_box, "result");
    c.gtk_widget_set_margin_top(gpu.result_box, 18);
    gpu.result_label = label("", null);
    c.gtk_label_set_line_wrap(L(gpu.result_label), 1);
    c.gtk_box_pack_start(B(gpu.result_box), gpu.result_label, 1, 1, 0);
    gpu.restart_btn = c.gtk_button_new_with_label("Restart now").?;
    addClass(gpu.restart_btn, "install");
    c.gtk_widget_set_valign(gpu.restart_btn, c.GTK_ALIGN_CENTER);
    sig(gpu.restart_btn, "clicked", &onRestart, null);
    c.gtk_box_pack_end(B(gpu.result_box), gpu.restart_btn, 0, 0, 0);
    c.gtk_box_pack_start(B(box), gpu.result_box, 0, 0, 0);
    c.gtk_widget_set_no_show_all(gpu.result_box, 1);

    if (exists("/run/zigos/gpu-needs-setup")) {
        const row = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 12).?;
        addClass(row, "note");
        const l = label("Zig OS got a new kernel, so the NVIDIA driver has to be set up once more. Press Set up my GPU.", null);
        c.gtk_label_set_line_wrap(L(l), 1);
        c.gtk_box_pack_start(B(row), l, 1, 1, 0);
        c.gtk_box_pack_start(B(box), row, 0, 0, 0);
        c.gtk_box_reorder_child(B(box), row, 1);
    }
}

// ---------------------------------------------------------------- News tab

const NewsSection = struct { title: []const u8, items: []news.Item, images: [][]const u8 };
const NewsResult = struct { sections: []NewsSection, failed: usize };

const news_state = struct {
    var running = false;
    var loaded = false;
    var box: *c.GtkWidget = undefined;
    var list: *c.GtkWidget = undefined;
    var status: *c.GtkWidget = undefined;
    var refresh: *c.GtkWidget = undefined;
};

fn imagePath(a: std.mem.Allocator, url: []const u8) []const u8 {
    var h = std.hash.Wyhash.init(7);
    h.update(url);
    return std.fmt.allocPrint(a, "/tmp/zgames-news/{x}.img", .{h.final()}) catch "";
}

fn newsThread() void {
    // lives until the store closes: keep it simple, no freeing
    const a = alloc;
    std.fs.cwd().makePath("/tmp/zgames-news") catch {};
    var sections: std.ArrayList(NewsSection) = .empty;
    var failed: usize = 0;
    var list: std.ArrayList(*const cat_mod.Entry) = .empty;
    games.onTab("news", &list, a) catch {};
    // the same URL (Steam's featured lists) is fetched once
    var cache = std.StringHashMap([]u8).init(a);
    for (list.items) |e| {
        if (e.kind != .feed) continue;
        const url = e.get("url") orelse continue;
        const body = cache.get(url) orelse blk: {
            const b = news.fetch(a, url) orelse {
                failed += 1;
                continue;
            };
            cache.put(url, b) catch {};
            break :blk b;
        };
        const kind = e.get("kind") orelse "rss";
        const items = if (std.mem.eql(u8, kind, "steam-featured")) news.parseSteam(a, body, e.get("section") orelse "") else news.parseRss(a, body);
        if (items.len == 0) {
            failed += 1;
            continue;
        }
        const imgs = a.alloc([]const u8, items.len) catch continue;
        for (items, 0..) |it, i| {
            imgs[i] = "";
            if (it.image.len == 0) continue;
            const p = imagePath(a, it.image);
            if (!exists(p)) {
                const data = news.fetch(a, it.image) orelse continue;
                std.fs.cwd().writeFile(.{ .sub_path = p, .data = data }) catch continue;
            }
            imgs[i] = p;
        }
        sections.append(a, .{ .title = e.get("title") orelse e.id, .items = items, .images = imgs }) catch {};
    }
    const r = a.create(NewsResult) catch return;
    r.* = .{ .sections = sections.items, .failed = failed };
    _ = c.g_idle_add(onNews, r);
}

fn startNews() void {
    news_state.running = true;
    c.gtk_label_set_text(L(news_state.status), "Getting the latest game news…");
    c.gtk_widget_show(news_state.status);
    c.gtk_widget_set_sensitive(news_state.refresh, 0);
    const th = std.Thread.spawn(.{}, newsThread, .{}) catch return;
    th.detach();
}

fn onNewsRefresh(_: ?*c.GtkButton, _: ?*anyopaque) callconv(.c) void {
    if (!news_state.running) startNews();
}

fn onNewsClicked(_: ?*c.GtkButton, data: ?*anyopaque) callconv(.c) void {
    onHomepage(null, data);
}

/// Picture cut to fill w x h (like CSS object-fit: cover).
fn coverPixbuf(path: []const u8, w: c_int, h: c_int) ?*c.GdkPixbuf {
    const z = dupZ(path);
    defer alloc.free(z);
    const src = c.gdk_pixbuf_new_from_file(z.ptr, null) orelse return null;
    defer c.g_object_unref(src);
    const sw = c.gdk_pixbuf_get_width(src);
    const sh = c.gdk_pixbuf_get_height(src);
    if (sw <= 0 or sh <= 0) return null;
    const s = @max(@as(f64, @floatFromInt(w)) / @as(f64, @floatFromInt(sw)), @as(f64, @floatFromInt(h)) / @as(f64, @floatFromInt(sh)));
    const nw: c_int = @max(w, @as(c_int, @intFromFloat(@ceil(@as(f64, @floatFromInt(sw)) * s))));
    const nh: c_int = @max(h, @as(c_int, @intFromFloat(@ceil(@as(f64, @floatFromInt(sh)) * s))));
    const scaled = c.gdk_pixbuf_scale_simple(src, nw, nh, c.GDK_INTERP_BILINEAR) orelse return null;
    defer c.g_object_unref(scaled);
    const sub = c.gdk_pixbuf_new_subpixbuf(scaled, @divTrunc(nw - w, 2), @divTrunc(nh - h, 2), w, h) orelse return null;
    defer c.g_object_unref(sub);
    return c.gdk_pixbuf_copy(sub);
}

fn newsCard(it: news.Item, img: []const u8) *c.GtkWidget {
    const btn = c.gtk_button_new().?;
    addClass(btn, "newscard");
    c.gtk_widget_set_halign(btn, c.GTK_ALIGN_START);
    c.gtk_button_set_relief(@ptrCast(btn), c.GTK_RELIEF_NONE);
    c.gtk_widget_set_tooltip_text(btn, "Opens in Firefox");
    const col = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 6).?;
    const pic: *c.GtkWidget = blk: {
        if (img.len > 0) if (coverPixbuf(img, 230, 108)) |pb| {
            defer c.g_object_unref(pb);
            break :blk c.gtk_image_new_from_pixbuf(pb).?;
        };
        const ph = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 0).?;
        addClass(ph, "newsph");
        c.gtk_widget_set_size_request(ph, 230, 108);
        break :blk ph;
    };
    c.gtk_box_pack_start(B(col), pic, 0, 0, 0);
    const t = label(it.title, "newstitle");
    c.gtk_label_set_ellipsize(L(t), c.PANGO_ELLIPSIZE_END);
    c.gtk_label_set_max_width_chars(L(t), 24);
    c.gtk_box_pack_start(B(col), t, 0, 0, 0);
    if (it.detail.len > 0) c.gtk_box_pack_start(B(col), label(it.detail, "newsdetail"), 0, 0, 0);
    c.gtk_container_add(C(btn), col);
    sig(btn, "clicked", &onNewsClicked, @constCast(dupZ(it.link).ptr));
    return btn;
}

fn onNews(data: ?*anyopaque) callconv(.c) c.gboolean {
    const r: *NewsResult = @ptrCast(@alignCast(data.?));
    news_state.running = false;
    c.gtk_widget_set_sensitive(news_state.refresh, 1);
    if (r.sections.len == 0) {
        c.gtk_label_set_text(L(news_state.status), "Can't get the news right now. Check that Wi-Fi is connected, then press Refresh.");
        return 0;
    }
    news_state.loaded = true;
    clear(news_state.list);
    if (r.failed > 0) {
        c.gtk_label_set_text(L(news_state.status), "Some news sources didn't answer. Press Refresh to try them again.");
    } else c.gtk_widget_hide(news_state.status);
    for (r.sections) |s| {
        c.gtk_box_pack_start(B(news_state.list), label(s.title, "section"), 0, 0, 0);
        const f = c.gtk_flow_box_new().?;
        c.gtk_flow_box_set_selection_mode(@ptrCast(f), c.GTK_SELECTION_NONE);
        c.gtk_flow_box_set_homogeneous(@ptrCast(f), 1);
        c.gtk_flow_box_set_max_children_per_line(@ptrCast(f), 6);
        c.gtk_flow_box_set_column_spacing(@ptrCast(f), 14);
        c.gtk_flow_box_set_row_spacing(@ptrCast(f), 14);
        for (s.items, 0..) |it, i| flowAdd(f, newsCard(it, s.images[i]));
        c.gtk_box_pack_start(B(news_state.list), f, 0, 0, 0);
    }
    c.gtk_widget_show_all(news_state.list);
    if (std.posix.getenv("ZGAMES_TEST") != null) testNewsLoaded();
    return 0;
}

fn buildNewsPage(t: Tab) void {
    const box = t.box;
    news_state.box = box;
    const head = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 12).?;
    const h = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 0).?;
    hero(h, t.title, t.summary);
    c.gtk_box_pack_start(B(head), h, 1, 1, 0);
    news_state.refresh = c.gtk_button_new_with_label("Refresh").?;
    addClass(news_state.refresh, "open");
    c.gtk_widget_set_valign(news_state.refresh, c.GTK_ALIGN_CENTER);
    sig(news_state.refresh, "clicked", &onNewsRefresh, null);
    c.gtk_box_pack_end(B(head), news_state.refresh, 0, 0, 0);
    c.gtk_box_pack_start(B(box), head, 0, 0, 0);
    news_state.status = label("", "muted");
    c.gtk_box_pack_start(B(box), news_state.status, 0, 0, 0);
    news_state.list = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 0).?;
    c.gtk_box_pack_start(B(box), news_state.list, 0, 0, 0);
    const foot = label("Pictures and links come from Steam and itch.io. Clicking a game opens its page in Firefox.", "muted");
    c.gtk_widget_set_margin_top(foot, 24);
    c.gtk_box_pack_start(B(box), foot, 0, 0, 0);
}

// ---------------------------------------------------------------- messages from the Flatpak worker

fn onMsg(data: ?*anyopaque) callconv(.c) c.gboolean {
    const m: *Msg = @ptrCast(@alignCast(data.?));
    defer alloc.destroy(m);
    switch (m.*) {
        .status => {},
        .setup_failed => |e| {
            std.debug.print("zgames: Flathub setup failed: {s}\n", .{e});
            if (catalog == null) {
                flathub_ok = false;
                rebuildVisibleAppTab();
            }
        },
        .catalog => |cat| {
            if (catalog) |old| old.deinit();
            catalog = cat;
            flathub_ok = true;
            _ = c.flatpak_installation_drop_caches(main_inst, null, null);
            appstream_dir = appstreamDir(main_inst);
            refreshInstalled();
            rebuildVisibleAppTab();
            enqueue(.{ .kind = .check_updates });
            if (std.posix.getenv("ZGAMES_TEST") != null and !test_started) {
                test_started = true;
                _ = c.g_timeout_add(1200, testTick, null);
            }
        },
        .updates => |ids| {
            updates.clearRetainingCapacity();
            other_updates = 0;
            for (ids) |id| {
                if (id.len == 0) other_updates += 1 else updates.put(id, {}) catch {};
            }
            updates_checked = true;
            refreshActions("");
        },
        .progress => |p| {
            if (busy.getPtr(p.id)) |b| {
                b.pct = p.pct;
                b.text = p.text;
            }
            refreshActions(p.id);
        },
        .done => |d| {
            _ = busy.remove(d.id);
            refreshInstalled();
            const name = if (d.id.len == 0) "Your apps" else gameName(d.id);
            if (d.ok) {
                switch (d.kind) {
                    .install => showToast(fmtZ("{s} is installed. Click Open, or find it in the app menu under Your apps.", .{name})),
                    .remove => showToast(fmtZ("{s} was removed.", .{name})),
                    else => showToast(fmtZ("{s} is up to date.", .{name})),
                }
                if (d.kind == .update) _ = updates.remove(d.id);
                notifyDesktop();
            } else {
                std.debug.print("zgames: {s} {s} failed: {s}\n", .{ @tagName(d.kind), d.id, d.err });
                showError(d.kind, name, d.err);
            }
            refreshActions(d.id);
            if (test_waiting) testNext();
        },
    }
    return 0;
}

fn showError(kind: JobKind, name: []const u8, err: []const u8) void {
    const verb = switch (kind) {
        .install => "install",
        .remove => "remove",
        else => "update",
    };
    const plain = if (std.ascii.indexOfIgnoreCase(err, "space") != null)
        "There isn't enough free space. Remove some apps or files and try again."
    else if (std.ascii.indexOfIgnoreCase(err, "resolve") != null or std.ascii.indexOfIgnoreCase(err, "network") != null or std.ascii.indexOfIgnoreCase(err, "connect") != null or std.ascii.indexOfIgnoreCase(err, "timeout") != null)
        "The internet connection dropped. Check Wi-Fi and try again."
    else
        "Something went wrong. Try again in a moment.";
    const t = fmtZ("Couldn't {s} {s}.", .{ verb, name });
    defer alloc.free(t);
    const d = c.gtk_message_dialog_new(@ptrCast(window), c.GTK_DIALOG_MODAL | c.GTK_DIALOG_DESTROY_WITH_PARENT, c.GTK_MESSAGE_WARNING, c.GTK_BUTTONS_OK, "%s", t.ptr);
    const sec = fmtZ("{s}\n\nDetails: {s}", .{ plain, err });
    defer alloc.free(sec);
    c.gtk_message_dialog_format_secondary_text(@ptrCast(d), "%s", sec.ptr);
    sig(d, "response", &c.gtk_widget_destroy, null);
    c.gtk_widget_show(d);
}

/// Tell the desktop the app list changed so the app menu picks it up at once.
fn notifyDesktop() void {
    const f = std.fs.createFileAbsolute("/run/zigos-apps-changed", .{}) catch return;
    f.close();
}

// ---------------------------------------------------------------- running games as a normal user
// Steam (and Lutris) refuse to start as root, and the Zig OS desktop session runs as root.
// So the Game Store starts its apps as the computer's normal account: same screen, sound
// and graphics card, its own home folder for game files.

const Player = struct { name: []const u8, uid: u32, gid: u32, home: []const u8 };

fn passwdLookup(want: ?[]const u8) ?Player {
    const text = std.fs.cwd().readFileAlloc(alloc, "/etc/passwd", 1 << 20) catch return null;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |l| {
        var f: [8][]const u8 = undefined;
        var n: usize = 0;
        var fi = std.mem.splitScalar(u8, l, ':');
        while (fi.next()) |x| {
            if (n == f.len) break;
            f[n] = x;
            n += 1;
        }
        if (n < 6) continue;
        const uid = std.fmt.parseInt(u32, f[2], 10) catch continue;
        const gid = std.fmt.parseInt(u32, f[3], 10) catch continue;
        if (want) |w| {
            if (!std.mem.eql(u8, f[0], w)) continue;
        } else if (uid < 1000 or uid >= 60000) continue;
        if (uid == 0) continue;
        return .{ .name = f[0], .uid = uid, .gid = gid, .home = f[5] };
    }
    return null;
}

fn appendLine(path: []const u8, line: []const u8) bool {
    const f = std.fs.cwd().openFile(path, .{ .mode = .read_write }) catch return false;
    defer f.close();
    f.seekFromEnd(0) catch return false;
    f.writeAll(line) catch return false;
    return true;
}

/// The account games run as: the one Zig OS was installed with (/etc/zigos/user), else the
/// first normal account, else a "player" account made for this (live USB).
fn player() ?Player {
    var b: [128]u8 = undefined;
    const t = std.fs.cwd().readFile("/etc/zigos/user", &b) catch "";
    const u = std.mem.trim(u8, t, " \n\r\t");
    if (u.len > 0 and !std.mem.eql(u8, u, "root")) if (passwdLookup(u)) |p| return p;
    if (passwdLookup(null)) |p| return p;
    if (!appendLine("/etc/passwd", "player:x:1500:1500:Games:/home/player:/bin/sh\n")) return null;
    _ = appendLine("/etc/group", "player:x:1500:\n");
    _ = appendLine("/etc/shadow", "player:!:20000::::::\n");
    return passwdLookup("player");
}

fn groupIds(user: []const u8, gid: u32, out: []u32) usize {
    var n: usize = 0;
    out[0] = gid;
    n = 1;
    const text = std.fs.cwd().readFileAlloc(alloc, "/etc/group", 1 << 20) catch return n;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |l| {
        var fi = std.mem.splitScalar(u8, l, ':');
        const name = fi.next() orelse continue;
        _ = fi.next();
        const g = std.fmt.parseInt(u32, fi.next() orelse continue, 10) catch continue;
        const members = fi.next() orelse "";
        var member = false;
        var mi = std.mem.splitScalar(u8, members, ',');
        while (mi.next()) |m| if (std.mem.eql(u8, m, user)) {
            member = true;
        };
        // what games need: the graphics card, sound, game controllers
        const wanted = std.mem.eql(u8, name, "video") or std.mem.eql(u8, name, "render") or std.mem.eql(u8, name, "audio") or std.mem.eql(u8, name, "input");
        if ((member or wanted) and g != gid and n < out.len) {
            out[n] = g;
            n += 1;
        }
    }
    return n;
}

/// Makes a socket of the root session reachable at the same name in the player's runtime
/// folder (hard link: same socket, no copy).
fn shareSocket(from: []const u8, to: []const u8, uid: u32, gid: u32) void {
    const fz = dupZ(from);
    const tz = dupZ(to);
    std.fs.cwd().deleteFile(to) catch {};
    if (std.fs.path.dirname(to)) |d| {
        std.fs.cwd().makePath(d) catch {};
        const dz = dupZ(d);
        _ = chown(dz.ptr, uid, gid);
    }
    if (std.os.linux.link(fz.ptr, tz.ptr) != 0) return;
    // admin (owner) and this account's group only, never every user
    _ = chown(fz.ptr, 0, gid);
    _ = std.os.linux.chmod(fz.ptr, 0o660);
}

fn chown(path: [*:0]const u8, uid: u32, gid: u32) usize {
    const l = std.os.linux;
    return l.syscall5(.fchownat, @bitCast(@as(isize, l.AT.FDCWD)), @intFromPtr(path), uid, gid, 0);
}

fn writeSysctl(path: []const u8, v: []const u8) void {
    const f = std.fs.cwd().openFile(path, .{ .mode = .write_only }) catch return;
    defer f.close();
    f.writeAll(v) catch {};
}

fn runGame(id: []const u8) u8 {
    if (std.posix.geteuid() != 0) {
        const idz = dupZ(id);
        var argv = [_:null]?[*:0]const u8{ "/usr/bin/flatpak", "run", idz.ptr, null };
        std.posix.execveZ("/usr/bin/flatpak", @ptrCast(&argv), @ptrCast(std.c.environ)) catch {};
        return 1;
    }
    const p = player() orelse {
        std.debug.print("zgames: no account to run games as; running as root\n", .{});
        return runApp(id);
    };
    // the Flatpak sandbox for a normal account needs user namespaces
    writeSysctl("/proc/sys/kernel/apparmor_restrict_unprivileged_userns", "0");
    writeSysctl("/proc/sys/kernel/unprivileged_userns_clone", "1");
    const home = p.home;
    std.fs.cwd().makePath(home) catch {};
    _ = chown(dupZ(home).ptr, p.uid, p.gid);
    const rt = fmtZ("/run/user/{d}", .{p.uid});
    std.fs.cwd().makePath(rt) catch {};
    _ = chown(rt.ptr, p.uid, p.gid);
    _ = std.os.linux.chmod(rt.ptr, 0o700);
    const src_rt = std.posix.getenv("XDG_RUNTIME_DIR") orelse "/run/user/0";
    const wl = std.posix.getenv("WAYLAND_DISPLAY") orelse "wayland-0";
    for ([_][]const u8{ wl, "pipewire-0", "pulse/native" }) |s| {
        shareSocket(fmtZ("{s}/{s}", .{ src_rt, s }), fmtZ("{s}/{s}", .{ rt, s }), p.uid, p.gid);
    }
    // X11 apps (the Steam client is one): Xwayland's socket is made by the root session
    if (std.posix.getenv("DISPLAY")) |d| if (std.mem.lastIndexOfScalar(u8, d, ':')) |k| {
        const num = d[k + 1 ..];
        const dot = std.mem.indexOfScalar(u8, num, '.') orelse num.len;
        const sock = fmtZ("/tmp/.X11-unix/X{s}", .{num[0..dot]});
        _ = chown(sock.ptr, 0, p.gid);
        _ = std.os.linux.chmod(sock.ptr, 0o770);
        allowX(sock, p.name);
    };
    // the account is in the video, render, audio and input groups (installer); NVIDIA's
    // device files are 0666
    var gids: [16]u32 = undefined;
    const ng = groupIds(p.name, p.gid, &gids);
    if (std.os.linux.setgroups(ng, &gids) != 0) return 1;
    if (std.os.linux.setgid(p.gid) != 0) return 1;
    if (std.os.linux.setuid(p.uid) != 0) return 1;
    std.posix.chdir(home) catch {};

    var env: std.ArrayList(?[*:0]const u8) = .empty;
    const keep = [_][]const u8{ "DISPLAY", "WAYLAND_DISPLAY", "XDG_SESSION_TYPE", "XDG_CURRENT_DESKTOP", "LANG", "LC_ALL", "TZ" };
    for (keep) |k| if (std.posix.getenv(k)) |v| env.append(alloc, fmtZ("{s}={s}", .{ k, v }).ptr) catch {};
    env.append(alloc, fmtZ("HOME={s}", .{home}).ptr) catch {};
    env.append(alloc, fmtZ("USER={s}", .{p.name}).ptr) catch {};
    env.append(alloc, fmtZ("LOGNAME={s}", .{p.name}).ptr) catch {};
    env.append(alloc, fmtZ("XDG_RUNTIME_DIR={s}", .{rt}).ptr) catch {};
    env.append(alloc, "PATH=/usr/local/bin:/usr/bin:/bin") catch {};
    env.append(alloc, null) catch {};
    const idz = dupZ(id);
    // its own session bus (the desktop's bus belongs to root)
    var argv = [_:null]?[*:0]const u8{ "/usr/bin/dbus-run-session", "--", "/usr/bin/flatpak", "run", idz.ptr, null };
    std.posix.execveZ(argv[0].?, @ptrCast(&argv), @ptrCast(env.items.ptr)) catch {};
    return 1;
}

// ---------------------------------------------------------------- window

const css =
    \\window, .page { background-color: #fbfaff; }
    \\headerbar.band {
    \\  background-image: linear-gradient(rgba(255,255,255,0.30), rgba(255,255,255,0.30)), url("file:///opt/zigos-games/share/band.jpg");
    \\  background-size: cover; background-position: center 40%;
    \\  border: none; box-shadow: none; min-height: 52px; padding: 0 10px;
    \\}
    \\headerbar.band:backdrop { background-image: linear-gradient(rgba(255,255,255,0.45), rgba(255,255,255,0.45)), url("file:///opt/zigos-games/share/band.jpg"); }
    \\.brand { font-weight: 700; font-size: 1.15em; color: #2d2545; margin: 0 14px 0 6px; }
    \\.tab { background: transparent; border: none; box-shadow: none; color: #3d3557; padding: 6px 14px; border-radius: 18px; font-weight: 600; }
    \\.tab:hover { background-color: rgba(255,255,255,0.55); }
    \\.tab.active { background-color: rgba(255,255,255,0.88); color: #3a2a8c; }
    \\headerbar button.titlebutton { background: rgba(255,255,255,0.5); border-radius: 14px; }
    \\.hairline { min-height: 3px; background-image: linear-gradient(90deg, #e0336f, #f08a3c, #f2c94c, #46c08a, #2fa8e0, #5b4fd6, #b43fb0); }
    \\.page { padding: 22px 32px 40px 32px; }
    \\.hero { padding: 6px 4px 14px 4px; }
    \\.herotitle { font-size: 1.7em; font-weight: 700; color: #241c3d; }
    \\.herosub { color: #6a6480; font-size: 1.02em; }
    \\.section { font-size: 1.18em; font-weight: 700; color: #2b2440; margin: 22px 0 12px 2px; }
    \\.muted { color: #7b748f; }
    \\.note { background-color: #f3effd; border: 1px solid #e2d9f7; border-radius: 14px; padding: 12px 16px; margin: 0 0 16px 0; color: #3d3557; }
    \\.notetitle { font-weight: 700; color: #2b2440; }
    \\.card { background-color: #ffffff; border: 1px solid #ebe7f3; border-radius: 14px; }
    \\.card:hover { border-color: #cdbff0; }
    \\.cardbtn { border: none; background: transparent; box-shadow: none; border-radius: 14px; padding: 12px 8px 12px 14px; }
    \\.cardbtn:hover { background-color: #f7f4fd; }
    \\.cardname { font-weight: 700; color: #231c38; font-size: 1.03em; }
    \\.cardsum { color: #6f6886; font-size: 0.92em; }
    \\.verified { color: #5a3fc0; font-weight: 700; font-size: 0.9em; }
    \\button.install, button.open { min-width: 64px; }
    \\button.install { background-image: linear-gradient(100deg, #5b3fc4, #8a3dbb); color: #ffffff; border: none; border-radius: 18px; padding: 5px 18px; font-weight: 600; box-shadow: none; text-shadow: none; }
    \\button.install:hover { background-image: linear-gradient(100deg, #6a4fd6, #9a49cc); }
    \\button.install:disabled { background-image: none; background-color: #cfc8e2; color: #ffffff; }
    \\button.install:disabled label { color: #ffffff; }
    \\button.bigbtn { padding: 10px 30px; font-size: 1.12em; border-radius: 22px; }
    \\button.open { background: #ffffff; color: #4b33a8; border: 1px solid #c9bdf0; border-radius: 18px; padding: 5px 18px; font-weight: 600; box-shadow: none; }
    \\button.open:hover { background: #f3effd; }
    \\button.remove { background: transparent; color: #b4304a; border: 1px solid #f0c9d2; border-radius: 18px; padding: 5px 16px; box-shadow: none; }
    \\button.remove:hover { background: #fdf0f3; }
    \\.ptext { font-size: 0.85em; color: #5b4f80; }
    \\progressbar trough { min-height: 6px; border-radius: 3px; background-color: #ece8f6; border: none; }
    \\progressbar progress { min-height: 6px; border-radius: 3px; border: none; background-image: linear-gradient(90deg, #e0336f, #f2a43c, #46c08a, #2fa8e0, #6a4fd6); }
    \\.dtop { margin: 6px 0 20px 0; }
    \\.dname { font-size: 1.9em; font-weight: 700; color: #221a3a; }
    \\.dsys { color: #5a3fc0; font-weight: 600; }
    \\.ddev { color: #6f6886; } .ddevv { color: #4b33a8; font-weight: 600; }
    \\.dsum { font-size: 1.08em; color: #3d3654; }
    \\.ddesc { color: #3a344f; font-size: 1.0em; margin: 4px 0 18px 0; }
    \\.info { background-color: #ffffff; border: 1px solid #ebe7f3; border-radius: 14px; padding: 16px 20px; }
    \\.infokey { color: #8a83a0; font-weight: 600; }
    \\.infoval { color: #2d2545; }
    \\.gpubadge { background-color: #ece0f8; color: #3a2a8c; font-weight: 700; border-radius: 10px; padding: 8px 6px; }
    \\.statetext { color: #3d3654; font-weight: 600; margin-top: 4px; }
    \\.plantext { color: #3d3654; font-size: 1.04em; }
    \\.steptext { color: #3d3557; font-weight: 600; }
    \\.warntext { color: #b4304a; }
    \\.result { border-radius: 14px; padding: 14px 18px; font-weight: 600; }
    \\.result.good { background-color: #e6f6ee; color: #1f5c3f; border: 1px solid #bfe6d0; }
    \\.result.bad { background-color: #fdf0f3; color: #8c2238; border: 1px solid #f0c9d2; }
    \\.newscard { background-color: #ffffff; border: 1px solid #ebe7f3; border-radius: 14px; padding: 0 0 10px 0; box-shadow: none; }
    \\.newscard:hover { border-color: #cdbff0; background-color: #fdfcff; }
    \\.newscard image { border-radius: 14px 14px 0 0; }
    \\.newstitle { font-weight: 700; color: #231c38; margin: 0 12px; }
    \\.newsdetail { color: #6f6886; font-size: 0.9em; margin: 0 12px; }
    \\.newsph { background-image: linear-gradient(120deg, #fbe3da, #ece0f8, #dcecf8); border-radius: 14px 14px 0 0; }
    \\.toast { background-color: #2a2340; color: #ffffff; border-radius: 22px; padding: 10px 10px 10px 20px; margin-bottom: 18px; }
    \\.toast label { color: #ffffff; }
    \\.toast button { background: transparent; border: none; color: #d9ccff; box-shadow: none; }
    \\.backbtn { border-radius: 18px; background: rgba(255,255,255,0.7); border: none; box-shadow: none; }
;

fn buildWindow() void {
    window = c.gtk_window_new(c.GTK_WINDOW_TOPLEVEL).?;
    c.gtk_window_set_default_size(@ptrCast(window), 1180, 680);
    c.gtk_window_set_title(@ptrCast(window), "Game Store");
    sig(window, "destroy", &c.gtk_main_quit, null);

    const prov = c.gtk_css_provider_new();
    var cerr: ?*c.GError = null;
    var css_text: [:0]const u8 = css;
    if (std.posix.getenv("ZGAMES_ART")) |art| {
        const r = std.mem.replaceOwned(u8, alloc, css, ADDON ++ "/share", art) catch css;
        css_text = dupZ(r);
    }
    if (c.gtk_css_provider_load_from_data(prov, css_text.ptr, @intCast(css_text.len), &cerr) == 0) std.debug.print("css: {s}\n", .{gerrMsg(cerr)});
    c.gtk_style_context_add_provider_for_screen(c.gdk_screen_get_default(), @ptrCast(prov), c.GTK_STYLE_PROVIDER_PRIORITY_APPLICATION);

    const hb = c.gtk_header_bar_new().?;
    addClass(hb, "band");
    c.gtk_header_bar_set_show_close_button(@ptrCast(hb), 1);
    c.gtk_header_bar_pack_start(@ptrCast(hb), label("Game Store", "brand"));
    for (tabs.items, 0..) |*t, i| {
        t.btn = c.gtk_button_new_with_label(t.title.ptr).?;
        addClass(t.btn, "tab");
        c.gtk_widget_set_can_focus(t.btn, 0);
        sig(t.btn, "clicked", &onTab, @ptrFromInt(i + 1));
        c.gtk_header_bar_pack_start(@ptrCast(hb), t.btn);
    }
    c.gtk_window_set_titlebar(@ptrCast(window), hb);

    const outer = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 0).?;
    const hair = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 0).?;
    addClass(hair, "hairline");
    c.gtk_box_pack_start(B(outer), hair, 0, 0, 0);

    const overlay = c.gtk_overlay_new().?;
    pages = c.gtk_stack_new().?;
    c.gtk_stack_set_transition_type(@ptrCast(pages), c.GTK_STACK_TRANSITION_TYPE_CROSSFADE);
    c.gtk_stack_set_transition_duration(@ptrCast(pages), 140);
    for (tabs.items) |*t| {
        t.box = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 0).?;
        if (std.mem.eql(u8, t.id, "setup")) buildSetupPage(t.*) else if (std.mem.eql(u8, t.id, "news")) buildNewsPage(t.*);
        c.gtk_stack_add_named(@ptrCast(pages), scrolled(t.box), t.id.ptr);
    }
    details_box = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 0).?;
    c.gtk_stack_add_named(@ptrCast(pages), scrolled(details_box), "details");

    c.gtk_container_add(C(overlay), pages);
    toast = c.gtk_revealer_new().?;
    c.gtk_revealer_set_transition_type(@ptrCast(toast), c.GTK_REVEALER_TRANSITION_TYPE_SLIDE_UP);
    c.gtk_widget_set_halign(toast, c.GTK_ALIGN_CENTER);
    c.gtk_widget_set_valign(toast, c.GTK_ALIGN_END);
    const tb = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 8).?;
    addClass(tb, "toast");
    toast_label = c.gtk_label_new("").?;
    c.gtk_box_pack_start(B(tb), toast_label, 0, 0, 0);
    const tclose = c.gtk_button_new_with_label("✕").?;
    sig(tclose, "clicked", &onToastClose, null);
    c.gtk_box_pack_start(B(tb), tclose, 0, 0, 0);
    c.gtk_container_add(C(toast), tb);
    c.gtk_overlay_add_overlay(@ptrCast(overlay), toast);
    c.gtk_box_pack_start(B(outer), overlay, 1, 1, 0);
    c.gtk_container_add(C(window), outer);

    c.gtk_widget_show_all(window);
    // first visit: Setup; once the GPU is set up: Apps
    const start = if (!gpuReady()) (tabIndex("setup") orelse 0) else (tabIndex("apps") orelse 0);
    setTab(start);
}

fn loadGames() bool {
    const path = std.posix.getenv("ZGAMES_CATALOG") orelse ADDON ++ "/share/games.catalog";
    const text = std.fs.cwd().readFileAlloc(alloc, path, 1 << 20) catch {
        std.debug.print("zgames: can't read {s}\n", .{path});
        return false;
    };
    var problems: std.ArrayList(cat_mod.Problem) = .empty;
    games = cat_mod.parse(alloc, text, &problems) catch return false;
    for (problems.items) |p| std.debug.print("zgames: catalog line {d}: {s}\n", .{ p.line, p.msg });
    if (problems.items.len > 0) return false;
    var tl: std.ArrayList(*const cat_mod.Entry) = .empty;
    games.tabs(&tl, alloc) catch return false;
    for (tl.items) |e| tabs.append(alloc, .{
        .id = dupZ(e.id),
        .title = dupZ(e.get("title") orelse e.id),
        .summary = e.get("summary") orelse "",
    }) catch {};
    return tabs.items.len > 0;
}

// ---------------------------------------------------------------- scripted test (ZGAMES_TEST=1)
// Clicks through every tab with the real buttons, installs and opens an app, and saves a
// PNG of the window at each step to $ZGAMES_TEST_DIR.

var test_step: usize = 0;
var test_started = false;
var test_waiting = false;
var test_failed = false;
var test_news_done = false;
var test_running_shot = false;

fn snap(name: []const u8) void {
    const dir = std.posix.getenv("ZGAMES_TEST_DIR") orelse "/tmp";
    const p = fmtZ("{s}/{s}.png", .{ dir, name });
    defer alloc.free(p);
    var spins: usize = 0;
    while (c.gtk_events_pending() != 0 and spins < 200) : (spins += 1) _ = c.gtk_main_iteration_do(0);
    const w = c.gtk_widget_get_allocated_width(window);
    const h = c.gtk_widget_get_allocated_height(window);
    const s = c.cairo_image_surface_create(c.CAIRO_FORMAT_ARGB32, w, h);
    const cr = c.cairo_create(s);
    c.gtk_widget_draw(window, cr);
    c.cairo_destroy(cr);
    _ = c.cairo_surface_write_to_png(s, p.ptr);
    c.cairo_surface_destroy(s);
}

fn check(ok: bool, what: []const u8) void {
    std.debug.print("TEST {s}: {s}\n", .{ if (ok) "ok  " else "FAIL", what });
    if (!ok) test_failed = true;
}

fn findArea(id: []const u8) ?*Area {
    var i = areas.items.len;
    while (i > 0) {
        i -= 1;
        if (std.mem.eql(u8, areas.items[i].id, id) and c.gtk_widget_get_mapped(areas.items[i].stack) != 0) return areas.items[i];
    }
    return null;
}

fn testNext() void {
    test_waiting = false;
    _ = c.g_timeout_add(900, testTick, null);
}
fn testNewsLoaded() void {
    test_news_done = true;
}
fn testAgainIn(ms: c.guint) c.gboolean {
    _ = c.g_timeout_add(ms, testTick, null);
    return 0;
}

fn testTick(_: ?*anyopaque) callconv(.c) c.gboolean {
    const target = std.posix.getenv("ZGAMES_TEST_APP") orelse "com.valvesoftware.Steam";
    test_step += 1;
    switch (test_step) {
        1 => {
            setTab(tabIndex("setup").?);
            return testAgainIn(2500);
        },
        2 => {
            snap("01-setup");
            check(gpu.detect_lines.items.len > 0, "setup page ran detect");
            if (std.posix.getenv("ZGAMES_TEST_SETUP") != null) {
                c.gtk_button_clicked(@ptrCast(gpu.button));
                return testAgainIn(1500);
            }
            test_step += 1;
            return testAgainIn(10);
        },
        3 => {
            if (gpu.running) {
                test_step -= 1;
                if (gpu.step_n >= 2 and !test_running_shot) {
                    test_running_shot = true;
                    snap("02-setup-running");
                }
                return testAgainIn(700);
            }
            snap("02-setup-done");
            check(gpu.finished_kind.len > 0, "setup finished with a result");
        },
        4 => {
            setTab(tabIndex("apps").?);
            return testAgainIn(800);
        },
        5 => {
            snap("03-apps");
            check(findArea(target) != null, "apps tab lists the target app");
            setTab(tabIndex("emulators").?);
            return testAgainIn(800);
        },
        6 => {
            snap("04-emulators");
            setTab(tabIndex("capture").?);
            return testAgainIn(800);
        },
        7 => {
            snap("05-capture");
            setTab(tabIndex("apps").?);
            showDetails(target);
            return testAgainIn(1500);
        },
        8 => {
            snap("06-details");
            const a = findArea(target) orelse {
                check(false, "details has buttons");
                return 0;
            };
            if (isInstalled(target)) {
                test_step += 1;
                return testAgainIn(10);
            }
            c.gtk_button_clicked(@ptrCast(c.gtk_stack_get_child_by_name(@ptrCast(a.stack), "install").?));
            check(busy.contains(target), "install started");
            _ = c.g_timeout_add(500, testSnapProgress, null);
            test_waiting = true;
            return 0;
        },
        9 => {
            snap("07-installed");
            check(isInstalled(target), "app installed");
            const a = findArea(target) orelse return testAgainIn(500);
            c.gtk_button_clicked(@ptrCast(a.open_btn));
            return testAgainIn(8000);
        },
        10 => {
            snap("08-after-open");
            setTab(tabIndex("news").?);
            return testAgainIn(1000);
        },
        11 => {
            if (!test_news_done and news_state.running) {
                test_step -= 1;
                return testAgainIn(1000);
            }
            snap("09-news");
            check(news_state.loaded, "news loaded");
            std.debug.print("TEST {s}\n", .{if (test_failed) "SOME FAILED" else "ALL PASSED"});
            if (std.posix.getenv("ZGAMES_TEST_STAY") == null) std.process.exit(if (test_failed) 1 else 0);
            return 0;
        },
        else => return 0,
    }
    return testAgainIn(900);
}

fn testSnapProgress(_: ?*anyopaque) callconv(.c) c.gboolean {
    snap("06b-installing");
    return 0;
}

// ---------------------------------------------------------------- main

pub fn main() u8 {
    var args_list: std.ArrayList([:0]const u8) = .empty;
    var ai = std.process.args();
    while (ai.next()) |a| args_list.append(alloc, a) catch {};
    const args = args_list.items;
    if (args.len > 2 and std.mem.eql(u8, args[1], "--run")) return runGame(args[2]);
    if (std.posix.getenv("ZGAMES_REPO_URL")) |u| repo_url = dupZ(u);
    if (std.posix.getenv("ZGAMES_GPU")) |g| gpu_tool = dupZ(g);
    debug = std.posix.getenv("ZGAMES_DEBUG") != null;

    c.g_set_prgname("game-store");
    var argc: c_int = 0;
    c.gtk_init(&argc, null);
    if (!loadGames()) {
        const d = c.gtk_message_dialog_new(null, 0, c.GTK_MESSAGE_ERROR, c.GTK_BUTTONS_OK, "The Game Store's list of apps is missing or damaged.");
        c.gtk_message_dialog_format_secondary_text(@ptrCast(d), "Install the Game Store again to fix it.");
        _ = c.gtk_dialog_run(@ptrCast(d));
        return 1;
    }
    var err: ?*c.GError = null;
    main_inst = c.flatpak_installation_new_system(null, &err) orelse {
        std.debug.print("zgames: {s}\n", .{gerrMsg(err)});
        return 1;
    };
    installed = std.StringHashMap([:0]const u8).init(alloc);
    updates = std.StringHashMap(void).init(alloc);
    busy = std.StringHashMap(Busy).init(alloc);
    refreshInstalled();
    buildWindow();
    const th = std.Thread.spawn(.{}, worker, .{}) catch return 1;
    th.detach();
    enqueue(.{ .kind = .setup });
    c.gtk_main();
    return 0;
}

/// Lets the normal account use the desktop's X server (Xwayland), like `xhost +SI:localuser:NAME`.
/// Without it X11 apps (VLC's window, ...) get "Authorization required". Only this one account
/// is let in, not every local user. Connecting as admin also starts Xwayland if it is not up yet.
fn allowX(sock: [:0]const u8, name: []const u8) void {
    const fd = std.posix.socket(std.os.linux.AF.UNIX, std.os.linux.SOCK.STREAM | std.os.linux.SOCK.CLOEXEC, 0) catch return;
    defer std.posix.close(fd);
    var addr: std.os.linux.sockaddr.un = .{ .family = std.os.linux.AF.UNIX, .path = undefined };
    @memset(&addr.path, 0);
    if (sock.len >= addr.path.len) return;
    @memcpy(addr.path[0..sock.len], sock);
    std.posix.connect(fd, @ptrCast(&addr), @sizeOf(std.os.linux.sockaddr.un)) catch return;
    // a stuck X server must not hang the launch
    const tv = std.os.linux.timeval{ .sec = 10, .usec = 0 };
    std.posix.setsockopt(fd, std.os.linux.SOL.SOCKET, std.os.linux.SO.RCVTIMEO, std.mem.asBytes(&tv)) catch {};
    // connection setup: little-endian, protocol 11.0, no auth
    const setup = [12]u8{ 'l', 0, 11, 0, 0, 0, 0, 0, 0, 0, 0, 0 };
    _ = std.posix.write(fd, &setup) catch return;
    var head: [8]u8 = undefined;
    if (!readAll(fd, &head) or head[0] != 1) return;
    var rest = std.mem.readInt(u16, head[6..8], .little) * @as(usize, 4);
    var junk: [4096]u8 = undefined;
    while (rest > 0) {
        const n = std.posix.read(fd, junk[0..@min(rest, junk.len)]) catch return;
        if (n == 0) return;
        rest -= n;
    }
    // ChangeHosts(Insert, ServerInterpreted, "localuser\0NAME"), then GetInputFocus as a round trip
    var req: [256]u8 = undefined;
    const alen = 10 + name.len;
    if (alen > 200) return;
    const pad = (4 - alen % 4) % 4;
    const words: u16 = @intCast(2 + (alen + pad) / 4);
    req[0] = 109;
    req[1] = 0;
    std.mem.writeInt(u16, req[2..4], words, .little);
    req[4] = 5;
    req[5] = 0;
    std.mem.writeInt(u16, req[6..8], @intCast(alen), .little);
    @memcpy(req[8..17], "localuser");
    req[17] = 0;
    @memcpy(req[18 .. 18 + name.len], name);
    @memset(req[8 + alen .. 8 + alen + pad], 0);
    var len: usize = 8 + alen + pad;
    req[len..][0..4].* = .{ 43, 0, 1, 0 };
    len += 4;
    _ = std.posix.write(fd, req[0..len]) catch return;
    var reply: [32]u8 = undefined;
    _ = readAll(fd, &reply);
}

fn readAll(fd: std.posix.fd_t, buf: []u8) bool {
    var got: usize = 0;
    while (got < buf.len) {
        const n = std.posix.read(fd, buf[got..]) catch return false;
        if (n == 0) return false;
        got += n;
    }
    return true;
}
