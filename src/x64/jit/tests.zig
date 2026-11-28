const std = @import("std");
const t = std.testing;
const kw = @import("kw_h");
const kwemu = @import("../../emu/kwemu.zig");
const jc = @import("../../emu/jitcore.zig");
const state = @import("../state.zig");
const xrun = @import("../run.zig");
const tier = @import("../tier.zig");
const emit_mod = @import("emit.zig");

const Cpu = kwemu.Cpu;
const Regs = xrun.Regs;

pub const Hook = struct {
    irq: ?*u32 = null,
    cpu: ?*Cpu = null,
    flush_every: u32 = 0,
    compiles: u32 = 0,
    flushes: u32 = 0,
};

pub var hook: Hook = .{};

pub fn compileHook() void {
    hook.compiles += 1;
    if (hook.irq) |p| p.* = 1;
    if (hook.cpu) |cpu| {
        if (hook.flush_every != 0 and hook.compiles % hook.flush_every == 0) {
            if (@atomicLoad(u32, &cpu.jit_busy, .seq_cst) == 1) {
                @atomicStore(u32, &cpu.flush_all, 1, .seq_cst);
                hook.flushes += 1;
            }
        }
    }
}

const pa_base: u64 = 0x8000_0000;
const PTE_V: u64 = 1 << 0;
const PTE_R: u64 = 1 << 1;
const PTE_W: u64 = 1 << 2;
const PTE_X: u64 = 1 << 3;
const PTE_U: u64 = 1 << 4;
const PTE_A: u64 = 1 << 6;
const PTE_D: u64 = 1 << 7;

const Machine = struct {
    gpa: std.mem.Allocator,
    mem: []align(4096) u8,
    next: u64 = 0,
    root: u64 = 0,
    cpu: *Cpu,
    regs: Regs = .{},

    fn init(gpa: std.mem.Allocator, is_compat: bool) !Machine {
        const mem = try gpa.alignedAlloc(u8, .fromByteUnits(4096), 2 << 20);
        @memset(mem, 0);
        const cpu_mem = try gpa.alignedAlloc(u8, .fromByteUnits(8), kwemu.cpu_size);
        const cpu: *Cpu = @ptrCast(cpu_mem.ptr);
        xrun.cpuInit(cpu);
        var m: Machine = .{ .gpa = gpa, .mem = mem, .cpu = cpu };
        if (is_compat) {
            m.regs.is_compat = 1;
            m.regs.cs = 0x23;
            m.regs.ss = 0x2b;
        }
        cpu.phys_base = @intFromPtr(mem.ptr) -% pa_base;
        m.root = m.frame();
        kwemu.setPgd(cpu, m.root);
        return m;
    }

    fn deinit(m: *Machine) void {
        m.cpu.resetCache();
        m.gpa.free(m.mem);
        const p: [*]align(8) u8 = @ptrCast(m.cpu);
        const sl: []align(8) u8 = p[0..kwemu.cpu_size];
        m.gpa.free(sl);
    }

    fn frame(m: *Machine) u64 {
        const pa = pa_base + m.next;
        m.next += 4096;
        return pa;
    }

    fn bytes(m: *Machine, pa: u64) []u8 {
        return m.mem[@intCast(pa - pa_base)..][0..4096];
    }

    fn tbl(m: *Machine, pa: u64) *[512]u64 {
        return @ptrCast(@alignCast(m.bytes(pa).ptr));
    }

    fn slot(m: *Machine, va: u64) *u64 {
        var t_pa = m.root;
        var level: u6 = 3;
        while (level > 0) : (level -= 1) {
            const e = &m.tbl(t_pa)[@intCast((va >> (12 + 9 * level)) & 511)];
            if (e.* & PTE_V == 0) {
                const f = m.frame();
                e.* = ((f >> 12) << 10) | PTE_V;
            }
            t_pa = (e.* >> 10) << 12;
        }
        return &m.tbl(t_pa)[@intCast((va >> 12) & 511)];
    }

    fn mapPage(m: *Machine, va: u64, perms: u64) []u8 {
        const s = m.slot(va);
        if (s.* & PTE_V == 0) {
            const pa = m.frame();
            s.* = ((pa >> 12) << 10) | PTE_V | PTE_U | PTE_A | PTE_D | perms;
            return m.bytes(pa);
        }
        s.* |= perms | PTE_U | PTE_A | PTE_D;
        return m.bytes((s.* >> 10) << 12);
    }

    fn code(m: *Machine, va: u64, bs: []const u8) void {
        var off: usize = 0;
        var cur = va;
        while (off < bs.len) {
            const page = m.mapPage(cur & ~@as(u64, 0xfff), PTE_R | PTE_X);
            const p_off: usize = @intCast(cur & 0xfff);
            const n = @min(4096 - p_off, bs.len - off);
            @memcpy(page[p_off..][0..n], bs[off..][0..n]);
            off += n;
            cur +%= n;
        }
        m.cpu.flushRange(va, va + bs.len + 4096);
    }

    fn mapData(m: *Machine, va: u64, npages: usize, perms: u64) void {
        for (0..npages) |i| {
            _ = m.mapPage(va + i * 4096, perms);
        }
    }

    fn setupStack(m: *Machine, sp_top: u64) void {
        m.mapData(sp_top - 8192, 2, PTE_R | PTE_W);
        m.regs.gpr[state.RSP] = sp_top - 256;
    }

    fn run(m: *Machine, budget: u64) u32 {
        m.cpu.budget = budget;
        return xrun.run(m.cpu, &m.regs);
    }

    fn runRef(m: *Machine, budget: u64) u32 {
        m.cpu.budget = budget;
        return xrun.runRef(m.cpu, &m.regs);
    }
};

fn expectEqMachines(a: *const Machine, b: *const Machine, ev_a: u32, ev_b: u32) !void {
    if (ev_a != ev_b or a.cpu.ev.access != b.cpu.ev.access or a.cpu.ev.addr != b.cpu.ev.addr or a.cpu.icount != b.cpu.icount) {
        std.debug.print("ev/icount mismatch: tier=({},{},{x},ic={}) ref=({},{},{x},ic={}) rip=({x},{x})\n", .{
            ev_a, a.cpu.ev.access, a.cpu.ev.addr, a.cpu.icount,
            ev_b, b.cpu.ev.access, b.cpu.ev.addr, b.cpu.icount,
            a.regs.rip, b.regs.rip,
        });
        return error.TestUnexpectedResult;
    }
    if (!std.mem.eql(u8, std.mem.asBytes(&a.regs), std.mem.asBytes(&b.regs))) {
        std.debug.print("regs mismatch at rip={x}: fl=({x},{x})\n", .{ a.regs.rip, a.regs.rflags, b.regs.rflags });
        for (0..16) |i| {
            if (a.regs.gpr[i] != b.regs.gpr[i]) {
                std.debug.print("  gpr[{}]: tier={x} ref={x}\n", .{ i, a.regs.gpr[i], b.regs.gpr[i] });
            }
        }
        for (0..16) |i| {
            if (!std.mem.eql(u64, &a.regs.ymm[i], &b.regs.ymm[i])) {
                std.debug.print("  ymm[{}]: tier={any} ref={any}\n", .{ i, a.regs.ymm[i], b.regs.ymm[i] });
            }
        }
        return error.TestUnexpectedResult;
    }
    if (!std.mem.eql(u8, a.mem, b.mem)) {
        std.debug.print("mem mismatch at rip={x}\n", .{a.regs.rip});
        return error.TestUnexpectedResult;
    }
}

fn jitStats(m: *Machine) if (jc.enabled) *jc.State else void {
    if (jc.enabled) return &m.cpu.priv.jit;
}

test "x64 jit: a hand-back resumes at op k with flags and regs preserved" {
    var m = try Machine.init(t.allocator, false);
    defer m.deinit();
    m.code(0x10000, &.{
        0xbb, 0x01, 0x00, 0x00, 0x00,
        0xb9, 0x05, 0x00, 0x00, 0x00,
        0x01, 0xcb,
        0x0f, 0x31,
        0x01, 0xcb,
        0x0f, 0x05,
    });
    m.regs.rip = 0x10000;
    try t.expectEqual(@as(u32, kw.KW_EV_SYSCALL), m.run(100));
    try t.expectEqual(@as(u64, 0x10012), m.regs.rip);
    try t.expectEqual(@as(u64, 6), m.cpu.icount);
    try t.expectEqual(@as(u64, 11), m.regs.gpr[state.RBX]);
    if (jc.enabled) {
        const st = jitStats(&m);
        try t.expect(st.compiles >= 1);
        try t.expect(st.handbacks >= 1);
        try t.expectEqual(@as(u64, 0), st.fails);
    }
}

test "x64 jit: self-loop retires exact budget in 64-bit and 32-bit modes" {
    for ([_]bool{ false, true }) |compat| {
        for ([_]u64{ 1, 2, 3, 999, 1000, 1001 }) |budget| {
            var m = try Machine.init(t.allocator, compat);
            defer m.deinit();
            m.code(0x10000, &.{
                0xb8, 0x07, 0x00, 0x00, 0x00,
                0xeb, 0xf9,
            });
            m.regs.rip = 0x10000;
            try t.expectEqual(@as(u32, kw.KW_EV_BUDGET), m.run(budget));
            try t.expectEqual(budget, m.cpu.icount);
            try t.expectEqual(@as(u64, if (budget % 2 == 0) 0x10000 else 0x10005), m.regs.rip);
            try t.expectEqual(@as(u64, 7), m.regs.gpr[state.RAX]);
            if (jc.enabled and budget >= 1000) {
                try t.expect(jitStats(&m).entries <= 2);
                try t.expectEqual(@as(u64, 0), jitStats(&m).fails);
            }
        }
    }
}

test "x64 jit: compiled self-loop polls irq_pending at back edge" {
    if (!jc.enabled) return error.SkipZigTest;
    var m = try Machine.init(t.allocator, false);
    defer m.deinit();
    var irq: u32 = 0;
    m.cpu.irq_pending = &irq;
    m.code(0x10000, &.{
        0xb8, 0x07, 0x00, 0x00, 0x00,
        0xeb, 0xf9,
    });
    m.regs.rip = 0x10000;
    hook = .{ .irq = &irq };
    defer hook = .{};
    try t.expectEqual(@as(u32, kw.KW_EV_INTERRUPT), m.run(100_000));
    try t.expectEqual(@as(u64, 2), m.cpu.icount);
    try t.expectEqual(@as(u64, 0x10000), m.regs.rip);
}

test "x64 jit: compiled self-loop polls code epoch at back edge" {
    if (!jc.enabled) return error.SkipZigTest;
    for ([_]bool{ false, true }) |changed| {
        var m = try Machine.init(t.allocator, false);
        defer m.deinit();
        m.code(0x10000, &.{
            0xb8, 0x07, 0x00, 0x00, 0x00,
            0xeb, 0xf9,
        });
        m.regs.rip = 0x10000;
        var fake: u64 = m.cpu.priv.x64.seen_epoch +% @intFromBool(changed);
        m.cpu.priv.x64.epoch_ptr = @intFromPtr(&fake);
        try t.expectEqual(@as(u32, kw.KW_EV_BUDGET), m.run(1000));
        try t.expectEqual(@as(u64, 1000), m.cpu.icount);
        try t.expectEqual(@as(u64, 0x10000), m.regs.rip);
        const entries = jitStats(&m).entries;
        if (changed) try t.expect(entries >= 450) else try t.expectEqual(@as(u64, 1), entries);
    }
}

test "x64 jit: cross-page region forms in 64-bit and 32-bit modes" {
    for ([_]bool{ false, true }) |compat| {
        var budgets: [24]u64 = undefined;
        for (0..20) |i| budgets[i] = i + 1;
        budgets[20..].* = .{ 1000, 9999, 10000, 10001 };
        for (budgets) |budget| {
            var ms: [2]Machine = .{ try Machine.init(t.allocator, compat), try Machine.init(t.allocator, compat) };
            defer for (&ms) |*m| m.deinit();
            for (&ms) |*m| {
                m.code(0x10000, &.{
                    0xb8, 0x01, 0x00, 0x00, 0x00,
                    0xba, 0x03, 0x00, 0x00, 0x00,
                    0xe9, 0xf1, 0xff, 0x00, 0x00,
                });
                m.code(0x20000, &.{
                    0xb9, 0x05, 0x00, 0x00, 0x00,
                    0xe9, 0xf6, 0xff, 0xfe, 0xff,
                });
                m.regs.rip = 0x10000;
                for (0..4) |k| m.regs.gpr[k] = 0x1111 * (k + 7);
                if (jc.enabled) m.cpu.priv.jit.grow_threshold = 1;
            }
            const ev_t = ms[0].run(budget);
            const ev_r = ms[1].runRef(budget);
            try expectEqMachines(&ms[0], &ms[1], ev_t, ev_r);
            if (jc.enabled and budget >= 1000) {
                const st = jitStats(&ms[0]);
                try t.expect(st.exit_grows >= 1);
                try t.expect(st.entries < 100);
                try t.expectEqual(@as(u64, 0), st.fails);
            }
        }
    }
}

test "x64 jit: flush during compile looks block up again" {
    if (!jc.enabled) return error.SkipZigTest;
    var m = try Machine.init(t.allocator, false);
    defer m.deinit();
    m.code(0x10000, &.{
        0xb8, 0x01, 0x00, 0x00, 0x00,
        0xb9, 0x05, 0x00, 0x00, 0x00,
        0x0f, 0x05,
    });
    m.regs.rip = 0x10000;
    hook = .{ .cpu = m.cpu, .flush_every = 1 };
    defer hook = .{};
    try t.expectEqual(@as(u32, kw.KW_EV_SYSCALL), m.run(100));
    try t.expectEqual(@as(u64, 5), m.regs.gpr[state.RCX]);
    try t.expectEqual(@as(u64, 3), m.cpu.icount);
    try t.expect(hook.flushes >= 1);
}

test "x64 jit: nursery resets and tenured ring keep running variable-length code" {
    for ([_]u64{ 512, 2048, 8192 }) |ten| {
        var ms: [2]Machine = .{ try Machine.init(t.allocator, false), try Machine.init(t.allocator, false) };
        defer for (&ms) |*m| m.deinit();
        for (&ms) |*m| {
            var buf: [64]u8 = undefined;
            for (0..14) |p| {
                const va = 0x40000 + p * 4096;
                var idx: usize = 0;
                for (0..10) |_| {
                    buf[idx..][0..4].* = .{ 0x48, 0x83, 0xc3, 0x01 };
                    idx += 4;
                }
                const disp: i32 = 4096 - @as(i32, @intCast(idx + 5));
                buf[idx] = 0xe9;
                std.mem.writeInt(i32, buf[idx + 1 ..][0..4], disp, .little);
                idx += 5;
                m.code(va, buf[0..idx]);
            }
            const last = 0x40000 + 14 * 4096;
            const back_disp: i32 = @as(i32, @intCast(@as(i64, 0x40000) - @as(i64, @intCast(last + 9))));
            var tail: [11]u8 = .{
                0x48, 0xff, 0xc9,
                0x0f, 0x85, 0,    0,    0,    0,
                0x0f, 0x05,
            };
            std.mem.writeInt(i32, tail[5..9], back_disp, .little);
            m.code(last, &tail);
            m.regs.rip = 0x40000;
            m.regs.gpr[state.RCX] = 8;
            m.cpu.priv.nursery = 300;
            m.cpu.priv.ten_mask = ten - 1;
            m.cpu.resetCache();
        }
        const ev_t = ms[0].run(1 << 20);
        const ev_r = ms[1].runRef(1 << 20);
        try expectEqMachines(&ms[0], &ms[1], ev_t, ev_r);
        try t.expectEqual(@as(u32, kw.KW_EV_SYSCALL), ev_t);
        try t.expectEqual(@as(u64, 1120), ms[0].regs.gpr[state.RBX]);
    }
}

fn pushInsn(buf: []u8, pos: *usize, insn: []const u8) void {
    @memcpy(buf[pos.*..][0..insn.len], insn);
    pos.* += insn.len;
}

test "x64 jit: targeted ALU, lazy flags, shifts, imul, cmov, setcc, bmi, stack, fs tls" {
    var ms: [2]Machine = .{ try Machine.init(t.allocator, false), try Machine.init(t.allocator, false) };
    defer for (&ms) |*m| m.deinit();
    var prog: [512]u8 = undefined;
    var n: usize = 0;

    pushInsn(&prog, &n, &.{ 0xb8, 0xff, 0xff, 0xff, 0x7f });
    pushInsn(&prog, &n, &.{ 0xbb, 0x02, 0x00, 0x00, 0x00 });
    pushInsn(&prog, &n, &.{ 0x01, 0xd8 });
    pushInsn(&prog, &n, &.{ 0x0f, 0x90, 0xc1 });
    pushInsn(&prog, &n, &.{ 0x48, 0x89, 0xc2 });
    pushInsn(&prog, &n, &.{ 0x48, 0x83, 0xc2, 0x05 });
    pushInsn(&prog, &n, &.{ 0x48, 0x83, 0xda, 0x01 });
    pushInsn(&prog, &n, &.{ 0x48, 0x83, 0xd2, 0x01 });
    pushInsn(&prog, &n, &.{ 0x48, 0xff, 0xc0 });
    pushInsn(&prog, &n, &.{ 0x48, 0xff, 0xc8 });
    pushInsn(&prog, &n, &.{ 0x48, 0xf7, 0xd8 });
    pushInsn(&prog, &n, &.{ 0x48, 0xf7, 0xd0 });
    pushInsn(&prog, &n, &.{ 0x48, 0xc1, 0xe0, 0x03 });
    pushInsn(&prog, &n, &.{ 0x48, 0xc1, 0xf8, 0x01 });
    pushInsn(&prog, &n, &.{ 0x48, 0xd3, 0xe0 });
    pushInsn(&prog, &n, &.{ 0x48, 0x0f, 0xaf, 0xc3 });
    pushInsn(&prog, &n, &.{ 0x48, 0x6b, 0xf0, 0xfd });
    pushInsn(&prog, &n, &.{ 0x48, 0x39, 0xde });
    pushInsn(&prog, &n, &.{ 0x48, 0x0f, 0x4c, 0xc6 });
    pushInsn(&prog, &n, &.{ 0x0f, 0xc8 });
    pushInsn(&prog, &n, &.{ 0xf3, 0x48, 0x0f, 0xb8, 0xc0 });
    pushInsn(&prog, &n, &.{ 0xf3, 0x48, 0x0f, 0xbd, 0xd8 });
    pushInsn(&prog, &n, &.{ 0xf3, 0x48, 0x0f, 0xbc, 0xc8 });
    pushInsn(&prog, &n, &.{ 0xc4, 0xe2, 0xe2, 0xf7, 0xc3 });
    pushInsn(&prog, &n, &.{ 0x50 });
    pushInsn(&prog, &n, &.{ 0x5f });
    pushInsn(&prog, &n, &.{ 0x64, 0x48, 0x89, 0x04, 0x25, 0x20, 0x00, 0x00, 0x00 });
    pushInsn(&prog, &n, &.{ 0x64, 0x4c, 0x8b, 0x04, 0x25, 0x20, 0x00, 0x00, 0x00 });
    pushInsn(&prog, &n, &.{ 0x0f, 0x05 });

    for (&ms) |*m| {
        m.mapData(0x20000, 1, PTE_R | PTE_W);
        m.setupStack(0x30000);
        m.regs.fs_base = 0x20000;
        m.regs.gpr[state.RCX] = 2;
        m.code(0x10000, prog[0..n]);
        m.regs.rip = 0x10000;
    }
    const ev_t = ms[0].run(1000);
    const ev_r = ms[1].runRef(1000);
    try expectEqMachines(&ms[0], &ms[1], ev_t, ev_r);
    try t.expectEqual(@as(u32, kw.KW_EV_SYSCALL), ev_t);
}

test "x64 jit: targeted SIMD, AVX2, AES-NI, SHA-256" {
    var ms: [2]Machine = .{ try Machine.init(t.allocator, false), try Machine.init(t.allocator, false) };
    defer for (&ms) |*m| m.deinit();
    var prog: [512]u8 = undefined;
    var n: usize = 0;

    pushInsn(&prog, &n, &.{ 0xc5, 0xfd, 0x6f, 0x07 });
    pushInsn(&prog, &n, &.{ 0xc5, 0xfd, 0x6f, 0x4f, 0x20 });
    pushInsn(&prog, &n, &.{ 0xc5, 0xfd, 0xfe, 0xd1 });
    pushInsn(&prog, &n, &.{ 0xc5, 0xed, 0xef, 0xd8 });
    pushInsn(&prog, &n, &.{ 0xc4, 0xe2, 0x65, 0x00, 0xe1 });
    pushInsn(&prog, &n, &.{ 0xc5, 0xfd, 0xd7, 0xc4 });
    pushInsn(&prog, &n, &.{ 0x66, 0x0f, 0x38, 0xdc, 0xc1 });
    pushInsn(&prog, &n, &.{ 0x66, 0x0f, 0x38, 0xdd, 0xc1 });
    pushInsn(&prog, &n, &.{ 0x66, 0x0f, 0x38, 0xdb, 0xd0 });
    pushInsn(&prog, &n, &.{ 0x66, 0x0f, 0x38, 0xde, 0xc2 });
    pushInsn(&prog, &n, &.{ 0x66, 0x0f, 0x38, 0xdf, 0xc2 });
    pushInsn(&prog, &n, &.{ 0x0f, 0x38, 0xcc, 0xc1 });
    pushInsn(&prog, &n, &.{ 0x0f, 0x38, 0xcd, 0xc1 });
    pushInsn(&prog, &n, &.{ 0x0f, 0x38, 0xcb, 0xc9 });
    pushInsn(&prog, &n, &.{ 0xc5, 0xfd, 0x7f, 0x4f, 0x40 });
    pushInsn(&prog, &n, &.{ 0xc5, 0xf8, 0x77 });
    pushInsn(&prog, &n, &.{ 0x0f, 0x05 });

    for (&ms) |*m| {
        m.mapData(0x20000, 2, PTE_R | PTE_W);
        const dp = m.bytes((m.slot(0x20000).* >> 10) << 12);
        for (0..64) |i| dp[i] = @truncate(i * 13 + 7);
        m.regs.gpr[state.RDI] = 0x20000;
        m.code(0x10000, prog[0..n]);
        m.regs.rip = 0x10000;
    }
    const ev_t = ms[0].run(1000);
    const ev_r = ms[1].runRef(1000);
    try expectEqMachines(&ms[0], &ms[1], ev_t, ev_r);
    try t.expectEqual(@as(u32, kw.KW_EV_SYSCALL), ev_t);
}

fn genRandomProgram(r: std.Random, buf: []u8, code_va: u64, data_va: u64, is_compat: bool) usize {
    var pos: usize = 0;
    const n_steps: usize = 20 + r.uintLessThan(usize, 24);
    for (0..n_steps) |_| {
        if (pos + 24 >= buf.len) break;
        const d: u8 = @intCast(r.uintLessThan(u32, if (is_compat) 7 else 14));
        const s: u8 = @intCast(r.uintLessThan(u32, if (is_compat) 7 else 14));
        const d_lo = d & 7;
        const s_lo = s & 7;
        const rex_w: u8 = if (is_compat) 0 else @intFromBool(r.boolean());
        const rex: u8 = 0x40 | (rex_w << 3) | ((s >> 3) << 2) | (d >> 3);
        const modrm: u8 = 0xc0 | (s_lo << 3) | d_lo;

        switch (r.uintLessThan(u32, 16)) {
            0 => {
                const opk: u8 = @intCast(r.uintLessThan(u32, 8));
                const opc: u8 = (opk << 3) | 1;
                if (!is_compat and (rex != 0x40)) {
                    buf[pos] = rex;
                    pos += 1;
                }
                buf[pos] = opc;
                buf[pos + 1] = modrm;
                pos += 2;
            },
            1 => {
                const opk: u8 = @intCast(r.uintLessThan(u32, 8));
                if (!is_compat and (rex_w != 0 or d >= 8)) {
                    buf[pos] = 0x40 | (rex_w << 3) | (d >> 3);
                    pos += 1;
                }
                buf[pos] = 0x83;
                buf[pos + 1] = 0xc0 | (opk << 3) | d_lo;
                buf[pos + 2] = r.int(u8);
                pos += 3;
            },
            2 => {
                if (!is_compat and (rex_w != 0 or d >= 8)) {
                    buf[pos] = 0x40 | (rex_w << 3) | (d >> 3);
                    pos += 1;
                }
                buf[pos] = 0xb8 | d_lo;
                std.mem.writeInt(u32, buf[pos + 1 ..][0..4], r.int(u32), .little);
                pos += 5;
                if (rex_w != 0) {
                    buf[pos - 5] = 0x40 | (d >> 3);
                }
            },
            3 => {
                const sub: u8 = switch (r.uintLessThan(u32, 3)) {
                    0 => 4,
                    1 => 5,
                    else => 7,
                };
                if (!is_compat and (rex_w != 0 or d >= 8)) {
                    buf[pos] = 0x40 | (rex_w << 3) | (d >> 3);
                    pos += 1;
                }
                buf[pos] = 0xc1;
                buf[pos + 1] = 0xc0 | (sub << 3) | d_lo;
                buf[pos + 2] = @intCast(r.uintLessThan(u32, 40));
                pos += 3;
            },
            4 => {
                if (!is_compat and (rex_w != 0 or d >= 8 or s >= 8)) {
                    buf[pos] = 0x40 | (rex_w << 3) | ((d >> 3) << 2) | (s >> 3);
                    pos += 1;
                }
                buf[pos] = 0x0f;
                buf[pos + 1] = 0xaf;
                buf[pos + 2] = 0xc0 | (d_lo << 3) | s_lo;
                pos += 3;
            },
            5 => {
                const cc: u8 = @intCast(r.uintLessThan(u32, 16));
                if (!is_compat and (rex_w != 0 or d >= 8 or s >= 8)) {
                    buf[pos] = 0x40 | (rex_w << 3) | ((d >> 3) << 2) | (s >> 3);
                    pos += 1;
                }
                buf[pos] = 0x0f;
                buf[pos + 1] = 0x40 | cc;
                buf[pos + 2] = 0xc0 | (d_lo << 3) | s_lo;
                pos += 3;
            },
            6 => {
                const cc: u8 = @intCast(r.uintLessThan(u32, 16));
                if (!is_compat and d >= 8) {
                    buf[pos] = 0x40 | (d >> 3);
                    pos += 1;
                }
                buf[pos] = 0x0f;
                buf[pos + 1] = 0x90 | cc;
                buf[pos + 2] = 0xc0 | d_lo;
                pos += 3;
            },
            7 => {
                const is_dec: u8 = @intFromBool(r.boolean());
                if (!is_compat and (rex_w != 0 or d >= 8)) {
                    buf[pos] = 0x40 | (rex_w << 3) | (d >> 3);
                    pos += 1;
                }
                buf[pos] = 0xff;
                buf[pos + 1] = 0xc0 | (is_dec << 3) | d_lo;
                pos += 2;
            },
            8 => {
                if (!is_compat and (rex_w != 0 or d >= 8)) {
                    buf[pos] = 0x40 | (rex_w << 3) | (d >> 3);
                    pos += 1;
                }
                buf[pos] = 0xf7;
                buf[pos + 1] = 0xd0 | (if (r.boolean()) @as(u8, 8) else @as(u8, 0)) | d_lo;
                pos += 2;
            },
            9 => {
                const base_reg: u8 = 7;
                const off_imm: u32 = @intCast(r.uintLessThan(u32, 64) * 8);
                if (!is_compat) {
                    buf[pos] = 0x40 | (rex_w << 3) | ((d >> 3) << 2);
                    pos += 1;
                }
                buf[pos] = if (r.boolean()) 0x8b else 0x89;
                buf[pos + 1] = 0x80 | (d_lo << 3) | base_reg;
                std.mem.writeInt(i32, buf[pos + 2 ..][0..4], @intCast(off_imm), .little);
                pos += 6;
            },
            10 => {
                const xd: u8 = @intCast(r.uintLessThan(u32, if (is_compat) 8 else 16));
                const xs: u8 = @intCast(r.uintLessThan(u32, if (is_compat) 8 else 16));
                const op_b: u8 = switch (r.uintLessThan(u32, 5)) {
                    0 => 0xfe,
                    1 => 0xef,
                    2 => 0x76,
                    3 => 0xda,
                    else => 0xf8,
                };
                buf[pos] = 0x66;
                pos += 1;
                if (!is_compat and (xd >= 8 or xs >= 8)) {
                    buf[pos] = 0x40 | ((xd >> 3) << 2) | (xs >> 3);
                    pos += 1;
                }
                buf[pos] = 0x0f;
                buf[pos + 1] = op_b;
                buf[pos + 2] = 0xc0 | ((xd & 7) << 3) | (xs & 7);
                pos += 3;
            },
            11 => {
                buf[pos] = 0x50 | d_lo;
                buf[pos + 1] = 0x58 | s_lo;
                pos += 2;
            },
            12 => {
                const cc: u8 = @intCast(r.uintLessThan(u32, 16));
                buf[pos] = 0x70 | cc;
                buf[pos + 1] = 0x03;
                buf[pos + 2] = 0x83;
                buf[pos + 3] = 0xc0 | d_lo;
                buf[pos + 4] = 0x17;
                pos += 5;
            },
            13 => {
                buf[pos] = 0x0f;
                buf[pos + 1] = 0xc8 | d_lo;
                pos += 2;
            },
            14 => {
                if (is_compat) {
                    buf[pos] = 0x90;
                    pos += 1;
                } else {
                    const xd: u8 = @intCast(r.uintLessThan(u32, 8));
                    const xs: u8 = @intCast(r.uintLessThan(u32, 8));
                    buf[pos..][0..5].* = .{ 0xc5, 0xfd ^ (xs << 3), 0xfe, 0xc0 | (xd << 3) | xs, 0x90 };
                    pos += 5;
                }
            },
            else => {
                if (!is_compat) {
                    buf[pos] = 0x48;
                    pos += 1;
                }
                buf[pos..][0..3].* = .{ 0x85, modrm, 0x90 };
                pos += 3;
            },
        }
        if (pos + 24 >= buf.len) break;
        _ = .{ code_va, data_va };
    }

    if (pos + 16 < buf.len) {
        buf[pos..][0..11].* = .{
            0x83, 0xe9, 0x01,
            0x75, @bitCast(@as(i8, -@as(i8, @intCast(@min(pos + 5, 110))))),
            0x0f, 0x05,
            0x90, 0x90, 0x90, 0x90,
        };
        if (pos > 105) {
            buf[pos + 3] = 0x90;
            buf[pos + 4] = 0x90;
        }
        pos += 7;
    }
    return pos;
}

test "x64 jit: regression edge cases (shift-1 OF, sbb signed Jcc, generic loop end, head load before add)" {
    const cases = [_]struct {
        code: []const u8,
        rcx: u64 = 1,
        rdx: u64 = 0,
        rdi_val: u64 = 0x1234,
        flags: u64 = 0x202,
    }{
        .{ .code = &.{ 0xb8, 0x00, 0x00, 0x00, 0x40, 0xd1, 0xe0, 0x0f, 0x90, 0xc3, 0x7c, 0x02, 0xfe, 0xc3, 0x7e, 0x01, 0x90, 0x0f, 0x05 } },
        .{ .code = &.{ 0xb8, 0xff, 0xff, 0xff, 0x7f, 0xd1, 0xe8, 0x0f, 0x90, 0xc3, 0x7f, 0x02, 0xfe, 0xc3, 0x0f, 0x05 } },
        .{ .code = &.{ 0xb8, 0x05, 0x00, 0x00, 0x00, 0x19, 0xc0, 0x7c, 0x02, 0xfe, 0xc3, 0x7e, 0x02, 0xfe, 0xc2, 0x0f, 0x05 }, .flags = 0x203 },
        .{ .code = &.{ 0xb8, 0x01, 0x00, 0x00, 0x00, 0xe2, 0xfe, 0xe3, 0x02, 0xeb, 0x02, 0x0f, 0x05 }, .rcx = 4 },
        .{ .code = &.{ 0x48, 0x8b, 0x07, 0x48, 0x83, 0xc0, 0x05, 0x48, 0xff, 0xc9, 0x75, 0xf4, 0x0f, 0x05 }, .rcx = 5 },
    };

    for (cases) |tc| {
        var ms: [2]Machine = .{ try Machine.init(t.allocator, false), try Machine.init(t.allocator, false) };
        defer for (&ms) |*m| m.deinit();
        for (&ms) |*m| {
            m.mapData(0x20000, 1, PTE_R | PTE_W);
            const dp = m.bytes((m.slot(0x20000).* >> 10) << 12);
            std.mem.writeInt(u64, dp[0..8], tc.rdi_val, .little);
            m.setupStack(0x30000);
            m.regs.gpr[state.RDI] = 0x20000;
            m.regs.gpr[state.RCX] = tc.rcx;
            m.regs.gpr[state.RDX] = tc.rdx;
            m.regs.rflags = tc.flags;
            m.code(0x10000, tc.code);
            m.regs.rip = 0x10000;
        }
        const ev_t = ms[0].run(1000);
        const ev_r = ms[1].runRef(1000);
        try expectEqMachines(&ms[0], &ms[1], ev_t, ev_r);
        if (jc.enabled) try t.expectEqual(@as(u64, 0), jitStats(&ms[0]).fails);
    }
}

test "x64 jit: randomized 64-bit instruction fuzz vs reference in lockstep" {
    var prog: [512]u8 = undefined;
    for (1..121) |seed| {
        var prng = std.Random.DefaultPrng.init(seed);
        const r = prng.random();
        const len = genRandomProgram(r, &prog, 0x10000, 0x20000, false);

        var ms: [2]Machine = .{ try Machine.init(t.allocator, false), try Machine.init(t.allocator, false) };
        defer for (&ms) |*m| m.deinit();
        for (&ms) |*m| {
            m.mapData(0x20000, 2, PTE_R | PTE_W);
            m.setupStack(0x40000);
            m.code(0x10000, prog[0..len]);
            m.regs.rip = 0x10000;
            m.regs.gpr[state.RDI] = 0x20000;
            m.regs.gpr[state.RCX] = 3;
            if (seed % 5 == 0) {
                m.cpu.priv.nursery = 240;
                m.cpu.priv.ten_mask = 511;
                m.cpu.resetCache();
            }
        }
        for (0..8) |i| ms[0].regs.ymm[i] = .{ r.int(u64), r.int(u64), r.int(u64), r.int(u64) };
        for (0..14) |i| {
            if (i != state.RDI and i != state.RSP and i != state.RCX) ms[0].regs.gpr[i] = r.int(u64);
        }
        ms[1].regs = ms[0].regs;
        if (jc.enabled and seed % 7 == 0) hook = .{ .cpu = ms[0].cpu, .flush_every = 1 };
        defer hook = .{};

        const budget: u64 = 100 + (seed % 3) * 1000;
        const ev_t = ms[0].run(budget);
        const ev_r = ms[1].runRef(budget);
        try expectEqMachines(&ms[0], &ms[1], ev_t, ev_r);
        if (jc.enabled) try t.expectEqual(@as(u64, 0), jitStats(&ms[0]).fails);
    }
}

test "x64 jit: randomized 32-bit compat instruction fuzz vs reference in lockstep" {
    var prog: [512]u8 = undefined;
    for (1..81) |seed| {
        var prng = std.Random.DefaultPrng.init(seed + 10000);
        const r = prng.random();
        const len = genRandomProgram(r, &prog, 0x10000, 0x20000, true);

        var ms: [2]Machine = .{ try Machine.init(t.allocator, true), try Machine.init(t.allocator, true) };
        defer for (&ms) |*m| m.deinit();
        for (&ms) |*m| {
            m.mapData(0x20000, 2, PTE_R | PTE_W);
            m.setupStack(0x40000);
            m.code(0x10000, prog[0..len]);
            m.regs.rip = 0x10000;
            m.regs.gpr[state.RDI] = 0x20000;
            m.regs.gpr[state.RCX] = 3;
        }
        for (0..8) |i| ms[0].regs.ymm[i] = .{ r.int(u64), r.int(u64), r.int(u64), r.int(u64) };
        for (0..7) |i| {
            if (i != state.RDI and i != state.RSP and i != state.RCX) ms[0].regs.gpr[i] = r.int(u32);
        }
        ms[1].regs = ms[0].regs;
        const budget: u64 = 100 + (seed % 3) * 1000;
        const ev_t = ms[0].run(budget);
        const ev_r = ms[1].runRef(budget);
        try expectEqMachines(&ms[0], &ms[1], ev_t, ev_r);
        if (jc.enabled) try t.expectEqual(@as(u64, 0), jitStats(&ms[0]).fails);
    }
}
