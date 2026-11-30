// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Jeremy Su
const std = @import("std");
const ops = @import("../ops.zig");
const state = @import("../state.zig");
const jc = @import("../../emu/jitcore.zig");
const jit = @import("emit.zig");
const cm = @import("common.zig");
const Op = ops.Op;
const H = ops.H;
const Use = jit.Use;
const Emit = jit.Emit;
const At = jit.At;
const W = jc.W;

pub const kinds = [_]H{
    .nop,
    .mov_rr,
    .mov_ri,
    .movzx_rr,
    .movsx_rr,
    .alu_rr,
    .alu_ri,
    .test_rr,
    .test_ri,
    .alu8_r,
    .shift_ri,
    .shift_rc,
    .imul_rr,
    .imul_ri,
    .neg_not_r,
    .inc_dec_r,
    .cmov_rr,
    .setcc_r,
    .bit_r,
};

/// sub8 and logic8: byte operations, their operands and result kept shifted left by 24 as 32-bit values, so the
/// 32-bit rules give CF, ZF, SF and OF and the conditions; PF and AF read the top byte.
pub const FlagKind = enum { exact, add32, add64, sub32, sub64, logic32, logic64, sub8, logic8 };

pub const Ext = struct {
    kind: FlagKind = .exact,
    cf_kept: bool = false,
    head_dead: bool = false,
};

const l_lhs = cm.l_alu;
const l_rhs = cm.l_alu + 1;
const l_res = cm.l_alu + 2;
const l_cf = cm.l_alu + 3;
const l_tmp = cm.l_alu + 4;
const lt0 = cm.l_t;
const lt1 = cm.l_t + 1;
const lt2 = cm.l_t + 2;
const lt3 = cm.l_t + 3;
const lt4 = cm.l_t + 4;
const lt5 = cm.l_t + 5;

const mask_6flags: u64 = ~(state.CF | state.PF | state.AF | state.ZF | state.SF | state.OF);
const mask_5flags: u64 = ~(state.PF | state.AF | state.ZF | state.SF | state.OF);

pub fn supported(o: Op) bool {
    return switch (o.h) {
        .nop, .mov_rr, .mov_ri, .movzx_rr, .movsx_rr, .alu_rr, .alu_ri, .test_rr, .test_ri, .alu8_r, .shift_ri, .shift_rc, .imul_rr, .imul_ri, .neg_not_r, .inc_dec_r, .cmov_rr, .setcc_r, .bit_r => true,
        else => false,
    };
}

pub fn usage(o: Op) Use {
    return switch (o.h) {
        .nop => .{},
        .mov_rr => .{ .read = cm.xbit(o.e), .write = cm.xbit(o.d) },
        .mov_ri => .{ .write = cm.xbit(o.d) },
        .movzx_rr, .movsx_rr => .{ .read = cm.gprCodeBit(o.e), .write = cm.xbit(o.d) },
        .alu_rr => blk: {
            const opk: u3 = @truncate(o.aux);
            const r_bits = cm.xbit(o.d) | cm.xbit(o.e);
            const w_bits: u16 = if (opk == 7) 0 else cm.xbit(o.d);
            const fr = opk == 2 or opk == 3;
            break :blk .{ .read = r_bits, .write = w_bits, .flags_read = fr, .flags_write = true };
        },
        .alu_ri => blk: {
            const opk: u3 = @truncate(o.aux);
            const w_bits: u16 = if (opk == 7) 0 else cm.xbit(o.d);
            const fr = opk == 2 or opk == 3;
            break :blk .{ .read = cm.xbit(o.d), .write = w_bits, .flags_read = fr, .flags_write = true };
        },
        .test_rr => .{ .read = cm.xbit(o.d) | cm.xbit(o.e), .flags_write = true },
        .test_ri => .{ .read = cm.xbit(o.d), .flags_write = true },
        .alu8_r => .{ .read = cm.gprCodeBit(o.d) | (if ((o.sz & 16) != 0) 0 else cm.gprCodeBit(o.e)), .flags_write = true },
        .shift_ri => .{ .read = cm.xbit(o.d), .write = cm.xbit(o.d), .flags_read = o.aux >= 3, .flags_write = true },
        .shift_rc => .{ .read = cm.xbit(o.d) | cm.xbit(state.RCX), .write = cm.xbit(o.d), .flags_read = true, .flags_write = true },
        .imul_rr => .{ .read = cm.xbit(o.d) | cm.xbit(o.e), .write = cm.xbit(o.d), .flags_read = true, .flags_write = true },
        .imul_ri => .{ .read = cm.xbit(o.e), .write = cm.xbit(o.d), .flags_read = true, .flags_write = true },
        .neg_not_r => if (o.aux == 0)
            .{ .read = cm.xbit(o.d), .write = cm.xbit(o.d) }
        else
            .{ .read = cm.xbit(o.d), .write = cm.xbit(o.d), .flags_read = true, .flags_write = true },
        .inc_dec_r => .{ .read = cm.xbit(o.d), .write = cm.xbit(o.d), .flags_read = true, .flags_write = true },
        .cmov_rr => .{ .read = cm.xbit(o.d) | cm.xbit(o.e), .write = cm.xbit(o.d), .flags_read = true },
        .setcc_r => .{ .read = cm.gprCodeBit(o.d), .write = cm.gprCodeBit(o.d), .flags_read = true },
        .bit_r => blk: {
            const bk: ops.BitKind = @enumFromInt(o.aux);
            break :blk switch (bk) {
                .bswap => .{ .read = cm.xbit(o.d), .write = cm.xbit(o.d) },
                .popcnt, .lzcnt, .tzcnt, .blsi, .blsmsk, .blsr => .{
                    .read = cm.xbit(o.e),
                    .write = cm.xbit(o.d),
                    .flags_read = true,
                    .flags_write = true,
                },
                .andn => .{
                    .read = cm.xbit(o.e >> 4) | cm.xbit(o.e & 0xf),
                    .write = cm.xbit(o.d),
                    .flags_read = true,
                    .flags_write = true,
                },
                .shlx, .shrx, .sarx => .{
                    .read = cm.xbit(o.e >> 4) | cm.xbit(o.e & 0xf),
                    .write = cm.xbit(o.d),
                },
                .rorx => .{ .read = cm.xbit(o.e), .write = cm.xbit(o.d) },
            };
        },
        else => unreachable,
    };
}

pub fn beginMember(e: *Emit, o: []const Op) void {
    e.x.alu = .{};
    for (o) |x| {
        const u = jit.usage(x);
        if (u.flags_read) break;
        if (u.flags_write and writesAll6(x)) {
            e.x.alu.head_dead = true;
            break;
        }
        if (u.flags_write) break;
        const safe = switch (x.h) {
            .nop, .mov_rr, .mov_ri, .movzx_rr, .movsx_rr, .lea_m => true,
            .neg_not_r => x.aux == 0,
            .bit_r => switch (@as(ops.BitKind, @enumFromInt(x.aux))) {
                .bswap, .shlx, .shrx, .sarx, .rorx => true,
                else => false,
            },
            .vec_op => e.simd,
            else => false,
        };
        if (!safe) break;
    }
}

fn writesAll6(o: Op) bool {
    return switch (o.h) {
        .alu_rr, .alu_ri => o.aux != 2 and o.aux != 3,
        .test_rr, .test_ri, .alu8_r => true,
        .shift_ri => o.aux < 3,
        .neg_not_r => o.aux != 0,
        else => false,
    };
}

pub fn sync(e: *Emit) void {
    const k = e.x.alu.kind;
    if (k == .exact) return;
    e.get(cm.l_rflags);
    e.k64(if (e.x.alu.cf_kept) mask_5flags else mask_6flags);
    e.op(W.i64_and);

    if (!e.x.alu.cf_kept) {
        switch (k) {
            .add32, .add64 => {
                e.get(l_res);
                e.get(l_lhs);
                e.op(W.i64_lt_u);
                e.op(W.i64_ext_u);
                e.op(W.i64_or);
            },
            .sub32, .sub64, .sub8 => {
                e.get(l_lhs);
                e.get(l_rhs);
                e.op(W.i64_lt_u);
                e.op(W.i64_ext_u);
                e.op(W.i64_or);
            },
            .logic32, .logic64, .logic8, .exact => {},
        }
    }

    e.get(l_res);
    if (k == .sub8 or k == .logic8) {
        e.k64(24);
        e.op(W.i64_shr_u);
    }
    e.k64(0xff);
    e.op(W.i64_and);
    e.op(W.i64_popcnt);
    e.k64(1);
    e.op(W.i64_and);
    e.op(W.i64_eqz);
    e.op(W.i64_ext_u);
    e.k64(2);
    e.op(W.i64_shl);
    e.op(W.i64_or);

    switch (k) {
        .add32, .add64, .sub32, .sub64, .sub8 => {
            e.get(l_lhs);
            e.get(l_rhs);
            e.op(W.i64_xor);
            e.get(l_res);
            e.op(W.i64_xor);
            if (k == .sub8) {
                e.k64(24);
                e.op(W.i64_shr_u);
            }
            e.k64(0x10);
            e.op(W.i64_and);
            e.op(W.i64_or);
        },
        .logic32, .logic64, .logic8, .exact => {},
    }

    e.get(l_res);
    e.op(W.i64_eqz);
    e.op(W.i64_ext_u);
    e.k64(6);
    e.op(W.i64_shl);
    e.op(W.i64_or);

    const is_32 = k == .add32 or k == .sub32 or k == .logic32 or k == .sub8 or k == .logic8;
    e.get(l_res);
    e.k64(if (is_32) 24 else 56);
    e.op(W.i64_shr_u);
    e.k64(0x80);
    e.op(W.i64_and);
    e.op(W.i64_or);

    switch (k) {
        .add32, .add64 => {
            e.get(l_lhs);
            e.get(l_res);
            e.op(W.i64_xor);
            e.get(l_rhs);
            e.get(l_res);
            e.op(W.i64_xor);
            e.op(W.i64_and);
            e.k64(if (k == .add32) 20 else 52);
            e.op(W.i64_shr_u);
            e.k64(0x800);
            e.op(W.i64_and);
            e.op(W.i64_or);
        },
        .sub32, .sub64, .sub8 => {
            e.get(l_lhs);
            e.get(l_rhs);
            e.op(W.i64_xor);
            e.get(l_lhs);
            e.get(l_res);
            e.op(W.i64_xor);
            e.op(W.i64_and);
            e.k64(if (k == .sub32 or k == .sub8) 20 else 52);
            e.op(W.i64_shr_u);
            e.k64(0x800);
            e.op(W.i64_and);
            e.op(W.i64_or);
        },
        .logic32, .logic64, .logic8, .exact => {},
    }

    e.set(cm.l_rflags);
}

pub fn syncHead(e: *Emit) void {
    if (e.x.alu.head_dead) return;
    sync(e);
}

pub fn exactNow(e: *Emit) void {
    sync(e);
    e.x.alu.kind = .exact;
    e.x.alu.cf_kept = false;
}

fn pushCf(e: *Emit) void {
    const k = e.x.alu.kind;
    if (k == .exact or e.x.alu.cf_kept) {
        e.get(cm.l_rflags);
        e.k64(1);
        e.op(W.i64_and);
        e.op(W.i32_wrap);
        return;
    }
    switch (k) {
        .add32, .add64 => {
            e.get(l_res);
            e.get(l_lhs);
            e.op(W.i64_lt_u);
        },
        .sub32, .sub64, .sub8 => {
            e.get(l_lhs);
            e.get(l_rhs);
            e.op(W.i64_lt_u);
        },
        .logic32, .logic64, .logic8 => e.k32(0),
        .exact => unreachable,
    }
}

pub fn cond(e: *Emit, cc: u4) void {
    const k = e.x.alu.kind;
    const is_32 = k == .add32 or k == .sub32 or k == .logic32 or k == .sub8 or k == .logic8;
    const is_sub = k == .sub32 or k == .sub64 or k == .sub8;
    if (k == .exact) {
        exactCond(e, cc);
        return;
    }
    const base = cc & 0xe;
    switch (base) {
        2 => pushCf(e),
        4 => {
            e.get(l_res);
            e.op(W.i64_eqz);
        },
        6 => {
            if (is_sub and !e.x.alu.cf_kept) {
                e.get(l_lhs);
                e.get(l_rhs);
                e.op(W.i64_le_u);
            } else {
                pushCf(e);
                e.get(l_res);
                e.op(W.i64_eqz);
                e.op(W.i32_or);
            }
        },
        8 => {
            e.get(l_res);
            e.k64(if (is_32) 31 else 63);
            e.op(W.i64_shr_u);
            e.op(W.i32_wrap);
            e.k32(1);
            e.op(W.i32_and);
        },
        10 => {
            e.get(l_res);
            if (k == .sub8 or k == .logic8) {
                e.k64(24);
                e.op(W.i64_shr_u);
            }
            e.k64(0xff);
            e.op(W.i64_and);
            e.op(W.i64_popcnt);
            e.op(W.i32_wrap);
            e.k32(1);
            e.op(W.i32_and);
            e.op(W.i32_eqz);
        },
        12 => {
            if (is_sub and !e.x.alu.cf_kept) {
                e.get(l_lhs);
                if (is_32) e.op(W.i32_wrap);
                e.get(l_rhs);
                if (is_32) e.op(W.i32_wrap);
                e.op(if (is_32) 0x48 else W.i64_lt_s);
            } else {
                exactNow(e);
                exactCond(e, cc);
                return;
            }
        },
        14 => {
            if (is_sub and !e.x.alu.cf_kept) {
                e.get(l_lhs);
                if (is_32) e.op(W.i32_wrap);
                e.get(l_rhs);
                if (is_32) e.op(W.i32_wrap);
                e.op(if (is_32) 0x4c else W.i64_le_s);
            } else {
                exactNow(e);
                exactCond(e, cc);
                return;
            }
        },
        else => {
            exactNow(e);
            exactCond(e, cc);
            return;
        },
    }
    if ((cc & 1) != 0) e.op(W.i32_eqz);
}

fn exactCond(e: *Emit, cc: u4) void {
    const bitTest = struct {
        fn f(em: *Emit, bit: u6) void {
            em.get(cm.l_rflags);
            em.k64(@as(u64, 1) << bit);
            em.op(W.i64_and);
            em.k64(0);
            em.op(W.i64_ne);
        }
    }.f;
    switch (cc & 0xe) {
        0 => bitTest(e, 11),
        2 => bitTest(e, 0),
        4 => bitTest(e, 6),
        6 => {
            e.get(cm.l_rflags);
            e.k64(state.CF | state.ZF);
            e.op(W.i64_and);
            e.k64(0);
            e.op(W.i64_ne);
        },
        8 => bitTest(e, 7),
        10 => bitTest(e, 2),
        12 => {
            e.get(cm.l_rflags);
            e.k64(7);
            e.op(W.i64_shr_u);
            e.get(cm.l_rflags);
            e.k64(11);
            e.op(W.i64_shr_u);
            e.op(W.i64_xor);
            e.k64(1);
            e.op(W.i64_and);
            e.op(W.i32_wrap);
        },
        14 => {
            bitTest(e, 6);
            e.get(cm.l_rflags);
            e.k64(7);
            e.op(W.i64_shr_u);
            e.get(cm.l_rflags);
            e.k64(11);
            e.op(W.i64_shr_u);
            e.op(W.i64_xor);
            e.k64(1);
            e.op(W.i64_and);
            e.op(W.i32_wrap);
            e.op(W.i32_or);
        },
        else => unreachable,
    }
    if ((cc & 1) != 0) e.op(W.i32_eqz);
}

fn emitAluCore(e: *Emit, opk: u3, size: u8, dst_reg: u8, rhs_imm: ?u64, rhs_reg: u8) void {
    emitAluLoc(e, opk, size, cm.localGpr(dst_reg), rhs_imm, cm.localGpr(rhs_reg));
}

/// The ALU op on locals: dst_loc op= rhs (rhs_imm, else the local rhs_loc), flags lazily (e.x.alu). Also for an
/// operand loaded from memory (mem.zig, alu_rm).
pub fn emitAluLoc(e: *Emit, opk: u3, size: u8, dst_loc: u32, rhs_imm: ?u64, rhs_loc: u32) void {
    const is_32 = size == 32;
    const getDst = struct {
        fn f(em: *Emit, loc: u32, sz32: bool) void {
            em.get(loc);
            if (sz32) {
                em.k64(0xffff_ffff);
                em.op(W.i64_and);
            }
        }
    }.f;
    const getRhs = struct {
        fn f(em: *Emit, imm: ?u64, rloc: u32, sz32: bool) void {
            if (imm) |iv| {
                em.k64(if (sz32) (iv & 0xffff_ffff) else iv);
            } else {
                em.get(rloc);
                if (sz32) {
                    em.k64(0xffff_ffff);
                    em.op(W.i64_and);
                }
            }
        }
    }.f;

    switch (opk) {
        0 => {
            getDst(e, dst_loc, is_32);
            e.set(l_lhs);
            getRhs(e, rhs_imm, rhs_loc, is_32);
            e.set(l_rhs);
            e.get(l_lhs);
            e.get(l_rhs);
            e.op(W.i64_add);
            if (is_32) {
                e.k64(0xffff_ffff);
                e.op(W.i64_and);
            }
            e.tee(l_res);
            e.set(dst_loc);
            e.x.alu.kind = if (is_32) .add32 else .add64;
            e.x.alu.cf_kept = false;
        },
        1, 4, 6 => {
            getDst(e, dst_loc, is_32);
            getRhs(e, rhs_imm, rhs_loc, is_32);
            e.op(if (opk == 1) W.i64_or else if (opk == 4) W.i64_and else W.i64_xor);
            e.tee(l_res);
            e.set(dst_loc);
            e.x.alu.kind = if (is_32) .logic32 else .logic64;
            e.x.alu.cf_kept = false;
        },
        5, 7 => {
            getDst(e, dst_loc, is_32);
            e.set(l_lhs);
            getRhs(e, rhs_imm, rhs_loc, is_32);
            e.set(l_rhs);
            e.get(l_lhs);
            e.get(l_rhs);
            e.op(W.i64_sub);
            if (is_32) {
                e.k64(0xffff_ffff);
                e.op(W.i64_and);
            }
            if (opk == 5) {
                e.tee(l_res);
                e.set(dst_loc);
            } else {
                e.set(l_res);
            }
            e.x.alu.kind = if (is_32) .sub32 else .sub64;
            e.x.alu.cf_kept = false;
        },
        2 => {
            pushCf(e);
            e.op(W.i64_ext_u);
            e.set(l_cf);
            getDst(e, dst_loc, is_32);
            e.set(l_lhs);
            getRhs(e, rhs_imm, rhs_loc, is_32);
            e.set(l_rhs);
            e.get(l_lhs);
            e.get(l_rhs);
            e.op(W.i64_add);
            e.tee(lt0);
            e.get(l_cf);
            e.op(W.i64_add);
            e.set(lt1);

            e.get(cm.l_rflags);
            e.k64(~@as(u64, state.CF));
            e.op(W.i64_and);
            if (is_32) {
                e.get(lt1);
                e.k64(32);
                e.op(W.i64_shr_u);
                e.k64(0);
                e.op(W.i64_ne);
            } else {
                e.get(lt0);
                e.get(l_lhs);
                e.op(W.i64_lt_u);
                e.get(lt1);
                e.get(lt0);
                e.op(W.i64_lt_u);
                e.op(W.i32_or);
            }
            e.op(W.i64_ext_u);
            e.op(W.i64_or);
            e.set(cm.l_rflags);

            e.get(lt1);
            if (is_32) {
                e.k64(0xffff_ffff);
                e.op(W.i64_and);
            }
            e.tee(l_res);
            e.set(dst_loc);
            e.x.alu.kind = if (is_32) .add32 else .add64;
            e.x.alu.cf_kept = true;
        },
        3 => {
            pushCf(e);
            e.op(W.i64_ext_u);
            e.set(l_cf);
            getDst(e, dst_loc, is_32);
            e.set(l_lhs);
            getRhs(e, rhs_imm, rhs_loc, is_32);
            e.set(l_rhs);

            e.get(l_lhs);
            e.get(l_rhs);
            e.op(W.i64_sub);
            e.tee(lt0);
            e.get(l_cf);
            e.op(W.i64_sub);
            if (is_32) {
                e.k64(0xffff_ffff);
                e.op(W.i64_and);
            }
            e.tee(l_res);
            e.set(dst_loc);

            e.get(cm.l_rflags);
            e.k64(~@as(u64, state.CF));
            e.op(W.i64_and);
            e.get(l_lhs);
            e.get(l_rhs);
            e.op(W.i64_lt_u);
            e.get(l_lhs);
            e.get(l_rhs);
            e.op(W.i64_eq);
            e.get(l_cf);
            e.op(W.i32_wrap);
            e.op(W.i32_and);
            e.op(W.i32_or);
            e.op(W.i64_ext_u);
            e.op(W.i64_or);
            e.set(cm.l_rflags);

            e.x.alu.kind = if (is_32) .sub32 else .sub64;
            e.x.alu.cf_kept = true;
        },
    }
}

/// test: flags of a & b (locals), lazily
pub fn emitTestLoc(e: *Emit, size: u8, a_loc: u32, b_loc: u32) void {
    e.get(a_loc);
    e.get(b_loc);
    e.op(W.i64_and);
    if (size == 32) {
        e.k64(0xffff_ffff);
        e.op(W.i64_and);
    }
    e.set(l_res);
    e.x.alu.kind = if (size == 32) .logic32 else .logic64;
    e.x.alu.cf_kept = false;
}

/// a byte register (gpr8Code), shifted left by 24, on the stack
pub fn emitByteArg(e: *Emit, code: u8) void {
    cm.getGprCode(e, code);
    e.k64(0xff);
    e.op(W.i64_and);
    e.k64(24);
    e.op(W.i64_shl);
}

/// cmp or test of two bytes held shifted left by 24 in locals a and b: flags lazily (sub8, logic8)
pub fn emitByteOp(e: *Emit, is_test: bool, a: u32, b: u32) void {
    e.get(a);
    e.get(b);
    if (is_test) {
        e.op(W.i64_and);
        e.set(l_res);
        e.x.alu.kind = .logic8;
    } else {
        e.get(a);
        e.set(l_lhs);
        e.get(b);
        e.set(l_rhs);
        e.op(W.i64_sub);
        e.k64(0xffff_ffff);
        e.op(W.i64_and);
        e.set(l_res);
        e.x.alu.kind = .sub8;
    }
    e.x.alu.cf_kept = false;
}

fn emitLogicPzs(e: *Emit, is_32: bool) void {
    e.get(l_res);
    e.k64(0xff);
    e.op(W.i64_and);
    e.op(W.i64_popcnt);
    e.k64(1);
    e.op(W.i64_and);
    e.op(W.i64_eqz);
    e.op(W.i64_ext_u);
    e.k64(2);
    e.op(W.i64_shl);
    e.op(W.i64_or);

    e.get(l_res);
    e.op(W.i64_eqz);
    e.op(W.i64_ext_u);
    e.k64(6);
    e.op(W.i64_shl);
    e.op(W.i64_or);

    e.get(l_res);
    e.k64(if (is_32) 24 else 56);
    e.op(W.i64_shr_u);
    e.k64(0x80);
    e.op(W.i64_and);
    e.op(W.i64_or);
}

/// rol / ror by a constant 1..size-1: the flags made exact, then CF and OF set (execRotateOp)
fn emitRotate(e: *Emit, dst_reg: u8, right: bool, size: u8, cnt: u64) void {
    exactNow(e);
    const is_32 = size == 32;
    e.get(cm.localGpr(dst_reg));
    if (is_32) {
        e.op(W.i32_wrap);
        e.k32(@intCast(cnt));
        e.op(if (right) W.i32_rotr else W.i32_rotl);
        e.op(W.i64_ext_u);
    } else {
        e.k64(cnt);
        e.op(if (right) W.i64_rotr else W.i64_rotl);
    }
    e.tee(cm.localGpr(dst_reg));
    e.set(lt0);
    // lt1 = msb, lt2 = cf
    e.get(lt0);
    e.k64(size - 1);
    e.op(W.i64_shr_u);
    e.k64(1);
    e.op(W.i64_and);
    e.set(lt1);
    if (right) {
        e.get(lt1);
    } else {
        e.get(lt0);
        e.k64(1);
        e.op(W.i64_and);
    }
    e.set(lt2);
    e.get(cm.l_rflags);
    e.k64(~(state.CF | state.OF));
    e.op(W.i64_and);
    e.get(lt2);
    e.op(W.i64_or);
    // of, for a count of 1 only (else cleared): rol msb ^ cf; ror msb ^ bit size-2
    if (cnt == 1) {
        e.get(lt1);
        if (right) {
            e.get(lt0);
            e.k64(size - 2);
            e.op(W.i64_shr_u);
            e.k64(1);
            e.op(W.i64_and);
        } else {
            e.get(lt2);
        }
        e.op(W.i64_xor);
        e.k64(11);
        e.op(W.i64_shl);
        e.op(W.i64_or);
    }
    e.set(cm.l_rflags);
}

fn emitShiftCnt(e: *Emit, dst_reg: u8, kind: u8, size: u8, cnt_imm: ?u64) void {
    const is_32 = size == 32;
    const sh_mask: u64 = if (is_32) 31 else 63;

    if (cnt_imm) |cnt| {
        const sh: u64 = cnt & sh_mask;
        e.get(cm.localGpr(dst_reg));
        if (is_32) {
            e.k64(0xffff_ffff);
            e.op(W.i64_and);
        }
        e.set(lt0);

        switch (kind) {
            0 => {
                e.get(lt0);
                e.k64(size - sh);
                e.op(W.i64_shr_u);
                e.k64(1);
                e.op(W.i64_and);
                e.set(l_cf);
                e.get(lt0);
                e.k64(sh);
                e.op(W.i64_shl);
            },
            1 => {
                e.get(lt0);
                e.k64(sh - 1);
                e.op(W.i64_shr_u);
                e.k64(1);
                e.op(W.i64_and);
                e.set(l_cf);
                e.get(lt0);
                e.k64(sh);
                e.op(W.i64_shr_u);
            },
            else => {
                e.get(lt0);
                e.k64(sh - 1);
                e.op(W.i64_shr_u);
                e.k64(1);
                e.op(W.i64_and);
                e.set(l_cf);
                e.get(lt0);
                if (is_32) {
                    e.op(W.i32_wrap);
                    e.k32(@intCast(sh));
                    e.op(W.i32_shr_s);
                    e.op(W.i64_ext_u);
                } else {
                    e.k64(sh);
                    e.op(W.i64_shr_s);
                }
            },
        }
        if (is_32) {
            e.k64(0xffff_ffff);
            e.op(W.i64_and);
        }
        e.tee(l_res);
        e.set(cm.localGpr(dst_reg));

        e.get(cm.l_rflags);
        e.k64(mask_6flags);
        e.op(W.i64_and);
        e.get(l_cf);
        e.op(W.i64_or);
        if (sh == 1) {
            switch (kind) {
                0 => {
                    e.get(l_res);
                    e.k64(if (is_32) 31 else 63);
                    e.op(W.i64_shr_u);
                    e.k64(1);
                    e.op(W.i64_and);
                    e.get(l_cf);
                    e.op(W.i64_xor);
                    e.k64(11);
                    e.op(W.i64_shl);
                    e.op(W.i64_or);
                },
                1 => {
                    e.get(lt0);
                    e.k64(if (is_32) 31 else 63);
                    e.op(W.i64_shr_u);
                    e.k64(1);
                    e.op(W.i64_and);
                    e.k64(11);
                    e.op(W.i64_shl);
                    e.op(W.i64_or);
                },
                else => {},
            }
            emitLogicPzs(e, is_32);
            e.set(cm.l_rflags);
            e.x.alu.kind = .exact;
            e.x.alu.cf_kept = false;
        } else {
            e.set(cm.l_rflags);
            e.x.alu.kind = if (is_32) .logic32 else .logic64;
            e.x.alu.cf_kept = true;
        }
        return;
    }

    exactNow(e);
    if (is_32) {
        e.get(cm.localGpr(dst_reg));
        e.k64(0xffff_ffff);
        e.op(W.i64_and);
        e.set(cm.localGpr(dst_reg));
    }
    e.get(cm.localGpr(state.RCX));
    e.k64(sh_mask);
    e.op(W.i64_and);
    e.tee(lt1);
    e.k64(0);
    e.op(W.i64_ne);
    e.open(W.@"if", W.void_t);

    e.get(cm.localGpr(dst_reg));
    if (is_32) {
        e.k64(0xffff_ffff);
        e.op(W.i64_and);
    }
    e.set(lt0);

    switch (kind) {
        0 => {
            e.get(lt0);
            e.k64(size);
            e.get(lt1);
            e.op(W.i64_sub);
            e.op(W.i64_shr_u);
            e.k64(1);
            e.op(W.i64_and);
            e.set(l_cf);
            e.get(lt0);
            e.get(lt1);
            e.op(W.i64_shl);
        },
        1 => {
            e.get(lt0);
            e.get(lt1);
            e.k64(1);
            e.op(W.i64_sub);
            e.op(W.i64_shr_u);
            e.k64(1);
            e.op(W.i64_and);
            e.set(l_cf);
            e.get(lt0);
            e.get(lt1);
            e.op(W.i64_shr_u);
        },
        else => {
            e.get(lt0);
            e.get(lt1);
            e.k64(1);
            e.op(W.i64_sub);
            e.op(W.i64_shr_u);
            e.k64(1);
            e.op(W.i64_and);
            e.set(l_cf);
            e.get(lt0);
            if (is_32) {
                e.op(W.i32_wrap);
                e.get(lt1);
                e.op(W.i32_wrap);
                e.op(W.i32_shr_s);
                e.op(W.i64_ext_u);
            } else {
                e.get(lt1);
                e.op(W.i64_shr_s);
            }
        },
    }
    if (is_32) {
        e.k64(0xffff_ffff);
        e.op(W.i64_and);
    }
    e.tee(l_res);
    e.set(cm.localGpr(dst_reg));

    e.get(cm.l_rflags);
    e.k64(mask_6flags);
    e.op(W.i64_and);
    e.get(l_cf);
    e.op(W.i64_or);

    if (kind == 0) {
        e.get(l_res);
        e.k64(if (is_32) 31 else 63);
        e.op(W.i64_shr_u);
        e.k64(1);
        e.op(W.i64_and);
        e.get(l_cf);
        e.op(W.i64_xor);
        e.k64(11);
        e.op(W.i64_shl);
        e.k64(0);
        e.get(lt1);
        e.k64(1);
        e.op(W.i64_eq);
        e.op(W.select);
        e.op(W.i64_or);
    } else if (kind == 1) {
        e.get(lt0);
        e.k64(if (is_32) 31 else 63);
        e.op(W.i64_shr_u);
        e.k64(1);
        e.op(W.i64_and);
        e.k64(11);
        e.op(W.i64_shl);
        e.k64(0);
        e.get(lt1);
        e.k64(1);
        e.op(W.i64_eq);
        e.op(W.select);
        e.op(W.i64_or);
    }

    emitLogicPzs(e, is_32);

    e.set(cm.l_rflags);
    e.close();
}

fn emitImulSigned(e: *Emit, dst_reg: u8, a_reg: u8, b_imm: ?u64, b_reg: u8, size: u8) void {
    exactNow(e);
    if (size == 32) {
        e.get(cm.localGpr(a_reg));
        e.op(W.i32_wrap);
        e.op(W.i64_ext_s);
        if (b_imm) |iv| {
            const iv32: i32 = @truncate(@as(i64, @bitCast(iv)));
            e.k64(@bitCast(@as(i64, iv32)));
        } else {
            e.get(cm.localGpr(b_reg));
            e.op(W.i32_wrap);
            e.op(W.i64_ext_s);
        }
        e.op(W.i64_mul);
        e.tee(lt0);
        e.k64(0xffff_ffff);
        e.op(W.i64_and);
        e.set(cm.localGpr(dst_reg));

        e.get(cm.l_rflags);
        e.k64(~(state.CF | state.OF));
        e.op(W.i64_and);
        e.get(lt0);
        e.get(lt0);
        e.op(W.i32_wrap);
        e.op(W.i64_ext_s);
        e.op(W.i64_ne);
        e.open(W.@"if", W.i64_t);
        e.k64(state.CF | state.OF);
        e.op(W.@"else");
        e.k64(0);
        e.close();
        e.op(W.i64_or);
        e.set(cm.l_rflags);
        return;
    }

    e.get(cm.localGpr(a_reg));
    e.set(lt0);
    if (b_imm) |iv| e.k64(iv) else e.get(cm.localGpr(b_reg));
    e.set(lt1);

    e.get(lt0);
    e.get(lt1);
    e.op(W.i64_mul);
    e.set(l_res);

    e.get(lt0);
    e.k64(0xffff_ffff);
    e.op(W.i64_and);
    e.set(lt2);
    e.get(lt0);
    e.k64(32);
    e.op(W.i64_shr_u);
    e.set(lt3);
    e.get(lt1);
    e.k64(0xffff_ffff);
    e.op(W.i64_and);
    e.set(lt4);
    e.get(lt1);
    e.k64(32);
    e.op(W.i64_shr_u);
    e.set(lt5);

    e.get(lt2);
    e.get(lt4);
    e.op(W.i64_mul);
    e.k64(32);
    e.op(W.i64_shr_u);

    e.get(lt2);
    e.get(lt5);
    e.op(W.i64_mul);
    e.tee(l_tmp);
    e.k64(0xffff_ffff);
    e.op(W.i64_and);
    e.op(W.i64_add);

    e.get(lt3);
    e.get(lt4);
    e.op(W.i64_mul);
    e.tee(l_cf);
    e.k64(0xffff_ffff);
    e.op(W.i64_and);
    e.op(W.i64_add);
    e.k64(32);
    e.op(W.i64_shr_u);

    e.get(l_tmp);
    e.k64(32);
    e.op(W.i64_shr_u);
    e.op(W.i64_add);

    e.get(l_cf);
    e.k64(32);
    e.op(W.i64_shr_u);
    e.op(W.i64_add);

    e.get(lt3);
    e.get(lt5);
    e.op(W.i64_mul);
    e.op(W.i64_add);

    e.get(lt0);
    e.k64(63);
    e.op(W.i64_shr_s);
    e.get(lt1);
    e.op(W.i64_and);
    e.op(W.i64_sub);

    e.get(lt1);
    e.k64(63);
    e.op(W.i64_shr_s);
    e.get(lt0);
    e.op(W.i64_and);
    e.op(W.i64_sub);

    e.get(l_res);
    e.k64(63);
    e.op(W.i64_shr_s);
    e.op(W.i64_ne);
    e.op(W.i64_ext_u);
    e.set(lt2);

    e.get(l_res);
    e.set(cm.localGpr(dst_reg));

    e.get(cm.l_rflags);
    e.k64(~(state.CF | state.OF));
    e.op(W.i64_and);
    e.get(lt2);
    e.op(W.i32_wrap);
    e.open(W.@"if", W.i64_t);
    e.k64(state.CF | state.OF);
    e.op(W.@"else");
    e.k64(0);
    e.close();
    e.op(W.i64_or);
    e.set(cm.l_rflags);
}

pub fn emit(e: *Emit, o: Op, at: At) void {
    _ = at;
    switch (o.h) {
        .nop => {},
        .mov_rr => {
            e.get(cm.localGpr(o.e));
            cm.setGprSized(e, o.d, o.sz);
        },
        .mov_ri => {
            e.k64(if (o.sz == 32) (o.imm & 0xffff_ffff) else o.imm);
            e.set(cm.localGpr(o.d));
        },
        .movzx_rr => {
            cm.getGprCode(e, o.e);
            e.k64(if (o.aux == 8) 0xff else 0xffff);
            e.op(W.i64_and);
            e.set(cm.localGpr(o.d));
        },
        .movsx_rr => {
            cm.getGprCode(e, o.e);
            if (o.aux == 8) {
                e.op(W.i32_wrap);
                e.k32(24);
                e.op(W.i32_shl);
                e.k32(24);
                e.op(W.i32_shr_s);
                e.op(W.i64_ext_s);
            } else if (o.aux == 16) {
                e.op(W.i32_wrap);
                e.k32(16);
                e.op(W.i32_shl);
                e.k32(16);
                e.op(W.i32_shr_s);
                e.op(W.i64_ext_s);
            } else {
                e.op(W.i32_wrap);
                e.op(W.i64_ext_s);
            }
            cm.setGprSized(e, o.d, o.sz);
        },
        .alu_rr => emitAluCore(e, @truncate(o.aux), o.sz, o.d, null, o.e),
        .alu_ri => emitAluCore(e, @truncate(o.aux), o.sz, o.d, o.imm, 0),
        .test_rr => {
            e.get(cm.localGpr(o.d));
            e.get(cm.localGpr(o.e));
            e.op(W.i64_and);
            if (o.sz == 32) {
                e.k64(0xffff_ffff);
                e.op(W.i64_and);
            }
            e.set(l_res);
            e.x.alu.kind = if (o.sz == 32) .logic32 else .logic64;
            e.x.alu.cf_kept = false;
        },
        .test_ri => {
            e.get(cm.localGpr(o.d));
            e.k64(o.imm);
            e.op(W.i64_and);
            if (o.sz == 32) {
                e.k64(0xffff_ffff);
                e.op(W.i64_and);
            }
            e.set(l_res);
            e.x.alu.kind = if (o.sz == 32) .logic32 else .logic64;
            e.x.alu.cf_kept = false;
        },
        .alu8_r => {
            emitByteArg(e, o.d);
            e.set(l_tmp);
            if ((o.sz & 16) != 0) e.k64((o.imm & 0xff) << 24) else emitByteArg(e, o.e);
            e.set(lt0);
            emitByteOp(e, (o.sz & 15) == 8, l_tmp, lt0);
        },
        .shift_ri => if (o.aux >= 3) emitRotate(e, o.d, o.aux == 4, o.sz, o.imm) else emitShiftCnt(e, o.d, o.aux, o.sz, o.imm),
        .shift_rc => emitShiftCnt(e, o.d, o.aux, o.sz, null),
        .imul_rr => emitImulSigned(e, o.d, o.d, null, o.e, o.sz),
        .imul_ri => emitImulSigned(e, o.d, o.e, o.imm, 0, o.sz),
        .neg_not_r => {
            if (o.aux == 0) {
                e.get(cm.localGpr(o.d));
                e.k64(if (o.sz == 32) 0xffff_ffff else std.math.maxInt(u64));
                e.op(W.i64_xor);
                if (o.sz == 32) {
                    e.k64(0xffff_ffff);
                    e.op(W.i64_and);
                }
                e.set(cm.localGpr(o.d));
            } else {
                const is_32 = o.sz == 32;
                e.k64(0);
                e.set(l_lhs);
                e.get(cm.localGpr(o.d));
                if (is_32) {
                    e.k64(0xffff_ffff);
                    e.op(W.i64_and);
                }
                e.set(l_rhs);
                e.k64(0);
                e.get(l_rhs);
                e.op(W.i64_sub);
                if (is_32) {
                    e.k64(0xffff_ffff);
                    e.op(W.i64_and);
                }
                e.tee(l_res);
                e.set(cm.localGpr(o.d));
                e.x.alu.kind = if (is_32) .sub32 else .sub64;
                e.x.alu.cf_kept = false;
            }
        },
        .inc_dec_r => {
            if (!e.x.alu.cf_kept and e.x.alu.kind != .exact) {
                pushCf(e);
                e.op(W.i64_ext_u);
                e.set(lt0);
                e.get(cm.l_rflags);
                e.k64(~@as(u64, state.CF));
                e.op(W.i64_and);
                e.get(lt0);
                e.op(W.i64_or);
                e.set(cm.l_rflags);
            }
            const is_32 = o.sz == 32;
            const is_dec = o.aux != 0;
            e.get(cm.localGpr(o.d));
            if (is_32) {
                e.k64(0xffff_ffff);
                e.op(W.i64_and);
            }
            e.set(l_lhs);
            e.k64(1);
            e.set(l_rhs);
            e.get(l_lhs);
            e.k64(1);
            e.op(if (is_dec) W.i64_sub else W.i64_add);
            if (is_32) {
                e.k64(0xffff_ffff);
                e.op(W.i64_and);
            }
            e.tee(l_res);
            e.set(cm.localGpr(o.d));
            e.x.alu.kind = if (is_32) (if (is_dec) .sub32 else .add32) else (if (is_dec) .sub64 else .add64);
            e.x.alu.cf_kept = true;
        },
        .cmov_rr => {
            e.get(cm.localGpr(o.e));
            e.get(cm.localGpr(o.d));
            cond(e, @truncate(o.aux));
            e.op(W.select);
            cm.setGprSized(e, o.d, o.sz);
        },
        .setcc_r => {
            cond(e, @truncate(o.aux));
            e.op(W.i64_ext_u);
            cm.setGpr8Code(e, o.d, lt0);
        },
        .bit_r => emitBit(e, o),
        else => unreachable,
    }
}

fn emitBit(e: *Emit, o: Op) void {
    const bk: ops.BitKind = @enumFromInt(o.aux);
    const is_32 = o.sz == 32;
    const s1_reg: u8 = o.e >> 4;
    const s2_reg: u8 = o.e & 0xf;
    switch (bk) {
        .bswap => {
            e.get(cm.localGpr(o.d));
            e.set(lt0);
            if (is_32) {
                e.k64(0);
                for (0..4) |i| {
                    e.get(lt0);
                    if (i > 0) {
                        e.k64(i * 8);
                        e.op(W.i64_shr_u);
                    }
                    e.k64(0xff);
                    e.op(W.i64_and);
                    if (3 - i > 0) {
                        e.k64((3 - i) * 8);
                        e.op(W.i64_shl);
                    }
                    e.op(W.i64_or);
                }
                e.set(cm.localGpr(o.d));
            } else {
                e.k64(0);
                for (0..8) |i| {
                    e.get(lt0);
                    if (i > 0) {
                        e.k64(i * 8);
                        e.op(W.i64_shr_u);
                    }
                    e.k64(0xff);
                    e.op(W.i64_and);
                    if (7 - i > 0) {
                        e.k64((7 - i) * 8);
                        e.op(W.i64_shl);
                    }
                    e.op(W.i64_or);
                }
                e.set(cm.localGpr(o.d));
            }
        },
        .popcnt => {
            exactNow(e);
            e.get(cm.localGpr(o.e));
            if (is_32) {
                e.op(W.i32_wrap);
                e.op(W.i32_popcnt);
                e.op(W.i64_ext_u);
            } else {
                e.op(W.i64_popcnt);
            }
            e.tee(lt0);
            e.set(cm.localGpr(o.d));

            e.get(cm.l_rflags);
            e.k64(mask_6flags);
            e.op(W.i64_and);
            e.get(lt0);
            e.op(W.i64_eqz);
            e.op(W.i64_ext_u);
            e.k64(6);
            e.op(W.i64_shl);
            e.op(W.i64_or);
            e.set(cm.l_rflags);
        },
        .lzcnt, .tzcnt => {
            exactNow(e);
            e.get(cm.localGpr(o.e));
            if (is_32) {
                e.k64(0xffff_ffff);
                e.op(W.i64_and);
            }
            e.tee(lt0);
            if (is_32) {
                e.op(W.i32_wrap);
                e.op(if (bk == .lzcnt) W.i32_clz else W.i32_ctz);
                e.op(W.i64_ext_u);
            } else {
                e.op(if (bk == .lzcnt) W.i64_clz else W.i64_ctz);
            }
            e.tee(lt1);
            e.set(cm.localGpr(o.d));

            e.get(cm.l_rflags);
            e.k64(~(state.CF | state.ZF));
            e.op(W.i64_and);
            e.get(lt0);
            e.op(W.i64_eqz);
            e.op(W.i64_ext_u);
            e.op(W.i64_or);
            e.get(lt1);
            e.op(W.i64_eqz);
            e.op(W.i64_ext_u);
            e.k64(6);
            e.op(W.i64_shl);
            e.op(W.i64_or);
            e.set(cm.l_rflags);
        },
        .andn => {
            exactNow(e);
            e.get(cm.localGpr(s1_reg));
            e.k64(std.math.maxInt(u64));
            e.op(W.i64_xor);
            e.get(cm.localGpr(s2_reg));
            e.op(W.i64_and);
            if (is_32) {
                e.k64(0xffff_ffff);
                e.op(W.i64_and);
            }
            e.tee(lt0);
            e.set(cm.localGpr(o.d));

            e.get(cm.l_rflags);
            e.k64(~(state.CF | state.OF | state.ZF | state.SF));
            e.op(W.i64_and);
            e.get(lt0);
            e.op(W.i64_eqz);
            e.op(W.i64_ext_u);
            e.k64(6);
            e.op(W.i64_shl);
            e.op(W.i64_or);
            e.get(lt0);
            e.k64(if (is_32) 24 else 56);
            e.op(W.i64_shr_u);
            e.k64(0x80);
            e.op(W.i64_and);
            e.op(W.i64_or);
            e.set(cm.l_rflags);
        },
        .shlx, .shrx, .sarx => {
            e.get(cm.localGpr(s2_reg));
            if (is_32) {
                e.op(W.i32_wrap);
                e.get(cm.localGpr(s1_reg));
                e.op(W.i32_wrap);
                e.op(if (bk == .shlx) W.i32_shl else if (bk == .shrx) W.i32_shr_u else W.i32_shr_s);
                e.op(W.i64_ext_u);
            } else {
                e.get(cm.localGpr(s1_reg));
                e.op(if (bk == .shlx) W.i64_shl else if (bk == .shrx) W.i64_shr_u else W.i64_shr_s);
            }
            e.set(cm.localGpr(o.d));
        },
        .rorx => {
            e.get(cm.localGpr(o.e));
            if (is_32) {
                e.op(W.i32_wrap);
                e.k32(@intCast(o.imm & 31));
                e.op(W.i32_rotr);
                e.op(W.i64_ext_u);
            } else {
                e.k64(o.imm & 63);
                e.op(W.i64_rotr);
            }
            e.set(cm.localGpr(o.d));
        },
        .blsi, .blsmsk, .blsr => {
            exactNow(e);
            e.get(cm.localGpr(o.e));
            if (is_32) {
                e.k64(0xffff_ffff);
                e.op(W.i64_and);
            }
            e.tee(lt0);
            if (bk == .blsr) {
                e.get(lt0);
                e.k64(1);
                e.op(W.i64_sub);
                e.op(W.i64_and);
            } else if (bk == .blsmsk) {
                e.get(lt0);
                e.k64(1);
                e.op(W.i64_sub);
                e.op(W.i64_xor);
            } else {
                e.k64(0);
                e.get(lt0);
                e.op(W.i64_sub);
                e.op(W.i64_and);
            }
            if (is_32) {
                e.k64(0xffff_ffff);
                e.op(W.i64_and);
            }
            e.tee(lt1);
            e.set(cm.localGpr(o.d));

            e.get(cm.l_rflags);
            e.k64(~(state.CF | state.OF | state.ZF | state.SF));
            e.op(W.i64_and);
            e.get(lt0);
            e.op(if (bk == .blsi) W.i64_eqz else W.i64_eqz);
            if (bk == .blsi) e.op(W.i32_eqz);
            e.op(W.i64_ext_u);
            e.op(W.i64_or);
            e.get(lt1);
            e.op(W.i64_eqz);
            e.op(W.i64_ext_u);
            e.k64(6);
            e.op(W.i64_shl);
            e.op(W.i64_or);
            e.get(lt1);
            e.k64(if (is_32) 24 else 56);
            e.op(W.i64_shr_u);
            e.k64(0x80);
            e.op(W.i64_and);
            e.op(W.i64_or);
            e.set(cm.l_rflags);
        },
    }
}
