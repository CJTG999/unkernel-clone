// SPDX-License-Identifier: MIT
// Copyright (C) 2026 Pooya Parsa <pooya@pi0.io>
// Copyright (C) 2026 mizchi

// Generated from net-checksum.zig with Zig 0.16.0, from the repository root:
// zig build-exe js/core/net-checksum.zig -target wasm32-freestanding -mcpu=mvp+simd128 \
//   -O ReleaseFast -fno-entry -fstrip -rdynamic --stack 0 --max-memory=65536 \
//   -femit-bin=/tmp/net-checksum.wasm
// Embed the resulting bytes so the SDK can run directly from source.
const wasm = new Uint8Array([
	0, 97, 115, 109, 1, 0, 0, 0, 1, 10, 2, 96, 1, 127, 1, 127, 96, 0, 1, 127,
	3, 3, 2, 0, 1, 4, 5, 1, 112, 1, 1, 1, 5, 4, 1, 1, 1, 1, 6, 6,
	1, 127, 1, 65, 0, 11, 7, 34, 3, 6, 109, 101, 109, 111, 114, 121, 2, 0, 5, 115,
	117, 109, 49, 54, 0, 0, 13, 115, 99, 114, 97, 116, 99, 104, 79, 102, 102, 115, 101, 116,
	0, 1, 10, 219, 2, 2, 207, 2, 5, 1, 127, 1, 123, 1, 127, 2, 123, 2, 127, 65,
	0, 33, 1, 2, 64, 32, 0, 65, 255, 255, 3, 75, 13, 0, 253, 12, 0, 0, 0, 0,
	0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 33, 2, 2, 64, 2, 64, 32, 0,
	65, 16, 79, 13, 0, 65, 0, 33, 3, 32, 2, 33, 4, 12, 1, 11, 65, 0, 33, 1,
	32, 2, 33, 4, 3, 64, 32, 4, 32, 1, 65, 128, 128, 128, 128, 0, 106, 253, 0, 4,
	0, 32, 2, 253, 13, 1, 0, 3, 2, 5, 4, 7, 6, 9, 8, 11, 10, 13, 12, 15,
	14, 34, 5, 253, 170, 1, 253, 174, 1, 33, 4, 32, 2, 32, 5, 253, 169, 1, 253, 174,
	1, 33, 2, 32, 1, 65, 32, 106, 33, 6, 32, 1, 65, 16, 106, 34, 3, 33, 1, 32,
	6, 32, 0, 77, 13, 0, 11, 11, 32, 2, 32, 4, 253, 174, 1, 34, 2, 32, 2, 32,
	2, 253, 13, 8, 9, 10, 11, 12, 13, 14, 15, 0, 1, 2, 3, 0, 1, 2, 3, 253,
	174, 1, 34, 2, 32, 2, 32, 2, 253, 13, 4, 5, 6, 7, 0, 1, 2, 3, 0, 1,
	2, 3, 0, 1, 2, 3, 253, 174, 1, 253, 27, 0, 33, 1, 2, 64, 2, 64, 32, 3,
	65, 1, 114, 32, 0, 73, 13, 0, 32, 3, 33, 7, 12, 1, 11, 3, 64, 32, 3, 65,
	128, 128, 128, 128, 0, 106, 45, 0, 0, 65, 8, 116, 32, 3, 65, 129, 128, 128, 128, 0,
	106, 45, 0, 0, 114, 32, 1, 106, 33, 1, 32, 3, 65, 3, 106, 33, 6, 32, 3, 65,
	2, 106, 34, 7, 33, 3, 32, 6, 32, 0, 73, 13, 0, 11, 11, 32, 7, 32, 0, 79,
	13, 0, 32, 7, 45, 0, 128, 128, 128, 128, 0, 65, 8, 116, 32, 1, 106, 33, 1, 11,
	32, 1, 11, 8, 0, 65, 128, 128, 128, 128, 0, 11,
]);

interface Simd {
	scratch: Uint8Array;
	sum16(length: number): number;
}

let simd: Simd | null | undefined;

function getSimd(): Simd | null {
	if (simd !== undefined) return simd;
	try {
		const { memory, scratchOffset, sum16 } = new WebAssembly.Instance(new WebAssembly.Module(wasm)).exports as {
			memory: WebAssembly.Memory;
			scratchOffset(): number;
			sum16(length: number): number;
		};
		simd = {
			scratch: new Uint8Array(memory.buffer, scratchOffset(), 65536),
			sum16,
		};
	} catch {
		simd = null;
	}
	return simd;
}

function simdSum16(bytes: Uint8Array, off: number, length: number): number | undefined {
	if (length < 512 || length > 65535 || off < 0 || off + length > bytes.length) return;
	const host = getSimd();
	if (!host) return;
	host.scratch.set(bytes.subarray(off, off + length));
	return host.sum16(length) >>> 0;
}

/** Add the big-endian words of an Internet checksum. Pad an odd last byte with zero. */
export function sum16(bytes: Uint8Array, off: number, len: number, sum = 0): number {
	const vectorSum = simdSum16(bytes, off, len);
	if (vectorSum !== undefined) return sum + vectorSum;
	const end = off + len;
	let i = off;
	for (; i + 1 < end; i += 2) sum += (bytes[i]! << 8) | bytes[i + 1]!;
	if (i < end) sum += bytes[i]! << 8;
	return sum;
}

export function fold(sum: number): number {
	while (sum > 0xffff) sum = (sum & 0xffff) + Math.floor(sum / 65536);
	return ~sum & 0xffff;
}
