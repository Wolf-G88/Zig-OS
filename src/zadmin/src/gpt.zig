//! GPT partition tables: read the old one, write a fresh one (EFI + root).
const std = @import("std");
const sys = @import("sys.zig");
const linux = sys.linux;

pub const BLKRRPART: u32 = 0x125F;
pub const BLKSSZGET: u32 = 0x1268;
pub const BLKGETSIZE64: u32 = 0x80081272;
pub const BLKFLSBUF: u32 = 0x1261;

pub const Guid = [16]u8;

pub const type_esp = parseGuid("C12A7328-F81F-11D2-BA4B-00A0C93EC93B");
pub const type_linux_root_x86_64 = parseGuid("4F68BCE3-E8CD-4DB1-96E7-FBCAF984B709");
pub const type_linux_data = parseGuid("0FC63DAF-8483-4772-8E79-3D69D8477DE4");

fn hexByte(s: []const u8) u8 {
    return std.fmt.parseInt(u8, s, 16) catch 0;
}

/// "AABBCCDD-EEFF-GGHH-IIJJ-KKLLMMNNOOPP" -> on-disk mixed-endian bytes.
pub fn parseGuid(comptime s: []const u8) Guid {
    @setEvalBranchQuota(10000);
    var g: Guid = undefined;
    const d1 = [_]usize{ 6, 4, 2, 0 }; // first group little-endian
    for (d1, 0..) |off, i| g[i] = hexByte(s[off .. off + 2]);
    g[4] = hexByte(s[11..13]);
    g[5] = hexByte(s[9..11]);
    g[6] = hexByte(s[16..18]);
    g[7] = hexByte(s[14..16]);
    g[8] = hexByte(s[19..21]);
    g[9] = hexByte(s[21..23]);
    var i: usize = 0;
    while (i < 6) : (i += 1) g[10 + i] = hexByte(s[24 + i * 2 .. 26 + i * 2]);
    return g;
}

/// Bytes -> "aabbccdd-eeff-..." (lowercase, what the kernel's PARTUUID= wants).
pub fn fmtGuid(g: Guid, buf: []u8) []const u8 {
    return std.fmt.bufPrint(buf, "{x:0>2}{x:0>2}{x:0>2}{x:0>2}-{x:0>2}{x:0>2}-{x:0>2}{x:0>2}-{x:0>2}{x:0>2}-{x:0>2}{x:0>2}{x:0>2}{x:0>2}{x:0>2}{x:0>2}", .{
        g[3], g[2], g[1], g[0], g[5], g[4], g[7], g[6], g[8], g[9], g[10], g[11], g[12], g[13], g[14], g[15],
    }) catch "";
}

pub fn randomGuid() Guid {
    var g: Guid = undefined;
    std.crypto.random.bytes(&g);
    g[7] = (g[7] & 0x0f) | 0x40; // version 4
    g[8] = (g[8] & 0x3f) | 0x80; // RFC 4122 variant
    return g;
}

pub const Part = struct {
    type_guid: Guid,
    guid: Guid,
    first: u64,
    last: u64, // inclusive
    name: []const u8,
    num: u32 = 0, // partition number (1-based), filled by read()
    attrs: u64 = 0, // bit 2 = legacy BIOS bootable (syslinux gptmbr looks for it)
};

/// Boot code for sector 0 (legacy BIOS), set by the installer on the universal edition.
/// Mark the protective MBR entry active (old BIOS-only PCs need it).
pub var mark_active: bool = false;
pub var boot_code: ?[]const u8 = null;

pub const Disk = struct {
    fd: i32,
    sector: u64,
    sectors: u64,

    pub fn open(path: [*:0]const u8, writable: bool) ?Disk {
        const fd = sys.open(path, .{ .ACCMODE = if (writable) .RDWR else .RDONLY, .CLOEXEC = true }, 0) orelse return null;
        var ss: u32 = 512;
        _ = linux.ioctl(fd, BLKSSZGET, @intFromPtr(&ss));
        var bytes: u64 = 0;
        if (!sys.ok(linux.ioctl(fd, BLKGETSIZE64, @intFromPtr(&bytes)))) {
            // Regular file (tests): use its size.
            var st: linux.Stat = undefined;
            _ = linux.fstat(fd, &st);
            bytes = @intCast(st.size);
        }
        if (ss == 0) ss = 512;
        return .{ .fd = fd, .sector = ss, .sectors = bytes / ss };
    }

    pub fn close(d: *Disk) void {
        _ = linux.close(d.fd);
    }

    pub fn readAt(d: *Disk, lba: u64, buf: []u8) bool {
        const rc = linux.pread(d.fd, buf.ptr, buf.len, @intCast(lba * d.sector));
        return sys.ok(rc) and rc == buf.len;
    }

    pub fn writeAt(d: *Disk, lba: u64, buf: []const u8) bool {
        const rc = linux.pwrite(d.fd, buf.ptr, buf.len, @intCast(lba * d.sector));
        return sys.ok(rc) and rc == buf.len;
    }
};

const n_entries = 128;
const entry_size = 128;
const entries_bytes = n_entries * entry_size;

/// Read the partitions of an existing GPT (empty if there is none).
pub fn read(d: *Disk, out: []Part, names: [][36]u8) usize {
    const hdr = std.heap.page_allocator.alloc(u8, d.sector) catch return 0;
    defer std.heap.page_allocator.free(hdr);
    if (!d.readAt(1, hdr)) return 0;
    if (!std.mem.eql(u8, hdr[0..8], "EFI PART")) return 0;
    const ent_lba = std.mem.readInt(u64, hdr[72..80], .little);
    const count = @min(std.mem.readInt(u32, hdr[80..84], .little), 256);
    const esz = std.mem.readInt(u32, hdr[84..88], .little);
    if (esz < 128 or esz > 1024) return 0;
    const total = std.mem.alignForward(usize, count * esz, d.sector);
    const ents = std.heap.page_allocator.alloc(u8, total) catch return 0;
    defer std.heap.page_allocator.free(ents);
    if (!d.readAt(ent_lba, ents)) return 0;
    var n: usize = 0;
    var i: usize = 0;
    while (i < count and n < out.len) : (i += 1) {
        const e = ents[i * esz ..][0..128];
        if (std.mem.allEqual(u8, e[0..16], 0)) continue;
        var nm = &names[n];
        var k: usize = 0;
        while (k < 36) : (k += 1) {
            const c = std.mem.readInt(u16, e[56 + k * 2 ..][0..2], .little);
            nm[k] = if (c == 0) 0 else if (c < 128) @intCast(c) else '?';
            if (c == 0) break;
        }
        out[n] = .{
            .type_guid = e[0..16].*,
            .guid = e[16..32].*,
            .first = std.mem.readInt(u64, e[32..40], .little),
            .last = std.mem.readInt(u64, e[40..48], .little),
            .name = std.mem.sliceTo(nm, 0),
            .num = @intCast(i + 1),
        };
        n += 1;
    }
    return n;
}

fn putName(e: []u8, name: []const u8) void {
    for (name, 0..) |c, k| {
        if (k >= 36) break;
        std.mem.writeInt(u16, e[56 + k * 2 ..][0..2], c, .little);
    }
}

fn header(buf: []u8, my: u64, alt: u64, first_usable: u64, last_usable: u64, disk_guid: Guid, ent_lba: u64, ent_crc: u32) void {
    @memset(buf, 0);
    @memcpy(buf[0..8], "EFI PART");
    std.mem.writeInt(u32, buf[8..12], 0x00010000, .little);
    std.mem.writeInt(u32, buf[12..16], 92, .little);
    std.mem.writeInt(u64, buf[24..32], my, .little);
    std.mem.writeInt(u64, buf[32..40], alt, .little);
    std.mem.writeInt(u64, buf[40..48], first_usable, .little);
    std.mem.writeInt(u64, buf[48..56], last_usable, .little);
    @memcpy(buf[56..72], &disk_guid);
    std.mem.writeInt(u64, buf[72..80], ent_lba, .little);
    std.mem.writeInt(u32, buf[80..84], n_entries, .little);
    std.mem.writeInt(u32, buf[84..88], entry_size, .little);
    std.mem.writeInt(u32, buf[88..92], ent_crc, .little);
    const crc = std.hash.Crc32.hash(buf[0..92]);
    std.mem.writeInt(u32, buf[16..20], crc, .little);
}

pub const Layout = struct { esp: Part, root: Part };

/// Plan: 1 MiB aligned, ESP of `esp_mib`, root = the rest.
pub fn plan(d: *Disk, esp_mib: u64) ?Layout {
    const align_s = (1024 * 1024) / d.sector;
    const ent_sectors = entries_bytes / d.sector;
    const last_usable = d.sectors - 2 - ent_sectors;
    const esp_first = align_s;
    const esp_last = esp_first + esp_mib * align_s - 1;
    const root_first = esp_last + 1;
    const root_last = (last_usable + 1) / align_s * align_s - 1;
    if (root_last <= root_first + 1024 * align_s) return null; // need > 1 GiB
    return .{
        .esp = .{ .type_guid = type_esp, .guid = randomGuid(), .first = esp_first, .last = esp_last, .name = "EFI System" },
        .root = .{ .type_guid = type_linux_root_x86_64, .guid = randomGuid(), .first = root_first, .last = root_last, .name = "zigos-root" },
    };
}

/// Write protective MBR + primary and backup GPT with the given partitions.
pub fn write(d: *Disk, parts: []const Part) bool {
    const a = std.heap.page_allocator;
    const ss = d.sector;
    const ent_sectors = entries_bytes / ss;
    const last = d.sectors - 1;
    const first_usable = 2 + ent_sectors;
    const last_usable = last - 1 - ent_sectors;

    const ents = a.alloc(u8, entries_bytes) catch return false;
    defer a.free(ents);
    @memset(ents, 0);
    for (parts, 0..) |p, i| {
        const e = ents[i * entry_size ..][0..entry_size];
        @memcpy(e[0..16], &p.type_guid);
        @memcpy(e[16..32], &p.guid);
        std.mem.writeInt(u64, e[32..40], p.first, .little);
        std.mem.writeInt(u64, e[40..48], p.last, .little);
        std.mem.writeInt(u64, e[48..56], p.attrs, .little);
        putName(e, p.name);
    }
    const ent_crc = std.hash.Crc32.hash(ents);
    const disk_guid = randomGuid();

    const blk = a.alloc(u8, ss) catch return false;
    defer a.free(blk);

    // Wipe the first MiB (old MBR/GPT/boot code) and the last MiB (old backup GPT).
    const zero = a.alloc(u8, 1024 * 1024) catch return false;
    defer a.free(zero);
    @memset(zero, 0);
    const mib_s = (1024 * 1024) / ss;
    if (!d.writeAt(0, zero)) return false;
    if (!d.writeAt(d.sectors - mib_s, zero)) return false;

    // Protective MBR.
    @memset(blk, 0);
    if (boot_code) |bc| @memcpy(blk[0..@min(bc.len, 440)], bc[0..@min(bc.len, 440)]);
    const pe = blk[446..462];
    if (mark_active) pe[0] = 0x80;
    pe[1] = 0x00;
    pe[2] = 0x02;
    pe[4] = 0xEE;
    pe[5] = 0xFF;
    pe[6] = 0xFF;
    pe[7] = 0xFF;
    std.mem.writeInt(u32, pe[8..12], 1, .little);
    std.mem.writeInt(u32, pe[12..16], @intCast(@min(d.sectors - 1, 0xFFFFFFFF)), .little);
    blk[510] = 0x55;
    blk[511] = 0xAA;
    if (!d.writeAt(0, blk)) return false;

    // Primary: header LBA 1, entries LBA 2. Backup: entries before the last LBA, header at last.
    if (!d.writeAt(2, ents)) return false;
    header(blk, 1, last, first_usable, last_usable, disk_guid, 2, ent_crc);
    if (!d.writeAt(1, blk)) return false;
    if (!d.writeAt(last - ent_sectors, ents)) return false;
    header(blk, last, 1, first_usable, last_usable, disk_guid, last - ent_sectors, ent_crc);
    if (!d.writeAt(last, blk)) return false;

    // Clear old filesystem signatures at the start of each new partition.
    for (parts) |p| _ = d.writeAt(p.first, zero);
    _ = linux.fsync(d.fd);
    return true;
}

/// Ask the kernel to re-read the table. Retries while udev-less devtmpfs settles.
pub fn reread(d: *Disk) bool {
    _ = linux.ioctl(d.fd, BLKFLSBUF, 0);
    var i: usize = 0;
    while (i < 10) : (i += 1) {
        if (sys.ok(linux.ioctl(d.fd, BLKRRPART, 0))) return true;
        sys.sleepMs(500);
    }
    return false;
}
