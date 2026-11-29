const std = @import("std");
const core = @import("../cpu/core.zig");
const kwemu = @import("../emu/kwemu.zig");
pub const fpu = core.fpu;

comptime {
    std.debug.assert(@import("builtin").cpu.arch.endian() == .little);
}

pub const Cpu = kwemu.Cpu;
pub const Hart = core.Hart;
pub const Error = core.Error;
pub const Exit = core.Exit;
pub const smp = core.smp;
pub const sext = core.sext;

pub const StReg = extern struct {
    sig: u64 = 0,
    exp: u16 = 0,
    _pad: [3]u16 = .{ 0, 0, 0 },
};

pub const Regs = extern struct {
    gpr: [16]u64 = @splat(0),
    rip: u64 = 0,
    rflags: u64 = 0x202,
    orig_rax: u64 = 0,
    fs_base: u64 = 0,
    gs_base: u64 = 0,
    cs: u16 = 0x33,
    ss: u16 = 0x2b,
    ds: u16 = 0,
    es: u16 = 0,
    fs: u16 = 0,
    gs: u16 = 0,
    is_compat: u32 = 0,
    tls_base: [3]u32 = @splat(0),
    tls_limit: [3]u32 = @splat(0),
    tls_flags: [3]u32 = @splat(0),
    mxcsr: u32 = 0x1f80,
    xcr0: u64 = 0x7,
    fpu_cw: u16 = 0x037f,
    fpu_sw: u16 = 0,
    fpu_tw: u16 = 0xffff,
    fpu_fop: u16 = 0,
    fpu_rip: u64 = 0,
    fpu_rdp: u64 = 0,
    st: [8]StReg = @splat(.{}),
    ymm: [16][4]u64 align(32) = @splat(.{ 0, 0, 0, 0 }),
};

pub const Priv = extern struct {
    isa: u64 = 0,
    seen_epoch: u64 = 0,
    epoch_ptr: u64 = 0,
    seen_mark_epoch: u64 = 0,
    rng_s0: u64 = 0x9e37_79b9_7f4a_7c15,
    rng_s1: u64 = 0xbf58_476d_1ce4_e5b9,
    tsc_off: u64 = 0,
    stop_tier: u32 = 0,
    _stop_pad: u32 = 0,
    stop_block: u64 = 0,
};

pub const St = struct {
    r: *Regs,
    h: *Hart,
    m: *Cpu,

    pub inline fn priv(s: St) *Priv {
        return &s.m.priv.x64;
    }
};

pub const Feature = enum(u6) {
    sse3 = 0,
    pclmulqdq = 1,
    ssse3 = 2,
    fma = 3,
    cx16 = 4,
    sse4_1 = 5,
    sse4_2 = 6,
    movbe = 7,
    popcnt = 8,
    aes = 9,
    xsave = 10,
    avx = 11,
    f16c = 12,
    rdrand = 13,
    bmi1 = 14,
    avx2 = 15,
    bmi2 = 16,
    rdseed = 17,
    sha = 18,
    lzcnt = 19,
    lahf_lm = 20,
    xsaveopt = 21,
    xsavec = 22,
    fsgsbase = 23,
    ia32 = 24,
};

pub inline fn featureBit(f: Feature) u64 {
    return @as(u64, 1) << @intFromEnum(f);
}

pub const implemented: u64 = (1 << 25) - 1;

pub fn consistentIsa(isa_in: u64) u64 {
    var isa = isa_in & implemented;
    if (isa & featureBit(.sse3) == 0) isa &= ~featureBit(.ssse3);
    if (isa & featureBit(.ssse3) == 0) isa &= ~featureBit(.sse4_1);
    if (isa & featureBit(.sse4_1) == 0) isa &= ~featureBit(.sse4_2);
    if (isa & featureBit(.xsave) == 0) isa &= ~(featureBit(.avx) | featureBit(.xsaveopt) | featureBit(.xsavec));
    if (isa & featureBit(.avx) == 0) isa &= ~(featureBit(.avx2) | featureBit(.fma) | featureBit(.f16c));
    return isa;
}

pub inline fn has(s: St, comptime f: Feature) bool {
    return (implemented & featureBit(f) != 0) and (s.priv().isa & featureBit(f) != 0);
}

pub const RAX: u4 = 0;
pub const RCX: u4 = 1;
pub const RDX: u4 = 2;
pub const RBX: u4 = 3;
pub const RSP: u4 = 4;
pub const RBP: u4 = 5;
pub const RSI: u4 = 6;
pub const RDI: u4 = 7;

pub const CF: u64 = 1 << 0;
pub const PF: u64 = 1 << 2;
pub const AF: u64 = 1 << 4;
pub const ZF: u64 = 1 << 6;
pub const SF: u64 = 1 << 7;
pub const TF: u64 = 1 << 8;
pub const IF: u64 = 1 << 9;
pub const DF: u64 = 1 << 10;
pub const OF: u64 = 1 << 11;
pub const ID: u64 = 1 << 21;

pub inline fn parity8(v: u8) u64 {
    return if ((@popCount(v) & 1) == 0) PF else 0;
}

pub inline fn evalCc(rflags: u64, cc: u4) bool {
    const cf = (rflags & CF) != 0;
    const zf = (rflags & ZF) != 0;
    const sf = (rflags & SF) != 0;
    const of = (rflags & OF) != 0;
    const pf = (rflags & PF) != 0;
    return switch (cc) {
        0 => of,
        1 => !of,
        2 => cf,
        3 => !cf,
        4 => zf,
        5 => !zf,
        6 => cf or zf,
        7 => !cf and !zf,
        8 => sf,
        9 => !sf,
        10 => pf,
        11 => !pf,
        12 => sf != of,
        13 => sf == of,
        14 => zf or (sf != of),
        15 => !zf and (sf == of),
    };
}

pub inline fn getGpr(r: *const Regs, idx: u4, size: u8, has_rex: bool) u64 {
    return switch (size) {
        8 => if (!has_rex and idx >= 4 and idx < 8) (r.gpr[idx - 4] >> 8) & 0xff else r.gpr[idx] & 0xff,
        16 => r.gpr[idx] & 0xffff,
        32 => r.gpr[idx] & 0xffff_ffff,
        else => r.gpr[idx],
    };
}

pub inline fn setGpr(r: *Regs, idx: u4, size: u8, has_rex: bool, val: u64) void {
    switch (size) {
        8 => {
            if (!has_rex and idx >= 4 and idx < 8) {
                r.gpr[idx - 4] = (r.gpr[idx - 4] & ~@as(u64, 0xff00)) | ((val & 0xff) << 8);
            } else {
                r.gpr[idx] = (r.gpr[idx] & ~@as(u64, 0xff)) | (val & 0xff);
            }
        },
        16 => r.gpr[idx] = (r.gpr[idx] & ~@as(u64, 0xffff)) | (val & 0xffff),
        32 => r.gpr[idx] = val & 0xffff_ffff,
        else => r.gpr[idx] = val,
    }
}

pub inline fn getAddrReg(r: *const Regs, idx: u4, addr_size: u8) u64 {
    return if (addr_size == 64) r.gpr[idx] else if (addr_size == 32) r.gpr[idx] & 0xffff_ffff else r.gpr[idx] & 0xffff;
}

pub inline fn setAddrReg(r: *Regs, idx: u4, addr_size: u8, val: u64) void {
    if (addr_size == 64) {
        r.gpr[idx] = val;
    } else if (addr_size == 32) {
        r.gpr[idx] = val & 0xffff_ffff;
    } else {
        r.gpr[idx] = (r.gpr[idx] & ~@as(u64, 0xffff)) | (val & 0xffff);
    }
}

pub inline fn segBase(r: *const Regs, seg: u8) u64 {
    if (r.is_compat == 0) {
        return switch (seg) {
            5 => r.fs_base,
            6 => r.gs_base,
            else => 0,
        };
    }
    return switch (seg) {
        5 => blk: {
            const sel = r.fs;
            if (sel != 0 and (sel & 4) == 0) {
                const idx = sel >> 3;
                if (idx >= 6 and idx <= 8) break :blk r.tls_base[idx - 6];
            }
            break :blk r.fs_base;
        },
        6 => blk: {
            const sel = r.gs;
            if (sel != 0 and (sel & 4) == 0) {
                const idx = sel >> 3;
                if (idx >= 6 and idx <= 8) break :blk r.tls_base[idx - 6];
            }
            break :blk r.gs_base;
        },
        else => 0,
    };
}

pub inline fn zeroYmmHi(r: *Regs, idx: u4) void {
    r.ymm[idx][2] = 0;
    r.ymm[idx][3] = 0;
}

pub inline fn getXmm(r: *const Regs, idx: u4) [2]u64 {
    return .{ r.ymm[idx][0], r.ymm[idx][1] };
}

pub inline fn setXmmSse(r: *Regs, idx: u4, v: [2]u64) void {
    r.ymm[idx][0] = v[0];
    r.ymm[idx][1] = v[1];
}

pub inline fn setXmmVex(r: *Regs, idx: u4, v: [2]u64) void {
    r.ymm[idx][0] = v[0];
    r.ymm[idx][1] = v[1];
    r.ymm[idx][2] = 0;
    r.ymm[idx][3] = 0;
}

pub inline fn getYmm(r: *const Regs, idx: u4) [4]u64 {
    return r.ymm[idx];
}

pub inline fn setYmm(r: *Regs, idx: u4, v: [4]u64) void {
    r.ymm[idx] = v;
}

pub inline fn x87Top(r: *const Regs) u3 {
    return @truncate((r.fpu_sw >> 11) & 7);
}

pub inline fn x87SetTop(r: *Regs, top: u3) void {
    r.fpu_sw = (r.fpu_sw & ~@as(u16, 0x3800)) | (@as(u16, top) << 11);
}

pub inline fn x87Phys(r: *const Regs, i: u3) u3 {
    return x87Top(r) +% i;
}

pub inline fn x87Tag(r: *const Regs, phys: u3) u2 {
    return @truncate((r.fpu_tw >> (@as(u4, phys) * 2)) & 3);
}

pub inline fn x87SetTag(r: *Regs, phys: u3, tag: u2) void {
    const sh: u4 = @as(u4, phys) * 2;
    r.fpu_tw = (r.fpu_tw & ~(@as(u16, 3) << sh)) | (@as(u16, tag) << sh);
}

pub inline fn isCanonicalOrCompat(r: *const Regs, va: u64) bool {
    if (r.is_compat != 0) return va < 0x1_0000_0000;
    const top = va >> 47;
    return top == 0 or top == 0x1ffff;
}

pub inline fn maskVa(r: *const Regs, va: u64) u64 {
    return if (r.is_compat != 0) va & 0xffff_ffff else va;
}

pub fn checkAccessVa(s: St, va: u64) Error!u64 {
    const masked = maskVa(s.r, va);
    if (s.r.is_compat == 0 and (masked >> 47) != 0 and (masked >> 47) != 0x1ffff) {
        return error.PageFault;
    }
    return masked;
}

pub inline fn readMem(s: St, comptime T: type, va: u64) Error!T {
    const mva = maskVa(s.r, va);
    return s.m.load(T, mva);
}

pub inline fn writeMem(s: St, comptime T: type, va: u64, v: T) Error!void {
    const mva = maskVa(s.r, va);
    return s.m.store(T, mva, v);
}

pub inline fn readMem128(s: St, va: u64) Error![2]u64 {
    const mva = maskVa(s.r, va);
    const lo = try s.m.load(u64, mva);
    const hi = try s.m.load(u64, maskVa(s.r, mva +% 8));
    return .{ lo, hi };
}

pub inline fn writeMem128(s: St, va: u64, v: [2]u64) Error!void {
    const mva = maskVa(s.r, va);
    const mva2 = maskVa(s.r, mva +% 8);
    try s.m.probe(mva, .write);
    try s.m.probe(mva2, .write);
    try s.m.store(u64, mva, v[0]);
    try s.m.store(u64, mva2, v[1]);
}

pub inline fn readMem256(s: St, va: u64) Error![4]u64 {
    const mva = maskVa(s.r, va);
    const w0 = try s.m.load(u64, mva);
    const w1 = try s.m.load(u64, maskVa(s.r, mva +% 8));
    const w2 = try s.m.load(u64, maskVa(s.r, mva +% 16));
    const w3 = try s.m.load(u64, maskVa(s.r, mva +% 24));
    return .{ w0, w1, w2, w3 };
}

pub inline fn writeMem256(s: St, va: u64, v: [4]u64) Error!void {
    const mva = maskVa(s.r, va);
    try s.m.probe(mva, .write);
    try s.m.probe(maskVa(s.r, mva +% 8), .write);
    try s.m.probe(maskVa(s.r, mva +% 16), .write);
    try s.m.probe(maskVa(s.r, mva +% 24), .write);
    try s.m.store(u64, mva, v[0]);
    try s.m.store(u64, maskVa(s.r, mva +% 8), v[1]);
    try s.m.store(u64, maskVa(s.r, mva +% 16), v[2]);
    try s.m.store(u64, maskVa(s.r, mva +% 24), v[3]);
}

pub fn ill(s: St, raw: u64) Exit {
    @branchHint(.cold);
    s.h.trap = .illegal;
    s.h.trap_val = raw;
    return .trap;
}

pub fn fpe(s: St, code: u64) Exit {
    @branchHint(.cold);
    s.h.trap = .fpe;
    s.h.trap_val = code;
    return .trap;
}

pub fn gpf(s: St) Exit {
    @branchHint(.cold);
    s.h.trap = .gpf;
    s.h.trap_val = 0;
    return .trap;
}

pub fn bp(s: St) Exit {
    @branchHint(.cold);
    s.h.trap = .breakpoint;
    s.h.trap_val = 0xcc;
    return .trap;
}

pub fn misaligned(s: St, addr: u64) Exit {
    @branchHint(.cold);
    s.h.trap = .misaligned;
    s.h.trap_val = addr;
    return .trap;
}

pub fn syscall(s: St, entry_kind: u64) Exit {
    s.h.trap = .syscall;
    s.h.trap_val = entry_kind;
    return .trap;
}

pub fn nextRng(s: St) u64 {
    const p = s.priv();
    const s0 = p.rng_s0;
    var s1 = p.rng_s1;
    const res = std.math.rotl(u64, s0 +% s1, 17) +% s0;
    s1 ^= s0;
    p.rng_s0 = std.math.rotl(u64, s0, 49) ^ s1 ^ (s1 << 21);
    p.rng_s1 = std.math.rotl(u64, s1, 28);
    return res;
}
