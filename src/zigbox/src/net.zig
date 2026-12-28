//! Networking tools in Zig:
//!   ifconfig            show interfaces and their IPv4 addresses
//!   ifup IFACE          bring an interface up
//!   dhcp IFACE          get an address with DHCP and set address, route and DNS
//!   wifi scan|connect SSID [PASSWORD]|status|disconnect
//! `wifi` drives wpa_supplicant (WPA/WPA2 handshake) over its control socket.
const std = @import("std");
const sys = @import("sys.zig");
const linux = sys.linux;

const Args = []const [*:0]const u8;
fn s(a: [*:0]const u8) []const u8 {
    return std.mem.span(a);
}

// ------------------------------------------------------------------ ioctl helpers

const IfReq = extern struct {
    name: [16]u8,
    u: extern union {
        flags: i16,
        addr: linux.sockaddr,
        pad: [24]u8,
    },
};

const IFF_UP: i16 = 0x1;
const SIOCADDRT = 0x890B;
const SO_RCVTIMEO_OLD = 20;

fn ifreq(name: []const u8) IfReq {
    var r: IfReq = .{ .name = [_]u8{0} ** 16, .u = .{ .pad = [_]u8{0} ** 24 } };
    @memcpy(r.name[0..@min(name.len, 15)], name[0..@min(name.len, 15)]);
    return r;
}

fn ctlSock() ?i32 {
    const rc = linux.socket(linux.AF.INET, linux.SOCK.DGRAM | linux.SOCK.CLOEXEC, 0);
    if (!sys.ok(rc)) return null;
    return @intCast(rc);
}

fn sin(addr: u32) linux.sockaddr {
    const a = linux.sockaddr.in{ .port = 0, .addr = addr };
    return @bitCast(a);
}

fn ipFrom(sa: linux.sockaddr) u32 {
    const a: linux.sockaddr.in = @bitCast(sa);
    return a.addr;
}

fn fmtIp(addr: u32, buf: []u8) []const u8 {
    const b: [4]u8 = @bitCast(addr);
    return std.fmt.bufPrint(buf, "{d}.{d}.{d}.{d}", .{ b[0], b[1], b[2], b[3] }) catch "?";
}

fn setUp(fd: i32, name: []const u8) bool {
    var r = ifreq(name);
    if (!sys.ok(linux.ioctl(fd, linux.SIOCGIFFLAGS, @intFromPtr(&r)))) return false;
    r.u.flags |= IFF_UP;
    return sys.ok(linux.ioctl(fd, linux.SIOCSIFFLAGS, @intFromPtr(&r)));
}

pub fn ifup(args: Args) u8 {
    if (args.len < 2) {
        sys.err("usage: ifup IFACE\n");
        return 1;
    }
    const fd = ctlSock() orelse return 1;
    defer _ = linux.close(fd);
    if (!setUp(fd, s(args[1]))) {
        sys.eprint("ifup: cannot bring up {s}\n", .{s(args[1])});
        return 1;
    }
    return 0;
}

fn showIf(name: []const u8) void {
    const fd = ctlSock() orelse return;
    defer _ = linux.close(fd);
    var r = ifreq(name);
    _ = linux.ioctl(fd, linux.SIOCGIFFLAGS, @intFromPtr(&r));
    const up = (r.u.flags & IFF_UP) != 0;
    var r2 = ifreq(name);
    var ipb: [16]u8 = undefined;
    const ip = if (sys.ok(linux.ioctl(fd, linux.SIOCGIFADDR, @intFromPtr(&r2)))) fmtIp(ipFrom(r2.u.addr), &ipb) else "-";
    sys.print("{s: <8} {s: <5} {s}\n", .{ name, if (up) "up" else "down", ip });
}

pub fn ifconfig(_: Args) u8 {
    const tools = @import("tools.zig");
    var it = tools.DirIter.open("/sys/class/net") orelse return 1;
    defer it.close();
    while (it.next()) |e| {
        if (e.name[0] == '.') continue;
        showIf(e.name);
    }
    if (sys.readFile("/etc/resolv.conf", &resolv_buf)) |r| sys.print("dns: {s}", .{r});
    return 0;
}
var resolv_buf: [512]u8 = undefined;

// ------------------------------------------------------------------ DHCP

const Lease = struct { ip: u32 = 0, mask: u32 = 0, router: u32 = 0, dns: [2]u32 = .{ 0, 0 }, server: u32 = 0, seconds: u32 = 0 };

fn put(buf: []u8, n: *usize, bytes: []const u8) void {
    @memcpy(buf[n.* .. n.* + bytes.len], bytes);
    n.* += bytes.len;
}

fn buildPacket(buf: []u8, xid: u32, mac: [6]u8, kind: u8, req_ip: u32, server: u32) usize {
    @memset(buf, 0);
    buf[0] = 1; // BOOTREQUEST
    buf[1] = 1; // ethernet
    buf[2] = 6;
    std.mem.writeInt(u32, buf[4..8], xid, .big);
    std.mem.writeInt(u16, buf[10..12], 0x8000, .big); // please broadcast the reply
    @memcpy(buf[28..34], &mac);
    var n: usize = 236;
    put(buf, &n, &.{ 99, 130, 83, 99 }); // magic cookie
    put(buf, &n, &.{ 53, 1, kind });
    put(buf, &n, &.{ 61, 7, 1 });
    put(buf, &n, &mac);
    put(buf, &n, &.{ 12, 5, 'z', 'i', 'g', 'o', 's' });
    if (req_ip != 0) {
        put(buf, &n, &.{ 50, 4 });
        put(buf, &n, std.mem.asBytes(&req_ip));
    }
    if (server != 0) {
        put(buf, &n, &.{ 54, 4 });
        put(buf, &n, std.mem.asBytes(&server));
    }
    put(buf, &n, &.{ 55, 4, 1, 3, 6, 51 }); // ask for mask, router, dns, lease time
    put(buf, &n, &.{255});
    return @max(n, 300);
}

/// Parse a reply; returns its DHCP message type (2 offer, 5 ack, 6 nak) or 0.
fn parseReply(buf: []const u8, xid: u32, lease: *Lease) u8 {
    if (buf.len < 240 or buf[0] != 2) return 0;
    if (std.mem.readInt(u32, buf[4..8], .big) != xid) return 0;
    if (!std.mem.eql(u8, buf[236..240], &.{ 99, 130, 83, 99 })) return 0;
    lease.ip = std.mem.bytesToValue(u32, buf[16..20]);
    var kind: u8 = 0;
    var i: usize = 240;
    while (i + 1 < buf.len) {
        const code = buf[i];
        if (code == 255) break;
        if (code == 0) {
            i += 1;
            continue;
        }
        const len = buf[i + 1];
        if (i + 2 + len > buf.len) break;
        const v = buf[i + 2 .. i + 2 + len];
        switch (code) {
            53 => kind = v[0],
            1 => if (len >= 4) {
                lease.mask = std.mem.bytesToValue(u32, v[0..4]);
            },
            3 => if (len >= 4) {
                lease.router = std.mem.bytesToValue(u32, v[0..4]);
            },
            6 => {
                if (len >= 4) lease.dns[0] = std.mem.bytesToValue(u32, v[0..4]);
                if (len >= 8) lease.dns[1] = std.mem.bytesToValue(u32, v[4..8]);
            },
            51 => if (len >= 4) {
                lease.seconds = std.mem.readInt(u32, v[0..4], .big);
            },
            54 => if (len >= 4) {
                lease.server = std.mem.bytesToValue(u32, v[0..4]);
            },
            else => {},
        }
        i += 2 + len;
    }
    return kind;
}

/// DHCP over a raw packet socket (works before the interface has any address or route,
/// the same way busybox udhcpc and dhcpcd do it).
const Raw = struct { fd: i32, ifindex: i32 };

fn ipChecksum(h: []const u8) u16 {
    var sum: u32 = 0;
    var i: usize = 0;
    while (i + 1 < h.len) : (i += 2) sum += @as(u32, h[i]) << 8 | h[i + 1];
    while (sum > 0xffff) sum = (sum & 0xffff) + (sum >> 16);
    return ~@as(u16, @intCast(sum));
}

fn exchange(raw: Raw, pkt: []const u8, xid: u32, want: u8, lease: *Lease) bool {
    // IPv4 + UDP header around the DHCP payload, sent to the Ethernet broadcast address
    var frame: [28 + 576]u8 = undefined;
    const total: u16 = @intCast(28 + pkt.len);
    @memset(frame[0..28], 0);
    frame[0] = 0x45;
    std.mem.writeInt(u16, frame[2..4], total, .big);
    frame[8] = 64;
    frame[9] = 17;
    @memset(frame[16..20], 0xff); // dst 255.255.255.255, src 0.0.0.0
    std.mem.writeInt(u16, frame[10..12], ipChecksum(frame[0..20]), .big);
    std.mem.writeInt(u16, frame[20..22], 68, .big);
    std.mem.writeInt(u16, frame[22..24], 67, .big);
    std.mem.writeInt(u16, frame[24..26], @intCast(8 + pkt.len), .big);
    @memcpy(frame[28 .. 28 + pkt.len], pkt);
    var ll = std.mem.zeroes(linux.sockaddr.ll);
    ll.family = linux.AF.PACKET;
    ll.protocol = std.mem.nativeToBig(u16, 0x0800);
    ll.ifindex = raw.ifindex;
    ll.halen = 6;
    @memset(ll.addr[0..6], 0xff);
    var tries: usize = 0;
    while (tries < 6) : (tries += 1) {
        _ = linux.sendto(raw.fd, &frame, total, 0, @ptrCast(&ll), @sizeOf(linux.sockaddr.ll));
        var buf: [1600]u8 = undefined;
        var waited: usize = 0;
        while (waited < 40) { // each recv times out after 100 ms, so ~4 s per try
            const rc = linux.recvfrom(raw.fd, &buf, buf.len, 0, null, null);
            if (!sys.ok(rc)) {
                waited += 1;
                continue;
            }
            const ip = buf[0..rc];
            if (ip.len < 28 or ip[9] != 17) continue;
            const ihl: usize = @as(usize, ip[0] & 0x0f) * 4;
            if (ip.len < ihl + 8 or std.mem.readInt(u16, ip[ihl + 2 ..][0..2], .big) != 68) continue;
            const kind = parseReply(ip[ihl + 8 ..], xid, lease);
            if (kind == want) return true;
            if (kind == 6) return false; // NAK
        }
    }
    return false;
}

fn addDefaultRoute(fd: i32, name: []const u8, gw: u32) bool {
    const RtEntry = extern struct {
        pad1: c_ulong = 0,
        dst: linux.sockaddr,
        gateway: linux.sockaddr,
        genmask: linux.sockaddr,
        flags: c_ushort,
        pad2: c_short = 0,
        pad3: c_ulong = 0,
        pad4: ?*anyopaque = null,
        metric: c_short = 0,
        dev: ?[*:0]const u8,
        mtu: c_ulong = 0,
        window: c_ulong = 0,
        irtt: c_ushort = 0,
    };
    var nb: [16]u8 = undefined;
    const rt = RtEntry{ .dst = sin(0), .gateway = sin(gw), .genmask = sin(0), .flags = 0x1 | 0x2, .dev = sys.z(&nb, name) };
    const rc = linux.ioctl(fd, SIOCADDRT, @intFromPtr(&rt));
    return sys.ok(rc) or sys.errno(rc) == .EXIST;
}

pub fn dhcpIface(name: []const u8) bool {
    const ctl = ctlSock() orelse return false;
    defer _ = linux.close(ctl);
    if (!setUp(ctl, name)) {
        sys.eprint("dhcp: {s} not found\n", .{name});
        return false;
    }
    var hw = ifreq(name);
    if (!sys.ok(linux.ioctl(ctl, linux.SIOCGIFHWADDR, @intFromPtr(&hw)))) return false;
    const mac: [6]u8 = hw.u.addr.data[0..6].*;

    var ir = ifreq(name);
    if (!sys.ok(linux.ioctl(ctl, 0x8933, @intFromPtr(&ir)))) return false; // SIOCGIFINDEX
    const ifindex = std.mem.readInt(i32, ir.u.pad[0..4], .little);
    const rc = linux.socket(linux.AF.PACKET, linux.SOCK.DGRAM | linux.SOCK.CLOEXEC, std.mem.nativeToBig(u16, 0x0800));
    if (!sys.ok(rc)) {
        sys.err("dhcp: cannot open packet socket\n");
        return false;
    }
    const fd: i32 = @intCast(rc);
    defer _ = linux.close(fd);
    var bind_ll = std.mem.zeroes(linux.sockaddr.ll);
    bind_ll.family = linux.AF.PACKET;
    bind_ll.protocol = std.mem.nativeToBig(u16, 0x0800);
    bind_ll.ifindex = ifindex;
    _ = linux.bind(fd, @ptrCast(&bind_ll), @sizeOf(linux.sockaddr.ll));
    const tv = linux.timeval{ .sec = 0, .usec = 100_000 };
    _ = linux.setsockopt(fd, linux.SOL.SOCKET, SO_RCVTIMEO_OLD, std.mem.asBytes(&tv), @sizeOf(linux.timeval));
    const raw = Raw{ .fd = fd, .ifindex = ifindex };

    var xid: u32 = 0;
    _ = linux.getrandom(std.mem.asBytes(&xid), 4, 0);
    var pkt: [576]u8 = undefined;
    var lease = Lease{};
    sys.print("dhcp: asking for an address on {s}...\n", .{name});
    var n = buildPacket(&pkt, xid, mac, 1, 0, 0);
    if (!exchange(raw, pkt[0..n], xid, 2, &lease)) {
        sys.err("dhcp: no answer from a DHCP server\n");
        return false;
    }
    const offered = lease.ip;
    n = buildPacket(&pkt, xid, mac, 3, offered, lease.server);
    if (!exchange(raw, pkt[0..n], xid, 5, &lease)) {
        sys.err("dhcp: server refused the request\n");
        return false;
    }

    var r = ifreq(name);
    r.u.addr = sin(lease.ip);
    _ = linux.ioctl(ctl, linux.SIOCSIFADDR, @intFromPtr(&r));
    r = ifreq(name);
    r.u.addr = sin(if (lease.mask != 0) lease.mask else std.mem.nativeToBig(u32, 0xffffff00));
    _ = linux.ioctl(ctl, linux.SIOCSIFNETMASK, @intFromPtr(&r));
    if (lease.router != 0) _ = addDefaultRoute(ctl, name, lease.router);

    var dns_text: [128]u8 = undefined;
    var dn: usize = 0;
    for (lease.dns) |d| {
        if (d == 0) continue;
        var b: [16]u8 = undefined;
        const line = std.fmt.bufPrint(dns_text[dn..], "nameserver {s}\n", .{fmtIp(d, &b)}) catch break;
        dn += line.len;
    }
    if (dn > 0) {
        sys.mkdirP("/etc", 0o755);
        if (sys.open("/etc/resolv.conf", .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o644)) |f| {
            sys.writeAll(f, dns_text[0..dn]);
            _ = linux.close(f);
        }
    }
    var b1: [16]u8 = undefined;
    var b2: [16]u8 = undefined;
    sys.print("dhcp: {s} is {s}, router {s}, lease {d} min\n", .{ name, fmtIp(lease.ip, &b1), fmtIp(lease.router, &b2), lease.seconds / 60 });
    return true;
}

pub fn dhcp(args: Args) u8 {
    if (args.len < 2) {
        sys.err("usage: dhcp IFACE\n");
        return 1;
    }
    return if (dhcpIface(s(args[1]))) 0 else 1;
}

// ------------------------------------------------------------------ Wi-Fi (wpa_supplicant control socket)

const ctrl_dir = "/run/wpa";
const wifi_if = "wlan0";
const wpa_conf = "/etc/zigos/wpa.conf";

fn wpaRunning() bool {
    var st: linux.Stat = undefined;
    return sys.ok(linux.stat(ctrl_dir ++ "/" ++ wifi_if, &st));
}

fn startWpa() bool {
    if (wpaRunning()) return true;
    sys.mkdirP(ctrl_dir, 0o700);
    // Saved networks live in /etc/zigos/wpa.conf (persistent on an installed system;
    // on the live USB it is in RAM, and the installer copies it to the disk).
    sys.mkdirP("/etc/zigos", 0o755);
    var st0: linux.Stat = undefined;
    if (!sys.ok(linux.stat(wpa_conf, &st0))) {
        if (sys.open(wpa_conf, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o600)) |f| {
            sys.writeAll(f, "ctrl_interface=" ++ ctrl_dir ++ "\nupdate_config=1\n");
            _ = linux.close(f);
        }
    }
    // Run it in the foreground of a detached grandchild so its messages (why a join
    // failed, etc.) land in /var/log/wpa.log, which `report` includes.
    const pid = linux.fork();
    if (pid == 0) {
        _ = linux.setsid();
        if (linux.fork() == 0) {
            sys.mkdirP("/var/log", 0o755);
            if (sys.open("/var/log/wpa.log", .{ .ACCMODE = .WRONLY, .CREAT = true, .APPEND = true }, 0o644)) |lf| {
                _ = linux.dup2(lf, 1);
                _ = linux.dup2(lf, 2);
            }
            if (sys.open("/dev/null", .{ .ACCMODE = .RDONLY }, 0)) |nf| _ = linux.dup2(nf, 0);
            const argv = [_:null]?[*:0]const u8{ "wpa_supplicant", "-i", wifi_if, "-c", wpa_conf, "-D", "nl80211" };
            const envp = [_:null]?[*:0]const u8{};
            _ = linux.execve("/bin/wpa_supplicant", &argv, &envp);
            linux.exit(127);
        }
        linux.exit(0);
    }
    var st: u32 = 0;
    if (sys.ok(pid)) _ = linux.wait4(@intCast(pid), &st, 0, null);
    var i: usize = 0;
    while (i < 30 and !wpaRunning()) : (i += 1) sys.sleepMs(100);
    if (!wpaRunning()) sys.err("wifi: could not start wpa_supplicant\n");
    return wpaRunning();
}

const Wpa = struct {
    fd: i32,
    local: [64]u8,

    fn open() ?Wpa {
        if (!startWpa()) return null;
        const rc = linux.socket(linux.AF.UNIX, linux.SOCK.DGRAM | linux.SOCK.CLOEXEC, 0);
        if (!sys.ok(rc)) return null;
        var w = Wpa{ .fd = @intCast(rc), .local = undefined };
        var me = linux.sockaddr.un{ .path = [_]u8{0} ** 108 };
        const lp = std.fmt.bufPrint(&me.path, "/run/wpa/zig-{d}", .{linux.getpid()}) catch return null;
        @memcpy(w.local[0..lp.len], lp);
        w.local[lp.len] = 0;
        _ = linux.unlink(@ptrCast(&w.local));
        _ = linux.bind(w.fd, @ptrCast(&me), @sizeOf(linux.sockaddr.un));
        var peer = linux.sockaddr.un{ .path = [_]u8{0} ** 108 };
        const pp = ctrl_dir ++ "/" ++ wifi_if;
        @memcpy(peer.path[0..pp.len], pp);
        if (!sys.ok(linux.connect(w.fd, @ptrCast(&peer), @sizeOf(linux.sockaddr.un)))) return null;
        const tv = linux.timeval{ .sec = 10, .usec = 0 };
        _ = linux.setsockopt(w.fd, linux.SOL.SOCKET, SO_RCVTIMEO_OLD, std.mem.asBytes(&tv), @sizeOf(linux.timeval));
        return w;
    }
    fn close(w: *Wpa) void {
        _ = linux.close(w.fd);
        _ = linux.unlink(@ptrCast(&w.local));
    }
    /// Send a command and return the reply (skipping unsolicited "<3>..." event lines).
    fn cmd(w: *Wpa, c: []const u8, out: []u8) []const u8 {
        _ = linux.sendto(w.fd, c.ptr, c.len, 0, null, 0);
        while (true) {
            const rc = linux.recvfrom(w.fd, out.ptr, out.len, 0, null, null);
            if (!sys.ok(rc)) return "";
            if (rc > 0 and out[0] == '<') continue;
            return out[0..rc];
        }
    }
};

fn wifiScan() u8 {
    var w = Wpa.open() orelse return 1;
    defer w.close();
    var buf: [16 * 1024]u8 = undefined;
    _ = w.cmd("SCAN", &buf);
    sys.out("wifi: scanning...\n");
    sys.sleepMs(4000);
    const res = w.cmd("SCAN_RESULTS", &buf);
    // bssid / frequency / signal level / flags / ssid
    var lines = std.mem.splitScalar(u8, res, '\n');
    _ = lines.next();
    sys.out("signal  security        name\n");
    while (lines.next()) |l| {
        var f = std.mem.splitScalar(u8, l, '\t');
        _ = f.next() orelse continue;
        _ = f.next() orelse continue;
        const level = f.next() orelse continue;
        const flags = f.next() orelse continue;
        const ssid = f.next() orelse "";
        const sec: []const u8 = if (std.mem.indexOf(u8, flags, "SAE") != null and std.mem.indexOf(u8, flags, "PSK") == null) "WPA3 only" else if (std.mem.indexOf(u8, flags, "PSK") != null) "WPA2" else if (std.mem.indexOf(u8, flags, "EAP") != null) "enterprise" else "open";
        sys.print("{s: >4} dBm {s: <14} {s}\n", .{ level, sec, if (ssid.len > 0) ssid else "(hidden)" });
    }
    return 0;
}

/// Machine-readable list for the desktop: "SIGNAL<TAB>SECURITY<TAB>NAME" per network,
/// strongest first, one line per name; first line "connected<TAB>NAME" when joined.
fn wifiList() u8 {
    var w = Wpa.open() orelse return 1;
    defer w.close();
    var buf: [16 * 1024]u8 = undefined;
    var st_buf: [2048]u8 = undefined;
    const st = w.cmd("STATUS", &st_buf);
    if (std.mem.indexOf(u8, st, "wpa_state=COMPLETED") != null) {
        var it = std.mem.splitScalar(u8, st, '\n');
        while (it.next()) |l| if (std.mem.startsWith(u8, l, "ssid=")) sys.print("connected\t{s}\n", .{l[5..]});
    }
    // names with a saved password, so the desktop doesn't ask for it again
    var ln_buf: [8192]u8 = undefined;
    var saved = std.mem.splitScalar(u8, w.cmd("LIST_NETWORKS", &ln_buf), '\n');
    _ = saved.next();
    while (saved.next()) |l| {
        var f = std.mem.splitScalar(u8, l, '\t');
        _ = f.next() orelse continue;
        sys.print("saved\t{s}\n", .{f.next() orelse continue});
    }
    _ = w.cmd("SCAN", &buf);
    // wait for results (the first scan after start can take a few seconds)
    var res: []const u8 = "";
    var tries: usize = 0;
    while (tries < 16) : (tries += 1) {
        sys.sleepMs(500);
        res = w.cmd("SCAN_RESULTS", &buf);
        if (tries >= 6 and std.mem.count(u8, res, "\n") > 1) break;
    }
    const Net = struct { level: i32, sec: []const u8, ssid: []const u8 };
    var nets: [64]Net = undefined;
    var n: usize = 0;
    var lines = std.mem.splitScalar(u8, res, '\n');
    _ = lines.next();
    outer: while (lines.next()) |l| {
        var f = std.mem.splitScalar(u8, l, '\t');
        _ = f.next() orelse continue;
        _ = f.next() orelse continue;
        const level = std.fmt.parseInt(i32, f.next() orelse continue, 10) catch continue;
        const flags = f.next() orelse continue;
        const ssid = f.next() orelse continue;
        if (ssid.len == 0 or std.mem.indexOf(u8, ssid, "\\x00") != null) continue;
        const sec: []const u8 = if (std.mem.indexOf(u8, flags, "PSK") != null) "wpa" else if (std.mem.indexOf(u8, flags, "SAE") != null) "wpa3" else if (std.mem.indexOf(u8, flags, "EAP") != null) "eap" else "open";
        for (nets[0..n]) |*e| if (std.mem.eql(u8, e.ssid, ssid)) {
            if (level > e.level) e.level = level;
            continue :outer;
        };
        if (n < nets.len) {
            nets[n] = .{ .level = level, .sec = sec, .ssid = ssid };
            n += 1;
        }
    }
    std.mem.sort(Net, nets[0..n], {}, struct {
        fn lt(_: void, a: Net, b: Net) bool {
            return a.level > b.level;
        }
    }.lt);
    for (nets[0..n]) |e| sys.print("{d}\t{s}\t{s}\n", .{ e.level, e.sec, e.ssid });
    return 0;
}

fn isHex(s_: []const u8) bool {
    for (s_) |ch| if (!std.ascii.isHex(ch)) return false;
    return true;
}

fn wifiConnect(ssid: []const u8, pass: ?[]const u8) u8 {
    var w = Wpa.open() orelse return 1;
    defer w.close();
    var buf: [4096]u8 = undefined;
    var cb: [512]u8 = undefined;
    forgetIn(&w, ssid);
    const id_s = std.mem.trim(u8, w.cmd("ADD_NETWORK", &buf), " \n");
    var idb: [8]u8 = undefined;
    const id = idb[0..@min(id_s.len, 8)];
    @memcpy(id, id_s[0..id.len]);

    // Name and password go over as hex, so quotes, spaces, brackets or any other
    // character in them can never break the command.
    var ssid_hex: [64]u8 = undefined;
    if (ssid.len > 32) return 1;
    _ = std.fmt.bufPrint(&ssid_hex, "{x}", .{ssid}) catch return 1;
    _ = w.cmd(std.fmt.bufPrint(&cb, "SET_NETWORK {s} ssid {s}", .{ id, ssid_hex[0 .. ssid.len * 2] }) catch return 1, &buf);
    if (pass) |p| {
        var psk: [32]u8 = undefined;
        var psk_hex: [64]u8 = undefined;
        if (p.len == 64 and isHex(p)) {
            @memcpy(&psk_hex, p);
        } else {
            if (p.len < 8 or p.len > 63) {
                sys.err("wifi: the password must be 8 to 63 characters\n");
                return 1;
            }
            std.crypto.pwhash.pbkdf2(&psk, p, ssid, 4096, std.crypto.auth.hmac.HmacSha1) catch return 1;
            _ = std.fmt.bufPrint(&psk_hex, "{x}", .{&psk}) catch return 1;
        }
        _ = w.cmd(std.fmt.bufPrint(&cb, "SET_NETWORK {s} psk {s}", .{ id, psk_hex }) catch return 1, &buf);
        _ = w.cmd(std.fmt.bufPrint(&cb, "SET_NETWORK {s} key_mgmt WPA-PSK WPA-PSK-SHA256", .{id}) catch return 1, &buf);
        _ = w.cmd(std.fmt.bufPrint(&cb, "SET_NETWORK {s} ieee80211w 1", .{id}) catch return 1, &buf);
    } else {
        _ = w.cmd(std.fmt.bufPrint(&cb, "SET_NETWORK {s} key_mgmt NONE", .{id}) catch return 1, &buf);
    }
    _ = w.cmd(std.fmt.bufPrint(&cb, "SELECT_NETWORK {s}", .{id}) catch return 1, &buf);
    sys.print("wifi: joining {s}...\n", .{ssid});

    var i: usize = 0;
    while (i < 40) : (i += 1) {
        sys.sleepMs(500);
        const st = w.cmd("STATUS", &buf);
        if (std.mem.indexOf(u8, st, "wpa_state=COMPLETED") != null) {
            sys.out("wifi: connected\n");
            // Remember it: keep every saved network enabled, then write the file.
            _ = w.cmd("ENABLE_NETWORK all", &buf);
            _ = w.cmd("SAVE_CONFIG", &buf);
            return if (dhcpIface(wifi_if)) 0 else 2; // 2 = joined, but no address from the router
        }
    }
    sys.err("wifi: could not join. Check the name and password (WPA3-only networks are not supported yet).\n");
    return 1;
}

/// Join a network whose password is already saved. 1 = not saved or could not join.
fn wifiJoin(ssid: []const u8) u8 {
    var w = Wpa.open() orelse return 1;
    defer w.close();
    var ids: [32]u32 = undefined;
    if (findSaved(&w, ssid, &ids) == 0) return 1;
    var buf: [4096]u8 = undefined;
    var cb: [64]u8 = undefined;
    _ = w.cmd(std.fmt.bufPrint(&cb, "SELECT_NETWORK {d}", .{ids[0]}) catch return 1, &buf);
    // SELECT_NETWORK turns the other saved networks off; turn them on again whatever happens
    defer _ = w.cmd("ENABLE_NETWORK all", &buf);
    var i: usize = 0;
    while (i < 40) : (i += 1) {
        sys.sleepMs(500);
        if (joinedTo(&w, ssid)) return if (dhcpIface(wifi_if)) 0 else 2;
    }
    return 1;
}

fn joinedTo(w: *Wpa, ssid: []const u8) bool {
    var buf: [2048]u8 = undefined;
    const st = w.cmd("STATUS", &buf);
    if (std.mem.indexOf(u8, st, "wpa_state=COMPLETED") == null) return false;
    var it = std.mem.splitScalar(u8, st, '\n');
    while (it.next()) |l| if (std.mem.startsWith(u8, l, "ssid=")) return std.mem.eql(u8, l[5..], ssid);
    return false;
}

fn wifiStatus() u8 {
    var w = Wpa.open() orelse return 1;
    defer w.close();
    var buf: [4096]u8 = undefined;
    sys.out(w.cmd("STATUS", &buf));
    showIf(wifi_if);
    return 0;
}

pub fn wifi(args: Args) u8 {
    const sub = if (args.len > 1) s(args[1]) else "status";
    if (std.mem.eql(u8, sub, "scan")) return wifiScan();
    if (std.mem.eql(u8, sub, "list")) return wifiList();
    if (std.mem.eql(u8, sub, "status")) return wifiStatus();
    if (std.mem.eql(u8, sub, "disconnect")) {
        var w = Wpa.open() orelse return 1;
        defer w.close();
        var buf: [256]u8 = undefined;
        _ = w.cmd("DISCONNECT", &buf);
        return 0;
    }
    if (std.mem.eql(u8, sub, "auto")) return wifiAuto();
    if (std.mem.eql(u8, sub, "saved")) return wifiSaved();
    if (std.mem.eql(u8, sub, "forget") and args.len >= 3) {
        var w = Wpa.open() orelse return 1;
        defer w.close();
        forgetIn(&w, s(args[2]));
        var buf: [256]u8 = undefined;
        _ = w.cmd("SAVE_CONFIG", &buf);
        sys.print("wifi: forgot {s}\n", .{s(args[2])});
        return 0;
    }
    if (std.mem.eql(u8, sub, "join") and args.len >= 3) return wifiJoin(s(args[2]));
    if (std.mem.eql(u8, sub, "connect") and args.len >= 3)
        return wifiConnect(s(args[2]), if (args.len >= 4) s(args[3]) else null);
    sys.err("usage: wifi scan | wifi connect NAME [PASSWORD] | wifi status | wifi disconnect\n" ++
        "       wifi saved | wifi join NAME (saved) | wifi forget NAME | wifi auto (join a saved network, used at boot)\n" ++
        "       put names or passwords with spaces in quotes: wifi connect \"My Home\" \"pass word\"\n");
    return 1;
}

/// The saved networks with this name.
fn findSaved(w: *Wpa, ssid: []const u8, ids: *[32]u32) usize {
    var buf: [8192]u8 = undefined;
    var n: usize = 0;
    var lines = std.mem.splitScalar(u8, w.cmd("LIST_NETWORKS", &buf), '\n');
    _ = lines.next();
    while (lines.next()) |l| {
        var f = std.mem.splitScalar(u8, l, '\t');
        const id = std.fmt.parseInt(u32, f.next() orelse continue, 10) catch continue;
        const name = f.next() orelse continue;
        if (std.mem.eql(u8, name, ssid) and n < ids.len) {
            ids[n] = id;
            n += 1;
        }
    }
    return n;
}

/// Remove saved networks with this name (before re-adding it, or `wifi forget`).
fn forgetIn(w: *Wpa, ssid: []const u8) void {
    var buf: [256]u8 = undefined;
    var cb: [64]u8 = undefined;
    var ids: [32]u32 = undefined;
    const n = findSaved(w, ssid, &ids);
    for (ids[0..n]) |id| _ = w.cmd(std.fmt.bufPrint(&cb, "REMOVE_NETWORK {d}", .{id}) catch continue, &buf);
}

fn savedCount(w: *Wpa) usize {
    var buf: [8192]u8 = undefined;
    var n: usize = 0;
    var lines = std.mem.splitScalar(u8, w.cmd("LIST_NETWORKS", &buf), '\n');
    _ = lines.next();
    while (lines.next()) |l| {
        if (l.len > 0) n += 1;
    }
    return n;
}

fn wifiSaved() u8 {
    var w = Wpa.open() orelse return 1;
    defer w.close();
    var buf: [8192]u8 = undefined;
    var lines = std.mem.splitScalar(u8, w.cmd("LIST_NETWORKS", &buf), '\n');
    _ = lines.next();
    sys.out("saved Wi-Fi networks:\n");
    while (lines.next()) |l| {
        var f = std.mem.splitScalar(u8, l, '\t');
        _ = f.next() orelse continue;
        sys.print("  {s}\n", .{f.next() orelse continue});
    }
    return 0;
}

/// Boot: start wpa_supplicant with the saved networks, wait for a join, get an address.
/// Runs in the background. The Wi-Fi driver can still be loading (its firmware takes seconds
/// on some PCs, longest on the first start after an update), so wait for it to show up.
fn wifiAuto() u8 {
    var st: linux.Stat = undefined;
    var i: usize = 0;
    while (!sys.ok(linux.stat("/sys/class/net/" ++ wifi_if, &st))) : (i += 1) {
        if (i == 240) return 0; // two minutes: no Wi-Fi in this PC
        sys.sleepMs(500);
    }
    _ = setUpByName(wifi_if);
    var w = Wpa.open() orelse return 1;
    defer w.close();
    if (savedCount(&w) == 0) return 0;
    var buf: [4096]u8 = undefined;
    i = 0;
    while (i < 360) : (i += 1) { // a router that is still starting up can take minutes too
        sys.sleepMs(500);
        if (std.mem.indexOf(u8, w.cmd("STATUS", &buf), "wpa_state=COMPLETED") != null)
            return if (dhcpIface(wifi_if)) 0 else 2; // 2 = joined, but no address from the router
    }
    return 1;
}

fn setUpByName(name: []const u8) bool {
    const fd = ctlSock() orelse return false;
    defer _ = linux.close(fd);
    return setUp(fd, name);
}

// ------------------------------------------------------------------ netwatch
// Wired networks without typing anything: Ethernet cables plugged in at any time and phone
// USB tethering (Android rndis/cdc, iPhone ipheth) get an address by themselves.
// Wi-Fi interfaces are left to `wifi`. Runs forever (started with the desktop).
pub fn netwatch(_: Args) u8 {
    const tools = @import("tools.zig");
    var done: [16][16]u8 = undefined; // interfaces that already have a lease
    var done_len: [16]usize = .{0} ** 16;
    var nd: usize = 0;
    while (true) {
        var it = tools.DirIter.open("/sys/class/net") orelse return 1;
        var names: [16][16]u8 = undefined;
        var lens: [16]usize = undefined;
        var n: usize = 0;
        while (it.next()) |e| {
            if (e.name[0] == '.' or std.mem.eql(u8, e.name, "lo") or e.name.len >= 16 or n == 16) continue;
            var pb: [96]u8 = undefined;
            const wl = std.fmt.bufPrintZ(&pb, "/sys/class/net/{s}/wireless", .{e.name}) catch continue;
            var st: linux.Stat = undefined;
            if (sys.ok(linux.stat(wl, &st))) continue;
            @memcpy(names[n][0..e.name.len], e.name);
            lens[n] = e.name.len;
            n += 1;
        }
        it.close();
        var i: usize = 0;
        while (i < n) : (i += 1) {
            const nm = names[i][0..lens[i]];
            if (setUpByName(nm)) {}
            var pb: [96]u8 = undefined;
            var cb: [8]u8 = undefined;
            const cp = std.fmt.bufPrintZ(&pb, "/sys/class/net/{s}/carrier", .{nm}) catch continue;
            const carrier = std.mem.startsWith(u8, sys.readFile(cp, &cb) orelse "0", "1");
            var k: usize = 0;
            var have = false;
            while (k < nd) : (k += 1) if (std.mem.eql(u8, done[k][0..done_len[k]], nm)) {
                have = true;
                break;
            };
            if (carrier and !have) {
                sys.print("netwatch: {s} connected, asking for an address\n", .{nm});
                if (dhcpIface(nm) and nd < done.len) {
                    @memcpy(done[nd][0..nm.len], nm);
                    done_len[nd] = nm.len;
                    nd += 1;
                }
            } else if (!carrier and have) {
                sys.print("netwatch: {s} unplugged\n", .{nm});
                done[k] = done[nd - 1];
                done_len[k] = done_len[nd - 1];
                nd -= 1;
            }
        }
        // forget interfaces that disappeared (phone unplugged)
        var k: usize = 0;
        while (k < nd) {
            var found = false;
            for (names[0..n], lens[0..n]) |*nb, l| if (std.mem.eql(u8, nb[0..l], done[k][0..done_len[k]])) {
                found = true;
            };
            if (found) k += 1 else {
                done[k] = done[nd - 1];
                done_len[k] = done_len[nd - 1];
                nd -= 1;
            }
        }
        sys.sleepMs(2000);
    }
}
