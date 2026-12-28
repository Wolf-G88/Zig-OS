//! zadmin: Zig OS installer and account tools, one static binary picked by name:
//!   zigos-install, zlogin-session, passwd, adduser, deluser, users, autologin,
//!   or `zadmin swapon|hostname-from-file|boot-entry` for boot scripts.
//! Not setuid: the admin parts must be run as root (via `zoo`).
const std = @import("std");
const sys = @import("sys.zig");
const install = @import("install.zig");
const session = @import("session.zig");
const users = @import("users.zig");
const swap = @import("swap.zig");
const bootentry = @import("bootentry.zig");

const Tool = struct { name: []const u8, f: *const fn ([]const [*:0]const u8) u8 };
const tools = [_]Tool{
    .{ .name = "zigos-install", .f = install.main },
    .{ .name = "zlogin-session", .f = session.main },
    .{ .name = "passwd", .f = users.passwd },
    .{ .name = "adduser", .f = users.adduser },
    .{ .name = "useradd", .f = users.adduser },
    .{ .name = "deluser", .f = users.deluser },
    .{ .name = "userdel", .f = users.deluser },
    .{ .name = "users", .f = users.users },
    .{ .name = "autologin", .f = users.autologin },
    .{ .name = "swapon", .f = swap.on },
    .{ .name = "hostname-from-file", .f = users.hostnameFromFile },
    .{ .name = "boot-entry", .f = bootentry.main },
};

pub fn main() u8 {
    const argv: []const [*:0]const u8 = @ptrCast(std.os.argv);
    var name = std.fs.path.basename(std.mem.span(argv[0]));
    var a = argv;
    if (std.mem.eql(u8, name, "zadmin")) {
        if (argv.len < 2) {
            sys.out("zadmin tools:");
            for (tools) |t| sys.print(" {s}", .{t.name});
            sys.out("\n");
            return 1;
        }
        a = argv[1..];
        name = std.mem.span(a[0]);
    }
    for (tools) |t| if (std.mem.eql(u8, t.name, name)) return t.f(a);
    sys.eprint("zadmin: unknown tool '{s}'\n", .{name});
    return 127;
}
