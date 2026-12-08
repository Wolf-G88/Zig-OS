//! Game Store catalog reader (format 1). The store app uses `parse`; `zig test catalog.zig`
//! checks games.catalog against the rules, so a bad edit fails before it ships.
//!
//! Sections: [store] [tab ID] [action ID] [flatpak APP-ID] [feed ID]; `key = value` lines;
//! `#` comments. Unknown sections or keys are errors (typos must not slip through).
const std = @import("std");

pub const Kind = enum { store, tab, action, flatpak, feed };

pub const Entry = struct {
    kind: Kind,
    id: []const u8,
    line: usize,
    keys: std.ArrayList(Kv) = .empty,

    pub fn get(e: Entry, k: []const u8) ?[]const u8 {
        for (e.keys.items) |kv| if (std.mem.eql(u8, kv.k, k)) return kv.v;
        return null;
    }
};

pub const Kv = struct { k: []const u8, v: []const u8 };

pub const Catalog = struct {
    entries: std.ArrayList(Entry) = .empty,

    pub fn tabs(c: Catalog, out: *std.ArrayList(*const Entry), a: std.mem.Allocator) !void {
        for (c.entries.items) |*e| if (e.kind == .tab) try out.append(a, e);
    }
    /// Entries shown on tab `tab`, in file order.
    pub fn onTab(c: Catalog, tab: []const u8, out: *std.ArrayList(*const Entry), a: std.mem.Allocator) !void {
        for (c.entries.items) |*e| {
            if (e.kind == .store or e.kind == .tab) continue;
            if (std.mem.eql(u8, e.get("tab") orelse "", tab)) try out.append(a, e);
        }
    }
};

const allowed = struct {
    const store = [_][]const u8{ "format", "name", "updated" };
    const tab = [_][]const u8{ "title", "summary" };
    const action = [_][]const u8{ "tab", "title", "summary", "run", "detect", "admin" };
    const flatpak = [_][]const u8{ "tab", "title", "summary", "system", "bring", "needs", "pairs-with" };
    const feed = [_][]const u8{ "tab", "title", "kind", "url", "section" };
};

const tab_ids = [_][]const u8{ "setup", "apps", "emulators", "capture", "news" };

pub const Problem = struct { line: usize, msg: []const u8 };

fn inList(list: []const []const u8, s: []const u8) bool {
    for (list) |x| if (std.mem.eql(u8, x, s)) return true;
    return false;
}

fn keysFor(k: Kind) []const []const u8 {
    return switch (k) {
        .store => &allowed.store,
        .tab => &allowed.tab,
        .action => &allowed.action,
        .flatpak => &allowed.flatpak,
        .feed => &allowed.feed,
    };
}

/// Parses `text` (kept alive by the caller). Problems go to `problems`; the catalog is
/// usable only if there are none.
pub fn parse(a: std.mem.Allocator, text: []const u8, problems: *std.ArrayList(Problem)) !Catalog {
    var c = Catalog{};
    var cur: ?*Entry = null;
    var it = std.mem.splitScalar(u8, text, '\n');
    var ln: usize = 0;
    while (it.next()) |raw| {
        ln += 1;
        const l = std.mem.trim(u8, raw, " \t\r");
        if (l.len == 0 or l[0] == '#') continue;
        if (l[0] == '[') {
            if (l[l.len - 1] != ']') {
                try problems.append(a, .{ .line = ln, .msg = "section line must end with ]" });
                cur = null;
                continue;
            }
            const inner = std.mem.trim(u8, l[1 .. l.len - 1], " ");
            const sp = std.mem.indexOfScalar(u8, inner, ' ');
            const kname = if (sp) |i| inner[0..i] else inner;
            const id = if (sp) |i| std.mem.trim(u8, inner[i + 1 ..], " ") else "";
            const kind = std.meta.stringToEnum(Kind, kname) orelse {
                try problems.append(a, .{ .line = ln, .msg = "unknown section type" });
                cur = null;
                continue;
            };
            if ((kind == .store) != (id.len == 0)) {
                try problems.append(a, .{ .line = ln, .msg = "[store] has no id; every other section needs one" });
            }
            for (c.entries.items) |e| if (e.kind == kind and std.mem.eql(u8, e.id, id))
                try problems.append(a, .{ .line = ln, .msg = "listed twice" });
            try c.entries.append(a, .{ .kind = kind, .id = id, .line = ln });
            cur = &c.entries.items[c.entries.items.len - 1];
            continue;
        }
        const e = cur orelse {
            try problems.append(a, .{ .line = ln, .msg = "line outside any section" });
            continue;
        };
        const eq = std.mem.indexOfScalar(u8, l, '=') orelse {
            try problems.append(a, .{ .line = ln, .msg = "expected key = value" });
            continue;
        };
        const k = std.mem.trim(u8, l[0..eq], " \t");
        const v = std.mem.trim(u8, l[eq + 1 ..], " \t");
        if (!inList(keysFor(e.kind), k)) try problems.append(a, .{ .line = ln, .msg = "unknown key for this section" });
        if (e.get(k) != null) try problems.append(a, .{ .line = ln, .msg = "key given twice" });
        try e.keys.append(a, .{ .k = k, .v = v });
    }
    try check(a, &c, problems);
    return c;
}

fn need(a: std.mem.Allocator, e: *const Entry, k: []const u8, problems: *std.ArrayList(Problem)) !void {
    if ((e.get(k) orelse "").len == 0)
        try problems.append(a, .{ .line = e.line, .msg = try std.fmt.allocPrint(a, "{s} is missing '{s}'", .{ e.id, k }) });
}

fn check(a: std.mem.Allocator, c: *const Catalog, problems: *std.ArrayList(Problem)) !void {
    var have_store = false;
    for (c.entries.items) |*e| switch (e.kind) {
        .store => {
            have_store = true;
            if (!std.mem.eql(u8, e.get("format") orelse "", "1"))
                try problems.append(a, .{ .line = e.line, .msg = "format must be 1" });
        },
        .tab => {
            if (!inList(&tab_ids, e.id)) try problems.append(a, .{ .line = e.line, .msg = "tab must be setup, apps, emulators, capture or news" });
            try need(a, e, "title", problems);
        },
        .action, .flatpak, .feed => {
            try need(a, e, "tab", problems);
            try need(a, e, "title", problems);
            const tab = e.get("tab") orelse "";
            const ok_tab = switch (e.kind) {
                .action => std.mem.eql(u8, tab, "setup"),
                .flatpak => inList(&.{ "apps", "emulators", "capture" }, tab),
                .feed => std.mem.eql(u8, tab, "news"),
                else => false,
            };
            if (!ok_tab) try problems.append(a, .{ .line = e.line, .msg = try std.fmt.allocPrint(a, "{s} cannot go on tab '{s}'", .{ e.id, tab }) });
            switch (e.kind) {
                .action => try need(a, e, "run", problems),
                .flatpak => {
                    try need(a, e, "summary", problems);
                    if (std.mem.count(u8, e.id, ".") < 2 or std.mem.indexOfAny(u8, e.id, " /") != null)
                        try problems.append(a, .{ .line = e.line, .msg = "flatpak id must look like org.example.App" });
                    if (std.mem.eql(u8, tab, "emulators")) {
                        try need(a, e, "system", problems);
                        try need(a, e, "bring", problems); // users bring their own BIOS and games
                    }
                },
                .feed => {
                    try need(a, e, "url", problems);
                    const kind = e.get("kind") orelse "";
                    if (!inList(&.{ "rss", "steam-featured" }, kind)) try problems.append(a, .{ .line = e.line, .msg = "feed kind must be rss or steam-featured" });
                    if (std.mem.eql(u8, kind, "steam-featured")) try need(a, e, "section", problems);
                    if (!std.mem.startsWith(u8, e.get("url") orelse "", "https://")) try problems.append(a, .{ .line = e.line, .msg = "feed url must be https" });
                },
                else => {},
            }
        },
    };
    if (!have_store) try problems.append(a, .{ .line = 0, .msg = "no [store] section" });
}

test "games.catalog follows the rules" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var problems: std.ArrayList(Problem) = .empty;
    const c = try parse(a, @embedFile("games.catalog"), &problems);
    for (problems.items) |p| std.debug.print("games.catalog:{d}: {s}\n", .{ p.line, p.msg });
    try std.testing.expectEqual(@as(usize, 0), problems.items.len);
    var tabs: std.ArrayList(*const Entry) = .empty;
    try c.tabs(&tabs, a);
    try std.testing.expectEqual(@as(usize, 5), tabs.items.len);
    var emus: std.ArrayList(*const Entry) = .empty;
    try c.onTab("emulators", &emus, a);
    try std.testing.expectEqual(@as(usize, 7), emus.items.len);
}

test "rules catch mistakes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var problems: std.ArrayList(Problem) = .empty;
    _ = try parse(a,
        \\[store]
        \\format = 1
        \\[flatpak org.libreoffice.LibreOffice]
        \\tab = office
        \\title = LibreOffice
        \\summary = not a game
        \\[flatpak org.example.Emu]
        \\tab = emulators
        \\title = Emu
        \\summary = x
        \\colour = red
    , &problems);
    // wrong tab, unknown key, emulator without system/bring
    try std.testing.expectEqual(@as(usize, 4), problems.items.len);
}
