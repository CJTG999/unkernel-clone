// SPDX-License-Identifier: MIT
// Copyright (C) 2026 Crashel1
export interface SharedMonotonicClock {
	readonly timeOrigin: number;
	readonly offset: Float64Array;
	readonly latest: BigInt64Array;
}

export function shareMonotonicClock(timeOrigin: number, offsetMs: number, latest?: BigInt64Array): SharedMonotonicClock {
	const memory = new SharedArrayBuffer(latest ? 8 : 16);
	const offset = new Float64Array(memory, 0, 1);
	offset[0] = offsetMs;
	return { timeOrigin, offset, latest: latest ?? new BigInt64Array(memory, 8, 1) };
}

export function monotonicSampleNs(nowMs: number, offsetMs: number): number {
	return Math.round((nowMs + offsetMs) * 1e6);
}

export function readMonotonicNs(clock: SharedMonotonicClock, originDelta: number, now: number): number {
	const sample = BigInt(monotonicSampleNs(now + originDelta, clock.offset[0]!));
	// Worker origins can differ slightly. Publish a maximum so moving between
	// CPUs cannot take the guest back in time.
	let previous = Atomics.load(clock.latest, 0);
	while (sample > previous) {
		const seen = Atomics.compareExchange(clock.latest, 0, previous, sample);
		if (seen === previous) return Number(sample);
		previous = seen;
	}
	return Number(previous);
}
