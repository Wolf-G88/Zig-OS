//! zcamera: the Zig OS Camera app. Zig + GTK3 + GStreamer, click-only.
//!
//! Photos go to ~/Pictures/Camera, videos (WebM, VP8 + Opus) to ~/Videos/Camera.
//! The preview is mirrored like a mirror; saved photos and videos are not.
//!   ZCAMERA_SRC="videotestsrc"   use another GStreamer source (testing without a webcam)
const std = @import("std");
pub const c = @cImport({
    @cInclude("gtk/gtk.h");
    @cInclude("gst/gst.h");
    @cInclude("time.h");
    @cInclude("sys/ioctl.h");
});

const alloc = std.heap.c_allocator;
extern fn gdk_event_get_keyval(ev: *anyopaque, kv: *c.guint) c.gboolean;
extern fn gst_app_sink_pull_sample(sink: *anyopaque) ?*c.GstSample;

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
fn addClass(w: anytype, cls: [*:0]const u8) void {
    c.gtk_style_context_add_class(c.gtk_widget_get_style_context(W(w)), cls);
}
fn rmClass(w: anytype, cls: [*:0]const u8) void {
    c.gtk_style_context_remove_class(c.gtk_widget_get_style_context(W(w)), cls);
}
fn fmtZ(comptime f: []const u8, args: anytype) [:0]u8 {
    return std.fmt.allocPrintSentinel(alloc, f, args, 0) catch @panic("oom");
}
fn home() []const u8 {
    return std.posix.getenv("HOME") orelse "/root";
}
fn setText(l: *c.GtkWidget, t: []const u8) void {
    const z = fmtZ("{s}", .{t});
    defer alloc.free(z);
    c.gtk_label_set_text(@ptrCast(l), z.ptr);
}
fn stamp(buf: []u8) []const u8 {
    var t: c.time_t = c.time(null);
    var tmv: c.struct_tm = undefined;
    _ = c.localtime_r(&t, &tmv);
    const n = c.strftime(buf.ptr, buf.len, "%Y-%m-%d %H-%M-%S", &tmv);
    return buf[0..n];
}

// ---------------------------------------------------------------- cameras

var devs: [8][16]u8 = undefined;
var dev_lens: [8]usize = .{0} ** 8;
var n_devs: usize = 0;
var cur_dev: usize = 0;

/// /dev/videoN that can capture video (UVC also makes a metadata node per camera).
fn scanCameras() void {
    n_devs = 0;
    var i: u32 = 0;
    while (i < 16 and n_devs < devs.len) : (i += 1) {
        var pb: [16]u8 = undefined;
        const p = std.fmt.bufPrintZ(&pb, "/dev/video{d}", .{i}) catch continue;
        const fd = std.posix.openZ(p, .{ .ACCMODE = .RDWR, .NONBLOCK = true }, 0) catch continue;
        defer std.posix.close(fd);
        var cap: [104]u8 align(4) = undefined;
        if (std.os.linux.ioctl(fd, 0x80685600, @intFromPtr(&cap)) != 0) continue; // VIDIOC_QUERYCAP
        const caps = std.mem.readInt(u32, cap[84..88], .little);
        const dcaps = std.mem.readInt(u32, cap[88..92], .little);
        const use = if (caps & 0x80000000 != 0) dcaps else caps; // V4L2_CAP_DEVICE_CAPS
        if (use & 1 == 0) continue; // V4L2_CAP_VIDEO_CAPTURE
        @memcpy(devs[n_devs][0..p.len], p);
        dev_lens[n_devs] = p.len;
        n_devs += 1;
    }
    if (cur_dev >= n_devs) cur_dev = 0;
}

// ---------------------------------------------------------------- frames (streaming thread -> GTK)

var fmu: std.Thread.Mutex = .{};
var frame: []u8 = &.{};
var fw: i32 = 0;
var fh: i32 = 0;
var draw_pending = std.atomic.Value(bool).init(false);

fn onIdleDraw(_: ?*anyopaque) callconv(.c) c.gboolean {
    draw_pending.store(false, .release);
    c.gtk_widget_queue_draw(view);
    return 0;
}

fn onSample(sink: *anyopaque, _: ?*anyopaque) callconv(.c) c.GstFlowReturn {
    const sample = gst_app_sink_pull_sample(sink) orelse return c.GST_FLOW_OK;
    defer c.gst_sample_unref(sample);
    const caps = c.gst_sample_get_caps(sample) orelse return c.GST_FLOW_OK;
    const st = c.gst_caps_get_structure(caps, 0);
    var w: c.gint = 0;
    var h: c.gint = 0;
    _ = c.gst_structure_get_int(st, "width", &w);
    _ = c.gst_structure_get_int(st, "height", &h);
    const buf = c.gst_sample_get_buffer(sample) orelse return c.GST_FLOW_OK;
    var info: c.GstMapInfo = undefined;
    if (c.gst_buffer_map(buf, &info, c.GST_MAP_READ) == 0) return c.GST_FLOW_OK;
    defer c.gst_buffer_unmap(buf, &info);
    const need: usize = @intCast(w * h * 4);
    if (w <= 0 or h <= 0 or info.size < need) return c.GST_FLOW_OK;
    fmu.lock();
    if (frame.len != need) {
        if (frame.len > 0) alloc.free(frame);
        frame = alloc.alloc(u8, need) catch {
            frame = &.{};
            fmu.unlock();
            return c.GST_FLOW_OK;
        };
    }
    @memcpy(frame, info.data[0..need]);
    fw = w;
    fh = h;
    fmu.unlock();
    if (!draw_pending.swap(true, .acq_rel)) _ = c.g_idle_add(&onIdleDraw, null);
    return c.GST_FLOW_OK;
}

// ---------------------------------------------------------------- pipelines

var pipe: ?*c.GstElement = null;
var pipe_gen: usize = 0; // bus messages from an older pipeline are ignored
var recording = false;
var rec_start: i64 = 0;
var rec_path: [:0]u8 = undefined;
var restart_after_eos = false;
var rec_audio = true; // drop the microphone if it fails (no sound server)
var simple_caps = false; // the camera refused our size limits once: let it choose

const sink_desc = "videoconvert ! video/x-raw,format=BGRx ! appsink name=sink emit-signals=true max-buffers=1 drop=true sync=false";

fn srcDesc() [:0]u8 {
    if (std.posix.getenv("ZCAMERA_SRC")) |s| return fmtZ("{s} is-live=true ! video/x-raw,width=1280,height=720,framerate=30/1 ! videoconvert", .{s});
    const dev = devs[cur_dev][0..dev_lens[cur_dev]];
    if (simple_caps) return fmtZ("v4l2src device={s} ! decodebin ! videoconvert", .{dev});
    // at most 1280x720: enough for calls and photos, light on old CPUs
    return fmtZ("v4l2src device={s} ! video/x-raw,width=[1,1280],height=[1,720];image/jpeg,width=[1,1280],height=[1,720] ! decodebin ! videoconvert", .{dev});
}

fn stopPipe() void {
    if (pipe) |p| {
        _ = c.gst_element_set_state(p, c.GST_STATE_NULL);
        const bus = c.gst_element_get_bus(p);
        c.gst_bus_remove_signal_watch(bus);
        c.gst_bus_set_flushing(bus, 1);
        c.gst_object_unref(bus);
        c.gst_object_unref(p);
        pipe = null;
    }
}

fn launch(desc: [:0]const u8) bool {
    stopPipe();
    var err: ?*c.GError = null;
    const p = c.gst_parse_launch(desc.ptr, &err) orelse {
        if (err) |e| {
            std.debug.print("zcamera: {s}\n", .{e.message});
            c.g_error_free(e);
        }
        return false;
    };
    if (err) |e| c.g_error_free(e); // a warning (missing optional element)
    const sink = c.gst_bin_get_by_name(@ptrCast(p), "sink") orelse return false;
    sig(sink, "new-sample", &onSample, null);
    c.gst_object_unref(sink);
    const bus = c.gst_element_get_bus(p);
    c.gst_bus_add_signal_watch(bus);
    pipe_gen += 1;
    sig(bus, "message::error", &onBusError, @ptrFromInt(pipe_gen));
    sig(bus, "message::eos", &onBusEos, @ptrFromInt(pipe_gen));
    c.gst_object_unref(bus);
    pipe = p;
    return c.gst_element_set_state(p, c.GST_STATE_PLAYING) != c.GST_STATE_CHANGE_FAILURE;
}

fn startPreview() void {
    scanCameras();
    if (n_devs == 0 and std.posix.getenv("ZCAMERA_SRC") == null) {
        stopPipe();
        setStatus("No camera found. Plug in a webcam, or check Settings > Drivers.");
        c.gtk_widget_queue_draw(view);
        return;
    }
    const src = srcDesc();
    defer alloc.free(src);
    const d = fmtZ("{s} ! {s}", .{ src, sink_desc });
    defer alloc.free(d);
    if (!launch(d)) setStatus("The camera could not be started.") else setStatus("");
}

fn startRecording() void {
    rec_audio = true;
    startRecordingWith(true);
}
fn startRecordingWith(want_audio: bool) void {
    if (n_devs == 0 and std.posix.getenv("ZCAMERA_SRC") == null) return;
    const dir = fmtZ("{s}/Videos/Camera", .{home()});
    defer alloc.free(dir);
    std.fs.cwd().makePath(dir) catch {};
    var sb: [64]u8 = undefined;
    rec_path = fmtZ("{s}/Video {s}.webm", .{ dir, stamp(&sb) });
    const src = srcDesc();
    defer alloc.free(src);
    const video = "t. ! queue ! videoconvert ! videoscale ! video/x-raw,height=480,pixel-aspect-ratio=1/1 ! videorate ! video/x-raw,framerate=[1/1,30/1] ! " ++
        "vp8enc deadline=1 cpu-used=8 threads=2 target-bitrate=1500000 keyframe-max-dist=60 ! queue ! webmmux name=mux ! filesink location=\"{s}\"";
    const audio = " pulsesrc ! queue ! audioconvert ! audioresample ! opusenc ! queue ! mux.";
    var ok = false;
    inline for (.{ true, false }) |with_audio| {
        if (!ok and (want_audio or !with_audio)) {
            rec_audio = with_audio;
            std.fs.deleteFileAbsolute(rec_path) catch {};
            const d = fmtZ("{s} ! tee name=t t. ! queue leaky=downstream max-size-buffers=2 ! {s} " ++ video ++ (if (with_audio) audio else ""), .{ src, sink_desc, rec_path });
            defer alloc.free(d);
            ok = launch(d);
        }
    }
    if (!ok) {
        setStatus("Recording could not start.");
        startPreview();
        return;
    }
    recording = true;
    rec_start = std.time.milliTimestamp();
    updateButtons();
    _ = onRecTick(null);
}

fn stopRecording() void {
    if (!recording) return;
    recording = false;
    restart_after_eos = true;
    // EOS lets the muxer finish the file before the pipeline stops
    if (pipe) |p| _ = c.gst_element_send_event(p, c.gst_event_new_eos());
    setStatus("Saving video...");
    updateButtons();
}

fn onBusEos(_: *c.GstBus, _: *c.GstMessage, gen: ?*anyopaque) callconv(.c) void {
    if (@intFromPtr(gen) != pipe_gen) return;
    if (restart_after_eos) {
        restart_after_eos = false;
        const name = std.fs.path.basename(rec_path);
        startPreview();
        const t = fmtZ("Saved to Videos/Camera/{s}", .{name});
        defer alloc.free(t);
        setStatus(t);
    }
}

fn onBusError(_: *c.GstBus, msg: *c.GstMessage, gen: ?*anyopaque) callconv(.c) void {
    if (@intFromPtr(gen) != pipe_gen) return;
    var err: ?*c.GError = null;
    var dbg: [*c]c.gchar = null;
    c.gst_message_parse_error(msg, &err, &dbg);
    if (err) |e| {
        std.debug.print("zcamera error: {s}\n{s}\n", .{ e.message, if (dbg != null) std.mem.span(dbg) else "" });
        c.g_error_free(e);
    }
    c.g_free(dbg);
    if (recording and rec_audio) { // try again without the microphone
        stopPipe();
        std.fs.deleteFileAbsolute(rec_path) catch {};
        startRecordingWith(false);
        setStatus("Recording without sound: the microphone is not available.");
        return;
    }
    const was_rec = recording or restart_after_eos;
    recording = false;
    restart_after_eos = false;
    if (!simple_caps and !was_rec) {
        simple_caps = true; // try again, letting the camera pick its own size
        _ = c.g_idle_add(&onRetry, null);
        return;
    }
    stopPipe();
    setStatus(if (was_rec) "Recording stopped because of an error." else "The camera stopped working. Unplug it and plug it in again.");
    updateButtons();
    if (was_rec) _ = c.g_idle_add(&onRetry, null);
}
fn onRetry(_: ?*anyopaque) callconv(.c) c.gboolean {
    startPreview();
    return 0;
}

// ---------------------------------------------------------------- photo

var flash: f64 = 0;
var countdown: i32 = 0;
var timer_secs: i32 = 0; // 0, 3 or 10

fn takePhoto() void {
    fmu.lock();
    if (frame.len == 0) {
        fmu.unlock();
        return;
    }
    const w = fw;
    const h = fh;
    const pb = c.gdk_pixbuf_new(c.GDK_COLORSPACE_RGB, 0, 8, w, h) orelse {
        fmu.unlock();
        return;
    };
    const dst: [*]u8 = c.gdk_pixbuf_get_pixels(pb);
    const ds: usize = @intCast(c.gdk_pixbuf_get_rowstride(pb));
    var y: usize = 0;
    while (y < h) : (y += 1) {
        var x: usize = 0;
        while (x < w) : (x += 1) {
            const s = frame[(y * @as(usize, @intCast(w)) + x) * 4 ..];
            const d = dst[y * ds + x * 3 ..];
            d[0] = s[2];
            d[1] = s[1];
            d[2] = s[0];
        }
    }
    fmu.unlock();
    defer c.g_object_unref(pb);
    const dir = fmtZ("{s}/Pictures/Camera", .{home()});
    defer alloc.free(dir);
    std.fs.cwd().makePath(dir) catch {};
    var sb: [64]u8 = undefined;
    const ts = stamp(&sb);
    const path = fmtZ("{s}/Photo {s}.jpg", .{ dir, ts });
    defer alloc.free(path);
    var err: ?*c.GError = null;
    if (c.gdk_pixbuf_save(pb, path.ptr, "jpeg", &err, "quality", "92", @as(?*anyopaque, null)) == 0) {
        if (err) |e| c.g_error_free(e);
        err = null;
        const png = fmtZ("{s}/Photo {s}.png", .{ dir, ts });
        defer alloc.free(png);
        if (c.gdk_pixbuf_save(pb, png.ptr, "png", &err, @as(?*anyopaque, null)) == 0) {
            if (err) |e| c.g_error_free(e);
            setStatus("The photo could not be saved.");
            return;
        }
    }
    const t = fmtZ("Saved to Pictures/Camera/Photo {s}", .{ts});
    defer alloc.free(t);
    setStatus(t);
    flash = 1;
    _ = c.g_timeout_add(30, &onFlash, null);
}
fn onFlash(_: ?*anyopaque) callconv(.c) c.gboolean {
    flash -= 0.12;
    c.gtk_widget_queue_draw(view);
    if (flash <= 0) {
        flash = 0;
        return 0;
    }
    return 1;
}
fn onCountdown(_: ?*anyopaque) callconv(.c) c.gboolean {
    countdown -= 1;
    c.gtk_widget_queue_draw(view);
    if (countdown <= 0) {
        countdown = 0;
        takePhoto();
        return 0;
    }
    return 1;
}

// ---------------------------------------------------------------- UI

var window: *c.GtkWidget = undefined;
var view: *c.GtkWidget = undefined;
var status: *c.GtkWidget = undefined;
var rec_label: *c.GtkWidget = undefined;
var shutter: *c.GtkWidget = undefined;
var btn_photo: *c.GtkWidget = undefined;
var btn_video: *c.GtkWidget = undefined;
var btn_timer: *c.GtkWidget = undefined;
var btn_switch: *c.GtkWidget = undefined;
var video_mode = false;
var mirror = true;
var status_gen: u32 = 0;

fn setStatus(t: []const u8) void {
    setText(status, t);
    c.gtk_widget_set_visible(status, @intFromBool(t.len > 0));
    status_gen +%= 1;
    if (t.len > 0 and !std.mem.startsWith(u8, t, "No camera") and !std.mem.startsWith(u8, t, "Saving"))
        _ = c.g_timeout_add_seconds(4, &onStatusClear, @ptrFromInt(@as(usize, status_gen)));
}
fn onStatusClear(data: ?*anyopaque) callconv(.c) c.gboolean {
    if (@intFromPtr(data) == status_gen) c.gtk_widget_set_visible(status, 0);
    return 0;
}

fn updateButtons() void {
    if (recording) addClass(shutter, "recording") else rmClass(shutter, "recording");
    if (video_mode) addClass(shutter, "video") else rmClass(shutter, "video");
    c.gtk_widget_set_tooltip_text(shutter, if (recording) "Stop recording" else if (video_mode) "Start recording" else "Take a photo");
    c.gtk_widget_set_sensitive(btn_photo, @intFromBool(!recording));
    c.gtk_widget_set_sensitive(btn_video, @intFromBool(!recording));
    c.gtk_widget_set_sensitive(btn_switch, @intFromBool(!recording));
    c.gtk_widget_set_visible(btn_timer, @intFromBool(!video_mode));
    c.gtk_widget_set_visible(btn_switch, @intFromBool(n_devs > 1));
    c.gtk_widget_set_visible(rec_label, @intFromBool(recording));
}

fn onRecTick(_: ?*anyopaque) callconv(.c) c.gboolean {
    if (!recording) return 0;
    const s: u64 = @intCast(@divTrunc(std.time.milliTimestamp() - rec_start, 1000));
    var b: [32]u8 = undefined;
    setText(rec_label, std.fmt.bufPrint(&b, "\u{25CF}  {d}:{d:0>2}", .{ s / 60, s % 60 }) catch "");
    _ = c.g_timeout_add(500, &onRecTick, null);
    return 0;
}

fn onShutter(_: *c.GtkWidget, _: ?*anyopaque) callconv(.c) void {
    if (video_mode) {
        if (recording) stopRecording() else startRecording();
        return;
    }
    if (countdown > 0) return;
    if (timer_secs > 0) {
        countdown = timer_secs;
        c.gtk_widget_queue_draw(view);
        _ = c.g_timeout_add(1000, &onCountdown, null);
    } else takePhoto();
}
fn onMode(b: *c.GtkWidget, data: ?*anyopaque) callconv(.c) void {
    if (c.gtk_toggle_button_get_active(@ptrCast(b)) == 0) return;
    video_mode = data != null;
    updateButtons();
}
fn onTimer(b: *c.GtkWidget, _: ?*anyopaque) callconv(.c) void {
    timer_secs = switch (timer_secs) {
        0 => 3,
        3 => 10,
        else => 0,
    };
    c.gtk_button_set_label(@ptrCast(b), switch (timer_secs) {
        3 => "Timer: 3 s",
        10 => "Timer: 10 s",
        else => "Timer: off",
    });
}
fn onMirror(b: *c.GtkWidget, _: ?*anyopaque) callconv(.c) void {
    mirror = c.gtk_toggle_button_get_active(@ptrCast(b)) != 0;
    c.gtk_widget_queue_draw(view);
}
fn onSwitch(_: *c.GtkWidget, _: ?*anyopaque) callconv(.c) void {
    if (n_devs < 2) return;
    cur_dev = (cur_dev + 1) % n_devs;
    simple_caps = false;
    startPreview();
}
fn onFolder(_: *c.GtkWidget, _: ?*anyopaque) callconv(.c) void {
    const dir = fmtZ("{s}/{s}", .{ home(), if (video_mode) "Videos/Camera" else "Pictures/Camera" });
    defer alloc.free(dir);
    std.fs.cwd().makePath(dir) catch {};
    const argv = [_:null]?[*:0]const u8{ "/usr/bin/zfiles", dir.ptr };
    _ = c.g_spawn_async(null, @ptrCast(@constCast(&argv)), null, c.G_SPAWN_DEFAULT, null, null, null, null);
}

/// Camera plugged in later: start when it shows up.
fn onHotplug(_: ?*anyopaque) callconv(.c) c.gboolean {
    if (pipe == null and !recording) {
        scanCameras();
        if (n_devs > 0) startPreview();
    }
    updateButtons();
    return 1;
}

fn onDraw(w: *c.GtkWidget, cr: *c.cairo_t, _: ?*anyopaque) callconv(.c) c.gboolean {
    const aw: f64 = @floatFromInt(c.gtk_widget_get_allocated_width(w));
    const ah: f64 = @floatFromInt(c.gtk_widget_get_allocated_height(w));
    c.cairo_set_source_rgb(cr, 0.02, 0.03, 0.07);
    c.cairo_paint(cr);
    fmu.lock();
    if (frame.len > 0 and pipe != null) {
        const surf = c.cairo_image_surface_create_for_data(frame.ptr, c.CAIRO_FORMAT_RGB24, fw, fh, fw * 4);
        const sw: f64 = @floatFromInt(fw);
        const sh: f64 = @floatFromInt(fh);
        const sc = @min(aw / sw, ah / sh);
        c.cairo_save(cr);
        c.cairo_translate(cr, (aw - sw * sc) / 2, (ah - sh * sc) / 2);
        c.cairo_scale(cr, sc, sc);
        if (mirror) {
            c.cairo_translate(cr, sw, 0);
            c.cairo_scale(cr, -1, 1);
        }
        c.cairo_set_source_surface(cr, surf, 0, 0);
        c.cairo_pattern_set_filter(c.cairo_get_source(cr), c.CAIRO_FILTER_GOOD);
        c.cairo_paint(cr);
        c.cairo_restore(cr);
        c.cairo_surface_destroy(surf);
    } else {
        // camera outline in the middle
        c.cairo_set_source_rgba(cr, 1, 1, 1, 0.25);
        c.cairo_set_line_width(cr, 4);
        const cx = aw / 2;
        const cy = ah / 2 - 30;
        c.cairo_rectangle(cr, cx - 50, cy - 30, 100, 64);
        c.cairo_stroke(cr);
        c.cairo_arc(cr, cx, cy + 2, 18, 0, 2 * std.math.pi);
        c.cairo_stroke(cr);
    }
    fmu.unlock();
    if (countdown > 0) {
        c.cairo_set_source_rgba(cr, 0, 0, 0, 0.35);
        c.cairo_arc(cr, aw / 2, ah / 2, 70, 0, 2 * std.math.pi);
        c.cairo_fill(cr);
        c.cairo_set_source_rgb(cr, 1, 1, 1);
        c.cairo_select_font_face(cr, "Noto Sans", c.CAIRO_FONT_SLANT_NORMAL, c.CAIRO_FONT_WEIGHT_BOLD);
        c.cairo_set_font_size(cr, 72);
        var b: [8]u8 = undefined;
        const t = std.fmt.bufPrintZ(&b, "{d}", .{countdown}) catch "";
        var ext: c.cairo_text_extents_t = undefined;
        c.cairo_text_extents(cr, t.ptr, &ext);
        c.cairo_move_to(cr, aw / 2 - ext.width / 2 - ext.x_bearing, ah / 2 - ext.height / 2 - ext.y_bearing);
        c.cairo_show_text(cr, t.ptr);
    }
    if (flash > 0) {
        c.cairo_set_source_rgba(cr, 1, 1, 1, flash * 0.8);
        c.cairo_paint(cr);
    }
    return 0;
}

const css =
    \\window.main { background-color: #050811; }
    \\.bar { background-color: rgba(6, 12, 30, 0.72); border-radius: 22px; padding: 8px 14px; margin-bottom: 18px; border: 1px solid rgba(120,170,255,0.20); }
    \\button.seg { background-image: none; background-color: rgba(255,255,255,0.08); border: 1px solid rgba(255,255,255,0.18); color: #ffffff; padding: 5px 14px; box-shadow: none; text-shadow: none; }
    \\button.seg:checked { background-color: #3a7bec; }
    \\button.seg label, button.plain label { color: #ffffff; }
    \\button.plain { background-image: none; background-color: rgba(255,255,255,0.10); color: #ffffff; border: 1px solid rgba(255,255,255,0.18); border-radius: 8px; padding: 5px 12px; box-shadow: none; text-shadow: none; }
    \\button.plain:hover { background-color: rgba(255,255,255,0.18); }
    \\button.shutter { min-width: 56px; min-height: 56px; padding: 0; border-radius: 999px; background-image: none; background-color: #f4f6fb; border: 5px solid rgba(255,255,255,0.35); box-shadow: none; margin: 0 14px; }
    \\button.shutter:hover { background-color: #ffffff; border-color: rgba(106,163,255,0.8); }
    \\button.shutter.video { background-color: #e5484d; }
    \\button.shutter.video:hover { background-color: #f2555a; }
    \\button.shutter.recording { background-color: #e5484d; border-color: #ffffff; border-radius: 14px; }
    \\.status { color: #ffffff; background-color: rgba(6, 12, 30, 0.78); border-radius: 10px; padding: 6px 14px; margin-top: 16px; }
    \\.rec { color: #ffffff; background-color: rgba(229, 72, 77, 0.9); border-radius: 10px; padding: 4px 12px; margin: 16px; font-weight: 700; }
;

fn segButton(group: ?*c.GtkWidget, text: [*:0]const u8) *c.GtkWidget {
    const r = if (group) |g| c.gtk_radio_button_new_with_label_from_widget(@ptrCast(g), text).? else c.gtk_radio_button_new_with_label(null, text).?;
    c.gtk_toggle_button_set_mode(@ptrCast(r), 0);
    addClass(r, "seg");
    return r;
}
fn plainButton(text: [*:0]const u8, cb: anytype) *c.GtkWidget {
    const b = c.gtk_button_new_with_label(text).?;
    addClass(b, "plain");
    sig(b, "clicked", cb, null);
    return b;
}

fn onKey(_: *c.GtkWidget, ev: *anyopaque, _: ?*anyopaque) callconv(.c) c.gboolean {
    var kv: c.guint = 0;
    _ = gdk_event_get_keyval(ev, &kv);
    if (kv == c.GDK_KEY_space or kv == c.GDK_KEY_Return) {
        onShutter(shutter, null);
        return 1;
    }
    return 0;
}

fn onDestroy(_: *c.GtkWidget, _: ?*anyopaque) callconv(.c) void {
    if (recording) {
        // finish the file before quitting
        if (pipe) |p| {
            _ = c.gst_element_send_event(p, c.gst_event_new_eos());
            const bus = c.gst_element_get_bus(p);
            if (c.gst_bus_timed_pop_filtered(bus, 5 * c.GST_SECOND, c.GST_MESSAGE_EOS | c.GST_MESSAGE_ERROR)) |m| c.gst_message_unref(m);
            c.gst_object_unref(bus);
        }
    }
    stopPipe();
    c.gtk_main_quit();
}

pub fn main() !void {
    c.g_set_prgname("zcamera");
    c.gtk_init(null, null);
    c.gst_init(null, null);

    window = c.gtk_window_new(c.GTK_WINDOW_TOPLEVEL).?;
    addClass(window, "main");
    c.gtk_window_set_default_size(@ptrCast(window), 900, 620);
    c.gtk_window_set_title(@ptrCast(window), "Camera");
    c.gtk_window_set_icon_name(@ptrCast(window), "camera-photo");
    sig(window, "destroy", &onDestroy, null);
    sig(window, "key-press-event", &onKey, null);
    c.g_object_set(c.gtk_settings_get_default(), "gtk-application-prefer-dark-theme", @as(c.gboolean, 1), @as(?*anyopaque, null));
    const prov = c.gtk_css_provider_new();
    _ = c.gtk_css_provider_load_from_data(prov, css, css.len, null);
    c.gtk_style_context_add_provider_for_screen(c.gdk_screen_get_default(), @ptrCast(prov), c.GTK_STYLE_PROVIDER_PRIORITY_APPLICATION);

    const overlay = c.gtk_overlay_new().?;
    view = c.gtk_drawing_area_new().?;
    sig(view, "draw", &onDraw, null);
    c.gtk_container_add(@ptrCast(overlay), view);

    const bar = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 8).?;
    addClass(bar, "bar");
    c.gtk_widget_set_halign(bar, c.GTK_ALIGN_CENTER);
    c.gtk_widget_set_valign(bar, c.GTK_ALIGN_END);
    btn_photo = segButton(null, "Photo");
    btn_video = segButton(btn_photo, "Video");
    sig(btn_photo, "toggled", &onMode, null);
    sig(btn_video, "toggled", &onMode, @ptrFromInt(1));
    const seg = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 0).?;
    addClass(seg, "linked");
    c.gtk_box_pack_start(B(seg), btn_photo, 0, 0, 0);
    c.gtk_box_pack_start(B(seg), btn_video, 0, 0, 0);
    c.gtk_widget_set_valign(seg, c.GTK_ALIGN_CENTER);
    c.gtk_box_pack_start(B(bar), seg, 0, 0, 0);
    btn_timer = plainButton("Timer: off", &onTimer);
    c.gtk_widget_set_valign(btn_timer, c.GTK_ALIGN_CENTER);
    c.gtk_box_pack_start(B(bar), btn_timer, 0, 0, 0);
    shutter = c.gtk_button_new().?;
    addClass(shutter, "shutter");
    sig(shutter, "clicked", &onShutter, null);
    c.gtk_box_pack_start(B(bar), shutter, 0, 0, 0);
    const mir = c.gtk_check_button_new_with_label("Mirror").?;
    c.gtk_toggle_button_set_active(@ptrCast(mir), 1);
    sig(mir, "toggled", &onMirror, null);
    c.gtk_box_pack_start(B(bar), mir, 0, 0, 0);
    btn_switch = plainButton("Switch camera", &onSwitch);
    c.gtk_widget_set_valign(btn_switch, c.GTK_ALIGN_CENTER);
    c.gtk_box_pack_start(B(bar), btn_switch, 0, 0, 0);
    const folder = plainButton("Open folder", &onFolder);
    c.gtk_widget_set_valign(folder, c.GTK_ALIGN_CENTER);
    c.gtk_box_pack_start(B(bar), folder, 0, 0, 0);
    c.gtk_overlay_add_overlay(@ptrCast(overlay), bar);

    status = c.gtk_label_new("").?;
    addClass(status, "status");
    c.gtk_widget_set_halign(status, c.GTK_ALIGN_CENTER);
    c.gtk_widget_set_valign(status, c.GTK_ALIGN_START);
    c.gtk_widget_set_no_show_all(status, 1);
    c.gtk_overlay_add_overlay(@ptrCast(overlay), status);
    rec_label = c.gtk_label_new("").?;
    addClass(rec_label, "rec");
    c.gtk_widget_set_halign(rec_label, c.GTK_ALIGN_START);
    c.gtk_widget_set_valign(rec_label, c.GTK_ALIGN_START);
    c.gtk_widget_set_no_show_all(rec_label, 1);
    c.gtk_overlay_add_overlay(@ptrCast(overlay), rec_label);

    c.gtk_container_add(@ptrCast(window), overlay);
    c.gtk_widget_show_all(window);
    c.gtk_widget_set_no_show_all(btn_switch, 1);
    startPreview();
    updateButtons();
    _ = c.g_timeout_add_seconds(2, &onHotplug, null);

    // scripted test: ZCAMERA_TEST=1 takes a photo, records 3 s, then quits
    if (std.posix.getenv("ZCAMERA_TEST") != null) _ = c.g_timeout_add(2500, &testStep, null);
    c.gtk_main();
}

var test_n: u32 = 0;
fn testStep(_: ?*anyopaque) callconv(.c) c.gboolean {
    test_n += 1;
    switch (test_n) {
        1 => onShutter(shutter, null),
        2 => {
            c.gtk_toggle_button_set_active(@ptrCast(btn_video), 1);
            onShutter(shutter, null);
        },
        4 => onShutter(shutter, null),
        6 => {
            c.gtk_widget_destroy(window);
            return 0;
        },
        else => {},
    }
    return 1;
}
