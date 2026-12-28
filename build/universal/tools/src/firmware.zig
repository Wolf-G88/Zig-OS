//! Picks the firmware the universal ISO bundles (Wi-Fi, Bluetooth, Intel graphics, audio,
//! Ethernet) from an extracted linux-firmware tree. The Drivers panel fetches the rest online.
const std = @import("std");
const files = @import("files.zig");
const Allocator = std.mem.Allocator;
const startsWith = std.mem.startsWith;

const keep_dirs = [_][]const u8{
    "rtw88",            "rtw89",          "rtlwifi",        "rtl_bt",
    "rtl_nic",          "realtek",        "brcm",           "cypress",
    "qca",              "ath9k_htc",      "ath3k",          "ath6k",
    "ath10k/QCA6174",   "ath10k/QCA9377", "ath10k/QCA988X", "ath10k/QCA9887",
    "ath10k/QCA9888",   "ath11k/QCA6390", "ath11k/WCN6855", "ath11k/QCA2066",
    "ath11k/QCA6698AQ", "ath12k/WCN7850", "i915",           "xe",
    "intel/sof",        "intel/sof-tplg", "radeon",
};
const keep_prefixes = [_][]const u8{
    "regulatory.db",   "ar3k/",            "ath3k",           "htc_",
    "mt7",             "rt2",              "rt3",             "rt7",
    "intel/ibt-",      "iwlwifi-",         "intel/iwlwifi/",  "mediatek/BT_",
    "mediatek/WIFI_",  "mediatek/mt7925/", "mediatek/mt7920", "mediatek/mt7921",
    "mediatek/mt7922", "mediatek/mt76",
};
const drop_prefixes = [_][]const u8{
    "mediatek/mt7915", "mediatek/mt7916", "mediatek/mt7996", "mediatek/mt7981",
    "mediatek/mt7986", "mediatek/mt7622", "mediatek/mt8",
};

fn wanted(rel: []const u8) bool {
    for (drop_prefixes) |p| if (startsWith(u8, rel, p)) return false;
    for (keep_dirs) |d| {
        if (startsWith(u8, rel, d) and (rel.len == d.len or rel[d.len] == '/')) return true;
    }
    for (keep_prefixes) |p| if (startsWith(u8, rel, p)) return true;
    return isMediatekChipFile(rel);
}

/// mediatek/mt7NNN<lowercase or _>.bin, directly in the mediatek folder
fn isMediatekChipFile(rel: []const u8) bool {
    const p = "mediatek/mt7";
    if (!startsWith(u8, rel, p) or rel.len < p.len + 3) return false;
    for (rel[p.len..][0..3]) |c| if (!std.ascii.isDigit(c)) return false;
    var i = p.len + 3;
    while (i < rel.len and (std.ascii.isLower(rel[i]) or rel[i] == '_')) i += 1;
    return startsWith(u8, rel[i..], ".bin");
}

const Ucode = struct { chip: []const u8, api: u32 };

/// "iwlwifi-<chip>-<api>.ucode[.zst]" -> path up to the chip name, and the API version
fn parseUcode(rel: []const u8) ?Ucode {
    const name = std.mem.lastIndexOf(u8, rel, "iwlwifi-") orelse return null;
    const end = std.mem.indexOfPos(u8, rel, name, ".ucode") orelse return null;
    const dash = std.mem.lastIndexOfScalar(u8, rel[0..end], '-') orelse return null;
    if (dash < name + "iwlwifi-".len) return null;
    const api = std.fmt.parseInt(u32, rel[dash + 1 .. end], 10) catch return null;
    return .{ .chip = rel[0..dash], .api = api };
}

pub fn pick(gpa: Allocator, src_path: []const u8, dst_path: []const u8) !void {
    var src = try std.fs.cwd().openDir(src_path, .{ .iterate = true });
    defer src.close();
    var dst = try std.fs.cwd().makeOpenPath(dst_path, .{ .iterate = true });
    defer dst.close();

    const Entry = struct { path: []const u8, link: bool };
    var picked: std.ArrayList(Entry) = .empty;
    var newest: std.StringHashMapUnmanaged(u32) = .empty;
    var walker = try src.walk(gpa);
    defer walker.deinit();
    while (try walker.next()) |e| {
        if (e.kind == .directory or !wanted(e.path)) continue;
        // links to folders are left out
        if (e.kind == .sym_link) {
            if (src.statFile(e.path)) |st| {
                if (st.kind == .directory) continue;
            } else |err| if (err != error.FileNotFound) return err;
        }
        const path = try gpa.dupe(u8, e.path);
        try picked.append(gpa, .{ .path = path, .link = e.kind == .sym_link });
        if (parseUcode(path)) |u| {
            const g = try newest.getOrPut(gpa, u.chip);
            if (!g.found_existing or u.api > g.value_ptr.*) g.value_ptr.* = u.api;
        }
    }

    var copied: usize = 0;
    var links: std.ArrayList([]const u8) = .empty;
    for (picked.items) |e| {
        // Intel Wi-Fi: only the newest API version of each chip's ucode
        if (parseUcode(e.path)) |u| if (u.api != newest.get(u.chip).?) continue;
        if (e.link) {
            if (std.fs.path.dirname(e.path)) |d| try dst.makePath(d);
            var buf: [std.fs.max_path_bytes]u8 = undefined;
            try dst.symLink(try src.readLink(e.path, &buf), e.path, .{});
            try links.append(gpa, e.path);
        } else {
            try files.copy(src, dst, e.path);
            copied += 1;
        }
    }
    // links whose target was not kept
    for (links.items) |l| {
        dst.access(l, .{}) catch |err| switch (err) {
            error.FileNotFound => try dst.deleteFile(l),
            else => return err,
        };
    }
    try files.print("files {d}\n", .{copied});
}

test wanted {
    for ([_][]const u8{ "rtw88/a.bin", "i915/x.bin.zst", "mediatek/mt7650e.bin", "mediatek/mt7925/x", "regulatory.db.p7s", "rt2870.bin" }) |p|
        try std.testing.expect(wanted(p));
    for ([_][]const u8{ "rtw88x/a.bin", "mediatek/mt7981_wa.bin", "mediatek/mt8173/x", "mediatek/mt7988/i2p5ge/x.bin", "amdgpu/a.bin", "ath10k/QCA4019/a" }) |p|
        try std.testing.expect(!wanted(p));
}

test parseUcode {
    const u = parseUcode("intel/iwlwifi/iwlwifi-so-a0-gf-a0-89.ucode.zst").?;
    try std.testing.expectEqualStrings("intel/iwlwifi/iwlwifi-so-a0-gf-a0", u.chip);
    try std.testing.expectEqual(89, u.api);
    try std.testing.expectEqual(null, parseUcode("iwlwifi-so-a0-gf-a0.pnvm"));
}
