// SPDX-License-Identifier: MIT
// Copyright (C) 2026 Crashel1
import assert from "node:assert/strict";
import { test } from "node:test";
import { Worker } from "node:worker_threads";
import { readMonotonicNs, shareMonotonicClock } from "../js/core/clock.ts";

test("keeps sub-microsecond precision when aligning worker time origins", () => {
	const clock = shareMonotonicClock(1_800_000_000_000, 0);
	assert.equal(readMonotonicNs(clock, 0.25, 1.00002), 1_250_020);
	assert.equal(readMonotonicNs(clock, 0.25, 1.00004), 1_250_040);
});

test("clamps negative and skewed samples without advancing time artificially", () => {
	const clock = shareMonotonicClock(1000, 0);
	assert.equal(readMonotonicNs(clock, -1, 0.9), 0);
	assert.equal(readMonotonicNs(clock, 0, 2.01), 2_010_000);
	assert.equal(readMonotonicNs(clock, -0.25, 2.25), 2_010_000);
	assert.equal(readMonotonicNs(clock, 0.25, 1.76), 2_010_000);
	assert.equal(readMonotonicNs(clock, -0.25, 2.26), 2_010_000);
	assert.equal(readMonotonicNs(clock, 0, 2.03), 2_030_000);
});

test("a snapshot clock advance reaches all workers", () => {
	const clock = shareMonotonicClock(1000, 100);
	assert.equal(readMonotonicNs(clock, -0.25, 1.25), 101_000_000);
	clock.offset[0] = clock.offset[0]! + 75;
	assert.equal(readMonotonicNs(clock, 0, 2), 177_000_000);
	assert.equal(readMonotonicNs(clock, -0.25, 3.25), 178_000_000);
});

test("host reads and advances the watermark restored in Wasm memory", () => {
	const memory = new WebAssembly.Memory({ initial: 1, maximum: 1, shared: true });
	const latest = new BigInt64Array(memory.buffer, 64, 1);
	Atomics.store(latest, 0, 101_000_000n);
	const clock = shareMonotonicClock(1000, 100, latest);
	assert.equal(readMonotonicNs(clock, 0, 0.5), 101_000_000);
	assert.equal(readMonotonicNs(clock, 0, 2), 102_000_000);
	assert.equal(Atomics.load(latest, 0), 102_000_000n);
});

test("concurrent workers share one nondecreasing watermark", async () => {
	const clock = shareMonotonicClock(1000, 0);
	const barrier = new Int32Array(new SharedArrayBuffer(4));
	const url = new URL("../js/core/clock.ts", import.meta.url).href;
	const jobs = [0, 0.1, -0.1, 0.2].map(originDelta => new Promise<void>((resolve, reject) => {
		const worker = new Worker(`
			import assert from "node:assert/strict";
			import { workerData } from "node:worker_threads";
			import { readMonotonicNs } from ${JSON.stringify(url)};
			const { clock, barrier, originDelta } = workerData;
			Atomics.add(barrier, 0, 1);
			Atomics.notify(barrier, 0);
			while (Atomics.load(barrier, 0) < 4) {
				const count = Atomics.load(barrier, 0);
				if (count < 4) Atomics.wait(barrier, 0, count, 1000);
			}
			let previous = 0;
			for (let i = 0; i < 25_000; i++) {
				const current = readMonotonicNs(clock, originDelta, i / 1000);
				assert(current >= previous);
				previous = current;
			}
		`, { eval: true, workerData: { clock, barrier, originDelta } });
		worker.once("error", reject);
		worker.once("exit", code => code === 0 ? resolve() : reject(new Error(`worker exited ${code}`)));
	}));
	await Promise.all(jobs);
	assert.equal(readMonotonicNs(clock, 0, 0), 25_199_000);
});
