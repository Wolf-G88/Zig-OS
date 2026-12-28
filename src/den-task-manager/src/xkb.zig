//! Reads the keyboard layout a Wayland desktop hands out: which key gives
//! which symbol. Only as much of the format as a search box needs.
const std = @import("std");
const Self = @This();

/// Up to two layouts with four levels each.
syms: [256][2][4]u16 = @splat(@splat(@splat(0))),

const Name = struct { []const u8, u16 };
const names = [_]Name{
    .{ "BackSpace", 0xff08 }, .{ "Tab", 0xff09 },         .{ "Return", 0xff0d },     .{ "Escape", 0xff1b },      .{ "Home", 0xff50 },       .{ "Left", 0xff51 },
    .{ "Up", 0xff52 },        .{ "Right", 0xff53 },       .{ "Down", 0xff54 },       .{ "Prior", 0xff55 },       .{ "Next", 0xff56 },       .{ "End", 0xff57 },
    .{ "KP_Enter", 0xff8d },  .{ "F5", 0xffc2 },          .{ "Delete", 0xffff },     .{ "space", ' ' },          .{ "exclam", '!' },        .{ "quotedbl", '"' },
    .{ "numbersign", '#' },   .{ "dollar", '$' },         .{ "percent", '%' },       .{ "ampersand", '&' },      .{ "apostrophe", '\'' },   .{ "parenleft", '(' },
    .{ "parenright", ')' },   .{ "asterisk", '*' },       .{ "plus", '+' },          .{ "comma", ',' },          .{ "minus", '-' },         .{ "period", '.' },
    .{ "slash", '/' },        .{ "colon", ':' },          .{ "semicolon", ';' },     .{ "less", '<' },           .{ "equal", '=' },         .{ "greater", '>' },
    .{ "question", '?' },     .{ "at", '@' },             .{ "bracketleft", '[' },   .{ "backslash", '\\' },     .{ "bracketright", ']' },  .{ "asciicircum", '^' },
    .{ "underscore", '_' },   .{ "grave", '`' },          .{ "braceleft", '{' },     .{ "bar", '|' },            .{ "braceright", '}' },    .{ "asciitilde", '~' },
    .{ "adiaeresis", 0xe4 },  .{ "odiaeresis", 0xf6 },    .{ "udiaeresis", 0xfc },   .{ "Adiaeresis", 0xc4 },    .{ "Odiaeresis", 0xd6 },   .{ "Udiaeresis", 0xdc },
    .{ "ssharp", 0xdf },      .{ "eacute", 0xe9 },        .{ "egrave", 0xe8 },       .{ "agrave", 0xe0 },        .{ "ccedilla", 0xe7 },     .{ "ugrave", 0xf9 },
    .{ "aring", 0xe5 },       .{ "Aring", 0xc5 },         .{ "ae", 0xe6 },           .{ "AE", 0xc6 },            .{ "oslash", 0xf8 },       .{ "Oslash", 0xd8 },
    .{ "ntilde", 0xf1 },      .{ "Ntilde", 0xd1 },        .{ "KP_Home", 0xff50 },    .{ "KP_Left", 0xff51 },     .{ "KP_Up", 0xff52 },      .{ "KP_Right", 0xff53 },
    .{ "KP_Down", 0xff54 },   .{ "KP_Prior", 0xff55 },    .{ "KP_Next", 0xff56 },    .{ "KP_End", 0xff57 },      .{ "KP_Delete", 0xffff },  .{ "KP_Decimal", '.' },
    .{ "KP_Divide", '/' },    .{ "KP_Multiply", '*' },    .{ "KP_Subtract", '-' },   .{ "KP_Add", '+' },
};

fn sym(n: []const u8) u16 {
    if (n.len == 1) return n[0];
    if (n.len == 4 and std.mem.startsWith(u8, n, "KP_")) return n[3];
    for (names) |x| if (std.mem.eql(u8, x[0], n)) return x[1];
    return 0;
}

pub fn parse(k: *Self, t: []const u8) void {
    k.syms = @splat(@splat(@splat(0)));
    var codes: std.AutoHashMapUnmanaged(u32, u8) = .empty;
    defer codes.deinit(std.heap.c_allocator);
    const mid = std.mem.indexOf(u8, t, "xkb_symbols") orelse return;
    // <AD01> = 24;
    var i: usize = 0;
    while (std.mem.indexOfScalarPos(u8, t[0..mid], i, '<')) |a| {
        const b = std.mem.indexOfScalarPos(u8, t[0..mid], a, '>') orelse break;
        i = b + 1;
        const rest = std.mem.trimLeft(u8, t[i..mid], " \t");
        if (b - a - 1 > 4 or rest.len == 0 or rest[0] != '=') continue;
        const v = std.mem.trimLeft(u8, rest[1..], " \t");
        const e = std.mem.indexOfNone(u8, v, "0123456789") orelse continue;
        const n = std.fmt.parseInt(u8, v[0..e], 10) catch continue;
        codes.put(std.heap.c_allocator, key(t[a + 1 .. b]), n) catch return;
    }
    // key <AD01> { [ q, Q ] };  or  symbols[Group1]= [ q, Q ], actions[Group1]= [ ... ]
    i = mid;
    while (std.mem.indexOfPos(u8, t, i, "key <")) |a| {
        const b = std.mem.indexOfScalarPos(u8, t, a, '>') orelse break;
        const open = std.mem.indexOfScalarPos(u8, t, b, '{') orelse break;
        const close = std.mem.indexOfScalarPos(u8, t, open, '}') orelse break;
        i = close;
        const code = codes.get(if (b - a - 5 <= 4) key(t[a + 5 .. b]) else continue) orelse continue;
        const body = t[open + 1 .. close];
        var o: usize = 0;
        var grp: usize = 0;
        var skip = false;
        while (std.mem.indexOfScalarPos(u8, body, o, '[')) |s| {
            const e = std.mem.indexOfScalarPos(u8, body, s, ']') orelse break;
            defer o = e + 1;
            const list = std.mem.trim(u8, body[s + 1 .. e], " \t\n");
            if (s > 0 and std.ascii.isAlphabetic(body[s - 1])) {
                skip = !std.mem.endsWith(u8, body[0..s], "symbols");
                continue;
            }
            if (skip or grp == 2) {
                skip = false;
                continue;
            }
            var it = std.mem.splitScalar(u8, list, ',');
            for (0..4) |lvl| k.syms[code][grp][lvl] = sym(std.mem.trim(u8, it.next() orelse break, " \t\n"));
            grp += 1;
        }
    }
}
fn key(n: []const u8) u32 {
    var v: u32 = 0;
    for (n) |c| v = v << 8 | c;
    return v;
}

pub fn lookup(k: *const Self, code: u32, group: u32, mods: u32) u32 {
    if (code > 255) return 0;
    var s = k.syms[code][@min(group, 1)];
    if (s[0] == 0) s = k.syms[code][0]; // a layout this file can't spell falls back to the first
    const shift = mods & 1 != 0;
    const caps = mods & 2 != 0;
    const num = mods & 0x10 != 0;
    const o: usize = if (mods & 0x80 != 0 and s[2] != 0) 2 else 0;
    const a = s[o];
    const b = if (s[o + 1] != 0) s[o + 1] else a;
    if (a >= 0xff50 and a <= 0xffff and b >= '*' and b <= '9') return if (num != shift) b else a;
    const letter = a != b and (a < 128 and std.ascii.isAlphabetic(@intCast(a)) or a >= 0xe0 and a < 0x100);
    return if (shift != (caps and letter)) b else a;
}

test "reads a layout the way xkbcommon writes it" {
    var k: Self = .{};
    k.parse(
        \\xkb_keymap { xkb_keycodes "x" { minimum = 8; <AD01> = 24; <AE01> = 10; <KP7> = 79; };
        \\xkb_symbols "y" { key <AD01> { [ q, Q ] };
        \\ key <AE01> { type= "FOUR", symbols[Group1]= [ 1, exclam ], actions[Group1]= [ NoAction(), x ], symbols[Group2]= [ ampersand, 1 ] };
        \\ key <KP7> { [ KP_Home, KP_7 ] }; }; };
    );
    try std.testing.expectEqual('q', k.lookup(24, 0, 0));
    try std.testing.expectEqual('Q', k.lookup(24, 0, 1));
    try std.testing.expectEqual('q', k.lookup(24, 0, 3));
    try std.testing.expectEqual('!', k.lookup(10, 0, 1));
    try std.testing.expectEqual('&', k.lookup(10, 1, 0));
    try std.testing.expectEqual('7', k.lookup(79, 0, 16));
    try std.testing.expectEqual(0xff50, k.lookup(79, 0, 0));
}
