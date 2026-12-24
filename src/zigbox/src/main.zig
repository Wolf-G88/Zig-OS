//! zigbox: one static binary that is PID 1 (`init`), the shell (`sh`), and the
//! everyday tools (`ls`, `cat`, `ps`, ...), picked by the name it was started as.
const std = @import("std");
const sys = @import("sys.zig");
const init = @import("init.zig");
const sh = @import("sh.zig");

pub fn main() u8 {
    const argv = std.os.argv;
    const name = std.fs.path.basename(std.mem.span(argv[0]));

    if (std.mem.eql(u8, name, "init") or sys.linux.getpid() == 1) init.run();
    if (std.mem.eql(u8, name, "sh") and argv.len >= 2) handOffToBash(argv);
    if (std.mem.eql(u8, name, "sh") or std.mem.eql(u8, name, "-sh") or std.mem.eql(u8, name, "zsh")) return sh.main(argv);

    // `zigbox ls /` or a symlink named `ls`.
    if (std.mem.eql(u8, name, "zigbox")) {
        if (argv.len < 2) {
            sys.out("zigbox: init, sh, and these tools:\n");
            sh.listApplets();
            return 0;
        }
        const sub = std.mem.span(argv[1]);
        if (std.mem.eql(u8, sub, "sh")) return sh.main(argv[1..]);
        return sh.runApplet(argv[1..]) orelse notFound(argv[1]);
    }
    return sh.runApplet(argv) orelse notFound(argv[0]);
}

/// Scripts and `sh -c` from other programs (app installers, launchers) expect a full POSIX
/// shell, so once /usr is there `sh FILE` / `sh -c ...` run in bash (as sh, POSIX mode).
/// Boot scripts are started as `zigbox sh FILE` and the interactive prompt stays zigbox's.
fn handOffToBash(argv: [][*:0]u8) void {
    const bash = "/usr/bin/bash";
    if (sys.linux.access(bash, 1) != 0) return; // X_OK
    var args: [64:null]?[*:0]const u8 = .{null} ** 64;
    if (argv.len >= args.len) return;
    args[0] = "sh";
    for (argv[1..], 1..) |a, i| args[i] = a;
    _ = sys.linux.execve(bash, &args, @ptrCast(std.os.environ.ptr));
}

fn notFound(n: [*:0]const u8) u8 {
    sys.eprint("zigbox: unknown tool '{s}'\n", .{std.mem.span(n)});
    return 127;
}
