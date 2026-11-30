// SPDX-License-Identifier: MIT
// Copyright (C) 2026 vakharwalad23
// kwtpm's owner end without a kernel (js/core/tpm.ts): TpmHost over
// FakeTpmBackend or a stand-in engine, driven by the messages TpmDevice
// sends. The record (sealed with a key, opened with a recovery code, not
// with another key, its generation), a response held until the store has
// the state, the snapshot part, and the recovery code's format.
//
//   node --test test/tpm-host.test.ts
import test from "node:test";
import assert from "node:assert/strict";
import { FakeTpmBackend, TpmHost, generateRecoveryCode, keySealer, memoryTpmStore, recoverySealer, type TpmBackend, type TpmStore, type TpmUp } from "../js/core/index.ts";

const KEY = new Uint8Array(32).fill(1);
const GET_RANDOM = Uint8Array.from([0x80, 0x01, 0, 0, 0, 12, 0, 0, 0x01, 0x7b, 0, 8]);

function fileStore(): TpmStore & { record: Uint8Array | null; saves: number } {
	const s = {
		record: null as Uint8Array | null, saves: 0, label: "test",
		load: async () => s.record,
		save: async (r: Uint8Array) => {
			s.record = r;
			s.saves++;
		},
	};
	return s;
}

/** A stand-in engine: every command answers success and changes the permanent state to its counter. */
class CountingEngine implements TpmBackend {
	permanent: Uint8Array | undefined;
	n = 0;
	async start(init: { permanent?: Uint8Array }) {
		this.permanent = init.permanent;
	}
	async command() {
		this.n++;
		this.permanent = Uint8Array.of(this.n);
		return { rsp: Uint8Array.from([0x80, 0x01, 0, 0, 0, 10, 0, 0, 0, 0]), permanent: this.permanent };
	}
	async state(kind: "permanent" | "volatile") {
		return kind === "permanent" ? this.permanent ?? new Uint8Array(0) : Uint8Array.of(0xee, this.n);
	}
	close() {}
}

function host(opts: Omit<ConstructorParameters<typeof TpmHost>[0], "send" | "log">) {
	const up: TpmUp[] = [];
	const logs: string[] = [];
	const h = new TpmHost({ send: (ops) => up.push(...ops), log: (m) => logs.push(m), ...opts });
	return { h, up, logs };
}

async function ready(h: TpmHost) {
	h.receive({ op: "init" });
	await h.unlock();
	assert.equal(h.status, "ready");
}

test("an ephemeral TPM on the fake: ready after init, answers a command", async () => {
	const { h, up } = host({ backend: new FakeTpmBackend() });
	await ready(h);
	assert.deepEqual(up[0], { op: "ready" });
	h.receive({ op: "cmd", seq: 7, data: GET_RANDOM });
	await h.shutdown();
	const rsp = up.find((m) => m.op === "rsp");
	assert.ok(rsp && rsp.op === "rsp" && rsp.seq === 7 && rsp.data.length === 20);
});

test("the record: sealed with a key, opened by it and by the recovery code, not by another key", async () => {
	const store = fileStore();
	const code = generateRecoveryCode();
	assert.match(code, /^[A-Z2-7]{4}(-[A-Z2-7]{1,4}){6}$/);
	let { h } = host({ backend: new CountingEngine(), store, sealer: keySealer(KEY) });
	await ready(h);
	await h.addSlot(recoverySealer(code.toLowerCase().replace(/-/g, " ")));
	h.receive({ op: "cmd", seq: 1, data: GET_RANDOM });
	await h.shutdown();
	const rec = JSON.parse(new TextDecoder().decode(store.record!)) as { gen: number; slots: { kind: string }[]; data?: string; plain?: string };
	assert.deepEqual(rec.slots.map((s) => s.kind).sort(), ["key", "recovery"]);
	assert.equal(rec.plain, undefined);
	assert.ok(rec.data);

	for (const sealer of [keySealer(KEY), recoverySealer(code)]) {
		const engine = new CountingEngine();
		({ h } = host({ backend: engine, store, sealer }));
		await ready(h);
		assert.deepEqual([...engine.permanent!], [1]);
		await h.shutdown();
	}
	({ h } = host({ backend: new CountingEngine(), store, sealer: keySealer(new Uint8Array(32).fill(2)) }));
	h.receive({ op: "init" });
	await assert.rejects(h.unlock(), /does not open this TPM/);
	assert.equal(h.status, "failed");
	assert.throws(() => recoverySealer("ABCD"), /26 letters/);
});

test("a response that changed the permanent state waits for the store", async () => {
	let release!: () => void;
	const store = fileStore();
	const save = store.save;
	const { h, up } = host({ backend: new CountingEngine(), store, sealer: keySealer(KEY) });
	await ready(h);
	store.save = (r) => new Promise((res) => (release = () => void save(r).then(res)));
	h.receive({ op: "cmd", seq: 2, data: GET_RANDOM });
	await new Promise((r) => setTimeout(r, 50));
	assert.equal(up.filter((m) => m.op === "rsp").length, 0, "no response before the save");
	release();
	await new Promise((r) => setTimeout(r, 50));
	assert.equal(up.filter((m) => m.op === "rsp").length, 1);
	await h.shutdown();
});

test("the snapshot part: the volatile state sealed, with the record's uid and generation", async () => {
	const store = fileStore();
	const { h, up } = host({ backend: new CountingEngine(), store, sealer: keySealer(KEY) });
	await ready(h);
	h.receive({ op: "snapshot" });
	await h.shutdown();
	const m = up.find((x) => x.op === "snapshot");
	assert.ok(m && m.op === "snapshot" && m.part);
	const rec = JSON.parse(new TextDecoder().decode(store.record!)) as { uid: string; gen: number };
	assert.equal(m.part.uid, rec.uid);
	assert.equal(m.part.gen, rec.gen);
	assert.equal(m.part.permanent, undefined);
	assert.match(m.part.volatile ?? "", /^[^.]+\.[^.]+$/);

	const stale = host({ backend: new CountingEngine(), store, sealer: keySealer(KEY) });
	await assert.rejects(stale.h.prepareRestore({ ...m.part, gen: rec.gen + 1 }), /changed since this snapshot/);
	const empty = host({ backend: new CountingEngine(), store: memoryTpmStore() });
	await assert.rejects(empty.h.prepareRestore(m.part), /changed since this snapshot/);
});

test("a sealer that needs a gesture waits locked; a snapshot then has no engine state, and its restore waits for the unlock again", async () => {
	const store = fileStore();
	const sealer = { ...keySealer(KEY), interactive: true };
	const { h, up } = host({ backend: new CountingEngine(), store, sealer });
	h.receive({ op: "init" });
	await new Promise((r) => setTimeout(r, 20));
	assert.equal(h.status, "locked");
	assert.equal(h.needsUnlock, true);
	h.receive({ op: "snapshot" });
	await new Promise((r) => setTimeout(r, 20));
	const m = up.find((x) => x.op === "snapshot");
	assert.ok(m && m.op === "snapshot");
	assert.deepEqual(m.part, {});
	await h.shutdown();
	const r = host({ backend: new CountingEngine(), store, sealer });
	await r.h.prepareRestore({});
	await new Promise((res) => setTimeout(res, 20));
	assert.equal(r.h.status, "locked");
	await r.h.unlock();
	assert.equal(r.h.status, "ready");
	assert.deepEqual(r.up.at(-1), { op: "ready" });
	await r.h.shutdown();
});

test("a store without a sealer is refused unless insecure, which stores it plainly and says so", async () => {
	assert.throws(() => host({ store: fileStore() }), /needs a sealer/);
	const store = fileStore();
	const { h, logs } = host({ backend: new CountingEngine(), store, insecure: true });
	await ready(h);
	await h.shutdown();
	assert.ok(logs.some((l) => /WARNING: the TPM's state is stored unencrypted/.test(l)));
	assert.ok(JSON.parse(new TextDecoder().decode(store.record!)).plain);
});
