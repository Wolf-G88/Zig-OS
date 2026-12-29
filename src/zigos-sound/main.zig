//! zigos-sound: starts the sound programs when something first needs them.
//!
//!   zigos-sound         the service (started with each desktop by zdesk-inner)
//!   zigos-sound wait    start sound if it isn't running and return once it is ready
//!
//! The service opens the two sockets programs use for sound and microphones (pipewire-0 and
//! pulse/native) and waits. The first program to connect stays queued while pipewire,
//! wireplumber and pipewire-pulse start; they then take the sockets over (LISTEN_FDS, the way
//! systemd does it), so no sound is lost. Sound starts at once when a Bluetooth device is or
//! gets paired: headphones can only connect while it runs. Once started it stays on.
const std = @import("std");
const linux = std.os.linux;
const posix = std.posix;
const alloc = std.heap.page_allocator;

const max_failures = 5;
const bt_dir = "/var/lib/bluetooth";

var stopping = false;
var signals: posix.fd_t = -1;

/// Has the desktop asked us to stop? (Signals wait in `signals`, so none can slip by before a wait.)
fn stopped() bool {
    var info: linux.signalfd_siginfo = undefined;
    while (posix.read(signals, std.mem.asBytes(&info))) |_| {
        if (info.signo != posix.SIG.CHLD) stopping = true;
    } else |_| {}
    return stopping;
}

fn exists(p: []const u8) bool {
    std.fs.accessAbsolute(p, .{}) catch return false;
    return true;
}

fn sleepMs(ms: u64) void {
    std.Thread.sleep(ms * std.time.ns_per_ms);
}

fn listenAt(path: []const u8) !posix.fd_t {
    posix.unlink(path) catch {};
    const addr = try std.net.Address.initUnix(path);
    const fd = try posix.socket(posix.AF.UNIX, posix.SOCK.STREAM | posix.SOCK.CLOEXEC | posix.SOCK.NONBLOCK, 0);
    try posix.bind(fd, &addr.any, addr.getOsSockLen());
    try posix.listen(fd, 128);
    return fd;
}

fn connectTo(path: []const u8) ?posix.fd_t {
    const addr = std.net.Address.initUnix(path) catch return null;
    const fd = posix.socket(posix.AF.UNIX, posix.SOCK.STREAM | posix.SOCK.CLOEXEC, 0) catch return null;
    posix.connect(fd, &addr.any, addr.getOsSockLen()) catch {
        posix.close(fd);
        return null;
    };
    return fd;
}

/// Runs a program. With `sock`, it takes that socket over; its output goes to `log`.
fn start(argv: []const []const u8, sock: ?posix.fd_t, log: []const u8) !posix.pid_t {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    const args = try a.allocSentinel(?[*:0]const u8, argv.len, null);
    for (argv, 0..) |s, i| args[i] = try a.dupeZ(u8, s);
    const pid_text = try a.alloc(u8, 32);
    const env = try a.allocSentinel(?[*:0]const u8, std.os.environ.len + 2, null);
    var n: usize = 0;
    for (std.os.environ) |e| {
        if (std.mem.startsWith(u8, std.mem.span(e), "LISTEN_")) continue;
        env[n] = e;
        n += 1;
    }
    const log_z = try a.dupeZ(u8, log);
    const names = [_][]const u8{ "/usr/bin/", "/bin/" };
    var paths: [names.len][:0]const u8 = undefined;
    for (names, 0..) |d, i| paths[i] = try std.fmt.allocPrintSentinel(a, "{s}{s}", .{ d, argv[0] }, 0);

    const parent = linux.getpid();
    const pid = try posix.fork();
    if (pid != 0) return pid;
    // the child: nothing below may return
    _ = linux.prctl(@intFromEnum(linux.PR.SET_PDEATHSIG), linux.SIG.TERM, 0, 0, 0);
    if (linux.getppid() != parent) linux.exit(1);
    var none = posix.sigemptyset();
    posix.sigprocmask(posix.SIG.SETMASK, &none, null);
    if (posix.openZ(log_z, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o644)) |f| {
        posix.dup2(f, 1) catch {};
        posix.dup2(f, 2) catch {};
        if (f > 2) posix.close(f);
    } else |_| {}
    if (sock) |s| {
        if (s == 3) {
            _ = posix.fcntl(3, posix.F.SETFD, 0) catch {};
        } else posix.dup2(s, 3) catch linux.exit(1);
        env[n] = "LISTEN_FDS=1";
        env[n + 1] = (std.fmt.bufPrintZ(pid_text, "LISTEN_PID={d}", .{linux.getpid()}) catch unreachable).ptr;
        n += 2;
    }
    env[n] = null;
    for (paths) |p| posix.execveZ(p, args, @ptrCast(env.ptr)) catch {};
    linux.exit(127);
}

/// Does `wpctl get-volume WHAT` know a volume? (It ends with 0 even when there is no such device.)
fn hasVolume(what: []const u8, tmp: []const u8) bool {
    const pid = start(&.{ "wpctl", "get-volume", what }, null, tmp) catch return false;
    defer posix.unlink(tmp) catch {};
    var left: usize = 100; // 2 s
    while (posix.waitpid(pid, posix.W.NOHANG).pid != pid) : (left -= 1) {
        if (left == 0) {
            posix.kill(pid, posix.SIG.KILL) catch {};
            _ = posix.waitpid(pid, 0);
            return false;
        }
        sleepMs(20);
    }
    const f = std.fs.openFileAbsolute(tmp, .{}) catch return false;
    defer f.close();
    var b: [64]u8 = undefined;
    const n = f.readAll(&b) catch return false;
    return std.mem.startsWith(u8, b[0..n], "Volume");
}

const Service = struct {
    dir: []const u8,
    ready_file: []const u8,
    native: posix.fd_t,
    pulse: posix.fd_t,
    pids: [3]posix.pid_t = .{ 0, 0, 0 },

    fn startAll(self: *Service) !void {
        var pb: [200]u8 = undefined;
        const manager = try std.fmt.bufPrint(&pb, "{s}/pipewire-0-manager", .{self.dir});
        posix.unlink(manager) catch {};
        self.pids[0] = try start(&.{"pipewire"}, self.native, "/var/log/pipewire.log");
        // wireplumber gives up when pipewire isn't there yet
        var i: usize = 0;
        while (i < 250 and !stopped()) : (i += 1) {
            if (connectTo(manager)) |fd| {
                posix.close(fd);
                break;
            }
            if (self.ended()) return error.Ended;
            sleepMs(20);
        }
        self.pids[1] = try start(&.{"wireplumber"}, null, "/var/log/wireplumber.log");
        // Let it find the speakers and the microphone before programs ask for them, but don't
        // wait for long: a PC may have neither
        try self.waitFor("@DEFAULT_AUDIO_SINK@", 4000);
        try self.waitFor("@DEFAULT_AUDIO_SOURCE@", 500);
        if (stopped()) return;
        self.pids[2] = try start(&.{"pipewire-pulse"}, self.pulse, "/var/log/pipewire-pulse.log");
        if (std.fs.createFileAbsolute(self.ready_file, .{})) |f| f.close() else |_| {}
    }

    fn waitFor(self: *Service, what: []const u8, ms: i64) !void {
        var pb: [200]u8 = undefined;
        const tmp = try std.fmt.bufPrint(&pb, "{s}/zigos-sound-check", .{self.dir});
        const end = std.time.milliTimestamp() + ms;
        while (!stopped() and std.time.milliTimestamp() < end) {
            if (hasVolume(what, tmp)) return;
            if (self.ended()) return error.Ended;
            sleepMs(50);
        }
    }

    /// Has one of the three stopped?
    fn ended(self: *Service) bool {
        for (&self.pids) |*p| {
            if (p.* != 0 and posix.waitpid(p.*, posix.W.NOHANG).pid == p.*) {
                p.* = 0;
                return true;
            }
        }
        return false;
    }

    fn stopAll(self: *Service) void {
        posix.unlink(self.ready_file) catch {};
        var i: usize = self.pids.len;
        while (i > 0) {
            i -= 1;
            const pid = self.pids[i];
            if (pid == 0) continue;
            posix.kill(pid, posix.SIG.TERM) catch {};
            var left: usize = 50; // 1 s, then by force
            while (left > 0 and posix.waitpid(pid, posix.W.NOHANG).pid != pid) : (left -= 1) sleepMs(20);
            if (left == 0) {
                posix.kill(pid, posix.SIG.KILL) catch {};
                _ = posix.waitpid(pid, 0);
            }
            self.pids[i] = 0;
        }
    }
};

/// Looks through /var/lib/bluetooth/ADAPTER/DEVICE/info (only paired devices have that file) and
/// has `watch` report new folders there.
fn btPaired(watch: posix.fd_t) bool {
    const mask = linux.IN.CREATE | linux.IN.MOVED_TO | linux.IN.ONLYDIR;
    _ = posix.inotify_add_watch(watch, bt_dir, mask) catch return false;
    var d = std.fs.openDirAbsolute(bt_dir, .{ .iterate = true }) catch return false;
    defer d.close();
    var found = false;
    var it = d.iterate();
    while (it.next() catch null) |adapter| {
        if (adapter.kind != .directory) continue;
        var pb: [300]u8 = undefined;
        const p = std.fmt.bufPrint(&pb, "{s}/{s}", .{ bt_dir, adapter.name }) catch continue;
        _ = posix.inotify_add_watch(watch, p, mask) catch {};
        var ad = d.openDir(adapter.name, .{ .iterate = true }) catch continue;
        defer ad.close();
        var devs = ad.iterate();
        while (devs.next() catch null) |dev| {
            if (dev.kind != .directory or std.mem.count(u8, dev.name, ":") != 5) continue;
            var ib: [300]u8 = undefined;
            ad.access(std.fmt.bufPrint(&ib, "{s}/info", .{dev.name}) catch continue, .{}) catch continue;
            found = true;
        }
    }
    return found;
}

fn serve(dir: []const u8, ready_file: []const u8) !void {
    var set = posix.sigemptyset();
    for ([_]u8{ posix.SIG.TERM, posix.SIG.INT, posix.SIG.HUP, posix.SIG.CHLD }) |s| posix.sigaddset(&set, s);
    posix.sigprocmask(posix.SIG.BLOCK, &set, null);
    signals = try posix.signalfd(-1, &set, linux.SFD.CLOEXEC | linux.SFD.NONBLOCK);

    var nb: [200]u8 = undefined;
    var pb: [200]u8 = undefined;
    const native_path = try std.fmt.bufPrint(&nb, "{s}/pipewire-0", .{dir});
    const pulse_path = try std.fmt.bufPrint(&pb, "{s}/pulse/native", .{dir});
    std.fs.makeDirAbsolute(std.fs.path.dirname(pulse_path).?) catch {};
    _ = linux.chmod(&try posix.toPosixPath(std.fs.path.dirname(pulse_path).?), 0o700);
    posix.unlink(ready_file) catch {};

    var s: Service = .{ .dir = dir, .ready_file = ready_file, .native = try listenAt(native_path), .pulse = try listenAt(pulse_path) };
    _ = linux.chmod(&try posix.toPosixPath(pulse_path), 0o777); // as pipewire-pulse makes it; the folder is private
    defer {
        s.stopAll();
        posix.unlink(native_path) catch {};
        posix.unlink(pulse_path) catch {};
    }

    var failures: usize = 0;
    while (!stopped() and failures < max_failures) {
        // asleep until a program connects or a Bluetooth device is paired
        const watch = try posix.inotify_init1(linux.IN.CLOEXEC | linux.IN.NONBLOCK);
        while (!stopped() and !btPaired(watch)) {
            var fds = [_]posix.pollfd{
                .{ .fd = s.native, .events = posix.POLL.IN, .revents = 0 },
                .{ .fd = s.pulse, .events = posix.POLL.IN, .revents = 0 },
                .{ .fd = watch, .events = posix.POLL.IN, .revents = 0 },
                .{ .fd = signals, .events = posix.POLL.IN, .revents = 0 },
            };
            _ = try posix.poll(&fds, -1);
            if (fds[0].revents != 0 or fds[1].revents != 0) break;
            if (fds[2].revents == 0) continue;
            var ev: [4096]u8 = undefined;
            _ = posix.read(watch, &ev) catch {};
            sleepMs(300); // the info file follows its folder
        }
        posix.close(watch);
        if (stopped()) break;

        const began = std.time.milliTimestamp();
        s.startAll() catch {};
        while (s.pids[2] != 0 and !stopped() and !s.ended()) {
            var fds = [_]posix.pollfd{.{ .fd = signals, .events = posix.POLL.IN, .revents = 0 }};
            _ = try posix.poll(&fds, -1);
        }
        s.stopAll();
        // one of them stopped by itself: the next program that wants sound starts all three again
        if (std.time.milliTimestamp() - began > 60_000) failures = 0;
        failures += 1;
        if (!stopped()) sleepMs(500);
    }
}

pub fn main() u8 {
    const dir = posix.getenv("XDG_RUNTIME_DIR") orelse "/run/user/0";
    const ready_file = std.fmt.allocPrint(alloc, "{s}/zigos-sound-ready", .{dir}) catch return 1;
    if (std.os.argv.len > 1 and std.mem.eql(u8, std.mem.span(std.os.argv[1]), "wait")) {
        if (exists(ready_file)) return 0;
        const p = std.fmt.allocPrint(alloc, "{s}/pulse/native", .{dir}) catch return 1;
        const fd = connectTo(p) orelse return 1; // connecting is what starts it
        defer posix.close(fd);
        var i: usize = 0;
        while (i < 400) : (i += 1) {
            if (exists(ready_file)) return 0;
            sleepMs(20);
        }
        return 1;
    }
    serve(dir, ready_file) catch |e| {
        std.debug.print("zigos-sound: {s}\n", .{@errorName(e)});
        return 1;
    };
    return 0;
}
