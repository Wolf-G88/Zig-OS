//! zlogin-session [--console] CMD [ARGS...]
//!
//! Started as root at boot (by /etc/rc.d or init) to run the desktop or the console
//! shell as the person's account from /etc/zigos/user:
//!   - no /etc/zigos/user (live ISO) or ZIGOS_SESSION_AS_ROOT=1: run CMD as root.
//!   - account without a password: run CMD as that account straight away.
//!   - account with a password: --console asks for it on the terminal first;
//!     otherwise ZIGOS_LOCKED=1 is set and the desktop shows its own password
//!     screen (checking with `zoo --check-password`).
const std = @import("std");
const sys = @import("sys.zig");
const acct = @import("acct.zig");
const tty = @import("tty.zig");
const linux = sys.linux;

fn getenv(name: []const u8) ?[]const u8 {
    for (std.os.environ) |e| {
        const s = std.mem.span(e);
        if (s.len > name.len and s[name.len] == '=' and std.mem.startsWith(u8, s, name)) return s[name.len + 1 ..];
    }
    return null;
}

pub fn main(args: []const [*:0]const u8) u8 {
    var a = args[1..];
    var console = false;
    if (a.len > 0 and std.mem.eql(u8, std.mem.span(a[0]), "--console")) {
        console = true;
        a = a[1..];
    }
    if (a.len == 0) {
        sys.err("usage: zlogin-session [--console] COMMAND [ARGS...]\n");
        return 1;
    }

    var ub: [64]u8 = undefined;
    const as_root = getenv("ZIGOS_SESSION_AS_ROOT") != null and !std.mem.eql(u8, getenv("ZIGOS_SESSION_AS_ROOT").?, "0");
    const name = acct.sessionUser("", &ub);
    if (linux.getuid() != 0 or name == null or as_root) execCmd(a, null, false);

    const user = acct.userByName("", name.?) orelse {
        sys.eprint("zlogin-session: account '{s}' not found, running as root\n", .{name.?});
        execCmd(a, null, false);
    };
    const hash = acct.shadowHash("", user.name) orelse "";
    const locked = hash.len > 0;

    if (locked and console) {
        while (true) {
            var hb: [64]u8 = undefined;
            var hn: []const u8 = "zigos";
            if (sys.readFile("/etc/hostname", &hb)) |h| hn = std.mem.trim(u8, h, " \n");
            tty.sayf("\n{s} login: {s}\n", .{ hn, user.name });
            var pb: [256]u8 = undefined;
            const pw = tty.readSecret("Password: ", &pb) orelse "";
            if (acct.verifyPassword(hash, pw)) break;
            sys.sleepMs(2000);
            tty.say("Wrong password.\n");
        }
    }
    execCmd(a, user, locked and !console);
}

fn execCmd(a: []const [*:0]const u8, user: ?acct.User, locked: bool) noreturn {
    var envb: [24][512]u8 = undefined;
    var envp: [40:null]?[*:0]const u8 = [_:null]?[*:0]const u8{null} ** 40;
    var n: usize = 0;
    // Keep what the caller set (TERM, WAYLAND_*, LANG...), replace identity variables.
    const replaced = [_][]const u8{ "HOME", "USER", "LOGNAME", "SHELL", "XDG_RUNTIME_DIR", "PATH", "ZIGOS_LOCKED", "MAIL" };
    for (std.os.environ) |e| {
        if (n >= 20) break;
        const s = std.mem.span(e);
        var skip = false;
        for (replaced) |r| if (s.len > r.len and s[r.len] == '=' and std.mem.startsWith(u8, s, r)) {
            skip = true;
        };
        if (!skip) {
            envp[n] = e;
            n += 1;
        }
    }
    const u = user orelse acct.User{ .name = "root", .uid = 0, .gid = 0, .home = "/root", .shell = "/bin/sh" };
    envp[n] = sys.zfmt(&envb[0], "HOME={s}", .{u.home});
    envp[n + 1] = sys.zfmt(&envb[1], "USER={s}", .{u.name});
    envp[n + 2] = sys.zfmt(&envb[2], "LOGNAME={s}", .{u.name});
    envp[n + 3] = sys.zfmt(&envb[3], "SHELL={s}", .{u.shell});
    envp[n + 4] = sys.zfmt(&envb[4], "XDG_RUNTIME_DIR=/run/user/{d}", .{u.uid});
    envp[n + 5] = "PATH=/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin";
    n += 6;
    if (locked) {
        envp[n] = "ZIGOS_LOCKED=1";
        n += 1;
    }

    // Per-user runtime dir (Wayland socket, D-Bus, PipeWire live here).
    var rb: [64]u8 = undefined;
    _ = linux.mkdir("/run/user", 0o755);
    const rdir = sys.zfmt(&rb, "/run/user/{d}", .{u.uid});
    _ = linux.mkdir(rdir, 0o700);
    _ = sys.lchown(rdir, u.uid, u.gid);
    _ = linux.chmod(rdir, 0o700);

    if (user != null) {
        var groups: [32]u32 = undefined;
        const ng = acct.groupsOf("", u.name, u.gid, &groups);
        if (!sys.ok(linux.setgroups(ng, &groups)) or
            !sys.ok(linux.setresgid(u.gid, u.gid, u.gid)) or
            !sys.ok(linux.setresuid(u.uid, u.uid, u.uid)))
        {
            sys.err("zlogin-session: cannot switch to the account\n");
            linux.exit(1);
        }
    }
    var hb: [256]u8 = undefined;
    if (!sys.ok(linux.chdir(sys.z(&hb, u.home)))) _ = linux.chdir("/");

    var av: [64:null]?[*:0]const u8 = [_:null]?[*:0]const u8{null} ** 64;
    for (a, 0..) |x, i| {
        if (i >= 63) break;
        av[i] = x;
    }
    _ = linux.execve(a[0], &av, &envp);
    sys.eprint("zlogin-session: cannot run {s}\n", .{std.mem.span(a[0])});
    linux.exit(127);
}
