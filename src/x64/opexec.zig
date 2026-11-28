const std = @import("std");
const c = @import("state.zig");
const d = @import("decode.zig");
const alu = @import("alu.zig");
const ops = @import("ops.zig");
const tier = @import("tier.zig");
const kwemu = @import("../emu/kwemu.zig");
const Op = ops.Op;
const Cpu = kwemu.Cpu;
const Regs = c.Regs;

pub const Next = enum { done, side, fault, trap, cross };

pub const Result = struct {
    next: Next,
    op: [*]const Op,
    left: u64,
};

const RawReader = struct {
    ptr: [*]const u8,
    pos: usize = 0,
    len: usize,

    pub inline fn next(self: *RawReader) d.DecodeError!u8 {
        if (self.pos >= self.len) return error.TooLong;
        const b = self.ptr[self.pos];
        self.pos += 1;
        return b;
    }

    pub inline fn peek(self: *RawReader) d.DecodeError!u8 {
        if (self.pos >= self.len) return error.TooLong;
        return self.ptr[self.pos];
    }
};

pub fn runOps(
    first_op: [*]const Op,
    raw_base: [*]const u8,
    r: *Regs,
    cpu: *Cpu,
    block_pc: u64,
    vpage: u64,
    ninsn: u16,
    cap_in: u64,
) Result {
    var o = first_op;
    var cap = cap_in;
    const is_compat = r.is_compat != 0;
    const h = &cpu.priv.hart;
    const s: c.St = .{ .r = r, .h = h, .m = cpu };
    const block_key = block_pc | (@as(u64, @intFromBool(is_compat)) << 63);

    while (true) {
        switch (o[0].h) {
            .nop => {},
            .mov_rr => {
                if (o[0].sz == 32) {
                    r.gpr[o[0].d] = r.gpr[o[0].e] & 0xffff_ffff;
                } else {
                    r.gpr[o[0].d] = r.gpr[o[0].e];
                }
            },
            .mov_ri => {
                if (o[0].sz == 32) {
                    r.gpr[o[0].d] = o[0].imm & 0xffff_ffff;
                } else {
                    r.gpr[o[0].d] = o[0].imm;
                }
            },
            .alu_rr => {
                const dst = r.gpr[o[0].d];
                const src = r.gpr[o[0].e];
                const res = alu.aluOp(r, @truncate(o[0].aux), dst, src, o[0].sz);
                if (res.write) {
                    r.gpr[o[0].d] = if (o[0].sz == 32) (res.val & 0xffff_ffff) else res.val;
                }
            },
            .alu_ri => {
                const dst = r.gpr[o[0].d];
                const res = alu.aluOp(r, @truncate(o[0].aux), dst, o[0].imm, o[0].sz);
                if (res.write) {
                    r.gpr[o[0].d] = if (o[0].sz == 32) (res.val & 0xffff_ffff) else res.val;
                }
            },
            .push_r => {
                const step: u64 = o[0].sz >> 3;
                const new_sp = c.maskVa(r, r.gpr[c.RSP] -% step);
                if (o[0].sz == 32) {
                    c.writeMem(s, u32, new_sp, @truncate(r.gpr[o[0].d])) catch return .{ .next = .fault, .op = o, .left = cap };
                    r.gpr[c.RSP] = new_sp & 0xffff_ffff;
                } else {
                    c.writeMem(s, u64, new_sp, r.gpr[o[0].d]) catch return .{ .next = .fault, .op = o, .left = cap };
                    r.gpr[c.RSP] = new_sp;
                }
                if (cpu.priv.smc != 0) {
                    r.rip = vpage + o[0].off + o[0].len;
                    return .{ .next = .side, .op = o, .left = cap };
                }
            },
            .pop_r => {
                const step: u64 = o[0].sz >> 3;
                const sp = c.maskVa(r, r.gpr[c.RSP]);
                if (o[0].sz == 32) {
                    const v = c.readMem(s, u32, sp) catch return .{ .next = .fault, .op = o, .left = cap };
                    r.gpr[c.RSP] = (sp +% step) & 0xffff_ffff;
                    r.gpr[o[0].d] = v;
                } else {
                    const v = c.readMem(s, u64, sp) catch return .{ .next = .fault, .op = o, .left = cap };
                    r.gpr[c.RSP] = sp +% step;
                    r.gpr[o[0].d] = v;
                }
            },
            .jcc_exit => {
                if (c.evalCc(r.rflags, @truncate(o[0].d))) {
                    const tgt = o[0].imm;
                    const tgt_key = tgt | (@as(u64, @intFromBool(is_compat)) << 63);
                    if (tgt_key == block_key and cap >= ninsn and tier.quiet(cpu)) {
                        cap -= ninsn;
                        o = first_op;
                        continue;
                    }
                    r.rip = tgt;
                    return .{ .next = .done, .op = o, .left = cap };
                }
                r.rip = vpage + o[0].off + o[0].len;
                return .{ .next = .done, .op = o, .left = cap };
            },
            .jcc_side => {
                if (c.evalCc(r.rflags, @truncate(o[0].d))) {
                    r.rip = o[0].imm;
                    return .{ .next = .side, .op = o, .left = cap };
                }
            },
            .jmp_f => {
                const tgt = o[0].imm;
                const tgt_key = tgt | (@as(u64, @intFromBool(is_compat)) << 63);
                if (tgt_key == block_key and cap >= ninsn and tier.quiet(cpu)) {
                    cap -= ninsn;
                    o = first_op;
                    continue;
                }
                r.rip = tgt;
                return .{ .next = .done, .op = o, .left = cap };
            },
            .call_f => {
                const step: u64 = o[0].sz >> 3;
                const ret_pc = c.maskVa(r, vpage + o[0].off + o[0].len);
                const new_sp = c.maskVa(r, r.gpr[c.RSP] -% step);
                if (o[0].sz == 32) {
                    c.writeMem(s, u32, new_sp, @truncate(ret_pc)) catch return .{ .next = .fault, .op = o, .left = cap };
                    r.gpr[c.RSP] = new_sp & 0xffff_ffff;
                } else {
                    c.writeMem(s, u64, new_sp, ret_pc) catch return .{ .next = .fault, .op = o, .left = cap };
                    r.gpr[c.RSP] = new_sp;
                }
                if (cpu.priv.smc != 0) {
                    r.rip = o[0].imm;
                    return .{ .next = .side, .op = o, .left = cap };
                }
                const tgt = o[0].imm;
                const tgt_key = tgt | (@as(u64, @intFromBool(is_compat)) << 63);
                if (tgt_key == block_key and cap >= ninsn and tier.quiet(cpu)) {
                    cap -= ninsn;
                    o = first_op;
                    continue;
                }
                r.rip = tgt;
                return .{ .next = .done, .op = o, .left = cap };
            },
            .ret_op => {
                const step: u64 = o[0].sz >> 3;
                const sp = c.maskVa(r, r.gpr[c.RSP]);
                if (o[0].sz == 32) {
                    const tgt = c.readMem(s, u32, sp) catch return .{ .next = .fault, .op = o, .left = cap };
                    r.gpr[c.RSP] = (sp +% step) & 0xffff_ffff;
                    r.rip = tgt;
                } else {
                    const tgt = c.readMem(s, u64, sp) catch return .{ .next = .fault, .op = o, .left = cap };
                    r.gpr[c.RSP] = sp +% step;
                    r.rip = tgt;
                }
                return .{ .next = .done, .op = o, .left = cap };
            },
            .generic => {
                const cur_va = vpage + o[0].off;
                const next_va = c.maskVa(r, cur_va +% o[0].len);
                var rr: RawReader = .{ .ptr = raw_base + @as(usize, @intCast(o[0].imm)), .len = o[0].len };
                const insn = d.decode(&rr, is_compat) catch {
                    _ = c.ill(s, 0);
                    return .{ .next = .trap, .op = o, .left = cap };
                };
                const ex = d.execInsn(s, insn, next_va) catch return .{ .next = .fault, .op = o, .left = cap };
                switch (ex) {
                    .next => {
                        if (cpu.priv.smc != 0) {
                            r.rip = next_va;
                            return .{ .next = .side, .op = o, .left = cap };
                        }
                    },
                    .jump => return .{ .next = .side, .op = o, .left = cap },
                    .trap => return .{ .next = .trap, .op = o, .left = cap },
                }
            },
            .step_cross => {
                return .{ .next = .cross, .op = o, .left = cap };
            },
            .trap_ill => {
                _ = c.ill(s, o[0].imm);
                return .{ .next = .trap, .op = o, .left = cap };
            },
            .goto => {
                const tgt = o[0].imm;
                const tgt_key = tgt | (@as(u64, @intFromBool(is_compat)) << 63);
                if (tgt_key == block_key and cap >= ninsn and tier.quiet(cpu)) {
                    cap -= ninsn;
                    o = first_op;
                    continue;
                }
                r.rip = tgt;
                return .{ .next = .done, .op = o, .left = cap };
            },
        }
        o += 1;
    }
}
