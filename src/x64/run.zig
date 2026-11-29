const std = @import("std");
const core = @import("../cpu/core.zig");
const kwemu = @import("../emu/kwemu.zig");
const c = @import("state.zig");
const d = @import("decode.zig");
const tier = @import("tier.zig");
const kw_h = @import("kw_h");

pub const Regs = c.Regs;
const Cpu = kwemu.Cpu;

const poll_every: u32 = 64;

comptime {
    const H = kw_h.struct_kw_regs;
    std.debug.assert(@sizeOf(Regs) == @sizeOf(H));
    std.debug.assert(@sizeOf(Regs) == 992);
    std.debug.assert(@alignOf(Regs) == 32 and @alignOf(H) == 32);
    for (.{ "gpr", "rip", "rflags", "orig_rax", "fs_base", "gs_base", "cs", "ss", "ds", "es", "fs", "gs", "is_compat", "tls_base", "tls_limit", "tls_flags", "seg_base", "seg_limit", "seg_attr", "mxcsr", "xcr0", "fpu_cw", "fpu_sw", "fpu_tw", "fpu_fop", "fpu_rip", "fpu_rdp", "st", "ymm", "interrupt_shadow" }) |f| {
        std.debug.assert(@offsetOf(Regs, f) == @offsetOf(H, f));
    }
    for (.{
        "sse3",   "pclmulqdq", "ssse3", "fma",   "cx16",    "sse4_1",   "sse4_2", "movbe",
        "popcnt", "aes",       "xsave", "avx",   "f16c",    "rdrand",   "bmi1",   "avx2",
        "bmi2",   "rdseed",    "sha",   "lzcnt", "lahf_lm", "xsaveopt", "xsavec", "fsgsbase",
        "ia32",
    }, .{
        kw_h.KW_X64_ISA_SSE3,    kw_h.KW_X64_ISA_PCLMULQDQ, kw_h.KW_X64_ISA_SSSE3,  kw_h.KW_X64_ISA_FMA,
        kw_h.KW_X64_ISA_CX16,    kw_h.KW_X64_ISA_SSE4_1,    kw_h.KW_X64_ISA_SSE4_2, kw_h.KW_X64_ISA_MOVBE,
        kw_h.KW_X64_ISA_POPCNT,  kw_h.KW_X64_ISA_AES,       kw_h.KW_X64_ISA_XSAVE,  kw_h.KW_X64_ISA_AVX,
        kw_h.KW_X64_ISA_F16C,    kw_h.KW_X64_ISA_RDRAND,    kw_h.KW_X64_ISA_BMI1,   kw_h.KW_X64_ISA_AVX2,
        kw_h.KW_X64_ISA_BMI2,    kw_h.KW_X64_ISA_RDSEED,    kw_h.KW_X64_ISA_SHA,    kw_h.KW_X64_ISA_LZCNT,
        kw_h.KW_X64_ISA_LAHF_LM, kw_h.KW_X64_ISA_XSAVEOPT,  kw_h.KW_X64_ISA_XSAVEC, kw_h.KW_X64_ISA_FSGSBASE,
        kw_h.KW_X64_ISA_IA32,
    }) |name, v| {
        std.debug.assert(c.featureBit(@field(c.Feature, name)) == v);
    }
    std.debug.assert(@intFromEnum(core.Kind.fpe) == kw_h.KW_EV_FPE);
    std.debug.assert(@intFromEnum(core.Kind.gpf) == kw_h.KW_EV_GPF);
}

pub fn run(cpu: *Cpu, regs: *Regs) u32 {
    return tier.run(cpu, regs);
}

pub fn runRef(cpu: *Cpu, regs: *Regs) u32 {
    const start = cpu.budget;
    var left = start;
    defer {
        cpu.budget = left;
        cpu.icount +%= start - left;
    }
    cpu.priv.x64.debug_changed = false;
    const irq = cpu.irq_pending;
    if (irq) |p| if (p.* != 0 and regs.interrupt_shadow == 0) return tier.stopEvent(cpu, .interrupt, .entry, 0);
    const h = &cpu.priv.hart;
    const s: c.St = .{ .r = regs, .h = h, .m = cpu };
    var since_poll: u32 = 0;
    while (true) {
        if (left == 0) return tier.stopEvent(cpu, .budget, .budget, 0);
        const e = d.step(s) catch |err| {
            cpu.priv.smc = 0;
            if (err != error.PageFault) {
                _ = c.accessTrap(s, err);
                return tier.trapEvent(cpu, regs);
            }
            cpu.ev = .{ .kind = @intFromEnum(core.Kind.fault), .access = cpu.priv.fault_access, .addr = cpu.priv.fault_addr, .insn = 0 };
            return @intFromEnum(core.Kind.fault);
        };
        cpu.priv.smc = 0;
        if (cpu.priv.x64.debug_changed and e != .trap) {
            left -= 1;
            return tier.stopEvent(cpu, .interrupt, .reference, 0);
        }
        switch (e) {
            .next => {
                left -= 1;
                since_poll += 1;
                if (since_poll < poll_every) continue;
            },
            .jump => left -= 1,
            .trap => {
                if (c.retiredTrap(h)) left -= 1;
                return tier.trapEvent(cpu, regs);
            },
        }
        since_poll = 0;
        if (irq) |p| if (p.* != 0 and regs.interrupt_shadow == 0) return tier.stopEvent(cpu, .interrupt, .reference, 0);
    }
}

pub fn cpuInit(cpu: *Cpu) void {
    kwemu.cpuInit(cpu);
    cpu.priv.x64 = .{ .isa = c.implemented };
    tier.epochInit(cpu);
}

pub fn setIsa(cpu: *Cpu, isa: u64) u64 {
    cpu.priv.x64.isa = c.consistentIsa(isa & c.implemented);
    cpu.resetCache();
    return cpu.priv.x64.isa;
}

pub fn exportAbi() void {
    @export(&kw_cpu_init, .{ .name = "kw_cpu_init" });
    @export(&kw_run, .{ .name = "kw_run" });
    @export(&kw_set_pgd, .{ .name = "kw_set_pgd" });
    @export(&kw_flush_tlb_all, .{ .name = "kw_flush_tlb_all" });
    @export(&kw_flush_tlb_range, .{ .name = "kw_flush_tlb_range" });
    @export(&kw_clear_reservation, .{ .name = "kw_clear_reservation" });
    @export(&kw_abi_version, .{ .name = "kw_abi_version" });
    @export(&kw_isa_supported, .{ .name = "kw_isa_supported" });
    @export(&kw_set_isa, .{ .name = "kw_set_isa" });
    @export(&kw_complete_entropy, .{ .name = "kw_complete_entropy" });
    @export(&kw_host_reset, .{ .name = "kw_host_reset" });
    @export(&kw_debug_run_ref, .{ .name = "kw_debug_run_ref" });
    @export(&kw_debug_last_stop, .{ .name = "kw_debug_last_stop" });
    if (kwemu.stats_on) @export(&kw_debug_stats, .{ .name = "kw_debug_stats" });
    if (kwemu.stats_on and @import("../emu/jitcore.zig").enabled)
        @export(&kwemu.kw_debug_cpu_of_jit_buf, .{ .name = "kw_debug_cpu_of_jit_buf" });
}

fn kw_debug_run_ref(cpu: *Cpu, regs: *Regs) callconv(.c) u32 {
    return runRef(cpu, regs);
}

fn kw_debug_last_stop(cpu: *Cpu, block: *u64) callconv(.c) u32 {
    block.* = cpu.priv.x64.stop_block;
    return cpu.priv.x64.stop_tier;
}

fn kw_debug_stats(cpu: *Cpu, out: *kwemu.Stats) callconv(.c) void {
    const n = @sizeOf(kwemu.Stats) / 8;
    const src: *volatile [n]u64 = @ptrCast(&cpu.priv.stats);
    const dst: *volatile [n]u64 = @ptrCast(out);
    for (0..n) |i| dst[i] = src[i];
}

fn kw_cpu_init(cpu: *Cpu) callconv(.c) void {
    cpuInit(cpu);
}

fn kw_run(cpu: *Cpu, regs: *Regs) callconv(.c) u32 {
    return run(cpu, regs);
}

fn kw_complete_entropy(cpu: *Cpu, regs: *Regs, value: u64, success: u32) callconv(.c) void {
    c.completeEntropy(.{ .r = regs, .h = &cpu.priv.hart, .m = cpu }, value, success != 0);
}

fn kw_set_pgd(cpu: *Cpu, pgd: u64) callconv(.c) void {
    kwemu.setPgd(cpu, pgd);
}

fn kw_flush_tlb_all(cpu: *Cpu) callconv(.c) void {
    cpu.flushAll();
}

fn kw_flush_tlb_range(cpu: *Cpu, start: u64, end: u64) callconv(.c) void {
    cpu.flushRange(start, end);
}

fn kw_clear_reservation(cpu: *Cpu) callconv(.c) void {
    kwemu.clearReservation(cpu);
}

fn kw_abi_version() callconv(.c) u32 {
    return kwemu.abi_version;
}

fn kw_isa_supported() callconv(.c) u64 {
    return c.implemented;
}

fn kw_set_isa(cpu: *Cpu, isa: u64) callconv(.c) u64 {
    return setIsa(cpu, isa);
}

fn kw_host_reset(cpu: *Cpu) callconv(.c) void {
    kwemu.hostReset(cpu);
    tier.epochInit(cpu);
}

export fn kw_load_segment(regs: *Regs, index: u32, selector: u32) u64 {
    if (index >= 6) return @as(u64, 13) << 32;
    return @import("segment.zig").load(regs, @intCast(index), @truncate(selector));
}
