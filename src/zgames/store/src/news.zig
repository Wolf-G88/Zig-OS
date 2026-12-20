//! News tab: fetches the feeds listed in games.catalog (RSS, Steam's featured lists) and
//! turns them into simple items (title, link, picture, one line of detail). Runs on a
//! worker thread; libcurl does the downloads.
const std = @import("std");
const curl = @cImport(@cInclude("curl/curl.h"));

pub const Item = struct {
    title: []const u8,
    link: []const u8,
    image: []const u8 = "",
    detail: []const u8 = "",
};

const max_items = 12;

fn writeCb(ptr: [*c]u8, size: usize, n: usize, ud: ?*anyopaque) callconv(.c) usize {
    const ctx: *Sink = @ptrCast(@alignCast(ud));
    ctx.list.appendSlice(ctx.a, ptr[0 .. size * n]) catch return 0;
    if (ctx.list.items.len > 16 << 20) return 0;
    return size * n;
}
const Sink = struct { a: std.mem.Allocator, list: std.ArrayList(u8) = .empty };

var curl_ready = false;

pub fn fetch(a: std.mem.Allocator, url: []const u8) ?[]u8 {
    if (!curl_ready) {
        _ = curl.curl_global_init(curl.CURL_GLOBAL_DEFAULT);
        curl_ready = true;
    }
    const h = curl.curl_easy_init() orelse return null;
    defer curl.curl_easy_cleanup(h);
    const z = a.dupeZ(u8, url) catch return null;
    defer a.free(z);
    var sink = Sink{ .a = a };
    _ = curl.curl_easy_setopt(h, curl.CURLOPT_URL, z.ptr);
    _ = curl.curl_easy_setopt(h, curl.CURLOPT_FOLLOWLOCATION, @as(c_long, 1));
    _ = curl.curl_easy_setopt(h, curl.CURLOPT_FAILONERROR, @as(c_long, 1));
    _ = curl.curl_easy_setopt(h, curl.CURLOPT_CONNECTTIMEOUT, @as(c_long, 15));
    _ = curl.curl_easy_setopt(h, curl.CURLOPT_TIMEOUT, @as(c_long, 40));
    _ = curl.curl_easy_setopt(h, curl.CURLOPT_USERAGENT, "Mozilla/5.0 (X11; Linux x86_64) ZigOS-GameStore/1");
    _ = curl.curl_easy_setopt(h, curl.CURLOPT_ACCEPT_ENCODING, "");
    // ZGAMES_CA: test runs against a local server with its own certificate
    const ca: [*:0]const u8 = if (std.posix.getenv("ZGAMES_CA")) |x| x.ptr else "/etc/ssl/certs/ca-certificates.crt";
    if (std.fs.accessAbsoluteZ(ca, .{})) |_|
        _ = curl.curl_easy_setopt(h, curl.CURLOPT_CAINFO, ca)
    else |_| {}
    _ = curl.curl_easy_setopt(h, curl.CURLOPT_WRITEFUNCTION, writeCb);
    _ = curl.curl_easy_setopt(h, curl.CURLOPT_WRITEDATA, @as(*anyopaque, @ptrCast(&sink)));
    if (curl.curl_easy_perform(h) != curl.CURLE_OK or sink.list.items.len == 0) {
        sink.list.deinit(a);
        return null;
    }
    return sink.list.items;
}

// ---------------------------------------------------------------- RSS

fn between(s: []const u8, open: []const u8, close: []const u8) ?[]const u8 {
    const i = std.mem.indexOf(u8, s, open) orelse return null;
    const rest = s[i + open.len ..];
    // <tag attr="..."> : skip to the end of the opening tag
    const start = if (open[open.len - 1] != '>') (std.mem.indexOfScalar(u8, rest, '>') orelse return null) + 1 else 0;
    const j = std.mem.indexOf(u8, rest[start..], close) orelse return null;
    return rest[start .. start + j];
}

/// Text of an XML element: CDATA unwrapped, the common entities decoded, tags removed.
fn text(a: std.mem.Allocator, raw0: []const u8) []const u8 {
    var raw = std.mem.trim(u8, raw0, " \t\r\n");
    if (std.mem.startsWith(u8, raw, "<![CDATA[") and std.mem.endsWith(u8, raw, "]]>")) raw = raw[9 .. raw.len - 3];
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    var in_tag = false;
    while (i < raw.len) : (i += 1) {
        const ch = raw[i];
        if (in_tag) {
            if (ch == '>') in_tag = false;
            continue;
        }
        if (ch == '<') {
            in_tag = true;
            continue;
        }
        if (ch == '&') {
            const ents = [_][2][]const u8{ .{ "&amp;", "&" }, .{ "&lt;", "<" }, .{ "&gt;", ">" }, .{ "&quot;", "\"" }, .{ "&#39;", "'" }, .{ "&apos;", "'" }, .{ "&#039;", "'" } };
            var hit = false;
            for (ents) |e| if (std.mem.startsWith(u8, raw[i..], e[0])) {
                out.appendSlice(a, e[1]) catch {};
                i += e[0].len - 1;
                hit = true;
                break;
            };
            if (hit) continue;
            // decode HTML entities twice-escaped in RSS (&amp;lt; ...) once more on the next pass
        }
        out.append(a, if (ch == '\n' or ch == '\t' or ch == '\r') ' ' else ch) catch {};
    }
    const t = std.mem.trim(u8, out.items, " ");
    if (std.mem.indexOf(u8, t, "&") != null and std.mem.indexOf(u8, t, ";") != null and !std.mem.eql(u8, t, raw)) return text(a, t);
    return t;
}

fn shortDate(a: std.mem.Allocator, pub_date: []const u8) []const u8 {
    // "Mon, 07 Dec 2026 18:22:01 GMT" -> "07 Dec 2026"
    var it = std.mem.tokenizeAny(u8, pub_date, " ,");
    _ = it.next();
    const d = it.next() orelse return "";
    const m = it.next() orelse return "";
    const y = it.next() orelse return "";
    return std.fmt.allocPrint(a, "{s} {s} {s}", .{ d, m, y }) catch "";
}

pub fn parseRss(a: std.mem.Allocator, xml: []const u8) []Item {
    var list: std.ArrayList(Item) = .empty;
    var rest = xml;
    while (list.items.len < max_items) {
        const i = std.mem.indexOf(u8, rest, "<item") orelse break;
        const j = std.mem.indexOf(u8, rest[i..], "</item>") orelse break;
        const item = rest[i .. i + j];
        rest = rest[i + j + 7 ..];
        const title_raw = between(item, "<plainTitle>", "</plainTitle>") orelse between(item, "<title", "</title>") orelse continue;
        const link = text(a, between(item, "<link>", "</link>") orelse "");
        var image: []const u8 = "";
        if (between(item, "<imageurl>", "</imageurl>")) |u| image = text(a, u);
        if (image.len == 0) if (std.mem.indexOf(u8, item, "url=\"")) |k| {
            // <media:content url=".."> / <enclosure url="..">
            const s = item[k + 5 ..];
            if (std.mem.indexOfScalar(u8, s, '"')) |e| image = s[0..e];
        };
        if (image.len == 0) if (between(item, "<description>", "</description>")) |d| {
            const dd = text(a, d);
            _ = dd;
            if (std.mem.indexOf(u8, d, "src=")) |k| {
                const s = d[k + 4 ..];
                const q = if (s.len > 0 and (s[0] == '"' or s[0] == '\'')) s[0] else ' ';
                const body = if (q == ' ') s else s[1..];
                const e = std.mem.indexOfAny(u8, body, "\"' &") orelse body.len;
                image = body[0..e];
            }
        };
        var detail: []const u8 = "";
        if (between(item, "<price>", "</price>")) |p| detail = text(a, p);
        if (between(item, "<pubDate>", "</pubDate>")) |p| {
            const d = shortDate(a, text(a, p));
            detail = if (detail.len > 0) (std.fmt.allocPrint(a, "{s}  ·  {s}", .{ d, detail }) catch d) else d;
        }
        if (link.len == 0) continue;
        list.append(a, .{ .title = text(a, title_raw), .link = link, .image = image, .detail = detail }) catch {};
    }
    return list.items;
}

// ---------------------------------------------------------------- Steam featured lists

pub fn parseSteam(a: std.mem.Allocator, json: []const u8, section: []const u8) []Item {
    var list: std.ArrayList(Item) = .empty;
    const v = std.json.parseFromSliceLeaky(std.json.Value, a, json, .{}) catch return list.items;
    if (v != .object) return list.items;
    const sec = v.object.get(section) orelse return list.items;
    if (sec != .object) return list.items;
    const items = sec.object.get("items") orelse return list.items;
    if (items != .array) return list.items;
    for (items.array.items) |it| {
        if (list.items.len >= max_items) break;
        if (it != .object) continue;
        const o = it.object;
        const name = if (o.get("name")) |n| (if (n == .string) n.string else "") else "";
        const id: i64 = if (o.get("id")) |n| (if (n == .integer) n.integer else 0) else 0;
        if (name.len == 0 or id == 0) continue;
        var dup = false;
        for (list.items) |x| if (std.mem.eql(u8, x.title, name)) {
            dup = true;
        };
        if (dup) continue;
        const img = if (o.get("header_image")) |n| (if (n == .string) n.string else "") else "";
        var detail: []const u8 = "";
        const price: i64 = if (o.get("final_price")) |n| (if (n == .integer) n.integer else -1) else -1;
        const cur = if (o.get("currency")) |n| (if (n == .string) n.string else "") else "";
        const disc: i64 = if (o.get("discount_percent")) |n| (if (n == .integer) n.integer else 0) else 0;
        if (price == 0) {
            detail = "Free";
        } else if (price > 0) {
            const sym = if (std.mem.eql(u8, cur, "USD")) "$" else if (std.mem.eql(u8, cur, "EUR")) "€" else if (std.mem.eql(u8, cur, "GBP")) "£" else "";
            detail = if (disc > 0)
                (std.fmt.allocPrint(a, "{s}{d}.{d:0>2}  ·  {d}% off", .{ sym, @as(u64, @intCast(@divTrunc(price, 100))), @as(u64, @intCast(@mod(price, 100))), disc }) catch "")
            else
                (std.fmt.allocPrint(a, "{s}{d}.{d:0>2}", .{ sym, @as(u64, @intCast(@divTrunc(price, 100))), @as(u64, @intCast(@mod(price, 100))) }) catch "");
        }
        if (std.mem.eql(u8, section, "coming_soon") and detail.len == 0) detail = "Coming soon";
        list.append(a, .{
            .title = name,
            .link = std.fmt.allocPrint(a, "https://store.steampowered.com/app/{d}/", .{id}) catch continue,
            .image = img,
            .detail = detail,
        }) catch {};
    }
    return list.items;
}

test "rss" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const xml =
        \\<rss><channel><title>itch</title>
        \\<item><title><![CDATA[Star Fox &amp; Co]]></title><plainTitle>Star Fox &amp; Co</plainTitle>
        \\<link>https://x.itch.io/sf</link><imageurl>https://img.itch.zone/a.png</imageurl>
        \\<pubDate>Mon, 07 Dec 2026 18:22:01 GMT</pubDate><price>$4.99</price></item>
        \\<item><title>Second</title><link>https://b</link><description>&lt;img src="https://i/b.jpg"&gt; text</description></item>
        \\</channel></rss>
    ;
    const items = parseRss(a, xml);
    try std.testing.expectEqual(@as(usize, 2), items.len);
    try std.testing.expectEqualStrings("Star Fox & Co", items[0].title);
    try std.testing.expectEqualStrings("https://img.itch.zone/a.png", items[0].image);
    try std.testing.expectEqualStrings("07 Dec 2026  ·  $4.99", items[0].detail);
}

test "steam" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const j =
        \\{"coming_soon":{"id":"cat_comingsoon","items":[{"id":123,"name":"Space Game","final_price":1999,"currency":"USD","discount_percent":0,"header_image":"https://s/h.jpg"},
        \\{"id":124,"name":"Free Thing","final_price":0,"currency":"USD"}]}}
    ;
    const items = parseSteam(a, j, "coming_soon");
    try std.testing.expectEqual(@as(usize, 2), items.len);
    try std.testing.expectEqualStrings("$19.99", items[0].detail);
    try std.testing.expectEqualStrings("https://store.steampowered.com/app/123/", items[0].link);
    try std.testing.expectEqualStrings("Free", items[1].detail);
}
