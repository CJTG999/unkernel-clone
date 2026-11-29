const std = @import("std");
const c = @import("state.zig");
const d = @import("decode.zig");
const alu = @import("alu.zig");
const sse_avx = @import("sse_avx.zig");
const x87 = @import("x87.zig");
const core = @import("../cpu/core.zig");

var pair_lock: u32 align(64) = 0;

pub inline fn lockPair() void {
    if (!c.smp) return;
    while (@cmpxchgWeak(u32, &pair_lock, 0, 1, .acquire, .monotonic) != null) {}
}

pub inline fn unlockPair() void {
    if (!c.smp) return;
    @atomicStore(u32, &pair_lock, 0, .release);
}

inline fn stackSize(insn: d.Insn) u8 {
    if (insn.p_66) return 16;
    return if (insn.is_compat) 32 else 64;
}

inline fn pushVal(s: c.St, sz: u8, val: u64) c.Error!void {
    const step: u64 = sz >> 3;
    const sp_sz: u8 = if (s.r.is_compat != 0) 32 else 64;
    const new_sp = c.maskVa(s.r, s.r.gpr[c.RSP] -% step);
    switch (sz) {
        16 => try c.writeMem(s, u16, new_sp, @truncate(val)),
        32 => try c.writeMem(s, u32, new_sp, @truncate(val)),
        else => try c.writeMem(s, u64, new_sp, val),
    }
    c.setGpr(s.r, c.RSP, sp_sz, false, new_sp);
}

inline fn popVal(s: c.St, sz: u8) c.Error!u64 {
    const step: u64 = sz >> 3;
    const sp_sz: u8 = if (s.r.is_compat != 0) 32 else 64;
    const sp = c.maskVa(s.r, s.r.gpr[c.RSP]);
    const val: u64 = switch (sz) {
        16 => try c.readMem(s, u16, sp),
        32 => try c.readMem(s, u32, sp),
        else => try c.readMem(s, u64, sp),
    };
    c.setGpr(s.r, c.RSP, sp_sz, false, c.maskVa(s.r, sp +% step));
    return val;
}

pub fn execPushPopReg(s: c.St, insn: d.Insn) c.Error!c.Exit {
    const sz = stackSize(insn);
    const reg = insn.opReg();
    if (insn.op < 0x58) {
        try pushVal(s, sz, c.getGpr(s.r, reg, sz, insn.has_rex));
    } else {
        const v = try popVal(s, sz);
        c.setGpr(s.r, reg, sz, insn.has_rex, v);
    }
    return .next;
}

pub fn execPushImm(s: c.St, insn: d.Insn) c.Error!c.Exit {
    const sz = stackSize(insn);
    const v = if (insn.op == 0x6a)
        @as(u64, @bitCast(@as(i64, @as(i8, @bitCast(@as(u8, @truncate(insn.imm)))))))
    else if (sz == 16)
        insn.imm & 0xffff
    else
        @as(u64, @bitCast(@as(i64, @as(i32, @bitCast(@as(u32, @truncate(insn.imm)))))));
    try pushVal(s, sz, v);
    return .next;
}

pub fn execPopRm(s: c.St, insn: d.Insn, next_rip: u64) c.Error!c.Exit {
    if (((insn.modrm >> 3) & 7) != 0) return c.ill(s, insn.rawWord());
    const sz = stackSize(insn);
    const step: u64 = sz >> 3;
    const sp = c.maskVa(s.r, s.r.gpr[c.RSP]);
    const v: u64 = switch (sz) {
        16 => try c.readMem(s, u16, sp),
        32 => try c.readMem(s, u32, sp),
        else => try c.readMem(s, u64, sp),
    };
    const sp_sz: u8 = if (s.r.is_compat != 0) 32 else 64;
    const saved_sp = s.r.gpr[c.RSP];
    c.setGpr(s.r, c.RSP, sp_sz, false, c.maskVa(s.r, sp +% step));
    alu.writeRm(s, insn, next_rip, sz, v) catch |e| {
        s.r.gpr[c.RSP] = saved_sp;
        return e;
    };
    return .next;
}

pub fn execFlagsStack(s: c.St, insn: d.Insn) c.Error!c.Exit {
    const sz = stackSize(insn);
    if (insn.op == 0x9c) {
        try pushVal(s, sz, (s.r.rflags & 0x0025_7fd5) | 0x2);
    } else {
        const v = try popVal(s, sz);
        const mask: u64 = if (sz == 16) 0x0fd5 else 0x0025_0fd5;
        s.r.rflags = (s.r.rflags & ~mask) | (v & mask) | 0x202;
    }
    return .next;
}

pub fn execPushPopSeg(s: c.St, insn: d.Insn) c.Error!c.Exit {
    const sz = stackSize(insn);
    const is_gs = insn.op >= 0xa8;
    const is_pop = (insn.op & 1) != 0;
    if (is_pop) {
        const v: u16 = @truncate(try popVal(s, sz));
        if (is_gs) s.r.gs = v else s.r.fs = v;
    } else {
        try pushVal(s, sz, if (is_gs) s.r.gs else s.r.fs);
    }
    return .next;
}

pub fn execMovSeg(s: c.St, insn: d.Insn, next_rip: u64) c.Error!c.Exit {
    const seg_idx: u3 = @truncate((insn.modrm >> 3) & 7);
    if (seg_idx >= 6) return c.ill(s, insn.rawWord());
    if (insn.op == 0x8c) {
        const v: u64 = switch (seg_idx) {
            0 => s.r.es,
            1 => s.r.cs,
            2 => s.r.ss,
            3 => s.r.ds,
            4 => s.r.fs,
            5 => s.r.gs,
            else => 0,
        };
        if (insn.isReg()) {
            c.setGpr(s.r, insn.rmField(), insn.op_size, insn.has_rex, v);
        } else {
            try alu.writeRm(s, insn, next_rip, 16, v);
        }
    } else {
        if (seg_idx == 1) return c.ill(s, insn.rawWord());
        const v: u16 = @truncate(try alu.readRm(s, insn, next_rip, 16));
        switch (seg_idx) {
            0 => s.r.es = v,
            2 => s.r.ss = v,
            3 => s.r.ds = v,
            4 => s.r.fs = v,
            5 => s.r.gs = v,
            else => {},
        }
    }
    return .next;
}

pub fn execLesLds(s: c.St, insn: d.Insn, next_rip: u64) c.Error!c.Exit {
    if (!insn.is_compat or insn.isReg()) return c.ill(s, insn.rawWord());
    const va = try d.effectiveAddress(s, insn, next_rip);
    const sz = insn.op_size;
    const off: u64 = if (sz == 16) try c.readMem(s, u16, va) else try c.readMem(s, u32, va);
    const sel: u16 = try c.readMem(s, u16, va +% (sz >> 3));
    c.setGpr(s.r, insn.regField(), sz, false, off);
    if (insn.op == 0xc4) s.r.es = sel else s.r.ds = sel;
    return .next;
}

pub fn execLssLfsLgs(s: c.St, insn: d.Insn, next_rip: u64) c.Error!c.Exit {
    if (insn.isReg()) return c.ill(s, insn.rawWord());
    const va = try d.effectiveAddress(s, insn, next_rip);
    const sz = insn.op_size;
    const off: u64 = switch (sz) {
        16 => try c.readMem(s, u16, va),
        32 => try c.readMem(s, u32, va),
        else => try c.readMem(s, u64, va),
    };
    const sel: u16 = try c.readMem(s, u16, va +% (sz >> 3));
    c.setGpr(s.r, insn.regField(), sz, insn.has_rex, off);
    switch (insn.op) {
        0xb2 => s.r.ss = sel,
        0xb4 => s.r.fs = sel,
        0xb5 => s.r.gs = sel,
        else => unreachable,
    }
    return .next;
}

pub fn execJcc(s: c.St, insn: d.Insn, next_rip: u64) c.Exit {
    const cc: u4 = @truncate(insn.op & 0xf);
    if (!c.evalCc(s.r.rflags, cc)) return .next;
    const rel: u64 = if (insn.map == .one)
        @bitCast(@as(i64, @as(i8, @bitCast(@as(u8, @truncate(insn.imm))))))
    else if (insn.op_size == 16)
        @bitCast(@as(i64, @as(i16, @bitCast(@as(u16, @truncate(insn.imm))))))
    else
        @bitCast(@as(i64, @as(i32, @bitCast(@as(u32, @truncate(insn.imm))))));
    s.r.rip = c.maskVa(s.r, next_rip +% rel);
    return .jump;
}

pub fn execLoopJcxz(s: c.St, insn: d.Insn, next_rip: u64) c.Exit {
    const cnt = c.getAddrReg(s.r, c.RCX, insn.addr_size);
    const rel: u64 = @bitCast(@as(i64, @as(i8, @bitCast(@as(u8, @truncate(insn.imm))))));
    if (insn.op == 0xe3) {
        if (cnt != 0) return .next;
        s.r.rip = c.maskVa(s.r, next_rip +% rel);
        return .jump;
    }
    const next_cnt = cnt -% 1;
    c.setAddrReg(s.r, c.RCX, insn.addr_size, next_cnt);
    const take = switch (insn.op) {
        0xe0 => next_cnt != 0 and (s.r.rflags & c.ZF) == 0,
        0xe1 => next_cnt != 0 and (s.r.rflags & c.ZF) != 0,
        else => next_cnt != 0,
    };
    if (!take) return .next;
    s.r.rip = c.maskVa(s.r, next_rip +% rel);
    return .jump;
}

pub fn execBranchRel(s: c.St, insn: d.Insn, next_rip: u64) c.Error!c.Exit {
    const rel: u64 = if (insn.op == 0xeb)
        @bitCast(@as(i64, @as(i8, @bitCast(@as(u8, @truncate(insn.imm))))))
    else if (insn.op_size == 16)
        @bitCast(@as(i64, @as(i16, @bitCast(@as(u16, @truncate(insn.imm))))))
    else
        @bitCast(@as(i64, @as(i32, @bitCast(@as(u32, @truncate(insn.imm))))));
    const target = c.maskVa(s.r, next_rip +% rel);
    if (insn.op == 0xe8) {
        const sz: u8 = if (insn.is_compat) (if (insn.p_66) 16 else 32) else (if (insn.p_66) 16 else 64);
        try pushVal(s, sz, next_rip);
    }
    s.r.rip = target;
    return .jump;
}

pub fn execRet(s: c.St, insn: d.Insn) c.Error!c.Exit {
    const sz: u8 = if (insn.p_66) 16 else if (insn.is_compat) 32 else 64;
    const sp_sz: u8 = if (insn.is_compat) 32 else 64;
    const target = c.maskVa(s.r, try popVal(s, sz));
    if (insn.op == 0xc2) {
        c.setGpr(s.r, c.RSP, sp_sz, false, c.maskVa(s.r, s.r.gpr[c.RSP] +% (insn.imm & 0xffff)));
    }
    s.r.rip = target;
    return .jump;
}

pub fn execGrp5(s: c.St, insn: d.Insn, next_rip: u64) c.Error!c.Exit {
    const sub: u3 = @truncate((insn.modrm >> 3) & 7);
    const sz = insn.op_size;
    switch (sub) {
        0, 1 => {
            if (!insn.isReg() and insn.p_lock and c.smp) {
                return alu.execLockIncDec(s, insn, next_rip, sz, sub == 1);
            }
            const old_cf = s.r.rflags & c.CF;
            const v = try alu.readRm(s, insn, next_rip, sz);
            const res = if (sub == 0) alu.addWithCarry(s.r, v, 1, 0, sz) else alu.subWithBorrow(s.r, v, 1, 0, sz);
            s.r.rflags = (s.r.rflags & ~c.CF) | old_cf;
            try alu.writeRm(s, insn, next_rip, sz, res);
            return .next;
        },
        2 => {
            const call_sz: u8 = if (insn.is_compat) (if (insn.p_66) 16 else 32) else (if (insn.p_66) 16 else 64);
            const target = c.maskVa(s.r, try alu.readRm(s, insn, next_rip, call_sz));
            try pushVal(s, call_sz, next_rip);
            s.r.rip = target;
            return .jump;
        },
        4 => {
            const jmp_sz: u8 = if (insn.is_compat) (if (insn.p_66) 16 else 32) else (if (insn.p_66) 16 else 64);
            const target = c.maskVa(s.r, try alu.readRm(s, insn, next_rip, jmp_sz));
            s.r.rip = target;
            return .jump;
        },
        6 => {
            const push_sz = stackSize(insn);
            const v = try alu.readRm(s, insn, next_rip, push_sz);
            try pushVal(s, push_sz, v);
            return .next;
        },
        else => return c.ill(s, insn.rawWord()),
    }
}

pub fn execString(s: c.St, insn: d.Insn) c.Error!c.Exit {
    const size: u8 = if ((insn.op & 1) == 0) 8 else insn.op_size;
    const step: u64 = size >> 3;
    const df_neg = (s.r.rflags & c.DF) != 0;
    const has_rep = insn.p_f3 or insn.p_f2;
    const is_repz = insn.p_f3;
    var cnt: u64 = if (has_rep) c.getAddrReg(s.r, c.RCX, insn.addr_size) else 1;
    if (has_rep and cnt == 0) return .next;
    var rsi = c.getAddrReg(s.r, c.RSI, insn.addr_size);
    var rdi = c.getAddrReg(s.r, c.RDI, insn.addr_size);
    const addr_mask: u64 = if (insn.addr_size == 64) 0xffff_ffff_ffff_ffff else if (insn.addr_size == 32) 0xffff_ffff else 0xffff;
    const base_src = c.segBase(s.r, insn.seg);

    switch (insn.op) {
        0xa4, 0xa5 => {
            if (has_rep and !df_neg and (s.r.is_compat == 0 or (rsi < 0x1_0000_0000 and rdi < 0x1_0000_0000))) {
                while (cnt > 0) {
                    const src_va = try c.checkAccessVa(s, (rsi +% base_src) & addr_mask);
                    const dst_va = try c.checkAccessVa(s, rdi & addr_mask);
                    const s_off = src_va & 0xfff;
                    const d_off = dst_va & 0xfff;
                    const n_bytes = @min((@as(u64, 4096) - s_off), (@as(u64, 4096) - d_off));
                    const n_items = n_bytes / step;
                    if (n_items > 1) {
                        const batch = @min(cnt, n_items);
                        const sh = s.m.readFast(src_va, 1);
                        const dh = s.m.writeFast(dst_va, 1);
                        if (sh != null and dh != null) {
                            const sp: [*]const u8 = @ptrFromInt(@as(usize, @intCast(sh.?)));
                            const dp: [*]u8 = @ptrFromInt(@as(usize, @intCast(dh.?)));
                            const total: usize = @intCast(batch * step);
                            if ((dh.? +% total <= sh.? or sh.? +% total <= dh.?)) {
                                for (0..total) |idx| dp[idx] = sp[idx];
                                rsi = (rsi +% batch * step) & addr_mask;
                                rdi = (rdi +% batch * step) & addr_mask;
                                cnt -= batch;
                                continue;
                            }
                        }
                    }
                    const sv: u64 = switch (size) {
                        8 => try c.readMem(s, u8, src_va),
                        16 => try c.readMem(s, u16, src_va),
                        32 => try c.readMem(s, u32, src_va),
                        else => try c.readMem(s, u64, src_va),
                    };
                    switch (size) {
                        8 => try c.writeMem(s, u8, dst_va, @truncate(sv)),
                        16 => try c.writeMem(s, u16, dst_va, @truncate(sv)),
                        32 => try c.writeMem(s, u32, dst_va, @truncate(sv)),
                        else => try c.writeMem(s, u64, dst_va, sv),
                    }
                    rsi = (rsi +% step) & addr_mask;
                    rdi = (rdi +% step) & addr_mask;
                    cnt -= 1;
                    if (has_rep) {
                        c.setAddrReg(s.r, c.RSI, insn.addr_size, rsi);
                        c.setAddrReg(s.r, c.RDI, insn.addr_size, rdi);
                        c.setAddrReg(s.r, c.RCX, insn.addr_size, cnt);
                    }
                }
                c.setAddrReg(s.r, c.RSI, insn.addr_size, rsi);
                c.setAddrReg(s.r, c.RDI, insn.addr_size, rdi);
                if (has_rep) c.setAddrReg(s.r, c.RCX, insn.addr_size, 0);
                return .next;
            }
            while (cnt > 0) {
                const src_va = try c.checkAccessVa(s, (rsi +% base_src) & addr_mask);
                const dst_va = try c.checkAccessVa(s, rdi & addr_mask);
                const sv: u64 = switch (size) {
                    8 => try c.readMem(s, u8, src_va),
                    16 => try c.readMem(s, u16, src_va),
                    32 => try c.readMem(s, u32, src_va),
                    else => try c.readMem(s, u64, src_va),
                };
                switch (size) {
                    8 => try c.writeMem(s, u8, dst_va, @truncate(sv)),
                    16 => try c.writeMem(s, u16, dst_va, @truncate(sv)),
                    32 => try c.writeMem(s, u32, dst_va, @truncate(sv)),
                    else => try c.writeMem(s, u64, dst_va, sv),
                }
                rsi = (if (df_neg) rsi -% step else rsi +% step) & addr_mask;
                rdi = (if (df_neg) rdi -% step else rdi +% step) & addr_mask;
                cnt -= 1;
                c.setAddrReg(s.r, c.RSI, insn.addr_size, rsi);
                c.setAddrReg(s.r, c.RDI, insn.addr_size, rdi);
                if (has_rep) c.setAddrReg(s.r, c.RCX, insn.addr_size, cnt);
            }
        },
        0xaa, 0xab => {
            const fill_val = c.getGpr(s.r, c.RAX, size, false);
            if (has_rep and !df_neg and size == 8) {
                const fill_byte: u8 = @truncate(fill_val);
                while (cnt > 0) {
                    const dst_va = try c.checkAccessVa(s, rdi & addr_mask);
                    const n_bytes = @as(u64, 4096) - (dst_va & 0xfff);
                    if (n_bytes > 1) {
                        if (s.m.writeFast(dst_va, 1)) |dh| {
                            const batch = @min(cnt, n_bytes);
                            const dp: [*]u8 = @ptrFromInt(@as(usize, @intCast(dh)));
                            for (0..@intCast(batch)) |idx| dp[idx] = fill_byte;
                            rdi = (rdi +% batch) & addr_mask;
                            cnt -= batch;
                            continue;
                        }
                    }
                    try c.writeMem(s, u8, dst_va, fill_byte);
                    rdi = (rdi +% 1) & addr_mask;
                    cnt -= 1;
                    if (has_rep) {
                        c.setAddrReg(s.r, c.RDI, insn.addr_size, rdi);
                        c.setAddrReg(s.r, c.RCX, insn.addr_size, cnt);
                    }
                }
                c.setAddrReg(s.r, c.RDI, insn.addr_size, rdi);
                if (has_rep) c.setAddrReg(s.r, c.RCX, insn.addr_size, 0);
                return .next;
            }
            while (cnt > 0) {
                const dst_va = try c.checkAccessVa(s, rdi & addr_mask);
                switch (size) {
                    8 => try c.writeMem(s, u8, dst_va, @truncate(fill_val)),
                    16 => try c.writeMem(s, u16, dst_va, @truncate(fill_val)),
                    32 => try c.writeMem(s, u32, dst_va, @truncate(fill_val)),
                    else => try c.writeMem(s, u64, dst_va, fill_val),
                }
                rdi = (if (df_neg) rdi -% step else rdi +% step) & addr_mask;
                cnt -= 1;
                c.setAddrReg(s.r, c.RDI, insn.addr_size, rdi);
                if (has_rep) c.setAddrReg(s.r, c.RCX, insn.addr_size, cnt);
            }
        },
        0xac, 0xad => {
            while (cnt > 0) {
                const src_va = try c.checkAccessVa(s, (rsi +% base_src) & addr_mask);
                const sv: u64 = switch (size) {
                    8 => try c.readMem(s, u8, src_va),
                    16 => try c.readMem(s, u16, src_va),
                    32 => try c.readMem(s, u32, src_va),
                    else => try c.readMem(s, u64, src_va),
                };
                c.setGpr(s.r, c.RAX, size, false, sv);
                rsi = (if (df_neg) rsi -% step else rsi +% step) & addr_mask;
                cnt -= 1;
                c.setAddrReg(s.r, c.RSI, insn.addr_size, rsi);
                if (has_rep) c.setAddrReg(s.r, c.RCX, insn.addr_size, cnt);
            }
        },
        0xa6, 0xa7 => {
            while (cnt > 0) {
                const src_va = try c.checkAccessVa(s, (rsi +% base_src) & addr_mask);
                const dst_va = try c.checkAccessVa(s, rdi & addr_mask);
                const sv: u64 = switch (size) {
                    8 => try c.readMem(s, u8, src_va),
                    16 => try c.readMem(s, u16, src_va),
                    32 => try c.readMem(s, u32, src_va),
                    else => try c.readMem(s, u64, src_va),
                };
                const dv: u64 = switch (size) {
                    8 => try c.readMem(s, u8, dst_va),
                    16 => try c.readMem(s, u16, dst_va),
                    32 => try c.readMem(s, u32, dst_va),
                    else => try c.readMem(s, u64, dst_va),
                };
                _ = alu.subWithBorrow(s.r, sv, dv, 0, size);
                rsi = (if (df_neg) rsi -% step else rsi +% step) & addr_mask;
                rdi = (if (df_neg) rdi -% step else rdi +% step) & addr_mask;
                cnt -= 1;
                c.setAddrReg(s.r, c.RSI, insn.addr_size, rsi);
                c.setAddrReg(s.r, c.RDI, insn.addr_size, rdi);
                if (has_rep) c.setAddrReg(s.r, c.RCX, insn.addr_size, cnt);
                if (has_rep and (((s.r.rflags & c.ZF) != 0) != is_repz)) break;
            }
        },
        0xae, 0xaf => {
            const acc = c.getGpr(s.r, c.RAX, size, false);
            while (cnt > 0) {
                const dst_va = try c.checkAccessVa(s, rdi & addr_mask);
                const dv: u64 = switch (size) {
                    8 => try c.readMem(s, u8, dst_va),
                    16 => try c.readMem(s, u16, dst_va),
                    32 => try c.readMem(s, u32, dst_va),
                    else => try c.readMem(s, u64, dst_va),
                };
                _ = alu.subWithBorrow(s.r, acc, dv, 0, size);
                rdi = (if (df_neg) rdi -% step else rdi +% step) & addr_mask;
                cnt -= 1;
                c.setAddrReg(s.r, c.RDI, insn.addr_size, rdi);
                if (has_rep) c.setAddrReg(s.r, c.RCX, insn.addr_size, cnt);
                if (has_rep and (((s.r.rflags & c.ZF) != 0) != is_repz)) break;
            }
        },
        else => return c.ill(s, insn.rawWord()),
    }
    return .next;
}

pub fn execXchgRm(s: c.St, insn: d.Insn, next_rip: u64) c.Error!c.Exit {
    const size: u8 = if (insn.op == 0x86) 8 else insn.op_size;
    if (insn.isReg()) {
        const a = c.getGpr(s.r, insn.regField(), size, insn.has_rex);
        const b = c.getGpr(s.r, insn.rmField(), size, insn.has_rex);
        c.setGpr(s.r, insn.regField(), size, insn.has_rex, b);
        c.setGpr(s.r, insn.rmField(), size, insn.has_rex, a);
        return .next;
    }
    const va = try d.effectiveAddress(s, insn, next_rip);
    const reg_val = c.getGpr(s.r, insn.regField(), size, insn.has_rex);
    if (c.smp and (va & ((size >> 3) - 1)) == 0 and (va & 0xfff) + (size >> 3) <= 4096) {
        const ptr = try s.m.rmwPtr(u8, va);
        const old: u64 = switch (size) {
            8 => @atomicRmw(u8, @as(*allowzero volatile u8, ptr), .Xchg, @truncate(reg_val), .seq_cst),
            16 => @atomicRmw(u16, @as(*allowzero volatile u16, @ptrCast(@alignCast(ptr))), .Xchg, @truncate(reg_val), .seq_cst),
            32 => @atomicRmw(u32, @as(*allowzero volatile u32, @ptrCast(@alignCast(ptr))), .Xchg, @truncate(reg_val), .seq_cst),
            else => @atomicRmw(u64, @as(*allowzero volatile u64, @ptrCast(@alignCast(ptr))), .Xchg, reg_val, .seq_cst),
        };
        c.setGpr(s.r, insn.regField(), size, insn.has_rex, old);
        return .next;
    }
    const old = try alu.readRm(s, insn, next_rip, size);
    try alu.writeRm(s, insn, next_rip, size, reg_val);
    c.setGpr(s.r, insn.regField(), size, insn.has_rex, old);
    return .next;
}

pub fn execCmpxchg(s: c.St, insn: d.Insn, next_rip: u64) c.Error!c.Exit {
    const size: u8 = if (insn.op == 0xb0) 8 else insn.op_size;
    const new_val = c.getGpr(s.r, insn.regField(), size, insn.has_rex);
    const acc = c.getGpr(s.r, c.RAX, size, false);
    if (!insn.isReg() and insn.p_lock and c.smp) {
        const va = try d.effectiveAddress(s, insn, next_rip);
        if ((va & ((size >> 3) - 1)) == 0 and (va & 0xfff) + (size >> 3) <= 4096) {
            const ptr = try s.m.rmwPtr(u8, va);
            const fail_val: ?u64 = switch (size) {
                8 => if (@cmpxchgStrong(u8, @as(*allowzero volatile u8, ptr), @truncate(acc), @truncate(new_val), .seq_cst, .seq_cst)) |v| @as(u64, v) else null,
                16 => if (@cmpxchgStrong(u16, @as(*allowzero volatile u16, @ptrCast(@alignCast(ptr))), @truncate(acc), @truncate(new_val), .seq_cst, .seq_cst)) |v| @as(u64, v) else null,
                32 => if (@cmpxchgStrong(u32, @as(*allowzero volatile u32, @ptrCast(@alignCast(ptr))), @truncate(acc), @truncate(new_val), .seq_cst, .seq_cst)) |v| @as(u64, v) else null,
                else => @cmpxchgStrong(u64, @as(*allowzero volatile u64, @ptrCast(@alignCast(ptr))), acc, new_val, .seq_cst, .seq_cst),
            };
            const old = fail_val orelse acc;
            _ = alu.subWithBorrow(s.r, acc, old, 0, size);
            if (fail_val != null) c.setGpr(s.r, c.RAX, size, false, old);
            return .next;
        }
    }
    const dst = try alu.readRm(s, insn, next_rip, size);
    _ = alu.subWithBorrow(s.r, acc, dst, 0, size);
    if ((s.r.rflags & c.ZF) != 0) {
        try alu.writeRm(s, insn, next_rip, size, new_val);
    } else {
        c.setGpr(s.r, c.RAX, size, false, dst);
    }
    return .next;
}

pub fn execXadd(s: c.St, insn: d.Insn, next_rip: u64) c.Error!c.Exit {
    const size: u8 = if (insn.op == 0xc0) 8 else insn.op_size;
    const reg_val = c.getGpr(s.r, insn.regField(), size, insn.has_rex);
    if (!insn.isReg() and insn.p_lock and c.smp) {
        const va = try d.effectiveAddress(s, insn, next_rip);
        if ((va & ((size >> 3) - 1)) == 0 and (va & 0xfff) + (size >> 3) <= 4096) {
            const ptr = try s.m.rmwPtr(u8, va);
            const old: u64 = switch (size) {
                8 => @atomicRmw(u8, @as(*allowzero volatile u8, ptr), .Add, @truncate(reg_val), .seq_cst),
                16 => @atomicRmw(u16, @as(*allowzero volatile u16, @ptrCast(@alignCast(ptr))), .Add, @truncate(reg_val), .seq_cst),
                32 => @atomicRmw(u32, @as(*allowzero volatile u32, @ptrCast(@alignCast(ptr))), .Add, @truncate(reg_val), .seq_cst),
                else => @atomicRmw(u64, @as(*allowzero volatile u64, @ptrCast(@alignCast(ptr))), .Add, reg_val, .seq_cst),
            };
            _ = alu.addWithCarry(s.r, old, reg_val, 0, size);
            c.setGpr(s.r, insn.regField(), size, insn.has_rex, old);
            return .next;
        }
    }
    const dst = try alu.readRm(s, insn, next_rip, size);
    const sum = alu.addWithCarry(s.r, dst, reg_val, 0, size);
    try alu.writeRm(s, insn, next_rip, size, sum);
    c.setGpr(s.r, insn.regField(), size, insn.has_rex, dst);
    return .next;
}

pub fn execGrp9(s: c.St, insn: d.Insn, next_rip: u64) c.Error!c.Exit {
    const sub: u3 = @truncate((insn.modrm >> 3) & 7);
    if (insn.isReg()) {
        const size = insn.op_size;
        if (sub == 6) {
            if (!c.has(s, .rdrand)) return c.ill(s, insn.rawWord());
            c.setGpr(s.r, insn.rmField(), size, insn.has_rex, c.nextRng(s));
            s.r.rflags = (s.r.rflags & ~(c.OF | c.SF | c.ZF | c.AF | c.PF)) | c.CF;
            return .next;
        } else if (sub == 7) {
            if (!c.has(s, .rdseed)) return c.ill(s, insn.rawWord());
            c.setGpr(s.r, insn.rmField(), size, insn.has_rex, c.nextRng(s));
            s.r.rflags = (s.r.rflags & ~(c.OF | c.SF | c.ZF | c.AF | c.PF)) | c.CF;
            return .next;
        }
        return c.ill(s, insn.rawWord());
    }
    if (sub == 4) {
        if (!c.has(s, .xsavec)) return c.ill(s, insn.rawWord());
        const va = try d.effectiveAddress(s, insn, next_rip);
        try execXsavec(s, va, insn.rexW());
        return .next;
    }
    if (sub != 1) return c.ill(s, insn.rawWord());
    const va = try d.effectiveAddress(s, insn, next_rip);
    if (insn.rexW()) {
        if (!c.has(s, .cx16)) return c.ill(s, insn.rawWord());
        if ((va & 15) != 0) return c.gpf(s);
        lockPair();
        defer unlockPair();
        const lo = try c.readMem(s, u64, va);
        const hi = try c.readMem(s, u64, va +% 8);
        if (lo == s.r.gpr[c.RAX] and hi == s.r.gpr[c.RDX]) {
            try s.m.probe(va, .write);
            try c.writeMem(s, u64, va, s.r.gpr[c.RBX]);
            try c.writeMem(s, u64, va +% 8, s.r.gpr[c.RCX]);
            s.r.rflags |= c.ZF;
        } else {
            s.r.gpr[c.RAX] = lo;
            s.r.gpr[c.RDX] = hi;
            s.r.rflags &= ~c.ZF;
        }
    } else if (c.smp and (va & 7) == 0 and (va & 0xfff) + 8 <= 4096) {
        const ptr = try s.m.rmwPtr(u8, va);
        const eax: u32 = @truncate(s.r.gpr[c.RAX]);
        const edx: u32 = @truncate(s.r.gpr[c.RDX]);
        const ebx: u32 = @truncate(s.r.gpr[c.RBX]);
        const ecx: u32 = @truncate(s.r.gpr[c.RCX]);
        const expected: u64 = (@as(u64, edx) << 32) | eax;
        const desired: u64 = (@as(u64, ecx) << 32) | ebx;
        if (@cmpxchgStrong(u64, @as(*allowzero volatile u64, @ptrCast(@alignCast(ptr))), expected, desired, .seq_cst, .seq_cst)) |actual| {
            c.setGpr(s.r, c.RAX, 32, false, actual & 0xffff_ffff);
            c.setGpr(s.r, c.RDX, 32, false, actual >> 32);
            s.r.rflags &= ~c.ZF;
        } else {
            s.r.rflags |= c.ZF;
        }
    } else {
        lockPair();
        defer unlockPair();
        const lo = try c.readMem(s, u32, va);
        const hi = try c.readMem(s, u32, va +% 4);
        const eax: u32 = @truncate(s.r.gpr[c.RAX]);
        const edx: u32 = @truncate(s.r.gpr[c.RDX]);
        if (lo == eax and hi == edx) {
            try s.m.probe(va, .write);
            try s.m.probe(va +% 4, .write);
            try c.writeMem(s, u32, va, @truncate(s.r.gpr[c.RBX]));
            try c.writeMem(s, u32, va +% 4, @truncate(s.r.gpr[c.RCX]));
            s.r.rflags |= c.ZF;
        } else {
            c.setGpr(s.r, c.RAX, 32, false, lo);
            c.setGpr(s.r, c.RDX, 32, false, hi);
            s.r.rflags &= ~c.ZF;
        }
    }
    return .next;
}

pub fn execSyscall(s: c.St, insn: d.Insn, next_rip: u64) c.Exit {
    if (s.r.is_compat != 0 and !c.has(s, .ia32)) return c.ill(s, insn.rawWord());
    s.r.rip = next_rip;
    return c.syscall(s, if (s.r.is_compat != 0) 3 else 0);
}

pub fn execSysenter(s: c.St, insn: d.Insn, next_rip: u64) c.Exit {
    if (s.r.is_compat == 0) return c.ill(s, insn.rawWord());
    s.r.rip = next_rip;
    return c.syscall(s, 2);
}

pub fn execInt(s: c.St, insn: d.Insn, next_rip: u64) c.Exit {
    const vec: u8 = @truncate(insn.imm);
    if (vec == 0x80) {
        s.r.rip = next_rip;
        return c.syscall(s, 1);
    }
    if (vec == 3) return c.bp(s);
    return c.gpf(s);
}

pub fn execRdtsc(s: c.St, is_rdtscp: bool) c.Exit {
    const t = s.m.icount *% 10 +% s.priv().tsc_off;
    s.priv().tsc_off +%= 1;
    s.r.gpr[c.RAX] = t & 0xffff_ffff;
    s.r.gpr[c.RDX] = t >> 32;
    if (is_rdtscp) s.r.gpr[c.RCX] = 0;
    return .next;
}

pub fn exec0f01(s: c.St, insn: d.Insn, next_rip: u64) c.Error!c.Exit {
    if (insn.modrm == 0xd0) {
        const ecx: u32 = @truncate(s.r.gpr[c.RCX]);
        if (ecx != 0) return c.gpf(s);
        s.r.gpr[c.RAX] = s.r.xcr0 & 0xffff_ffff;
        s.r.gpr[c.RDX] = s.r.xcr0 >> 32;
        return .next;
    }
    if (insn.modrm == 0xf9) return execRdtsc(s, true);
    if (insn.modrm == 0xd6) return c.gpf(s);
    _ = next_rip;
    return c.ill(s, insn.rawWord());
}

pub fn execCpuid(s: c.St) c.Exit {
    if (c.smp) _ = @atomicRmw(u32, &s.h.fence_word, .Add, 0, .seq_cst);
    const leaf: u32 = @truncate(s.r.gpr[c.RAX]);
    const sub: u32 = @truncate(s.r.gpr[c.RCX]);
    const isa = s.priv().isa;
    var eax: u32 = 0;
    var ebx: u32 = 0;
    var ecx: u32 = 0;
    var edx: u32 = 0;
    const bit = struct {
        fn f(isa_val: u64, feat: c.Feature, b: u5) u32 {
            return if ((isa_val & c.featureBit(feat)) != 0) (@as(u32, 1) << b) else 0;
        }
    }.f;
    switch (leaf) {
        0 => {
            eax = 0x0d;
            ebx = 0x756e6547;
            edx = 0x49656e69;
            ecx = 0x6c65746e;
        },
        1 => {
            eax = 0x000a0671;
            ebx = 0x00010800;
            ecx = bit(isa, .sse3, 0) | bit(isa, .pclmulqdq, 1) | bit(isa, .ssse3, 9) |
                bit(isa, .fma, 12) | bit(isa, .cx16, 13) | bit(isa, .sse4_1, 19) |
                bit(isa, .sse4_2, 20) | bit(isa, .movbe, 22) | bit(isa, .popcnt, 23) |
                bit(isa, .aes, 25) | bit(isa, .xsave, 26) | bit(isa, .xsave, 27) |
                bit(isa, .avx, 28) | bit(isa, .f16c, 29) | bit(isa, .rdrand, 30);
            edx = (1 << 0) | (1 << 1) | (1 << 2) | (1 << 3) | (1 << 4) | (1 << 5) |
                (1 << 6) | (1 << 7) | (1 << 8) | (1 << 9) | (1 << 11) | (1 << 12) |
                (1 << 13) | (1 << 14) | (1 << 15) | (1 << 16) | (1 << 17) | (1 << 19) |
                (1 << 23) | (1 << 24) | (1 << 25) | (1 << 26) | (1 << 28);
        },
        4 => {
            switch (sub) {
                0 => {
                    eax = 0x1c000121;
                    ebx = 0x01c0003f;
                    ecx = 63;
                    edx = 0;
                },
                1 => {
                    eax = 0x1c000122;
                    ebx = 0x01c0003f;
                    ecx = 63;
                    edx = 0;
                },
                2 => {
                    eax = 0x1c000143;
                    ebx = 0x01c0003f;
                    ecx = 1023;
                    edx = 0;
                },
                3 => {
                    eax = 0x1c000163;
                    ebx = 0x03c0003f;
                    ecx = 16383;
                    edx = 6;
                },
                else => {},
            }
        },
        7 => {
            if (sub == 0) {
                ebx = bit(isa, .fsgsbase, 0) | bit(isa, .bmi1, 3) | bit(isa, .avx2, 5) |
                    bit(isa, .bmi2, 8) | (1 << 9) | bit(isa, .rdseed, 18) | bit(isa, .sha, 29);
            }
        },
        0x0b => {
            eax = if (sub == 0) 1 else 0;
            ebx = if (sub <= 1) 1 else 0;
            ecx = (sub & 0xff) | (if (sub == 0) @as(u32, 0x100) else if (sub == 1) @as(u32, 0x200) else 0);
            edx = 0;
        },
        0x0d => {
            if ((isa & c.featureBit(.xsave)) != 0) {
                const avx_on = (isa & c.featureBit(.avx)) != 0;
                const xsize: u32 = if (avx_on) 832 else 576;
                switch (sub) {
                    0 => {
                        eax = if (avx_on) 7 else 3;
                        ebx = xsize;
                        ecx = xsize;
                        edx = 0;
                    },
                    1 => {
                        eax = bit(isa, .xsaveopt, 0) | bit(isa, .xsavec, 1) | bit(isa, .xsave, 2);
                        ebx = xsize;
                    },
                    2 => {
                        if (avx_on) {
                            eax = 256;
                            ebx = 576;
                        }
                    },
                    else => {},
                }
            }
        },
        0x80000000 => eax = 0x80000008,
        0x80000001 => {
            ecx = bit(isa, .lahf_lm, 0) | bit(isa, .lzcnt, 5);
            edx = (1 << 11) | (1 << 20) | (1 << 27) | (1 << 29);
        },
        0x80000002, 0x80000003, 0x80000004 => {
            const brand = "unkernel x86-64-v3 CPU\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00";
            const off: usize = @intCast((leaf - 0x80000002) * 16);
            eax = std.mem.readInt(u32, brand[off..][0..4], .little);
            ebx = std.mem.readInt(u32, brand[off + 4 ..][0..4], .little);
            ecx = std.mem.readInt(u32, brand[off + 8 ..][0..4], .little);
            edx = std.mem.readInt(u32, brand[off + 12 ..][0..4], .little);
        },
        0x80000008 => eax = 0x0000302e,
        else => {},
    }
    s.r.gpr[c.RAX] = eax;
    s.r.gpr[c.RBX] = ebx;
    s.r.gpr[c.RCX] = ecx;
    s.r.gpr[c.RDX] = edx;
    return .next;
}

pub fn execGrp15(s: c.St, insn: d.Insn, next_rip: u64) c.Error!c.Exit {
    const sub: u3 = @truncate((insn.modrm >> 3) & 7);
    if (insn.isReg()) {
        if (insn.p_f3 and sub <= 3) {
            if (!c.has(s, .fsgsbase)) return c.ill(s, insn.rawWord());
            const sz: u8 = if (insn.rexW()) 64 else 32;
            const reg = insn.rmField();
            switch (sub) {
                0 => c.setGpr(s.r, reg, sz, true, s.r.fs_base),
                1 => c.setGpr(s.r, reg, sz, true, s.r.gs_base),
                2 => s.r.fs_base = c.getGpr(s.r, reg, sz, true),
                3 => s.r.gs_base = c.getGpr(s.r, reg, sz, true),
                else => unreachable,
            }
            return .next;
        }
        if (sub >= 5) {
            if (c.smp) _ = @atomicRmw(u32, &s.h.fence_word, .Add, 0, .seq_cst);
            return .next;
        }
        return c.ill(s, insn.rawWord());
    }
    const va = try d.effectiveAddress(s, insn, next_rip);
    switch (sub) {
        0 => try fxsave(s, va, insn.rexW()),
        1 => try fxrstor(s, va, insn.rexW()),
        2 => {
            const v = try c.readMem(s, u32, va);
            if ((v & 0xffff_0000) != 0) return c.gpf(s);
            s.r.mxcsr = v;
        },
        3 => try c.writeMem(s, u32, va, s.r.mxcsr),
        4 => {
            if (!c.has(s, .xsave)) return c.ill(s, insn.rawWord());
            try xsave(s, va, false, insn.rexW());
        },
        5 => {
            if (!c.has(s, .xsave)) return c.ill(s, insn.rawWord());
            try xrstor(s, va, insn.rexW());
        },
        6 => {
            if (!c.has(s, .xsaveopt)) return c.ill(s, insn.rawWord());
            try xsave(s, va, true, insn.rexW());
        },
        7 => return .next,
    }
    return .next;
}

fn abridgedTw(r: *const c.Regs) u8 {
    var ab: u8 = 0;
    for (0..8) |i| {
        if (c.x87Tag(r, @intCast(i)) != 3) ab |= (@as(u8, 1) << @intCast(i));
    }
    return ab;
}

fn fxsave(s: c.St, va: u64, is_64: bool) c.Error!void {
    if ((va & 15) != 0) {
        s.h.trap = .gpf;
        return;
    }
    try s.m.probe(va, .write);
    try s.m.probe(va +% 511, .write);
    try c.writeMem(s, u16, va, s.r.fpu_cw);
    try c.writeMem(s, u16, va +% 2, s.r.fpu_sw);
    try c.writeMem(s, u16, va +% 4, abridgedTw(s.r));
    try c.writeMem(s, u16, va +% 6, s.r.fpu_fop);
    if (is_64) {
        try c.writeMem(s, u64, va +% 8, s.r.fpu_rip);
        try c.writeMem(s, u64, va +% 16, s.r.fpu_rdp);
    } else {
        try c.writeMem(s, u32, va +% 8, @truncate(s.r.fpu_rip));
        try c.writeMem(s, u32, va +% 12, s.r.cs);
        try c.writeMem(s, u32, va +% 16, @truncate(s.r.fpu_rdp));
        try c.writeMem(s, u32, va +% 20, s.r.ds);
    }
    try c.writeMem(s, u32, va +% 24, s.r.mxcsr);
    try c.writeMem(s, u32, va +% 28, 0xffff);
    for (0..8) |i| {
        const phys = c.x87Phys(s.r, @intCast(i));
        const off = va +% 32 +% i * 16;
        try c.writeMem(s, u64, off, s.r.st[phys].sig);
        try c.writeMem(s, u16, off +% 8, s.r.st[phys].exp);
        try c.writeMem(s, u16, off +% 10, 0);
        try c.writeMem(s, u32, off +% 12, 0);
    }
    const nxmm: usize = if (s.r.is_compat == 0) 16 else 8;
    for (0..nxmm) |i| {
        try c.writeMem128(s, va +% 160 +% i * 16, .{ s.r.ymm[i][0], s.r.ymm[i][1] });
    }
}

fn fxrstor(s: c.St, va: u64, is_64: bool) c.Error!void {
    if ((va & 15) != 0) return;
    s.r.fpu_cw = try c.readMem(s, u16, va);
    s.r.fpu_sw = try c.readMem(s, u16, va +% 2);
    const ab = try c.readMem(s, u8, va +% 4);
    s.r.fpu_fop = try c.readMem(s, u16, va +% 6) & 0x7ff;
    if (is_64) {
        s.r.fpu_rip = try c.readMem(s, u64, va +% 8);
        s.r.fpu_rdp = try c.readMem(s, u64, va +% 16);
    } else {
        s.r.fpu_rip = try c.readMem(s, u32, va +% 8);
        s.r.fpu_rdp = try c.readMem(s, u32, va +% 16);
    }
    s.r.mxcsr = try c.readMem(s, u32, va +% 24);
    for (0..8) |i| {
        const phys = c.x87Phys(s.r, @intCast(i));
        const off = va +% 32 +% i * 16;
        s.r.st[phys].sig = try c.readMem(s, u64, off);
        s.r.st[phys].exp = try c.readMem(s, u16, off +% 8);
        const present = ((ab >> @intCast(phys)) & 1) != 0;
        const tag: u2 = if (!present) 3 else x87.classifyTag(s.r.st[phys].sig, s.r.st[phys].exp);
        c.x87SetTag(s.r, phys, tag);
    }
    const nxmm: usize = if (s.r.is_compat == 0) 16 else 8;
    for (0..nxmm) |i| {
        const v = try c.readMem128(s, va +% 160 +% i * 16);
        s.r.ymm[i][0] = v[0];
        s.r.ymm[i][1] = v[1];
    }
}

fn xsave(s: c.St, va: u64, is_opt: bool, is_64: bool) c.Error!void {
    _ = is_opt;
    const rfbm = ((s.r.gpr[c.RDX] << 32) | (s.r.gpr[c.RAX] & 0xffff_ffff)) & s.r.xcr0;
    if ((rfbm & 1) != 0 or (rfbm & 2) != 0) {
        try fxsave(s, va, is_64);
    }
    try s.m.probe(va +% 512, .write);
    try s.m.probe(va +% 575, .write);
    try c.writeMem(s, u64, va +% 512, rfbm);
    for (0..7) |i| try c.writeMem(s, u64, va +% 520 +% i * 8, 0);
    if ((rfbm & 4) != 0) {
        const ny: usize = if (s.r.is_compat == 0) 16 else 8;
        try s.m.probe(va +% 576, .write);
        try s.m.probe(va +% 576 +% ny * 16 - 1, .write);
        for (0..ny) |i| {
            try c.writeMem128(s, va +% 576 +% i * 16, .{ s.r.ymm[i][2], s.r.ymm[i][3] });
        }
    }
}

pub fn execXsavec(s: c.St, va: u64, is_64: bool) c.Error!void {
    const rfbm = ((s.r.gpr[c.RDX] << 32) | (s.r.gpr[c.RAX] & 0xffff_ffff)) & s.r.xcr0;
    if ((rfbm & 1) != 0 or (rfbm & 2) != 0) try fxsave(s, va, is_64);
    try s.m.probe(va +% 512, .write);
    try s.m.probe(va +% 575, .write);
    try c.writeMem(s, u64, va +% 512, rfbm);
    try c.writeMem(s, u64, va +% 520, rfbm | (@as(u64, 1) << 63));
    for (0..6) |i| try c.writeMem(s, u64, va +% 528 +% i * 8, 0);
    if ((rfbm & 4) != 0) {
        const ny: usize = if (s.r.is_compat == 0) 16 else 8;
        for (0..ny) |i| {
            try c.writeMem128(s, va +% 576 +% i * 16, .{ s.r.ymm[i][2], s.r.ymm[i][3] });
        }
    }
}

fn xrstor(s: c.St, va: u64, is_64: bool) c.Error!void {
    const rfbm = ((s.r.gpr[c.RDX] << 32) | (s.r.gpr[c.RAX] & 0xffff_ffff)) & s.r.xcr0;
    const xstate_bv = try c.readMem(s, u64, va +% 512);
    const active = rfbm & xstate_bv;
    if ((active & 1) != 0 or (active & 2) != 0) {
        try fxrstor(s, va, is_64);
    }
    if ((rfbm & 1) != 0 and (xstate_bv & 1) == 0) {
        x87.initState(s.r);
    }
    if ((rfbm & 2) != 0 and (xstate_bv & 2) == 0) {
        for (0..16) |i| {
            s.r.ymm[i][0] = 0;
            s.r.ymm[i][1] = 0;
        }
        s.r.mxcsr = 0x1f80;
    }
    if ((rfbm & 4) != 0) {
        if ((xstate_bv & 4) != 0) {
            const ny: usize = if (s.r.is_compat == 0) 16 else 8;
            for (0..ny) |i| {
                const hi = try c.readMem128(s, va +% 576 +% i * 16);
                s.r.ymm[i][2] = hi[0];
                s.r.ymm[i][3] = hi[1];
            }
        } else {
            for (0..16) |i| {
                s.r.ymm[i][2] = 0;
                s.r.ymm[i][3] = 0;
            }
        }
    }
}
