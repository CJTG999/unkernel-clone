const std = @import("std");
const c = @import("state.zig");
const d = @import("decode.zig");
const alu = @import("alu.zig");

pub const F80 = struct {
    sig: u64,
    exp: u16,
};

const bias80: i32 = 16383;
const qnan80: F80 = .{ .sig = 0xc000_0000_0000_0000, .exp = 0xffff };
const inf80_pos: F80 = .{ .sig = 0x8000_0000_0000_0000, .exp = 0x7fff };
const zero80_pos: F80 = .{ .sig = 0, .exp = 0 };

pub inline fn classifyTag(sig: u64, exp: u16) u2 {
    const e = exp & 0x7fff;
    if (e == 0) return if (sig == 0) 1 else 2;
    if (e == 0x7fff) return 2;
    return 0;
}

pub fn initState(r: *c.Regs) void {
    r.fpu_cw = 0x037f;
    r.fpu_sw = 0;
    r.fpu_tw = 0xffff;
    r.fpu_fop = 0;
    r.fpu_rip = 0;
    r.fpu_rdp = 0;
}

inline fn rcToFpu(cw: u16) u32 {
    return switch ((cw >> 10) & 3) {
        0 => c.fpu.RNE,
        1 => c.fpu.RDN,
        2 => c.fpu.RUP,
        else => c.fpu.RTZ,
    };
}

inline fn pcBits(cw: u16) u8 {
    return switch ((cw >> 8) & 3) {
        0 => 24,
        2 => 53,
        else => 64,
    };
}

inline fn isNan(x: F80) bool {
    return (x.exp & 0x7fff) == 0x7fff and (x.sig & 0x7fff_ffff_ffff_ffff) != 0;
}

inline fn isSnan(x: F80) bool {
    return isNan(x) and (x.sig & 0x4000_0000_0000_0000) == 0;
}

inline fn isInf(x: F80) bool {
    return (x.exp & 0x7fff) == 0x7fff and x.sig == 0x8000_0000_0000_0000;
}

inline fn isZero(x: F80) bool {
    return (x.exp & 0x7fff) == 0 and x.sig == 0;
}

inline fn signOf(x: F80) bool {
    return (x.exp & 0x8000) != 0;
}

inline fn mkExp(s: bool, e: u15) u16 {
    return (@as(u16, @intFromBool(s)) << 15) | e;
}

inline fn roundInc80(rm: u32, neg: bool, lsb: u64, rem: u64, half: u64) bool {
    return switch (rm) {
        c.fpu.RNE => rem > half or (rem == half and (lsb & 1) != 0),
        c.fpu.RTZ => false,
        c.fpu.RDN => neg and rem != 0,
        c.fpu.RUP => !neg and rem != 0,
        else => rem > half or (rem == half and (lsb & 1) != 0),
    };
}

fn roundPack80(s: bool, exp_in: i32, sig_hi_in: u64, sig_lo_in: u64, pc: u8, rm: u32, sw: *u16) F80 {
    var exp = exp_in;
    var hi = sig_hi_in;
    var lo = sig_lo_in;
    if (hi == 0 and lo == 0) return .{ .sig = 0, .exp = mkExp(s, 0) };
    while ((hi >> 63) == 0) {
        hi = (hi << 1) | (lo >> 63);
        lo <<= 1;
        exp -= 1;
    }
    if (exp <= 0) {
        const sh_amt: u32 = @intCast(1 - exp);
        if (sh_amt >= 64) {
            const lost = (hi != 0) or (lo != 0);
            lo = @intFromBool(lost);
            hi = 0;
        } else {
            const sh: u6 = @intCast(sh_amt);
            const rsh: u6 = @intCast(64 - sh_amt);
            const lost_lo = lo != 0;
            lo = (hi << rsh) | @intFromBool(lost_lo);
            hi = hi >> sh;
        }
        exp = 0;
    }

    var c1 = false;
    if (pc == 64) {
        const inc = roundInc80(rm, s, hi & 1, lo, 0x8000_0000_0000_0000);
        if (lo != 0) sw.* |= 0x20;
        if (inc) {
            c1 = true;
            hi +%= 1;
            if (hi == 0) {
                hi = 0x8000_0000_0000_0000;
                exp += 1;
            } else if (exp == 0 and (hi >> 63) != 0) {
                exp = 1;
            }
        }
    } else {
        const drop: u6 = if (pc == 24) 40 else 11;
        const mask = (@as(u64, 1) << drop) - 1;
        const half = @as(u64, 1) << (drop - 1);
        const rem = (hi & mask) | @intFromBool(lo != 0);
        if (rem != 0) sw.* |= 0x20;
        const lsb = (hi >> drop) & 1;
        const inc = switch (rm) {
            c.fpu.RNE => (hi & mask) > half or ((hi & mask) == half and (lo != 0 or lsb != 0)),
            c.fpu.RTZ => false,
            c.fpu.RDN => s and rem != 0,
            c.fpu.RUP => !s and rem != 0,
            else => false,
        };
        hi &= ~mask;
        if (inc) {
            c1 = true;
            const add_v = @as(u64, 1) << drop;
            const prev = hi;
            hi +%= add_v;
            if (hi < prev) {
                hi = 0x8000_0000_0000_0000;
                exp += 1;
            } else if (exp == 0 and (hi >> 63) != 0) {
                exp = 1;
            }
        }
    }

    if (exp >= 0x7fff) {
        sw.* |= 0x28;
        const to_inf = switch (rm) {
            c.fpu.RNE => true,
            c.fpu.RUP => !s,
            c.fpu.RDN => s,
            else => false,
        };
        if (to_inf) {
            sw.* |= 0x0200;
            return .{ .sig = 0x8000_0000_0000_0000, .exp = mkExp(s, 0x7fff) };
        }
        return .{ .sig = 0xffff_ffff_ffff_ffff, .exp = mkExp(s, 0x7ffe) };
    }
    if (exp == 0 and (sw.* & 0x20) != 0) sw.* |= 0x10;
    if (c1) sw.* |= 0x0200 else sw.* &= ~@as(u16, 0x0200);
    return .{ .sig = hi, .exp = mkExp(s, @intCast(exp)) };
}

fn unpack80(x: F80) struct { s: bool, e: i32, sig: u64 } {
    const s = signOf(x);
    var e: i32 = @intCast(x.exp & 0x7fff);
    var sig = x.sig;
    if (e == 0) {
        if (sig == 0) return .{ .s = s, .e = 0, .sig = 0 };
        e = 1;
    }
    if ((sig >> 63) == 0) {
        const lz: i32 = @clz(sig);
        sig <<= @intCast(lz);
        e -= lz;
    }
    return .{ .s = s, .e = e, .sig = sig };
}

fn propagateNan80(a: F80, b: F80, sw: *u16) F80 {
    if (isSnan(a) or isSnan(b)) sw.* |= 0x01;
    if (isNan(a)) return .{ .sig = a.sig | 0x4000_0000_0000_0000, .exp = a.exp };
    return .{ .sig = b.sig | 0x4000_0000_0000_0000, .exp = b.exp };
}

pub fn add80(a: F80, b_in: F80, sub: bool, pc: u8, rm: u32, sw: *u16) F80 {
    const b: F80 = .{ .sig = b_in.sig, .exp = if (sub) b_in.exp ^ 0x8000 else b_in.exp };
    if (isNan(a) or isNan(b)) return propagateNan80(a, b, sw);
    const sa = signOf(a);
    const sb = signOf(b);
    if (isInf(a)) {
        if (isInf(b) and sa != sb) {
            sw.* |= 0x01;
            return qnan80;
        }
        return a;
    }
    if (isInf(b)) return b;
    if (isZero(a)) {
        if (isZero(b)) return .{ .sig = 0, .exp = mkExp(if (sa == sb) sa else (rm == c.fpu.RDN), 0) };
        return b;
    }
    if (isZero(b)) return a;

    var ua = unpack80(a);
    var ub = unpack80(b);
    if (ua.e < ub.e or (ua.e == ub.e and ua.sig < ub.sig)) {
        const tmp = ua;
        ua = ub;
        ub = tmp;
    }
    const diff: u32 = @intCast(ua.e - ub.e);
    var b_hi: u64 = ub.sig;
    var b_lo: u64 = 0;
    if (diff >= 128) {
        b_hi = 0;
        b_lo = 1;
    } else if (diff >= 64) {
        const sh: u6 = @intCast(diff - 64);
        const rsh: u6 = @intCast(64 - @as(u32, sh));
        const lost = if (sh == 0) false else (ub.sig << rsh) != 0;
        b_lo = (ub.sig >> sh) | @intFromBool(lost);
        b_hi = 0;
    } else if (diff > 0) {
        const sh: u6 = @intCast(diff);
        const rsh: u6 = @intCast(64 - diff);
        b_lo = ub.sig << rsh;
        b_hi = ub.sig >> sh;
    }

    if (ua.s == ub.s) {
        const sum_hi = ua.sig +% b_hi;
        if (sum_hi < ua.sig) {
            const carry_hi = (sum_hi >> 1) | 0x8000_0000_0000_0000;
            const new_lo = (b_lo >> 1) | (sum_hi << 63) | @intFromBool((b_lo & 1) != 0);
            return roundPack80(ua.s, ua.e + 1, carry_hi, new_lo, pc, rm, sw);
        }
        return roundPack80(ua.s, ua.e, sum_hi, b_lo, pc, rm, sw);
    } else {
        const borrow: u64 = @intFromBool(b_lo != 0);
        const res_lo = 0 -% b_lo;
        const res_hi = ua.sig -% b_hi -% borrow;
        if (res_hi == 0 and res_lo == 0) {
            return .{ .sig = 0, .exp = mkExp(rm == c.fpu.RDN, 0) };
        }
        return roundPack80(ua.s, ua.e, res_hi, res_lo, pc, rm, sw);
    }
}

pub fn mul80(a: F80, b: F80, pc: u8, rm: u32, sw: *u16) F80 {
    if (isNan(a) or isNan(b)) return propagateNan80(a, b, sw);
    const s = signOf(a) != signOf(b);
    if (isInf(a) or isInf(b)) {
        if (isZero(a) or isZero(b)) {
            sw.* |= 0x01;
            return qnan80;
        }
        return .{ .sig = 0x8000_0000_0000_0000, .exp = mkExp(s, 0x7fff) };
    }
    if (isZero(a) or isZero(b)) return .{ .sig = 0, .exp = mkExp(s, 0) };
    const ua = unpack80(a);
    const ub = unpack80(b);
    const p = c.fpu.mul64(ua.sig, ub.sig);
    return roundPack80(s, ua.e + ub.e - bias80 + 1, p.hi, p.lo, pc, rm, sw);
}

pub fn div80(a: F80, b: F80, pc: u8, rm: u32, sw: *u16) F80 {
    if (isNan(a) or isNan(b)) return propagateNan80(a, b, sw);
    const s = signOf(a) != signOf(b);
    if (isInf(a)) {
        if (isInf(b)) {
            sw.* |= 0x01;
            return qnan80;
        }
        return .{ .sig = 0x8000_0000_0000_0000, .exp = mkExp(s, 0x7fff) };
    }
    if (isInf(b)) return .{ .sig = 0, .exp = mkExp(s, 0) };
    if (isZero(b)) {
        if (isZero(a)) {
            sw.* |= 0x01;
            return qnan80;
        }
        sw.* |= 0x04;
        return .{ .sig = 0x8000_0000_0000_0000, .exp = mkExp(s, 0x7fff) };
    }
    if (isZero(a)) return .{ .sig = 0, .exp = mkExp(s, 0) };

    const ua = unpack80(a);
    const ub = unpack80(b);
    var rem = ua.sig;
    var exp = ua.e - ub.e + bias80;
    var q: u64 = 0;
    var carry = false;
    if (rem < ub.sig) {
        exp -= 1;
        carry = (rem >> 63) != 0;
        rem <<= 1;
    }
    var i: u32 = 0;
    while (i < 64) : (i += 1) {
        q <<= 1;
        if (carry or rem >= ub.sig) {
            rem -%= ub.sig;
            q |= 1;
        }
        carry = (rem >> 63) != 0;
        rem <<= 1;
    }
    var lo: u64 = 0;
    if (carry or rem != 0) {
        const half_bit = carry or (rem >= ub.sig);
        if (half_bit) {
            lo |= 0x8000_0000_0000_0000;
            if (rem != ub.sig or carry) lo |= 1;
        } else {
            lo = 1;
        }
    }
    return roundPack80(s, exp, q, lo, pc, rm, sw);
}

pub fn sqrt80(a: F80, pc: u8, rm: u32, sw: *u16) F80 {
    if (isNan(a)) {
        if (isSnan(a)) sw.* |= 0x01;
        return .{ .sig = a.sig | 0x4000_0000_0000_0000, .exp = a.exp };
    }
    if (isZero(a)) return a;
    if (signOf(a)) {
        sw.* |= 0x01;
        return qnan80;
    }
    if (isInf(a)) return a;
    const ua = unpack80(a);
    const e_unbiased = ua.e - bias80;
    const odd = (e_unbiased & 1) != 0;
    const exp = ((e_unbiased - @as(i32, @intFromBool(odd))) >> 1) + bias80;
    var rem_hi: u64 = if (odd) ua.sig >> 62 else ua.sig >> 63;
    var rem_lo: u64 = if (odd) ua.sig << 2 else ua.sig << 1;
    var q: u64 = 0;
    var bit: u64 = 0x8000_0000_0000_0000;
    var i: u32 = 0;
    while (i < 64) : (i += 1) {
        const trial = (q << 1) | 1;
        _ = trial;
        const t_hi = (q >> 63) * 0;
        _ = t_hi;
        if (i == 0) {
            q = 1;
            rem_hi -= 1;
        } else {
            const new_hi = (rem_hi << 2) | (rem_lo >> 62);
            const new_lo = rem_lo << 2;
            rem_hi = new_hi;
            rem_lo = new_lo;
            const cand = (q << 2) | 1;
            if (rem_hi >= cand) {
                rem_hi -= cand;
                q = (q << 1) | 1;
            } else {
                q <<= 1;
            }
        }
        bit >>= 1;
    }
    const new_hi = (rem_hi << 2) | (rem_lo >> 62);
    const new_lo = rem_lo << 2;
    rem_hi = new_hi;
    rem_lo = new_lo;
    var lo: u64 = 0;
    const cand = (q << 2) | 1;
    if (rem_hi > cand or (rem_hi == cand and rem_lo != 0)) {
        lo = 0x8000_0000_0000_0001;
    } else if (rem_hi == cand) {
        lo = 0x8000_0000_0000_0000;
    } else if (rem_hi != 0 or rem_lo != 0) {
        lo = 1;
    }
    return roundPack80(false, exp, q, lo, pc, rm, sw);
}

fn fromF32(bits: u32) F80 {
    const s = (bits >> 31) != 0;
    const ef = (bits >> 23) & 0xff;
    const m = bits & 0x7fffff;
    if (ef == 0xff) {
        if (m == 0) return .{ .sig = 0x8000_0000_0000_0000, .exp = mkExp(s, 0x7fff) };
        return .{ .sig = 0xc000_0000_0000_0000 | (@as(u64, m) << 40), .exp = mkExp(s, 0x7fff) };
    }
    if (ef == 0) {
        if (m == 0) return .{ .sig = 0, .exp = mkExp(s, 0) };
        const lz: u32 = @clz(m);
        const shift: u6 = @intCast(lz + 32);
        const sig = @as(u64, m) << shift;
        const exp: u15 = @intCast(bias80 - 126 - @as(i32, @intCast(lz - 8)));
        return .{ .sig = sig, .exp = mkExp(s, exp) };
    }
    const exp: u15 = @intCast(@as(i32, @intCast(ef)) - 127 + bias80);
    return .{ .sig = 0x8000_0000_0000_0000 | (@as(u64, m) << 40), .exp = mkExp(s, exp) };
}

fn fromF64(bits: u64) F80 {
    const s = (bits >> 63) != 0;
    const ef = (bits >> 52) & 0x7ff;
    const m = bits & 0x000f_ffff_ffff_ffff;
    if (ef == 0x7ff) {
        if (m == 0) return .{ .sig = 0x8000_0000_0000_0000, .exp = mkExp(s, 0x7fff) };
        return .{ .sig = 0xc000_0000_0000_0000 | (m << 11), .exp = mkExp(s, 0x7fff) };
    }
    if (ef == 0) {
        if (m == 0) return .{ .sig = 0, .exp = mkExp(s, 0) };
        const lz: u32 = @clz(m);
        const sig = m << @intCast(lz);
        const exp: u15 = @intCast(bias80 - 1022 - @as(i32, @intCast(lz - 11)));
        return .{ .sig = sig, .exp = mkExp(s, exp) };
    }
    const exp: u15 = @intCast(@as(i32, @intCast(ef)) - 1023 + bias80);
    return .{ .sig = 0x8000_0000_0000_0000 | (m << 11), .exp = mkExp(s, exp) };
}

fn toF32(x: F80, rm: u32, sw: *u16) u32 {
    const s = signOf(x);
    const sb: u32 = if (s) 0x8000_0000 else 0;
    if (isNan(x)) {
        if (isSnan(x)) sw.* |= 0x01;
        return sb | 0x7fc0_0000 | @as(u32, @truncate(x.sig >> 40));
    }
    if (isInf(x)) return sb | 0x7f80_0000;
    if (isZero(x)) return sb;
    const ux = unpack80(x);
    const e_unbiased = ux.e - bias80;
    var ef = e_unbiased + 127;
    if (ef >= 255) {
        sw.* |= 0x28;
        const to_inf = (rm == c.fpu.RNE) or (rm == c.fpu.RUP and !s) or (rm == c.fpu.RDN and s);
        return sb | (if (to_inf) @as(u32, 0x7f80_0000) else @as(u32, 0x7f7f_ffff));
    }
    if (ef <= 0) {
        const sh_amt = 1 - ef;
        var sig = ux.sig;
        if (sh_amt >= 64) {
            sig = 1;
        } else {
            const lost = (sig & ((@as(u64, 1) << @intCast(sh_amt)) - 1)) != 0;
            sig = (sig >> @intCast(sh_amt)) | @intFromBool(lost);
        }
        const m = sig >> 40;
        const rem = sig & 0xff_ffff_ffff;
        if (rem != 0) sw.* |= 0x30;
        const inc = roundInc80(rm, s, m & 1, rem, 0x80_0000_0000);
        const res_m = m + @intFromBool(inc);
        return sb | @as(u32, @truncate(res_m));
    }
    var m: u32 = @truncate((ux.sig >> 40) & 0x7f_ffff);
    const rem = ux.sig & 0xff_ffff_ffff;
    if (rem != 0) sw.* |= 0x20;
    if (roundInc80(rm, s, m & 1, rem, 0x80_0000_0000)) {
        m += 1;
        if (m >= 0x80_0000) {
            m = 0;
            ef += 1;
            if (ef >= 255) {
                sw.* |= 0x28;
                return sb | 0x7f80_0000;
            }
        }
    }
    return sb | (@as(u32, @intCast(ef)) << 23) | m;
}

fn toF64(x: F80, rm: u32, sw: *u16) u64 {
    const s = signOf(x);
    const sb: u64 = if (s) 0x8000_0000_0000_0000 else 0;
    if (isNan(x)) {
        if (isSnan(x)) sw.* |= 0x01;
        return sb | 0x7ff8_0000_0000_0000 | ((x.sig >> 11) & 0x0007_ffff_ffff_ffff);
    }
    if (isInf(x)) return sb | 0x7ff0_0000_0000_0000;
    if (isZero(x)) return sb;
    const ux = unpack80(x);
    const e_unbiased = ux.e - bias80;
    var ef = e_unbiased + 1023;
    if (ef >= 2047) {
        sw.* |= 0x28;
        const to_inf = (rm == c.fpu.RNE) or (rm == c.fpu.RUP and !s) or (rm == c.fpu.RDN and s);
        return sb | (if (to_inf) @as(u64, 0x7ff0_0000_0000_0000) else @as(u64, 0x7fef_ffff_ffff_ffff));
    }
    if (ef <= 0) {
        const sh_amt = 1 - ef;
        var sig = ux.sig;
        if (sh_amt >= 64) {
            sig = 1;
        } else {
            const lost = (sig & ((@as(u64, 1) << @intCast(sh_amt)) - 1)) != 0;
            sig = (sig >> @intCast(sh_amt)) | @intFromBool(lost);
        }
        const m = sig >> 11;
        const rem = sig & 0x7ff;
        if (rem != 0) sw.* |= 0x30;
        const inc = roundInc80(rm, s, m & 1, rem, 0x400);
        return sb | (m + @intFromBool(inc));
    }
    var m: u64 = (ux.sig >> 11) & 0x000f_ffff_ffff_ffff;
    const rem = ux.sig & 0x7ff;
    if (rem != 0) sw.* |= 0x20;
    if (roundInc80(rm, s, m & 1, rem, 0x400)) {
        m += 1;
        if (m >= (@as(u64, 1) << 52)) {
            m = 0;
            ef += 1;
            if (ef >= 2047) {
                sw.* |= 0x28;
                return sb | 0x7ff0_0000_0000_0000;
            }
        }
    }
    return sb | (@as(u64, @intCast(ef)) << 52) | m;
}

fn fromSignedInt(v: i64) F80 {
    if (v == 0) return zero80_pos;
    const s = v < 0;
    const mag: u64 = if (s) 0 -% @as(u64, @bitCast(v)) else @bitCast(v);
    const lz: u32 = @clz(mag);
    const exp: u15 = @intCast(bias80 + 63 - @as(i32, @intCast(lz)));
    return .{ .sig = mag << @intCast(lz), .exp = mkExp(s, exp) };
}

fn toSignedInt(x: F80, bits: u7, rm: u32, sw: *u16) u64 {
    const minv: u64 = 0 -% (@as(u64, 1) << @intCast(bits - 1));
    if (isNan(x) or isInf(x)) {
        sw.* |= 0x01;
        return minv;
    }
    if (isZero(x)) return 0;
    const ux = unpack80(x);
    const e = ux.e - bias80;
    if (e >= @as(i32, bits) - 1) {
        if (e == @as(i32, bits) - 1 and ux.s and ux.sig == (@as(u64, 1) << 63)) {
            return minv;
        }
        sw.* |= 0x01;
        return minv;
    }
    var mag: u64 = 0;
    var rem: u64 = 0;
    var half: u64 = 0x8000_0000_0000_0000;
    if (e >= 0) {
        const sh: u6 = @intCast(63 - e);
        mag = ux.sig >> sh;
        if (sh > 0) {
            const rsh: u6 = @intCast(64 - @as(u32, sh));
            rem = ux.sig << rsh;
        }
    } else {
        const sh_amt = -e;
        if (sh_amt >= 64) {
            rem = 1;
        } else {
            const sh: u6 = @intCast(sh_amt - 1);
            rem = ux.sig >> sh;
            if (sh > 0) {
                const rsh: u6 = @intCast(64 - @as(u32, sh));
                if ((ux.sig << rsh) != 0) rem |= 1;
            }
        }
        half = 0x8000_0000_0000_0000;
    }
    if (rem != 0) sw.* |= 0x20;
    if (roundInc80(rm, ux.s, mag & 1, rem, half)) mag +%= 1;
    const limit: u64 = if (ux.s) (@as(u64, 1) << @intCast(bits - 1)) else (@as(u64, 1) << @intCast(bits - 1)) - 1;
    if (mag > limit) {
        sw.* |= 0x01;
        return minv;
    }
    return if (ux.s) 0 -% mag else mag;
}

fn roundInt80(x: F80, rm: u32, sw: *u16) F80 {
    if (isNan(x)) {
        if (isSnan(x)) sw.* |= 0x01;
        return .{ .sig = x.sig | 0x4000_0000_0000_0000, .exp = x.exp };
    }
    if (isInf(x) or isZero(x)) return x;
    const ux = unpack80(x);
    const e = ux.e - bias80;
    if (e >= 63) return x;
    if (e < 0) {
        sw.* |= 0x20;
        const mag_one = switch (rm) {
            c.fpu.RNE => e == -1 and ux.sig > 0x8000_0000_0000_0000,
            c.fpu.RDN => ux.s,
            c.fpu.RUP => !ux.s,
            else => false,
        };
        if (mag_one) return .{ .sig = 0x8000_0000_0000_0000, .exp = mkExp(ux.s, bias80) };
        return .{ .sig = 0, .exp = mkExp(ux.s, 0) };
    }
    const frac_bits: u6 = @intCast(63 - e);
    const frac_mask = (@as(u64, 1) << frac_bits) - 1;
    const frac = ux.sig & frac_mask;
    if (frac == 0) return x;
    sw.* |= 0x20;
    const half = @as(u64, 1) << (frac_bits - 1);
    const lsb = (ux.sig >> frac_bits) & 1;
    const inc = roundInc80(rm, ux.s, lsb, frac, half);
    var sig = ux.sig & ~frac_mask;
    var exp = ux.e;
    if (inc) {
        const add_v = @as(u64, 1) << frac_bits;
        const prev = sig;
        sig +%= add_v;
        if (sig < prev) {
            sig = 0x8000_0000_0000_0000;
            exp += 1;
        }
    }
    return .{ .sig = sig, .exp = mkExp(ux.s, @intCast(exp)) };
}

fn cmp80(a: F80, b: F80, unordered_ie: bool, sw: *u16) struct { c3: bool, c2: bool, c0: bool } {
    if (isNan(a) or isNan(b)) {
        if (unordered_ie or isSnan(a) or isSnan(b)) sw.* |= 0x01;
        return .{ .c3 = true, .c2 = true, .c0 = true };
    }
    if (isZero(a) and isZero(b)) return .{ .c3 = true, .c2 = false, .c0 = false };
    const sa = signOf(a);
    const sb = signOf(b);
    if (sa != sb) return .{ .c3 = false, .c2 = false, .c0 = sa };
    const ua = unpack80(a);
    const ub = unpack80(b);
    const lt_abs = ua.e < ub.e or (ua.e == ub.e and ua.sig < ub.sig);
    const eq_abs = ua.e == ub.e and ua.sig == ub.sig;
    if (eq_abs) return .{ .c3 = true, .c2 = false, .c0 = false };
    const lt = if (sa) !lt_abs else lt_abs;
    return .{ .c3 = false, .c2 = false, .c0 = lt };
}

const const_pi: F80 = .{ .sig = 0xc90f_daa2_2168_c235, .exp = 0x4000 };
const const_l2t: F80 = .{ .sig = 0xd49a_784b_cd1b_8afe, .exp = 0x4000 };
const const_l2e: F80 = .{ .sig = 0xb8aa_3b29_5c17_f0bc, .exp = 0x3fff };
const const_lg2: F80 = .{ .sig = 0x9a20_9a84_fbcff_799 & 0xffff_ffff_ffff_ffff, .exp = 0x3ffd };
const const_ln2: F80 = .{ .sig = 0xb172_17f7_d1cf_79ac, .exp = 0x3ffe };
const const_one: F80 = .{ .sig = 0x8000_0000_0000_0000, .exp = 0x3fff };
const const_half_pi: F80 = .{ .sig = 0xc90f_daa2_2168_c235, .exp = 0x3fff };
const const_two_pi: F80 = .{ .sig = 0xc90f_daa2_2168_c235, .exp = 0x4001 };

fn f80FromF64(v: f64) F80 {
    return fromF64(@bitCast(v));
}

fn prem80(a: F80, b: F80, round_nearest: bool, sw: *u16) F80 {
    if (isNan(a) or isNan(b)) return propagateNan80(a, b, sw);
    if (isInf(a) or isZero(b)) {
        sw.* |= 0x01;
        return qnan80;
    }
    if (isZero(a) or isInf(b)) {
        sw.* &= ~@as(u16, 0x4700);
        return a;
    }
    const ua = unpack80(a);
    const ub = unpack80(b);
    const diff = ua.e - ub.e;
    sw.* &= ~@as(u16, 0x4700);
    if (diff < 0) {
        if (round_nearest and diff == -1) {
            const half_b: F80 = .{ .sig = ub.sig, .exp = mkExp(false, @intCast(ub.e - 1)) };
            var dummy: u16 = 0;
            const cmp = cmp80(.{ .sig = ua.sig, .exp = mkExp(false, @intCast(ua.e)) }, half_b, false, &dummy);
            if (!cmp.c0 and !cmp.c3) {
                const r = add80(a, .{ .sig = ub.sig, .exp = mkExp(ua.s, @intCast(ub.e)) }, true, 64, c.fpu.RNE, sw);
                sw.* |= 0x0200;
                return r;
            }
        }
        return a;
    }
    const steps: i32 = if (diff < 64) diff else 63;
    var rem = ua.sig;
    var q: u64 = 0;
    var k: i32 = 0;
    while (k <= steps) : (k += 1) {
        q <<= 1;
        if (rem >= ub.sig) {
            rem -= ub.sig;
            q |= 1;
        }
        if (k < steps) rem <<= 1;
    }
    if (diff >= 64) {
        sw.* |= 0x0400;
        return roundPack80(ua.s, ua.e - steps, rem, 0, 64, c.fpu.RNE, sw);
    }
    var res = if (rem == 0) F80{ .sig = 0, .exp = mkExp(ua.s, 0) } else roundPack80(ua.s, ub.e, rem, 0, 64, c.fpu.RNE, sw);
    if (round_nearest and !isZero(res)) {
        const half_b: F80 = .{ .sig = ub.sig, .exp = mkExp(false, @intCast(ub.e - 1)) };
        var dummy: u16 = 0;
        const cmp = cmp80(.{ .sig = res.sig, .exp = res.exp & 0x7fff }, half_b, false, &dummy);
        if ((!cmp.c0 and !cmp.c3) or (cmp.c3 and (q & 1) != 0)) {
            res = add80(res, .{ .sig = ub.sig, .exp = mkExp(ua.s, @intCast(ub.e)) }, true, 64, c.fpu.RNE, sw);
            q +%= 1;
        }
    }
    if ((q & 1) != 0) sw.* |= 0x0200;
    if ((q & 2) != 0) sw.* |= 0x0400;
    if ((q & 4) != 0) sw.* |= 0x0100;
    return res;
}

fn fscale80(x: F80, s: F80, pc: u8, rm: u32, sw: *u16) F80 {
    if (isNan(x) or isNan(s)) return propagateNan80(x, s, sw);
    if (isInf(s)) {
        if (signOf(s)) {
            if (isInf(x)) {
                sw.* |= 0x01;
                return qnan80;
            }
            return .{ .sig = 0, .exp = mkExp(signOf(x), 0) };
        }
        if (isZero(x)) {
            sw.* |= 0x01;
            return qnan80;
        }
        return .{ .sig = 0x8000_0000_0000_0000, .exp = mkExp(signOf(x), 0x7fff) };
    }
    if (isZero(x) or isInf(x)) return x;
    var dummy: u16 = 0;
    const trunc = roundInt80(s, c.fpu.RTZ, &dummy);
    const scale_i = toSignedInt(trunc, 32, c.fpu.RTZ, &dummy);
    const ux = unpack80(x);
    const n: i32 = @as(i32, @truncate(@as(i64, @bitCast(scale_i))));
    return roundPack80(ux.s, ux.e + n, ux.sig, 0, pc, rm, sw);
}

fn exp2Frac80(x: F80) F80 {
    var sw: u16 = 0;
    const z = mul80(x, const_ln2, 64, c.fpu.RNE, &sw);
    var term = const_one;
    var sum = const_one;
    var k: i64 = 1;
    while (k <= 28) : (k += 1) {
        const kd = fromSignedInt(k);
        term = div80(mul80(term, z, 64, c.fpu.RNE, &sw), kd, 64, c.fpu.RNE, &sw);
        sum = add80(sum, term, false, 64, c.fpu.RNE, &sw);
    }
    return sum;
}

fn f2xm180(x: F80, sw: *u16) F80 {
    if (isNan(x)) {
        if (isSnan(x)) sw.* |= 0x01;
        return .{ .sig = x.sig | 0x4000_0000_0000_0000, .exp = x.exp };
    }
    if (isZero(x)) return x;
    const z = mul80(x, const_ln2, 64, c.fpu.RNE, sw);
    var term = z;
    var sum = z;
    var k: i64 = 2;
    while (k <= 28) : (k += 1) {
        const kd = fromSignedInt(k);
        term = div80(mul80(term, z, 64, c.fpu.RNE, sw), kd, 64, c.fpu.RNE, sw);
        sum = add80(sum, term, false, 64, c.fpu.RNE, sw);
    }
    return sum;
}

fn log2Pos80(x: F80, sw: *u16) F80 {
    const ux = unpack80(x);
    var k: i64 = ux.e - bias80;
    var m: F80 = .{ .sig = ux.sig, .exp = bias80 };
    const sqrt2_sig: u64 = 0xb504_f333_f9de_6484;
    if (m.sig > sqrt2_sig) {
        m.exp = bias80 - 1;
        k += 1;
    }
    const num = add80(m, const_one, true, 64, c.fpu.RNE, sw);
    const den = add80(m, const_one, false, 64, c.fpu.RNE, sw);
    const u = div80(num, den, 64, c.fpu.RNE, sw);
    const usq = mul80(u, u, 64, c.fpu.RNE, sw);
    var term = u;
    var sum = u;
    var j: i64 = 3;
    while (j <= 39) : (j += 2) {
        term = mul80(term, usq, 64, c.fpu.RNE, sw);
        sum = add80(sum, div80(term, fromSignedInt(j), 64, c.fpu.RNE, sw), false, 64, c.fpu.RNE, sw);
    }
    const ln_m = mul80(sum, fromSignedInt(2), 64, c.fpu.RNE, sw);
    const log2_m = mul80(ln_m, const_l2e, 64, c.fpu.RNE, sw);
    return add80(fromSignedInt(k), log2_m, false, 64, c.fpu.RNE, sw);
}

fn fyl2x80(y: F80, x: F80, plus1: bool, sw: *u16) F80 {
    if (isNan(y) or isNan(x)) return propagateNan80(y, x, sw);
    const xp = if (plus1) add80(x, const_one, false, 64, c.fpu.RNE, sw) else x;
    if (signOf(xp) and !isZero(xp)) {
        sw.* |= 0x01;
        return qnan80;
    }
    if (isZero(xp)) {
        if (isZero(y)) {
            sw.* |= 0x01;
            return qnan80;
        }
        sw.* |= 0x04;
        return .{ .sig = 0x8000_0000_0000_0000, .exp = mkExp(!signOf(y), 0x7fff) };
    }
    if (isInf(xp)) {
        if (isZero(y)) {
            sw.* |= 0x01;
            return qnan80;
        }
        return .{ .sig = 0x8000_0000_0000_0000, .exp = mkExp(signOf(y), 0x7fff) };
    }
    if (plus1 and isZero(x)) return mul80(y, x, 64, c.fpu.RNE, sw);
    return mul80(y, log2Pos80(xp, sw), 64, c.fpu.RNE, sw);
}

fn atanUnit80(z: F80, sw: *u16) F80 {
    const tan_pi8: F80 = .{ .sig = 0xd413_cccf_e779_9211, .exp = 0x3ffd };
    var dummy: u16 = 0;
    const cmp = cmp80(z, tan_pi8, false, &dummy);
    if (!cmp.c0 and !cmp.c3) {
        const num = add80(z, const_one, true, 64, c.fpu.RNE, sw);
        const den = add80(z, const_one, false, 64, c.fpu.RNE, sw);
        const u = div80(num, den, 64, c.fpu.RNE, sw);
        const pi4: F80 = .{ .sig = const_pi.sig, .exp = const_pi.exp - 2 };
        return add80(pi4, atanUnit80(u, sw), false, 64, c.fpu.RNE, sw);
    }
    const z2 = mul80(z, z, 64, c.fpu.RNE, sw);
    var term = z;
    var sum = z;
    var k: i64 = 3;
    var neg = true;
    while (k <= 45) : (k += 2) {
        term = mul80(term, z2, 64, c.fpu.RNE, sw);
        sum = add80(sum, div80(term, fromSignedInt(k), 64, c.fpu.RNE, sw), neg, 64, c.fpu.RNE, sw);
        neg = !neg;
    }
    return sum;
}

fn fpatan80(y: F80, x: F80, sw: *u16) F80 {
    if (isNan(y) or isNan(x)) return propagateNan80(y, x, sw);
    const sy = signOf(y);
    const sx = signOf(x);
    if (isZero(y)) {
        if (sx) return .{ .sig = const_pi.sig, .exp = mkExp(sy, @truncate(const_pi.exp)) };
        return .{ .sig = 0, .exp = mkExp(sy, 0) };
    }
    if (isInf(x) and isInf(y)) {
        const pi4: F80 = .{ .sig = const_pi.sig, .exp = const_pi.exp - 2 };
        const a = if (sx) add80(const_pi, pi4, true, 64, c.fpu.RNE, sw) else pi4;
        return .{ .sig = a.sig, .exp = mkExp(sy, @truncate(a.exp & 0x7fff)) };
    }
    if (isInf(x)) {
        if (sx) return .{ .sig = const_pi.sig, .exp = mkExp(sy, @truncate(const_pi.exp)) };
        return .{ .sig = 0, .exp = mkExp(sy, 0) };
    }
    if (isZero(x) or isInf(y)) {
        return .{ .sig = const_half_pi.sig, .exp = mkExp(sy, @truncate(const_half_pi.exp)) };
    }
    const ax: F80 = .{ .sig = x.sig, .exp = x.exp & 0x7fff };
    const ay: F80 = .{ .sig = y.sig, .exp = y.exp & 0x7fff };
    var dummy: u16 = 0;
    const cmp = cmp80(ay, ax, false, &dummy);
    var res: F80 = undefined;
    if (cmp.c0 or cmp.c3) {
        res = atanUnit80(div80(ay, ax, 64, c.fpu.RNE, sw), sw);
    } else {
        res = add80(const_half_pi, atanUnit80(div80(ax, ay, 64, c.fpu.RNE, sw), sw), true, 64, c.fpu.RNE, sw);
    }
    if (sx) res = add80(const_pi, res, true, 64, c.fpu.RNE, sw);
    return .{ .sig = res.sig, .exp = mkExp(sy, @truncate(res.exp & 0x7fff)) };
}

fn sincos80(x_in: F80, sw: *u16) ?struct { s: F80, c: F80 } {
    if (isNan(x_in)) {
        if (isSnan(x_in)) sw.* |= 0x01;
        const n = F80{ .sig = x_in.sig | 0x4000_0000_0000_0000, .exp = x_in.exp };
        return .{ .s = n, .c = n };
    }
    if (isInf(x_in)) {
        sw.* |= 0x01;
        return .{ .s = qnan80, .c = qnan80 };
    }
    const ux = unpack80(x_in);
    if (ux.e - bias80 >= 63) {
        sw.* |= 0x0400;
        return null;
    }
    sw.* &= ~@as(u16, 0x0400);
    if (isZero(x_in)) return .{ .s = x_in, .c = const_one };
    const ax: F80 = .{ .sig = x_in.sig, .exp = x_in.exp & 0x7fff };
    const q_f = roundInt80(div80(ax, const_half_pi, 64, c.fpu.RNE, sw), c.fpu.RNE, sw);
    const qi_raw = toSignedInt(q_f, 64, c.fpu.RNE, sw);
    const quad: u2 = @truncate(qi_raw & 3);
    const r = add80(ax, mul80(q_f, const_half_pi, 64, c.fpu.RNE, sw), true, 64, c.fpu.RNE, sw);
    const r2 = mul80(r, r, 64, c.fpu.RNE, sw);
    var sin_t = r;
    var sin_r = r;
    var cos_t = const_one;
    var cos_r = const_one;
    var k: i64 = 1;
    while (k <= 12) : (k += 1) {
        cos_t = mul80(cos_t, div80(r2, fromSignedInt((2 * k - 1) * (2 * k)), 64, c.fpu.RNE, sw), 64, c.fpu.RNE, sw);
        cos_r = add80(cos_r, cos_t, (k & 1) != 0, 64, c.fpu.RNE, sw);
        sin_t = mul80(sin_t, div80(r2, fromSignedInt((2 * k) * (2 * k + 1)), 64, c.fpu.RNE, sw), 64, c.fpu.RNE, sw);
        sin_r = add80(sin_r, sin_t, (k & 1) != 0, 64, c.fpu.RNE, sw);
    }
    var sin_out: F80 = undefined;
    var cos_out: F80 = undefined;
    switch (quad) {
        0 => {
            sin_out = sin_r;
            cos_out = cos_r;
        },
        1 => {
            sin_out = cos_r;
            cos_out = .{ .sig = sin_r.sig, .exp = sin_r.exp ^ 0x8000 };
        },
        2 => {
            sin_out = .{ .sig = sin_r.sig, .exp = sin_r.exp ^ 0x8000 };
            cos_out = .{ .sig = cos_r.sig, .exp = cos_r.exp ^ 0x8000 };
        },
        3 => {
            sin_out = .{ .sig = cos_r.sig, .exp = cos_r.exp ^ 0x8000 };
            cos_out = sin_r;
        },
    }
    if (ux.s) sin_out = .{ .sig = sin_out.sig, .exp = sin_out.exp ^ 0x8000 };
    return .{ .s = sin_out, .c = cos_out };
}

inline fn getSt(r: *const c.Regs, i: u3) F80 {
    const p = c.x87Phys(r, i);
    return .{ .sig = r.st[p].sig, .exp = r.st[p].exp };
}

inline fn setSt(r: *c.Regs, i: u3, v: F80) void {
    const p = c.x87Phys(r, i);
    r.st[p].sig = v.sig;
    r.st[p].exp = v.exp;
    c.x87SetTag(r, p, classifyTag(v.sig, v.exp));
}

inline fn pushSt(r: *c.Regs, v: F80) void {
    const top = c.x87Top(r) -% 1;
    c.x87SetTop(r, top);
    r.st[top].sig = v.sig;
    r.st[top].exp = v.exp;
    c.x87SetTag(r, top, classifyTag(v.sig, v.exp));
}

inline fn popSt(r: *c.Regs) void {
    const top = c.x87Top(r);
    c.x87SetTag(r, top, 3);
    c.x87SetTop(r, top +% 1);
}

inline fn setCFlags(r: *c.Regs, c3: bool, c2: bool, c1: bool, c0: bool) void {
    var sw = r.fpu_sw & ~@as(u16, 0x4700);
    if (c0) sw |= 0x0100;
    if (c1) sw |= 0x0200;
    if (c2) sw |= 0x0400;
    if (c3) sw |= 0x4000;
    r.fpu_sw = sw;
}

pub fn execWait(s: c.St) c.Exit {
    _ = s;
    return .next;
}

pub fn exec(s: c.St, insn: d.Insn, next_rip: u64) c.Error!c.Exit {
    const r = s.r;
    const pc = pcBits(r.fpu_cw);
    const rm = rcToFpu(r.fpu_cw);
    const reg: u3 = @truncate((insn.modrm >> 3) & 7);
    const idx: u3 = @truncate(insn.modrm & 7);

    if (!insn.isReg()) {
        const va = try d.effectiveAddress(s, insn, next_rip);
        switch (insn.op) {
            0xd8, 0xdc => {
                const mem_v = if (insn.op == 0xd8) fromF32(try c.readMem(s, u32, va)) else fromF64(try c.readMem(s, u64, va));
                const st0 = getSt(r, 0);
                switch (reg) {
                    0 => setSt(r, 0, add80(st0, mem_v, false, pc, rm, &r.fpu_sw)),
                    1 => setSt(r, 0, mul80(st0, mem_v, pc, rm, &r.fpu_sw)),
                    2 => {
                        const cmp = cmp80(st0, mem_v, true, &r.fpu_sw);
                        setCFlags(r, cmp.c3, cmp.c2, false, cmp.c0);
                    },
                    3 => {
                        const cmp = cmp80(st0, mem_v, true, &r.fpu_sw);
                        setCFlags(r, cmp.c3, cmp.c2, false, cmp.c0);
                        popSt(r);
                    },
                    4 => setSt(r, 0, add80(st0, mem_v, true, pc, rm, &r.fpu_sw)),
                    5 => setSt(r, 0, add80(mem_v, st0, true, pc, rm, &r.fpu_sw)),
                    6 => setSt(r, 0, div80(st0, mem_v, pc, rm, &r.fpu_sw)),
                    7 => setSt(r, 0, div80(mem_v, st0, pc, rm, &r.fpu_sw)),
                }
            },
            0xd9 => switch (reg) {
                0 => pushSt(r, fromF32(try c.readMem(s, u32, va))),
                2 => try c.writeMem(s, u32, va, toF32(getSt(r, 0), rm, &r.fpu_sw)),
                3 => {
                    try c.writeMem(s, u32, va, toF32(getSt(r, 0), rm, &r.fpu_sw));
                    popSt(r);
                },
                4 => try fldenv(s, va, insn.p_66),
                5 => r.fpu_cw = try c.readMem(s, u16, va),
                6 => try fstenv(s, va, insn.p_66),
                7 => try c.writeMem(s, u16, va, r.fpu_cw),
                1 => return c.ill(s, insn.rawWord()),
            },
            0xda, 0xde => {
                const int_v = if (insn.op == 0xda)
                    fromSignedInt(@as(i32, @bitCast(try c.readMem(s, u32, va))))
                else
                    fromSignedInt(@as(i16, @bitCast(try c.readMem(s, u16, va))));
                const st0 = getSt(r, 0);
                switch (reg) {
                    0 => setSt(r, 0, add80(st0, int_v, false, pc, rm, &r.fpu_sw)),
                    1 => setSt(r, 0, mul80(st0, int_v, pc, rm, &r.fpu_sw)),
                    2 => {
                        const cmp = cmp80(st0, int_v, true, &r.fpu_sw);
                        setCFlags(r, cmp.c3, cmp.c2, false, cmp.c0);
                    },
                    3 => {
                        const cmp = cmp80(st0, int_v, true, &r.fpu_sw);
                        setCFlags(r, cmp.c3, cmp.c2, false, cmp.c0);
                        popSt(r);
                    },
                    4 => setSt(r, 0, add80(st0, int_v, true, pc, rm, &r.fpu_sw)),
                    5 => setSt(r, 0, add80(int_v, st0, true, pc, rm, &r.fpu_sw)),
                    6 => setSt(r, 0, div80(st0, int_v, pc, rm, &r.fpu_sw)),
                    7 => setSt(r, 0, div80(int_v, st0, pc, rm, &r.fpu_sw)),
                }
            },
            0xdb => switch (reg) {
                0 => pushSt(r, fromSignedInt(@as(i32, @bitCast(try c.readMem(s, u32, va))))),
                1 => {
                    const v: u32 = @truncate(toSignedInt(getSt(r, 0), 32, c.fpu.RTZ, &r.fpu_sw));
                    try c.writeMem(s, u32, va, v);
                    popSt(r);
                },
                2 => try c.writeMem(s, u32, va, @truncate(toSignedInt(getSt(r, 0), 32, rm, &r.fpu_sw))),
                3 => {
                    try c.writeMem(s, u32, va, @truncate(toSignedInt(getSt(r, 0), 32, rm, &r.fpu_sw)));
                    popSt(r);
                },
                5 => {
                    const sig = try c.readMem(s, u64, va);
                    const exp = try c.readMem(s, u16, va +% 8);
                    pushSt(r, .{ .sig = sig, .exp = exp });
                },
                7 => {
                    const st0 = getSt(r, 0);
                    try s.m.probe(va, .write);
                    try s.m.probe(va +% 9, .write);
                    try c.writeMem(s, u64, va, st0.sig);
                    try c.writeMem(s, u16, va +% 8, st0.exp);
                    popSt(r);
                },
                else => return c.ill(s, insn.rawWord()),
            },
            0xdd => switch (reg) {
                0 => pushSt(r, fromF64(try c.readMem(s, u64, va))),
                1 => {
                    const v = toSignedInt(getSt(r, 0), 64, c.fpu.RTZ, &r.fpu_sw);
                    try c.writeMem(s, u64, va, v);
                    popSt(r);
                },
                2 => try c.writeMem(s, u64, va, toF64(getSt(r, 0), rm, &r.fpu_sw)),
                3 => {
                    try c.writeMem(s, u64, va, toF64(getSt(r, 0), rm, &r.fpu_sw));
                    popSt(r);
                },
                4 => try frstor(s, va, insn.p_66),
                6 => try fsave(s, va, insn.p_66),
                7 => try c.writeMem(s, u16, va, r.fpu_sw),
                5 => return c.ill(s, insn.rawWord()),
            },
            0xdf => switch (reg) {
                0 => pushSt(r, fromSignedInt(@as(i16, @bitCast(try c.readMem(s, u16, va))))),
                1 => {
                    const v: u16 = @truncate(toSignedInt(getSt(r, 0), 16, c.fpu.RTZ, &r.fpu_sw));
                    try c.writeMem(s, u16, va, v);
                    popSt(r);
                },
                2 => try c.writeMem(s, u16, va, @truncate(toSignedInt(getSt(r, 0), 16, rm, &r.fpu_sw))),
                3 => {
                    try c.writeMem(s, u16, va, @truncate(toSignedInt(getSt(r, 0), 16, rm, &r.fpu_sw)));
                    popSt(r);
                },
                4 => try fbld(s, va),
                5 => pushSt(r, fromSignedInt(@as(i64, @bitCast(try c.readMem(s, u64, va))))),
                6 => try fbstp(s, va, rm),
                7 => {
                    try c.writeMem(s, u64, va, toSignedInt(getSt(r, 0), 64, rm, &r.fpu_sw));
                    popSt(r);
                },
            },
            else => unreachable,
        }
        return .next;
    }

    switch (insn.op) {
        0xd8 => {
            const st0 = getSt(r, 0);
            const sti = getSt(r, idx);
            switch (reg) {
                0 => setSt(r, 0, add80(st0, sti, false, pc, rm, &r.fpu_sw)),
                1 => setSt(r, 0, mul80(st0, sti, pc, rm, &r.fpu_sw)),
                2 => {
                    const cmp = cmp80(st0, sti, true, &r.fpu_sw);
                    setCFlags(r, cmp.c3, cmp.c2, false, cmp.c0);
                },
                3 => {
                    const cmp = cmp80(st0, sti, true, &r.fpu_sw);
                    setCFlags(r, cmp.c3, cmp.c2, false, cmp.c0);
                    popSt(r);
                },
                4 => setSt(r, 0, add80(st0, sti, true, pc, rm, &r.fpu_sw)),
                5 => setSt(r, 0, add80(sti, st0, true, pc, rm, &r.fpu_sw)),
                6 => setSt(r, 0, div80(st0, sti, pc, rm, &r.fpu_sw)),
                7 => setSt(r, 0, div80(sti, st0, pc, rm, &r.fpu_sw)),
            }
        },
        0xd9 => switch (insn.modrm) {
            0xc0...0xc7 => pushSt(r, getSt(r, idx)),
            0xc8...0xcf => {
                const tmp = getSt(r, 0);
                setSt(r, 0, getSt(r, idx));
                setSt(r, idx, tmp);
            },
            0xd0 => {},
            0xe0 => {
                const st0 = getSt(r, 0);
                setSt(r, 0, .{ .sig = st0.sig, .exp = st0.exp ^ 0x8000 });
            },
            0xe1 => {
                const st0 = getSt(r, 0);
                setSt(r, 0, .{ .sig = st0.sig, .exp = st0.exp & 0x7fff });
            },
            0xe4 => {
                const cmp = cmp80(getSt(r, 0), zero80_pos, true, &r.fpu_sw);
                setCFlags(r, cmp.c3, cmp.c2, false, cmp.c0);
            },
            0xe5 => fxam(r),
            0xe8 => pushSt(r, const_one),
            0xe9 => pushSt(r, const_l2t),
            0xea => pushSt(r, const_l2e),
            0xeb => pushSt(r, const_pi),
            0xec => pushSt(r, const_lg2),
            0xed => pushSt(r, const_ln2),
            0xee => pushSt(r, zero80_pos),
            0xf0 => setSt(r, 0, f2xm180(getSt(r, 0), &r.fpu_sw)),
            0xf1 => {
                const res = fyl2x80(getSt(r, 1), getSt(r, 0), false, &r.fpu_sw);
                popSt(r);
                setSt(r, 0, res);
            },
            0xf2 => {
                if (sincos80(getSt(r, 0), &r.fpu_sw)) |sc| {
                    setSt(r, 0, div80(sc.s, sc.c, pc, rm, &r.fpu_sw));
                    pushSt(r, const_one);
                }
            },
            0xf3 => {
                const res = fpatan80(getSt(r, 1), getSt(r, 0), &r.fpu_sw);
                popSt(r);
                setSt(r, 0, res);
            },
            0xf4 => {
                const st0 = getSt(r, 0);
                if (isNan(st0)) {
                    if (isSnan(st0)) r.fpu_sw |= 0x01;
                    setSt(r, 0, .{ .sig = st0.sig | 0x4000_0000_0000_0000, .exp = st0.exp });
                    pushSt(r, .{ .sig = st0.sig | 0x4000_0000_0000_0000, .exp = st0.exp });
                } else if (isInf(st0)) {
                    setSt(r, 0, st0);
                    pushSt(r, st0);
                } else if (isZero(st0)) {
                    r.fpu_sw |= 0x04;
                    setSt(r, 0, .{ .sig = 0x8000_0000_0000_0000, .exp = mkExp(!signOf(st0), 0x7fff) });
                    pushSt(r, st0);
                } else {
                    const u = unpack80(st0);
                    setSt(r, 0, fromSignedInt(u.e - bias80));
                    pushSt(r, .{ .sig = u.sig, .exp = mkExp(u.s, bias80) });
                }
            },
            0xf5 => setSt(r, 0, prem80(getSt(r, 0), getSt(r, 1), true, &r.fpu_sw)),
            0xf6 => c.x87SetTop(r, c.x87Top(r) -% 1),
            0xf7 => c.x87SetTop(r, c.x87Top(r) +% 1),
            0xf8 => setSt(r, 0, prem80(getSt(r, 0), getSt(r, 1), false, &r.fpu_sw)),
            0xf9 => {
                const res = fyl2x80(getSt(r, 1), getSt(r, 0), true, &r.fpu_sw);
                popSt(r);
                setSt(r, 0, res);
            },
            0xfa => setSt(r, 0, sqrt80(getSt(r, 0), pc, rm, &r.fpu_sw)),
            0xfb => {
                if (sincos80(getSt(r, 0), &r.fpu_sw)) |sc| {
                    setSt(r, 0, sc.s);
                    pushSt(r, sc.c);
                }
            },
            0xfc => setSt(r, 0, roundInt80(getSt(r, 0), rm, &r.fpu_sw)),
            0xfd => setSt(r, 0, fscale80(getSt(r, 0), getSt(r, 1), pc, rm, &r.fpu_sw)),
            0xfe => {
                if (sincos80(getSt(r, 0), &r.fpu_sw)) |sc| setSt(r, 0, sc.s);
            },
            0xff => {
                if (sincos80(getSt(r, 0), &r.fpu_sw)) |sc| setSt(r, 0, sc.c);
            },
            else => return c.ill(s, insn.rawWord()),
        },
        0xda => {
            if (insn.modrm == 0xe9) {
                const cmp = cmp80(getSt(r, 0), getSt(r, 1), false, &r.fpu_sw);
                setCFlags(r, cmp.c3, cmp.c2, false, cmp.c0);
                popSt(r);
                popSt(r);
            } else {
                const take = switch (reg) {
                    0 => (r.rflags & c.CF) != 0,
                    1 => (r.rflags & c.ZF) != 0,
                    2 => (r.rflags & (c.CF | c.ZF)) != 0,
                    3 => (r.rflags & c.PF) != 0,
                    else => return c.ill(s, insn.rawWord()),
                };
                if (take) setSt(r, 0, getSt(r, idx));
            }
        },
        0xdb => {
            if (insn.modrm == 0xe2) {
                r.fpu_sw &= 0x7f00;
            } else if (insn.modrm == 0xe3) {
                initState(r);
            } else if (insn.modrm == 0xe0 or insn.modrm == 0xe1 or insn.modrm == 0xe4) {} else if (reg == 5 or reg == 6) {
                const cmp = cmp80(getSt(r, 0), getSt(r, idx), reg == 6, &r.fpu_sw);
                var f = r.rflags & ~(c.ZF | c.PF | c.CF | c.OF | c.SF | c.AF);
                if (cmp.c3) f |= c.ZF;
                if (cmp.c2) f |= c.PF;
                if (cmp.c0) f |= c.CF;
                r.rflags = f;
            } else if (reg <= 3) {
                const take = switch (reg) {
                    0 => (r.rflags & c.CF) == 0,
                    1 => (r.rflags & c.ZF) == 0,
                    2 => (r.rflags & (c.CF | c.ZF)) == 0,
                    3 => (r.rflags & c.PF) == 0,
                    else => unreachable,
                };
                if (take) setSt(r, 0, getSt(r, idx));
            } else {
                return c.ill(s, insn.rawWord());
            }
        },
        0xdc => {
            const st0 = getSt(r, 0);
            const sti = getSt(r, idx);
            switch (reg) {
                0 => setSt(r, idx, add80(sti, st0, false, pc, rm, &r.fpu_sw)),
                1 => setSt(r, idx, mul80(sti, st0, pc, rm, &r.fpu_sw)),
                4 => setSt(r, idx, add80(st0, sti, true, pc, rm, &r.fpu_sw)),
                5 => setSt(r, idx, add80(sti, st0, true, pc, rm, &r.fpu_sw)),
                6 => setSt(r, idx, div80(st0, sti, pc, rm, &r.fpu_sw)),
                7 => setSt(r, idx, div80(sti, st0, pc, rm, &r.fpu_sw)),
                else => return c.ill(s, insn.rawWord()),
            }
        },
        0xdd => switch (reg) {
            0 => c.x87SetTag(r, c.x87Phys(r, idx), 3),
            2 => setSt(r, idx, getSt(r, 0)),
            3 => {
                setSt(r, idx, getSt(r, 0));
                popSt(r);
            },
            4 => {
                const cmp = cmp80(getSt(r, 0), getSt(r, idx), false, &r.fpu_sw);
                setCFlags(r, cmp.c3, cmp.c2, false, cmp.c0);
            },
            5 => {
                const cmp = cmp80(getSt(r, 0), getSt(r, idx), false, &r.fpu_sw);
                setCFlags(r, cmp.c3, cmp.c2, false, cmp.c0);
                popSt(r);
            },
            else => return c.ill(s, insn.rawWord()),
        },
        0xde => {
            const st0 = getSt(r, 0);
            const sti = getSt(r, idx);
            switch (reg) {
                0 => setSt(r, idx, add80(sti, st0, false, pc, rm, &r.fpu_sw)),
                1 => setSt(r, idx, mul80(sti, st0, pc, rm, &r.fpu_sw)),
                3 => {
                    if (idx != 1) return c.ill(s, insn.rawWord());
                    const cmp = cmp80(st0, sti, true, &r.fpu_sw);
                    setCFlags(r, cmp.c3, cmp.c2, false, cmp.c0);
                    popSt(r);
                },
                4 => setSt(r, idx, add80(st0, sti, true, pc, rm, &r.fpu_sw)),
                5 => setSt(r, idx, add80(sti, st0, true, pc, rm, &r.fpu_sw)),
                6 => setSt(r, idx, div80(st0, sti, pc, rm, &r.fpu_sw)),
                7 => setSt(r, idx, div80(sti, st0, pc, rm, &r.fpu_sw)),
                2 => return c.ill(s, insn.rawWord()),
            }
            popSt(r);
        },
        0xdf => {
            if (insn.modrm == 0xe0) {
                c.setGpr(r, c.RAX, 16, false, r.fpu_sw);
            } else if (reg == 5 or reg == 6) {
                const cmp = cmp80(getSt(r, 0), getSt(r, idx), reg == 6, &r.fpu_sw);
                var f = r.rflags & ~(c.ZF | c.PF | c.CF | c.OF | c.SF | c.AF);
                if (cmp.c3) f |= c.ZF;
                if (cmp.c2) f |= c.PF;
                if (cmp.c0) f |= c.CF;
                r.rflags = f;
                popSt(r);
            } else if (reg == 0) {
                c.x87SetTag(r, c.x87Phys(r, idx), 3);
                popSt(r);
            } else {
                return c.ill(s, insn.rawWord());
            }
        },
        else => unreachable,
    }
    return .next;
}

fn fxam(r: *c.Regs) void {
    const p = c.x87Phys(r, 0);
    const st0 = getSt(r, 0);
    const s = signOf(st0);
    if (c.x87Tag(r, p) == 3) {
        setCFlags(r, true, false, s, true);
        return;
    }
    if (isNan(st0)) {
        setCFlags(r, false, false, s, true);
    } else if (isInf(st0)) {
        setCFlags(r, false, true, s, true);
    } else if (isZero(st0)) {
        setCFlags(r, true, false, s, false);
    } else if ((st0.exp & 0x7fff) == 0) {
        setCFlags(r, true, true, s, false);
    } else {
        setCFlags(r, false, true, s, false);
    }
}

fn fbld(s: c.St, va: u64) c.Error!void {
    var b: [10]u8 = undefined;
    for (0..10) |i| b[i] = try c.readMem(s, u8, va +% i);
    var val: i64 = 0;
    var i: usize = 8;
    while (true) {
        const hi = (b[i] >> 4) & 0xf;
        const lo = b[i] & 0xf;
        val = val * 100 + @as(i64, hi) * 10 + @as(i64, lo);
        if (i == 0) break;
        i -= 1;
    }
    var f = fromSignedInt(val);
    if ((b[9] & 0x80) != 0) f.exp |= 0x8000;
    pushSt(s.r, f);
}

fn fbstp(s: c.St, va: u64, rm: u32) c.Error!void {
    const st0 = getSt(s.r, 0);
    try s.m.probe(va, .write);
    try s.m.probe(va +% 9, .write);
    const neg = signOf(st0);
    const abs_v = F80{ .sig = st0.sig, .exp = st0.exp & 0x7fff };
    var mag: u64 = toSignedInt(abs_v, 64, rm, &s.r.fpu_sw);
    var b: [10]u8 = @splat(0);
    for (0..9) |i| {
        const d0: u8 = @intCast(mag % 10);
        mag /= 10;
        const d1: u8 = @intCast(mag % 10);
        mag /= 10;
        b[i] = (d1 << 4) | d0;
    }
    if (neg) b[9] = 0x80;
    for (0..10) |i| try c.writeMem(s, u8, va +% i, b[i]);
    popSt(s.r);
}

fn fstenv(s: c.St, va: u64, is_16: bool) c.Error!void {
    const step: u64 = if (is_16) 2 else 4;
    try s.m.probe(va, .write);
    try s.m.probe(va +% 7 * step - 1, .write);
    if (is_16) {
        try c.writeMem(s, u16, va, s.r.fpu_cw);
        try c.writeMem(s, u16, va +% 2, s.r.fpu_sw);
        try c.writeMem(s, u16, va +% 4, s.r.fpu_tw);
        try c.writeMem(s, u16, va +% 6, @truncate(s.r.fpu_rip));
        try c.writeMem(s, u16, va +% 8, s.r.cs);
        try c.writeMem(s, u16, va +% 10, @truncate(s.r.fpu_rdp));
        try c.writeMem(s, u16, va +% 12, s.r.ds);
    } else {
        try c.writeMem(s, u32, va, s.r.fpu_cw);
        try c.writeMem(s, u32, va +% 4, s.r.fpu_sw);
        try c.writeMem(s, u32, va +% 8, s.r.fpu_tw);
        try c.writeMem(s, u32, va +% 12, @truncate(s.r.fpu_rip));
        try c.writeMem(s, u32, va +% 16, @as(u32, s.r.cs) | (@as(u32, s.r.fpu_fop) << 16));
        try c.writeMem(s, u32, va +% 20, @truncate(s.r.fpu_rdp));
        try c.writeMem(s, u32, va +% 24, s.r.ds);
    }
}

fn fldenv(s: c.St, va: u64, is_16: bool) c.Error!void {
    if (is_16) {
        s.r.fpu_cw = try c.readMem(s, u16, va);
        s.r.fpu_sw = try c.readMem(s, u16, va +% 2);
        s.r.fpu_tw = try c.readMem(s, u16, va +% 4);
    } else {
        s.r.fpu_cw = @truncate(try c.readMem(s, u32, va));
        s.r.fpu_sw = @truncate(try c.readMem(s, u32, va +% 4));
        s.r.fpu_tw = @truncate(try c.readMem(s, u32, va +% 8));
    }
}

fn fsave(s: c.St, va: u64, is_16: bool) c.Error!void {
    const env_sz: u64 = if (is_16) 14 else 28;
    try s.m.probe(va, .write);
    try s.m.probe(va +% env_sz + 79, .write);
    try fstenv(s, va, is_16);
    for (0..8) |i| {
        const phys = c.x87Phys(s.r, @intCast(i));
        const off = va +% env_sz + i * 10;
        try c.writeMem(s, u64, off, s.r.st[phys].sig);
        try c.writeMem(s, u16, off +% 8, s.r.st[phys].exp);
    }
    initState(s.r);
}

fn frstor(s: c.St, va: u64, is_16: bool) c.Error!void {
    const env_sz: u64 = if (is_16) 14 else 28;
    try fldenv(s, va, is_16);
    for (0..8) |i| {
        const phys = c.x87Phys(s.r, @intCast(i));
        const off = va +% env_sz + i * 10;
        s.r.st[phys].sig = try c.readMem(s, u64, off);
        s.r.st[phys].exp = try c.readMem(s, u16, off +% 8);
    }
}

pub inline fn getMm(r: *const c.Regs, idx: u3) u64 {
    return r.st[idx].sig;
}

pub inline fn setMm(r: *c.Regs, idx: u3, v: u64) void {
    r.st[idx].sig = v;
    r.st[idx].exp = 0xffff;
    r.fpu_tw = 0;
    c.x87SetTop(r, 0);
}
