//! UEFI boot entries through efivarfs (Boot####, BootOrder). No efibootmgr needed.
const std = @import("std");
const sys = @import("sys.zig");
const gpt = @import("gpt.zig");
const linux = sys.linux;

pub const vars = "/sys/firmware/efi/efivars";
const global = "8be4df61-93ca-11d2-aa0d-00e098032b8c";
const FS_IOC_GETFLAGS: u32 = 0x80086601;
const FS_IOC_SETFLAGS: u32 = 0x40086602;
const FS_IMMUTABLE_FL: u32 = 0x10;
const attrs_nv_bs_rt: u32 = 0x7;

pub fn available() bool {
    return sys.exists("/sys/firmware/efi");
}

pub fn mountVars() bool {
    if (!available()) return false;
    if (sys.exists(vars ++ "/BootOrder-" ++ global)) return true;
    _ = linux.mount("efivarfs", vars, "efivarfs", linux.MS.NOSUID | linux.MS.NODEV | linux.MS.NOEXEC, 0);
    return sys.exists(vars);
}

fn varPath(buf: []u8, name: []const u8) [*:0]const u8 {
    return sys.zfmt(buf, vars ++ "/{s}-" ++ global, .{name});
}

fn mutable(path: [*:0]const u8) void {
    const fd = sys.open(path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0) orelse return;
    defer _ = linux.close(fd);
    var flags: u32 = 0;
    if (!sys.ok(linux.ioctl(fd, FS_IOC_GETFLAGS, @intFromPtr(&flags)))) return;
    if (flags & FS_IMMUTABLE_FL == 0) return;
    flags &= ~FS_IMMUTABLE_FL;
    _ = linux.ioctl(fd, FS_IOC_SETFLAGS, @intFromPtr(&flags));
}

/// Read a variable's data (without the 4 attribute bytes).
fn readVar(name: []const u8, buf: []u8) ?[]u8 {
    var pb: [160]u8 = undefined;
    const d = sys.readFile(varPath(&pb, name), buf) orelse return null;
    if (d.len < 4) return null;
    return d[4..];
}

fn writeVar(name: []const u8, data: []const u8) bool {
    var pb: [160]u8 = undefined;
    const path = varPath(&pb, name);
    mutable(path);
    var buf: [4096]u8 = undefined;
    if (data.len + 4 > buf.len) return false;
    std.mem.writeInt(u32, buf[0..4], attrs_nv_bs_rt, .little);
    @memcpy(buf[4 .. 4 + data.len], data);
    // efivarfs needs the whole variable in one write().
    const fd = sys.open(path, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true }, 0o644) orelse return false;
    defer _ = linux.close(fd);
    const rc = linux.write(fd, &buf, data.len + 4);
    return sys.ok(rc);
}

fn deleteVar(name: []const u8) void {
    var pb: [160]u8 = undefined;
    const path = varPath(&pb, name);
    mutable(path);
    _ = linux.unlink(path);
}

fn utf16(out: []u8, s: []const u8) usize {
    var n: usize = 0;
    for (s) |c| {
        out[n] = c;
        out[n + 1] = 0;
        n += 2;
    }
    out[n] = 0;
    out[n + 1] = 0;
    return n + 2;
}

pub const Entry = struct {
    num: u16,
    desc: [64]u8,
    desc_len: usize,
    part_guid: ?gpt.Guid,
};

/// Parse Boot####: description and the partition GUID of its HD() device path node.
fn parseEntry(num: u16) ?Entry {
    var nb: [16]u8 = undefined;
    const name = std.fmt.bufPrint(&nb, "Boot{X:0>4}", .{num}) catch return null;
    var buf: [4096]u8 = undefined;
    const d = readVar(name, &buf) orelse return null;
    if (d.len < 6) return null;
    const fpl = std.mem.readInt(u16, d[4..6], .little);
    var e = Entry{ .num = num, .desc = undefined, .desc_len = 0, .part_guid = null };
    var i: usize = 6;
    while (i + 1 < d.len) : (i += 2) {
        const c = std.mem.readInt(u16, d[i..][0..2], .little);
        if (c == 0) {
            i += 2;
            break;
        }
        if (e.desc_len < e.desc.len) {
            e.desc[e.desc_len] = if (c < 128) @intCast(c) else '?';
            e.desc_len += 1;
        }
    }
    const end = @min(d.len, i + fpl);
    while (i + 4 <= end) {
        const t = d[i];
        const st = d[i + 1];
        const len = std.mem.readInt(u16, d[i + 2 ..][0..2], .little);
        if (len < 4) break;
        if (t == 4 and st == 1 and len >= 42 and i + 42 <= end and d[i + 41] == 2) e.part_guid = d[i + 24 ..][0..16].*;
        if (t == 0x7f) break;
        i += len;
    }
    return e;
}

pub fn bootOrder(out: []u16) usize {
    var buf: [1024]u8 = undefined;
    const d = readVar("BootOrder", &buf) orelse return 0;
    var n: usize = 0;
    var i: usize = 0;
    while (i + 1 < d.len and n < out.len) : (i += 2) {
        out[n] = std.mem.readInt(u16, d[i..][0..2], .little);
        n += 1;
    }
    return n;
}

fn setBootOrder(list: []const u16) bool {
    var buf: [1024]u8 = undefined;
    for (list, 0..) |v, i| std.mem.writeInt(u16, buf[i * 2 ..][0..2], v, .little);
    return writeVar("BootOrder", buf[0 .. list.len * 2]);
}

/// Every existing Boot#### number (from efivarfs file names).
fn listEntries(out: []u16) usize {
    const fd = sys.open(vars, .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true }, 0) orelse return 0;
    defer _ = linux.close(fd);
    var buf: [8192]u8 = undefined;
    var n: usize = 0;
    while (true) {
        const rc = linux.getdents64(fd, &buf, buf.len);
        if (!sys.ok(rc) or rc == 0) break;
        var off: usize = 0;
        while (off < rc) {
            const ent: *align(1) linux.dirent64 = @ptrCast(&buf[off]);
            const nm = std.mem.sliceTo(@as([*:0]u8, @ptrCast(&buf[off + 19])), 0);
            off += ent.reclen;
            if (nm.len == 8 + 1 + 36 and std.mem.startsWith(u8, nm, "Boot") and std.mem.endsWith(u8, nm, global)) {
                const v = std.fmt.parseInt(u16, nm[4..8], 16) catch continue;
                if (n < out.len) {
                    out[n] = v;
                    n += 1;
                }
            }
        }
    }
    return n;
}

/// Remove boot entries that point at partitions that no longer exist
/// (e.g. the old Lubuntu "ubuntu" entry) or at an older Zig OS install.
pub fn removeStale(stale_guids: []const gpt.Guid, log: *const fn ([]const u8) void) void {
    var nums: [128]u16 = undefined;
    const n = listEntries(&nums);
    var order: [128]u16 = undefined;
    var on = bootOrder(&order);
    for (nums[0..n]) |num| {
        const e = parseEntry(num) orelse continue;
        const desc = e.desc[0..e.desc_len];
        // only entries for partitions of the disk being erased; a "Zig OS" (or any other)
        // entry for another drive stays, so several drives can each keep their own system
        var stale = false;
        if (e.part_guid) |g| {
            for (stale_guids) |s| if (std.mem.eql(u8, &g, &s)) {
                stale = true;
            };
        }
        if (!stale) continue;
        var lb: [128]u8 = undefined;
        log(std.fmt.bufPrint(&lb, "  removing old boot entry Boot{X:0>4} \"{s}\"\n", .{ num, desc }) catch "");
        var nb: [16]u8 = undefined;
        deleteVar(std.fmt.bufPrint(&nb, "Boot{X:0>4}", .{num}) catch continue);
        var j: usize = 0;
        while (j < on) {
            if (order[j] == num) {
                std.mem.copyForwards(u16, order[j .. on - 1], order[j + 1 .. on]);
                on -= 1;
            } else j += 1;
        }
    }
    _ = setBootOrder(order[0..on]);
}

/// Create "Zig OS" -> \EFI\ZIGOS\ZIGOS.EFI on the given ESP, first in BootOrder.
pub fn addEntry(part_num: u32, esp: gpt.Part, loader: []const u8, options: []const u8) ?u16 {
    return addEntryNamed("Zig OS", part_num, esp, loader, options);
}

pub fn addEntryNamed(desc: []const u8, part_num: u32, esp: gpt.Part, loader: []const u8, options: []const u8) ?u16 {
    var nums: [128]u16 = undefined;
    const n = listEntries(&nums);
    var num: u16 = 0;
    search: while (num < 0xffff) : (num += 1) {
        for (nums[0..n]) |x| if (x == num) continue :search;
        break;
    }

    var d: [2048]u8 = undefined;
    var i: usize = 0;
    std.mem.writeInt(u32, d[0..4], 1, .little); // LOAD_OPTION_ACTIVE
    i = 6;
    i += utf16(d[i..], desc);
    const fp_start = i;
    // HD(part, GPT, guid, start, size)
    d[i] = 4;
    d[i + 1] = 1;
    std.mem.writeInt(u16, d[i + 2 ..][0..2], 42, .little);
    std.mem.writeInt(u32, d[i + 4 ..][0..4], part_num, .little);
    std.mem.writeInt(u64, d[i + 8 ..][0..8], esp.first, .little);
    std.mem.writeInt(u64, d[i + 16 ..][0..8], esp.last - esp.first + 1, .little);
    @memcpy(d[i + 24 .. i + 40], &esp.guid);
    d[i + 40] = 2; // GPT
    d[i + 41] = 2; // GUID signature
    i += 42;
    // File(\EFI\ZIGOS\ZIGOS.EFI)
    var pathb: [256]u8 = undefined;
    const plen = utf16(&pathb, loader);
    d[i] = 4;
    d[i + 1] = 4;
    std.mem.writeInt(u16, d[i + 2 ..][0..2], @intCast(4 + plen), .little);
    @memcpy(d[i + 4 .. i + 4 + plen], pathb[0..plen]);
    i += 4 + plen;
    // End
    d[i] = 0x7f;
    d[i + 1] = 0xff;
    d[i + 2] = 4;
    d[i + 3] = 0;
    i += 4;
    std.mem.writeInt(u16, d[4..6], @intCast(i - fp_start), .little);
    // Optional data: kernel command line in UTF-16 (the Linux EFI stub reads it).
    i += utf16(d[i..], options);

    var nb: [16]u8 = undefined;
    if (!writeVar(std.fmt.bufPrint(&nb, "Boot{X:0>4}", .{num}) catch return null, d[0..i])) return null;

    var order: [128]u16 = undefined;
    const on = bootOrder(order[1..]);
    order[0] = num;
    var k: usize = 1;
    var out: [129]u16 = undefined;
    out[0] = num;
    var m: usize = 1;
    while (k <= on) : (k += 1) if (order[k] != num) {
        out[m] = order[k];
        m += 1;
    };
    if (!setBootOrder(out[0..m])) return null;
    return num;
}

/// The "Zig OS" entry that points at this EFI partition, if there is one.
pub fn findZigEntry(esp_guid: gpt.Guid) ?u16 {
    var nums: [128]u16 = undefined;
    const n = listEntries(&nums);
    for (nums[0..n]) |num| {
        const e = parseEntry(num) orelse continue;
        const g = e.part_guid orelse continue;
        if (std.mem.eql(u8, &g, &esp_guid) and std.mem.eql(u8, e.desc[0..e.desc_len], "Zig OS")) return num;
    }
    return null;
}

/// Remove every other boot entry that points at OUR EFI partition. Some firmware (Acer/Insyde)
/// makes its own entries for loaders it finds there and names them "ubuntu" or "Linpus Lite".
/// Entries for other disks, network boot and the firmware's own menus have no HD() node on
/// this partition and are left alone.
pub fn removeOthersOnEsp(esp_guid: gpt.Guid, keep: u16, log: *const fn ([]const u8) void) void {
    var nums: [128]u16 = undefined;
    const n = listEntries(&nums);
    var order: [128]u16 = undefined;
    var on = bootOrder(&order);
    var changed = false;
    for (nums[0..n]) |num| {
        if (num == keep) continue;
        const e = parseEntry(num) orelse continue;
        const g = e.part_guid orelse continue;
        if (!std.mem.eql(u8, &g, &esp_guid)) continue;
        var lb: [128]u8 = undefined;
        log(std.fmt.bufPrint(&lb, "  removing extra boot entry Boot{X:0>4} \"{s}\"\n", .{ num, e.desc[0..e.desc_len] }) catch "");
        var nb: [16]u8 = undefined;
        deleteVar(std.fmt.bufPrint(&nb, "Boot{X:0>4}", .{num}) catch continue);
        changed = true;
        var j: usize = 0;
        while (j < on) {
            if (order[j] == num) {
                std.mem.copyForwards(u16, order[j .. on - 1], order[j + 1 .. on]);
                on -= 1;
            } else j += 1;
        }
    }
    if (changed) _ = setBootOrder(order[0..on]);
}
