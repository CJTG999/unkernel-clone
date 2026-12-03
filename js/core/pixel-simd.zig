// SPDX-License-Identifier: MIT
// Copyright (C) 2026 mizchi

const Bytes = @Vector(16, u8);
const rgba_order: @Vector(16, i32) = .{ 2, 1, 0, 3, 6, 5, 4, 7, 10, 9, 8, 11, 14, 13, 12, 15 };
const opaque_alpha: Bytes = .{ 0, 0, 0, 255, 0, 0, 0, 255, 0, 0, 0, 255, 0, 0, 0, 255 };
var scratch: [1024 * 1024]u8 align(16) = undefined;

export fn scratchOffset() usize {
    return @intFromPtr(&scratch);
}

export fn rgba(length: usize) void {
    if (length > scratch.len or length % @sizeOf(Bytes) != 0) return;
    var i: usize = 0;
    while (i < length) : (i += @sizeOf(Bytes)) {
        const lanes: *Bytes = @ptrCast(@alignCast(&scratch[i]));
        lanes.* = @shuffle(u8, lanes.*, undefined, rgba_order) | opaque_alpha;
    }
}
