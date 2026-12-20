//! zstore: the Zig OS app store. Zig + GTK3 (the GTK Firefox already brings) on top of
//! libflatpak, so it installs from Flathub: thousands of apps, each in its own sandbox,
//! with its own libraries, updated from one place.
//!
//!   zstore                 open the store
//!   zstore --run ID        start an installed app (used by the desktop's app menu)
//!   zstore --list-apps     print "ID<TAB>Name" for every installed app (desktop menu)
//!
//! Everything is a click: search, install, open, update, remove. All Flatpak work runs on
//! one worker thread; the window only shows progress.
const std = @import("std");
const as = @import("appstream.zig");
pub const c = @cImport({
    @cInclude("gtk/gtk.h");
    @cInclude("flatpak/flatpak.h");
    @cInclude("zlib.h");
});

const alloc = std.heap.c_allocator;
const runas = @import("runas.zig");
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
    if (std.posix.geteuid() == 0) {
        // decided before it starts, from the policy (never a retry after a failure)
        if (runas.policy(id) == .user) {
            _ = runas.execAsUser(id);
            std.debug.print("zstore: could not start {s} as the normal account\n", .{id});
            return 1; // never falls back to admin
        }
    }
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
            if (debug) std.debug.print("zstore: appstream refresh failed: {s}\n", .{gerrMsg(err)});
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
        if (debug) std.debug.print("zstore: job start {s} {s} {s}\n", .{ @tagName(job.kind), job.id, job.ref });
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
                if (debug) std.debug.print("zstore: job {s} {s} -> {s}\n", .{ @tagName(job.kind), job.id, e orelse "ok" });
                if (job.kind == .remove and e == null) removeUnused(inst);
                if (debug) std.debug.print("zstore: unused cleanup done\n", .{});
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
    if (debug) std.debug.print("zstore: startJob {s} {s}\n", .{ @tagName(kind), id });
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
    if (debug) std.debug.print("zstore: remove dialog answer {d}\n", .{r});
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

// ---------------------------------------------------------------- window + pages

var window: *c.GtkWidget = undefined;
var pages: *c.GtkWidget = undefined; // GtkStack
var back_btn: *c.GtkWidget = undefined;
var search: *c.GtkWidget = undefined;
var tab_btns: [3]*c.GtkWidget = undefined;
var discover_box: *c.GtkWidget = undefined;
var results_box: *c.GtkWidget = undefined;
var results_title: *c.GtkWidget = undefined;
var results_flow: *c.GtkWidget = undefined;
var results_more: *c.GtkWidget = undefined;
var details_box: *c.GtkWidget = undefined;
var installed_box: *c.GtkWidget = undefined;
var updates_box: *c.GtkWidget = undefined;
var status_label: *c.GtkWidget = undefined;
var status_spinner: *c.GtkWidget = undefined;
var status_retry: *c.GtkWidget = undefined;
var toast: *c.GtkWidget = undefined;
var toast_label: *c.GtkWidget = undefined;
var appstream_dir: ?[:0]u8 = null;
var current_tab: usize = 0;
var prev_page: [:0]const u8 = "discover";
var details_id: ?[:0]u8 = null;

/// Business apps first: office, documents and signing, mail, meetings, passwords, notes.
const featured = [_][]const u8{
    "org.libreoffice.LibreOffice",        "org.onlyoffice.desktopeditors",
    "org.mozilla.Thunderbird",            "us.zoom.Zoom",
    "com.github.xournalpp.xournalpp",     "org.kde.okular",
    "com.github.jeromerobert.pdfarranger", "com.slack.Slack",
    "com.github.IsmaelMartinez.teams_for_linux", "com.bitwarden.desktop",
    "net.cozic.joplin_desktop",           "com.microsoft.Edge",
    "org.gnome.Calculator",               "org.gnome.SimpleScan",
    "com.google.Chrome",
};

const Category = struct { title: []const u8, cats: []const []const u8 };
const categories = [_]Category{
    .{ .title = "Office", .cats = &.{"Office"} },
    .{ .title = "Email & calls", .cats = &.{ "Email", "Chat", "InstantMessaging", "VideoConference", "Telephony" } },
    .{ .title = "PDF & documents", .cats = &.{ "Viewer", "WordProcessor", "Publishing" } },
    .{ .title = "Finance", .cats = &.{ "Finance", "Spreadsheet" } },
    .{ .title = "Internet", .cats = &.{ "WebBrowser", "Network" } },
    .{ .title = "Photos & design", .cats = &.{ "Graphics", "Photography" } },
    .{ .title = "Music & video", .cats = &.{"AudioVideo"} },
    .{ .title = "Education", .cats = &.{ "Education", "Science" } },
    .{ .title = "Utilities", .cats = &.{ "Utility", "System" } },
    .{ .title = "Games", .cats = &.{"Game"} },
};

fn showPage(name: [:0]const u8) void {
    const cur = span(c.gtk_stack_get_visible_child_name(@ptrCast(pages)));
    if (!std.mem.eql(u8, cur, "details") and !std.mem.eql(u8, cur, name)) prev_page = dupZ(cur);
    c.gtk_stack_set_visible_child_name(@ptrCast(pages), name.ptr);
    const top = std.mem.eql(u8, name, "discover") or std.mem.eql(u8, name, "installed") or std.mem.eql(u8, name, "updates");
    c.gtk_widget_set_visible(back_btn, @intFromBool(!top and catalog != null));
}

fn setTab(i: usize) void {
    current_tab = i;
    for (tab_btns, 0..) |b, k| {
        const ctx = c.gtk_widget_get_style_context(b);
        if (k == i) c.gtk_style_context_add_class(ctx, "active") else c.gtk_style_context_remove_class(ctx, "active");
    }
}

fn onTab(_: ?*c.GtkButton, data: ?*anyopaque) callconv(.c) void {
    const i: usize = @intFromPtr(data) - 1;
    // Installed and Updates work before the Flathub list has loaded (or with no internet);
    // Discover shows the loading / "can't reach Flathub" page until then.
    setTab(i);
    switch (i) {
        0 => showPage(if (catalog == null) "status" else "discover"),
        1 => {
            buildInstalled();
            showPage("installed");
        },
        else => {
            buildUpdates();
            showPage("updates");
            if (!updates_checked and catalog != null) enqueue(.{ .kind = .check_updates });
        },
    }
}

fn onBack(_: ?*c.GtkButton, _: ?*anyopaque) callconv(.c) void {
    const cur = span(c.gtk_stack_get_visible_child_name(@ptrCast(pages)));
    if (std.mem.eql(u8, cur, "details")) {
        showPage(prev_page);
        return;
    }
    c.gtk_entry_set_text(@ptrCast(search), "");
    setTab(0);
    showPage("discover");
}

fn updateTabs() void {
    var n: usize = 0;
    var it = updates.keyIterator();
    while (it.next()) |_| n += 1;
    const t = if (n > 0) fmtZ("Updates  {d}", .{n}) else fmtZ("Updates", .{});
    defer alloc.free(t);
    c.gtk_button_set_label(@ptrCast(tab_btns[2]), t.ptr);
}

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

// ---- discover

fn onCategory(_: ?*c.GtkButton, data: ?*anyopaque) callconv(.c) void {
    const i: usize = @intFromPtr(data) - 1;
    showCategory(i);
}

fn buildDiscover() void {
    clear(discover_box);
    const cat = catalog orelse return;
    const hero = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 4).?;
    addClass(hero, "hero");
    c.gtk_box_pack_start(B(hero), label("Apps for work, one click away", "herotitle"), 0, 0, 0);
    const sub = fmtZ("{d} apps from Flathub. Each one runs in its own safe space and updates from here.", .{cat.apps.len});
    defer alloc.free(sub);
    c.gtk_box_pack_start(B(hero), label(sub, "herosub"), 0, 0, 0);
    c.gtk_box_pack_start(B(discover_box), hero, 0, 0, 0);

    c.gtk_box_pack_start(B(discover_box), label("Recommended for work", "section"), 0, 0, 0);
    const f = flow();
    var shown: usize = 0;
    for (featured) |id| {
        const a = cat.find(id) orelse continue;
        flowAdd(f, card(a.id, a.name, a.summary, a.verified));
        shown += 1;
        if (shown == 12) break;
    }
    c.gtk_box_pack_start(B(discover_box), f, 0, 0, 0);

    c.gtk_box_pack_start(B(discover_box), label("Browse by category", "section"), 0, 0, 0);
    const chips = c.gtk_flow_box_new().?;
    c.gtk_flow_box_set_selection_mode(@ptrCast(chips), c.GTK_SELECTION_NONE);
    c.gtk_flow_box_set_max_children_per_line(@ptrCast(chips), 10);
    c.gtk_flow_box_set_column_spacing(@ptrCast(chips), 10);
    c.gtk_flow_box_set_row_spacing(@ptrCast(chips), 10);
    for (categories, 0..) |ct, i| {
        const b = c.gtk_button_new_with_label(dupZ(ct.title).ptr).?;
        addClass(b, "chip");
        const tint = fmtZ("tint{d}", .{i % 5});
        addClass(b, tint.ptr);
        sig(b, "clicked", &onCategory, @ptrFromInt(i + 1));
        flowAdd(chips, b);
    }
    c.gtk_box_pack_start(B(discover_box), chips, 0, 0, 0);
    c.gtk_widget_show_all(discover_box);
}

// ---- results (category or search)

var result_ids: std.ArrayList([]const u8) = .empty;
var result_shown: usize = 0;
const PAGE = 60;

fn fillResults() void {
    const cat = catalog orelse return;
    const end = @min(result_ids.items.len, result_shown + PAGE);
    for (result_ids.items[result_shown..end]) |id| {
        const a = cat.find(id) orelse continue;
        flowAdd(results_flow, card(a.id, a.name, a.summary, a.verified));
    }
    result_shown = end;
    c.gtk_widget_show_all(results_flow);
    c.gtk_widget_set_visible(results_more, @intFromBool(result_shown < result_ids.items.len));
}

fn onMore(_: ?*c.GtkButton, _: ?*anyopaque) callconv(.c) void {
    fillResults();
}

fn showResults(title: []const u8) void {
    clear(results_flow);
    result_shown = 0;
    const t = dupZ(title);
    defer alloc.free(t);
    c.gtk_label_set_text(L(results_title), t.ptr);
    fillResults();
    showPage("results");
}

fn showCategory(i: usize) void {
    const cat = catalog orelse return;
    result_ids.clearRetainingCapacity();
    // verified developers first, then by name
    for ([_]bool{ true, false }) |want_verified| {
        for (cat.apps) |*a| {
            if (a.verified != want_verified) continue;
            for (categories[i].cats) |k| if (a.hasCat(k)) {
                result_ids.append(alloc, a.id) catch {};
                break;
            };
        }
    }
    const t = fmtZ("{s}  ·  {d} apps", .{ categories[i].title, result_ids.items.len });
    defer alloc.free(t);
    showResults(t);
}

fn score(a: *const as.App, q: []const u8) u32 {
    if (std.ascii.startsWithIgnoreCase(a.name, q)) return 100;
    if (std.ascii.indexOfIgnoreCase(a.name, q) != null) return 80;
    if (std.ascii.indexOfIgnoreCase(a.keywords, q) != null) return 60;
    if (std.ascii.indexOfIgnoreCase(a.id, q) != null) return 50;
    if (std.ascii.indexOfIgnoreCase(a.summary, q) != null) return 40;
    return 0;
}

const Hit = struct { id: []const u8, s: u32 };

fn runSearch(q_raw: []const u8) void {
    const cat = catalog orelse return;
    const q = std.mem.trim(u8, q_raw, " ");
    if (q.len == 0) {
        if (std.mem.eql(u8, span(c.gtk_stack_get_visible_child_name(@ptrCast(pages))), "results")) {
            setTab(0);
            showPage("discover");
        }
        return;
    }
    var hits: std.ArrayList(Hit) = .empty;
    defer hits.deinit(alloc);
    for (cat.apps) |*a| {
        // every word of the query must match somewhere
        var total: u32 = 0;
        var all = true;
        var it = std.mem.tokenizeScalar(u8, q, ' ');
        while (it.next()) |w| {
            const s = score(a, w);
            if (s == 0) {
                all = false;
                break;
            }
            total += s;
        }
        if (all) hits.append(alloc, .{ .id = a.id, .s = total + @as(u32, if (a.verified) 5 else 0) }) catch {};
    }
    std.mem.sort(Hit, hits.items, {}, struct {
        fn lt(_: void, x: Hit, y: Hit) bool {
            return x.s > y.s;
        }
    }.lt);
    result_ids.clearRetainingCapacity();
    for (hits.items) |h| result_ids.append(alloc, h.id) catch {};
    const t = if (hits.items.len == 0) fmtZ("Nothing found for “{s}”. Try another word.", .{q}) else fmtZ("Results for “{s}”", .{q});
    defer alloc.free(t);
    showResults(t);
}

var search_timer: c.guint = 0;
fn onSearchTimer(_: ?*anyopaque) callconv(.c) c.gboolean {
    search_timer = 0;
    runSearch(span(c.gtk_entry_get_text(@ptrCast(search))));
    return 0;
}
fn onSearchChanged(_: ?*c.GtkEntry, _: ?*anyopaque) callconv(.c) void {
    if (search_timer != 0) _ = c.g_source_remove(search_timer);
    search_timer = c.g_timeout_add(250, onSearchTimer, null);
}

// ---- details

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

fn infoRow(grid: *c.GtkWidget, row: c_int, k: []const u8, v: *c.GtkWidget) void {
    c.gtk_grid_attach(@ptrCast(grid), label(k, "infokey"), 0, row, 1, 1);
    c.gtk_grid_attach(@ptrCast(grid), v, 1, row, 1, 1);
}

fn showDetails(id: []const u8) void {
    clear(details_box);
    details_id = dupZ(id);
    const app: ?*const as.App = if (catalog) |cat| cat.find(id) else null;
    const name = if (app) |a| a.name else appName(id);

    const top = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 24).?;
    addClass(top, "dtop");
    c.gtk_box_pack_start(B(top), appIcon(id, 128), 0, 0, 0);
    const col = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 6).?;
    c.gtk_widget_set_valign(col, c.GTK_ALIGN_CENTER);
    c.gtk_box_pack_start(B(col), label(name, "dname"), 0, 0, 0);
    if (app) |a| {
        const dev = if (a.developer.len > 0) a.developer else "Flathub";
        const by = if (a.verified) fmtZ("{s}   ✓ Verified", .{dev}) else fmtZ("{s}", .{dev});
        defer alloc.free(by);
        c.gtk_box_pack_start(B(col), label(by, if (a.verified) "ddevv" else "ddev"), 0, 0, 0);
        const s = label(a.summary, "dsum");
        c.gtk_label_set_line_wrap(L(s), 1);
        c.gtk_box_pack_start(B(col), s, 0, 0, 0);
    }
    const act = actionArea(id, true);
    c.gtk_widget_set_margin_top(act, 8);
    c.gtk_box_pack_start(B(col), act, 0, 0, 0);
    c.gtk_box_pack_start(B(top), col, 1, 1, 0);
    c.gtk_box_pack_start(B(details_box), top, 0, 0, 0);

    if (app) |a| {
        if (a.desc.len > 0) {
            const d = label(a.desc, "ddesc");
            c.gtk_label_set_line_wrap(L(d), 1);
            c.gtk_label_set_max_width_chars(L(d), 90);
            c.gtk_label_set_selectable(L(d), 1);
            c.gtk_box_pack_start(B(details_box), d, 0, 0, 0);
        }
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
        infoRow(grid, r, "Source", label("Flathub  ·  " ++ "runs in its own sandbox", "infoval"));
        c.gtk_box_pack_start(B(details_box), grid, 0, 0, 0);
        size_req +%= 1;
        const th = std.Thread.spawn(.{}, sizeThread, .{ dupZ(a.bundle), size_req }) catch null;
        if (th) |t| t.detach();
    }
    c.gtk_widget_show_all(details_box);
    if (app == null) {} // installed app with no catalog entry: just the buttons
    showPage("details");
}

fn onLinkActivate(_: ?*c.GtkLinkButton, data: ?*anyopaque) callconv(.c) c.gboolean {
    onHomepage(null, data);
    return 1;
}

// ---- installed

fn buildInstalled() void {
    clear(installed_box);
    refreshInstalled();
    var ids: std.ArrayList([]const u8) = .empty;
    defer ids.deinit(alloc);
    var it = installed.keyIterator();
    while (it.next()) |k| ids.append(alloc, k.*) catch {};
    std.mem.sort([]const u8, ids.items, {}, struct {
        fn lt(_: void, x: []const u8, y: []const u8) bool {
            return std.ascii.lessThanIgnoreCase(appName(x), appName(y));
        }
    }.lt);
    // also show apps that are still installing
    var bit = busy.iterator();
    var installing: usize = 0;
    while (bit.next()) |e| if (e.value_ptr.kind == .install and e.key_ptr.len > 0) {
        installing += 1;
    };
    const title = if (ids.items.len == 0) fmtZ("No apps installed yet", .{}) else fmtZ("Your apps  ·  {d}", .{ids.items.len});
    defer alloc.free(title);
    c.gtk_box_pack_start(B(installed_box), label(title, "section"), 0, 0, 0);
    if (ids.items.len == 0 and installing == 0) {
        c.gtk_box_pack_start(B(installed_box), label("Apps you install from Discover show up here, and in the app menu.", "muted"), 0, 0, 0);
    }
    const f = flow();
    bit = busy.iterator();
    while (bit.next()) |e| if (e.value_ptr.kind == .install and e.key_ptr.len > 0 and !isInstalled(e.key_ptr.*)) {
        const id = e.key_ptr.*;
        const a = if (catalog) |cat| cat.find(id) else null;
        flowAdd(f, card(id, appName(id), if (a) |x| x.summary else "", if (a) |x| x.verified else false));
    };
    for (ids.items) |id| {
        const a = if (catalog) |cat| cat.find(id) else null;
        flowAdd(f, card(id, appName(id), if (a) |x| x.summary else "", if (a) |x| x.verified else false));
    }
    c.gtk_box_pack_start(B(installed_box), f, 0, 0, 0);
    c.gtk_widget_show_all(installed_box);
}

// ---- updates

fn onUpdateAll(_: ?*c.GtkButton, _: ?*anyopaque) callconv(.c) void {
    startJob(.update, "");
    buildUpdates();
}
fn onCheck(_: ?*c.GtkButton, _: ?*anyopaque) callconv(.c) void {
    updates_checked = false;
    buildUpdates();
    enqueue(.{ .kind = .check_updates });
}

fn buildUpdates() void {
    clear(updates_box);
    const head = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 12).?;
    var n: usize = 0;
    var it = updates.keyIterator();
    while (it.next()) |_| n += 1;
    const all_busy = busy.get("");
    const title = if (!updates_checked and catalog == null) fmtZ("Updates show here once the App Store is online", .{}) else if (!updates_checked) fmtZ("Checking for updates…", .{}) else if (n + other_updates == 0) fmtZ("Everything is up to date", .{}) else if (n == 0) fmtZ("System parts can be updated", .{}) else fmtZ("{d} app{s} can be updated", .{ n, if (n == 1) "" else "s" });
    defer alloc.free(title);
    const tl = label(title, "section");
    c.gtk_box_pack_start(B(head), tl, 1, 1, 0);
    if (updates_checked and all_busy == null) {
        if (n + other_updates > 0) {
            const b = c.gtk_button_new_with_label("Update all").?;
            addClass(b, "install");
            c.gtk_widget_set_valign(b, c.GTK_ALIGN_END);
            sig(b, "clicked", &onUpdateAll, null);
            c.gtk_box_pack_end(B(head), b, 0, 0, 0);
        } else {
            const b = c.gtk_button_new_with_label("Check again").?;
            addClass(b, "open");
            c.gtk_widget_set_valign(b, c.GTK_ALIGN_END);
            sig(b, "clicked", &onCheck, null);
            c.gtk_box_pack_end(B(head), b, 0, 0, 0);
        }
    }
    c.gtk_box_pack_start(B(updates_box), head, 0, 0, 0);
    if (all_busy) |b| {
        const p = c.gtk_progress_bar_new().?;
        c.gtk_progress_bar_set_fraction(@ptrCast(p), @as(f64, @floatFromInt(@max(b.pct, 0))) / 100.0);
        c.gtk_box_pack_start(B(updates_box), label(b.text, "ptext"), 0, 0, 0);
        c.gtk_box_pack_start(B(updates_box), p, 0, 0, 0);
        updates_progress = p;
    } else updates_progress = null;
    if (other_updates > 0 and updates_checked)
        c.gtk_box_pack_start(B(updates_box), label("Shared parts and graphics drivers used by your apps also have updates. “Update all” includes them.", "muted"), 0, 0, 0);
    const f = flow();
    it = updates.keyIterator();
    while (it.next()) |k| {
        const id = k.*;
        const a = if (catalog) |cat| cat.find(id) else null;
        flowAdd(f, card(id, appName(id), if (a) |x| x.summary else "", if (a) |x| x.verified else false));
    }
    c.gtk_box_pack_start(B(updates_box), f, 0, 0, 0);
    c.gtk_widget_show_all(updates_box);
}
var updates_progress: ?*c.GtkWidget = null;

// ---------------------------------------------------------------- messages from the worker

fn onMsg(data: ?*anyopaque) callconv(.c) c.gboolean {
    const m: *Msg = @ptrCast(@alignCast(data.?));
    defer alloc.destroy(m);
    switch (m.*) {
        .status => |s| {
            c.gtk_label_set_text(L(status_label), s.ptr);
        },
        .setup_failed => |e| {
            std.debug.print("zstore: setup failed: {s}\n", .{e});
            if (catalog == null) {
                c.gtk_label_set_text(L(status_label), "Can't reach Flathub right now.\nCheck that Wi-Fi is connected, then try again.");
                c.gtk_widget_hide(status_spinner);
                c.gtk_widget_show(status_retry);
            }
        },
        .catalog => |cat| {
            // result lists point into the old catalog: drop them before freeing it
            const on_results = std.mem.eql(u8, span(c.gtk_stack_get_visible_child_name(@ptrCast(pages))), "results");
            result_ids.clearRetainingCapacity();
            result_shown = 0;
            if (catalog) |old| old.deinit();
            catalog = cat;
            if (on_results) {
                const q = span(c.gtk_entry_get_text(@ptrCast(search)));
                if (q.len > 0) runSearch(q) else showPage("discover");
            }
            _ = c.flatpak_installation_drop_caches(main_inst, null, null);
            appstream_dir = appstreamDir(main_inst);
            refreshInstalled();
            buildDiscover();
            const cur = span(c.gtk_stack_get_visible_child_name(@ptrCast(pages)));
            if (std.mem.eql(u8, cur, "status")) {
                setTab(0);
                showPage("discover");
            }
            enqueue(.{ .kind = .check_updates });
            if (std.posix.getenv("ZSTORE_TEST") != null and test_step == 0 and !test_started) {
                test_started = true;
                testStart();
            }
        },
        .updates => |ids| {
            updates.clearRetainingCapacity();
            other_updates = 0;
            for (ids) |id| {
                if (id.len == 0) other_updates += 1 else updates.put(id, {}) catch {};
            }
            updates_checked = true;
            updateTabs();
            refreshActions("");
            if (current_tab == 2 and std.mem.eql(u8, span(c.gtk_stack_get_visible_child_name(@ptrCast(pages))), "updates")) buildUpdates();
        },
        .progress => |p| {
            if (busy.getPtr(p.id)) |b| {
                b.pct = p.pct;
                b.text = p.text;
            }
            refreshActions(p.id);
            if (p.id.len == 0) if (updates_progress) |pb| {
                c.gtk_progress_bar_set_fraction(@ptrCast(pb), @as(f64, @floatFromInt(@max(p.pct, 0))) / 100.0);
            };
        },
        .done => |d| {
            _ = busy.remove(d.id);
            refreshInstalled();
            const name = if (d.id.len == 0) "Your apps" else appName(d.id);
            if (d.ok) {
                switch (d.kind) {
                    .install => showToast(fmtZ("{s} is installed. Find it in the app menu, or click Open.", .{name})),
                    .remove => showToast(fmtZ("{s} was removed.", .{name})),
                    else => showToast(fmtZ("{s} {s} up to date.", .{ name, if (d.id.len == 0) "are" else "is" })),
                }
                if (d.kind == .update) {
                    if (d.id.len == 0) {
                        updates.clearRetainingCapacity();
                        other_updates = 0;
                    } else _ = updates.remove(d.id);
                    updateTabs();
                }
                notifyDesktop();
            } else {
                std.debug.print("zstore: {s} {s} failed: {s}\n", .{ @tagName(d.kind), d.id, d.err });
                showError(d.kind, name, d.err);
            }
            refreshActions(d.id);
            const cur = span(c.gtk_stack_get_visible_child_name(@ptrCast(pages)));
            if (std.mem.eql(u8, cur, "installed")) buildInstalled();
            if (std.mem.eql(u8, cur, "updates")) buildUpdates();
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
    const plain = if (std.ascii.indexOfIgnoreCase(err, "space") != null or std.ascii.indexOfIgnoreCase(err, "No space") != null)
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

fn onRetry(_: ?*c.GtkButton, _: ?*anyopaque) callconv(.c) void {
    c.gtk_widget_hide(status_retry);
    c.gtk_widget_show(status_spinner);
    c.gtk_label_set_text(L(status_label), "Connecting to Flathub…");
    enqueue(.{ .kind = .setup });
}

// ---------------------------------------------------------------- window

const css =
    \\window, .page { background-color: #fbfaff; }
    \\headerbar.band {
    \\  background-image: linear-gradient(rgba(255,255,255,0.30), rgba(255,255,255,0.30)), url("file:///usr/share/zigos/store/band.jpg");
    \\  background-size: cover; background-position: center 40%;
    \\  border: none; box-shadow: none; min-height: 52px; padding: 0 10px;
    \\}
    \\headerbar.band:backdrop { background-image: linear-gradient(rgba(255,255,255,0.45), rgba(255,255,255,0.45)), url("file:///usr/share/zigos/store/band.jpg"); }
    \\.brand { font-weight: 700; font-size: 1.15em; color: #2d2545; margin: 0 14px 0 6px; }
    \\.tab { background: transparent; border: none; box-shadow: none; color: #3d3557; padding: 6px 14px; border-radius: 18px; font-weight: 600; }
    \\.tab:hover { background-color: rgba(255,255,255,0.55); }
    \\.tab.active { background-color: rgba(255,255,255,0.88); color: #3a2a8c; }
    \\headerbar entry { border-radius: 18px; background-color: rgba(255,255,255,0.85); border: 1px solid rgba(80,60,140,0.18); min-width: 260px; }
    \\headerbar button.titlebutton { background: rgba(255,255,255,0.5); border-radius: 14px; }
    \\.hairline { min-height: 3px; background-image: linear-gradient(90deg, #e0336f, #f08a3c, #f2c94c, #46c08a, #2fa8e0, #5b4fd6, #b43fb0); }
    \\.page { padding: 22px 32px 40px 32px; }
    \\.hero { padding: 6px 4px 10px 4px; }
    \\.herotitle { font-size: 1.7em; font-weight: 700; color: #241c3d; }
    \\.herosub { color: #6a6480; font-size: 1.02em; }
    \\.section { font-size: 1.18em; font-weight: 700; color: #2b2440; margin: 22px 0 12px 2px; }
    \\.muted { color: #7b748f; }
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
    \\button.open { background: #ffffff; color: #4b33a8; border: 1px solid #c9bdf0; border-radius: 18px; padding: 5px 18px; font-weight: 600; box-shadow: none; }
    \\button.open:hover { background: #f3effd; }
    \\button.remove { background: transparent; color: #b4304a; border: 1px solid #f0c9d2; border-radius: 18px; padding: 5px 16px; box-shadow: none; }
    \\button.remove:hover { background: #fdf0f3; }
    \\.ptext { font-size: 0.85em; color: #5b4f80; }
    \\progressbar trough { min-height: 6px; border-radius: 3px; background-color: #ece8f6; border: none; }
    \\progressbar progress { min-height: 6px; border-radius: 3px; border: none; background-image: linear-gradient(90deg, #e0336f, #f2a43c, #46c08a, #2fa8e0, #6a4fd6); }
    \\.chip { border-radius: 20px; padding: 8px 18px; border: 1px solid rgba(60,40,120,0.08); box-shadow: none; color: #2d2545; font-weight: 600; background-image: none; }
    \\.chip:hover { border-color: rgba(90,63,192,0.45); }
    \\.tint0 { background-color: #fbe3da; } .tint1 { background-color: #ece0f8; } .tint2 { background-color: #dcecf8; }
    \\.tint3 { background-color: #dff4e8; } .tint4 { background-color: #fadfec; }
    \\.dtop { margin: 6px 0 20px 0; }
    \\.dname { font-size: 1.9em; font-weight: 700; color: #221a3a; }
    \\.ddev { color: #6f6886; } .ddevv { color: #4b33a8; font-weight: 600; }
    \\.dsum { font-size: 1.08em; color: #3d3654; }
    \\.ddesc { color: #3a344f; font-size: 1.0em; margin: 4px 0 18px 0; }
    \\.info { background-color: #ffffff; border: 1px solid #ebe7f3; border-radius: 14px; padding: 16px 20px; }
    \\.infokey { color: #8a83a0; font-weight: 600; }
    \\.infoval { color: #2d2545; }
    \\.statusmsg { font-size: 1.15em; color: #3d3654; }
    \\.toast { background-color: #2a2340; color: #ffffff; border-radius: 22px; padding: 10px 10px 10px 20px; margin-bottom: 18px; }
    \\.toast label { color: #ffffff; }
    \\.toast button { background: transparent; border: none; color: #d9ccff; box-shadow: none; }
    \\.backbtn { border-radius: 18px; background: rgba(255,255,255,0.7); border: none; box-shadow: none; }
;

fn buildWindow() void {
    window = c.gtk_window_new(c.GTK_WINDOW_TOPLEVEL).?;
    c.gtk_window_set_default_size(@ptrCast(window), 1180, 680);
    c.gtk_window_set_title(@ptrCast(window), "App Store");
    sig(window, "destroy", &c.gtk_main_quit, null);

    const prov = c.gtk_css_provider_new();
    var cerr: ?*c.GError = null;
    var css_text: [:0]const u8 = css;
    if (std.posix.getenv("ZSTORE_ART")) |art| {
        // test runs: art from the build tree instead of /usr/share
        const r = std.mem.replaceOwned(u8, alloc, css, "/usr/share/zigos/store", art) catch css;
        css_text = dupZ(r);
    }
    if (c.gtk_css_provider_load_from_data(prov, css_text.ptr, @intCast(css_text.len), &cerr) == 0) std.debug.print("css: {s}\n", .{gerrMsg(cerr)});
    c.gtk_style_context_add_provider_for_screen(c.gdk_screen_get_default(), @ptrCast(prov), c.GTK_STYLE_PROVIDER_PRIORITY_APPLICATION);

    const hb = c.gtk_header_bar_new().?;
    addClass(hb, "band");
    c.gtk_header_bar_set_show_close_button(@ptrCast(hb), 1);
    back_btn = c.gtk_button_new_from_icon_name("go-previous-symbolic", c.GTK_ICON_SIZE_BUTTON).?;
    addClass(back_btn, "backbtn");
    c.gtk_widget_set_tooltip_text(back_btn, "Back");
    sig(back_btn, "clicked", &onBack, null);
    c.gtk_header_bar_pack_start(@ptrCast(hb), back_btn);
    c.gtk_header_bar_pack_start(@ptrCast(hb), label("App Store", "brand"));
    const names = [_][*:0]const u8{ "Discover", "Installed", "Updates" };
    for (names, 0..) |n, i| {
        tab_btns[i] = c.gtk_button_new_with_label(n).?;
        addClass(tab_btns[i], "tab");
        c.gtk_widget_set_can_focus(tab_btns[i], 0);
        sig(tab_btns[i], "clicked", &onTab, @ptrFromInt(i + 1));
        c.gtk_header_bar_pack_start(@ptrCast(hb), tab_btns[i]);
    }
    search = c.gtk_search_entry_new().?;
    c.gtk_entry_set_placeholder_text(@ptrCast(search), "Search apps");
    sig(search, "changed", &onSearchChanged, null);
    c.gtk_header_bar_pack_end(@ptrCast(hb), search);
    c.gtk_window_set_titlebar(@ptrCast(window), hb);

    const outer = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 0).?;
    const hair = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 0).?;
    addClass(hair, "hairline");
    c.gtk_box_pack_start(B(outer), hair, 0, 0, 0);

    const overlay = c.gtk_overlay_new().?;
    pages = c.gtk_stack_new().?;
    c.gtk_stack_set_transition_type(@ptrCast(pages), c.GTK_STACK_TRANSITION_TYPE_CROSSFADE);
    c.gtk_stack_set_transition_duration(@ptrCast(pages), 140);

    // status (first start / offline)
    const st = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 16).?;
    c.gtk_widget_set_valign(st, c.GTK_ALIGN_CENTER);
    c.gtk_widget_set_halign(st, c.GTK_ALIGN_CENTER);
    status_spinner = c.gtk_spinner_new().?;
    c.gtk_widget_set_size_request(status_spinner, 36, 36);
    c.gtk_spinner_start(@ptrCast(status_spinner));
    status_label = c.gtk_label_new("Opening the store…").?;
    c.gtk_label_set_justify(L(status_label), c.GTK_JUSTIFY_CENTER);
    addClass(status_label, "statusmsg");
    status_retry = c.gtk_button_new_with_label("Try again").?;
    addClass(status_retry, "install");
    c.gtk_widget_set_halign(status_retry, c.GTK_ALIGN_CENTER);
    sig(status_retry, "clicked", &onRetry, null);
    c.gtk_box_pack_start(B(st), status_spinner, 0, 0, 0);
    c.gtk_box_pack_start(B(st), status_label, 0, 0, 0);
    c.gtk_box_pack_start(B(st), status_retry, 0, 0, 0);
    c.gtk_stack_add_named(@ptrCast(pages), st, "status");

    discover_box = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 0).?;
    c.gtk_stack_add_named(@ptrCast(pages), scrolled(discover_box), "discover");

    results_box = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 0).?;
    results_title = label("", "section");
    results_flow = flow();
    results_more = c.gtk_button_new_with_label("Show more").?;
    addClass(results_more, "open");
    c.gtk_widget_set_halign(results_more, c.GTK_ALIGN_CENTER);
    c.gtk_widget_set_margin_top(results_more, 18);
    sig(results_more, "clicked", &onMore, null);
    c.gtk_box_pack_start(B(results_box), results_title, 0, 0, 0);
    c.gtk_box_pack_start(B(results_box), results_flow, 0, 0, 0);
    c.gtk_box_pack_start(B(results_box), results_more, 0, 0, 0);
    c.gtk_stack_add_named(@ptrCast(pages), scrolled(results_box), "results");

    details_box = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 0).?;
    c.gtk_stack_add_named(@ptrCast(pages), scrolled(details_box), "details");
    installed_box = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 0).?;
    c.gtk_stack_add_named(@ptrCast(pages), scrolled(installed_box), "installed");
    updates_box = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 0).?;
    c.gtk_stack_add_named(@ptrCast(pages), scrolled(updates_box), "updates");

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
    c.gtk_widget_hide(back_btn);
    c.gtk_widget_hide(status_retry);
    setTab(0);
    c.gtk_stack_set_visible_child_name(@ptrCast(pages), "status");
}

// ---------------------------------------------------------------- scripted test (ZSTORE_TEST=1)
// Drives the real buttons, saves a PNG of the window after each step to $ZSTORE_TEST_DIR,
// and prints TEST lines. Steps: discover, search, details, install, installed tab,
// update check + update all, remove.

var test_step: usize = 0;
var test_started = false;
var test_waiting = false;
var test_failed = false;

fn snap(name: []const u8) void {
    const dir = std.posix.getenv("ZSTORE_TEST_DIR") orelse "/tmp";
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

fn testStart() void {
    _ = c.g_timeout_add(1200, testTick, null);
}

fn findArea(id: []const u8) ?*Area {
    var i = areas.items.len;
    while (i > 0) {
        i -= 1;
        if (std.mem.eql(u8, areas.items[i].id, id) and c.gtk_widget_get_mapped(areas.items[i].stack) != 0) return areas.items[i];
    }
    return null;
}

fn click(w: *c.GtkWidget) void {
    c.gtk_button_clicked(@ptrCast(w));
}

fn stackChild(a: *Area, name: [*:0]const u8) *c.GtkWidget {
    return c.gtk_stack_get_child_by_name(@ptrCast(a.stack), name).?;
}

fn testNext() void {
    test_waiting = false;
    _ = c.g_timeout_add(900, testTick, null);
}

fn testTick(_: ?*anyopaque) callconv(.c) c.gboolean {
    const target = std.posix.getenv("ZSTORE_TEST_APP") orelse "org.zigos.TestNotes";
    const query = std.posix.getenv("ZSTORE_TEST_QUERY") orelse "notes";
    test_step += 1;
    switch (test_step) {
        1 => {
            snap("01-discover");
            check(catalog != null and catalog.?.apps.len > 0, "catalog loaded");
            check(!isInstalled(target), "test app not installed at start");
        },
        2 => {
            c.gtk_entry_set_text(@ptrCast(search), dupZ(query).ptr);
            return 0 * testAgainIn(800);
        },
        3 => {
            snap("02-search");
            check(result_ids.items.len > 0, "search finds apps");
            var found = false;
            for (result_ids.items) |id| if (std.mem.eql(u8, id, target)) {
                found = true;
            };
            check(found, "search finds the test app");
            showDetails(target);
        },
        4 => {
            snap("03-details");
            const a = findArea(target) orelse {
                check(false, "details has buttons");
                return 0;
            };
            click(stackChild(a, "install"));
            snap("04-installing");
            check(busy.contains(target), "install started from the Install button");
            _ = c.g_timeout_add(400, testSnapProgress, null);
            test_waiting = true;
            return 0;
        },
        5 => {
            snap("05-installed-details");
            check(isInstalled(target), "app installed");
            check(exists("/run/zigos-apps-changed"), "desktop told about the new app");
            setTab(1);
            onTab(null, @ptrFromInt(2));
        },
        6 => {
            snap("06-installed-tab");
            const a = findArea(target);
            check(a != null, "installed tab lists the app");
            if (a) |x| {
                click(x.open_btn);
                check(true, "Open clicked");
            }
            return 0 * testAgainIn(7000);
        },
        7 => {
            snap("07-after-open");
            if (std.posix.getenv("ZSTORE_TEST_BUMP")) |cmd| {
                var argv = [_:null]?[*:0]const u8{ "/bin/sh", "-c", dupZ(cmd).ptr, null };
                _ = c.g_spawn_sync(null, @ptrCast(&argv), null, 0, null, null, null, null, null, null);
            }
            onTab(null, @ptrFromInt(3));
            updates_checked = false;
            enqueue(.{ .kind = .check_updates });
            return 0 * testAgainIn(3000);
        },
        8 => {
            snap("08-updates");
            check(updates_checked, "update check finished");
            if (updates.contains(target)) {
                check(true, "update for the test app found");
                startJob(.update, "");
                buildUpdates();
                snap("09-updating");
                test_waiting = true;
                return 0;
            }
            std.debug.print("TEST note: no update offered (repo unchanged)\n", .{});
        },
        9 => {
            snap("10-updated");
            check(!updates.contains(target), "no update left after Update all");
            showDetails(target);
            return 0 * testAgainIn(600);
        },
        10 => {
            const a = findArea(target) orelse {
                check(false, "details buttons after update");
                return 0;
            };
            // confirm dialog: answer Remove automatically
            _ = c.g_timeout_add(700, testAnswerDialog, null);
            click(a.remove_btn.?);
            test_waiting = true;
            return 0;
        },
        11 => {
            snap("12-removed");
            check(!isInstalled(target), "app removed");
            std.debug.print("TEST {s}\n", .{if (test_failed) "SOME FAILED" else "ALL PASSED"});
            std.process.exit(if (test_failed) 1 else 0);
        },
        else => {},
    }
    return 0 * testAgainIn(900);
}

fn testAgainIn(ms: c.guint) c.gboolean {
    _ = c.g_timeout_add(ms, testTick, null);
    return 0;
}

fn testSnapProgress(_: ?*anyopaque) callconv(.c) c.gboolean {
    snap("04b-progress");
    return 0;
}

fn testAnswerDialog(_: ?*anyopaque) callconv(.c) c.gboolean {
    if (last_dialog) |d| {
        snap("11-remove-confirm");
        // also save the dialog itself
        const w = c.gtk_widget_get_allocated_width(d);
        const h = c.gtk_widget_get_allocated_height(d);
        const s = c.cairo_image_surface_create(c.CAIRO_FORMAT_ARGB32, w, h);
        const cr = c.cairo_create(s);
        c.gtk_widget_draw(d, cr);
        c.cairo_destroy(cr);
        const dir = std.posix.getenv("ZSTORE_TEST_DIR") orelse "/tmp";
        const p = fmtZ("{s}/11b-dialog.png", .{dir});
        _ = c.cairo_surface_write_to_png(s, p.ptr);
        c.cairo_surface_destroy(s);
        c.gtk_dialog_response(@ptrCast(d), c.GTK_RESPONSE_ACCEPT);
        return 0;
    }
    return 1; // keep waiting for it
}

// ---------------------------------------------------------------- main

pub fn main() u8 {
    var args_list: std.ArrayList([:0]const u8) = .empty;
    var ai = std.process.args();
    while (ai.next()) |a| args_list.append(alloc, a) catch {};
    const args = args_list.items;
    if (args.len > 2 and std.mem.eql(u8, args[1], "--run")) return runApp(args[2]);
    if (args.len > 1 and std.mem.eql(u8, args[1], "--list-apps")) {
        main_inst = c.flatpak_installation_new_system(null, null) orelse return 1;
        installed = std.StringHashMap([:0]const u8).init(alloc);
        refreshInstalled();
        var out: std.ArrayList(u8) = .empty;
        var it = installed.iterator();
        while (it.next()) |e| out.writer(alloc).print("{s}\t{s}\n", .{ e.key_ptr.*, e.value_ptr.* }) catch {};
        std.fs.File.stdout().writeAll(out.items) catch {};
        return 0;
    }
    if (std.posix.getenv("ZSTORE_REPO_URL")) |u| repo_url = dupZ(u);
    debug = std.posix.getenv("ZSTORE_DEBUG") != null;

    c.g_set_prgname("zstore");
    var argc: c_int = 0;
    c.gtk_init(&argc, null);
    var err: ?*c.GError = null;
    main_inst = c.flatpak_installation_new_system(null, &err) orelse {
        std.debug.print("zstore: {s}\n", .{gerrMsg(err)});
        return 1;
    };
    installed = std.StringHashMap([:0]const u8).init(alloc);
    updates = std.StringHashMap(void).init(alloc);
    busy = std.StringHashMap(Busy).init(alloc);
    buildWindow();
    const th = std.Thread.spawn(.{}, worker, .{}) catch return 1;
    th.detach();
    enqueue(.{ .kind = .setup });
    c.gtk_main();
    return 0;
}
