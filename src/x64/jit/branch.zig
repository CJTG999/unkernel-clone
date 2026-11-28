const std = @import("std");
const ops = @import("../ops.zig");
const state = @import("../state.zig");
const kwemu = @import("../../emu/kwemu.zig");
const jc = @import("../../emu/jitcore.zig");
const jit = @import("emit.zig");
const cm = @import("common.zig");
const alu = @import("alu.zig");
const Op = ops.Op;
const H = ops.H;
const Use = jit.Use;
const Emit = jit.Emit;
const At = jit.At;
const Block = kwemu.Block;
const Region = jc.Region;
const W = jc.W;

pub const kinds = [_]H{
    .jcc_exit,
    .jcc_side,
    .jmp_f,
    .call_f,
    .ret_op,
    .jmp_r,
    .call_r,
    .goto,
};

pub const Ext = struct {};

pub fn supported(o: Op) bool {
    return switch (o.h) {
        .jcc_exit, .jcc_side, .jmp_f, .call_f, .ret_op, .jmp_r, .call_r, .goto => true,
        else => false,
    };
}

pub fn usage(o: Op) Use {
    return switch (o.h) {
        .jcc_exit, .jcc_side => .{ .flags_read = true },
        .jmp_f, .goto => .{},
        .call_f => .{ .read = cm.xbit(state.RSP), .write = cm.xbit(state.RSP) },
        .ret_op => .{ .read = cm.xbit(state.RSP), .write = cm.xbit(state.RSP) },
        .jmp_r => .{ .read = cm.xbit(o.d) },
        .call_r => .{ .read = cm.xbit(o.d) | cm.xbit(state.RSP), .write = cm.xbit(state.RSP) },
        else => unreachable,
    };
}

pub inline fn isCompatBlock(b: *const Block) bool {
    return (b.pc >> 32) == 0x8000_0000;
}

pub inline fn keyOf(b: *const Block, va: u64) u64 {
    if (isCompatBlock(b)) return (va & 0xffff_ffff) | (@as(u64, 1) << 63);
    return va;
}

pub inline fn stripKey(pc: u64) u64 {
    if ((pc >> 32) == 0x8000_0000) return pc & 0xffff_ffff;
    return pc;
}

pub fn emit(e: *Emit, o: Op, at: At) void {
    switch (o.h) {
        .jcc_side => {
            alu.cond(e, @truncate(o.d));
            e.open(W.@"if", W.void_t);
            const tgt_key = keyOf(at.b, o.imm);
            if (e.rg) |rg| {
                e.regionSide(rg, tgt_key, at.k, at.b);
            } else {
                e.exit(tgt_key, jc.code_side + at.k);
                e.brExit();
            }
            e.close();
        },
        .jcc_exit => {
            const tgt_key = keyOf(at.b, o.imm);
            const fall_key = keyOf(at.b, stripKey(at.b.end_pc));
            if (at.self_loop) {
                alu.cond(e, @truncate(o.d));
                e.open(W.@"if", W.void_t);
                e.backEdge(at.b);
                e.close();
                e.exit(fall_key, jc.code_done);
            } else {
                jit.sync(e);
                e.k64(tgt_key);
                e.k64(fall_key);
                alu.cond(e, @truncate(o.d));
                e.op(W.select);
                e.set(cm.l_npc);
                e.k64(jc.code_done);
                e.set(cm.l_code);
            }
        },
        .jmp_f, .goto => {
            const tgt_key = keyOf(at.b, o.imm);
            if (at.self_loop) e.backEdge(at.b) else e.exit(tgt_key, jc.code_done);
        },
        .call_f => {
            const step: u64 = o.sz >> 3;
            const ret_va = stripKey(at.b.end_pc);
            e.get(cm.localGpr(state.RSP));
            e.k64(step);
            e.op(W.i64_sub);
            if (e.x.is_compat) {
                e.k64(0xffff_ffff);
                e.op(W.i64_and);
            }
            e.set(cm.l_va);
            e.tlbCheck(at.k, at.pc, jc.tlb_w_off, step);
            e.k64(ret_va);
            if (o.sz == 32) e.mem(W.i64_store32, 0, 0) else e.mem(W.i64_store, 0, 0);
            e.get(cm.l_va);
            e.set(cm.localGpr(state.RSP));

            const tgt_key = keyOf(at.b, o.imm);
            if (at.self_loop) e.backEdge(at.b) else e.exit(tgt_key, jc.code_done);
        },
        .ret_op => {
            const step: u64 = o.sz >> 3;
            jit.sync(e);
            e.get(cm.localGpr(state.RSP));
            if (e.x.is_compat) {
                e.k64(0xffff_ffff);
                e.op(W.i64_and);
            }
            e.set(cm.l_va);
            e.tlbCheck(at.k, at.pc, jc.tlb_r_off, step);
            if (o.sz == 32) e.mem(W.i64_load32_u, 0, 0) else e.mem(W.i64_load, 0, 0);
            if (isCompatBlock(at.b)) {
                e.k64(@as(u64, 1) << 63);
                e.op(W.i64_or);
            }
            e.set(cm.l_npc);
            e.get(cm.l_va);
            e.k64(step);
            e.op(W.i64_add);
            if (e.x.is_compat) {
                e.k64(0xffff_ffff);
                e.op(W.i64_and);
            }
            e.set(cm.localGpr(state.RSP));
            e.k64(jc.code_done);
            e.set(cm.l_code);
        },
        .jmp_r => {
            jit.sync(e);
            e.get(cm.localGpr(o.d));
            if (isCompatBlock(at.b)) {
                e.k64(0xffff_ffff);
                e.op(W.i64_and);
                e.k64(@as(u64, 1) << 63);
                e.op(W.i64_or);
            }
            e.set(cm.l_npc);
            e.k64(jc.code_done);
            e.set(cm.l_code);
        },
        .call_r => {
            const step: u64 = o.sz >> 3;
            const ret_va = stripKey(at.b.end_pc);
            e.get(cm.localGpr(o.d));
            if (isCompatBlock(at.b)) {
                e.k64(0xffff_ffff);
                e.op(W.i64_and);
                e.k64(@as(u64, 1) << 63);
                e.op(W.i64_or);
            }
            e.set(cm.l_t);

            e.get(cm.localGpr(state.RSP));
            e.k64(step);
            e.op(W.i64_sub);
            if (e.x.is_compat) {
                e.k64(0xffff_ffff);
                e.op(W.i64_and);
            }
            e.set(cm.l_va);
            e.tlbCheck(at.k, at.pc, jc.tlb_w_off, step);
            e.k64(ret_va);
            if (o.sz == 32) e.mem(W.i64_store32, 0, 0) else e.mem(W.i64_store, 0, 0);

            e.get(cm.l_va);
            e.set(cm.localGpr(state.RSP));

            jit.sync(e);
            e.get(cm.l_t);
            e.set(cm.l_npc);
            e.k64(jc.code_done);
            e.set(cm.l_code);
        },
        else => unreachable,
    }
}

pub fn beginMember(e: *Emit, o: []const Op) void {
    _ = .{ e, o };
}

pub fn sync(e: *Emit) void {
    _ = e;
}

pub fn selfLoop(last: Op, b: *const Block) bool {
    return switch (last.h) {
        .jcc_exit, .jmp_f, .call_f, .goto => keyOf(b, last.imm) == b.pc,
        else => false,
    };
}

pub fn targets(o: Op, b: *const Block) [2]?u64 {
    return switch (o.h) {
        .jcc_side, .jmp_f, .goto => .{ keyOf(b, o.imm), null },
        .jcc_exit => .{ keyOf(b, o.imm), keyOf(b, stripKey(b.end_pc)) },
        .call_f => .{ keyOf(b, o.imm), keyOf(b, stripKey(b.end_pc)) },
        .call_r => .{ keyOf(b, stripKey(b.end_pc)), null },
        else => .{ null, null },
    };
}

pub fn memberTail(e: *Emit, rg: *Region, b: *const Block, last: Op) void {
    switch (last.h) {
        .jmp_f, .call_f, .goto => if (rg.memberAt(keyOf(b, last.imm))) |t| e.toMember(rg, t),
        .jcc_exit => {
            for ([_]u64{ keyOf(b, last.imm), keyOf(b, stripKey(b.end_pc)) }) |pt| {
                if (rg.memberAt(pt)) |t| e.targetIf(rg, t);
            }
        },
        .ret_op, .jmp_r, .call_r => for (0..rg.n) |t| e.targetIf(rg, t),
        else => {},
    }
}

pub fn indirect(last: Op) bool {
    return last.h == .ret_op or last.h == .jmp_r or last.h == .call_r;
}
