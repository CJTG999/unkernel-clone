const jit_tests = @import("x64/jit/tests.zig");

export fn kwemu_test_compile_hook() void {
    jit_tests.compileHook();
}

test {
    _ = @import("x64/jit/emit.zig");
    _ = jit_tests;
    _ = @import("emu/kwemu.zig");
}
