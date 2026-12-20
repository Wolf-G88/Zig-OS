//! Text tools that scripts (and .zpatch install scripts) expect: grep, head, tail, cut,
//! sort, uniq, wc, tr, printf, tee, test/[, plus ln, chmod, basename, dirname.
//! Inputs are read whole into memory (page allocator, no libc).
const std = @import("std");
const sys = @import("sys.zig");
const linux = sys.linux;

const Args = []const [*:0]const u8;
const gpa = std.heap.page_allocator;

fn s(a: [*:0]const u8) []const u8 {
    return std.mem.span(a);
}

/// Whole file (or stdin for "-" / null) into memory.
fn slurp(path: ?[*:0]const u8) ?[]u8 {
    var fd: i32 = 0;
    if (path) |p| {
        if (!std.mem.eql(u8, s(p), "-")) {
            fd = sys.open(p, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0) orelse return null;
        }
    }
    defer if (fd != 0) {
        _ = linux.close(fd);
    };
    var list: std.ArrayList(u8) = .empty;
    var b: [32 * 1024]u8 = undefined;
    while (true) {
        const rc = linux.read(fd, &b, b.len);
        switch (sys.errno(rc)) {
            .SUCCESS => {
                if (rc == 0) break;
                list.appendSlice(gpa, b[0..rc]) catch return null;
            },
            .INTR => continue,
            else => return null,
        }
    }
    return list.items;
}

fn cantRead(tool: []const u8, p: [*:0]const u8) void {
    sys.eprint("{s}: cannot read {s}\n", .{ tool, s(p) });
}

/// Line iterator that keeps the last line even without a trailing newline.
const Lines = struct {
    data: []const u8,
    pos: usize = 0,
    fn next(self: *Lines) ?[]const u8 {
        if (self.pos >= self.data.len) return null;
        const rest = self.data[self.pos..];
        if (std.mem.indexOfScalar(u8, rest, '\n')) |i| {
            self.pos += i + 1;
            return rest[0..i];
        }
        self.pos = self.data.len;
        return rest;
    }
};

const Out = struct {
    buf: [16384]u8 = undefined,
    n: usize = 0,
    fn put(self: *Out, t: []const u8) void {
        if (self.n + t.len > self.buf.len) self.flush();
        if (t.len > self.buf.len) return sys.out(t);
        @memcpy(self.buf[self.n..][0..t.len], t);
        self.n += t.len;
    }
    fn line(self: *Out, t: []const u8) void {
        self.put(t);
        self.put("\n");
    }
    fn print(self: *Out, comptime fmt: []const u8, a: anytype) void {
        var b: [512]u8 = undefined;
        self.put(std.fmt.bufPrint(&b, fmt, a) catch return);
    }
    fn flush(self: *Out) void {
        sys.out(self.buf[0..self.n]);
        self.n = 0;
    }
};

fn parseNum(t: []const u8) ?i64 {
    return std.fmt.parseInt(i64, std.mem.trim(u8, t, " \t\n"), 10) catch null;
}

// ------------------------------------------------------------------ regex
// Small backtracking matcher: literals, ., [set], [^set], * + ?, ^ $, \ escapes,
// and | alternatives (whole pattern). Basic grep treats + ? | as literals unless escaped.

const Re = struct {
    alts: [16][]const u8 = undefined,
    n: usize = 0,
    icase: bool = false,
    extended: bool = false,
};

fn compile(pat: []const u8, extended: bool, icase: bool) Re {
    var r = Re{ .icase = icase, .extended = extended };
    var start: usize = 0;
    var i: usize = 0;
    var in_set = false;
    while (i < pat.len) : (i += 1) {
        const ch = pat[i];
        if (in_set) {
            if (ch == ']') in_set = false;
            continue;
        }
        if (ch == '[') {
            in_set = true;
            if (i + 1 < pat.len and pat[i + 1] == ']') i += 1;
            continue;
        }
        if (ch == '\\' and i + 1 < pat.len) {
            if (!extended and pat[i + 1] == '|' and r.n < 15) {
                r.alts[r.n] = pat[start..i];
                r.n += 1;
                start = i + 2;
            }
            i += 1;
            continue;
        }
        if (extended and ch == '|' and r.n < 15) {
            r.alts[r.n] = pat[start..i];
            r.n += 1;
            start = i + 1;
        }
    }
    r.alts[r.n] = pat[start..];
    r.n += 1;
    return r;
}

fn lower(c: u8) u8 {
    return std.ascii.toLower(c);
}

/// One pattern atom starting at p[0]: returns its length in the pattern.
fn atomLen(p: []const u8) usize {
    if (p[0] == '\\' and p.len > 1) return 2;
    if (p[0] == '[') {
        var i: usize = 1;
        if (i < p.len and p[i] == '^') i += 1;
        if (i < p.len and p[i] == ']') i += 1;
        while (i < p.len and p[i] != ']') : (i += 1) {}
        return @min(i + 1, p.len);
    }
    return 1;
}

fn classMatch(name: []const u8, c: u8) bool {
    if (std.mem.eql(u8, name, "alpha")) return std.ascii.isAlphabetic(c);
    if (std.mem.eql(u8, name, "digit")) return std.ascii.isDigit(c);
    if (std.mem.eql(u8, name, "alnum")) return std.ascii.isAlphanumeric(c);
    if (std.mem.eql(u8, name, "space")) return std.ascii.isWhitespace(c);
    if (std.mem.eql(u8, name, "upper")) return std.ascii.isUpper(c);
    if (std.mem.eql(u8, name, "lower")) return std.ascii.isLower(c);
    if (std.mem.eql(u8, name, "xdigit")) return std.ascii.isHex(c);
    if (std.mem.eql(u8, name, "punct")) return std.ascii.isPrint(c) and !std.ascii.isAlphanumeric(c) and c != ' ';
    return false;
}

fn atomMatch(a: []const u8, c: u8, ic: bool) bool {
    const cc = if (ic) lower(c) else c;
    if (a[0] == '.' and a.len == 1) return c != '\n';
    if (a[0] == '\\' and a.len == 2) {
        return switch (a[1]) {
            'd' => std.ascii.isDigit(c),
            's' => std.ascii.isWhitespace(c),
            'w' => std.ascii.isAlphanumeric(c) or c == '_',
            't' => c == '\t',
            else => cc == (if (ic) lower(a[1]) else a[1]),
        };
    }
    if (a[0] == '[' and a.len >= 2) {
        var i: usize = 1;
        var neg = false;
        if (a[i] == '^') {
            neg = true;
            i += 1;
        }
        const end = a.len - 1; // index of ']'
        var hit = false;
        var first = true;
        while (i < end) {
            if (a[i] == '[' and i + 1 < end and a[i + 1] == ':') {
                if (std.mem.indexOfPos(u8, a, i + 2, ":]")) |e| {
                    if (classMatch(a[i + 2 .. e], c)) hit = true;
                    i = e + 2;
                    first = false;
                    continue;
                }
            }
            if (!first or a[i] != ']') {}
            first = false;
            if (i + 2 < end and a[i + 1] == '-') {
                const lo = if (ic) lower(a[i]) else a[i];
                const hi = if (ic) lower(a[i + 2]) else a[i + 2];
                if (cc >= lo and cc <= hi) hit = true;
                if (ic and c >= a[i] and c <= a[i + 2]) hit = true;
                i += 3;
            } else {
                if (cc == (if (ic) lower(a[i]) else a[i])) hit = true;
                i += 1;
            }
        }
        return hit != neg;
    }
    return cc == (if (ic) lower(a[0]) else a[0]);
}

fn matchHere(p: []const u8, t: []const u8, re: *const Re, end_out: *usize, pos: usize) bool {
    if (p.len == 0) {
        end_out.* = pos;
        return true;
    }
    if (p[0] == '$' and p.len == 1) {
        if (pos == t.len) {
            end_out.* = pos;
            return true;
        }
        return false;
    }
    const al = atomLen(p);
    const atom = p[0..al];
    var q: u8 = 0;
    var qlen: usize = 0;
    if (al < p.len) {
        const nx = p[al];
        if (nx == '*') {
            q = '*';
            qlen = 1;
        } else if (re.extended and (nx == '+' or nx == '?')) {
            q = nx;
            qlen = 1;
        } else if (!re.extended and nx == '\\' and al + 1 < p.len and (p[al + 1] == '+' or p[al + 1] == '?')) {
            q = p[al + 1];
            qlen = 2;
        }
    }
    const rest = p[al + qlen ..];
    switch (q) {
        '*', '+' => {
            var k = pos;
            while (k < t.len and atomMatch(atom, t[k], re.icase)) k += 1;
            const min = if (q == '+') pos + 1 else pos;
            while (true) {
                if (k >= min and matchHere(rest, t, re, end_out, k)) return true;
                if (k == pos or k == 0) break;
                k -= 1;
                if (k < min) break;
            }
            return false;
        },
        '?' => {
            if (pos < t.len and atomMatch(atom, t[pos], re.icase) and matchHere(rest, t, re, end_out, pos + 1)) return true;
            return matchHere(rest, t, re, end_out, pos);
        },
        else => {
            if (pos < t.len and atomMatch(atom, t[pos], re.icase)) return matchHere(rest, t, re, end_out, pos + 1);
            return false;
        },
    }
}

/// First match in `t`: start/end, or null.
fn search(re: *const Re, t: []const u8) ?[2]usize {
    var best: ?[2]usize = null;
    for (re.alts[0..re.n]) |alt| {
        var p = alt;
        // grouping parens are accepted and ignored: (a|b) only works as a whole-pattern choice
        if (p.len > 0 and p[0] == '^') {
            var e: usize = 0;
            if (matchHere(p[1..], t, re, &e, 0)) {
                if (best == null or best.?[0] > 0) best = .{ 0, e };
            }
            continue;
        }
        var i: usize = 0;
        while (i <= t.len) : (i += 1) {
            if (best != null and best.?[0] <= i) break;
            var e: usize = 0;
            if (matchHere(p, t, re, &e, i)) {
                best = .{ i, e };
                break;
            }
        }
        p = alt;
    }
    return best;
}

fn fixedSearch(pats: []const []const u8, t: []const u8, ic: bool) ?[2]usize {
    for (pats) |p| {
        const i = if (ic) std.ascii.indexOfIgnoreCase(t, p) else std.mem.indexOf(u8, t, p);
        if (i) |k| return .{ k, k + p.len };
    }
    return null;
}

pub fn grep(args: Args) u8 {
    var ic = false;
    var inv = false;
    var count = false;
    var quiet = false;
    var num = false;
    var names_only = false;
    var ext = false;
    var fixed = false;
    var whole_line = false;
    var word = false;
    var only = false;
    var with_name: ?bool = null;
    var pats: [16][]const u8 = undefined;
    var np: usize = 0;
    var files: [64][*:0]const u8 = undefined;
    var nf: usize = 0;
    var i: usize = 1;
    var opts_done = false;
    while (i < args.len) : (i += 1) {
        const a = s(args[i]);
        if (!opts_done and std.mem.eql(u8, a, "--")) {
            opts_done = true;
        } else if (!opts_done and a.len > 1 and a[0] == '-') {
            var k: usize = 1;
            while (k < a.len) : (k += 1) switch (a[k]) {
                'i' => ic = true,
                'v' => inv = true,
                'c' => count = true,
                'q', 's' => quiet = quiet or a[k] == 'q',
                'n' => num = true,
                'l' => names_only = true,
                'E' => ext = true,
                'F' => fixed = true,
                'x' => whole_line = true,
                'w' => word = true,
                'o' => only = true,
                'H' => with_name = true,
                'h' => with_name = false,
                'e' => {
                    const v = if (k + 1 < a.len) a[k + 1 ..] else blk: {
                        i += 1;
                        if (i >= args.len) return 2;
                        break :blk s(args[i]);
                    };
                    if (np < pats.len) {
                        pats[np] = v;
                        np += 1;
                    }
                    break;
                },
                else => {},
            };
        } else if (np == 0) {
            pats[0] = a;
            np = 1;
        } else if (nf < files.len) {
            files[nf] = args[i];
            nf += 1;
        }
    }
    if (np == 0) {
        sys.err("usage: grep [-ivcqnlEFxwo] PATTERN [FILE...]\n");
        return 2;
    }
    var res: [16]Re = undefined;
    for (pats[0..np], 0..) |p, k| res[k] = compile(p, ext, ic);
    const show_name = with_name orelse (nf > 1);
    var found_any = false;
    var status: u8 = 1;
    var o = Out{};
    const nfiles = if (nf == 0) 1 else nf;
    for (0..nfiles) |fi| {
        const path: ?[*:0]const u8 = if (nf == 0) null else files[fi];
        const data = slurp(path) orelse {
            if (path) |p| cantRead("grep", p);
            status = 2;
            continue;
        };
        defer gpa.free(data);
        const fname = if (path) |p| s(p) else "(standard input)";
        var lines = Lines{ .data = data };
        var lno: usize = 0;
        var hits: usize = 0;
        while (lines.next()) |l| {
            lno += 1;
            var m: ?[2]usize = null;
            if (fixed) {
                m = fixedSearch(pats[0..np], l, ic);
            } else for (res[0..np]) |*r| {
                m = search(r, l);
                if (m != null) break;
            }
            if (m) |mm| {
                if (whole_line and (mm[0] != 0 or mm[1] != l.len)) m = null;
                if (m != null and word) {
                    const before_ok = mm[0] == 0 or !(std.ascii.isAlphanumeric(l[mm[0] - 1]) or l[mm[0] - 1] == '_');
                    const after_ok = mm[1] >= l.len or !(std.ascii.isAlphanumeric(l[mm[1]]) or l[mm[1]] == '_');
                    if (!before_ok or !after_ok) m = null;
                }
            }
            const hit = (m != null) != inv;
            if (!hit) continue;
            hits += 1;
            found_any = true;
            if (quiet) return 0;
            if (names_only) break;
            if (count) continue;
            if (show_name) o.print("{s}:", .{fname});
            if (num) o.print("{d}:", .{lno});
            if (only and m != null and !inv) o.line(l[m.?[0]..m.?[1]]) else o.line(l);
        }
        if (names_only and hits > 0) o.line(fname);
        if (count) {
            if (show_name) o.print("{s}:", .{fname});
            o.print("{d}\n", .{hits});
        }
    }
    o.flush();
    if (status == 2 and !found_any) return 2;
    return if (found_any) 0 else 1;
}

// ------------------------------------------------------------------ head / tail

const CountArgs = struct { n: i64 = 10, bytes: bool = false, from_start: bool = false, files: [64][*:0]const u8 = undefined, nf: usize = 0 };

fn countArgs(args: Args) ?CountArgs {
    var c = CountArgs{};
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const a = s(args[i]);
        if ((std.mem.eql(u8, a, "-n") or std.mem.eql(u8, a, "-c")) and i + 1 < args.len) {
            c.bytes = a[1] == 'c';
            i += 1;
            var v = s(args[i]);
            if (v.len > 0 and v[0] == '+') {
                c.from_start = true;
                v = v[1..];
            }
            c.n = parseNum(v) orelse return null;
        } else if (a.len > 2 and (std.mem.startsWith(u8, a, "-n") or std.mem.startsWith(u8, a, "-c"))) {
            c.bytes = a[1] == 'c';
            var v = a[2..];
            if (v[0] == '+') {
                c.from_start = true;
                v = v[1..];
            }
            c.n = parseNum(v) orelse return null;
        } else if (a.len > 1 and a[0] == '-' and std.ascii.isDigit(a[1])) {
            c.n = parseNum(a[1..]) orelse return null;
        } else if (a.len > 1 and a[0] == '+' and std.ascii.isDigit(a[1])) {
            c.from_start = true;
            c.n = parseNum(a[1..]) orelse return null;
        } else if (std.mem.eql(u8, a, "-q") or std.mem.eql(u8, a, "-f")) {
            // -f (follow) is not supported; print once
        } else if (c.nf < c.files.len) {
            c.files[c.nf] = args[i];
            c.nf += 1;
        }
    }
    return c;
}

pub fn head(args: Args) u8 {
    const c = countArgs(args) orelse {
        sys.err("usage: head [-n N] [-c N] [FILE...]\n");
        return 1;
    };
    var status: u8 = 0;
    const nfiles = if (c.nf == 0) 1 else c.nf;
    var o = Out{};
    for (0..nfiles) |fi| {
        const path: ?[*:0]const u8 = if (c.nf == 0) null else c.files[fi];
        const data = slurp(path) orelse {
            if (path) |p| cantRead("head", p);
            status = 1;
            continue;
        };
        defer gpa.free(data);
        if (c.nf > 1) o.print("{s}==> {s} <==\n", .{ if (fi > 0) "\n" else "", s(path.?) });
        const n: usize = @intCast(@max(c.n, 0));
        if (c.bytes) {
            o.put(data[0..@min(n, data.len)]);
            continue;
        }
        var lines = Lines{ .data = data };
        var k: usize = 0;
        while (k < n) : (k += 1) {
            const before = lines.pos;
            _ = lines.next() orelse break;
            o.put(data[before..lines.pos]);
        }
    }
    o.flush();
    return status;
}

pub fn tail(args: Args) u8 {
    const c = countArgs(args) orelse {
        sys.err("usage: tail [-n N|+N] [-c N] [FILE...]\n");
        return 1;
    };
    var status: u8 = 0;
    const nfiles = if (c.nf == 0) 1 else c.nf;
    var o = Out{};
    for (0..nfiles) |fi| {
        const path: ?[*:0]const u8 = if (c.nf == 0) null else c.files[fi];
        const data = slurp(path) orelse {
            if (path) |p| cantRead("tail", p);
            status = 1;
            continue;
        };
        defer gpa.free(data);
        if (c.nf > 1) o.print("{s}==> {s} <==\n", .{ if (fi > 0) "\n" else "", s(path.?) });
        const n: usize = @intCast(@max(c.n, 0));
        if (c.bytes) {
            if (c.from_start) o.put(data[@min(n -| 1, data.len)..]) else o.put(data[data.len - @min(n, data.len) ..]);
            continue;
        }
        if (c.from_start) {
            var lines = Lines{ .data = data };
            var k: usize = 1;
            while (k < n) : (k += 1) _ = lines.next() orelse break;
            o.put(data[lines.pos..]);
            continue;
        }
        // last n lines: walk back from the end
        var end = data.len;
        if (end > 0 and data[end - 1] == '\n') end -= 1;
        var k: usize = 0;
        var start = end;
        while (start > 0 and k < n) {
            start -= 1;
            if (data[start] == '\n') {
                k += 1;
                if (k == n) {
                    start += 1;
                    break;
                }
            }
        }
        if (n == 0) start = data.len;
        o.put(data[start..]);
    }
    o.flush();
    return status;
}

// ------------------------------------------------------------------ cut

fn inList(list: []const u8, idx: usize) bool {
    var it = std.mem.tokenizeScalar(u8, list, ',');
    while (it.next()) |r| {
        if (std.mem.indexOfScalar(u8, r, '-')) |d| {
            const lo = if (d == 0) 1 else (std.fmt.parseInt(usize, r[0..d], 10) catch 1);
            const hi = if (d + 1 >= r.len) std.math.maxInt(usize) else (std.fmt.parseInt(usize, r[d + 1 ..], 10) catch 0);
            if (idx >= lo and idx <= hi) return true;
        } else if ((std.fmt.parseInt(usize, r, 10) catch 0) == idx) return true;
    }
    return false;
}

fn optVal(args: Args, i: *usize, a: []const u8) ?[]const u8 {
    if (a.len > 2) return a[2..];
    i.* += 1;
    if (i.* >= args.len) return null;
    return s(args[i.*]);
}

pub fn cut(args: Args) u8 {
    var delim: u8 = '\t';
    var fields: ?[]const u8 = null;
    var chars: ?[]const u8 = null;
    var only_delim = false;
    var files: [32][*:0]const u8 = undefined;
    var nf: usize = 0;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const a = s(args[i]);
        if (std.mem.startsWith(u8, a, "-d")) {
            const v = optVal(args, &i, a) orelse return 1;
            delim = if (v.len > 0) v[0] else '\t';
        } else if (std.mem.startsWith(u8, a, "-f")) {
            fields = optVal(args, &i, a) orelse return 1;
        } else if (std.mem.startsWith(u8, a, "-c") or std.mem.startsWith(u8, a, "-b")) {
            chars = optVal(args, &i, a) orelse return 1;
        } else if (std.mem.eql(u8, a, "-s")) {
            only_delim = true;
        } else if (nf < files.len) {
            files[nf] = args[i];
            nf += 1;
        }
    }
    if (fields == null and chars == null) {
        sys.err("usage: cut -d DELIM -f LIST | -c LIST [FILE...]\n");
        return 1;
    }
    var o = Out{};
    var status: u8 = 0;
    const nfiles = if (nf == 0) 1 else nf;
    for (0..nfiles) |fi| {
        const path: ?[*:0]const u8 = if (nf == 0) null else files[fi];
        const data = slurp(path) orelse {
            if (path) |p| cantRead("cut", p);
            status = 1;
            continue;
        };
        defer gpa.free(data);
        var lines = Lines{ .data = data };
        while (lines.next()) |l| {
            if (chars) |cl| {
                for (l, 0..) |ch, k| if (inList(cl, k + 1)) o.put(&.{ch});
                o.put("\n");
                continue;
            }
            if (std.mem.indexOfScalar(u8, l, delim) == null) {
                if (!only_delim) o.line(l);
                continue;
            }
            var it = std.mem.splitScalar(u8, l, delim);
            var k: usize = 0;
            var first = true;
            while (it.next()) |f| {
                k += 1;
                if (!inList(fields.?, k)) continue;
                if (!first) o.put(&.{delim});
                o.put(f);
                first = false;
            }
            o.put("\n");
        }
    }
    o.flush();
    return status;
}

// ------------------------------------------------------------------ sort / uniq

const SortOpts = struct { rev: bool = false, numeric: bool = false, key: usize = 0, sep: ?u8 = null, fold: bool = false };

fn keyOf(l: []const u8, o: SortOpts) []const u8 {
    if (o.key <= 1 and o.sep == null) return if (o.key == 0) l else std.mem.trimLeft(u8, l, " \t");
    var k: usize = 0;
    if (o.sep) |d| {
        var it = std.mem.splitScalar(u8, l, d);
        while (it.next()) |f| {
            k += 1;
            if (k == @max(o.key, 1)) return l[@intFromPtr(f.ptr) - @intFromPtr(l.ptr) ..];
        }
        return "";
    }
    var it = std.mem.tokenizeAny(u8, l, " \t");
    while (it.next()) |f| {
        k += 1;
        if (k == o.key) return l[@intFromPtr(f.ptr) - @intFromPtr(l.ptr) ..];
    }
    return "";
}

fn numPrefix(t: []const u8) f64 {
    const tt = std.mem.trimLeft(u8, t, " \t");
    var e: usize = 0;
    while (e < tt.len and (std.ascii.isDigit(tt[e]) or tt[e] == '.' or (e == 0 and tt[e] == '-'))) e += 1;
    return std.fmt.parseFloat(f64, tt[0..e]) catch 0;
}

fn lessThan(o: SortOpts, a: []const u8, b: []const u8) bool {
    const ka = keyOf(a, o);
    const kb = keyOf(b, o);
    var r: std.math.Order = undefined;
    if (o.numeric) {
        r = std.math.order(numPrefix(ka), numPrefix(kb));
        if (r == .eq) r = std.mem.order(u8, a, b);
    } else if (o.fold) {
        r = std.ascii.orderIgnoreCase(ka, kb);
    } else r = std.mem.order(u8, ka, kb);
    return if (o.rev) r == .gt else r == .lt;
}

pub fn sort(args: Args) u8 {
    var o = SortOpts{};
    var uniq_ = false;
    var files: [32][*:0]const u8 = undefined;
    var nf: usize = 0;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const a = s(args[i]);
        if (std.mem.startsWith(u8, a, "-k")) {
            const v = optVal(args, &i, a) orelse return 1;
            const end = std.mem.indexOfAny(u8, v, ",.n") orelse v.len;
            o.key = std.fmt.parseInt(usize, v[0..end], 10) catch 1;
            if (std.mem.indexOfScalar(u8, v, 'n') != null) o.numeric = true;
        } else if (std.mem.startsWith(u8, a, "-t")) {
            const v = optVal(args, &i, a) orelse return 1;
            if (v.len > 0) o.sep = v[0];
        } else if (a.len > 1 and a[0] == '-') {
            for (a[1..]) |ch| switch (ch) {
                'r' => o.rev = true,
                'n', 'h', 'g' => o.numeric = true,
                'u' => uniq_ = true,
                'f' => o.fold = true,
                else => {},
            };
        } else if (nf < files.len) {
            files[nf] = args[i];
            nf += 1;
        }
    }
    var all: std.ArrayList([]const u8) = .empty;
    const nfiles = if (nf == 0) 1 else nf;
    for (0..nfiles) |fi| {
        const path: ?[*:0]const u8 = if (nf == 0) null else files[fi];
        const data = slurp(path) orelse {
            if (path) |p| cantRead("sort", p);
            return 2;
        };
        var lines = Lines{ .data = data };
        while (lines.next()) |l| all.append(gpa, l) catch return 2;
    }
    std.mem.sort([]const u8, all.items, o, lessThan);
    var out = Out{};
    var prev: ?[]const u8 = null;
    for (all.items) |l| {
        if (uniq_) if (prev) |p| if (!lessThan(o, p, l) and !lessThan(o, l, p)) continue;
        out.line(l);
        prev = l;
    }
    out.flush();
    return 0;
}

pub fn uniq(args: Args) u8 {
    var count = false;
    var dups = false;
    var uniques = false;
    var path: ?[*:0]const u8 = null;
    for (args[1..]) |a| {
        const t = s(a);
        if (t.len > 1 and t[0] == '-') {
            for (t[1..]) |ch| switch (ch) {
                'c' => count = true,
                'd' => dups = true,
                'u' => uniques = true,
                else => {},
            };
        } else path = a;
    }
    const data = slurp(path) orelse return 1;
    var o = Out{};
    var lines = Lines{ .data = data };
    var cur: ?[]const u8 = null;
    var n: usize = 0;
    while (true) {
        const l = lines.next();
        if (cur != null and (l == null or !std.mem.eql(u8, l.?, cur.?))) {
            if ((!dups or n > 1) and (!uniques or n == 1)) {
                if (count) o.print("{d: >7} ", .{n});
                o.line(cur.?);
            }
            n = 0;
        }
        if (l == null) break;
        cur = l;
        n += 1;
    }
    o.flush();
    return 0;
}

// ------------------------------------------------------------------ wc

pub fn wc(args: Args) u8 {
    var want_l = false;
    var want_w = false;
    var want_c = false;
    var files: [32][*:0]const u8 = undefined;
    var nf: usize = 0;
    for (args[1..]) |a| {
        const t = s(a);
        if (t.len > 1 and t[0] == '-') {
            for (t[1..]) |ch| switch (ch) {
                'l' => want_l = true,
                'w' => want_w = true,
                'c', 'm' => want_c = true,
                else => {},
            };
        } else if (nf < files.len) {
            files[nf] = a;
            nf += 1;
        }
    }
    if (!want_l and !want_w and !want_c) {
        want_l = true;
        want_w = true;
        want_c = true;
    }
    var o = Out{};
    const nfiles = if (nf == 0) 1 else nf;
    var status: u8 = 0;
    for (0..nfiles) |fi| {
        const path: ?[*:0]const u8 = if (nf == 0) null else files[fi];
        const data = slurp(path) orelse {
            if (path) |p| cantRead("wc", p);
            status = 1;
            continue;
        };
        defer gpa.free(data);
        const lines = std.mem.count(u8, data, "\n");
        var words: usize = 0;
        var it = std.mem.tokenizeAny(u8, data, " \t\n\r");
        while (it.next()) |_| words += 1;
        const several = (@as(u8, @intFromBool(want_l)) + @intFromBool(want_w) + @intFromBool(want_c)) > 1 or nf > 0;
        if (want_l) {
            if (several) o.print("{d: >7} ", .{lines}) else o.print("{d}", .{lines});
        }
        if (want_w) {
            if (several) o.print("{d: >7} ", .{words}) else o.print("{d}", .{words});
        }
        if (want_c) {
            if (several) o.print("{d: >7} ", .{data.len}) else o.print("{d}", .{data.len});
        }
        if (path) |p| o.put(s(p));
        o.put("\n");
    }
    o.flush();
    return status;
}

// ------------------------------------------------------------------ tr

fn unescape(c: u8) u8 {
    return switch (c) {
        'n' => '\n',
        't' => '\t',
        'r' => '\r',
        '0' => 0,
        else => c,
    };
}

/// Expand "a-z", "\n", "[:upper:]" into a list of bytes.
fn expandSet(set: []const u8, buf: *[256]u8) []const u8 {
    var n: usize = 0;
    var i: usize = 0;
    while (i < set.len and n < 256) {
        if (set[i] == '[' and i + 1 < set.len and set[i + 1] == ':') {
            if (std.mem.indexOfPos(u8, set, i + 2, ":]")) |e| {
                const name = set[i + 2 .. e];
                var ch: u16 = 0;
                while (ch < 256 and n < 256) : (ch += 1) {
                    if (classMatch(name, @intCast(ch))) {
                        buf[n] = @intCast(ch);
                        n += 1;
                    }
                }
                i = e + 2;
                continue;
            }
        }
        var c = set[i];
        if (c == '\\' and i + 1 < set.len) {
            c = unescape(set[i + 1]);
            i += 1;
        }
        if (i + 2 < set.len and set[i + 1] == '-') {
            var hi = set[i + 2];
            if (hi == '\\' and i + 3 < set.len) {
                hi = unescape(set[i + 3]);
                i += 1;
            }
            var ch: u16 = c;
            while (ch <= hi and n < 256) : (ch += 1) {
                buf[n] = @intCast(ch);
                n += 1;
            }
            i += 3;
            continue;
        }
        buf[n] = c;
        n += 1;
        i += 1;
    }
    return buf[0..n];
}

pub fn tr(args: Args) u8 {
    var del = false;
    var squeeze = false;
    var sets: [2][]const u8 = .{ "", "" };
    var ns: usize = 0;
    for (args[1..]) |a| {
        const t = s(a);
        if (t.len > 1 and t[0] == '-' and ns == 0) {
            for (t[1..]) |ch| switch (ch) {
                'd' => del = true,
                's' => squeeze = true,
                else => {},
            };
        } else if (ns < 2) {
            sets[ns] = t;
            ns += 1;
        }
    }
    if (ns == 0) {
        sys.err("usage: tr [-ds] SET1 [SET2]\n");
        return 1;
    }
    var b1: [256]u8 = undefined;
    var b2: [256]u8 = undefined;
    const s1 = expandSet(sets[0], &b1);
    const s2 = expandSet(sets[1], &b2);
    var map: [256]i16 = undefined;
    for (&map, 0..) |*m, k| m.* = @intCast(k);
    var in1 = [_]bool{false} ** 256;
    for (s1, 0..) |c, k| {
        in1[c] = true;
        if (del) map[c] = -1 else if (s2.len > 0) map[c] = s2[@min(k, s2.len - 1)];
    }
    const data = slurp(null) orelse return 1;
    var o = Out{};
    var last: i16 = -2;
    for (data) |c| {
        const m = map[c];
        if (m < 0) continue;
        if (squeeze and m == last and (in1[c] or (s2.len > 0 and std.mem.indexOfScalar(u8, s2, @intCast(m)) != null))) continue;
        o.put(&.{@as(u8, @intCast(m))});
        last = m;
    }
    o.flush();
    return 0;
}

// ------------------------------------------------------------------ printf

fn emitEscaped(o: *Out, t: []const u8) void {
    var i: usize = 0;
    while (i < t.len) : (i += 1) {
        if (t[i] == '\\' and i + 1 < t.len) {
            i += 1;
            switch (t[i]) {
                'n' => o.put("\n"),
                't' => o.put("\t"),
                'r' => o.put("\r"),
                '\\' => o.put("\\"),
                'a' => o.put("\x07"),
                'e' => o.put("\x1b"),
                '0' => {
                    var v: u8 = 0;
                    var k: usize = 0;
                    while (k < 3 and i + 1 < t.len and t[i + 1] >= '0' and t[i + 1] <= '7') : (k += 1) {
                        i += 1;
                        v = v *% 8 +% (t[i] - '0');
                    }
                    o.put(&.{v});
                },
                else => o.put(t[i - 1 .. i + 1]),
            }
        } else o.put(t[i .. i + 1]);
    }
}

pub fn printf(args: Args) u8 {
    if (args.len < 2) {
        sys.err("usage: printf FORMAT [ARG...]\n");
        return 1;
    }
    const fmt = s(args[1]);
    var ai: usize = 2;
    var o = Out{};
    while (true) {
        var i: usize = 0;
        var used = false;
        while (i < fmt.len) : (i += 1) {
            const c = fmt[i];
            if (c == '\\' and i + 1 < fmt.len) {
                var k: usize = i + 2;
                if (fmt[i + 1] == '0') {
                    while (k < fmt.len and k < i + 5 and fmt[k] >= '0' and fmt[k] <= '7') k += 1;
                }
                emitEscaped(&o, fmt[i..k]);
                i = k - 1;
                continue;
            }
            if (c != '%' or i + 1 >= fmt.len) {
                o.put(&.{c});
                continue;
            }
            // %[-0][width][.prec]conv
            var j = i + 1;
            var left = false;
            var zero = false;
            while (j < fmt.len and (fmt[j] == '-' or fmt[j] == '0' or fmt[j] == ' ' or fmt[j] == '+')) : (j += 1) {
                if (fmt[j] == '-') left = true;
                if (fmt[j] == '0') zero = true;
            }
            var width: usize = 0;
            while (j < fmt.len and std.ascii.isDigit(fmt[j])) : (j += 1) width = width * 10 + (fmt[j] - '0');
            if (j < fmt.len and fmt[j] == '.') {
                j += 1;
                while (j < fmt.len and std.ascii.isDigit(fmt[j])) j += 1;
            }
            if (j >= fmt.len) break;
            const conv = fmt[j];
            i = j;
            if (conv == '%') {
                o.put("%");
                continue;
            }
            const arg: []const u8 = if (ai < args.len) s(args[ai]) else "";
            if (ai < args.len) {
                ai += 1;
                used = true;
            }
            var tb: [64]u8 = undefined;
            const text: []const u8 = switch (conv) {
                'd', 'i' => std.fmt.bufPrint(&tb, "{d}", .{parseNum(arg) orelse 0}) catch "",
                'x' => std.fmt.bufPrint(&tb, "{x}", .{@as(u64, @bitCast(parseNum(arg) orelse 0))}) catch "",
                'X' => std.fmt.bufPrint(&tb, "{X}", .{@as(u64, @bitCast(parseNum(arg) orelse 0))}) catch "",
                'o' => std.fmt.bufPrint(&tb, "{o}", .{@as(u64, @bitCast(parseNum(arg) orelse 0))}) catch "",
                'c' => if (arg.len > 0) arg[0..1] else "",
                else => arg,
            };
            if (!left and text.len < width) {
                var k: usize = text.len;
                while (k < width) : (k += 1) o.put(if (zero and conv != 's') "0" else " ");
            }
            if (conv == 'b') emitEscaped(&o, text) else o.put(text);
            if (left and text.len < width) {
                var k: usize = text.len;
                while (k < width) : (k += 1) o.put(" ");
            }
        }
        // the format is reused while arguments remain
        if (!used or ai >= args.len) break;
    }
    o.flush();
    return 0;
}

// ------------------------------------------------------------------ tee

pub fn tee(args: Args) u8 {
    var append = false;
    var fds: [16]i32 = undefined;
    var n: usize = 0;
    for (args[1..]) |a| {
        const t = s(a);
        if (std.mem.eql(u8, t, "-a")) {
            append = true;
            continue;
        }
        if (n >= fds.len) break;
        fds[n] = sys.open(a, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = !append, .APPEND = append, .CLOEXEC = true }, 0o644) orelse {
            sys.eprint("tee: cannot write {s}\n", .{t});
            continue;
        };
        n += 1;
    }
    var b: [32 * 1024]u8 = undefined;
    while (true) {
        const rc = linux.read(0, &b, b.len);
        if (sys.errno(rc) == .INTR) continue;
        if (!sys.ok(rc) or rc == 0) break;
        sys.out(b[0..rc]);
        for (fds[0..n]) |fd| sys.writeAll(fd, b[0..rc]);
    }
    for (fds[0..n]) |fd| _ = linux.close(fd);
    return 0;
}

// ------------------------------------------------------------------ ln / chmod / basename / dirname

pub fn ln(args: Args) u8 {
    var sym = false;
    var force = false;
    var ops: [2][*:0]const u8 = undefined;
    var n: usize = 0;
    for (args[1..]) |a| {
        const t = s(a);
        if (t.len > 1 and t[0] == '-') {
            for (t[1..]) |ch| switch (ch) {
                's' => sym = true,
                'f' => force = true,
                else => {},
            };
        } else if (n < 2) {
            ops[n] = a;
            n += 1;
        }
    }
    if (n < 1) {
        sys.err("usage: ln [-sf] TARGET [LINK]\n");
        return 1;
    }
    var db: [1024]u8 = undefined;
    var dst: [*:0]const u8 = undefined;
    var st: linux.Stat = undefined;
    if (n == 1) {
        dst = sys.z(&db, std.fs.path.basename(s(ops[0])));
    } else if (sys.ok(linux.stat(ops[1], &st)) and (st.mode & linux.S.IFMT) == linux.S.IFDIR) {
        dst = (std.fmt.bufPrintZ(&db, "{s}/{s}", .{ s(ops[1]), std.fs.path.basename(s(ops[0])) }) catch return 1).ptr;
    } else dst = ops[1];
    if (force) _ = linux.unlink(dst);
    const rc = if (sym) linux.symlink(ops[0], dst) else linux.link(ops[0], dst);
    if (!sys.ok(rc)) {
        sys.eprint("ln: {s}: {s}\n", .{ s(dst), @tagName(sys.errno(rc)) });
        return 1;
    }
    return 0;
}

fn applyMode(spec: []const u8, old: u32) ?u32 {
    if (spec.len > 0 and std.ascii.isDigit(spec[0])) return std.fmt.parseInt(u32, spec, 8) catch null;
    var mode = old & 0o7777;
    var clauses = std.mem.splitScalar(u8, spec, ',');
    while (clauses.next()) |cl| {
        var i: usize = 0;
        var who: u32 = 0;
        while (i < cl.len and std.mem.indexOfScalar(u8, "ugoa", cl[i]) != null) : (i += 1) who |= switch (cl[i]) {
            'u' => 0o4700,
            'g' => 0o2070,
            'o' => 0o1007,
            else => 0o7777,
        };
        if (who == 0) who = 0o7777;
        while (i < cl.len) {
            const op = cl[i];
            if (op != '+' and op != '-' and op != '=') return null;
            i += 1;
            var bits: u32 = 0;
            while (i < cl.len and std.mem.indexOfScalar(u8, "rwxst", cl[i]) != null) : (i += 1) bits |= switch (cl[i]) {
                'r' => 0o444,
                'w' => 0o222,
                'x' => 0o111,
                's' => 0o6000,
                else => 0o1000,
            };
            bits &= who;
            switch (op) {
                '+' => mode |= bits,
                '-' => mode &= ~bits,
                else => mode = (mode & ~who) | bits,
            }
        }
    }
    return mode;
}

fn chmodOne(path: [*:0]const u8, spec: []const u8, recursive: bool) bool {
    var st: linux.Stat = undefined;
    if (!sys.ok(linux.lstat(path, &st))) {
        sys.eprint("chmod: {s}: not found\n", .{s(path)});
        return false;
    }
    if ((st.mode & linux.S.IFMT) == linux.S.IFLNK) return true;
    const m = applyMode(spec, st.mode) orelse {
        sys.eprint("chmod: bad mode {s}\n", .{spec});
        return false;
    };
    var ok_all = sys.ok(linux.chmod(path, @intCast(m)));
    if (recursive and (st.mode & linux.S.IFMT) == linux.S.IFDIR) {
        var it = @import("tools.zig").DirIter.open(path) orelse return ok_all;
        defer it.close();
        while (it.next()) |e| {
            if (std.mem.eql(u8, e.name, ".") or std.mem.eql(u8, e.name, "..")) continue;
            var b: [1024]u8 = undefined;
            const child = std.fmt.bufPrintZ(&b, "{s}/{s}", .{ s(path), e.name }) catch continue;
            if (!chmodOne(child, spec, true)) ok_all = false;
        }
    }
    return ok_all;
}

pub fn chmod(args: Args) u8 {
    var rec = false;
    var i: usize = 1;
    if (i < args.len and std.mem.eql(u8, s(args[i]), "-R")) {
        rec = true;
        i += 1;
    }
    if (args.len < i + 2) {
        sys.err("usage: chmod [-R] MODE FILE...\n");
        return 1;
    }
    const spec = s(args[i]);
    var status: u8 = 0;
    for (args[i + 1 ..]) |p| if (!chmodOne(p, spec, rec)) {
        status = 1;
    };
    return status;
}

pub fn basename(args: Args) u8 {
    if (args.len < 2) return 1;
    var b = std.fs.path.basename(s(args[1]));
    if (args.len > 2) {
        const suf = s(args[2]);
        if (b.len > suf.len and std.mem.endsWith(u8, b, suf)) b = b[0 .. b.len - suf.len];
    }
    sys.print("{s}\n", .{b});
    return 0;
}

pub fn dirname(args: Args) u8 {
    if (args.len < 2) return 1;
    sys.print("{s}\n", .{std.fs.path.dirname(s(args[1])) orelse "."});
    return 0;
}

// ------------------------------------------------------------------ test / [

fn fileTest(op: u8, p: []const u8) bool {
    var pb: [1024]u8 = undefined;
    const pz = sys.z(&pb, p);
    var st: linux.Stat = undefined;
    const got = if (op == 'h' or op == 'L') sys.ok(linux.lstat(pz, &st)) else sys.ok(linux.stat(pz, &st));
    if (!got) return false;
    const t = st.mode & linux.S.IFMT;
    return switch (op) {
        'e' => true,
        'f' => t == linux.S.IFREG,
        'd' => t == linux.S.IFDIR,
        'h', 'L' => t == linux.S.IFLNK,
        's' => st.size > 0,
        'b' => t == linux.S.IFBLK,
        'c' => t == linux.S.IFCHR,
        'p' => t == linux.S.IFIFO,
        'r' => sys.ok(linux.access(pz, 4)),
        'w' => sys.ok(linux.access(pz, 2)),
        'x' => sys.ok(linux.access(pz, 1)),
        else => false,
    };
}

fn evalTest(a: []const []const u8) bool {
    if (a.len == 0) return false;
    if (std.mem.eql(u8, a[0], "!")) return !evalTest(a[1..]);
    // a -o b / a -a b (left to right)
    for (a, 0..) |t, k| if (k > 0 and k + 1 < a.len and std.mem.eql(u8, t, "-o")) return evalTest(a[0..k]) or evalTest(a[k + 1 ..]);
    for (a, 0..) |t, k| if (k > 0 and k + 1 < a.len and std.mem.eql(u8, t, "-a")) return evalTest(a[0..k]) and evalTest(a[k + 1 ..]);
    if (a.len == 1) return a[0].len > 0;
    if (a.len == 2) {
        if (a[0].len == 2 and a[0][0] == '-') {
            return switch (a[0][1]) {
                'z' => a[1].len == 0,
                'n' => a[1].len > 0,
                else => fileTest(a[0][1], a[1]),
            };
        }
        return false;
    }
    const l = a[0];
    const op = a[1];
    const r = a[2];
    if (std.mem.eql(u8, op, "=") or std.mem.eql(u8, op, "==")) return std.mem.eql(u8, l, r);
    if (std.mem.eql(u8, op, "!=")) return !std.mem.eql(u8, l, r);
    const x = parseNum(l) orelse 0;
    const y = parseNum(r) orelse 0;
    if (std.mem.eql(u8, op, "-eq")) return x == y;
    if (std.mem.eql(u8, op, "-ne")) return x != y;
    if (std.mem.eql(u8, op, "-lt")) return x < y;
    if (std.mem.eql(u8, op, "-le")) return x <= y;
    if (std.mem.eql(u8, op, "-gt")) return x > y;
    if (std.mem.eql(u8, op, "-ge")) return x >= y;
    return false;
}

pub fn testTool(args: Args) u8 {
    var list: [64][]const u8 = undefined;
    var n: usize = 0;
    const bracket = std.mem.eql(u8, std.fs.path.basename(s(args[0])), "[");
    for (args[1..]) |a| {
        if (n < list.len) {
            list[n] = s(a);
            n += 1;
        }
    }
    if (bracket) {
        if (n == 0 or !std.mem.eql(u8, list[n - 1], "]")) {
            sys.err("[: missing ]\n");
            return 2;
        }
        n -= 1;
    }
    return if (evalTest(list[0..n])) 0 else 1;
}
