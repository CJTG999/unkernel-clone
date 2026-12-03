// SPDX-License-Identifier: MIT
// Copyright (C) 2026 mizchi

const Words = @Vector(8, u16);
const Sums = @Vector(8, u32);
var scratch: [65536]u8 align(16) = undefined;

export fn scratchOffset() usize {
    return @intFromPtr(&scratch);
}

export fn sum16(length: usize) u32 {
    // One IPv4 packet's length fits in a 16-bit field, and its sum in u32.
    if (length > 65535) return 0;
    var accum: Sums = @splat(0);
    var i: usize = 0;
    while (i + @sizeOf(Words) <= length) : (i += @sizeOf(Words)) {
        const lanes: *const Words = @ptrCast(@alignCast(&scratch[i]));
        const shift: @Vector(8, u4) = @splat(8);
        const network = (lanes.* << shift) | (lanes.* >> shift);
        accum += @intCast(network);
    }
    var sum: u32 = @reduce(.Add, accum);
    while (i + 1 < length) : (i += 2) sum += (@as(u32, scratch[i]) << 8) | scratch[i + 1];
    if (i < length) sum += @as(u32, scratch[i]) << 8;
    return sum;
}
