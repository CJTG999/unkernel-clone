// SPDX-License-Identifier: MIT
// Copyright (C) 2026 mizchi

// Generated from zero-scan.zig with Zig 0.16.0, from the repository root:
// zig build-exe js/core/zero-scan.zig -target wasm32-freestanding -mcpu=mvp+simd128 \
//   -O ReleaseFast -fno-entry -fstrip -rdynamic --stack 0 --max-memory=65536 \
//   -femit-bin=/tmp/zero-scan.wasm
// Embed the resulting bytes so the SDK can also run directly from source.
const zeroModule = new Uint8Array([
	0, 97, 115, 109, 1, 0, 0, 0, 1, 10, 2, 96, 1, 127, 1, 127, 96, 0, 1, 127,
	3, 3, 2, 0, 1, 4, 5, 1, 112, 1, 1, 1, 5, 4, 1, 1, 1, 1, 6, 6,
	1, 127, 1, 65, 0, 11, 7, 35, 3, 6, 109, 101, 109, 111, 114, 121, 2, 0, 6, 105,
	115, 90, 101, 114, 111, 0, 0, 13, 115, 99, 114, 97, 116, 99, 104, 79, 102, 102, 115, 101,
	116, 0, 1, 10, 141, 1, 2, 129, 1, 1, 2, 127, 65, 0, 33, 1, 2, 64, 32, 0,
	65, 128, 128, 4, 75, 13, 0, 32, 0, 65, 63, 113, 13, 0, 65, 1, 33, 1, 32, 0,
	69, 13, 0, 65, 0, 33, 2, 2, 64, 3, 64, 32, 2, 65, 144, 128, 128, 128, 0, 106,
	253, 0, 4, 0, 32, 2, 65, 128, 128, 128, 128, 0, 106, 253, 0, 4, 0, 253, 80, 32,
	2, 65, 160, 128, 128, 128, 0, 106, 253, 0, 4, 0, 253, 80, 32, 2, 65, 176, 128, 128,
	128, 0, 106, 253, 0, 4, 0, 253, 80, 253, 83, 13, 1, 32, 2, 65, 192, 0, 106, 34,
	2, 32, 0, 79, 13, 2, 12, 0, 11, 11, 65, 0, 33, 1, 11, 32, 1, 11, 8, 0,
	65, 128, 128, 128, 128, 0, 11,
]);

const SCRATCH_BYTES = 65536;

interface SimdScan {
	scratch: Uint8Array;
	isZero(length: number): number;
}

let simd: SimdScan | null | undefined;

function getSimdScan(): SimdScan | null {
	if (simd !== undefined) return simd;
	try {
		const { memory, scratchOffset, isZero } = new WebAssembly.Instance(new WebAssembly.Module(zeroModule)).exports as {
			memory: WebAssembly.Memory;
			scratchOffset(): number;
			isZero(length: number): number;
		};
		simd = { scratch: new Uint8Array(memory.buffer, scratchOffset(), SCRATCH_BYTES), isZero };
	} catch {
		simd = null;
	}
	return simd;
}

/** Whether a bulk scan can use Wasm SIMD in this host. */
export function hasSimdZeroScan(): boolean {
	return getSimdScan() !== null;
}

/** Whether the bytes in the given span are all zero. */
export function isZeroBytes(bytes: Uint8Array, offset: number, length: number): boolean {
	const end = offset + length;
	const start = bytes.byteOffset + offset;
	if ((start & 3) !== 0 || (length & 3) !== 0) {
		for (let i = offset; i < end; i++) if (bytes[i]) return false;
		return true;
	}
	const words = new Uint32Array(bytes.buffer, start, length / 4);
	let i = 0;
	if (length >= 4096 && length <= SCRATCH_BYTES && (length & 63) === 0) {
		// Dense data usually needs just the prefix, without a Wasm call or copy.
		if (words[0]! | words[1]! | words[2]! | words[3]! | words[4]! | words[5]! | words[6]! | words[7]!) return false;
		const scan = getSimdScan();
		if (scan) {
			scan.scratch.set(offset === 0 && end === bytes.length ? bytes : bytes.subarray(offset, end));
			return scan.isZero(length) === 1;
		}
		i = 8;
	}
	for (; i + 8 <= words.length; i += 8) {
		if (words[i]! | words[i + 1]! | words[i + 2]! | words[i + 3]! | words[i + 4]! | words[i + 5]! | words[i + 6]! | words[i + 7]!) return false;
	}
	for (; i < words.length; i++) if (words[i]) return false;
	return true;
}
