//! zoo (also installed as `sudo`): run one command as admin (root).
//!
//!   zoo CMD [ARGS...]        run CMD as root
//!   zoo -s                   root shell
//!   zoo --check-password     read a password on stdin; exit 0 if it is the caller's
//!                            (for the desktop's lock/login screen)
//!
//! Installed setuid root. Who may use it: members of the `wheel` group.
//! If the caller's account has a password, zoo asks for it (remembered 5 minutes).
//! If the account has NO password (Wolf's "password optional" rule), zoo asks a
//! plain "Run this as admin? y/n" instead. From the desktop (no terminal) both
//! questions go through /usr/bin/zoo-ask, run as the caller, not as root.
const std = @import("std");
const sys = @import("sys.zig");
const acct = @import("acct.zig");
const tty = @import("tty.zig");
const linux = sys.linux;

const remember_secs = 300;
const ask_prog = "/usr/bin/zoo-ask";

fn die(msg: []const u8) noreturn {
    sys.err(msg);
    linux.exit(1);
}

fn getenv(name: []const u8) ?[]const u8 {
    for (std.os.environ) |e| {
        const s = std.mem.span(e);
        if (s.len > name.len and s[name.len] == '=' and std.mem.startsWith(u8, s, name)) return s[name.len + 1 ..];
    }
    return null;
}

pub fn main() u8 {
    const argv = std.os.argv;
    const ruid = linux.getuid();
    const rgid = linux.getgid();

    if (argv.len >= 2 and std.mem.eql(u8, std.mem.span(argv[1]), "--check-password")) return checkPassword(ruid);
    if (argv.len < 2 or std.mem.eql(u8, std.mem.span(argv[1]), "-h") or std.mem.eql(u8, std.mem.span(argv[1]), "--help")) {
        sys.out("usage: zoo COMMAND [ARGS...]   run a command as admin (sudo works too)\n       zoo -s                   admin shell\n");
        return if (argv.len < 2) 1 else 0;
    }
    if (linux.geteuid() != 0) die("zoo: not installed setuid root (chmod 4755 /usr/bin/zoo)\n");

    var cmd: []const [*:0]const u8 = argv[1..];
    const shell = [_][*:0]const u8{"/bin/sh"};
    if (std.mem.eql(u8, std.mem.span(argv[1]), "-s") or std.mem.eql(u8, std.mem.span(argv[1]), "-i")) cmd = &shell;

    if (ruid != 0) authorize(ruid, rgid, cmd);
    becomeRootAndExec(ruid, cmd);
}

fn checkPassword(ruid: u32) u8 {
    const user = acct.userByUid("", ruid) orelse return 1;
    var b: [1024]u8 = undefined;
    var n: usize = 0;
    while (n < b.len) {
        const rc = linux.read(0, b[n..].ptr, b.len - n);
        if (!sys.ok(rc) or rc == 0) break;
        n += rc;
    }
    const pw = std.mem.trimRight(u8, b[0..n], "\r\n");
    const hash = acct.shadowHash("", user.name) orelse return 1;
    if (acct.verifyPassword(hash, pw)) return 0;
    sys.sleepMs(1500);
    return 1;
}

fn describe(cmd: []const [*:0]const u8, buf: []u8) []const u8 {
    var n: usize = 0;
    for (cmd, 0..) |a, i| {
        const s = std.mem.span(a);
        if (i > 0 and n < buf.len) {
            buf[n] = ' ';
            n += 1;
        }
        const k = @min(s.len, buf.len - n);
        @memcpy(buf[n .. n + k], s[0..k]);
        n += k;
        if (n >= 120) {
            const dots = "...";
            if (n + dots.len <= buf.len) {
                @memcpy(buf[n .. n + dots.len], dots);
                n += dots.len;
            }
            break;
        }
    }
    return buf[0..n];
}

fn authorize(ruid: u32, rgid: u32, cmd: []const [*:0]const u8) void {
    const user = acct.userByUid("", ruid) orelse die("zoo: you have no account in /etc/passwd\n");
    if (!acct.isAdmin("", user.name)) {
        sys.eprint("zoo: {s} is not an admin (not in the 'wheel' group)\n", .{user.name});
        linux.exit(1);
    }
    const hash = acct.shadowHash("", user.name) orelse "!";

    var db: [200]u8 = undefined;
    const what = describe(cmd, &db);

    // Where to ask: the terminal if there is one, else the desktop prompt.
    var gui = false;
    if (sys.open("/dev/tty", .{ .ACCMODE = .RDWR, .CLOEXEC = true }, 0)) |fd| {
        tty.in_fd = fd;
        tty.out_fd = fd;
    } else if (getenv("WAYLAND_DISPLAY") != null and sys.exists(ask_prog)) {
        gui = true;
    } else die("zoo: no terminal or desktop to ask on\n");

    if (hash.len == 0) {
        // No password on this account: a plain confirmation.
        var qb: [300]u8 = undefined;
        const q = std.fmt.bufPrint(&qb, "Run as admin: {s}?", .{what}) catch "Run as admin?";
        const yes = if (gui) askGui(ruid, rgid, q, false, null) else tty.yesNo(q, false);
        if (!yes) die("zoo: cancelled\n");
        return;
    }
    if (hash[0] == '!' or hash[0] == '*') die("zoo: this account is locked\n");
    if (fresh(ruid)) return;

    var tries: usize = 0;
    while (tries < 3) : (tries += 1) {
        var pb: [512]u8 = undefined;
        var pw: []const u8 = "";
        if (gui) {
            var qb: [300]u8 = undefined;
            const q = std.fmt.bufPrint(&qb, "Enter your password to run as admin: {s}", .{what}) catch "Password";
            var out: [512]u8 = undefined;
            var len: usize = 0;
            if (!askGui(ruid, rgid, q, true, .{ .buf = &out, .len = &len })) die("zoo: cancelled\n");
            @memcpy(pb[0..len], out[0..len]);
            pw = pb[0..len];
        } else {
            if (tries == 0) tty.sayf("zoo: admin rights for: {s}\n", .{what});
            var promptb: [96]u8 = undefined;
            const p = std.fmt.bufPrint(&promptb, "Password for {s}: ", .{user.name}) catch "Password: ";
            pw = tty.readSecret(p, &pb) orelse die("\nzoo: cancelled\n");
        }
        if (acct.verifyPassword(hash, pw)) {
            touchStamp(ruid);
            return;
        }
        sys.sleepMs(1500);
        tty.say("zoo: wrong password\n");
    }
    die("zoo: 3 wrong passwords\n");
}

/// Ran the desktop prompt as the caller (never as root). Returns true on Yes/OK.
const Capture = struct { buf: []u8, len: *usize };
fn askGui(ruid: u32, rgid: u32, question: []const u8, password: bool, cap: ?Capture) bool {
    var fds: [2]i32 = undefined;
    if (!sys.ok(linux.pipe2(&fds, .{ .CLOEXEC = true }))) return false;
    const pid = linux.fork();
    if (!sys.ok(pid)) return false;
    if (pid == 0) {
        _ = linux.dup2(fds[1], 1);
        const none = [_]u32{};
        _ = linux.setgroups(0, &none);
        if (!sys.ok(linux.setresgid(rgid, rgid, rgid))) linux.exit(1);
        if (!sys.ok(linux.setresuid(ruid, ruid, ruid))) linux.exit(1);
        var qb: [320]u8 = undefined;
        const qz = sys.z(&qb, question);
        var envb: [6][256]u8 = undefined;
        var envp: [7:null]?[*:0]const u8 = [_:null]?[*:0]const u8{null} ** 7;
        var n: usize = 0;
        for ([_][]const u8{ "WAYLAND_DISPLAY", "XDG_RUNTIME_DIR", "HOME", "LANG", "XDG_DATA_DIRS" }) |k| {
            const v = getenv(k) orelse continue;
            envp[n] = sys.zfmt(&envb[n], "{s}={s}", .{ k, v });
            n += 1;
        }
        envp[n] = "PATH=/usr/bin:/bin";
        const argv_pw = [_:null]?[*:0]const u8{ ask_prog, "--password", qz };
        const argv_yn = [_:null]?[*:0]const u8{ ask_prog, qz };
        _ = linux.execve(ask_prog, if (password) &argv_pw else &argv_yn, &envp);
        linux.exit(127);
    }
    _ = linux.close(fds[1]);
    var got: usize = 0;
    var tmp: [512]u8 = undefined;
    while (got < tmp.len) {
        const rc = linux.read(fds[0], tmp[got..].ptr, tmp.len - got);
        if (sys.errno(rc) == .INTR) continue;
        if (!sys.ok(rc) or rc == 0) break;
        got += rc;
    }
    _ = linux.close(fds[0]);
    var status: u32 = 0;
    while (sys.errno(linux.wait4(@intCast(pid), &status, 0, null)) == .INTR) {}
    const yes = linux.W.IFEXITED(status) and linux.W.EXITSTATUS(status) == 0;
    if (cap) |c| {
        const s = std.mem.trimRight(u8, tmp[0..got], "\r\n");
        @memcpy(c.buf[0..s.len], s);
        c.len.* = s.len;
    }
    return yes;
}

fn stampPath(ruid: u32, buf: []u8) [*:0]const u8 {
    return sys.zfmt(buf, "/run/zoo/{d}", .{ruid});
}

fn fresh(ruid: u32) bool {
    var b: [64]u8 = undefined;
    var st: linux.Stat = undefined;
    if (!sys.ok(linux.stat(stampPath(ruid, &b), &st))) return false;
    if (st.uid != 0) return false;
    var now: linux.timespec = undefined;
    _ = linux.clock_gettime(.BOOTTIME, &now);
    // The stamp holds the boot-clock time it was made (immune to clock changes).
    var db: [32]u8 = undefined;
    const data = sys.readFile(stampPath(ruid, &b), &db) orelse return false;
    const t = std.fmt.parseInt(i64, std.mem.trim(u8, data, " \n"), 10) catch return false;
    return now.sec >= t and now.sec - t < remember_secs;
}

fn touchStamp(ruid: u32) void {
    _ = linux.mkdir("/run/zoo", 0o700);
    var now: linux.timespec = undefined;
    _ = linux.clock_gettime(.BOOTTIME, &now);
    var b: [64]u8 = undefined;
    var db: [32]u8 = undefined;
    _ = sys.writeFile(stampPath(ruid, &b), std.fmt.bufPrint(&db, "{d}\n", .{now.sec}) catch return, 0o600);
}

fn becomeRootAndExec(ruid: u32, cmd: []const [*:0]const u8) noreturn {
    const root_groups = [_]u32{0};
    _ = linux.setgroups(1, &root_groups);
    if (!sys.ok(linux.setresgid(0, 0, 0)) or !sys.ok(linux.setresuid(0, 0, 0))) die("zoo: cannot become root\n");

    // A clean environment, keeping what the desktop and terminal need.
    var envb: [16][512]u8 = undefined;
    var envp: [24:null]?[*:0]const u8 = [_:null]?[*:0]const u8{null} ** 24;
    var n: usize = 0;
    for ([_][]const u8{ "TERM", "LANG", "LC_ALL", "COLORTERM", "WAYLAND_DISPLAY", "XDG_RUNTIME_DIR", "DISPLAY", "XDG_SESSION_TYPE", "XDG_CURRENT_DESKTOP", "DBUS_SESSION_BUS_ADDRESS", "GDK_BACKEND", "XDG_DATA_DIRS" }) |k| {
        const v = getenv(k) orelse continue;
        envp[n] = sys.zfmt(&envb[n], "{s}={s}", .{ k, v });
        n += 1;
    }
    const fixed = [_][*:0]const u8{ "PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin", "HOME=/root", "USER=root", "LOGNAME=root", "SHELL=/bin/sh" };
    for (fixed) |f| {
        envp[n] = f;
        n += 1;
    }
    var ub: [64]u8 = undefined;
    envp[n] = sys.zfmt(&ub, "ZOO_UID={d}", .{ruid});

    var av: [256:null]?[*:0]const u8 = [_:null]?[*:0]const u8{null} ** 256;
    for (cmd, 0..) |a, i| {
        if (i >= 255) break;
        av[i] = a;
    }
    const prog = std.mem.span(cmd[0]);
    if (std.mem.indexOfScalar(u8, prog, '/') != null) {
        _ = linux.execve(cmd[0], &av, &envp);
    } else {
        for ([_][]const u8{ "/usr/local/sbin", "/usr/local/bin", "/usr/sbin", "/usr/bin", "/sbin", "/bin" }) |d| {
            var pb: [512]u8 = undefined;
            _ = linux.execve(sys.zfmt(&pb, "{s}/{s}", .{ d, prog }), &av, &envp);
        }
    }
    sys.eprint("zoo: {s}: command not found\n", .{prog});
    linux.exit(127);
}
