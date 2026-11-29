// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Jeremy Su
const std = @import("std");
const ops = @import("../ops.zig");
const state = @import("../state.zig");
const kwemu = @import("../../emu/kwemu.zig");
const jc = @import("../../emu/jitcore.zig");
const jit = @import("emit.zig");
const cm = @import("common.zig");
const Op = ops.Op;
const H = ops.H;
const VecKind = ops.VecKind;
const Use = jit.Use;
const Emit = jit.Emit;
const At = jit.At;
const Cpu = kwemu.Cpu;
const W = jc.W;

pub const kinds = [_]H{.vec_op};

pub const Ext = struct {};

const aes_off: u64 = jc.priv_off + @offsetOf(@FieldType(Cpu, "priv"), "jit") + @offsetOf(jc.State, "aes");
const tab_te: u64 = @offsetOf(jc.AesTab, "te");
const tab_td: u64 = @offsetOf(jc.AesTab, "td");
const tab_im: u64 = @offsetOf(jc.AesTab, "im");
const tab_s: u64 = @offsetOf(jc.AesTab, "s");
const tab_is: u64 = @offsetOf(jc.AesTab, "is");

const shift_rows = rowShift(1);
const inv_shift_rows = rowShift(3);
const identity = rowShift(0);

fn rowShift(comptime dir: u32) [16]u8 {
    var m: [16]u8 = undefined;
    for (0..16) |i| m[i] = @intCast(i % 4 + 4 * ((i / 4 + dir * (i % 4)) % 4));
    return m;
}

pub fn supported(o: Op) bool {
    return o.h == .vec_op;
}

pub fn usage(o: Op) Use {
    const vk: VecKind = @enumFromInt(o.sz & 0x3f);
    const s1: u8 = o.e >> 4;
    const s2: u8 = o.e & 0xf;
    return switch (vk) {
        .vzero => .{ .vwrite = 0xffff },
        .pmovmskb => .{ .write = cm.xbit(o.d), .vread = cm.vbit(s2) },
        .mov_g2x => .{ .read = cm.xbit(s2), .vwrite = cm.vbit(o.d) },
        .mov_x2g => .{ .write = cm.xbit(o.d), .vread = cm.vbit(s2) },
        .vmov, .pshufd, .psllw_i, .psrlw_i, .psraw_i, .pslld_i, .psrld_i, .psrad_i, .psllq_i, .psrlq_i, .vpbroadcastb, .vpbroadcastw, .vpbroadcastd, .vpbroadcastq, .aesimc => .{
            .vread = cm.vbit(s2),
            .vwrite = cm.vbit(o.d),
        },
        .sha256rnds2 => .{
            .vread = cm.vbit(s1) | cm.vbit(s2) | cm.vbit(0),
            .vwrite = cm.vbit(o.d),
        },
        else => .{
            .vread = cm.vbit(s1) | cm.vbit(s2),
            .vwrite = cm.vbit(o.d),
        },
    };
}

pub fn beginMember(e: *Emit, o: []const Op) void {
    _ = .{ e, o };
}

pub fn sync(e: *Emit) void {
    _ = e;
}

fn storeDst(e: *Emit, dst: u8, is_vex: bool, is_256: bool) void {
    _ = is_256;
    if (is_vex) {
        cm.k128(e, 0, 0);
        e.set(cm.vhiLoc(dst));
    }
}

fn emitSimpleBin(e: *Emit, dst: u8, s1: u8, s2: u8, is_vex: bool, is_256: bool, comptime wop: u32, comptime swap: bool) void {
    if (swap) {
        e.get(cm.vloLoc(s2));
        e.get(cm.vloLoc(s1));
    } else {
        e.get(cm.vloLoc(s1));
        e.get(cm.vloLoc(s2));
    }
    e.vop(wop);
    e.set(cm.vloLoc(dst));
    if (is_256) {
        if (swap) {
            e.get(cm.vhiLoc(s2));
            e.get(cm.vhiLoc(s1));
        } else {
            e.get(cm.vhiLoc(s1));
            e.get(cm.vhiLoc(s2));
        }
        e.vop(wop);
        e.set(cm.vhiLoc(dst));
    } else if (is_vex) {
        cm.k128(e, 0, 0);
        e.set(cm.vhiLoc(dst));
    }
}

fn tabAddr(e: *Emit, q_loc: u32, b: u8, shift: u5) void {
    e.get(q_loc);
    e.vlane(cm.S.i8x16_extract_lane_u, b);
    if (shift != 0) {
        e.k32(shift);
        e.op(W.i32_shl);
    }
    if (e.mem32) {
        e.get(jc.l_cpu);
        e.op(W.i32_wrap);
        e.op(0x6a);
    } else {
        e.op(W.i64_ext_u);
        e.get(jc.l_cpu);
        e.op(W.i64_add);
    }
}

fn aesSubShift(e: *Emit, q_in: u32, tab: u64, perm: [16]u8) void {
    cm.k128(e, 0, 0);
    for (0..16) |i| {
        tabAddr(e, q_in, perm[i], 0);
        e.mem(0x2d, 0, aes_off + tab);
        e.vlane(cm.S.i8x16_replace_lane, @intCast(i));
    }
}

fn aesColumns(e: *Emit, q_in: u32, tab: u64, perm: [16]u8) void {
    for (0..4) |col| {
        for (0..4) |r| {
            tabAddr(e, q_in, perm[4 * col + r], 2);
            e.mem(W.i32_load, 2, aes_off + tab);
            if (r > 0) {
                e.k32(@intCast(8 * r));
                e.op(W.i32_rotl);
                e.op(W.i32_xor);
            }
        }
        e.set(cm.l_w + @as(u32, @intCast(col)));
    }
    cm.k128(e, 0, 0);
    for (0..4) |col| {
        e.get(cm.l_w + @as(u32, @intCast(col)));
        e.vlane(cm.S.i32x4_replace_lane, @intCast(col));
    }
}

fn shaStepRot(e: *Emit, reg_w: u32, r1: i32, r2: i32, r3: i32, is_shift: bool) void {
    e.get(reg_w);
    e.k32(r1);
    e.op(W.i32_rotr);
    e.get(reg_w);
    e.k32(r2);
    e.op(W.i32_rotr);
    e.op(W.i32_xor);
    e.get(reg_w);
    e.k32(r3);
    e.op(if (is_shift) W.i32_shr_u else W.i32_rotr);
    e.op(W.i32_xor);
}

fn sha256Rnds2Clean(e: *Emit, dst: u8, s1: u8, s2: u8) void {
    const wa = cm.l_w + 0;
    const wb = cm.l_w + 1;
    const wc = cm.l_w + 2;
    const wd = cm.l_w + 3;
    const we = cm.l_w + 4;
    const wf = cm.l_w + 5;
    const wg = cm.l_w + 6;
    const wh = cm.l_w + 7;

    e.get(cm.vloLoc(s2));
    e.tee(cm.l_q);
    e.vlane(cm.S.i32x4_extract_lane, 3);
    e.set(wa);
    e.get(cm.l_q);
    e.vlane(cm.S.i32x4_extract_lane, 2);
    e.set(wb);
    e.get(cm.l_q);
    e.vlane(cm.S.i32x4_extract_lane, 1);
    e.set(we);
    e.get(cm.l_q);
    e.vlane(cm.S.i32x4_extract_lane, 0);
    e.set(wf);

    e.get(cm.vloLoc(s1));
    e.tee(cm.l_q + 1);
    e.vlane(cm.S.i32x4_extract_lane, 3);
    e.set(wc);
    e.get(cm.l_q + 1);
    e.vlane(cm.S.i32x4_extract_lane, 2);
    e.set(wd);
    e.get(cm.l_q + 1);
    e.vlane(cm.S.i32x4_extract_lane, 1);
    e.set(wg);
    e.get(cm.l_q + 1);
    e.vlane(cm.S.i32x4_extract_lane, 0);
    e.set(wh);

    e.get(cm.vloLoc(0));
    e.set(cm.l_q + 2);

    const lt_t1 = cm.l_t;
    const lt_t2 = cm.l_t + 1;
    for (0..2) |rnd| {
        e.get(wh);
        shaStepRot(e, we, 6, 11, 25, false);
        e.op(0x6a);
        e.get(we);
        e.get(wf);
        e.op(W.i32_and);
        e.get(we);
        e.k32(-1);
        e.op(W.i32_xor);
        e.get(wg);
        e.op(W.i32_and);
        e.op(W.i32_xor);
        e.op(0x6a);
        e.get(cm.l_q + 2);
        e.vlane(cm.S.i32x4_extract_lane, @intCast(rnd));
        e.op(0x6a);
        e.op(W.i64_ext_u);
        e.set(lt_t1);

        shaStepRot(e, wa, 2, 13, 22, false);
        e.get(wa);
        e.get(wb);
        e.op(W.i32_and);
        e.get(wa);
        e.get(wc);
        e.op(W.i32_and);
        e.op(W.i32_xor);
        e.get(wb);
        e.get(wc);
        e.op(W.i32_and);
        e.op(W.i32_xor);
        e.op(0x6a);
        e.op(W.i64_ext_u);
        e.set(lt_t2);

        e.get(wg);
        e.set(wh);
        e.get(wf);
        e.set(wg);
        e.get(we);
        e.set(wf);
        e.get(wd);
        e.get(lt_t1);
        e.op(W.i32_wrap);
        e.op(0x6a);
        e.set(we);
        e.get(wc);
        e.set(wd);
        e.get(wb);
        e.set(wc);
        e.get(wa);
        e.set(wb);
        e.get(lt_t1);
        e.op(W.i32_wrap);
        e.get(lt_t2);
        e.op(W.i32_wrap);
        e.op(0x6a);
        e.set(wa);
    }

    cm.k128(e, 0, 0);
    e.get(wf);
    e.vlane(cm.S.i32x4_replace_lane, 0);
    e.get(we);
    e.vlane(cm.S.i32x4_replace_lane, 1);
    e.get(wb);
    e.vlane(cm.S.i32x4_replace_lane, 2);
    e.get(wa);
    e.vlane(cm.S.i32x4_replace_lane, 3);
    e.set(cm.vloLoc(dst));
}

fn emitSha256Msg1(e: *Emit, dst: u8, s1: u8, s2: u8) void {
    e.get(cm.vloLoc(s1));
    e.tee(cm.l_q);
    e.get(cm.vloLoc(s2));
    e.vop(cm.S.i8x16_shuffle);
    e.ops(&.{ 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19 });
    e.tee(cm.l_q + 1);

    e.k32(7);
    e.vop(cm.S.i32x4_shr_u);
    e.get(cm.l_q + 1);
    e.k32(25);
    e.vop(cm.S.i32x4_shl);
    e.vop(cm.S.v128_or);

    e.get(cm.l_q + 1);
    e.k32(18);
    e.vop(cm.S.i32x4_shr_u);
    e.get(cm.l_q + 1);
    e.k32(14);
    e.vop(cm.S.i32x4_shl);
    e.vop(cm.S.v128_or);
    e.vop(cm.S.v128_xor);

    e.get(cm.l_q + 1);
    e.k32(3);
    e.vop(cm.S.i32x4_shr_u);
    e.vop(cm.S.v128_xor);

    e.get(cm.l_q);
    e.vop(cm.S.i32x4_add);
    e.set(cm.vloLoc(dst));
}

fn emitSha256Msg2(e: *Emit, dst: u8, s1: u8, s2: u8) void {
    const w0 = cm.l_w;
    const w1 = cm.l_w + 1;
    const w2 = cm.l_w + 2;
    const w3 = cm.l_w + 3;
    const s2_w = cm.l_w + 4;
    const s3_w = cm.l_w + 5;

    e.get(cm.vloLoc(s1));
    e.tee(cm.l_q);
    e.vlane(cm.S.i32x4_extract_lane, 0);
    e.set(w0);
    e.get(cm.l_q);
    e.vlane(cm.S.i32x4_extract_lane, 1);
    e.set(w1);
    e.get(cm.l_q);
    e.vlane(cm.S.i32x4_extract_lane, 2);
    e.set(w2);
    e.get(cm.l_q);
    e.vlane(cm.S.i32x4_extract_lane, 3);
    e.set(w3);

    e.get(cm.vloLoc(s2));
    e.tee(cm.l_q + 1);
    e.vlane(cm.S.i32x4_extract_lane, 2);
    e.set(s2_w);
    e.get(cm.l_q + 1);
    e.vlane(cm.S.i32x4_extract_lane, 3);
    e.set(s3_w);

    e.get(w0);
    shaStepRot(e, s2_w, 17, 19, 10, true);
    e.op(0x6a);
    e.set(w0);

    e.get(w1);
    shaStepRot(e, s3_w, 17, 19, 10, true);
    e.op(0x6a);
    e.set(w1);

    e.get(w2);
    shaStepRot(e, w0, 17, 19, 10, true);
    e.op(0x6a);
    e.set(w2);

    e.get(w3);
    shaStepRot(e, w1, 17, 19, 10, true);
    e.op(0x6a);
    e.set(w3);

    cm.k128(e, 0, 0);
    e.get(w0);
    e.vlane(cm.S.i32x4_replace_lane, 0);
    e.get(w1);
    e.vlane(cm.S.i32x4_replace_lane, 1);
    e.get(w2);
    e.vlane(cm.S.i32x4_replace_lane, 2);
    e.get(w3);
    e.vlane(cm.S.i32x4_replace_lane, 3);
    e.set(cm.vloLoc(dst));
}

pub fn emit(e: *Emit, o: Op, at: At) void {
    _ = at;
    const is_vex = (o.sz & 0x80) != 0;
    const is_256 = (o.sz & 0x40) != 0;
    const vk: VecKind = @enumFromInt(o.sz & 0x3f);
    const dst: u8 = o.d;
    const s1: u8 = o.e >> 4;
    const s2: u8 = o.e & 0xf;

    switch (vk) {
        .vmov => {
            e.get(cm.vloLoc(s2));
            e.set(cm.vloLoc(dst));
            if (is_256) {
                e.get(cm.vhiLoc(s2));
                e.set(cm.vhiLoc(dst));
            } else storeDst(e, dst, is_vex, false);
        },
        .vzero => {
            for (0..16) |i| {
                cm.k128(e, 0, 0);
                e.set(cm.vhiLoc(@intCast(i)));
                if (o.aux != 0) {
                    cm.k128(e, 0, 0);
                    e.set(cm.vloLoc(@intCast(i)));
                }
            }
        },
        .vand => emitSimpleBin(e, dst, s1, s2, is_vex, is_256, cm.S.v128_and, false),
        .vandn => emitSimpleBin(e, dst, s1, s2, is_vex, is_256, cm.S.v128_andnot, true),
        .vor => emitSimpleBin(e, dst, s1, s2, is_vex, is_256, cm.S.v128_or, false),
        .vxor => emitSimpleBin(e, dst, s1, s2, is_vex, is_256, cm.S.v128_xor, false),
        .paddb => emitSimpleBin(e, dst, s1, s2, is_vex, is_256, cm.S.i8x16_add, false),
        .paddw => emitSimpleBin(e, dst, s1, s2, is_vex, is_256, cm.S.i16x8_add, false),
        .paddd => emitSimpleBin(e, dst, s1, s2, is_vex, is_256, cm.S.i32x4_add, false),
        .paddq => emitSimpleBin(e, dst, s1, s2, is_vex, is_256, cm.S.i64x2_add, false),
        .psubb => emitSimpleBin(e, dst, s1, s2, is_vex, is_256, cm.S.i8x16_sub, false),
        .psubw => emitSimpleBin(e, dst, s1, s2, is_vex, is_256, cm.S.i16x8_sub, false),
        .psubd => emitSimpleBin(e, dst, s1, s2, is_vex, is_256, cm.S.i32x4_sub, false),
        .psubq => emitSimpleBin(e, dst, s1, s2, is_vex, is_256, cm.S.i64x2_sub, false),
        .pcmpeqb => emitSimpleBin(e, dst, s1, s2, is_vex, is_256, cm.S.i8x16_eq, false),
        .pcmpeqw => emitSimpleBin(e, dst, s1, s2, is_vex, is_256, cm.S.i16x8_eq, false),
        .pcmpeqd => emitSimpleBin(e, dst, s1, s2, is_vex, is_256, cm.S.i32x4_eq, false),
        .pcmpeqq => emitSimpleBin(e, dst, s1, s2, is_vex, is_256, cm.S.i64x2_eq, false),
        .pcmpgtb => emitSimpleBin(e, dst, s1, s2, is_vex, is_256, cm.S.i8x16_gt_s, false),
        .pcmpgtw => emitSimpleBin(e, dst, s1, s2, is_vex, is_256, cm.S.i16x8_gt_s, false),
        .pcmpgtd => emitSimpleBin(e, dst, s1, s2, is_vex, is_256, cm.S.i32x4_gt_s, false),
        .pcmpgtq => emitSimpleBin(e, dst, s1, s2, is_vex, is_256, cm.S.i64x2_gt_s, false),
        .pminub => emitSimpleBin(e, dst, s1, s2, is_vex, is_256, cm.S.i8x16_min_u, false),
        .pmaxub => emitSimpleBin(e, dst, s1, s2, is_vex, is_256, cm.S.i8x16_max_u, false),
        .pminsb => emitSimpleBin(e, dst, s1, s2, is_vex, is_256, cm.S.i8x16_min_s, false),
        .pmaxsb => emitSimpleBin(e, dst, s1, s2, is_vex, is_256, cm.S.i8x16_max_s, false),
        .pminsw => emitSimpleBin(e, dst, s1, s2, is_vex, is_256, cm.S.i16x8_min_s, false),
        .pmaxsw => emitSimpleBin(e, dst, s1, s2, is_vex, is_256, cm.S.i16x8_max_s, false),
        .pminud => emitSimpleBin(e, dst, s1, s2, is_vex, is_256, cm.S.i32x4_min_u, false),
        .pmaxud => emitSimpleBin(e, dst, s1, s2, is_vex, is_256, cm.S.i32x4_max_u, false),
        .pminsd => emitSimpleBin(e, dst, s1, s2, is_vex, is_256, cm.S.i32x4_min_s, false),
        .pmaxsd => emitSimpleBin(e, dst, s1, s2, is_vex, is_256, cm.S.i32x4_max_s, false),
        .pmulld => emitSimpleBin(e, dst, s1, s2, is_vex, is_256, cm.S.i32x4_mul, false),
        .pmovmskb => {
            e.get(cm.vloLoc(s2));
            e.vop(cm.S.i8x16_bitmask);
            if (is_256) {
                e.get(cm.vhiLoc(s2));
                e.vop(cm.S.i8x16_bitmask);
                e.k32(16);
                e.op(W.i32_shl);
                e.op(W.i32_or);
            }
            e.op(W.i64_ext_u);
            e.set(cm.localGpr(dst));
        },
        .pshufb => {
            cm.k128(e, 0x0f0f_0f0f_0f0f_0f0f, 0x0f0f_0f0f_0f0f_0f0f);
            e.set(cm.l_q);
            cm.k128(e, 0x8080_8080_8080_8080, 0x8080_8080_8080_8080);
            e.set(cm.l_q + 1);

            const swizOne = struct {
                fn f(em: *Emit, a_loc: u32, b_loc: u32, out_loc: u32) void {
                    em.get(a_loc);
                    em.get(b_loc);
                    em.get(cm.l_q);
                    em.vop(cm.S.v128_and);
                    em.get(b_loc);
                    em.get(cm.l_q + 1);
                    em.vop(cm.S.v128_and);
                    em.vop(cm.S.v128_or);
                    em.vop(cm.S.i8x16_swizzle);
                    em.set(out_loc);
                }
            }.f;

            swizOne(e, cm.vloLoc(s1), cm.vloLoc(s2), cm.vloLoc(dst));
            if (is_256) {
                swizOne(e, cm.vhiLoc(s1), cm.vhiLoc(s2), cm.vhiLoc(dst));
            } else storeDst(e, dst, is_vex, false);
        },
        .pshufd => {
            const imm: u8 = @truncate(o.imm);
            var perm: [16]u8 = undefined;
            for (0..4) |di| {
                const sel = (imm >> @intCast(di * 2)) & 3;
                for (0..4) |bi| perm[di * 4 + bi] = @intCast(sel * 4 + bi);
            }
            e.get(cm.vloLoc(s2));
            e.get(cm.vloLoc(s2));
            e.vop(cm.S.i8x16_shuffle);
            e.ops(&perm);
            e.set(cm.vloLoc(dst));
            if (is_256) {
                e.get(cm.vhiLoc(s2));
                e.get(cm.vhiLoc(s2));
                e.vop(cm.S.i8x16_shuffle);
                e.ops(&perm);
                e.set(cm.vhiLoc(dst));
            } else storeDst(e, dst, is_vex, false);
        },
        .psllw_i, .psrlw_i, .psraw_i, .pslld_i, .psrld_i, .psrad_i, .psllq_i, .psrlq_i => {
            const sh = o.imm;
            const limit: u64 = switch (vk) {
                .psllw_i, .psrlw_i, .psraw_i => 16,
                .pslld_i, .psrld_i, .psrad_i => 32,
                else => 64,
            };
            const is_sra = vk == .psraw_i or vk == .psrad_i;
            const wop: u32 = switch (vk) {
                .psllw_i => cm.S.i16x8_shl,
                .psrlw_i => cm.S.i16x8_shr_u,
                .psraw_i => cm.S.i16x8_shr_s,
                .pslld_i => cm.S.i32x4_shl,
                .psrld_i => cm.S.i32x4_shr_u,
                .psrad_i => cm.S.i32x4_shr_s,
                .psllq_i => cm.S.i64x2_shl,
                .psrlq_i => cm.S.i64x2_shr_u,
                else => unreachable,
            };
            const emitShiftLane = struct {
                fn f(em: *Emit, src_loc: u32, dst_loc: u32, count: u64, lim: u64, sra: bool, opw: u32) void {
                    if (count >= lim) {
                        if (sra) {
                            em.get(src_loc);
                            em.k32(@intCast(lim - 1));
                            em.vop(opw);
                            em.set(dst_loc);
                        } else {
                            cm.k128(em, 0, 0);
                            em.set(dst_loc);
                        }
                    } else {
                        em.get(src_loc);
                        em.k32(@intCast(count));
                        em.vop(opw);
                        em.set(dst_loc);
                    }
                }
            }.f;
            emitShiftLane(e, cm.vloLoc(s2), cm.vloLoc(dst), sh, limit, is_sra, wop);
            if (is_256) {
                emitShiftLane(e, cm.vhiLoc(s2), cm.vhiLoc(dst), sh, limit, is_sra, wop);
            } else storeDst(e, dst, is_vex, false);
        },
        .vpbroadcastb => {
            e.get(cm.vloLoc(s2));
            e.vlane(cm.S.i8x16_extract_lane_u, 0);
            e.vop(cm.S.i8x16_splat);
            e.tee(cm.vloLoc(dst));
            if (is_256) e.set(cm.vhiLoc(dst)) else {
                e.op(W.drop);
                storeDst(e, dst, true, false);
            }
        },
        .vpbroadcastw => {
            e.get(cm.vloLoc(s2));
            e.vlane(0x19, 0);
            e.vop(cm.S.i16x8_splat);
            e.tee(cm.vloLoc(dst));
            if (is_256) e.set(cm.vhiLoc(dst)) else {
                e.op(W.drop);
                storeDst(e, dst, true, false);
            }
        },
        .vpbroadcastd => {
            e.get(cm.vloLoc(s2));
            e.vlane(cm.S.i32x4_extract_lane, 0);
            e.vop(cm.S.i32x4_splat);
            e.tee(cm.vloLoc(dst));
            if (is_256) e.set(cm.vhiLoc(dst)) else {
                e.op(W.drop);
                storeDst(e, dst, true, false);
            }
        },
        .vpbroadcastq => {
            e.get(cm.vloLoc(s2));
            e.vlane(cm.S.i64x2_extract_lane, 0);
            e.vop(cm.S.i64x2_splat);
            e.tee(cm.vloLoc(dst));
            if (is_256) e.set(cm.vhiLoc(dst)) else {
                e.op(W.drop);
                storeDst(e, dst, true, false);
            }
        },
        .mov_g2x => {
            cm.k128(e, 0, 0);
            e.get(cm.localGpr(s2));
            if (o.aux == 64) {
                e.vlane(cm.S.i64x2_replace_lane, 0);
            } else {
                e.op(W.i32_wrap);
                e.vlane(cm.S.i32x4_replace_lane, 0);
            }
            e.set(cm.vloLoc(dst));
            storeDst(e, dst, is_vex, false);
        },
        .mov_x2g => {
            e.get(cm.vloLoc(s2));
            if (o.aux == 64) {
                e.vlane(cm.S.i64x2_extract_lane, 0);
            } else {
                e.vlane(cm.S.i32x4_extract_lane, 0);
                e.op(W.i64_ext_u);
            }
            e.set(cm.localGpr(dst));
        },
        .aesenc => {
            aesColumns(e, cm.vloLoc(s1), tab_te, shift_rows);
            e.get(cm.vloLoc(s2));
            e.vop(cm.S.v128_xor);
            e.set(cm.vloLoc(dst));
            storeDst(e, dst, is_vex, false);
        },
        .aesenclast => {
            aesSubShift(e, cm.vloLoc(s1), tab_s, shift_rows);
            e.get(cm.vloLoc(s2));
            e.vop(cm.S.v128_xor);
            e.set(cm.vloLoc(dst));
            storeDst(e, dst, is_vex, false);
        },
        .aesdec => {
            aesColumns(e, cm.vloLoc(s1), tab_td, inv_shift_rows);
            e.get(cm.vloLoc(s2));
            e.vop(cm.S.v128_xor);
            e.set(cm.vloLoc(dst));
            storeDst(e, dst, is_vex, false);
        },
        .aesdeclast => {
            aesSubShift(e, cm.vloLoc(s1), tab_is, inv_shift_rows);
            e.get(cm.vloLoc(s2));
            e.vop(cm.S.v128_xor);
            e.set(cm.vloLoc(dst));
            storeDst(e, dst, is_vex, false);
        },
        .aesimc => {
            aesColumns(e, cm.vloLoc(s2), tab_im, identity);
            e.set(cm.vloLoc(dst));
            storeDst(e, dst, is_vex, false);
        },
        .sha256rnds2 => sha256Rnds2Clean(e, dst, s1, s2),
        .sha256msg1 => emitSha256Msg1(e, dst, s1, s2),
        .sha256msg2 => emitSha256Msg2(e, dst, s1, s2),
    }
}
