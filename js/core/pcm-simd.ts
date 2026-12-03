// SPDX-License-Identifier: MIT
// Copyright (C) 2026 mizchi

// Generated from pcm-simd.zig with Zig 0.16.0, from the repository root:
// zig build-exe js/core/pcm-simd.zig -target wasm32-freestanding -mcpu=mvp+simd128 \
//   -O ReleaseFast -fno-entry -fstrip -rdynamic --stack 0 --max-memory=65536 \
//   -femit-bin=/tmp/pcm-simd.wasm
// Embed the resulting bytes so the SDK can run directly from source.
const wasm = new Uint8Array([
	0, 97, 115, 109, 1, 0, 0, 0, 1, 10, 2, 96, 1, 127, 1, 127, 96, 0, 1, 127,
	3, 4, 3, 0, 1, 1, 4, 5, 1, 112, 1, 1, 1, 5, 4, 1, 1, 1, 1, 6,
	6, 1, 127, 1, 65, 0, 11, 7, 47, 4, 6, 109, 101, 109, 111, 114, 121, 2, 0, 6,
	112, 99, 109, 83, 49, 54, 0, 0, 9, 112, 99, 109, 79, 102, 102, 115, 101, 116, 0, 1,
	13, 115, 99, 114, 97, 116, 99, 104, 79, 102, 102, 115, 101, 116, 0, 2, 10, 217, 3, 3,
	196, 3, 5, 3, 127, 1, 123, 1, 127, 2, 123, 1, 127, 65, 0, 33, 1, 2, 64, 32,
	0, 65, 128, 192, 0, 75, 13, 0, 2, 64, 2, 64, 32, 0, 65, 8, 79, 13, 0, 65,
	1, 33, 2, 65, 0, 33, 3, 12, 1, 11, 253, 12, 0, 0, 0, 0, 0, 0, 0, 0,
	0, 0, 0, 0, 0, 0, 0, 0, 33, 4, 65, 0, 33, 5, 65, 128, 128, 128, 128, 0,
	33, 1, 65, 128, 128, 130, 128, 0, 33, 2, 3, 64, 32, 1, 65, 16, 106, 32, 2, 253,
	0, 4, 0, 34, 6, 253, 168, 1, 253, 250, 1, 253, 12, 0, 0, 0, 56, 0, 0, 0,
	56, 0, 0, 0, 56, 0, 0, 0, 56, 34, 7, 253, 230, 1, 253, 11, 4, 0, 32, 1,
	32, 6, 253, 167, 1, 253, 250, 1, 32, 7, 253, 230, 1, 253, 11, 4, 0, 32, 2, 65,
	16, 106, 33, 2, 32, 1, 65, 32, 106, 33, 1, 32, 6, 32, 4, 253, 80, 33, 4, 32,
	5, 65, 16, 106, 33, 8, 32, 5, 65, 8, 106, 34, 3, 33, 5, 32, 8, 32, 0, 77,
	13, 0, 11, 32, 4, 253, 83, 65, 1, 115, 33, 2, 11, 2, 64, 32, 3, 32, 0, 79,
	13, 0, 32, 3, 65, 1, 114, 33, 1, 2, 64, 32, 0, 65, 1, 113, 69, 13, 0, 32,
	3, 65, 2, 116, 32, 3, 65, 1, 116, 47, 1, 128, 128, 130, 128, 0, 34, 5, 65, 16,
	116, 65, 16, 117, 178, 67, 0, 0, 0, 56, 148, 56, 2, 128, 128, 128, 128, 0, 32, 2,
	32, 5, 65, 255, 255, 3, 113, 69, 113, 33, 2, 32, 1, 33, 3, 11, 32, 0, 32, 1,
	70, 13, 0, 32, 0, 32, 3, 107, 33, 8, 32, 3, 65, 1, 116, 65, 128, 128, 130, 128,
	0, 106, 33, 1, 32, 3, 65, 2, 116, 65, 128, 128, 128, 128, 0, 106, 33, 5, 3, 64,
	32, 5, 32, 1, 47, 1, 0, 34, 0, 65, 16, 116, 65, 16, 117, 178, 67, 0, 0, 0,
	56, 148, 56, 2, 0, 32, 5, 65, 4, 106, 32, 1, 65, 2, 106, 47, 1, 0, 34, 3,
	65, 16, 116, 65, 16, 117, 178, 67, 0, 0, 0, 56, 148, 56, 2, 0, 32, 2, 32, 0,
	65, 255, 255, 3, 113, 69, 113, 32, 3, 65, 255, 255, 3, 113, 69, 113, 33, 2, 32, 1,
	65, 4, 106, 33, 1, 32, 5, 65, 8, 106, 33, 5, 32, 8, 65, 126, 106, 34, 8, 13,
	0, 11, 11, 32, 2, 65, 1, 113, 33, 1, 11, 32, 1, 11, 8, 0, 65, 128, 128, 128,
	128, 0, 11, 8, 0, 65, 128, 128, 130, 128, 0, 11,
]);

interface Simd {
	scratch: Uint8Array;
	pcm: Float32Array;
	pcmS16(count: number): number;
}

let simd: Simd | null | undefined;

function getSimd(): Simd | null {
	if (simd !== undefined) return simd;
	try {
		const { memory, scratchOffset, pcmOffset, pcmS16 } = new WebAssembly.Instance(new WebAssembly.Module(wasm)).exports as {
			memory: WebAssembly.Memory;
			scratchOffset(): number;
			pcmOffset(): number;
			pcmS16(count: number): number;
		};
		simd = {
			scratch: new Uint8Array(memory.buffer, scratchOffset(), 2 * 8192),
			pcm: new Float32Array(memory.buffer, pcmOffset(), 8192),
			pcmS16,
		};
	} catch {
		simd = null;
	}
	return simd;
}

/** Convert a PCM chunk and return its silence flag, or leave it to JavaScript. */
export function simdPcmS16(data: Uint8Array, out: Float32Array): boolean | undefined {
	if (out.length < 256 || out.length > 8192) return;
	const host = getSimd();
	if (!host) return;
	host.scratch.set(data.subarray(0, out.length * 2));
	const silent = host.pcmS16(out.length) === 1;
	out.set(host.pcm.subarray(0, out.length));
	return silent;
}
