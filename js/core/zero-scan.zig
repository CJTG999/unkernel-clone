// SPDX-License-Identifier: MIT
// Copyright (C) 2026 mizchi

const Vec = @Vector(16, u8);
const group_bytes = 4 * @sizeOf(Vec);
var scratch: [65536]u8 align(@sizeOf(Vec)) = undefined;

export fn scratchOffset() usize {
    return @intFromPtr(&scratch);
}

// The host fills scratch with one block, in whole 64-byte groups.
export fn isZero(length: usize) u32 {
    if (length > scratch.len or length % group_bytes != 0) return 0;
    var offset: usize = 0;
    while (offset < length) : (offset += group_bytes) {
        const lanes: *const [4]Vec = @ptrCast(@alignCast(&scratch[offset]));
        const any = lanes[0] | lanes[1] | lanes[2] | lanes[3];
        if (@reduce(.Or, any != @as(Vec, @splat(0)))) return 0;
    }
    return 1;
}
