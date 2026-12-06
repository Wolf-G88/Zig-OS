//! Swap file: create (fallocate + swap header) and turn on at boot.
const std = @import("std");
const sys = @import("sys.zig");
const linux = sys.linux;

const page = 4096;

pub fn create(path: [*:0]const u8, bytes: u64) bool {
    const fd = sys.open(path, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true }, 0o600) orelse return false;
    defer _ = linux.close(fd);
    if (!sys.ok(linux.fallocate(fd, 0, 0, @intCast(bytes)))) {
        _ = linux.unlink(path);
        return false;
    }
    var hdr = [_]u8{0} ** page;
    std.mem.writeInt(u32, hdr[1024..1028], 1, .little); // version
    std.mem.writeInt(u32, hdr[1028..1032], @intCast(bytes / page - 1), .little); // last_page
    std.crypto.random.bytes(hdr[1036..1052]); // uuid
    @memcpy(hdr[1052..1058], "zigswp");
    @memcpy(hdr[page - 10 ..], "SWAPSPACE2");
    if (!sys.ok(linux.pwrite(fd, &hdr, page, 0))) return false;
    _ = linux.fsync(fd);
    return true;
}

/// `zadmin swapon [FILE]` (boot script). Quiet when there is no swap file.
pub fn on(args: []const [*:0]const u8) u8 {
    const path: [*:0]const u8 = if (args.len > 1) args[1] else "/swapfile";
    if (!sys.exists(path)) return 0;
    const rc = linux.syscall2(.swapon, @intFromPtr(path), 0);
    if (!sys.ok(rc) and sys.errno(rc) != .BUSY) {
        sys.eprint("swapon: {s}: {s}\n", .{ std.mem.span(path), @tagName(sys.errno(rc)) });
        return 1;
    }
    return 0;
}
