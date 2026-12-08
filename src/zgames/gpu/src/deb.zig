//! Just enough of a .deb reader to unpack Ubuntu's driver packages without dpkg:
//! ar archive -> data.tar.{zst,xz,gz} -> files under one folder.
const std = @import("std");

pub const Error = error{ NotDeb, NoData, BadPath, UnsupportedCompression } || std.mem.Allocator.Error;

/// The data.tar.* member of a .deb: name and bytes.
fn dataMember(d: []const u8) Error!struct { name: []const u8, data: []const u8 } {
    if (!std.mem.startsWith(u8, d, "!<arch>\n")) return error.NotDeb;
    var off: usize = 8;
    while (off + 60 <= d.len) {
        const hdr = d[off .. off + 60];
        const name = std.mem.trimRight(u8, std.mem.trimRight(u8, hdr[0..16], " "), "/");
        const size = std.fmt.parseInt(usize, std.mem.trim(u8, hdr[48..58], " "), 10) catch return error.NotDeb;
        off += 60;
        if (off + size > d.len) return error.NotDeb;
        if (std.mem.startsWith(u8, name, "data.tar")) return .{ .name = name, .data = d[off .. off + size] };
        off += size + (size & 1);
    }
    return error.NoData;
}

pub fn gunzip(a: std.mem.Allocator, data: []const u8) ![]u8 {
    var in: std.Io.Reader = .fixed(data);
    var buf: [std.compress.flate.max_window_len]u8 = undefined;
    var dz: std.compress.flate.Decompress = .init(&in, .gzip, &buf);
    return dz.reader.allocRemaining(a, .unlimited);
}

fn decompress(a: std.mem.Allocator, name: []const u8, data: []const u8) ![]u8 {
    var in: std.Io.Reader = .fixed(data);
    if (std.mem.endsWith(u8, name, ".zst")) {
        const buf = try a.alloc(u8, std.compress.zstd.default_window_len + std.compress.zstd.block_size_max);
        defer a.free(buf);
        var dz: std.compress.zstd.Decompress = .init(&in, buf, .{});
        return dz.reader.allocRemaining(a, .unlimited);
    }
    if (std.mem.endsWith(u8, name, ".gz")) return gunzip(a, data);
    if (std.mem.endsWith(u8, name, ".xz")) {
        var fbs = std.io.fixedBufferStream(data);
        var dz = try std.compress.xz.decompress(a, fbs.reader());
        defer dz.deinit();
        return dz.reader().readAllAlloc(a, std.math.maxInt(usize));
    }
    if (std.mem.eql(u8, name, "data.tar")) return a.dupe(u8, data);
    return error.UnsupportedCompression;
}

fn safeRel(p: []const u8) bool {
    if (p.len == 0 or p[0] == '/') return false;
    var it = std.mem.splitScalar(u8, p, '/');
    while (it.next()) |part| if (std.mem.eql(u8, part, "..")) return false;
    return true;
}

/// Writes every regular file (and symlink) whose path starts with `prefix` into `dest`:
/// with `flatten` as dest/<basename>, else as dest/<path after prefix>. Returns files written.
pub fn extract(a: std.mem.Allocator, deb_bytes: []const u8, prefix: []const u8, dest: []const u8, flatten: bool) !usize {
    const m = try dataMember(deb_bytes);
    const tar = try decompress(a, m.name, m.data);
    defer a.free(tar);
    var in: std.Io.Reader = .fixed(tar);
    var name_buf: [std.fs.max_path_bytes]u8 = undefined;
    var link_buf: [std.fs.max_path_bytes]u8 = undefined;
    var it: std.tar.Iterator = .init(&in, .{ .file_name_buffer = &name_buf, .link_name_buffer = &link_buf });
    var count: usize = 0;
    var root = try std.fs.cwd().makeOpenPath(dest, .{});
    defer root.close();
    while (try it.next()) |f| {
        const path = if (std.mem.startsWith(u8, f.name, "./")) f.name[2..] else f.name;
        if (!std.mem.startsWith(u8, path, prefix)) continue;
        const rel = if (flatten) std.fs.path.basename(path) else path[prefix.len..];
        if (!safeRel(rel)) continue;
        switch (f.kind) {
            .file => {
                if (std.fs.path.dirname(rel)) |dn| try root.makePath(dn);
                var file = try root.createFile(rel, .{ .mode = if (f.mode & 0o111 != 0) 0o755 else 0o644 });
                defer file.close();
                var wbuf: [64 * 1024]u8 = undefined;
                var w = file.writer(&wbuf);
                try it.streamRemaining(f, &w.interface);
                try w.interface.flush();
                count += 1;
            },
            .sym_link => {
                if (std.fs.path.dirname(rel)) |dn| try root.makePath(dn);
                // links that leave the folder (kernel headers point into other packages) are skipped
                if (f.link_name.len == 0 or f.link_name[0] == '/' or std.mem.indexOf(u8, f.link_name, "..") != null) continue;
                root.deleteFile(rel) catch {};
                root.symLink(f.link_name, rel, .{}) catch {};
            },
            else => {},
        }
    }
    return count;
}

test "safe paths" {
    try std.testing.expect(safeRel("nvidia/595/gsp.bin"));
    try std.testing.expect(!safeRel("../etc/passwd"));
    try std.testing.expect(!safeRel("/etc/passwd"));
}
