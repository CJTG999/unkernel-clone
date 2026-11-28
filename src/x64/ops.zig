const std = @import("std");
const c = @import("state.zig");
const d = @import("decode.zig");

pub const H = enum(u8) {
    nop = 0,
    mov_rr,
    mov_ri,
    alu_rr,
    alu_ri,
    push_r,
    pop_r,
    jcc_exit,
    jcc_side,
    jmp_f,
    call_f,
    ret_op,
    generic,
    step_cross,
    trap_ill,
    goto,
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

pub fn decode(insn: d.Insn, pc: u64, off: u16, raw_off: u16) Dec {
    const next_pc = c.maskVa(&.{ .is_compat = @intFromBool(insn.is_compat) }, pc +% insn.len);
    _ = next_pc;
    const next_raw = if (insn.is_compat) (pc +% insn.len) & 0xffff_ffff else (pc +% insn.len);

    if (!insn.is_vex and insn.map == .one) {
        switch (insn.op) {
            0x90 => {
                if (insn.opReg() == 0) {
                    return .{ .op = .{ .h = .nop, .len = insn.len, .off = off }, .ends = false };
                }
            },
            0x50...0x57 => if (!insn.p_66) {
                return .{ .op = .{ .h = .push_r, .d = insn.opReg(), .sz = if (insn.is_compat) 32 else 64, .len = insn.len, .off = off }, .ends = false };
            },
            0x58...0x5f => if (!insn.p_66) {
                return .{ .op = .{ .h = .pop_r, .d = insn.opReg(), .sz = if (insn.is_compat) 32 else 64, .len = insn.len, .off = off }, .ends = false };
            },
            0x70...0x7f => {
                const rel: u64 = @bitCast(@as(i64, @as(i8, @bitCast(@as(u8, @truncate(insn.imm))))));
                const tgt = if (insn.is_compat) (next_raw +% rel) & 0xffff_ffff else (next_raw +% rel);
                return .{
                    .op = .{ .h = .jcc_exit, .d = @truncate(insn.op & 0xf), .len = insn.len, .off = off, .imm = tgt },
                    .ends = true,
                    .target = tgt,
                };
            },
            0xe9, 0xeb => if (!insn.p_66) {
                const rel: u64 = if (insn.op == 0xeb)
                    @bitCast(@as(i64, @as(i8, @bitCast(@as(u8, @truncate(insn.imm))))))
                else
                    @bitCast(@as(i64, @as(i32, @bitCast(@as(u32, @truncate(insn.imm))))));
                const tgt = if (insn.is_compat) (next_raw +% rel) & 0xffff_ffff else (next_raw +% rel);
                return .{
                    .op = .{ .h = .jmp_f, .len = insn.len, .off = off, .imm = tgt },
                    .ends = true,
                    .target = tgt,
                };
            },
            0xe8 => if (!insn.p_66) {
                const rel: u64 = @bitCast(@as(i64, @as(i32, @bitCast(@as(u32, @truncate(insn.imm))))));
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
            0x89, 0x8b => if (insn.isReg() and (insn.op_size == 32 or insn.op_size == 64)) {
                const dst_r = if (insn.op == 0x89) insn.rmField() else insn.regField();
                const src_r = if (insn.op == 0x89) insn.regField() else insn.rmField();
                return .{
                    .op = .{ .h = .mov_rr, .d = dst_r, .e = src_r, .sz = insn.op_size, .len = insn.len, .off = off },
                    .ends = false,
                };
            },
            0xb8...0xbf => if (insn.op_size == 32 or insn.op_size == 64) {
                return .{
                    .op = .{ .h = .mov_ri, .d = insn.opReg(), .sz = insn.op_size, .len = insn.len, .off = off, .imm = insn.imm },
                    .ends = false,
                };
            },
            0x01, 0x03, 0x09, 0x0b, 0x21, 0x23, 0x29, 0x2b, 0x31, 0x33, 0x39, 0x3b => if (insn.isReg() and (insn.op_size == 32 or insn.op_size == 64)) {
                const opk: u8 = @truncate((insn.op >> 3) & 7);
                const to_reg = (insn.op & 2) != 0;
                const dst_r = if (to_reg) insn.regField() else insn.rmField();
                const src_r = if (to_reg) insn.rmField() else insn.regField();
                return .{
                    .op = .{ .h = .alu_rr, .d = dst_r, .e = src_r, .sz = insn.op_size, .len = insn.len, .aux = opk, .off = off },
                    .ends = false,
                };
            },
            0x81, 0x83 => if (insn.isReg() and (insn.op_size == 32 or insn.op_size == 64)) {
                const opk: u8 = @truncate((insn.modrm >> 3) & 7);
                const iv: u64 = if (insn.op == 0x83)
                    @bitCast(@as(i64, @as(i8, @bitCast(@as(u8, @truncate(insn.imm))))))
                else
                    @bitCast(@as(i64, @as(i32, @bitCast(@as(u32, @truncate(insn.imm))))));
                return .{
                    .op = .{ .h = .alu_ri, .d = insn.rmField(), .sz = insn.op_size, .len = insn.len, .aux = opk, .off = off, .imm = iv },
                    .ends = false,
                };
            },
            else => {},
        }
    } else if (!insn.is_vex and insn.map == .of) {
        switch (insn.op) {
            0x80...0x8f => if (!insn.p_66) {
                const rel: u64 = @bitCast(@as(i64, @as(i32, @bitCast(@as(u32, @truncate(insn.imm))))));
                const tgt = if (insn.is_compat) (next_raw +% rel) & 0xffff_ffff else (next_raw +% rel);
                return .{
                    .op = .{ .h = .jcc_exit, .d = @truncate(insn.op & 0xf), .len = insn.len, .off = off, .imm = tgt },
                    .ends = true,
                    .target = tgt,
                };
            },
            0x1f => {
                return .{ .op = .{ .h = .nop, .len = insn.len, .off = off }, .ends = false };
            },
            else => {},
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
            0x70...0x7f, 0xc2, 0xc3, 0xcc, 0xcd, 0xe0...0xe3, 0xe8, 0xe9, 0xeb => true,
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
