//! Tiny reader for Flatpak's appstream.xml.gz (the app catalog Flathub publishes).
//! Keeps only what the store shows: id, name, summary, description, icon, categories,
//! keywords, developer, license, homepage, flatpak ref and Flathub's "verified" flag.
const std = @import("std");

pub const App = struct {
    id: []const u8 = "",
    name: []const u8 = "",
    summary: []const u8 = "",
    desc: []const u8 = "",
    icon: []const u8 = "", // file name inside icons/128x128 (or 64x64)
    cats: []const u8 = "", // ";Office;Utility;"
    keywords: []const u8 = "",
    developer: []const u8 = "",
    license: []const u8 = "",
    homepage: []const u8 = "",
    bundle: []const u8 = "", // app/ID/x86_64/stable
    verified: bool = false,

    pub fn hasCat(self: App, cat: []const u8) bool {
        var buf: [64]u8 = undefined;
        const k = std.fmt.bufPrint(&buf, ";{s};", .{cat}) catch return false;
        return std.mem.indexOf(u8, self.cats, k) != null;
    }
    pub fn branch(self: App) []const u8 {
        const i = std.mem.lastIndexOfScalar(u8, self.bundle, '/') orelse return "stable";
        return self.bundle[i + 1 ..];
    }
};

pub const Catalog = struct {
    arena: std.heap.ArenaAllocator,
    apps: []App,

    pub fn deinit(self: *Catalog) void {
        self.arena.deinit();
        std.heap.c_allocator.destroy(self);
    }
    pub fn find(self: *const Catalog, id: []const u8) ?*const App {
        for (self.apps) |*a| if (std.mem.eql(u8, a.id, id)) return a;
        return null;
    }
};

const Tag = struct { name: []const u8, lang: bool, attrs: []const u8 };

fn attr(attrs: []const u8, key: []const u8) ?[]const u8 {
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, attrs, i, key)) |p| {
        const before_ok = p == 0 or attrs[p - 1] == ' ' or attrs[p - 1] == '\t' or attrs[p - 1] == '\n';
        const after = p + key.len;
        if (before_ok and after + 1 < attrs.len and attrs[after] == '=') {
            const q = attrs[after + 1];
            if (q == '"' or q == '\'') {
                const end = std.mem.indexOfScalarPos(u8, attrs, after + 2, q) orelse return null;
                return attrs[after + 2 .. end];
            }
        }
        i = p + 1;
    }
    return null;
}

/// Append text with XML entities decoded; collapses runs of whitespace.
fn appendText(out: *std.ArrayList(u8), a: std.mem.Allocator, raw: []const u8) void {
    var i: usize = 0;
    while (i < raw.len) {
        const ch = raw[i];
        if (ch == '&') {
            const end = std.mem.indexOfScalarPos(u8, raw, i, ';') orelse {
                out.append(a, ch) catch {};
                i += 1;
                continue;
            };
            const ent = raw[i + 1 .. end];
            if (std.mem.eql(u8, ent, "amp")) out.append(a, '&') catch {} else if (std.mem.eql(u8, ent, "lt")) out.append(a, '<') catch {} else if (std.mem.eql(u8, ent, "gt")) out.append(a, '>') catch {} else if (std.mem.eql(u8, ent, "quot")) out.append(a, '"') catch {} else if (std.mem.eql(u8, ent, "apos")) out.append(a, '\'') catch {} else if (ent.len > 1 and ent[0] == '#') {
                const cp = if (ent[1] == 'x') std.fmt.parseInt(u21, ent[2..], 16) catch 32 else std.fmt.parseInt(u21, ent[1..], 10) catch 32;
                var b: [4]u8 = undefined;
                const n = std.unicode.utf8Encode(cp, &b) catch 0;
                out.appendSlice(a, b[0..n]) catch {};
            }
            i = end + 1;
        } else if (ch == ' ' or ch == '\n' or ch == '\t' or ch == '\r') {
            if (out.items.len > 0 and out.items[out.items.len - 1] != ' ' and out.items[out.items.len - 1] != '\n') out.append(a, ' ') catch {};
            i += 1;
        } else {
            out.append(a, ch) catch {};
            i += 1;
        }
    }
}

fn trimmed(a: std.mem.Allocator, buf: *std.ArrayList(u8)) []const u8 {
    const t = std.mem.trim(u8, buf.items, " \n");
    return a.dupe(u8, t) catch "";
}

/// Parse the whole XML text. Only desktop applications are kept.
pub fn parse(xml: []const u8) !*Catalog {
    const cat = try std.heap.c_allocator.create(Catalog);
    cat.* = .{ .arena = std.heap.ArenaAllocator.init(std.heap.c_allocator), .apps = &.{} };
    const a = cat.arena.allocator();
    var apps: std.ArrayList(App) = .empty;
    var stack: [32]Tag = undefined;
    var depth: usize = 0;
    var cur: App = .{};
    var in_comp = false;
    var comp_depth: usize = 0;
    var keep = false;
    var text: std.ArrayList(u8) = .empty; // text of the current leaf
    var desc: std.ArrayList(u8) = .empty;
    var cats: std.ArrayList(u8) = .empty;
    var kws: std.ArrayList(u8) = .empty;
    var para_depth: usize = 0; // depth of the open <p>/<li> inside <description>, 0 = none
    var lang_depth: usize = 0; // inside an element carrying xml:lang (translation), 0 = none
    var i: usize = 0;
    while (i < xml.len) {
        if (xml[i] != '<') {
            const end = std.mem.indexOfScalarPos(u8, xml, i, '<') orelse xml.len;
            if (in_comp and lang_depth == 0) {
                if (para_depth > 0) appendText(&desc, a, xml[i..end]) else appendText(&text, a, xml[i..end]);
            }
            i = end;
            continue;
        }
        if (std.mem.startsWith(u8, xml[i..], "<!--")) {
            i = (std.mem.indexOfPos(u8, xml, i, "-->") orelse xml.len - 3) + 3;
            continue;
        }
        if (std.mem.startsWith(u8, xml[i..], "<?") or std.mem.startsWith(u8, xml[i..], "<!")) {
            i = (std.mem.indexOfScalarPos(u8, xml, i, '>') orelse xml.len - 1) + 1;
            continue;
        }
        const close = std.mem.indexOfScalarPos(u8, xml, i, '>') orelse break;
        var body = xml[i + 1 .. close];
        i = close + 1;
        if (body.len > 0 and body[0] == '/') {
            // end tag
            if (depth == 0) continue;
            depth -= 1;
            const t = stack[depth];
            const parent = if (depth > 0) stack[depth - 1].name else "";
            if (lang_depth > 0) {
                if (depth + 1 == lang_depth) lang_depth = 0;
                text.clearRetainingCapacity();
                continue;
            }
            if (!in_comp) continue;
            if (depth == comp_depth) {
                // </component>
                in_comp = false;
                if (keep and cur.id.len > 0 and cur.name.len > 0 and cur.bundle.len > 0) {
                    cur.desc = trimmed(a, &desc);
                    cur.cats = a.dupe(u8, cats.items) catch "";
                    cur.keywords = a.dupe(u8, kws.items) catch "";
                    try apps.append(a, cur);
                }
                continue;
            }
            const direct = depth == comp_depth + 1;
            const n = t.name;
            if (para_depth > 0 and depth + 1 == para_depth) {
                // closing <p> or <li>
                while (desc.items.len > 0 and desc.items[desc.items.len - 1] == ' ') desc.items.len -= 1;
                desc.appendSlice(a, if (std.mem.eql(u8, n, "li")) "\n" else "\n\n") catch {};
                para_depth = 0;
            } else if (direct and std.mem.eql(u8, n, "id")) {
                cur.id = trimmed(a, &text);
            } else if (direct and std.mem.eql(u8, n, "name")) {
                cur.name = trimmed(a, &text);
            } else if (direct and std.mem.eql(u8, n, "summary")) {
                cur.summary = trimmed(a, &text);
            } else if (std.mem.eql(u8, n, "developer_name") or (std.mem.eql(u8, n, "name") and std.mem.eql(u8, parent, "developer"))) {
                if (cur.developer.len == 0) cur.developer = trimmed(a, &text);
            } else if (direct and std.mem.eql(u8, n, "project_license")) {
                cur.license = trimmed(a, &text);
            } else if (direct and std.mem.eql(u8, n, "url")) {
                if (std.mem.eql(u8, attr(t.attrs, "type") orelse "", "homepage")) cur.homepage = trimmed(a, &text);
            } else if (direct and std.mem.eql(u8, n, "icon")) {
                if (std.mem.eql(u8, attr(t.attrs, "type") orelse "", "cached")) {
                    const w = attr(t.attrs, "width") orelse "64";
                    if (cur.icon.len == 0 or std.mem.eql(u8, w, "128")) {
                        cur.icon = trimmed(a, &text);
                    }
                }
            } else if (std.mem.eql(u8, n, "category") and std.mem.eql(u8, parent, "categories")) {
                if (cats.items.len == 0) cats.append(a, ';') catch {};
                cats.appendSlice(a, std.mem.trim(u8, text.items, " ")) catch {};
                cats.append(a, ';') catch {};
            } else if (std.mem.eql(u8, n, "keyword")) {
                kws.appendSlice(a, std.mem.trim(u8, text.items, " ")) catch {};
                kws.append(a, ' ') catch {};
            } else if (direct and std.mem.eql(u8, n, "bundle")) {
                if (std.mem.eql(u8, attr(t.attrs, "type") orelse "", "flatpak")) cur.bundle = trimmed(a, &text);
            } else if (std.mem.eql(u8, n, "value")) {
                if (std.mem.eql(u8, attr(t.attrs, "key") orelse "", "flathub::verification::verified") and
                    std.mem.eql(u8, std.mem.trim(u8, text.items, " "), "true")) cur.verified = true;
            }
            text.clearRetainingCapacity();
            continue;
        }
        // start tag
        var self_close = false;
        if (body.len > 0 and body[body.len - 1] == '/') {
            self_close = true;
            body = body[0 .. body.len - 1];
        }
        const sp = std.mem.indexOfAny(u8, body, " \t\n") orelse body.len;
        const name = body[0..sp];
        const attrs = if (sp < body.len) body[sp + 1 ..] else "";
        const lang = attr(attrs, "xml:lang") != null;
        if (self_close) continue;
        if (depth >= stack.len) return error.TooDeep;
        stack[depth] = .{ .name = name, .lang = lang, .attrs = attrs };
        depth += 1;
        if (lang and lang_depth == 0) lang_depth = depth;
        text.clearRetainingCapacity();
        if (std.mem.eql(u8, name, "component") and !in_comp) {
            in_comp = true;
            comp_depth = depth - 1;
            const ty = attr(attrs, "type") orelse "";
            keep = std.mem.eql(u8, ty, "desktop-application") or std.mem.eql(u8, ty, "desktop");
            cur = .{};
            desc.clearRetainingCapacity();
            cats.clearRetainingCapacity();
            kws.clearRetainingCapacity();
            para_depth = 0;
            continue;
        }
        if (in_comp and lang_depth == 0 and para_depth == 0 and (std.mem.eql(u8, name, "p") or std.mem.eql(u8, name, "li"))) {
            // only paragraphs of the component's own <description>
            var under_desc = false;
            var k: usize = depth - 1;
            while (k > comp_depth) : (k -= 1) {
                if (std.mem.eql(u8, stack[k - 1].name, "description") and k - 1 == comp_depth + 1) under_desc = true;
            }
            if (under_desc) {
                para_depth = depth;
                if (std.mem.eql(u8, name, "li")) desc.appendSlice(a, "•  ") catch {};
            }
        }
    }
    std.mem.sort(App, apps.items, {}, struct {
        fn lt(_: void, x: App, y: App) bool {
            return std.ascii.lessThanIgnoreCase(x.name, y.name);
        }
    }.lt);
    cat.apps = apps.items;
    return cat;
}

test "parse" {
    const xml =
        \\<?xml version="1.0"?>
        \\<components origin="flathub"><component type="desktop-application">
        \\<id>org.x.Writer</id><name>Writer</name><name xml:lang="de">Schreiber</name>
        \\<summary>Write &amp; edit</summary><description><p>First <em>para</em>.</p><p xml:lang="de">Nein</p><ul><li>One</li><li>Two</li></ul></description>
        \\<icon type="cached" width="64" height="64">a.png</icon><icon type="cached" width="128" height="128">b.png</icon>
        \\<categories><category>Office</category><category>Utility</category></categories>
        \\<developer id="x"><name>X Corp</name></developer>
        \\<bundle type="flatpak">app/org.x.Writer/x86_64/stable</bundle>
        \\<custom><value key="flathub::verification::verified">true</value></custom>
        \\</component><component type="runtime"><id>r</id><name>R</name><bundle type="flatpak">runtime/r</bundle></component></components>
    ;
    const c = try parse(xml);
    defer c.deinit();
    try std.testing.expectEqual(@as(usize, 1), c.apps.len);
    const a = c.apps[0];
    try std.testing.expectEqualStrings("Writer", a.name);
    try std.testing.expectEqualStrings("Write & edit", a.summary);
    try std.testing.expectEqualStrings("First para.\n\n•  One\n•  Two", a.desc);
    try std.testing.expectEqualStrings("b.png", a.icon);
    try std.testing.expect(a.hasCat("Office"));
    try std.testing.expectEqualStrings("X Corp", a.developer);
    try std.testing.expect(a.verified);
    try std.testing.expectEqualStrings("stable", a.branch());
}
