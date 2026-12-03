// SPDX-License-Identifier: MIT
// Copyright (C) 2026 mizchi

// Generated from pixel-simd.zig with Zig 0.16.0, from the repository root:
// zig build-exe js/core/pixel-simd.zig -target wasm32-freestanding -mcpu=mvp+simd128 \
//   -O ReleaseFast -fno-entry -fstrip -rdynamic --stack 0 --max-memory=1048576 \
//   -femit-bin=/tmp/pixel-simd.wasm
// Embed the resulting bytes so the SDK can run directly from source.
const wasm = new Uint8Array([
	0, 97, 115, 109, 1, 0, 0, 0, 1, 9, 2, 96, 1, 127, 0, 96, 0, 1, 127, 3,
	3, 2, 0, 1, 4, 5, 1, 112, 1, 1, 1, 5, 4, 1, 1, 16, 16, 6, 6, 1,
	127, 1, 65, 0, 11, 7, 33, 3, 6, 109, 101, 109, 111, 114, 121, 2, 0, 4, 114, 103,
	98, 97, 0, 0, 13, 115, 99, 114, 97, 116, 99, 104, 79, 102, 102, 115, 101, 116, 0, 1,
	10, 119, 2, 108, 2, 2, 127, 1, 123, 2, 64, 32, 0, 65, 127, 106, 65, 255, 255, 63,
	75, 13, 0, 32, 0, 65, 15, 113, 13, 0, 65, 0, 33, 1, 3, 64, 32, 1, 65, 128,
	128, 128, 128, 0, 106, 34, 2, 32, 2, 253, 0, 4, 0, 253, 12, 0, 0, 0, 255, 0,
	0, 0, 255, 0, 0, 0, 255, 0, 0, 0, 255, 253, 80, 32, 3, 253, 13, 2, 1, 0,
	3, 6, 5, 4, 7, 10, 9, 8, 11, 14, 13, 12, 15, 253, 11, 4, 0, 32, 1, 65,
	16, 106, 34, 1, 32, 0, 73, 13, 0, 11, 11, 11, 8, 0, 65, 128, 128, 128, 128, 0,
	11,
]);

interface Simd {
	scratch: Uint8Array;
	rgba(length: number): void;
}

let simd: Simd | null | undefined;

function getSimd(): Simd | null {
	if (simd !== undefined) return simd;
	try {
		const { memory, scratchOffset, rgba } = new WebAssembly.Instance(new WebAssembly.Module(wasm)).exports as {
			memory: WebAssembly.Memory;
			scratchOffset(): number;
			rgba(length: number): void;
		};
		simd = {
			scratch: new Uint8Array(memory.buffer, scratchOffset(), 1024 * 1024),
			rgba,
		};
	} catch {
		simd = null;
	}
	return simd;
}

/** Convert whole vectors and return the number of pixels processed. */
export function simdXrgbToRgba(src: Uint32Array, dst: Uint32Array): number {
	// The scalar loop also handles callers passing aliased input and output.
	if (src.length < 1024 || src.buffer === dst.buffer) return 0;
	const host = getSimd();
	if (!host) return 0;
	const length = src.byteLength - (src.byteLength % 16);
	const input = new Uint8Array(src.buffer, src.byteOffset, length);
	const output = new Uint8Array(dst.buffer, dst.byteOffset, length);
	for (let i = 0; i < length; i += host.scratch.length) {
		const chunk = input.subarray(i, i + host.scratch.length);
		host.scratch.set(chunk);
		host.rgba(chunk.length);
		output.set(host.scratch.subarray(0, chunk.length), i);
	}
	return length / 4;
}
