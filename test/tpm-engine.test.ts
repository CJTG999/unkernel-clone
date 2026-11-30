// SPDX-License-Identifier: MIT
// Copyright (C) 2026 vakharwalad23
// The TPM engine (js/core/tpm-engine.ts) on kwtpm.wasm (tpm/build.sh), with
// TPM 2.0 commands marshalled here: startup, properties, randomness, PCRs, an
// ECC primary key, a sealed object, a persistent handle; then the state round
// trip a snapshot restore makes, and the dirty flag. No kernel is booted;
// skipped where the module is not built.
//
//   node --test test/tpm-engine.test.ts   (UNKERNEL_TPM_WASM=file takes another module)

import { test } from "node:test";
import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { readFile } from "node:fs/promises";
import { TpmEngine } from "../js/core/tpm-engine.ts";

const WASM = process.env.UNKERNEL_TPM_WASM || new URL("../vendor/build/tpm/kwtpm.wasm", import.meta.url);

const ST_NO_SESSIONS = 0x8001, ST_SESSIONS = 0x8002;
const RH_OWNER = 0x40000001, RS_PW = 0x40000009;
const ALG_SHA256 = 0x000b, ALG_NULL = 0x0010, ALG_AES = 0x0006, ALG_CFB = 0x0043, ALG_ECC = 0x0023, ALG_KEYEDHASH = 0x0008;
const ECC_NIST_P256 = 0x0003;
const CC = {
	EvictControl: 0x120, CreatePrimary: 0x131, Startup: 0x144, Create: 0x153, Load: 0x157, Unseal: 0x15e,
	FlushContext: 0x165, ReadPublic: 0x173, GetCapability: 0x17a, GetRandom: 0x17b, PCR_Read: 0x17e, PCR_Extend: 0x182,
};
const PERSISTENT = 0x81000001;

// Big-endian, as the TPM marshals.
const u16 = (v: number) => [(v >> 8) & 0xff, v & 0xff];
const u32 = (v: number) => [(v >>> 24) & 0xff, (v >> 16) & 0xff, (v >> 8) & 0xff, v & 0xff];
/** A TPM2B: the size, then the bytes. */
const tpm2b = (b: ArrayLike<number> = []) => [...u16(b.length), ...Array.from(b)];

/** A command; `auths` password sessions (TPM_RS_PW, empty password) authorize the first handles. */
function cmd(cc: number, handles: number[], params: number[], auths = 0): Uint8Array {
	const pw = [...u32(RS_PW), ...tpm2b(), 0, ...tpm2b()];
	const area = auths ? [...u32(pw.length * auths), ...Array.from({ length: auths }, () => pw).flat()] : [];
	const body = [...handles.flatMap((h) => u32(h)), ...area, ...params];
	return new Uint8Array([...u16(auths ? ST_SESSIONS : ST_NO_SESSIONS), ...u32(10 + body.length), ...u32(cc), ...body]);
}

class Reader {
	b: Uint8Array;
	off = 0;
	#v: DataView;
	constructor(b: Uint8Array) {
		this.b = b;
		this.#v = new DataView(b.buffer, b.byteOffset, b.byteLength);
	}
	u8(): number { return this.#v.getUint8(this.off++); }
	u16(): number { const v = this.#v.getUint16(this.off); this.off += 2; return v; }
	u32(): number { const v = this.#v.getUint32(this.off); this.off += 4; return v; }
	bytes(n: number): Uint8Array { const v = this.b.slice(this.off, this.off + n); this.off += n; return v; }
	tpm2b(): Uint8Array { return this.bytes(this.u16()); }
	/** A TPM2B with its size, to send back as it came. */
	sized(): number[] { const n = this.#v.getUint16(this.off); return Array.from(this.bytes(2 + n)); }
}

/** Runs `c`, checks TPM_RC_SUCCESS, and returns the `outHandles` handles the response carries and a reader at its parameters. */
function run(tpm: TpmEngine, c: Uint8Array, outHandles = 0): { handles: number[]; r: Reader } {
	const rsp = tpm.command(c);
	const r = new Reader(rsp);
	const tag = r.u16(), size = r.u32(), rc = r.u32();
	const cc = new DataView(c.buffer, c.byteOffset).getUint32(6);
	assert.equal(rc, 0, `command 0x${cc.toString(16)}: TPM_RC 0x${rc.toString(16)}`);
	assert.equal(size, rsp.length);
	const handles = Array.from({ length: outHandles }, () => r.u32());
	if (tag === ST_SESSIONS) r.u32(); // parameterSize
	return { handles, r };
}

/** PCR 0's SHA-256 value. */
function pcr0(tpm: TpmEngine): Uint8Array {
	const { r } = run(tpm, cmd(CC.PCR_Read, [], [...u32(1), ...u16(ALG_SHA256), 3, 1, 0, 0]));
	r.u32(); // pcrUpdateCounter
	for (let n = r.u32(); n > 0; n--) {
		r.u16(); // hash
		r.bytes(r.u8()); // pcrSelect
	}
	assert.equal(r.u32(), 1, "one digest");
	return r.tpm2b();
}

test("TpmEngine: TPM 2.0 commands, the state round trip and the dirty flag", async (t) => {
	const bytes = await readFile(WASM).catch(() => undefined);
	if (!bytes) return t.skip(`${WASM} is missing (tpm/build.sh)`);
	const module = await WebAssembly.compile(bytes);
	const logs: string[] = [];
	const tpm = await TpmEngine.create(module, { profile: '{"Name":"default-v1"}', log: (m) => logs.push(m) });
	assert.equal(tpm.takeDirty(), true, "manufacturing stores the permanent state");

	run(tpm, cmd(CC.Startup, [], u16(0))); // TPM_SU_CLEAR
	assert.equal(tpm.takeDirty(), true, "dirty after Startup");

	// TPM_CAP_TPM_PROPERTIES from TPM_PT_FAMILY_INDICATOR (PT_FIXED)
	let { r } = run(tpm, cmd(CC.GetCapability, [], [...u32(6), ...u32(0x100), ...u32(1)]));
	r.u8(); // moreData
	assert.equal(r.u32(), 6);
	assert.equal(r.u32(), 1);
	assert.equal(r.u32(), 0x100);
	assert.equal(new TextDecoder().decode(r.bytes(4)), "2.0\0");

	({ r } = run(tpm, cmd(CC.GetRandom, [], u16(32))));
	assert.equal(r.tpm2b().length, 32);
	assert.equal(tpm.takeDirty(), false, "not dirty after GetRandom");

	const digest = Array.from({ length: 32 }, (_, i) => i);
	run(tpm, cmd(CC.PCR_Extend, [0], [...u32(1), ...u16(ALG_SHA256), ...digest], 1));
	const extended = createHash("sha256").update(new Uint8Array(32)).update(new Uint8Array(digest)).digest();
	assert.deepEqual(pcr0(tpm), new Uint8Array(extended));

	// An ECC P-256 storage key under the owner hierarchy: fixedTPM, fixedParent,
	// sensitiveDataOrigin, userWithAuth, noDA, restricted, decrypt; AES-128-CFB.
	const eccStorage = [...u16(ALG_ECC), ...u16(ALG_SHA256), ...u32(0x00030472), ...tpm2b(),
		...u16(ALG_AES), ...u16(128), ...u16(ALG_CFB), ...u16(ALG_NULL), ...u16(ECC_NIST_P256), ...u16(ALG_NULL), ...tpm2b(), ...tpm2b()];
	const { handles: [primary] } = run(tpm, cmd(CC.CreatePrimary, [RH_OWNER],
		[...tpm2b([...tpm2b(), ...tpm2b()]), ...tpm2b(eccStorage), ...tpm2b(), ...u32(0)], 1), 1);
	assert.ok(primary! >>> 24 === 0x80, `transient handle 0x${primary!.toString(16)}`);

	// A sealed data object (keyedhash, no scheme): fixedTPM, fixedParent, userWithAuth, noDA.
	const secret = new TextEncoder().encode("kwtpm sealed secret");
	const sealed = [...u16(ALG_KEYEDHASH), ...u16(ALG_SHA256), ...u32(0x00000452), ...tpm2b(), ...u16(ALG_NULL), ...tpm2b()];
	({ r } = run(tpm, cmd(CC.Create, [primary!], [...tpm2b([...tpm2b(), ...tpm2b(secret)]), ...tpm2b(sealed), ...tpm2b(), ...u32(0)], 1)));
	const priv = r.sized(), pub = r.sized();
	const { handles: [item] } = run(tpm, cmd(CC.Load, [primary!], [...priv, ...pub], 1), 1);
	({ r } = run(tpm, cmd(CC.Unseal, [item!], [], 1)));
	assert.deepEqual(r.tpm2b(), secret);
	run(tpm, cmd(CC.FlushContext, [], u32(item!)));

	tpm.takeDirty();
	run(tpm, cmd(CC.EvictControl, [RH_OWNER, primary!], u32(PERSISTENT), 1));
	assert.equal(tpm.takeDirty(), true, "dirty after EvictControl");
	({ r } = run(tpm, cmd(CC.ReadPublic, [PERSISTENT], [])));
	const persistentPublic = r.tpm2b();

	const permanent = tpm.state("permanent"), volatile = tpm.state("volatile");
	assert.ok(permanent.length > 0 && volatile.length > 0);
	tpm.terminate();
	assert.throws(() => tpm.command(cmd(CC.GetRandom, [], u16(8))), /terminated/);

	// Resumed from both blobs: no Startup, PCRs and the persistent key as they were.
	const again = await TpmEngine.create(module, { permanent, volatile, log: (m) => logs.push(m) });
	assert.deepEqual(pcr0(again), new Uint8Array(extended));
	({ r } = run(again, cmd(CC.ReadPublic, [PERSISTENT], [])));
	assert.deepEqual(r.tpm2b(), persistentPublic);
	again.takeDirty();
	({ r } = run(again, cmd(CC.GetRandom, [], u16(32))));
	assert.equal(r.tpm2b().length, 32);
	assert.equal(again.takeDirty(), false);
	again.terminate();
	assert.deepEqual(logs, []);
});
