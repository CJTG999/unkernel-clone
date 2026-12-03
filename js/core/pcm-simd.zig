// SPDX-License-Identifier: MIT
// Copyright (C) 2026 mizchi

var scratch: [2 * 8192]u8 align(16) = undefined;
var pcm: [8192]f32 align(16) = undefined;

export fn scratchOffset() usize {
    return @intFromPtr(&scratch);
}

export fn pcmOffset() usize {
    return @intFromPtr(&pcm);
}

// Convert signed little-endian samples and report whether they were all zero.
export fn pcmS16(count: usize) u32 {
    if (count > pcm.len) return 0;
    const Input = @Vector(8, i16);
    const Output = @Vector(4, f32);
    const scale: Output = @splat(1.0 / 32768.0);
    const low: @Vector(4, i32) = .{ 0, 1, 2, 3 };
    const high: @Vector(4, i32) = .{ 4, 5, 6, 7 };
    var any: Input = @splat(0);
    var i: usize = 0;
    while (i + 8 <= count) : (i += 8) {
        const source: *const Input = @ptrCast(@alignCast(&scratch[i * 2]));
        const target: *[2]Output = @ptrCast(@alignCast(&pcm[i]));
        const lanes = source.*;
        any |= lanes;
        target[0] = @as(Output, @floatFromInt(@shuffle(i16, lanes, undefined, low))) * scale;
        target[1] = @as(Output, @floatFromInt(@shuffle(i16, lanes, undefined, high))) * scale;
    }
    var silent = !@reduce(.Or, any != @as(Input, @splat(0)));
    while (i < count) : (i += 1) {
        const sample: *const i16 = @ptrCast(@alignCast(&scratch[i * 2]));
        pcm[i] = @as(f32, @floatFromInt(sample.*)) / 32768.0;
        silent = silent and sample.* == 0;
    }
    return @intFromBool(silent);
}
