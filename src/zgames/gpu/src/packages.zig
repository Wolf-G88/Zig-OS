//! Ubuntu archive metadata: Release checksums, Packages stanzas, Debian version order,
//! and the Modaliases globs that tie a driver package to PCI IDs.
const std = @import("std");

pub const Pkg = struct {
    name: []const u8 = "",
    version: []const u8 = "",
    filename: []const u8 = "",
    sha256: []const u8 = "",
    size: u64 = 0,
    depends: []const u8 = "",
    modaliases: []const u8 = "",
};

pub const Index = struct {
    items: std.ArrayList(Pkg) = .empty,

    /// Adds every stanza of a Packages file. The text must outlive the index.
    pub fn add(ix: *Index, a: std.mem.Allocator, text: []const u8) !void {
        var stanzas = std.mem.splitSequence(u8, text, "\n\n");
        while (stanzas.next()) |s| {
            var p = Pkg{};
            var lines = std.mem.splitScalar(u8, s, '\n');
            var cur: ?*[]const u8 = null;
            while (lines.next()) |l| {
                if (l.len == 0) continue;
                if (l[0] == ' ' or l[0] == '\t') continue; // continuation (descriptions)
                cur = null;
                const colon = std.mem.indexOfScalar(u8, l, ':') orelse continue;
                const k = l[0..colon];
                const v = std.mem.trim(u8, l[colon + 1 ..], " ");
                if (std.mem.eql(u8, k, "Package")) p.name = v else if (std.mem.eql(u8, k, "Version")) p.version = v else if (std.mem.eql(u8, k, "Filename")) p.filename = v else if (std.mem.eql(u8, k, "SHA256")) p.sha256 = v else if (std.mem.eql(u8, k, "Size")) p.size = std.fmt.parseInt(u64, v, 10) catch 0 else if (std.mem.eql(u8, k, "Depends")) p.depends = v else if (std.mem.eql(u8, k, "Modaliases")) p.modaliases = v;
                _ = &cur;
            }
            if (p.name.len == 0 or p.filename.len == 0) continue;
            // keep only the newest version of each package (updates and security overlap)
            var replaced = false;
            for (ix.items.items) |*q| if (std.mem.eql(u8, q.name, p.name)) {
                if (versionCmp(p.version, q.version) > 0) q.* = p;
                replaced = true;
                break;
            };
            if (!replaced) try ix.items.append(a, p);
        }
    }

    pub fn get(ix: *const Index, name: []const u8) ?*const Pkg {
        for (ix.items.items) |*p| if (std.mem.eql(u8, p.name, name)) return p;
        return null;
    }

    /// The package `name` if its upstream version starts with `ver` (e.g. 595.112.07).
    pub fn getVersionPrefix(ix: *const Index, name: []const u8, ver: []const u8) ?*const Pkg {
        const p = ix.get(name) orelse return null;
        if (!std.mem.startsWith(u8, p.version, ver)) return null;
        return p;
    }
};

/// SHA-256 of `path` from the SHA256 section of a Release file.
pub fn releaseSha256(release: []const u8, path: []const u8) ?[]const u8 {
    const start = std.mem.indexOf(u8, release, "\nSHA256:") orelse return null;
    var lines = std.mem.splitScalar(u8, release[start + 8 ..], '\n');
    _ = lines.next();
    while (lines.next()) |l| {
        if (l.len == 0 or l[0] != ' ') break;
        var f = std.mem.tokenizeScalar(u8, l, ' ');
        const sum = f.next() orelse continue;
        _ = f.next();
        const p = f.next() orelse continue;
        if (std.mem.eql(u8, p, path) and sum.len == 64) return sum;
    }
    return null;
}

/// Version in "name (>= 595.112.07)" of a Depends field (upstream part only).
pub fn depVersion(depends: []const u8, name: []const u8) ?[]const u8 {
    var it = std.mem.splitScalar(u8, depends, ',');
    while (it.next()) |d0| {
        const d = std.mem.trim(u8, d0, " ");
        if (!std.mem.startsWith(u8, d, name)) continue;
        const rest = d[name.len..];
        if (!std.mem.startsWith(u8, std.mem.trimLeft(u8, rest, " "), "(>=")) continue;
        const open = std.mem.indexOf(u8, rest, ">=").?;
        const close = std.mem.indexOfScalar(u8, rest, ')') orelse continue;
        const v = std.mem.trim(u8, rest[open + 2 .. close], " ");
        return v[0 .. std.mem.indexOfScalar(u8, v, '-') orelse v.len];
    }
    return null;
}

/// First dependency whose name starts with `prefix` (e.g. nvidia-firmware-595-595.112.07).
pub fn depName(depends: []const u8, prefix: []const u8) ?[]const u8 {
    var it = std.mem.splitScalar(u8, depends, ',');
    while (it.next()) |d0| {
        const d = std.mem.trim(u8, d0, " ");
        if (!std.mem.startsWith(u8, d, prefix)) continue;
        return d[0 .. std.mem.indexOfAny(u8, d, " (") orelse d.len];
    }
    return null;
}

/// `Modaliases: nvidia(pci:v000010DEd00001E02sv*sd*bc03sc*i*, ...)` against a device's modalias.
pub fn modaliasMatches(field: []const u8, modalias: []const u8) bool {
    if (modalias.len == 0) return false;
    var it = std.mem.tokenizeAny(u8, field, ",() ");
    while (it.next()) |tok| {
        if (!std.mem.startsWith(u8, tok, "pci:")) continue;
        if (globCi(tok, modalias)) return true;
    }
    return false;
}

/// Shell glob with * and ?, ASCII case-insensitive (Ubuntu writes 10DE, sysfs 10de).
fn globCi(pat: []const u8, s: []const u8) bool {
    var p: usize = 0;
    var i: usize = 0;
    var star_p: ?usize = null;
    var star_i: usize = 0;
    while (i < s.len) {
        if (p < pat.len and (pat[p] == '?' or std.ascii.toLower(pat[p]) == std.ascii.toLower(s[i]))) {
            p += 1;
            i += 1;
        } else if (p < pat.len and pat[p] == '*') {
            star_p = p;
            star_i = i;
            p += 1;
        } else if (star_p) |sp| {
            p = sp + 1;
            star_i += 1;
            i = star_i;
        } else return false;
    }
    while (p < pat.len and pat[p] == '*') p += 1;
    return p == pat.len;
}

// ---- Debian version comparison (dpkg's verrevcmp)

fn order(ch: u8) i32 {
    if (std.ascii.isDigit(ch)) return 0;
    if (std.ascii.isAlphabetic(ch)) return ch;
    if (ch == '~') return -1;
    if (ch != 0) return @as(i32, ch) + 256;
    return 0;
}

fn verrevcmp(a: []const u8, b: []const u8) i32 {
    var i: usize = 0;
    var j: usize = 0;
    while (i < a.len or j < b.len) {
        var first_diff: i32 = 0;
        while ((i < a.len and !std.ascii.isDigit(a[i])) or (j < b.len and !std.ascii.isDigit(b[j]))) {
            const ac = order(if (i < a.len) a[i] else 0);
            const bc = order(if (j < b.len) b[j] else 0);
            if (ac != bc) return ac - bc;
            i += 1;
            j += 1;
        }
        while (i < a.len and a[i] == '0') i += 1;
        while (j < b.len and b[j] == '0') j += 1;
        while (i < a.len and std.ascii.isDigit(a[i]) and j < b.len and std.ascii.isDigit(b[j])) {
            if (first_diff == 0) first_diff = @as(i32, a[i]) - @as(i32, b[j]);
            i += 1;
            j += 1;
        }
        if (i < a.len and std.ascii.isDigit(a[i])) return 1;
        if (j < b.len and std.ascii.isDigit(b[j])) return -1;
        if (first_diff != 0) return first_diff;
    }
    return 0;
}

/// >0 if a is newer than b. Handles epoch:upstream-revision.
pub fn versionCmp(a: []const u8, b: []const u8) i32 {
    const ea = if (std.mem.indexOfScalar(u8, a, ':')) |k| (std.fmt.parseInt(i32, a[0..k], 10) catch 0) else 0;
    const eb = if (std.mem.indexOfScalar(u8, b, ':')) |k| (std.fmt.parseInt(i32, b[0..k], 10) catch 0) else 0;
    if (ea != eb) return ea - eb;
    const ra = if (std.mem.indexOfScalar(u8, a, ':')) |k| a[k + 1 ..] else a;
    const rb = if (std.mem.indexOfScalar(u8, b, ':')) |k| b[k + 1 ..] else b;
    const ha = std.mem.lastIndexOfScalar(u8, ra, '-');
    const hb = std.mem.lastIndexOfScalar(u8, rb, '-');
    const r = verrevcmp(if (ha) |k| ra[0..k] else ra, if (hb) |k| rb[0..k] else rb);
    if (r != 0) return r;
    return verrevcmp(if (ha) |k| ra[k + 1 ..] else "", if (hb) |k| rb[k + 1 ..] else "");
}

test "versions" {
    const t = std.testing;
    try t.expect(versionCmp("595.112.07-0ubuntu0.24.04.1", "595.58.03-0ubuntu0.24.04.1") > 0);
    try t.expect(versionCmp("7.0.0-44.44~24.04.1+1", "7.0.0-44.44~24.04.1") > 0);
    try t.expect(versionCmp("1.0~rc1", "1.0") < 0);
    try t.expect(versionCmp("1:0.1", "2.0") > 0);
    try t.expect(versionCmp("25.08", "24.08") > 0);
    try t.expect(versionCmp("24.08", "") > 0);
}

test "modalias" {
    const f = "nvidia(pci:v000010DEd00001E02sv*sd*bc03sc*i*, pci:v000010DEd00002684sv*sd*bc03sc*i*)";
    try std.testing.expect(modaliasMatches(f, "pci:v000010DEd00002684sv00001043sd000088E2bc03sc00i00"));
    try std.testing.expect(modaliasMatches(f, "pci:v000010ded00002684sv00001043sd000088e2bc03sc00i00"));
    try std.testing.expect(!modaliasMatches(f, "pci:v000010DEd00001340sv00001043sd000088E2bc03sc00i00"));
}

test "deps" {
    const d = "linux-image-7.0.0-44-generic | linux-image-unsigned-7.0.0-44-generic, nvidia-kernel-common-595 (<= 595.112.07-1), nvidia-kernel-common-595 (>= 595.112.07)";
    try std.testing.expectEqualStrings("595.112.07", depVersion(d, "nvidia-kernel-common-595").?);
    try std.testing.expectEqualStrings("nvidia-firmware-595-595.112.07", depName("libc6 (>= 2.38), libpciaccess0 (>= 0.10.7), nvidia-firmware-595-595.112.07", "nvidia-firmware-").?);
}
