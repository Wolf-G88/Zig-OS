//! Copy the running live system (a directory tree) onto the new root partition,
//! keeping owners, modes (setuid too), symlinks, device nodes, hard links and times.
const std = @import("std");
const sys = @import("sys.zig");
const linux = sys.linux;

/// Top-level directories whose contents are not copied (created empty).
pub const skip_top = [_][]const u8{ "proc", "sys", "dev", "run", "tmp", "mnt", "media", "lost+found" };

/// Full paths whose contents are not copied (squashfs mounts copied as image files instead).
pub var skip_paths: [8][]const u8 = undefined;
pub var n_skip_paths: usize = 0;

fn skipPath(parent: []const u8, name: []const u8) bool {
    var b: [1024]u8 = undefined;
    const full = std.fmt.bufPrint(&b, "{s}/{s}", .{ parent, name }) catch return false;
    for (skip_paths[0..n_skip_paths]) |sp| if (std.mem.eql(u8, sp, full)) return true;
    return false;
}

/// If set, only these top-level names are copied (update mode).
pub var only_top: ?[]const []const u8 = null;

fn wanted(depth: usize, name: []const u8) bool {
    if (depth != 0) return true;
    const list = only_top orelse return true;
    for (list) |n| if (std.mem.eql(u8, n, name)) return true;
    return false;
}

pub const Stats = struct {
    bytes: u64 = 0,
    files: u64 = 0,
    total: u64 = 0,
    errors: u64 = 0,
    last_pct: u64 = 999,
};

const S = struct {
    const IFMT = 0o170000;
    const IFDIR = 0o040000;
    const IFREG = 0o100000;
    const IFLNK = 0o120000;
    const IFCHR = 0o020000;
    const IFBLK = 0o060000;
    const IFIFO = 0o010000;
};

const HardLinks = std.AutoHashMap(u128, [:0]const u8);
var links: HardLinks = undefined;
var links_ready = false;
var dst_root_fd: i32 = -1;

fn progress(st: *Stats) void {
    if (st.total == 0) return;
    const pct = st.bytes * 100 / st.total;
    if (pct == st.last_pct) return;
    st.last_pct = pct;
    sys.print("\r  copying system: {d: >3}%  ({d} of {d} MB)   ", .{ pct, st.bytes >> 20, st.total >> 20 });
}

const Ent = struct { name: [256]u8, len: usize };

/// Calls `f(ctx, name)` for each entry of the open directory `fd`.
pub fn eachEntry(fd: i32, ctx: anytype, comptime f: anytype) void {
    var buf: [16384]u8 = undefined;
    while (true) {
        const rc = linux.getdents64(fd, &buf, buf.len);
        if (!sys.ok(rc) or rc == 0) break;
        var off: usize = 0;
        while (off < rc) {
            const ent: *align(1) linux.dirent64 = @ptrCast(&buf[off]);
            const nm: [*:0]const u8 = @ptrCast(&buf[off + 19]);
            off += ent.reclen;
            const s = std.mem.span(nm);
            if (std.mem.eql(u8, s, ".") or std.mem.eql(u8, s, "..")) continue;
            f(ctx, nm);
        }
    }
}

fn isSkipped(depth: usize, name: []const u8, extra_skip: []const u8) bool {
    if (depth != 0) return false;
    for (skip_top) |s| if (std.mem.eql(u8, s, name)) return true;
    return extra_skip.len > 0 and std.mem.eql(u8, name, extra_skip);
}

// ---------------------------------------------------------------- pass 1: size

const SizeCtx = struct { fd: i32, depth: usize, st: *Stats, rel: []const u8 = "" };
fn sizeEnt(c: SizeCtx, nm: [*:0]const u8) void {
    if (isSkipped(c.depth, std.mem.span(nm), "")) return;
    if (!wanted(c.depth, std.mem.span(nm))) return;
    if (skipPath(c.rel, std.mem.span(nm))) return;
    var st: linux.Stat = undefined;
    if (!sys.ok(linux.fstatat(c.fd, nm, &st, linux.AT.SYMLINK_NOFOLLOW))) return;
    if (st.mode & S.IFMT == S.IFREG) c.st.total += @intCast(st.size);
    if (st.mode & S.IFMT == S.IFDIR) {
        const rc = linux.openat(c.fd, nm, .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .NOFOLLOW = true, .CLOEXEC = true }, 0);
        if (!sys.ok(rc)) return;
        const sub: i32 = @intCast(rc);
        defer _ = linux.close(sub);
        var relb: [1024]u8 = undefined;
        const rel = std.fmt.bufPrint(&relb, "{s}/{s}", .{ c.rel, std.mem.span(nm) }) catch c.rel;
        eachEntry(sub, SizeCtx{ .fd = sub, .depth = c.depth + 1, .st = c.st, .rel = rel }, sizeEnt);
    }
}

pub fn measure(src: [*:0]const u8, st: *Stats) void {
    const fd = sys.open(src, .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true }, 0) orelse return;
    defer _ = linux.close(fd);
    eachEntry(fd, SizeCtx{ .fd = fd, .depth = 0, .st = st }, sizeEnt);
}

// ---------------------------------------------------------------- pass 2: copy

const CopyCtx = struct { sfd: i32, dfd: i32, depth: usize, st: *Stats, skip: []const u8, rel: []const u8 };

fn setMeta(dfd: i32, nm: [*:0]const u8, st: *const linux.Stat, is_link: bool) void {
    _ = sys.fchownat(dfd, nm, st.uid, st.gid);
    if (!is_link) _ = linux.fchmodat(dfd, nm, st.mode & 0o7777, 0);
    const times = [2]linux.timespec{ st.atim, st.mtim };
    _ = linux.utimensat(dfd, nm, &times, linux.AT.SYMLINK_NOFOLLOW);
}

fn copyData(sfd: i32, dfd: i32, size: u64, st: *Stats) bool {
    var left = size;
    while (left > 0) {
        const chunk: usize = @intCast(@min(left, 1 << 22));
        const rc = linux.sendfile(dfd, sfd, null, chunk);
        if (sys.errno(rc) == .INTR) continue;
        if (!sys.ok(rc)) return copyRead(sfd, dfd, st);
        if (rc == 0) break;
        left -= rc;
        st.bytes += rc;
        progress(st);
    }
    return true;
}

fn copyRead(sfd: i32, dfd: i32, st: *Stats) bool {
    var buf: [65536]u8 = undefined;
    while (true) {
        const rc = linux.read(sfd, &buf, buf.len);
        if (sys.errno(rc) == .INTR) continue;
        if (!sys.ok(rc)) return false;
        if (rc == 0) return true;
        sys.writeAll(dfd, buf[0..rc]);
        st.bytes += rc;
        progress(st);
    }
}

fn fail(c: CopyCtx, nm: [*:0]const u8, what: []const u8, rc: usize) void {
    c.st.errors += 1;
    sys.eprint("\n  copy: {s}/{s}: {s} ({s})\n", .{ c.rel, std.mem.span(nm), what, @tagName(sys.errno(rc)) });
}

fn copyEnt(c: CopyCtx, nm: [*:0]const u8) void {
    const name = std.mem.span(nm);
    if (!wanted(c.depth, name)) return;
    var st: linux.Stat = undefined;
    var rc = linux.fstatat(c.sfd, nm, &st, linux.AT.SYMLINK_NOFOLLOW);
    if (!sys.ok(rc)) return fail(c, nm, "stat", rc);
    const fmt = st.mode & S.IFMT;

    if (fmt == S.IFDIR) {
        rc = linux.mkdirat(c.dfd, nm, 0o700);
        if (!sys.ok(rc) and sys.errno(rc) != .EXIST) return fail(c, nm, "mkdir", rc);
        if (!isSkipped(c.depth, name, c.skip) and !skipPath(c.rel, name)) {
            const srs = linux.openat(c.sfd, nm, .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .NOFOLLOW = true, .CLOEXEC = true }, 0);
            const drs = linux.openat(c.dfd, nm, .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .NOFOLLOW = true, .CLOEXEC = true }, 0);
            if (sys.ok(srs) and sys.ok(drs)) {
                var relb: [1024]u8 = undefined;
                const rel = std.fmt.bufPrint(&relb, "{s}/{s}", .{ c.rel, name }) catch c.rel;
                eachEntry(@intCast(srs), CopyCtx{ .sfd = @intCast(srs), .dfd = @intCast(drs), .depth = c.depth + 1, .st = c.st, .skip = c.skip, .rel = rel }, copyEnt);
            }
            if (sys.ok(srs)) _ = linux.close(@intCast(srs));
            if (sys.ok(drs)) _ = linux.close(@intCast(drs));
        }
        setMeta(c.dfd, nm, &st, false);
        return;
    }
    if (fmt == S.IFLNK) {
        var tb: [4096]u8 = undefined;
        rc = linux.readlinkat(c.sfd, nm, &tb, tb.len - 1);
        if (!sys.ok(rc)) return fail(c, nm, "readlink", rc);
        tb[rc] = 0;
        _ = linux.unlinkat(c.dfd, nm, 0);
        rc = linux.symlinkat(@ptrCast(&tb), c.dfd, nm);
        if (!sys.ok(rc)) return fail(c, nm, "symlink", rc);
        setMeta(c.dfd, nm, &st, true);
        return;
    }
    if (fmt == S.IFREG) {
        // Hard links: link to the first copy instead of copying twice.
        const key: u128 = (@as(u128, st.dev) << 64) | st.ino;
        var relb: [1024]u8 = undefined;
        const rel = std.fmt.bufPrintZ(&relb, "{s}/{s}", .{ c.rel, name }) catch "";
        if (st.nlink > 1 and links_ready) {
            if (links.get(key)) |first| {
                // rel paths start with "/" ; make them relative to the target root.
                if (sys.ok(linux.linkat(dst_root_fd, first.ptr + 1, c.dfd, nm, 0))) {
                    c.st.bytes += @intCast(st.size);
                    return;
                }
            }
        }
        const sfd_rc = linux.openat(c.sfd, nm, .{ .ACCMODE = .RDONLY, .NOFOLLOW = true, .CLOEXEC = true }, 0);
        if (!sys.ok(sfd_rc)) return fail(c, nm, "open", sfd_rc);
        const sfd: i32 = @intCast(sfd_rc);
        defer _ = linux.close(sfd);
        _ = linux.unlinkat(c.dfd, nm, 0);
        const dfd_rc = linux.openat(c.dfd, nm, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .NOFOLLOW = true, .CLOEXEC = true }, 0o600);
        if (!sys.ok(dfd_rc)) return fail(c, nm, "create", dfd_rc);
        const dfd: i32 = @intCast(dfd_rc);
        const okc = copyData(sfd, dfd, @intCast(st.size), c.st);
        _ = linux.close(dfd);
        if (!okc) return fail(c, nm, "write", 0);
        c.st.files += 1;
        setMeta(c.dfd, nm, &st, false);
        if (st.nlink > 1 and links_ready and rel.len > 0) {
            const copy = std.heap.page_allocator.dupeZ(u8, rel) catch return;
            links.put(key, copy) catch {};
        }
        return;
    }
    if (fmt == S.IFCHR or fmt == S.IFBLK or fmt == S.IFIFO) {
        _ = linux.unlinkat(c.dfd, nm, 0);
        rc = linux.mknodat(c.dfd, nm, st.mode, @intCast(st.rdev));
        if (!sys.ok(rc)) return fail(c, nm, "mknod", rc);
        setMeta(c.dfd, nm, &st, false);
        return;
    }
    // Sockets are runtime-only: skip.
}

/// Copy everything under `src` into `dst`. `skip` = a top-level name to leave out
/// (the mount point of the target itself, if it lives under src).
/// Same as copyTree, for several copies sharing one progress line (update mode).
pub fn copyTreeKeep(src: [*:0]const u8, dst: [*:0]const u8, st: *Stats) bool {
    return copyTreeInner(src, dst, "", st, false);
}

pub fn copyTree(src: [*:0]const u8, dst: [*:0]const u8, skip: []const u8, st: *Stats) bool {
    return copyTreeInner(src, dst, skip, st, true);
}

fn copyTreeInner(src: [*:0]const u8, dst: [*:0]const u8, skip: []const u8, st: *Stats, final: bool) bool {
    links = HardLinks.init(std.heap.page_allocator);
    links_ready = true;
    const sfd = sys.open(src, .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true }, 0) orelse return false;
    defer _ = linux.close(sfd);
    const dfd = sys.open(dst, .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true }, 0) orelse return false;
    defer _ = linux.close(dfd);
    dst_root_fd = dfd;
    eachEntry(sfd, CopyCtx{ .sfd = sfd, .dfd = dfd, .depth = 0, .st = st, .skip = skip, .rel = "" }, copyEnt);
    if (!final) return st.errors == 0;
    // Root directory itself.
    if (only_top == null) _ = linux.fchmod(dfd, 0o755);
    st.bytes = st.total;
    progress(st);
    sys.out("\n");
    return st.errors == 0;
}
