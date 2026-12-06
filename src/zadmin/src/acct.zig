//! Accounts: /etc/passwd, /etc/shadow, /etc/group, password hashing (bcrypt).
//! Every function takes a `root` prefix so the installer can edit /mnt/target/etc.
//!
//! Zig OS rules (Wolf): a password is optional. An empty shadow field means
//! "no password": the account logs in automatically and `zoo` asks a y/n question.
const std = @import("std");
const sys = @import("sys.zig");
const linux = sys.linux;

pub const gpa = std.heap.page_allocator;
const bcrypt = std.crypto.pwhash.bcrypt;

pub const admin_group = "wheel";
/// Groups a desktop user needs for sound, screen, input, removable disks.
pub const user_groups = [_][]const u8{ "wheel", "audio", "video", "input", "render", "seat", "netdev", "bluetooth", "plugdev", "users" };

/// A colon-separated text database (passwd, shadow, group).
pub const Db = struct {
    lines: std.ArrayList([]const u8) = .empty,

    pub fn load(root: []const u8, name: []const u8) Db {
        var db = Db{};
        var pb: [512]u8 = undefined;
        const path = sys.zfmt(&pb, "{s}/etc/{s}", .{ root, name });
        const buf = gpa.alloc(u8, 256 * 1024) catch return db;
        const data = sys.readFile(path, buf) orelse return db;
        var it = std.mem.splitScalar(u8, data, '\n');
        while (it.next()) |l| {
            if (l.len == 0) continue;
            db.lines.append(gpa, l) catch {};
        }
        return db;
    }

    pub fn save(db: *Db, root: []const u8, name: []const u8, mode: linux.mode_t) bool {
        var out: std.ArrayList(u8) = .empty;
        for (db.lines.items) |l| {
            out.appendSlice(gpa, l) catch return false;
            out.append(gpa, '\n') catch return false;
        }
        var pb: [512]u8 = undefined;
        const path = std.fmt.bufPrint(&pb, "{s}/etc/{s}", .{ root, name }) catch return false;
        return sys.writeFileAtomic(path, out.items, mode);
    }

    pub fn find(db: *Db, key: []const u8) ?usize {
        for (db.lines.items, 0..) |l, i| {
            if (std.mem.eql(u8, field(l, 0), key)) return i;
        }
        return null;
    }

    pub fn get(db: *Db, key: []const u8, idx: usize) ?[]const u8 {
        const i = db.find(key) orelse return null;
        return field(db.lines.items[i], idx);
    }

    /// Replace field `idx` of the line for `key`.
    pub fn set(db: *Db, key: []const u8, idx: usize, value: []const u8) bool {
        const i = db.find(key) orelse return false;
        var out: std.ArrayList(u8) = .empty;
        var it = std.mem.splitScalar(u8, db.lines.items[i], ':');
        var n: usize = 0;
        while (it.next()) |f| : (n += 1) {
            if (n > 0) out.append(gpa, ':') catch return false;
            out.appendSlice(gpa, if (n == idx) value else f) catch return false;
        }
        db.lines.items[i] = out.items;
        return true;
    }

    pub fn add(db: *Db, line: []const u8) void {
        const copy = gpa.dupe(u8, line) catch return;
        db.lines.append(gpa, copy) catch {};
    }

    pub fn remove(db: *Db, key: []const u8) void {
        const i = db.find(key) orelse return;
        _ = db.lines.orderedRemove(i);
    }

    /// group file: add `user` to the member list of `group`.
    pub fn addMember(db: *Db, group: []const u8, user: []const u8) void {
        const members = db.get(group, 3) orelse return;
        if (hasMember(members, user)) return;
        const v = if (members.len == 0)
            gpa.dupe(u8, user) catch return
        else
            std.fmt.allocPrint(gpa, "{s},{s}", .{ members, user }) catch return;
        _ = db.set(group, 3, v);
    }

    pub fn removeMemberEverywhere(db: *Db, user: []const u8) void {
        var names: std.ArrayList([]const u8) = .empty;
        for (db.lines.items) |l| names.append(gpa, field(l, 0)) catch {};
        for (names.items) |g| {
            const members = db.get(g, 3) orelse continue;
            if (!hasMember(members, user)) continue;
            var out: std.ArrayList(u8) = .empty;
            var it = std.mem.splitScalar(u8, members, ',');
            while (it.next()) |m| {
                if (m.len == 0 or std.mem.eql(u8, m, user)) continue;
                if (out.items.len > 0) out.append(gpa, ',') catch {};
                out.appendSlice(gpa, m) catch {};
            }
            _ = db.set(g, 3, out.items);
        }
    }
};

pub fn field(line: []const u8, idx: usize) []const u8 {
    var it = std.mem.splitScalar(u8, line, ':');
    var n: usize = 0;
    while (it.next()) |f| : (n += 1) if (n == idx) return f;
    return "";
}

pub fn hasMember(members: []const u8, user: []const u8) bool {
    var it = std.mem.splitScalar(u8, members, ',');
    while (it.next()) |m| if (std.mem.eql(u8, m, user)) return true;
    return false;
}

pub const User = struct {
    name: []const u8,
    uid: u32,
    gid: u32,
    home: []const u8,
    shell: []const u8,
};

pub fn userFromLine(l: []const u8) ?User {
    return .{
        .name = field(l, 0),
        .uid = std.fmt.parseInt(u32, field(l, 2), 10) catch return null,
        .gid = std.fmt.parseInt(u32, field(l, 3), 10) catch return null,
        .home = field(l, 5),
        .shell = field(l, 6),
    };
}

pub fn userByName(root: []const u8, name: []const u8) ?User {
    var db = Db.load(root, "passwd");
    const i = db.find(name) orelse return null;
    return userFromLine(db.lines.items[i]);
}

pub fn userByUid(root: []const u8, uid: u32) ?User {
    const db = Db.load(root, "passwd");
    for (db.lines.items) |l| {
        const u = userFromLine(l) orelse continue;
        if (u.uid == uid) return u;
    }
    return null;
}

/// The stored hash for a user. "" = no password. null = no shadow entry.
pub fn shadowHash(root: []const u8, name: []const u8) ?[]const u8 {
    var db = Db.load(root, "shadow");
    return db.get(name, 1);
}

pub fn isAdmin(root: []const u8, name: []const u8) bool {
    var db = Db.load(root, "group");
    const members = db.get(admin_group, 3) orelse return false;
    return hasMember(members, name);
}

/// Supplementary groups of a user (for setgroups).
pub fn groupsOf(root: []const u8, name: []const u8, primary: u32, out: []u32) usize {
    const db = Db.load(root, "group");
    var n: usize = 0;
    out[0] = primary;
    n = 1;
    for (db.lines.items) |l| {
        if (n >= out.len) break;
        if (!hasMember(field(l, 3), name)) continue;
        const gid = std.fmt.parseInt(u32, field(l, 2), 10) catch continue;
        if (gid == primary) continue;
        out[n] = gid;
        n += 1;
    }
    return n;
}

pub fn hashPassword(pw: []const u8, out: []u8) []const u8 {
    return bcrypt.strHash(pw, .{
        .params = .{ .rounds_log = 10, .silently_truncate_password = false },
        .encoding = .crypt,
    }, out) catch "";
}

pub fn verifyPassword(hash: []const u8, pw: []const u8) bool {
    if (hash.len == 0) return pw.len == 0;
    if (hash[0] == '!' or hash[0] == '*') return false;
    bcrypt.strVerify(hash, pw, .{ .silently_truncate_password = false }) catch return false;
    return true;
}

pub fn validName(n: []const u8) bool {
    if (n.len == 0 or n.len > 31) return false;
    if (!(n[0] >= 'a' and n[0] <= 'z')) return false;
    for (n) |c| {
        if (!((c >= 'a' and c <= 'z') or (c >= '0' and c <= '9') or c == '-' or c == '_')) return false;
    }
    return true;
}

/// Base system accounts and groups, created if missing (live system has none yet).
pub fn ensureBase(root: []const u8) void {
    var pw = Db.load(root, "passwd");
    var sh = Db.load(root, "shadow");
    var gr = Db.load(root, "group");
    if (pw.find("root") == null) pw.add("root:x:0:0:root:/root:/bin/sh");
    if (sh.find("root") == null) sh.add("root:!:20000:0:99999:7:::");
    if (pw.find("nobody") == null) pw.add("nobody:x:65534:65534:nobody:/nonexistent:/bin/false");
    if (sh.find("nobody") == null) sh.add("nobody:!:20000:0:99999:7:::");
    const groups = [_][]const u8{
        "root:x:0:",      "tty:x:5:",        "disk:x:6:",        "wheel:x:10:",
        "audio:x:29:",    "video:x:44:",     "plugdev:x:46:",    "users:x:100:",
        "input:x:105:",   "render:x:106:",   "netdev:x:107:",    "bluetooth:x:108:",
        "seat:x:109:",    "nogroup:x:65534:",
    };
    for (groups) |g| {
        if (gr.find(field(g, 0)) == null) gr.add(g);
    }
    _ = pw.save(root, "passwd", 0o644);
    _ = sh.save(root, "shadow", 0o600);
    _ = gr.save(root, "group", 0o644);
}

pub const AddError = error{ BadName, Exists, Io };

/// Create a user + own group + home. `hash` "" = no password.
pub fn addUser(root: []const u8, name: []const u8, full: []const u8, hash: []const u8, admin: bool) AddError!User {
    if (!validName(name)) return error.BadName;
    ensureBase(root);
    var pw = Db.load(root, "passwd");
    var sh = Db.load(root, "shadow");
    var gr = Db.load(root, "group");
    if (pw.find(name) != null or gr.find(name) != null) return error.Exists;

    var uid: u32 = 1000;
    while (true) : (uid += 1) {
        var used = false;
        for (pw.lines.items) |l| {
            if ((std.fmt.parseInt(u32, field(l, 2), 10) catch 0) == uid) used = true;
        }
        for (gr.lines.items) |l| {
            if ((std.fmt.parseInt(u32, field(l, 2), 10) catch 0) == uid) used = true;
        }
        if (!used) break;
    }
    var lb: [512]u8 = undefined;
    pw.add(std.fmt.bufPrint(&lb, "{s}:x:{d}:{d}:{s}:/home/{s}:/bin/sh", .{ name, uid, uid, full, name }) catch return error.Io);
    sh.add(std.fmt.bufPrint(&lb, "{s}:{s}:20000:0:99999:7:::", .{ name, hash }) catch return error.Io);
    gr.add(std.fmt.bufPrint(&lb, "{s}:x:{d}:", .{ name, uid }) catch return error.Io);
    for (user_groups) |g| {
        if (std.mem.eql(u8, g, admin_group) and !admin) continue;
        gr.addMember(g, name);
    }
    if (!pw.save(root, "passwd", 0o644) or !sh.save(root, "shadow", 0o600) or !gr.save(root, "group", 0o644))
        return error.Io;

    // Home directory (copy /etc/skel if there is one).
    var hb: [512]u8 = undefined;
    const home = std.fmt.bufPrint(&hb, "{s}/home/{s}", .{ root, name }) catch return error.Io;
    sys.mkdirs(home, 0o755);
    var zb: [512]u8 = undefined;
    _ = linux.chmod(sys.z(&zb, home), 0o700);
    _ = sys.lchown(sys.z(&zb, home), uid, uid);
    const user = User{ .name = gpa.dupe(u8, name) catch name, .uid = uid, .gid = uid, .home = "", .shell = "/bin/sh" };
    return user;
}

pub fn setPassword(root: []const u8, name: []const u8, hash: []const u8) bool {
    var sh = Db.load(root, "shadow");
    if (sh.find(name) == null) {
        var lb: [512]u8 = undefined;
        sh.add(std.fmt.bufPrint(&lb, "{s}:{s}:20000:0:99999:7:::", .{ name, hash }) catch return false);
    } else if (!sh.set(name, 1, hash)) return false;
    return sh.save(root, "shadow", 0o600);
}

pub fn deleteUser(root: []const u8, name: []const u8) bool {
    var pw = Db.load(root, "passwd");
    var sh = Db.load(root, "shadow");
    var gr = Db.load(root, "group");
    if (pw.find(name) == null) return false;
    pw.remove(name);
    sh.remove(name);
    gr.remove(name);
    gr.removeMemberEverywhere(name);
    return pw.save(root, "passwd", 0o644) and sh.save(root, "shadow", 0o600) and gr.save(root, "group", 0o644);
}

/// The account the desktop/console session runs as (/etc/zigos/user), if any.
pub fn sessionUser(root: []const u8, buf: []u8) ?[]const u8 {
    var pb: [512]u8 = undefined;
    const data = sys.readFile(sys.zfmt(&pb, "{s}/etc/zigos/user", .{root}), buf) orelse return null;
    const n = std.mem.trim(u8, data, " \t\r\n");
    if (n.len == 0) return null;
    return n;
}

pub fn setSessionUser(root: []const u8, name: []const u8) bool {
    var pb: [512]u8 = undefined;
    const dir = std.fmt.bufPrint(&pb, "{s}/etc/zigos", .{root}) catch return false;
    sys.mkdirs(dir, 0o755);
    var fb: [512]u8 = undefined;
    const path = std.fmt.bufPrint(&fb, "{s}/etc/zigos/user", .{root}) catch return false;
    var lb: [64]u8 = undefined;
    return sys.writeFileAtomic(path, std.fmt.bufPrint(&lb, "{s}\n", .{name}) catch return false, 0o644);
}
