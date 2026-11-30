// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Jeremy Su
const std = @import("std");
const c = @import("state.zig");
const d = @import("decode.zig");

pub const H = enum(u8) {
    nop = 0,
    mov_rr,
    mov_ri,
    movzx_rr,
    movsx_rr,
    alu_rr,
    alu_ri,
    test_rr,
    test_ri,
    shift_ri,
    shift_rc,
    imul_rr,
    imul_ri,
    neg_not_r,
    inc_dec_r,
    cmov_rr,
    setcc_r,
    bit_r,
    lea_m,
    load_u,
    load_s,
    store_r,
    /// reg op= [mem] (d: reg | kind << 4, kind 0-7 the ALU op), cmp [mem], reg (kind 8), test [mem], reg (kind 9);
    /// 32 or 64 bits, memory operand as load_u's (aux: wlog << 6 | idx_seg)
    alu_rm,
    /// cmp or test of two bytes: d and e register codes as gpr8Code gives (or e unused with an immediate in imm);
    /// sz: kind (7 cmp, 8 test) | 16 when the second operand is imm. Flags only.
    alu8_r,
    /// the same with a byte in memory (aux: idx_seg, e and imm: the address as load_u's): d is an imm8 or a register
    /// code; sz: kind | 16 (d is an imm8) | 32 (the memory byte is the second operand, the register the first)
    alu8_m,
    /// cmovcc reg, [mem] (d: reg | cc << 4; 32 or 64 bits; memory operand as load_u's): the load always happens
    cmov_rm,
    push_r,
    pop_r,
    load_v,
    store_v,
    vec_op,
    jcc_exit,
    jcc_side,
    jmp_f,
    call_f,
    ret_op,
    jmp_r,
    call_r,
    generic,
    step_cross,
    trap_ill,
    goto,
};

pub const BitKind = enum(u8) {
    bswap = 0,
    popcnt = 1,
    lzcnt = 2,
    tzcnt = 3,
    andn = 4,
    shlx = 5,
    shrx = 6,
    sarx = 7,
    rorx = 8,
    blsi = 9,
    blsmsk = 10,
    blsr = 11,
};

pub const VecKind = enum(u8) {
    vmov = 0,
    vzero = 1,
    vand = 2,
    vandn = 3,
    vor = 4,
    vxor = 5,
    paddb = 6,
    paddw = 7,
    paddd = 8,
    paddq = 9,
    psubb = 10,
    psubw = 11,
    psubd = 12,
    psubq = 13,
    pcmpeqb = 14,
    pcmpeqw = 15,
    pcmpeqd = 16,
    pcmpeqq = 17,
    pcmpgtb = 18,
    pcmpgtw = 19,
    pcmpgtd = 20,
    pcmpgtq = 21,
    pminub = 22,
    pmaxub = 23,
    pminsb = 24,
    pmaxsb = 25,
    pminsw = 26,
    pmaxsw = 27,
    pminud = 28,
    pmaxud = 29,
    pminsd = 30,
    pmaxsd = 31,
    pmovmskb = 32,
    pshufb = 33,
    pshufd = 34,
    psllw_i = 35,
    psrlw_i = 36,
    psraw_i = 37,
    pslld_i = 38,
    psrld_i = 39,
    psrad_i = 40,
    psllq_i = 41,
    psrlq_i = 42,
    vpbroadcastb = 43,
    vpbroadcastw = 44,
    vpbroadcastd = 45,
    vpbroadcastq = 46,
    mov_g2x = 47,
    mov_x2g = 48,
    aesenc = 49,
    aesenclast = 50,
    aesdec = 51,
    aesdeclast = 52,
    aesimc = 53,
    sha256rnds2 = 54,
    sha256msg1 = 55,
    sha256msg2 = 56,
    pmulld = 57,
    /// scalar SSE float, lane 0 only. aux: bits 0-1 add/sub/mul/div, bit 2 f64, bit 3 move lane 0 instead.
    fp_s = 58,
};

pub const Op = extern struct {
    h: H,
    d: u8 = 0,
    e: u8 = 0,
    sz: u8 = 0,
    len: u8 = 0,
    aux: u8 = 0,
    off: u16 = 0,
    imm: u64 = 0,
};

comptime {
    std.debug.assert(@sizeOf(Op) == 16);
}

pub const Dec = struct {
    op: Op,
    ends: bool,
    target: u64 = 0,
};

inline fn sextVal(v: u64, bits: u8) u64 {
    return switch (bits) {
        8 => @bitCast(@as(i64, @as(i8, @bitCast(@as(u8, @truncate(v)))))),
        16 => @bitCast(@as(i64, @as(i16, @bitCast(@as(u16, @truncate(v)))))),
        32 => @bitCast(@as(i64, @as(i32, @bitCast(@as(u32, @truncate(v)))))),
        else => v,
    };
}

inline fn gpr8Code(reg: u4, has_rex: bool) u8 {
    if (!has_rex and reg >= 4 and reg < 8) return 16 + (@as(u8, reg) - 4);
    return reg;
}

inline fn hasFeat(isa: u64, f: c.Feature) bool {
    return (c.implemented & c.featureBit(f) != 0) and (isa & c.featureBit(f) != 0);
}

const MemEnc = struct {
    e: u8,
    idx_seg: u8,
    disp: u64,
};

fn encodeMem(insn: d.Insn, next_raw: u64, is_lea: bool) ?MemEnc {
    if (!insn.has_modrm or insn.isReg() or insn.addr_size == 16 or insn.p_lock) return null;
    var fs_seg = false;
    if (!is_lea and insn.seg != 0) {
        if (!insn.is_compat and insn.seg == 5) {
            fs_seg = true;
        } else {
            return null;
        }
    }
    const m = insn.mod();
    const rm = insn.modrm & 7;
    var base: u8 = 16;
    var idx: u8 = 16;
    var scale: u8 = 0;
    var disp: u64 = @bitCast(insn.disp);
    if (insn.has_sib) {
        scale = @truncate(insn.sib >> 6);
        const idx_raw: u4 = (@as(u4, insn.rexX()) << 3) | @as(u4, @truncate((insn.sib >> 3) & 7));
        const base_raw: u4 = (@as(u4, insn.rexB()) << 3) | @as(u4, @truncate(insn.sib & 7));
        base = if ((insn.sib & 7) == 5 and m == 0) 16 else base_raw;
        idx = if (idx_raw == 4) 16 else idx_raw;
    } else if (m == 0 and rm == 5) {
        base = 17;
        disp = if (insn.is_compat) @as(u32, @truncate(disp)) else (next_raw +% disp);
    } else {
        base = insn.rmField();
    }
    const addr32: u8 = @intFromBool(insn.addr_size == 32);
    return .{
        .e = (addr32 << 7) | (scale << 5) | base,
        .idx_seg = (@as(u8, @intFromBool(fs_seg)) << 5) | idx,
        .disp = disp,
    };
}

/// add/sub/mul/div of opcode 58/5c/59/5e
fn fpScalarKind(op: u8) u64 {
    return switch (op) {
        0x58 => 0,
        0x5c => 1,
        0x59 => 2,
        else => 3,
    };
}

/// An fp_s add/sub/mul/div between registers (pp 2 is ss, 3 is sd). With an exception unmasked in MXCSR the
/// decoded tier runs it through the reference executor, which raises #XM exactly.
fn fpScalarEnc(d_reg: u4, s1: u4, s2: u4, is_vex: bool, op: u8, pp: u2, len: u8, off: u16) Dec {
    return vecOpEnc(d_reg, s1, s2, is_vex, 0, .fp_s, fpScalarKind(op) | (@as(u64, @intFromBool(pp == 3)) << 2), len, off);
}

fn alu8Mem(me: MemEnc, d_val: u8, sz: u8, len: u8, off: u16) Dec {
    return .{
        .op = .{ .h = .alu8_m, .d = d_val, .e = me.e, .sz = sz, .len = len, .aux = me.idx_seg, .off = off, .imm = me.disp },
        .ends = false,
    };
}

fn aluRm(insn: d.Insn, me: MemEnc, kind: u8, off: u16) Dec {
    const wbits: u8 = if (insn.op_size == 64) 3 else 2;
    return .{
        .op = .{
            .h = .alu_rm,
            .d = insn.regField() | (kind << 4),
            .e = me.e,
            .sz = insn.op_size,
            .len = insn.len,
            .aux = (wbits << 6) | me.idx_seg,
            .off = off,
            .imm = me.disp,
        },
        .ends = false,
    };
}

fn vecOpEnc(d_reg: u4, s1: u4, s2: u4, is_vex: bool, l: u1, kind: VecKind, imm: u64, len: u8, off: u16) Dec {
    const sz: u8 = (@as(u8, @intFromBool(is_vex)) << 7) | (@as(u8, l) << 6) | @intFromEnum(kind);
    return .{
        .op = .{
            .h = .vec_op,
            .d = d_reg,
            .e = (@as(u8, s1) << 4) | @as(u8, s2),
            .sz = sz,
            .len = len,
            .aux = @truncate(imm),
            .off = off,
            .imm = imm,
        },
        .ends = false,
    };
}

pub fn decode(insn: d.Insn, pc: u64, off: u16, raw_off: u16, isa: u64) Dec {
    if (!d.validEncoding(insn)) return .{
        .op = .{ .h = .generic, .sz = if (insn.is_compat) 1 else 0, .len = insn.len, .off = off, .imm = raw_off },
        .ends = true,
    };
    const next_raw = if (insn.is_compat) (pc +% insn.len) & 0xffff_ffff else (pc +% insn.len);

    if (!insn.is_vex and insn.map == .one) {
        switch (insn.op) {
            0x90 => {
                if (insn.opReg() == 0) {
                    return .{ .op = .{ .h = .nop, .len = insn.len, .off = off }, .ends = false };
                }
            },
            0x40...0x4f => if (insn.is_compat and insn.op_size == 32) {
                return .{
                    .op = .{
                        .h = .inc_dec_r,
                        .d = @truncate(insn.op & 7),
                        .sz = 32,
                        .len = insn.len,
                        .aux = @intFromBool(insn.op >= 0x48),
                        .off = off,
                    },
                    .ends = false,
                };
            },
            0x50...0x57 => if (insn.op_size != 16) {
                return .{ .op = .{ .h = .push_r, .d = insn.opReg(), .sz = insn.op_size, .len = insn.len, .off = off }, .ends = false };
            },
            0x58...0x5f => if (insn.op_size != 16) {
                return .{ .op = .{ .h = .pop_r, .d = insn.opReg(), .sz = insn.op_size, .len = insn.len, .off = off }, .ends = false };
            },
            0x63 => if (!insn.is_compat and (insn.op_size == 32 or insn.op_size == 64)) {
                if (insn.isReg()) {
                    return .{
                        .op = .{
                            .h = if (insn.op_size == 64) .movsx_rr else .mov_rr,
                            .d = insn.regField(),
                            .e = insn.rmField(),
                            .sz = insn.op_size,
                            .len = insn.len,
                            .aux = 32,
                            .off = off,
                        },
                        .ends = false,
                    };
                } else if (insn.op_size == 64) {
                    if (encodeMem(insn, next_raw, false)) |me| {
                        return .{
                            .op = .{
                                .h = .load_s,
                                .d = insn.regField(),
                                .e = me.e,
                                .sz = 64,
                                .len = insn.len,
                                .aux = (2 << 6) | me.idx_seg,
                                .off = off,
                                .imm = me.disp,
                            },
                            .ends = false,
                        };
                    }
                }
            },
            0x69, 0x6b => if (insn.isReg() and (insn.op_size == 32 or insn.op_size == 64)) {
                const iv = if (insn.op == 0x6b) sextVal(insn.imm, 8) else sextVal(insn.imm, 32);
                return .{
                    .op = .{
                        .h = .imul_ri,
                        .d = insn.regField(),
                        .e = insn.rmField(),
                        .sz = insn.op_size,
                        .len = insn.len,
                        .off = off,
                        .imm = iv,
                    },
                    .ends = false,
                };
            },
            0x70...0x7f => {
                const rel = sextVal(insn.imm, 8);
                const tgt = if (insn.is_compat) (next_raw +% rel) & 0xffff_ffff else (next_raw +% rel);
                return .{
                    .op = .{ .h = .jcc_exit, .d = @truncate(insn.op & 0xf), .len = insn.len, .off = off, .imm = tgt },
                    .ends = true,
                    .target = tgt,
                };
            },
            0xe9, 0xeb => if (!insn.p_66 or !insn.is_compat) {
                const rel = if (insn.op == 0xeb) sextVal(insn.imm, 8) else sextVal(insn.imm, 32);
                const tgt = if (insn.is_compat) (next_raw +% rel) & 0xffff_ffff else (next_raw +% rel);
                return .{
                    .op = .{ .h = .jmp_f, .len = insn.len, .off = off, .imm = tgt },
                    .ends = true,
                    .target = tgt,
                };
            },
            0xe8 => if (!insn.p_66 or !insn.is_compat) {
                const rel = sextVal(insn.imm, 32);
                const tgt = if (insn.is_compat) (next_raw +% rel) & 0xffff_ffff else (next_raw +% rel);
                return .{
                    .op = .{ .h = .call_f, .sz = if (insn.is_compat) 32 else 64, .len = insn.len, .off = off, .imm = tgt },
                    .ends = true,
                    .target = tgt,
                };
            },
            0xc3 => if (!insn.p_66) {
                return .{
                    .op = .{ .h = .ret_op, .sz = if (insn.is_compat) 32 else 64, .len = insn.len, .off = off },
                    .ends = true,
                };
            },
            0x38, 0x3a, 0x84 => {
                // cmp r/m8, r8; cmp r8, r/m8; test r/m8, r8
                const kind: u8 = if (insn.op == 0x84) 8 else 7;
                const reg = gpr8Code(insn.regField(), insn.has_rex);
                if (insn.isReg()) {
                    const rm = gpr8Code(insn.rmField(), insn.has_rex);
                    const a = if (insn.op == 0x3a) reg else rm;
                    const b = if (insn.op == 0x3a) rm else reg;
                    return .{ .op = .{ .h = .alu8_r, .d = a, .e = b, .sz = kind, .len = insn.len, .off = off }, .ends = false };
                } else if (encodeMem(insn, next_raw, false)) |me| {
                    return alu8Mem(me, reg, kind | (if (insn.op == 0x3a) @as(u8, 32) else 0), insn.len, off);
                }
            },
            0x3c, 0xa8 => {
                // cmp al, imm8; test al, imm8
                return .{ .op = .{ .h = .alu8_r, .d = 0, .sz = (if (insn.op == 0xa8) @as(u8, 8) else 7) | 16, .len = insn.len, .off = off, .imm = insn.imm & 0xff }, .ends = false };
            },
            0x80, 0xf6 => if (((insn.modrm >> 3) & 7) == (if (insn.op == 0x80) @as(u8, 7) else 0)) {
                // cmp r/m8, imm8; test r/m8, imm8
                const kind: u8 = if (insn.op == 0xf6) 8 else 7;
                if (insn.isReg()) {
                    return .{ .op = .{ .h = .alu8_r, .d = gpr8Code(insn.rmField(), insn.has_rex), .sz = kind | 16, .len = insn.len, .off = off, .imm = insn.imm & 0xff }, .ends = false };
                } else if (encodeMem(insn, next_raw, false)) |me| {
                    return alu8Mem(me, @truncate(insn.imm), kind | 16, insn.len, off);
                }
            },
            0x85 => if (!insn.isReg() and (insn.op_size == 32 or insn.op_size == 64)) {
                if (encodeMem(insn, next_raw, false)) |me| return aluRm(insn, me, 9, off);
            } else if (insn.isReg() and (insn.op_size == 32 or insn.op_size == 64)) {
                return .{
                    .op = .{ .h = .test_rr, .d = insn.rmField(), .e = insn.regField(), .sz = insn.op_size, .len = insn.len, .off = off },
                    .ends = false,
                };
            },
            0x88 => if (!insn.isReg()) {
                if (encodeMem(insn, next_raw, false)) |me| {
                    return .{
                        .op = .{
                            .h = .store_r,
                            .d = gpr8Code(insn.regField(), insn.has_rex),
                            .e = me.e,
                            .sz = 32,
                            .len = insn.len,
                            .aux = (0 << 6) | me.idx_seg,
                            .off = off,
                            .imm = me.disp,
                        },
                        .ends = false,
                    };
                }
            },
            0x8a => if (!insn.isReg()) {
                // mov r8, [mem]: load_u of a byte with sz 8, d a register code as gpr8Code gives (merged)
                if (encodeMem(insn, next_raw, false)) |me| {
                    return .{
                        .op = .{ .h = .load_u, .d = gpr8Code(insn.regField(), insn.has_rex), .e = me.e, .sz = 8, .len = insn.len, .aux = me.idx_seg, .off = off, .imm = me.disp },
                        .ends = false,
                    };
                }
            },
            0x89, 0x8b => if (insn.op_size == 32 or insn.op_size == 64) {
                if (insn.isReg()) {
                    const dst_r = if (insn.op == 0x89) insn.rmField() else insn.regField();
                    const src_r = if (insn.op == 0x89) insn.regField() else insn.rmField();
                    return .{
                        .op = .{ .h = .mov_rr, .d = dst_r, .e = src_r, .sz = insn.op_size, .len = insn.len, .off = off },
                        .ends = false,
                    };
                } else if (encodeMem(insn, next_raw, false)) |me| {
                    const wbits: u8 = if (insn.op_size == 64) 3 else 2;
                    return .{
                        .op = .{
                            .h = if (insn.op == 0x8b) .load_u else .store_r,
                            .d = insn.regField(),
                            .e = me.e,
                            .sz = insn.op_size,
                            .len = insn.len,
                            .aux = (wbits << 6) | me.idx_seg,
                            .off = off,
                            .imm = me.disp,
                        },
                        .ends = false,
                    };
                }
            },
            0x8d => if (!insn.isReg() and (insn.op_size == 32 or insn.op_size == 64)) {
                if (encodeMem(insn, next_raw, true)) |me| {
                    return .{
                        .op = .{
                            .h = .lea_m,
                            .d = insn.regField(),
                            .e = me.e,
                            .sz = insn.op_size,
                            .len = insn.len,
                            .aux = me.idx_seg,
                            .off = off,
                            .imm = me.disp,
                        },
                        .ends = false,
                    };
                }
            },
            0xa9 => if (insn.op_size == 32 or insn.op_size == 64) {
                return .{
                    .op = .{ .h = .test_ri, .d = c.RAX, .sz = insn.op_size, .len = insn.len, .off = off, .imm = sextVal(insn.imm, 32) },
                    .ends = false,
                };
            },
            0xb8...0xbf => if (insn.op_size == 32 or insn.op_size == 64) {
                return .{
                    .op = .{ .h = .mov_ri, .d = insn.opReg(), .sz = insn.op_size, .len = insn.len, .off = off, .imm = insn.imm },
                    .ends = false,
                };
            },
            0xc6, 0xc7 => if (!insn.isReg() and ((insn.modrm >> 3) & 7) == 0 and (insn.op == 0xc6 or insn.op_size == 32 or insn.op_size == 64)) {
                // mov [mem], imm8 / imm32: store_r with register code 0xff, the immediate (sz bytes) read from the
                // instruction's last bytes (opexec.storeImm, mem.zig)
                if (encodeMem(insn, next_raw, false)) |me| {
                    const wbits: u8 = if (insn.op == 0xc6) 0 else if (insn.op_size == 64) 3 else 2;
                    return .{
                        .op = .{ .h = .store_r, .d = 0xff, .e = me.e, .sz = if (insn.op == 0xc6) 1 else 4, .len = insn.len, .aux = (wbits << 6) | me.idx_seg, .off = off, .imm = me.disp },
                        .ends = false,
                    };
                }
            } else if (insn.op == 0xc7 and insn.isReg() and ((insn.modrm >> 3) & 7) == 0 and (insn.op_size == 32 or insn.op_size == 64)) {
                const iv = if (insn.op_size == 64) sextVal(insn.imm, 32) else insn.imm & 0xffff_ffff;
                return .{
                    .op = .{ .h = .mov_ri, .d = insn.rmField(), .sz = insn.op_size, .len = insn.len, .off = off, .imm = iv },
                    .ends = false,
                };
            },
            0xc1, 0xd1, 0xd3 => if (insn.isReg() and (insn.op_size == 32 or insn.op_size == 64)) {
                const sub: u3 = @truncate((insn.modrm >> 3) & 7);
                if (sub <= 1 and insn.op != 0xd3) {
                    // rol / ror by a constant: shift_ri kinds 3 and 4 (only CF and OF change)
                    const raw_cnt: u8 = if (insn.op == 0xd1) 1 else @truncate(insn.imm);
                    const cnt = raw_cnt & (if (insn.op_size == 64) @as(u8, 63) else @as(u8, 31));
                    if (cnt == 0) {
                        return .{ .op = if (insn.op_size == 32)
                            .{ .h = .mov_rr, .d = insn.rmField(), .e = insn.rmField(), .sz = 32, .len = insn.len, .off = off }
                        else
                            .{ .h = .nop, .len = insn.len, .off = off }, .ends = false };
                    }
                    return .{
                        .op = .{ .h = .shift_ri, .d = insn.rmField(), .sz = insn.op_size, .len = insn.len, .aux = 3 + @as(u8, sub), .off = off, .imm = cnt },
                        .ends = false,
                    };
                }
                if (sub >= 4) {
                    const kind: u8 = if (sub == 5) 1 else if (sub == 7) 2 else 0;
                    if (insn.op == 0xd3) {
                        return .{
                            .op = .{ .h = .shift_rc, .d = insn.rmField(), .sz = insn.op_size, .len = insn.len, .aux = kind, .off = off },
                            .ends = false,
                        };
                    }
                    const raw_cnt: u8 = if (insn.op == 0xd1) 1 else @truncate(insn.imm);
                    const cnt = raw_cnt & (if (insn.op_size == 64) @as(u8, 63) else @as(u8, 31));
                    if (cnt == 0) {
                        return .{ .op = if (insn.op_size == 32)
                            .{ .h = .mov_rr, .d = insn.rmField(), .e = insn.rmField(), .sz = 32, .len = insn.len, .off = off }
                        else
                            .{ .h = .nop, .len = insn.len, .off = off }, .ends = false };
                    }
                    return .{
                        .op = .{ .h = .shift_ri, .d = insn.rmField(), .sz = insn.op_size, .len = insn.len, .aux = kind, .off = off, .imm = cnt },
                        .ends = false,
                    };
                }
            },
            0xf7 => if (insn.isReg() and (insn.op_size == 32 or insn.op_size == 64)) {
                const sub: u3 = @truncate((insn.modrm >> 3) & 7);
                if (sub <= 1) {
                    return .{
                        .op = .{ .h = .test_ri, .d = insn.rmField(), .sz = insn.op_size, .len = insn.len, .off = off, .imm = sextVal(insn.imm, 32) },
                        .ends = false,
                    };
                } else if (sub == 2 or sub == 3) {
                    return .{
                        .op = .{ .h = .neg_not_r, .d = insn.rmField(), .sz = insn.op_size, .len = insn.len, .aux = @intFromBool(sub == 3), .off = off },
                        .ends = false,
                    };
                }
            },
            0xff => if (insn.isReg()) {
                const sub: u3 = @truncate((insn.modrm >> 3) & 7);
                if (sub <= 1 and (insn.op_size == 32 or insn.op_size == 64)) {
                    return .{
                        .op = .{ .h = .inc_dec_r, .d = insn.rmField(), .sz = insn.op_size, .len = insn.len, .aux = sub, .off = off },
                        .ends = false,
                    };
                } else if (sub == 2 and (!insn.p_66 or !insn.is_compat)) {
                    return .{
                        .op = .{ .h = .call_r, .d = insn.rmField(), .sz = if (insn.is_compat) 32 else 64, .len = insn.len, .off = off },
                        .ends = true,
                    };
                } else if (sub == 4 and (!insn.p_66 or !insn.is_compat)) {
                    return .{
                        .op = .{ .h = .jmp_r, .d = insn.rmField(), .sz = if (insn.is_compat) 32 else 64, .len = insn.len, .off = off },
                        .ends = true,
                    };
                }
            },
            0x01,
            0x03,
            0x09,
            0x0b,
            0x11,
            0x13,
            0x19,
            0x1b,
            0x21,
            0x23,
            0x29,
            0x2b,
            0x31,
            0x33,
            0x39,
            0x3b,
            => if (!insn.isReg() and ((insn.op & 2) != 0 or insn.op == 0x39) and (insn.op_size == 32 or insn.op_size == 64)) {
                // op reg, [mem] and cmp [mem], reg: the memory operand only read
                if (encodeMem(insn, next_raw, false)) |me| {
                    const opk: u8 = @truncate((insn.op >> 3) & 7);
                    return aluRm(insn, me, if (insn.op == 0x39) 8 else opk, off);
                }
            } else if (insn.isReg() and !insn.p_lock and (insn.op_size == 32 or insn.op_size == 64)) {
                const opk: u8 = @truncate((insn.op >> 3) & 7);
                const to_reg = (insn.op & 2) != 0;
                const dst_r = if (to_reg) insn.regField() else insn.rmField();
                const src_r = if (to_reg) insn.rmField() else insn.regField();
                return .{
                    .op = .{ .h = .alu_rr, .d = dst_r, .e = src_r, .sz = insn.op_size, .len = insn.len, .aux = opk, .off = off },
                    .ends = false,
                };
            },
            0x05, 0x0d, 0x15, 0x1d, 0x25, 0x2d, 0x35, 0x3d => if (insn.op_size == 32 or insn.op_size == 64) {
                const opk: u8 = @truncate((insn.op >> 3) & 7);
                return .{
                    .op = .{ .h = .alu_ri, .d = c.RAX, .sz = insn.op_size, .len = insn.len, .aux = opk, .off = off, .imm = sextVal(insn.imm, 32) },
                    .ends = false,
                };
            },
            0x81, 0x83 => if (insn.isReg() and (insn.op_size == 32 or insn.op_size == 64)) {
                const opk: u8 = @truncate((insn.modrm >> 3) & 7);
                const iv: u64 = if (insn.op == 0x83) sextVal(insn.imm, 8) else sextVal(insn.imm, 32);
                return .{
                    .op = .{ .h = .alu_ri, .d = insn.rmField(), .sz = insn.op_size, .len = insn.len, .aux = opk, .off = off, .imm = iv },
                    .ends = false,
                };
            },
            else => {},
        }
    } else if (!insn.is_vex and insn.map == .of) {
        const pp: u2 = if (insn.p_f2) 3 else if (insn.p_f3) 2 else if (insn.p_66) 1 else 0;
        switch (insn.op) {
            0x0d, 0x18, 0x1c...0x1f => {
                return .{ .op = .{ .h = .nop, .len = insn.len, .off = off }, .ends = false };
            },
            0x40...0x4f => if (!insn.isReg() and (insn.op_size == 32 or insn.op_size == 64)) {
                if (encodeMem(insn, next_raw, false)) |me| {
                    const wbits: u8 = if (insn.op_size == 64) 3 else 2;
                    return .{
                        .op = .{ .h = .cmov_rm, .d = insn.regField() | ((insn.op & 0xf) << 4), .e = me.e, .sz = insn.op_size, .len = insn.len, .aux = (wbits << 6) | me.idx_seg, .off = off, .imm = me.disp },
                        .ends = false,
                    };
                }
            } else if (insn.isReg() and (insn.op_size == 32 or insn.op_size == 64)) {
                return .{
                    .op = .{ .h = .cmov_rr, .d = insn.regField(), .e = insn.rmField(), .sz = insn.op_size, .len = insn.len, .aux = @truncate(insn.op & 0xf), .off = off },
                    .ends = false,
                };
            },
            0x80...0x8f => if (!insn.p_66 or !insn.is_compat) {
                const rel = sextVal(insn.imm, 32);
                const tgt = if (insn.is_compat) (next_raw +% rel) & 0xffff_ffff else (next_raw +% rel);
                return .{
                    .op = .{ .h = .jcc_exit, .d = @truncate(insn.op & 0xf), .len = insn.len, .off = off, .imm = tgt },
                    .ends = true,
                    .target = tgt,
                };
            },
            0x90...0x9f => if (insn.isReg()) {
                return .{
                    .op = .{ .h = .setcc_r, .d = gpr8Code(insn.rmField(), insn.has_rex), .len = insn.len, .aux = @truncate(insn.op & 0xf), .off = off },
                    .ends = false,
                };
            },
            0xaf => if (insn.isReg() and (insn.op_size == 32 or insn.op_size == 64)) {
                return .{
                    .op = .{ .h = .imul_rr, .d = insn.regField(), .e = insn.rmField(), .sz = insn.op_size, .len = insn.len, .off = off },
                    .ends = false,
                };
            },
            0xb6, 0xb7 => if (insn.op_size == 32 or insn.op_size == 64) {
                const src_bits: u8 = if (insn.op == 0xb6) 8 else 16;
                if (insn.isReg()) {
                    const e_reg = if (src_bits == 8) gpr8Code(insn.rmField(), insn.has_rex) else insn.rmField();
                    return .{
                        .op = .{ .h = .movzx_rr, .d = insn.regField(), .e = e_reg, .sz = insn.op_size, .len = insn.len, .aux = src_bits, .off = off },
                        .ends = false,
                    };
                } else if (encodeMem(insn, next_raw, false)) |me| {
                    const wbits: u8 = if (src_bits == 8) 0 else 1;
                    return .{
                        .op = .{ .h = .load_u, .d = insn.regField(), .e = me.e, .sz = insn.op_size, .len = insn.len, .aux = (wbits << 6) | me.idx_seg, .off = off, .imm = me.disp },
                        .ends = false,
                    };
                }
            },
            0xbe, 0xbf => if (insn.op_size == 32 or insn.op_size == 64) {
                const src_bits: u8 = if (insn.op == 0xbe) 8 else 16;
                if (insn.isReg()) {
                    const e_reg = if (src_bits == 8) gpr8Code(insn.rmField(), insn.has_rex) else insn.rmField();
                    return .{
                        .op = .{ .h = .movsx_rr, .d = insn.regField(), .e = e_reg, .sz = insn.op_size, .len = insn.len, .aux = src_bits, .off = off },
                        .ends = false,
                    };
                } else if (encodeMem(insn, next_raw, false)) |me| {
                    const wbits: u8 = if (src_bits == 8) 0 else 1;
                    return .{
                        .op = .{ .h = .load_s, .d = insn.regField(), .e = me.e, .sz = insn.op_size, .len = insn.len, .aux = (wbits << 6) | me.idx_seg, .off = off, .imm = me.disp },
                        .ends = false,
                    };
                }
            },
            0xb8 => if (insn.p_f3 and insn.isReg() and (insn.op_size == 32 or insn.op_size == 64) and hasFeat(isa, .popcnt)) {
                return .{
                    .op = .{ .h = .bit_r, .d = insn.regField(), .e = insn.rmField(), .sz = insn.op_size, .len = insn.len, .aux = @intFromEnum(BitKind.popcnt), .off = off },
                    .ends = false,
                };
            },
            0xbc => if (insn.p_f3 and insn.isReg() and (insn.op_size == 32 or insn.op_size == 64) and hasFeat(isa, .bmi1)) {
                return .{
                    .op = .{ .h = .bit_r, .d = insn.regField(), .e = insn.rmField(), .sz = insn.op_size, .len = insn.len, .aux = @intFromEnum(BitKind.tzcnt), .off = off },
                    .ends = false,
                };
            },
            0xbd => if (insn.p_f3 and insn.isReg() and (insn.op_size == 32 or insn.op_size == 64) and hasFeat(isa, .lzcnt)) {
                return .{
                    .op = .{ .h = .bit_r, .d = insn.regField(), .e = insn.rmField(), .sz = insn.op_size, .len = insn.len, .aux = @intFromEnum(BitKind.lzcnt), .off = off },
                    .ends = false,
                };
            },
            0xc8...0xcf => if (insn.op_size == 32 or insn.op_size == 64) {
                return .{
                    .op = .{ .h = .bit_r, .d = insn.opReg(), .e = insn.opReg(), .sz = insn.op_size, .len = insn.len, .aux = @intFromEnum(BitKind.bswap), .off = off },
                    .ends = false,
                };
            },
            0x10, 0x11, 0x28, 0x29, 0x6f, 0x7f => {
                const is_store = insn.op == 0x11 or insn.op == 0x29 or insn.op == 0x7f;
                const aligned = insn.op == 0x28 or insn.op == 0x29 or ((insn.op == 0x6f or insn.op == 0x7f) and pp == 1);
                const valid_pp = if (insn.op == 0x6f or insn.op == 0x7f) (pp == 1 or pp == 2) else (pp <= 1);
                if (insn.op <= 0x11 and pp >= 2) {
                    // movss / movsd: a register form merges lane 0; a load zeroes the rest of the xmm register.
                    const f64b: u8 = @intFromBool(pp == 3);
                    if (insn.isReg()) {
                        const d_reg = if (is_store) insn.rmField() else insn.regField();
                        const s_reg = if (is_store) insn.regField() else insn.rmField();
                        return vecOpEnc(d_reg, d_reg, s_reg, false, 0, .fp_s, 8 | (f64b << 2), insn.len, off);
                    } else if (encodeMem(insn, next_raw, false)) |me| {
                        return .{
                            .op = .{
                                .h = if (is_store) .store_v else .load_v,
                                .d = insn.regField(),
                                .e = me.e,
                                .sz = if (f64b != 0) 8 else 4,
                                .len = insn.len,
                                .aux = me.idx_seg,
                                .off = off,
                                .imm = me.disp,
                            },
                            .ends = false,
                        };
                    }
                } else if (valid_pp) {
                    if (insn.isReg()) {
                        const d_reg = if (is_store) insn.rmField() else insn.regField();
                        const s_reg = if (is_store) insn.regField() else insn.rmField();
                        return vecOpEnc(d_reg, d_reg, s_reg, false, 0, .vmov, 0, insn.len, off);
                    } else if (encodeMem(insn, next_raw, false)) |me| {
                        return .{
                            .op = .{
                                .h = if (is_store) .store_v else .load_v,
                                .d = insn.regField(),
                                .e = me.e,
                                .sz = 16,
                                .len = insn.len,
                                .aux = (@as(u8, @intFromBool(aligned)) << 7) | me.idx_seg,
                                .off = off,
                                .imm = me.disp,
                            },
                            .ends = false,
                        };
                    }
                }
            },
            0x58, 0x59, 0x5c, 0x5e => if (pp >= 2) {
                if (insn.isReg()) {
                    return fpScalarEnc(insn.regField(), insn.regField(), insn.rmField(), false, insn.op, pp, insn.len, off);
                } else if (encodeMem(insn, next_raw, false)) |me| {
                    // addss xmm, m32 and the like: a scalar load_v with sz bit 6 set, the operation in aux bits 6-7
                    return .{
                        .op = .{
                            .h = .load_v,
                            .d = insn.regField(),
                            .e = me.e,
                            .sz = 0x40 | @as(u8, if (pp == 3) 8 else 4),
                            .len = insn.len,
                            .aux = (@as(u8, @truncate(fpScalarKind(insn.op))) << 6) | me.idx_seg,
                            .off = off,
                            .imm = me.disp,
                        },
                        .ends = false,
                    };
                }
            },
            0x54, 0x55, 0x56, 0x57, 0xdb, 0xdf, 0xeb, 0xef => if (insn.isReg()) {
                if (insn.op >= 0xdb and pp != 1) {} else {
                    const vk: VecKind = switch (insn.op) {
                        0x54, 0xdb => .vand,
                        0x55, 0xdf => .vandn,
                        0x56, 0xeb => .vor,
                        else => .vxor,
                    };
                    return vecOpEnc(insn.regField(), insn.regField(), insn.rmField(), false, 0, vk, 0, insn.len, off);
                }
            },
            0xd7 => if (pp == 1 and insn.isReg()) {
                return vecOpEnc(insn.regField(), 0, insn.rmField(), false, 0, .pmovmskb, 0, insn.len, off);
            },
            0x6e => if (pp == 1 and insn.isReg()) {
                return vecOpEnc(insn.regField(), 0, insn.rmField(), false, 0, .mov_g2x, if (insn.rexW()) 64 else 32, insn.len, off);
            },
            0x7e => if (pp == 1 and insn.isReg()) {
                return vecOpEnc(insn.rmField(), 0, insn.regField(), false, 0, .mov_x2g, if (insn.rexW()) 64 else 32, insn.len, off);
            },
            0x70 => if (pp == 1 and insn.isReg()) {
                return vecOpEnc(insn.regField(), 0, insn.rmField(), false, 0, .pshufd, insn.imm & 0xff, insn.len, off);
            },
            0x71, 0x72, 0x73 => if (pp == 1 and insn.isReg()) {
                const sub: u3 = @truncate((insn.modrm >> 3) & 7);
                const vk: ?VecKind = if (insn.op == 0x71) switch (sub) {
                    2 => .psrlw_i,
                    4 => .psraw_i,
                    6 => .psllw_i,
                    else => null,
                } else if (insn.op == 0x72) switch (sub) {
                    2 => .psrld_i,
                    4 => .psrad_i,
                    6 => .pslld_i,
                    else => null,
                } else switch (sub) {
                    2 => .psrlq_i,
                    6 => .psllq_i,
                    else => null,
                };
                if (vk) |k| return vecOpEnc(insn.rmField(), insn.rmField(), insn.rmField(), false, 0, k, insn.imm & 0xff, insn.len, off);
            },
            0x64...0x66, 0x74...0x76, 0xd4, 0xd8...0xda, 0xdc...0xde, 0xe8...0xea, 0xec...0xee, 0xf8...0xfe => if (pp == 1 and insn.isReg()) {
                const vk: ?VecKind = switch (insn.op) {
                    0xfc => .paddb,
                    0xfd => .paddw,
                    0xfe => .paddd,
                    0xd4 => .paddq,
                    0xf8 => .psubb,
                    0xf9 => .psubw,
                    0xfa => .psubd,
                    0xfb => .psubq,
                    0x74 => .pcmpeqb,
                    0x75 => .pcmpeqw,
                    0x76 => .pcmpeqd,
                    0x64 => .pcmpgtb,
                    0x65 => .pcmpgtw,
                    0x66 => .pcmpgtd,
                    0xda => .pminub,
                    0xde => .pmaxub,
                    0xea => .pminsw,
                    0xee => .pmaxsw,
                    else => null,
                };
                if (vk) |k| return vecOpEnc(insn.regField(), insn.regField(), insn.rmField(), false, 0, k, 0, insn.len, off);
            },
            else => {},
        }
    } else if (!insn.is_vex and insn.map == .of38) {
        if (insn.p_66 and insn.isReg()) {
            const dst = insn.regField();
            const rm = insn.rmField();
            switch (insn.op) {
                0x00 => if (hasFeat(isa, .ssse3)) return vecOpEnc(dst, dst, rm, false, 0, .pshufb, 0, insn.len, off),
                0x29 => if (hasFeat(isa, .sse4_1)) return vecOpEnc(dst, dst, rm, false, 0, .pcmpeqq, 0, insn.len, off),
                0x37 => if (hasFeat(isa, .sse4_2)) return vecOpEnc(dst, dst, rm, false, 0, .pcmpgtq, 0, insn.len, off),
                0x38 => if (hasFeat(isa, .sse4_1)) return vecOpEnc(dst, dst, rm, false, 0, .pminsb, 0, insn.len, off),
                0x39 => if (hasFeat(isa, .sse4_1)) return vecOpEnc(dst, dst, rm, false, 0, .pminsd, 0, insn.len, off),
                0x3b => if (hasFeat(isa, .sse4_1)) return vecOpEnc(dst, dst, rm, false, 0, .pminud, 0, insn.len, off),
                0x3c => if (hasFeat(isa, .sse4_1)) return vecOpEnc(dst, dst, rm, false, 0, .pmaxsb, 0, insn.len, off),
                0x3d => if (hasFeat(isa, .sse4_1)) return vecOpEnc(dst, dst, rm, false, 0, .pmaxsd, 0, insn.len, off),
                0x3f => if (hasFeat(isa, .sse4_1)) return vecOpEnc(dst, dst, rm, false, 0, .pmaxud, 0, insn.len, off),
                0x40 => if (hasFeat(isa, .sse4_1)) return vecOpEnc(dst, dst, rm, false, 0, .pmulld, 0, insn.len, off),
                0xdb => if (hasFeat(isa, .aes)) return vecOpEnc(dst, dst, rm, false, 0, .aesimc, 0, insn.len, off),
                0xdc => if (hasFeat(isa, .aes)) return vecOpEnc(dst, dst, rm, false, 0, .aesenc, 0, insn.len, off),
                0xdd => if (hasFeat(isa, .aes)) return vecOpEnc(dst, dst, rm, false, 0, .aesenclast, 0, insn.len, off),
                0xde => if (hasFeat(isa, .aes)) return vecOpEnc(dst, dst, rm, false, 0, .aesdec, 0, insn.len, off),
                0xdf => if (hasFeat(isa, .aes)) return vecOpEnc(dst, dst, rm, false, 0, .aesdeclast, 0, insn.len, off),
                else => {},
            }
        } else if (!insn.p_66 and !insn.p_f2 and !insn.p_f3 and insn.isReg() and hasFeat(isa, .sha)) {
            const dst = insn.regField();
            const rm = insn.rmField();
            switch (insn.op) {
                0xcb => return vecOpEnc(dst, dst, rm, false, 0, .sha256rnds2, 0, insn.len, off),
                0xcc => return vecOpEnc(dst, dst, rm, false, 0, .sha256msg1, 0, insn.len, off),
                0xcd => return vecOpEnc(dst, dst, rm, false, 0, .sha256msg2, 0, insn.len, off),
                else => {},
            }
        }
    } else if (insn.is_vex) {
        if (insn.map == .of38 and insn.isReg()) {
            const sz: u8 = if (insn.rexW()) 64 else 32;
            switch (insn.op) {
                0xf2 => if (insn.vex_pp == 0 and hasFeat(isa, .bmi1)) {
                    return .{ .op = .{ .h = .bit_r, .d = insn.regField(), .e = (@as(u8, insn.vex_vvvv) << 4) | insn.rmField(), .sz = sz, .len = insn.len, .aux = @intFromEnum(BitKind.andn), .off = off }, .ends = false };
                },
                0xf3 => if (insn.vex_pp == 0 and hasFeat(isa, .bmi1)) {
                    const sub: u3 = @truncate((insn.modrm >> 3) & 7);
                    const bk: ?BitKind = switch (sub) {
                        1 => .blsr,
                        2 => .blsmsk,
                        3 => .blsi,
                        else => null,
                    };
                    if (bk) |k| {
                        return .{ .op = .{ .h = .bit_r, .d = insn.vex_vvvv, .e = insn.rmField(), .sz = sz, .len = insn.len, .aux = @intFromEnum(k), .off = off }, .ends = false };
                    }
                },
                0xf7 => if (insn.vex_pp >= 1 and insn.vex_pp <= 3 and hasFeat(isa, .bmi2)) {
                    const bk: BitKind = switch (insn.vex_pp) {
                        1 => .shlx,
                        2 => .sarx,
                        else => .shrx,
                    };
                    return .{ .op = .{ .h = .bit_r, .d = insn.regField(), .e = (@as(u8, insn.vex_vvvv) << 4) | insn.rmField(), .sz = sz, .len = insn.len, .aux = @intFromEnum(bk), .off = off }, .ends = false };
                },
                else => {},
            }
        } else if (insn.map == .of3a and insn.op == 0xf0 and insn.vex_pp == 3 and insn.isReg() and hasFeat(isa, .bmi2)) {
            const sz: u8 = if (insn.rexW()) 64 else 32;
            return .{ .op = .{ .h = .bit_r, .d = insn.regField(), .e = insn.rmField(), .sz = sz, .len = insn.len, .aux = @intFromEnum(BitKind.rorx), .off = off, .imm = insn.imm & (sz - 1) }, .ends = false };
        }
        if (hasFeat(isa, .avx)) {
            const is_256 = insn.vex_l == 1;
            const allow_256_int = !is_256 or hasFeat(isa, .avx2);
            const pp = insn.vex_pp;
            if (insn.map == .of) {
                switch (insn.op) {
                    0x77 => {
                        return vecOpEnc(0, 0, 0, true, insn.vex_l, .vzero, insn.vex_l, insn.len, off);
                    },
                    0x10, 0x11, 0x28, 0x29, 0x6f, 0x7f => {
                        const is_store = insn.op == 0x11 or insn.op == 0x29 or insn.op == 0x7f;
                        const aligned = insn.op == 0x28 or insn.op == 0x29 or ((insn.op == 0x6f or insn.op == 0x7f) and pp == 1);
                        const valid_pp = if (insn.op == 0x6f or insn.op == 0x7f) (pp == 1 or pp == 2) else (pp <= 1);
                        if (insn.op <= 0x11 and pp >= 2) {
                            // vmovss / vmovsd: register forms take the upper lanes from vvvv; a load zeroes to bit 255.
                            const f64b: u8 = @intFromBool(pp == 3);
                            if (insn.isReg()) {
                                const d_reg = if (is_store) insn.rmField() else insn.regField();
                                const s_reg = if (is_store) insn.regField() else insn.rmField();
                                return vecOpEnc(d_reg, insn.vex_vvvv, s_reg, true, 0, .fp_s, 8 | (f64b << 2), insn.len, off);
                            } else if (insn.vex_vvvv == 0) {
                                if (encodeMem(insn, next_raw, false)) |me| {
                                    return .{
                                        .op = .{
                                            .h = if (is_store) .store_v else .load_v,
                                            .d = insn.regField(),
                                            .e = me.e,
                                            .sz = (@as(u8, 1) << 7) | (if (f64b != 0) @as(u8, 8) else 4),
                                            .len = insn.len,
                                            .aux = me.idx_seg,
                                            .off = off,
                                            .imm = me.disp,
                                        },
                                        .ends = false,
                                    };
                                }
                            }
                        } else if (valid_pp) {
                            if (insn.isReg()) {
                                const d_reg = if (is_store) insn.rmField() else insn.regField();
                                const s_reg = if (is_store) insn.regField() else insn.rmField();
                                return vecOpEnc(d_reg, d_reg, s_reg, true, insn.vex_l, .vmov, 0, insn.len, off);
                            } else if (encodeMem(insn, next_raw, false)) |me| {
                                return .{
                                    .op = .{
                                        .h = if (is_store) .store_v else .load_v,
                                        .d = insn.regField(),
                                        .e = me.e,
                                        .sz = (@as(u8, 1) << 7) | (if (is_256) @as(u8, 32) else @as(u8, 16)),
                                        .len = insn.len,
                                        .aux = (@as(u8, @intFromBool(aligned)) << 7) | me.idx_seg,
                                        .off = off,
                                        .imm = me.disp,
                                    },
                                    .ends = false,
                                };
                            }
                        }
                    },
                    0x58, 0x59, 0x5c, 0x5e => if (pp >= 2 and insn.isReg()) {
                        return fpScalarEnc(insn.regField(), insn.vex_vvvv, insn.rmField(), true, insn.op, pp, insn.len, off);
                    },
                    0x54, 0x55, 0x56, 0x57, 0xdb, 0xdf, 0xeb, 0xef => if (insn.isReg()) {
                        const is_int = insn.op >= 0xdb;
                        if (!(is_int and pp != 1) and (!is_int or allow_256_int)) {
                            const vk: VecKind = switch (insn.op) {
                                0x54, 0xdb => .vand,
                                0x55, 0xdf => .vandn,
                                0x56, 0xeb => .vor,
                                else => .vxor,
                            };
                            return vecOpEnc(insn.regField(), insn.vex_vvvv, insn.rmField(), true, insn.vex_l, vk, 0, insn.len, off);
                        }
                    },
                    0xd7 => if (pp == 1 and insn.isReg() and allow_256_int) {
                        return vecOpEnc(insn.regField(), 0, insn.rmField(), true, insn.vex_l, .pmovmskb, 0, insn.len, off);
                    },
                    0x6e => if (pp == 1 and insn.isReg() and insn.vex_l == 0) {
                        return vecOpEnc(insn.regField(), 0, insn.rmField(), true, 0, .mov_g2x, if (insn.rexW()) 64 else 32, insn.len, off);
                    },
                    0x7e => if (pp == 1 and insn.isReg() and insn.vex_l == 0) {
                        return vecOpEnc(insn.rmField(), 0, insn.regField(), true, 0, .mov_x2g, if (insn.rexW()) 64 else 32, insn.len, off);
                    },
                    0x70 => if (pp == 1 and insn.isReg() and allow_256_int) {
                        return vecOpEnc(insn.regField(), 0, insn.rmField(), true, insn.vex_l, .pshufd, insn.imm & 0xff, insn.len, off);
                    },
                    0x71, 0x72, 0x73 => if (pp == 1 and insn.isReg() and allow_256_int) {
                        const sub: u3 = @truncate((insn.modrm >> 3) & 7);
                        const vk: ?VecKind = if (insn.op == 0x71) switch (sub) {
                            2 => .psrlw_i,
                            4 => .psraw_i,
                            6 => .psllw_i,
                            else => null,
                        } else if (insn.op == 0x72) switch (sub) {
                            2 => .psrld_i,
                            4 => .psrad_i,
                            6 => .pslld_i,
                            else => null,
                        } else switch (sub) {
                            2 => .psrlq_i,
                            6 => .psllq_i,
                            else => null,
                        };
                        if (vk) |k| return vecOpEnc(insn.vex_vvvv, insn.rmField(), insn.rmField(), true, insn.vex_l, k, insn.imm & 0xff, insn.len, off);
                    },
                    0x64...0x66, 0x74...0x76, 0xd4, 0xd8...0xda, 0xdc...0xde, 0xe8...0xea, 0xec...0xee, 0xf8...0xfe => if (pp == 1 and insn.isReg() and allow_256_int) {
                        const vk: ?VecKind = switch (insn.op) {
                            0xfc => .paddb,
                            0xfd => .paddw,
                            0xfe => .paddd,
                            0xd4 => .paddq,
                            0xf8 => .psubb,
                            0xf9 => .psubw,
                            0xfa => .psubd,
                            0xfb => .psubq,
                            0x74 => .pcmpeqb,
                            0x75 => .pcmpeqw,
                            0x76 => .pcmpeqd,
                            0x64 => .pcmpgtb,
                            0x65 => .pcmpgtw,
                            0x66 => .pcmpgtd,
                            0xda => .pminub,
                            0xde => .pmaxub,
                            0xea => .pminsw,
                            0xee => .pmaxsw,
                            else => null,
                        };
                        if (vk) |k| return vecOpEnc(insn.regField(), insn.vex_vvvv, insn.rmField(), true, insn.vex_l, k, 0, insn.len, off);
                    },
                    else => {},
                }
            } else if (insn.map == .of38 and insn.isReg() and pp == 1 and allow_256_int) {
                const dst = insn.regField();
                const rm = insn.rmField();
                switch (insn.op) {
                    0x00 => return vecOpEnc(dst, insn.vex_vvvv, rm, true, insn.vex_l, .pshufb, 0, insn.len, off),
                    0x18, 0x58 => return vecOpEnc(dst, 0, rm, true, insn.vex_l, .vpbroadcastd, 0, insn.len, off),
                    0x19, 0x59 => return vecOpEnc(dst, 0, rm, true, insn.vex_l, .vpbroadcastq, 0, insn.len, off),
                    0x78 => if (hasFeat(isa, .avx2)) return vecOpEnc(dst, 0, rm, true, insn.vex_l, .vpbroadcastb, 0, insn.len, off),
                    0x79 => if (hasFeat(isa, .avx2)) return vecOpEnc(dst, 0, rm, true, insn.vex_l, .vpbroadcastw, 0, insn.len, off),
                    0x29 => return vecOpEnc(dst, insn.vex_vvvv, rm, true, insn.vex_l, .pcmpeqq, 0, insn.len, off),
                    0x37 => return vecOpEnc(dst, insn.vex_vvvv, rm, true, insn.vex_l, .pcmpgtq, 0, insn.len, off),
                    0x38 => return vecOpEnc(dst, insn.vex_vvvv, rm, true, insn.vex_l, .pminsb, 0, insn.len, off),
                    0x39 => return vecOpEnc(dst, insn.vex_vvvv, rm, true, insn.vex_l, .pminsd, 0, insn.len, off),
                    0x3b => return vecOpEnc(dst, insn.vex_vvvv, rm, true, insn.vex_l, .pminud, 0, insn.len, off),
                    0x3c => return vecOpEnc(dst, insn.vex_vvvv, rm, true, insn.vex_l, .pmaxsb, 0, insn.len, off),
                    0x3d => return vecOpEnc(dst, insn.vex_vvvv, rm, true, insn.vex_l, .pmaxsd, 0, insn.len, off),
                    0x3f => return vecOpEnc(dst, insn.vex_vvvv, rm, true, insn.vex_l, .pmaxud, 0, insn.len, off),
                    0x40 => return vecOpEnc(dst, insn.vex_vvvv, rm, true, insn.vex_l, .pmulld, 0, insn.len, off),
                    0xdb => if (hasFeat(isa, .aes) and insn.vex_l == 0) return vecOpEnc(dst, 0, rm, true, 0, .aesimc, 0, insn.len, off),
                    0xdc => if (hasFeat(isa, .aes) and insn.vex_l == 0) return vecOpEnc(dst, insn.vex_vvvv, rm, true, 0, .aesenc, 0, insn.len, off),
                    0xdd => if (hasFeat(isa, .aes) and insn.vex_l == 0) return vecOpEnc(dst, insn.vex_vvvv, rm, true, 0, .aesenclast, 0, insn.len, off),
                    0xde => if (hasFeat(isa, .aes) and insn.vex_l == 0) return vecOpEnc(dst, insn.vex_vvvv, rm, true, 0, .aesdec, 0, insn.len, off),
                    0xdf => if (hasFeat(isa, .aes) and insn.vex_l == 0) return vecOpEnc(dst, insn.vex_vvvv, rm, true, 0, .aesdeclast, 0, insn.len, off),
                    else => {},
                }
            }
        }
    }

    const ends = isEndingInsn(insn);
    return .{
        .op = .{
            .h = .generic,
            .sz = if (insn.is_compat) 1 else 0,
            .len = insn.len,
            .off = off,
            .imm = raw_off,
        },
        .ends = ends,
    };
}

fn isEndingInsn(insn: d.Insn) bool {
    if (insn.is_vex) return false;
    return switch (insn.map) {
        .one => switch (insn.op) {
            0x70...0x7f, 0xc2, 0xc3, 0xca, 0xcb, 0xcc, 0xcd, 0xce, 0xcf, 0xe0...0xe3, 0xe8, 0xe9, 0xeb, 0xf4 => true,
            0xff => blk: {
                const sub = (insn.modrm >> 3) & 7;
                break :blk sub >= 2 and sub <= 5;
            },
            else => false,
        },
        .of => switch (insn.op) {
            0x05, 0x0b, 0x34, 0x80...0x8f, 0xb9, 0xff => true,
            else => false,
        },
        else => false,
    };
}
