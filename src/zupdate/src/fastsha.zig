//! SHA-256 with the CPU's SHA instructions when it has them (Goldmont Plus Celerons do, but have no
//! AVX2, so std's built-in fast path is never used). Falls back to std.
const std = @import("std");
const Sha256 = std.crypto.hash.sha2.Sha256;
const V4u32 = @Vector(4, u32);

const W = [64]u32{
    0x428A2F98, 0x71374491, 0xB5C0FBCF, 0xE9B5DBA5, 0x3956C25B, 0x59F111F1, 0x923F82A4, 0xAB1C5ED5,
    0xD807AA98, 0x12835B01, 0x243185BE, 0x550C7DC3, 0x72BE5D74, 0x80DEB1FE, 0x9BDC06A7, 0xC19BF174,
    0xE49B69C1, 0xEFBE4786, 0x0FC19DC6, 0x240CA1CC, 0x2DE92C6F, 0x4A7484AA, 0x5CB0A9DC, 0x76F988DA,
    0x983E5152, 0xA831C66D, 0xB00327C8, 0xBF597FC7, 0xC6E00BF3, 0xD5A79147, 0x06CA6351, 0x14292967,
    0x27B70A85, 0x2E1B2138, 0x4D2C6DFC, 0x53380D13, 0x650A7354, 0x766A0ABB, 0x81C2C92E, 0x92722C85,
    0xA2BFE8A1, 0xA81A664B, 0xC24B8B70, 0xC76C51A3, 0xD192E819, 0xD6990624, 0xF40E3585, 0x106AA070,
    0x19A4C116, 0x1E376C08, 0x2748774C, 0x34B0BCB5, 0x391C0CB3, 0x4ED8AA4A, 0x5B9CCA4F, 0x682E6FF3,
    0x748F82EE, 0x78A5636F, 0x84C87814, 0x8CC70208, 0x90BEFFFA, 0xA4506CEB, 0xBEF9A3F7, 0xC67178F2,
};

pub fn hasShaNi() bool {
    var a: u32 = undefined;
    var b: u32 = undefined;
    var c: u32 = undefined;
    var d: u32 = undefined;
    asm volatile ("cpuid"
        : [a] "={eax}" (a), [b] "={ebx}" (b), [c] "={ecx}" (c), [d] "={edx}" (d),
        : [_] "{eax}" (@as(u32, 0)), [_] "{ecx}" (@as(u32, 0)),
    );
    if (a < 7) return false;
    asm volatile ("cpuid"
        : [a] "={eax}" (a), [b] "={ebx}" (b), [c] "={ecx}" (c), [d] "={edx}" (d),
        : [_] "{eax}" (@as(u32, 1)), [_] "{ecx}" (@as(u32, 0)),
    );
    const ssse3 = (c >> 9) & 1 == 1;
    asm volatile ("cpuid"
        : [a] "={eax}" (a), [b] "={ebx}" (b), [c] "={ecx}" (c), [d] "={edx}" (d),
        : [_] "{eax}" (@as(u32, 7)), [_] "{ecx}" (@as(u32, 0)),
    );
    return ssse3 and (b >> 29) & 1 == 1;
}

fn blockNi(st: *[8]u32, blk: *const [64]u8) void {
    var s: [16]u32 align(16) = undefined;
    for (&s, 0..) |*w, i| w.* = std.mem.readInt(u32, blk[i * 4 ..][0..4], .big);
    var x: V4u32 = [_]u32{ st[5], st[4], st[1], st[0] };
    var y: V4u32 = [_]u32{ st[7], st[6], st[3], st[2] };
    var sv: [16]V4u32 = undefined;
    for (0..4) |i| sv[i] = s[i * 4 ..][0..4].*;
    comptime var k: u8 = 0;
    inline while (k < 16) : (k += 1) {
        if (k < 12) {
            var tmp = sv[k];
            sv[k + 4] = asm (
                \\ sha256msg1 %[w4_7], %[tmp]
                \\ palignr $0x4, %[w8_11], %[res]
                \\ paddd %[tmp], %[res]
                \\ sha256msg2 %[w12_15], %[res]
                : [tmp] "=&x" (tmp),
                  [res] "=&x" (-> V4u32),
                : [_] "0" (tmp),
                  [_] "1" (sv[k + 3]),
                  [w4_7] "x" (sv[k + 1]),
                  [w8_11] "x" (sv[k + 2]),
                  [w12_15] "x" (sv[k + 3]),
            );
        }
        const w: V4u32 = sv[k] +% @as(V4u32, W[4 * k ..][0..4].*);
        y = asm ("sha256rnds2 %[x], %[y]"
            : [y] "=x" (-> V4u32),
            : [_] "0" (y),
              [x] "x" (x),
              [_] "{xmm0}" (w),
        );
        x = asm ("sha256rnds2 %[y], %[x]"
            : [x] "=x" (-> V4u32),
            : [_] "0" (x),
              [y] "x" (y),
              [_] "{xmm0}" (@as(V4u32, @bitCast(@as(u128, @bitCast(w)) >> 64))),
        );
    }
    st[0] +%= x[3];
    st[1] +%= x[2];
    st[4] +%= x[1];
    st[5] +%= x[0];
    st[2] +%= y[3];
    st[3] +%= y[2];
    st[6] +%= y[1];
    st[7] +%= y[0];
}

/// Like Sha256.update, but whole 64-byte blocks go through the SHA instructions when `ni`.
pub fn update(h: *Sha256, data: []const u8, ni: bool) void {
    if (!ni) return h.update(data);
    var d = data;
    if (h.buf_len != 0) {
        const n = @min(d.len, 64 - @as(usize, h.buf_len));
        h.update(d[0..n]);
        d = d[n..];
    }
    while (d.len >= 64 and h.buf_len == 0) {
        blockNi(&h.s, d[0..64]);
        h.total_len += 64;
        d = d[64..];
    }
    if (d.len > 0) h.update(d);
}
