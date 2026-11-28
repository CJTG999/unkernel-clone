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
    .lea_m,
    .load_u,
    .load_s,
    .store_r,
    .push_r,
    .pop_r,
    .load_v,
    .store_v,
};

pub const Ext = struct {};

const lt0 = cm.l_mem;

pub fn supported(o: Op) bool {
    return switch (o.h) {
        .lea_m, .load_u, .load_s, .store_r, .push_r, .pop_r => true,
        .load_v, .store_v => true,
        else => false,
    };
}

fn memAddrUse(o: Op) Use {
    var rb: u16 = 0;
    const base_code: u8 = o.e & 0x1f;
    const idx_code: u8 = o.aux & 0x1f;
    if (base_code < 16) rb |= cm.xbit(base_code);
    if (idx_code < 16) rb |= cm.xbit(idx_code);
    return .{
        .read = rb,
        .fs_read = (o.aux & 0x20) != 0,
    };
}

pub fn usage(o: Op) Use {
    return switch (o.h) {
        .lea_m => memAddrUse(o).with(.{ .write = cm.xbit(o.d) }),
        .load_u, .load_s => memAddrUse(o).with(.{ .write = cm.xbit(o.d) }),
        .store_r => memAddrUse(o).with(.{ .read = cm.gprCodeBit(o.d) }),
        .push_r => .{ .read = cm.xbit(o.d) | cm.xbit(state.RSP), .write = cm.xbit(state.RSP) },
        .pop_r => .{ .read = cm.xbit(state.RSP), .write = cm.xbit(state.RSP) | cm.xbit(o.d) },
        .load_v => memAddrUse(o).with(.{ .vwrite = cm.vbit(o.d) }),
        .store_v => memAddrUse(o).with(.{ .vread = cm.vbit(o.d) }),
        else => unreachable,
    };
}

pub fn beginMember(e: *Emit, o: []const Op) void {
    _ = .{ e, o };
}

pub fn sync(e: *Emit) void {
    _ = e;
}

pub fn emitVaRaw(e: *Emit, o: Op, dest_local: u32) void {
    const base_code: u8 = o.e & 0x1f;
    const scale: u6 = @truncate((o.e >> 5) & 3);
    const addr32 = (o.e & 0x80) != 0;
    const idx_code: u8 = o.aux & 0x1f;
    const fs_seg = (o.aux & 0x20) != 0;

    var has_term = false;
    if (base_code < 16) {
        e.get(cm.localGpr(base_code));
        if (addr32) {
            e.k64(0xffff_ffff);
            e.op(W.i64_and);
        }
        has_term = true;
    }
    if (idx_code < 16) {
        e.get(cm.localGpr(idx_code));
        if (addr32) {
            e.k64(0xffff_ffff);
            e.op(W.i64_and);
        }
        if (scale != 0) {
            e.k64(scale);
            e.op(W.i64_shl);
        }
        if (has_term) e.op(W.i64_add);
        has_term = true;
    }
    if (o.imm != 0 or !has_term) {
        e.k64(o.imm);
        if (has_term) e.op(W.i64_add);
        has_term = true;
    }
    if (addr32) {
        e.k64(0xffff_ffff);
        e.op(W.i64_and);
    }
    if (fs_seg) {
        e.get(cm.l_fsbase);
        e.op(W.i64_add);
    }
    if (e.x.is_compat) {
        e.k64(0xffff_ffff);
        e.op(W.i64_and);
    }
    e.set(dest_local);
}

pub fn emit(e: *Emit, o: Op, at: At) void {
    switch (o.h) {
        .lea_m => {
            var lea_o = o;
            lea_o.aux &= ~@as(u8, 0x20);
            emitVaRaw(e, lea_o, lt0);
            e.get(lt0);
            cm.setGprSized(e, o.d, o.sz);
        },
        .load_u, .load_s => {
            const wlog: u2 = @truncate(o.aux >> 6);
            const size_bytes: u64 = @as(u64, 1) << wlog;
            emitVaRaw(e, o, cm.l_va);
            e.tlbCheck(at.k, at.pc, jc.tlb_r_off, size_bytes);
            if (o.h == .load_u) {
                switch (wlog) {
                    0 => e.mem(W.i64_load8_u, 0, 0),
                    1 => e.mem(W.i64_load16_u, 0, 0),
                    2 => e.mem(W.i64_load32_u, 0, 0),
                    3 => e.mem(W.i64_load, 0, 0),
                }
            } else {
                switch (wlog) {
                    0 => e.mem(W.i64_load8_s, 0, 0),
                    1 => e.mem(W.i64_load16_s, 0, 0),
                    2 => e.mem(W.i64_load32_s, 0, 0),
                    3 => e.mem(W.i64_load, 0, 0),
                }
            }
            cm.setGprSized(e, o.d, o.sz);
        },
        .store_r => {
            const wlog: u2 = @truncate(o.aux >> 6);
            const size_bytes: u64 = @as(u64, 1) << wlog;
            emitVaRaw(e, o, cm.l_va);
            e.tlbCheck(at.k, at.pc, jc.tlb_w_off, size_bytes);
            cm.getGprCode(e, o.d);
            switch (wlog) {
                0 => e.mem(W.i64_store8, 0, 0),
                1 => e.mem(W.i64_store16, 0, 0),
                2 => e.mem(W.i64_store32, 0, 0),
                3 => e.mem(W.i64_store, 0, 0),
            }
        },
        .push_r => {
            const step: u64 = o.sz >> 3;
            e.get(cm.localGpr(state.RSP));
            e.k64(step);
            e.op(W.i64_sub);
            if (e.x.is_compat) {
                e.k64(0xffff_ffff);
                e.op(W.i64_and);
            }
            e.set(cm.l_va);
            e.tlbCheck(at.k, at.pc, jc.tlb_w_off, step);
            e.get(cm.localGpr(o.d));
            if (o.sz == 32) e.mem(W.i64_store32, 0, 0) else e.mem(W.i64_store, 0, 0);
            e.get(cm.l_va);
            e.set(cm.localGpr(state.RSP));
        },
        .pop_r => {
            const step: u64 = o.sz >> 3;
            e.get(cm.localGpr(state.RSP));
            if (e.x.is_compat) {
                e.k64(0xffff_ffff);
                e.op(W.i64_and);
            }
            e.set(cm.l_va);
            e.tlbCheck(at.k, at.pc, jc.tlb_r_off, step);
            if (o.sz == 32) e.mem(W.i64_load32_u, 0, 0) else e.mem(W.i64_load, 0, 0);
            e.set(lt0);
            e.get(cm.l_va);
            e.k64(step);
            e.op(W.i64_add);
            if (e.x.is_compat) {
                e.k64(0xffff_ffff);
                e.op(W.i64_and);
            }
            e.set(cm.localGpr(state.RSP));
            e.get(lt0);
            cm.setGprSized(e, o.d, o.sz);
        },
        .load_v => {
            const is_vex = (o.sz & 0x80) != 0;
            const is_256 = (o.sz & 0x3f) == 32;
            const aligned = (o.aux & 0x80) != 0;
            const nbytes: u64 = if (is_256) 32 else 16;
            emitVaRaw(e, o, cm.l_va);
            if (aligned) {
                e.get(cm.l_va);
                e.k64(nbytes - 1);
                e.op(W.i64_and);
                e.k64(0);
                e.op(W.i64_ne);
                e.open(W.@"if", W.void_t);
                e.handBack(at.k, at.pc);
                e.close();
            }
            e.tlbCheck(at.k, at.pc, jc.tlb_r_off, nbytes);
            if (e.mem32) e.op(W.i64_ext_u);
            e.set(lt0);
            e.get(lt0);
            e.addr();
            e.vop(cm.S.v128_load);
            e.uleb(0);
            e.uleb(0);
            e.set(cm.vloLoc(o.d));
            if (is_256) {
                e.get(lt0);
                e.addr();
                e.vop(cm.S.v128_load);
                e.uleb(0);
                e.uleb(16);
                e.set(cm.vhiLoc(o.d));
            } else if (is_vex) {
                cm.k128(e, 0, 0);
                e.set(cm.vhiLoc(o.d));
            }
        },
        .store_v => {
            const is_256 = (o.sz & 0x3f) == 32;
            const aligned = (o.aux & 0x80) != 0;
            const nbytes: u64 = if (is_256) 32 else 16;
            emitVaRaw(e, o, cm.l_va);
            if (aligned) {
                e.get(cm.l_va);
                e.k64(nbytes - 1);
                e.op(W.i64_and);
                e.k64(0);
                e.op(W.i64_ne);
                e.open(W.@"if", W.void_t);
                e.handBack(at.k, at.pc);
                e.close();
            }
            e.tlbCheck(at.k, at.pc, jc.tlb_w_off, nbytes);
            if (e.mem32) e.op(W.i64_ext_u);
            e.set(lt0);
            e.get(lt0);
            e.addr();
            e.get(cm.vloLoc(o.d));
            e.vop(cm.S.v128_store);
            e.uleb(0);
            e.uleb(0);
            if (is_256) {
                e.get(lt0);
                e.addr();
                e.get(cm.vhiLoc(o.d));
                e.vop(cm.S.v128_store);
                e.uleb(0);
                e.uleb(16);
            }
        },
        else => unreachable,
    }
}
