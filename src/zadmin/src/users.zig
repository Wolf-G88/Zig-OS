//! Account tools (run as admin, e.g. `zoo passwd`):
//!   passwd [USER]          set or remove a password (Enter on an empty prompt = no password)
//!   passwd -d [USER]       remove the password (auto-login, zoo asks y/n)
//!   adduser NAME [--admin] new account
//!   deluser NAME [--remove-home]
//!   users                  list accounts
//!   autologin USER         which account the desktop starts as
const std = @import("std");
const sys = @import("sys.zig");
const acct = @import("acct.zig");
const tty = @import("tty.zig");
const linux = sys.linux;

fn needRoot(tool: []const u8) bool {
    if (linux.getuid() == 0) return true;
    sys.eprint("{s}: needs admin rights. Run: zoo {s} ...\n", .{ tool, tool });
    return false;
}

fn callerName(buf: []u8) ?[]const u8 {
    // Under zoo, ZOO_UID says who asked.
    var uid: u32 = linux.getuid();
    for (std.os.environ) |e| {
        const s = std.mem.span(e);
        if (std.mem.startsWith(u8, s, "ZOO_UID=")) uid = std.fmt.parseInt(u32, s[8..], 10) catch uid;
    }
    if (uid == 0) return acct.sessionUser("", buf);
    const u = acct.userByUid("", uid) orelse return null;
    const n = @min(u.name.len, buf.len);
    @memcpy(buf[0..n], u.name[0..n]);
    return buf[0..n];
}

/// Ask for a new password twice. "" = no password. null = gave up.
pub fn askNewPassword(out: []u8) ?[]const u8 {
    var tries: usize = 0;
    while (tries < 3) : (tries += 1) {
        var p1b: [256]u8 = undefined;
        var p2b: [256]u8 = undefined;
        const p1 = tty.readSecret("New password (Enter for none): ", &p1b) orelse return null;
        if (p1.len == 0) return "";
        const p2 = tty.readSecret("Type it again: ", &p2b) orelse return null;
        if (std.mem.eql(u8, p1, p2)) return acct.hashPassword(p1, out);
        sys.out("They did not match.\n");
    }
    return null;
}

pub fn passwd(args: []const [*:0]const u8) u8 {
    if (!needRoot("passwd")) return 1;
    var del = false;
    var from_stdin = false;
    var name: ?[]const u8 = null;
    for (args[1..]) |a| {
        const s = std.mem.span(a);
        if (std.mem.eql(u8, s, "-d")) del = true else if (std.mem.eql(u8, s, "--stdin")) from_stdin = true else name = s;
    }
    var nb: [64]u8 = undefined;
    const who = name orelse callerName(&nb) orelse {
        sys.err("passwd: which account? passwd NAME\n");
        return 1;
    };
    if (acct.userByName("", who) == null) {
        sys.eprint("passwd: no account '{s}'\n", .{who});
        return 1;
    }
    var hb: [128]u8 = undefined;
    var sb: [256]u8 = undefined;
    // --stdin: one line = the new password (the Settings app uses this; empty = no password)
    const hash: []const u8 = if (del) "" else if (from_stdin) blk: {
        const p = tty.readLine(&sb) orelse "";
        break :blk if (p.len == 0) "" else acct.hashPassword(p, &hb);
    } else askNewPassword(&hb) orelse {
        sys.err("passwd: unchanged\n");
        return 1;
    };
    if (!acct.setPassword("", who, hash)) {
        sys.err("passwd: could not write /etc/shadow\n");
        return 1;
    }
    if (hash.len == 0)
        sys.print("passwd: {s} has no password now (starts automatically; admin tasks ask y/n)\n", .{who})
    else
        sys.print("passwd: password for {s} changed\n", .{who});
    return 0;
}

pub fn adduser(args: []const [*:0]const u8) u8 {
    if (!needRoot("adduser")) return 1;
    var admin = false;
    var name: ?[]const u8 = null;
    for (args[1..]) |a| {
        const s = std.mem.span(a);
        if (std.mem.eql(u8, s, "--admin")) admin = true else name = s;
    }
    const n = name orelse {
        sys.err("usage: adduser NAME [--admin]\n");
        return 1;
    };
    var hb: [128]u8 = undefined;
    const hash = askNewPassword(&hb) orelse return 1;
    const u = acct.addUser("", n, "", hash, admin) catch |e| {
        sys.eprint("adduser: {s}\n", .{switch (e) {
            error.BadName => "use lowercase letters, digits, '-' or '_', starting with a letter",
            error.Exists => "that name is taken",
            error.Io => "could not write the account files",
        }});
        return 1;
    };
    sys.print("adduser: created {s} (uid {d}){s}\n", .{ n, u.uid, if (admin) ", admin" else "" });
    return 0;
}

pub fn deluser(args: []const [*:0]const u8) u8 {
    if (!needRoot("deluser")) return 1;
    var rm_home = false;
    var name: ?[]const u8 = null;
    for (args[1..]) |a| {
        const s = std.mem.span(a);
        if (std.mem.eql(u8, s, "--remove-home")) rm_home = true else name = s;
    }
    const n = name orelse {
        sys.err("usage: deluser NAME [--remove-home]\n");
        return 1;
    };
    if (std.mem.eql(u8, n, "root")) {
        sys.err("deluser: not root\n");
        return 1;
    }
    var sb: [64]u8 = undefined;
    if (acct.sessionUser("", &sb)) |s| if (std.mem.eql(u8, s, n)) {
        sys.err("deluser: that account is the one the desktop starts as. Pick another first: autologin NAME\n");
        return 1;
    };
    if (!acct.deleteUser("", n)) {
        sys.eprint("deluser: no account '{s}'\n", .{n});
        return 1;
    }
    if (rm_home) {
        var pb: [128]u8 = undefined;
        _ = sys.run(&.{ "/bin/rm", "-rf", sys.zfmt(&pb, "/home/{s}", .{n}) }, true);
    }
    sys.print("deluser: removed {s}\n", .{n});
    return 0;
}

pub fn users(_: []const [*:0]const u8) u8 {
    var db = acct.Db.load("", "passwd");
    var sb: [64]u8 = undefined;
    const auto = acct.sessionUser("", &sb) orelse "";
    sys.out("name        uid   admin  password  desktop\n");
    for (db.lines.items) |l| {
        const u = acct.userFromLine(l) orelse continue;
        if (u.uid != 0 and u.uid < 1000) continue;
        if (u.uid >= 65534) continue;
        const h: []const u8 = if (linux.getuid() == 0) acct.shadowHash("", u.name) orelse "!" else "?";
        sys.print("{s: <11} {d: <5} {s: <6} {s: <9} {s}\n", .{
            u.name,                                                           u.uid,
            if (u.uid == 0 or acct.isAdmin("", u.name)) "yes" else "no",
            if (h.len == 0) "none" else if (h[0] == '!' or h[0] == '*') "locked" else if (h[0] == '?') "?" else "set",
            if (std.mem.eql(u8, u.name, auto)) "starts automatically" else "",
        });
    }
    _ = &db;
    return 0;
}

pub fn autologin(args: []const [*:0]const u8) u8 {
    if (!needRoot("autologin")) return 1;
    if (args.len < 2) {
        sys.err("usage: autologin NAME\n");
        return 1;
    }
    const n = std.mem.span(args[1]);
    if (acct.userByName("", n) == null) {
        sys.eprint("autologin: no account '{s}'\n", .{n});
        return 1;
    }
    if (!acct.setSessionUser("", n)) return 1;
    sys.print("autologin: the desktop now starts as {s}\n", .{n});
    return 0;
}

/// `zadmin hostname-from-file`: boot script sets the name from /etc/hostname.
pub fn hostnameFromFile(_: []const [*:0]const u8) u8 {
    var b: [128]u8 = undefined;
    const h = std.mem.trim(u8, sys.readFile("/etc/hostname", &b) orelse return 0, " \t\r\n");
    if (h.len == 0) return 0;
    _ = linux.syscall2(.sethostname, @intFromPtr(h.ptr), h.len);
    return 0;
}
