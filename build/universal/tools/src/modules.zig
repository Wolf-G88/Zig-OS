//! Kernel module selection, driven by depmod's modules.dep.
const std = @import("std");
const files = @import("files.zig");
const Allocator = std.mem.Allocator;
const Set = std.StringHashMapUnmanaged(void);
/// module path -> its space-separated dependency list, in file order
const Deps = std.StringArrayHashMapUnmanaged([]const u8);

/// Everything under these goes into the initramfs, plus whatever it depends on.
const boot_prefixes = [_][]const u8{
    "kernel/drivers/usb/storage/",              "kernel/drivers/usb/host/",
    "kernel/drivers/ata/",                      "kernel/drivers/nvme/",
    "kernel/drivers/mmc/",                      "kernel/drivers/memstick/",
    "kernel/drivers/hid/",                      "kernel/fs/isofs/",
    "kernel/fs/exfat/",                         "kernel/fs/ntfs3/",
    "kernel/fs/nls/",                           "kernel/drivers/cdrom/",
    "kernel/drivers/scsi/sr_mod",               "kernel/drivers/scsi/virtio_scsi",
    "kernel/drivers/block/virtio_blk",          "kernel/drivers/misc/cardreader/",
    "kernel/drivers/input/serio/",              "kernel/drivers/input/keyboard/",
    "kernel/drivers/usb/common/",               "kernel/drivers/usb/core/",
    "kernel/drivers/scsi/scsi_mod",             "kernel/drivers/scsi/sd_mod",
    "kernel/drivers/pinctrl/intel/",            "kernel/drivers/mfd/intel-lpss",
    "kernel/drivers/i2c/busses/i2c-designware",
};

fn parseDeps(gpa: Allocator, text: []const u8) !Deps {
    var deps: Deps = .empty;
    var lines = std.mem.tokenizeScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        try deps.put(gpa, std.mem.trim(u8, line[0..colon], " \t"), line[colon + 1 ..]);
    }
    return deps;
}

fn list(deps: []const u8) std.mem.TokenIterator(u8, .any) {
    return std.mem.tokenizeAny(u8, deps, " \t\r");
}

/// "x.ko.zst" and "x.ko" are the same module.
fn plain(path: []const u8) []const u8 {
    return if (std.mem.endsWith(u8, path, ".zst")) path[0 .. path.len - 4] else path;
}

/// Adds back every module that a kept module depends on (pruning dropped e.g. rc-core,
/// which i915 needs through cec).
pub fn fixDeps(gpa: Allocator, full: []const u8, pruned: []const u8, dep_file: ?[]const u8) !void {
    var src = try std.fs.cwd().openDir(full, .{});
    defer src.close();
    var dst = try std.fs.cwd().openDir(pruned, .{});
    defer dst.close();
    const text = if (dep_file) |p|
        try std.fs.cwd().readFileAlloc(gpa, p, 64 << 20)
    else
        try src.readFileAlloc(gpa, "modules.dep", 64 << 20);
    const deps = try parseDeps(gpa, text);

    var have: Set = .empty;
    var kernel = try dst.openDir("kernel", .{ .iterate = true });
    defer kernel.close();
    var walker = try kernel.walk(gpa);
    defer walker.deinit();
    while (try walker.next()) |e| {
        if (e.kind == .directory) continue;
        try have.put(gpa, plain(try std.fmt.allocPrint(gpa, "kernel/{s}", .{e.path})), {});
    }

    var added: usize = 0;
    var changed = true;
    while (changed) {
        changed = false;
        for (deps.keys(), deps.values()) |module, needs| {
            if (!have.contains(plain(module))) continue;
            var it = list(needs);
            while (it.next()) |d| {
                if (have.contains(plain(d))) continue;
                try files.copy(src, dst, d);
                try have.put(gpa, plain(d), {});
                added += 1;
                changed = true;
                try files.print("added {s}\n", .{d});
            }
        }
    }
    try files.print("{d} modules added\n", .{added});
}

fn want(gpa: Allocator, deps: *const Deps, wanted: *Set, module: []const u8) !void {
    if ((try wanted.getOrPut(gpa, module)).found_existing) return;
    var it = list(deps.get(module) orelse return);
    while (it.next()) |d| try want(gpa, deps, wanted, d);
}

fn selectBoot(gpa: Allocator, deps: *const Deps) !Set {
    var wanted: Set = .empty;
    for (deps.keys()) |module| {
        for (boot_prefixes) |p| {
            if (std.mem.startsWith(u8, module, p)) {
                try want(gpa, deps, &wanted, module);
                break;
            }
        }
    }
    return wanted;
}

/// Copies the boot-critical modules and their dependencies for the initramfs.
/// Both folders are .../lib/modules/VERSION.
pub fn copyBootModules(gpa: Allocator, full: []const u8, dest: []const u8) !void {
    var src = try std.fs.cwd().openDir(full, .{});
    defer src.close();
    var dst = try std.fs.cwd().makeOpenPath(dest, .{});
    defer dst.close();
    const deps = try parseDeps(gpa, try src.readFileAlloc(gpa, "modules.dep", 64 << 20));
    const wanted = try selectBoot(gpa, &deps);
    var it = wanted.keyIterator();
    while (it.next()) |m| try files.copy(src, dst, m.*);
    for ([_][]const u8{ "modules.builtin", "modules.builtin.modinfo", "modules.order" }) |f| {
        try files.copy(src, dst, f);
    }
    try files.print("initrd modules: {d}\n", .{wanted.count()});
}

test "boot modules bring their dependencies, and only those" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const deps = try parseDeps(arena.allocator(),
        \\kernel/drivers/ata/ahci.ko.zst: kernel/lib/a.ko.zst
        \\kernel/lib/a.ko.zst: kernel/lib/b.ko.zst
        \\kernel/lib/b.ko.zst:
        \\kernel/sound/snd.ko.zst: kernel/lib/b.ko.zst
        \\
    );
    const got = try selectBoot(arena.allocator(), &deps);
    try std.testing.expectEqual(3, got.count());
    try std.testing.expect(got.contains("kernel/lib/b.ko.zst"));
    try std.testing.expect(!got.contains("kernel/sound/snd.ko.zst"));
}
