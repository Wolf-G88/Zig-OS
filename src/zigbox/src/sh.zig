//! The Zig OS shell plus the built-in tools.
//!
//! Supports: pipes `a | b`, redirects `> >> <`, `;` `&&` `||`, background `&`,
//! 'single' and "double" quotes, backslash escapes, `$VAR`, `${VAR}`, `$?`, `~`,
//! comments, `sh -c "cmds"` and `sh script`.
const std = @import("std");
const sys = @import("sys.zig");
const linux = sys.linux;
const Allocator = std.mem.Allocator;

const gpa = std.heap.page_allocator;

// ------------------------------------------------------------------ environment

var env: [256]?[*:0]const u8 = [_]?[*:0]const u8{null} ** 256;
var env_len: usize = 0;
var last_status: u8 = 0;

fn envInit() void {
    for (std.os.environ) |e| {
        if (env_len >= env.len - 1) break;
        env[env_len] = e;
        env_len += 1;
    }
}

fn envIndex(name: []const u8) ?usize {
    for (env[0..env_len], 0..) |e, i| {
        const s = std.mem.span(e.?);
        if (s.len > name.len and s[name.len] == '=' and std.mem.startsWith(u8, s, name)) return i;
    }
    return null;
}

pub fn getenv(name: []const u8) ?[]const u8 {
    const i = envIndex(name) orelse return null;
    return std.mem.span(env[i].?)[name.len + 1 ..];
}

fn setenv(name: []const u8, value: []const u8) void {
    const s = std.fmt.allocPrintSentinel(gpa, "{s}={s}", .{ name, value }, 0) catch return;
    if (envIndex(name)) |i| {
        env[i] = s.ptr;
    } else if (env_len < env.len - 1) {
        env[env_len] = s.ptr;
        env_len += 1;
    }
}

fn unsetenv(name: []const u8) void {
    const i = envIndex(name) orelse return;
    env_len -= 1;
    env[i] = env[env_len];
    env[env_len] = null;
}

fn envp() [*:null]const ?[*:0]const u8 {
    return @ptrCast(&env);
}

// ------------------------------------------------------------------ lexer

const Kind = enum { word, pipe, and_, or_, semi, amp, gt, gtgt, lt, dup };
// .gt/.gtgt carry the source fd in `fd`; .dup is `N>&M` (fd -> target).
const Token = struct { kind: Kind, text: [:0]const u8 = "", fd: u8 = 1, target: u8 = 1 };

const max_tokens = 256;

fn isSpace(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\n' or c == '\r';
}
fn isOp(c: u8) bool {
    return c == '|' or c == '&' or c == ';' or c == '>' or c == '<';
}
fn isNameChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

fn expandVar(a: Allocator, w: *std.ArrayList(u8), line: []const u8, i: *usize) !void {
    // line[i.*] == '$'
    var j = i.* + 1;
    if (j < line.len and line[j] == '?') {
        var b: [4]u8 = undefined;
        try w.appendSlice(a, std.fmt.bufPrint(&b, "{d}", .{last_status}) catch "0");
        i.* = j + 1;
        return;
    }
    var name: []const u8 = undefined;
    if (j < line.len and line[j] == '{') {
        const end = std.mem.indexOfScalarPos(u8, line, j, '}') orelse line.len;
        name = line[j + 1 .. end];
        i.* = @min(end + 1, line.len);
    } else {
        while (j < line.len and isNameChar(line[j])) j += 1;
        name = line[i.* + 1 .. j];
        if (name.len == 0) {
            try w.append(a, '$');
            i.* += 1;
            return;
        }
        i.* = j;
    }
    if (getenv(name)) |v| try w.appendSlice(a, v);
}

fn tokenize(a: Allocator, line: []const u8, toks: []Token) !usize {
    var n: usize = 0;
    var i: usize = 0;
    while (true) {
        while (i < line.len and isSpace(line[i])) i += 1;
        if (i >= line.len or line[i] == '#') break;
        if (n >= toks.len) return error.TooManyTokens;

        const c = line[i];
        // N>file, N>>file, N>&M, >&M
        var rfd: ?u8 = null;
        if (c >= '0' and c <= '9' and i + 1 < line.len and line[i + 1] == '>') {
            rfd = c - '0';
            i += 1;
        }
        if (line[i] == '>' and i + 2 < line.len and line[i + 1] == '&' and line[i + 2] >= '0' and line[i + 2] <= '9') {
            toks[n] = .{ .kind = .dup, .fd = rfd orelse 1, .target = line[i + 2] - '0' };
            i += 3;
            n += 1;
            continue;
        }
        if (rfd) |f| {
            const two = i + 1 < line.len and line[i + 1] == '>';
            toks[n] = .{ .kind = if (two) .gtgt else .gt, .fd = f };
            i += if (two) 2 else 1;
            n += 1;
            continue;
        }
        if (isOp(c)) {
            const two = i + 1 < line.len and line[i + 1] == c;
            toks[n] = .{ .kind = switch (c) {
                '|' => if (two) .or_ else .pipe,
                '&' => if (two) .and_ else .amp,
                '>' => if (two) .gtgt else .gt,
                '<' => .lt,
                else => .semi,
            } };
            i += if (two and c != ';' and c != '<') 2 else 1;
            n += 1;
            continue;
        }

        var w: std.ArrayList(u8) = .empty;
        if (c == '~' and (i + 1 == line.len or line[i + 1] == '/' or isSpace(line[i + 1]))) {
            try w.appendSlice(a, getenv("HOME") orelse "/");
            i += 1;
        }
        while (i < line.len and !isSpace(line[i]) and !isOp(line[i])) {
            const ch = line[i];
            switch (ch) {
                '\'' => {
                    const end = std.mem.indexOfScalarPos(u8, line, i + 1, '\'') orelse return error.UnclosedQuote;
                    try w.appendSlice(a, line[i + 1 .. end]);
                    i = end + 1;
                },
                '"' => {
                    i += 1;
                    while (i < line.len and line[i] != '"') {
                        if (line[i] == '\\' and i + 1 < line.len and (line[i + 1] == '"' or line[i + 1] == '\\' or line[i + 1] == '$')) {
                            try w.append(a, line[i + 1]);
                            i += 2;
                        } else if (line[i] == '$') {
                            try expandVar(a, &w, line, &i);
                        } else {
                            try w.append(a, line[i]);
                            i += 1;
                        }
                    }
                    if (i >= line.len) return error.UnclosedQuote;
                    i += 1;
                },
                '\\' => {
                    if (i + 1 < line.len) try w.append(a, line[i + 1]);
                    i += 2;
                },
                '$' => try expandVar(a, &w, line, &i),
                else => {
                    try w.append(a, ch);
                    i += 1;
                },
            }
        }
        try w.append(a, 0);
        toks[n] = .{ .kind = .word, .text = w.items[0 .. w.items.len - 1 :0] };
        n += 1;
    }
    return n;
}

// ------------------------------------------------------------------ parser

const max_args = 64;
const max_cmds = 16;

const Cmd = struct {
    args: [max_args][*:0]const u8 = undefined,
    argc: usize = 0,
    in: ?[*:0]const u8 = null,
    out: ?[*:0]const u8 = null,
    err: ?[*:0]const u8 = null,
    err_append: bool = false,
    /// fd duplications in order: (fd, target)
    dups: [4][2]u8 = undefined,
    ndups: usize = 0,
    append: bool = false,

    fn argv(self: *const Cmd) []const [*:0]const u8 {
        return self.args[0..self.argc];
    }
};

const Pipeline = struct {
    cmds: [max_cmds]Cmd = undefined,
    n: usize = 0,
    background: bool = false,
};

/// Parse one pipeline starting at toks[i.*]. Stops at ; && || or the end.
fn parsePipeline(toks: []const Token, i: *usize, p: *Pipeline) !void {
    p.* = .{};
    p.cmds[0] = .{};
    p.n = 1;
    while (i.* < toks.len) : (i.* += 1) {
        const t = toks[i.*];
        const cmd = &p.cmds[p.n - 1];
        switch (t.kind) {
            .word => {
                if (cmd.argc >= max_args) return error.TooManyArgs;
                cmd.args[cmd.argc] = t.text.ptr;
                cmd.argc += 1;
            },
            .dup => {
                if (cmd.ndups < cmd.dups.len) {
                    cmd.dups[cmd.ndups] = .{ t.fd, t.target };
                    cmd.ndups += 1;
                }
            },
            .gt, .gtgt, .lt => {
                i.* += 1;
                if (i.* >= toks.len or toks[i.*].kind != .word) return error.MissingFileName;
                const f = toks[i.*].text.ptr;
                if (t.kind == .lt) cmd.in = f else if (t.fd == 2) {
                    cmd.err = f;
                    cmd.err_append = t.kind == .gtgt;
                } else {
                    cmd.out = f;
                    cmd.append = t.kind == .gtgt;
                }
            },
            .pipe => {
                if (cmd.argc == 0) return error.EmptyCommand;
                if (p.n >= max_cmds) return error.PipelineTooLong;
                p.cmds[p.n] = .{};
                p.n += 1;
            },
            .amp => {
                p.background = true;
                i.* += 1;
                return;
            },
            .semi, .and_, .or_ => return,
        }
    }
}

// ------------------------------------------------------------------ execution

fn onSigint(_: i32) callconv(.c) void {}

fn setSigint(handler: ?linux.Sigaction.handler_fn) void {
    const act = linux.Sigaction{ .handler = .{ .handler = handler }, .mask = linux.sigemptyset(), .flags = 0 };
    _ = linux.sigaction(linux.SIG.INT, &act, null);
    _ = linux.sigaction(linux.SIG.QUIT, &act, null);
}

/// Commands that change the shell itself, so they never run in a child.
fn shellBuiltin(args: []const [*:0]const u8) ?u8 {
    const name = std.mem.span(args[0]);
    if (std.mem.eql(u8, name, "cd")) {
        const dir: [*:0]const u8 = if (args.len > 1) args[1] else blk: {
            var b: [512]u8 = undefined;
            break :blk sys.z(&b, getenv("HOME") orelse "/");
        };
        const rc = linux.chdir(dir);
        if (!sys.ok(rc)) {
            sys.eprint("cd: {s}: {s}\n", .{ std.mem.span(dir), @tagName(sys.errno(rc)) });
            return 1;
        }
        var b: [1024]u8 = undefined;
        const n = linux.getcwd(&b, b.len);
        if (sys.ok(n)) setenv("PWD", std.mem.sliceTo(&b, 0));
        return 0;
    }
    if (std.mem.eql(u8, name, "export")) {
        for (args[1..]) |a| {
            const s = std.mem.span(a);
            if (std.mem.indexOfScalar(u8, s, '=')) |eq| setenv(s[0..eq], s[eq + 1 ..]);
        }
        return 0;
    }
    if (std.mem.eql(u8, name, "unset")) {
        for (args[1..]) |a| unsetenv(std.mem.span(a));
        return 0;
    }
    if (std.mem.eql(u8, name, "exit")) {
        const code: u8 = if (args.len > 1) std.fmt.parseInt(u8, std.mem.span(args[1]), 10) catch 1 else last_status;
        linux.exit(code);
    }
    // NAME=value COMMAND runs COMMAND with that variable set
    if (args.len > 1 and isAssign(name)) return envRun(args);
    // NAME=value on its own sets a variable.
    if (args.len == 1) if (std.mem.indexOfScalar(u8, name, '=')) |eq| if (eq > 0) {
        setenv(name[0..eq], name[eq + 1 ..]);
        return 0;
    };
    return null;
}

fn execExternal(args: []const [*:0]const u8) noreturn {
    var argv: [max_args + 1:null]?[*:0]const u8 = undefined;
    for (args, 0..) |a, k| argv[k] = a;
    argv[args.len] = null;
    const name = std.mem.span(args[0]);

    if (std.mem.indexOfScalar(u8, name, '/') != null) {
        const rc = linux.execve(args[0], &argv, envp());
        sys.eprint("sh: {s}: {s}\n", .{ name, @tagName(sys.errno(rc)) });
        linux.exit(126);
    }
    var it = std.mem.tokenizeScalar(u8, getenv("PATH") orelse "/bin", ':');
    var buf: [512]u8 = undefined;
    while (it.next()) |dir| {
        const full = std.fmt.bufPrintZ(&buf, "{s}/{s}", .{ dir, name }) catch continue;
        _ = linux.execve(full.ptr, &argv, envp());
    }
    sys.eprint("sh: {s}: not found\n", .{name});
    linux.exit(127);
}

fn redirect(cmd: *const Cmd) bool {
    if (cmd.in) |f| {
        const fd = sys.open(f, .{ .ACCMODE = .RDONLY }, 0) orelse {
            sys.eprint("sh: cannot open {s}\n", .{std.mem.span(f)});
            return false;
        };
        _ = linux.dup2(fd, 0);
        _ = linux.close(fd);
    }
    if (cmd.out) |f| {
        const fd = sys.open(f, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = !cmd.append, .APPEND = cmd.append }, 0o644) orelse {
            sys.eprint("sh: cannot write {s}\n", .{std.mem.span(f)});
            return false;
        };
        _ = linux.dup2(fd, 1);
        _ = linux.close(fd);
    }
    if (cmd.err) |f| {
        const fd = sys.open(f, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = !cmd.err_append, .APPEND = cmd.err_append }, 0o644) orelse {
            sys.eprint("sh: cannot write {s}\n", .{std.mem.span(f)});
            return false;
        };
        _ = linux.dup2(fd, 2);
        _ = linux.close(fd);
    }
    for (cmd.dups[0..cmd.ndups]) |d| _ = linux.dup2(d[1], d[0]);
    return true;
}

fn statusOf(st: u32) u8 {
    if (linux.W.IFEXITED(st)) return linux.W.EXITSTATUS(st);
    if (linux.W.IFSIGNALED(st)) {
        const sig = linux.W.TERMSIG(st);
        if (sig == linux.SIG.INT) sys.out("\n");
        return @truncate(128 + sig);
    }
    return 1;
}

fn waitPid(pid: linux.pid_t) u8 {
    while (true) {
        var st: u32 = 0;
        const rc = linux.wait4(pid, &st, 0, null);
        if (sys.ok(rc)) return statusOf(st);
        if (sys.errno(rc) != .INTR) return 1;
    }
}

fn reapBackground() void {
    while (true) {
        var st: u32 = 0;
        const rc = linux.wait4(-1, &st, linux.W.NOHANG, null);
        if (!sys.ok(rc) or rc == 0) return;
        sys.print("[{d}] done ({d})\n", .{ rc, statusOf(st) });
    }
}

fn runPipeline(p: *Pipeline) u8 {
    const first = p.cmds[0].argv();
    if (first.len == 0) return 0;
    if (p.n == 1 and !p.background) {
        if (shellBuiltin(first)) |rc| return rc;
        // A lone tool with no redirects runs right here: no fork needed.
        if (p.cmds[0].in == null and p.cmds[0].out == null and p.cmds[0].err == null and p.cmds[0].ndups == 0) {
            if (runApplet(first)) |rc| return rc;
        }
    }

    var pids: [max_cmds]linux.pid_t = undefined;
    var prev_read: i32 = -1;
    for (p.cmds[0..p.n], 0..) |*cmd, k| {
        var pfd = [2]i32{ -1, -1 };
        if (k + 1 < p.n) _ = linux.pipe2(&pfd, .{ .CLOEXEC = true });
        const rc = linux.fork();
        if (!sys.ok(rc)) {
            sys.err("sh: fork failed\n");
            return 1;
        }
        if (rc == 0) {
            setSigint(linux.SIG.DFL);
            if (prev_read != -1) _ = linux.dup2(prev_read, 0);
            if (pfd[1] != -1) _ = linux.dup2(pfd[1], 1);
            if (!redirect(cmd)) linux.exit(1);
            if (cmd.argc == 0) linux.exit(0);
            // NAME=value COMMAND: set it in this child only
            var av = cmd.argv();
            while (av.len > 0 and isAssign(std.mem.span(av[0]))) : (av = av[1..]) {
                const s = std.mem.span(av[0]);
                const eq = std.mem.indexOfScalar(u8, s, '=').?;
                setenv(s[0..eq], s[eq + 1 ..]);
            }
            if (av.len == 0) linux.exit(0);
            if (runApplet(av)) |code| linux.exit(code);
            execExternal(av);
        }
        pids[k] = @intCast(rc);
        if (prev_read != -1) _ = linux.close(prev_read);
        if (pfd[1] != -1) _ = linux.close(pfd[1]);
        prev_read = pfd[0];
    }
    if (p.background) {
        if (interactive) sys.print("[{d}]\n", .{pids[p.n - 1]});
        return 0;
    }
    var status: u8 = 0;
    for (pids[0..p.n]) |pid| status = waitPid(pid);
    return status;
}

var line_mem: [256 * 1024]u8 = undefined;

const Conn = enum { none, semi, and_, or_ };

/// Find the next top-level `;`, `&&` or `||` (outside quotes) at or after `from`.
fn nextSplit(line: []const u8, from: usize) struct { end: usize, next: usize, conn: Conn } {
    var i = from;
    var q: u8 = 0;
    while (i < line.len) : (i += 1) {
        const c = line[i];
        if (q != 0) {
            if (c == q) q = 0 else if (c == '\\' and q == '"') i += 1;
            continue;
        }
        switch (c) {
            '\'', '"' => q = c,
            '\\' => i += 1,
            '#' => if (i == 0 or isSpace(line[i - 1])) return .{ .end = i, .next = line.len, .conn = .none },
            ';' => return .{ .end = i, .next = i + 1, .conn = .semi },
            '&', '|' => if (i + 1 < line.len and line[i + 1] == c)
                return .{ .end = i, .next = i + 2, .conn = if (c == '&') .and_ else .or_ },
            else => {},
        }
    }
    return .{ .end = line.len, .next = line.len, .conn = .none };
}

/// Run one line. Each `a && b` part is expanded only when it runs, so `$?` is current.
pub fn runLine(line: []const u8) void {
    var pos: usize = 0;
    var skip = false;
    while (pos < line.len) {
        const sp = nextSplit(line, pos);
        if (!skip) runSegment(line[pos..sp.end]);
        skip = switch (sp.conn) {
            .and_ => last_status != 0,
            .or_ => last_status == 0,
            else => false,
        };
        pos = sp.next;
    }
}

fn runSegment(seg: []const u8) void {
    var fba = std.heap.FixedBufferAllocator.init(&line_mem);
    const a = fba.allocator();
    var toks: [max_tokens]Token = undefined;
    const n = tokenize(a, seg, &toks) catch |e| {
        sys.eprint("sh: {s}\n", .{@errorName(e)});
        last_status = 2;
        return;
    };
    if (n == 0) return;
    var i: usize = 0;
    var p: Pipeline = undefined;
    parsePipeline(toks[0..n], &i, &p) catch |e| {
        sys.eprint("sh: syntax error: {s}\n", .{@errorName(e)});
        last_status = 2;
        return;
    };
    last_status = runPipeline(&p);
}

fn runScript(path: [*:0]const u8) u8 {
    const data = sys.readFile(path, &script_buf) orelse {
        sys.eprint("sh: cannot read {s}\n", .{std.mem.span(path)});
        return 127;
    };
    var it = std.mem.splitScalar(u8, data, '\n');
    while (it.next()) |l| runLine(l);
    return last_status;
}
var script_buf: [64 * 1024]u8 = undefined;

fn prompt() usize {
    var b: [1024]u8 = undefined;
    const rc = linux.getcwd(&b, b.len);
    var cwd: []const u8 = if (sys.ok(rc)) std.mem.sliceTo(&b, 0) else "?";
    var short: [1024]u8 = undefined;
    if (getenv("HOME")) |home| if (home.len > 1 and std.mem.startsWith(u8, cwd, home)) {
        cwd = std.fmt.bufPrint(&short, "~{s}", .{cwd[home.len..]}) catch cwd;
    };
    sys.print("\x1b[1;36mzigos\x1b[0m:\x1b[1;34m{s}\x1b[0m# ", .{cwd});
    return 6 + (std.unicode.utf8CountCodepoints(cwd) catch cwd.len) + 2;
}

var interactive = false;

pub fn main(argv: [][*:0]u8) u8 {
    envInit();
    if (getenv("PATH") == null) setenv("PATH", "/bin:/sbin:/usr/bin:/usr/sbin");
    // sh [-e|-x|...] -c [--] 'command'  (other programs call us this way)
    var ai: usize = 1;
    while (ai < argv.len and argv[ai][0] == '-' and !std.mem.eql(u8, std.mem.span(argv[ai]), "-c") and !std.mem.eql(u8, std.mem.span(argv[ai]), "--")) ai += 1;
    if (ai < argv.len and std.mem.eql(u8, std.mem.span(argv[ai]), "-c")) {
        ai += 1;
        if (ai < argv.len and std.mem.eql(u8, std.mem.span(argv[ai]), "--")) ai += 1;
        if (ai < argv.len) runLine(std.mem.span(argv[ai]));
        return last_status;
    }
    if (argv.len >= 2) return runScript(argv[1]);

    setSigint(&onSigint);
    interactive = true;
    var buf: [4096]u8 = undefined;
    while (true) {
        reapBackground();
        var len: usize = 0;
        switch (lineedit.readLine(&buf, &len, getenv("HOME"), &prompt)) {
            .eof => {
                sys.out("\n");
                return last_status;
            },
            .cancel => continue,
            .line => {},
        }
        runLine(buf[0..len]);
    }
}

// ------------------------------------------------------------------ tools

const Applet = struct { name: []const u8, f: *const fn ([]const [*:0]const u8) u8, help: []const u8 };
const tools = @import("tools.zig");
const hw = @import("hw.zig");
const net = @import("net.zig");
const media = @import("media.zig");
const mod = @import("mod.zig");
const lineedit = @import("lineedit.zig");
const text = @import("text.zig");
const applets = [_]Applet{
    .{ .name = "basename", .f = text.basename, .help = "file name part of a path" },
    .{ .name = "chmod", .f = text.chmod, .help = "change permissions: chmod [-R] 755|+x FILE" },
    .{ .name = "cut", .f = text.cut, .help = "pick columns: cut -d: -f1,3 | -c1-5" },
    .{ .name = "dirname", .f = text.dirname, .help = "folder part of a path" },
    .{ .name = "grep", .f = text.grep, .help = "find lines: grep [-ivcqnlEFxwo] PATTERN [FILE]" },
    .{ .name = "head", .f = text.head, .help = "first lines: head [-n N] [FILE]" },
    .{ .name = "ln", .f = text.ln, .help = "make a link: ln [-sf] TARGET LINK" },
    .{ .name = "printf", .f = text.printf, .help = "formatted print: printf FORMAT ARGS" },
    .{ .name = "sort", .f = text.sort, .help = "sort lines (-r -n -u -f -k N -t C)" },
    .{ .name = "tail", .f = text.tail, .help = "last lines: tail [-n N|+N] [FILE]" },
    .{ .name = "tee", .f = text.tee, .help = "copy input to files and the screen (-a)" },
    .{ .name = "test", .f = text.testTool, .help = "check files/strings: test -f FILE, [ A = B ]" },
    .{ .name = "[", .f = text.testTool, .help = "same as test, ends with ]" },
    .{ .name = "tr", .f = text.tr, .help = "translate/delete chars: tr a-z A-Z, tr -d SET" },
    .{ .name = "uniq", .f = text.uniq, .help = "drop repeated lines (-c -d -u)" },
    .{ .name = "wc", .f = text.wc, .help = "count lines/words/bytes (-l -w -c)" },
    .{ .name = "cat", .f = tools.cat, .help = "print files" },
    .{ .name = "clear", .f = tools.clear, .help = "clear the screen" },
    .{ .name = "cp", .f = tools.cp, .help = "copy a file: cp SRC DST" },
    .{ .name = "dhcp", .f = net.dhcp, .help = "get an address: dhcp IFACE" },
    .{ .name = "dmesg", .f = tools.dmesg, .help = "kernel log" },
    .{ .name = "echo", .f = tools.echo, .help = "print text" },
    .{ .name = "env", .f = envTool, .help = "show environment" },
    .{ .name = "false", .f = tools.falseTool, .help = "fail" },
    .{ .name = "free", .f = tools.free, .help = "memory use" },
    .{ .name = "help", .f = help, .help = "this list" },
    .{ .name = "hostname", .f = tools.hostname, .help = "show or set the machine name" },
    .{ .name = "ifconfig", .f = net.ifconfig, .help = "network interfaces and addresses" },
    .{ .name = "ifup", .f = net.ifup, .help = "bring an interface up" },
    .{ .name = "kill", .f = tools.kill, .help = "kill [-SIG] PID" },
    .{ .name = "lspci", .f = hw.lspci, .help = "list PCI devices and drivers" },
    .{ .name = "lsusb", .f = hw.lsusb, .help = "list USB devices" },
    .{ .name = "ls", .f = tools.ls, .help = "list files (-a all, -l long)" },
    .{ .name = "coldplug", .f = mod.coldplug, .help = "load drivers for the hardware found" },
    .{ .name = "lsmod", .f = mod.lsmod, .help = "list loaded drivers" },
    .{ .name = "modprobe", .f = mod.modprobe, .help = "load a driver: modprobe NAME" },
    .{ .name = "rmmod", .f = mod.rmmod, .help = "unload a driver: rmmod NAME" },
    .{ .name = "netwatch", .f = net.netwatch, .help = "auto-connect cables and phone tethering" },
    .{ .name = "mkdir", .f = tools.mkdir, .help = "make directories (-p)" },
    .{ .name = "mount", .f = tools.mount, .help = "mount [-t TYPE] DEV DIR, or list mounts" },
    .{ .name = "mv", .f = tools.mv, .help = "rename/move" },
    .{ .name = "poweroff", .f = tools.poweroff, .help = "turn the machine off" },
    .{ .name = "ps", .f = tools.ps, .help = "list processes" },
    .{ .name = "pwd", .f = tools.pwd, .help = "current directory" },
    .{ .name = "reboot", .f = tools.reboot, .help = "restart the machine" },
    .{ .name = "zigos-media", .f = media.main, .help = "mount /usr, Firefox, WebKit from the boot stick" },
    .{ .name = "report", .f = hw.report, .help = "save a hardware report to the USB stick" },
    .{ .name = "rm", .f = tools.rm, .help = "remove files (-r)" },
    .{ .name = "rmdir", .f = tools.rmdir, .help = "remove empty directories" },
    .{ .name = "sleep", .f = tools.sleep, .help = "sleep SECONDS" },
    .{ .name = "sync", .f = tools.syncTool, .help = "flush disks" },
    .{ .name = "touch", .f = tools.touch, .help = "create empty files" },
    .{ .name = "true", .f = tools.trueTool, .help = "succeed" },
    .{ .name = "umount", .f = tools.umount, .help = "unmount DIR" },
    .{ .name = "wifi", .f = net.wifi, .help = "wifi scan | connect NAME [PASSWORD] | status" },
    .{ .name = "uname", .f = tools.uname, .help = "system info (-a)" },
    .{ .name = "uptime", .f = tools.uptime, .help = "time since boot" },
};

pub fn runApplet(args: anytype) ?u8 {
    const a: []const [*:0]const u8 = @ptrCast(args);
    if (a.len == 0) return null;
    const name = std.fs.path.basename(std.mem.span(a[0]));
    for (applets) |ap| if (std.mem.eql(u8, ap.name, name)) return ap.f(a);
    return null;
}

pub fn listApplets() void {
    for (applets) |ap| sys.print("  {s: <10} {s}\n", .{ ap.name, ap.help });
}

fn help(_: []const [*:0]const u8) u8 {
    sys.out("Zig OS shell. Built in: cd, export, unset, exit, NAME=value\nSyntax: a | b, > file, >> file, < file, a ; b, a && b, a || b, cmd &\nTools:\n");
    listApplets();
    return 0;
}

fn envTool(args: []const [*:0]const u8) u8 {
    if (args.len <= 1) {
        for (env[0..env_len]) |e| sys.print("{s}\n", .{std.mem.span(e.?)});
        return 0;
    }
    return envRun(args[1..]);
}

fn isAssign(s: []const u8) bool {
    const eq = std.mem.indexOfScalar(u8, s, '=') orelse return false;
    if (eq == 0) return false;
    for (s[0..eq], 0..) |ch, k| {
        if (!(std.ascii.isAlphabetic(ch) or ch == '_' or (k > 0 and std.ascii.isDigit(ch)))) return false;
    }
    return true;
}

/// `env [-i] [-u NAME] [NAME=value]... [COMMAND ARGS...]` and `NAME=value COMMAND ARGS...`:
/// runs COMMAND in a child with the changed environment (the shell's own stays as it was).
fn envRun(args: []const [*:0]const u8) u8 {
    const pid = linux.fork();
    if (pid == 0) {
        var k: usize = 0;
        while (k < args.len) : (k += 1) {
            const s = std.mem.span(args[k]);
            if (std.mem.eql(u8, s, "-i") or std.mem.eql(u8, s, "-")) {
                env_len = 0;
                env[0] = null;
            } else if (std.mem.eql(u8, s, "-u") and k + 1 < args.len) {
                k += 1;
                unsetenv(std.mem.span(args[k]));
            } else if (isAssign(s)) {
                const eq = std.mem.indexOfScalar(u8, s, '=').?;
                setenv(s[0..eq], s[eq + 1 ..]);
            } else break;
        }
        if (k >= args.len) {
            for (env[0..env_len]) |e| sys.print("{s}\n", .{std.mem.span(e.?)});
            linux.exit(0);
        }
        execExternal(args[k..]);
    }
    if (!sys.ok(pid)) return 1;
    return waitPid(@intCast(pid));
}

