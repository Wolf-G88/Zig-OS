//! zbuild: the helper steps of the Zig OS ISO build. Runs on the build machine; not on the ISO.
const std = @import("std");
const art = @import("art.zig");
const firmware = @import("firmware.zig");
const modules = @import("modules.zig");

const usage =
    \\zbuild art ART_DIR OUT_DIR                 Wolf's pictures -> the desktop's raw formats
    \\zbuild icon IN.png OUT.bgra                one picture -> a 64x64 desktop icon
    \\zbuild fix-mod-deps FULL PRUNED [DEPFILE]  add back modules that kept modules need
    \\zbuild initrd-mods FULL DEST               copy the boot-critical modules
    \\zbuild pick-firmware SRC DEST              copy the firmware the ISO bundles
    \\
;

pub fn main() !void {
    // short-lived tool: everything is freed at exit
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const args = try std.process.argsAlloc(gpa);
    const cmd = if (args.len > 1) args[1] else "";
    const rest = if (args.len > 2) args[2..] else args[0..0];

    if (std.mem.eql(u8, cmd, "art") and rest.len == 2) {
        try art.convertAll(gpa, rest[0], rest[1]);
    } else if (std.mem.eql(u8, cmd, "icon") and rest.len == 2) {
        try art.convertIcon(gpa, rest[0], rest[1]);
    } else if (std.mem.eql(u8, cmd, "fix-mod-deps") and (rest.len == 2 or rest.len == 3)) {
        try modules.fixDeps(gpa, rest[0], rest[1], if (rest.len == 3) rest[2] else null);
    } else if (std.mem.eql(u8, cmd, "initrd-mods") and rest.len == 2) {
        try modules.copyBootModules(gpa, rest[0], rest[1]);
    } else if (std.mem.eql(u8, cmd, "pick-firmware") and rest.len == 2) {
        try firmware.pick(gpa, rest[0], rest[1]);
    } else {
        std.debug.print("{s}", .{usage});
        std.process.exit(2);
    }
}

test {
    _ = art;
    _ = firmware;
    _ = modules;
}
