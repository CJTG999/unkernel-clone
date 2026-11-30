// SPDX-License-Identifier: MIT
// Copyright (C) 2026 vakharwalad23
// A TPM 2.0 for the guest: the host side of kwtpm (drivers/char/tpm/kwtpm.c,
// /dev/tpm0 and /dev/tpmrm0 in the guest).
//
// Two halves joined by ordered messages (TpmDown, TpmUp), as bluetooth.ts:
//  - TpmDevice, the kernel's end, in Kernel (CPU 0's thread): the
//    wasm_driver_tpm_* imports copy a command out and a response in during
//    the call, and IRQ 15 says a response is waiting.
//  - TpmHost, the owner's end and the API (`vm.tpm`): the engine (libtpms
//    in its own worker, tpm-engine.ts, or FakeTpmBackend), the state store
//    and the sealer.
// The engine never runs on a kernel thread: an RSA key takes 50-600 ms in
// wasm. A response that changed the TPM's permanent state is held until the
// state is stored, as a real TPM's NV write is durable once it answers.
//
// The stored record holds the permanent state encrypted (AES-256-GCM) under
// a random data key, which each slot wraps (AES-KW) under a key the slot's
// sealer derives (a key file, a recovery code, a passkey's PRF output), so
// losing one way in does not lose the TPM.

/** IRQ bit of kwtpm (WASM_IRQ_TPM). */
export const IRQ_TPM = 15;
/** wasm_driver_tpm_status(): the engine takes commands (the low 16 bits are the last completed sequence number). */
export const TPM_ST_READY = 1 << 16;

const ENODEV = 19;
const EBUSY = 16;
const EAGAIN = 11;
const EIO = 5;

/** Kernel -> host (TpmDevice to TpmHost), in order. */
export type TpmDown =
	| { op: "init" }
	| { op: "cmd"; seq: number; data: Uint8Array }
	| { op: "snapshot" };

/** Host -> kernel (TpmHost to TpmDevice), in order. */
export type TpmUp =
	| { op: "ready" }
	| { op: "rsp"; seq: number; data: Uint8Array }
	| { op: "snapshot"; part?: TpmSnapshotPart; error?: string };

/** The ArrayBuffers of a batch to transfer. */
export function tpmTransfer(ops: ReadonlyArray<TpmDown | TpmUp>): ArrayBuffer[] {
	const out: ArrayBuffer[] = [];
	for (const m of ops) if ((m.op === "cmd" || m.op === "rsp") && m.data.buffer instanceof ArrayBuffer && !out.includes(m.data.buffer)) out.push(m.data.buffer);
	return out;
}

/**
 * The engine's state in a machine snapshot. With a store, only the volatile
 * state (encrypted under the data key) and the record it belongs to: a
 * restore takes the permanent state from the store and refuses one whose
 * `gen` moved on, as with a disk's write generation. Without a store (an
 * ephemeral TPM) both blobs, as the guest's memory is in the snapshot too.
 * Without `volatile` the engine had not started (still locked, or failed):
 * the restored machine starts it as a boot does, and its chip registers then.
 */
export interface TpmSnapshotPart {
	uid?: string;
	gen?: number;
	volatile?: string;
	permanent?: string;
}

/** What a machine snapshot keeps of the device. */
export interface TpmSnapshot {
	done: number;
	part?: TpmSnapshotPart;
}

export interface TpmDeviceOptions {
	/** Offer the device; false: wasm_driver_tpm_init answers -ENODEV and the kernel registers nothing. */
	enabled?: boolean;
	memory: () => WebAssembly.Memory;
	raise: () => void;
	send?: (m: TpmDown) => void;
}

/** The kernel's end of kwtpm (the imports), on the kernel's thread. */
export class TpmDevice {
	readonly enabled: boolean;
	/** Did the kernel ask (wasm_driver_tpm_init)? False for a kernel without kwtpm. */
	probed = false;
	send: (m: TpmDown) => void;
	commands = 0;
	#ready = false;
	#done = 0;
	#inFlight = 0;
	#rsp: Uint8Array | undefined;
	#parts: { resolve: (p: TpmSnapshotPart) => void; reject: (e: Error) => void }[] = [];
	#memory: () => WebAssembly.Memory;
	#raise: () => void;

	constructor(opts: TpmDeviceOptions) {
		this.enabled = !!opts.enabled;
		this.#memory = opts.memory;
		this.#raise = opts.raise;
		this.send = opts.send ?? (() => {});
	}

	/** A command is with the host and its response has not reached the kernel: a snapshot point answers -EBUSY. */
	get busy(): boolean {
		return this.#inFlight !== 0 || (this.#rsp !== undefined && this.#done !== 0);
	}

	receive(m: TpmUp): void {
		switch (m.op) {
		case "ready":
			this.#ready = true;
			this.#raise();
			break;
		case "rsp":
			// A killed or timed-out caller's command finishes after a newer one was sent: dropped.
			if (m.seq !== this.#inFlight) break;
			this.#inFlight = 0;
			this.#rsp = m.data;
			this.#done = m.seq;
			this.#raise();
			break;
		case "snapshot": {
			const p = this.#parts.shift();
			if (!p) break;
			if (m.part) p.resolve(m.part);
			else p.reject(new Error(`the TPM's state: ${m.error ?? "not saved"}`));
			break;
		}
		}
	}

	#status(): number {
		return ((this.#ready ? TPM_ST_READY : 0) | (this.#done & 0xffff)) >>> 0;
	}

	imports(): Record<string, unknown> {
		const u8 = () => new Uint8Array(this.#memory().buffer);
		return {
			wasm_driver_tpm_init: (): number => {
				this.probed = true;
				if (!this.enabled) return -ENODEV;
				this.send({ op: "init" });
				return this.#status();
			},
			wasm_driver_tpm_status: (): number => this.#status(),
			wasm_driver_tpm_send: (seq: number, buf: number | bigint, len: number): number => {
				if (!this.#ready) return -EBUSY;
				const at = Number(buf);
				this.#inFlight = seq >>> 0;
				this.#rsp = undefined;
				this.commands++;
				this.send({ op: "cmd", seq: this.#inFlight, data: u8().slice(at, at + (len >>> 0)) });
				return 0;
			},
			wasm_driver_tpm_recv: (seq: number, buf: number | bigint, max: number): number => {
				const rsp = this.#rsp;
				if (!rsp || (seq >>> 0) !== this.#done) return -EAGAIN;
				this.#rsp = undefined;
				if (rsp.length > (max >>> 0)) return -EIO;
				u8().set(rsp, Number(buf));
				return rsp.length;
			},
		};
	}

	/** At the snapshot point: the kernel's side, now. */
	saveState(): TpmSnapshot {
		return { done: this.#done };
	}

	/** At the snapshot point: the engine's state, from the host, after every command sent before it. */
	snapshotPart(): Promise<TpmSnapshotPart> {
		return new Promise((resolve, reject) => {
			this.#parts.push({ resolve, reject });
			this.send({ op: "snapshot" });
		});
	}

	/** A restored kernel: its driver registered the chip already, and the host restored the engine before the boot. */
	restoreState(s: TpmSnapshot): void {
		this.probed = true;
		this.#ready = !!s.part?.volatile;
		this.#done = s.done & 0xffff;
	}
}

// ---- TPM 2.0 commands the host sends itself (startup, measurements) and the fake answers.

export const TPM_CC = {
	SelfTest: 0x143, Startup: 0x144, Shutdown: 0x145, GetCapability: 0x17a, GetRandom: 0x17b, PCR_Read: 0x17e, PCR_Extend: 0x182,
} as const;
const TPM_ST_NO_SESSIONS = 0x8001;
const TPM_ST_SESSIONS = 0x8002;
const TPM_RS_PW = 0x40000009;
const TPM_ALG_SHA256 = 0x000b;
const TPM_RC_SUCCESS = 0;
const TPM_RC_COMMAND_CODE = 0x143;
const TPM_RC_INITIALIZE = 0x100;

function tpmCommand(tag: number, cc: number, body: Uint8Array): Uint8Array {
	const out = new Uint8Array(10 + body.length);
	const v = new DataView(out.buffer);
	v.setUint16(0, tag);
	v.setUint32(2, out.length);
	v.setUint32(6, cc);
	out.set(body, 10);
	return out;
}

/** The response code of a response (or of a too-short one, TPM_RC_FAILURE). */
export function tpmResponseCode(rsp: Uint8Array): number {
	return rsp.length >= 10 ? new DataView(rsp.buffer, rsp.byteOffset).getUint32(6) : 0x101;
}

function startupCommand(): Uint8Array {
	return tpmCommand(TPM_ST_NO_SESSIONS, TPM_CC.Startup, new Uint8Array(2)); // TPM_SU_CLEAR
}

function extendCommand(pcr: number, digest: Uint8Array): Uint8Array {
	const body = new Uint8Array(4 + 4 + 9 + 4 + 2 + digest.length);
	const v = new DataView(body.buffer);
	v.setUint32(0, pcr);
	v.setUint32(4, 9); // a password session with an empty auth
	v.setUint32(8, TPM_RS_PW);
	v.setUint32(17, 1);
	v.setUint16(21, TPM_ALG_SHA256);
	body.set(digest, 23);
	return tpmCommand(TPM_ST_SESSIONS, TPM_CC.PCR_Extend, body);
}

// ---- Measured boot.

/** One measurement extended into a PCR before the guest saw the TPM (`vm.tpm.eventLog()`). */
export interface TpmEvent {
	pcr: number;
	/** SHA-256 of what was measured, hex. */
	digest: string;
	/** What it is ("kernel", "cmdline", ...). */
	event: string;
}

export async function sha256(data: Uint8Array | string): Promise<Uint8Array> {
	const bytes = typeof data === "string" ? new TextEncoder().encode(data) : data;
	return new Uint8Array(await crypto.subtle.digest("SHA-256", bytes as Uint8Array<ArrayBuffer>));
}

export function toHex(b: Uint8Array): string {
	return Array.from(b, (x) => x.toString(16).padStart(2, "0")).join("");
}

function fromHex(s: string): Uint8Array {
	const out = new Uint8Array(s.length >> 1);
	for (let i = 0; i < out.length; i++) out[i] = parseInt(s.slice(2 * i, 2 * i + 2), 16);
	return out;
}

// ---- The engine behind the host.

/** The TPM engine: libtpms in a worker (WorkerTpmBackend), or FakeTpmBackend. */
export interface TpmBackend {
	/** Start it: manufacture a fresh TPM, or load the given state. */
	start(init: { permanent?: Uint8Array; volatile?: Uint8Array; profile?: string }): Promise<void>;
	/** Run a command. `permanent` is the permanent state when the command changed it. */
	command(cmd: Uint8Array): Promise<{ rsp: Uint8Array; permanent?: Uint8Array }>;
	state(kind: "permanent" | "volatile"): Promise<Uint8Array>;
	close(): void;
}

/** TPM_PT values the fake reports (tpm2_getcap properties-fixed shows them). */
const FAKE_PROPERTIES: [number, number][] = [
	[0x100, 0x322e3000], // TPM_PT_FAMILY_INDICATOR "2.0"
	[0x101, 0], // TPM_PT_LEVEL
	[0x102, 183], // TPM_PT_REVISION
	[0x103, 30], // TPM_PT_DAY_OF_YEAR
	[0x104, 2026], // TPM_PT_YEAR
	[0x105, 0x4b574654], // TPM_PT_MANUFACTURER "KWFT"
	[0x106, 0x6b777470], // TPM_PT_VENDOR_STRING_1 "kwtp"
	[0x107, 0x6d206661], // "m fa"
	[0x108, 0x6b650000], // "ke"
	[0x10a, 1], // TPM_PT_VENDOR_TPM_TYPE
	[0x10b, 0], // TPM_PT_FIRMWARE_VERSION_1
	[0x10c, 0], // TPM_PT_FIRMWARE_VERSION_2
	[0x10d, 1024], // TPM_PT_INPUT_BUFFER
	[0x129, 6], // TPM_PT_TOTAL_COMMANDS
];
const FAKE_COMMANDS = [TPM_CC.SelfTest, TPM_CC.Startup, TPM_CC.Shutdown, TPM_CC.GetCapability, TPM_CC.GetRandom, TPM_CC.PCR_Read];

/**
 * A canned TPM for tests and the CLI's --tpm=fake: Startup, SelfTest,
 * Shutdown, GetRandom and the GetCapability answers the kernel's probe and
 * `tpm2_getcap properties-fixed` ask for. It keeps no state.
 */
export class FakeTpmBackend implements TpmBackend {
	#started = false;

	async start(): Promise<void> {}

	async command(cmd: Uint8Array): Promise<{ rsp: Uint8Array }> {
		return { rsp: this.#answer(cmd) };
	}

	async state(): Promise<Uint8Array> {
		return new Uint8Array(0);
	}

	close(): void {}

	#rsp(rc: number, body = new Uint8Array(0)): Uint8Array {
		const out = tpmCommand(TPM_ST_NO_SESSIONS, rc, body);
		return out;
	}

	#answer(cmd: Uint8Array): Uint8Array {
		if (cmd.length < 10) return this.#rsp(0x1e); // TPM_RC_COMMAND_SIZE
		const v = new DataView(cmd.buffer, cmd.byteOffset, cmd.byteLength);
		const cc = v.getUint32(6);
		if (cc === TPM_CC.Startup) {
			this.#started = true;
			return this.#rsp(TPM_RC_SUCCESS);
		}
		if (!this.#started) return this.#rsp(TPM_RC_INITIALIZE);
		switch (cc) {
		case TPM_CC.SelfTest:
		case TPM_CC.Shutdown:
			return this.#rsp(TPM_RC_SUCCESS);
		case TPM_CC.GetRandom: {
			const n = Math.min(cmd.length >= 12 ? v.getUint16(10) : 0, 32);
			const body = new Uint8Array(2 + n);
			new DataView(body.buffer).setUint16(0, n);
			crypto.getRandomValues(body.subarray(2));
			return this.#rsp(TPM_RC_SUCCESS, body);
		}
		case TPM_CC.GetCapability:
			return cmd.length >= 22 ? this.#capability(v.getUint32(10), v.getUint32(14), v.getUint32(18)) : this.#rsp(0x1e);
		}
		return this.#rsp(TPM_RC_COMMAND_CODE);
	}

	#capability(cap: number, first: number, count: number): Uint8Array {
		const items: number[][] = [];
		if (cap === 6) { // TPM_CAP_TPM_PROPERTIES
			for (const [p, val] of FAKE_PROPERTIES) if (p >= first && items.length < count) items.push([p, val]);
		} else if (cap === 2) { // TPM_CAP_COMMANDS: TPMA_CC is the command index, no handles
			for (const c of FAKE_COMMANDS) if (c >= first && items.length < count) items.push([c]);
		} else if (cap === 5) { // TPM_CAP_PCRS: one bank, SHA-256, 24 PCRs
			const body = new Uint8Array(1 + 4 + 4 + 2 + 1 + 3);
			const v = new DataView(body.buffer);
			v.setUint32(1, 5);
			v.setUint32(5, 1);
			v.setUint16(9, TPM_ALG_SHA256);
			body.set([3, 0xff, 0xff, 0xff], 11);
			return this.#rsp(TPM_RC_SUCCESS, body);
		} else return this.#rsp(0x2c4); // TPM_RC_VALUE, parameter 1
		const width = cap === 6 ? 8 : 4;
		const body = new Uint8Array(1 + 4 + 4 + items.length * width);
		const v = new DataView(body.buffer);
		v.setUint32(1, cap);
		v.setUint32(5, items.length);
		items.forEach((it, i) => it.forEach((x, j) => v.setUint32(9 + i * width + j * 4, x)));
		return this.#rsp(TPM_RC_SUCCESS, body);
	}
}

/** The messages between WorkerTpmBackend and the engine's worker (serveTpmEngine, tpm-engine.ts). */
export type TpmToEngine =
	| { t: "start"; module: WebAssembly.Module; permanent?: Uint8Array; volatile?: Uint8Array; profile?: string }
	| { t: "cmd"; id: number; data: Uint8Array }
	| { t: "state"; id: number; kind: "permanent" | "volatile" };
export type TpmFromEngine =
	| { t: "started" }
	| { t: "rsp"; id: number; data: Uint8Array; permanent?: Uint8Array }
	| { t: "state"; id: number; data: Uint8Array }
	| { t: "log"; msg: string }
	| { t: "error"; id?: number; message: string };

/** The engine's worker, as its starter sees it. */
export interface TpmEngineEndpoint {
	post(msg: TpmToEngine, transfer?: ArrayBuffer[]): void;
	listen(h: { message: (m: TpmFromEngine) => void; error: (e: unknown) => void }): void;
	terminate(): void;
}

/** What a platform gives for the real engine: kwtpm.wasm and a way to start its worker. */
export interface TpmPlatform {
	module: () => Promise<WebAssembly.Module>;
	spawn: () => TpmEngineEndpoint;
}

/** libtpms (kwtpm.wasm) in a worker of its own. */
export class WorkerTpmBackend implements TpmBackend {
	#ep: TpmEngineEndpoint | undefined;
	#next = 1;
	#waiting = new Map<number, { resolve: (m: TpmFromEngine) => void; reject: (e: Error) => void }>();
	#started: { resolve: () => void; reject: (e: Error) => void } | undefined;
	#platform: TpmPlatform;
	#log: (msg: string) => void;

	constructor(platform: TpmPlatform, log: (msg: string) => void) {
		this.#platform = platform;
		this.#log = log;
	}

	async start(init: { permanent?: Uint8Array; volatile?: Uint8Array; profile?: string }): Promise<void> {
		const module = await this.#platform.module();
		const ep = this.#platform.spawn();
		this.#ep = ep;
		const done = new Promise<void>((resolve, reject) => (this.#started = { resolve, reject }));
		ep.listen({
			message: (m) => this.#message(m),
			error: (e) => this.#fail(new Error(`the TPM engine's worker failed: ${(e as Error)?.message ?? e}`)),
		});
		ep.post({ t: "start", module, permanent: init.permanent, volatile: init.volatile, profile: init.profile });
		return done;
	}

	#fail(e: Error): void {
		this.#started?.reject(e);
		this.#started = undefined;
		for (const w of this.#waiting.values()) w.reject(e);
		this.#waiting.clear();
	}

	#message(m: TpmFromEngine): void {
		if (m.t === "log") return this.#log(m.msg);
		if (m.t === "started") {
			this.#started?.resolve();
			this.#started = undefined;
			return;
		}
		if (m.t === "error" && m.id === undefined) return this.#fail(new Error(m.message));
		const w = this.#waiting.get(m.id!);
		if (!w) return;
		this.#waiting.delete(m.id!);
		if (m.t === "error") w.reject(new Error(m.message));
		else w.resolve(m);
	}

	#call(msg: TpmToEngine & { id: number }, transfer?: ArrayBuffer[]): Promise<TpmFromEngine> {
		const ep = this.#ep;
		if (!ep) return Promise.reject(new Error("the TPM engine is not started"));
		return new Promise((resolve, reject) => {
			this.#waiting.set(msg.id, { resolve, reject });
			ep.post(msg, transfer);
		});
	}

	async command(cmd: Uint8Array): Promise<{ rsp: Uint8Array; permanent?: Uint8Array }> {
		const m = await this.#call({ t: "cmd", id: this.#next++, data: cmd });
		if (m.t !== "rsp") throw new Error("the TPM engine answered out of order");
		return { rsp: m.data, permanent: m.permanent };
	}

	async state(kind: "permanent" | "volatile"): Promise<Uint8Array> {
		const m = await this.#call({ t: "state", id: this.#next++, kind });
		if (m.t !== "state") throw new Error("the TPM engine answered out of order");
		return m.data;
	}

	close(): void {
		this.#ep?.terminate();
		this.#ep = undefined;
		this.#fail(new Error("the TPM engine was closed"));
	}
}

// ---- The stored record, its data key and the sealers.

/** Where the TPM's record (encrypted permanent state) lives between runs. */
export interface TpmStore {
	/** The record, or null for a fresh TPM. */
	load(): Promise<Uint8Array | null>;
	/** Store it durably before resolving (the response that changed the state waits for this). */
	save(record: Uint8Array): Promise<void>;
	/** Hold the store for this machine alone; resolves with the release, rejects when another holds it. */
	lock?(): Promise<() => void>;
	/** A name for messages ("file data.tpm", "IndexedDB kwtpm:main"). */
	readonly label?: string;
}

/** An ephemeral TPM: state in this host's memory only, gone at exit (the default). */
export function memoryTpmStore(): TpmStore & { readonly ephemeral: true } {
	let rec: Uint8Array | null = null;
	return {
		ephemeral: true,
		label: "memory",
		load: async () => rec,
		save: async (r) => { rec = r; },
	};
}

/** A slot of a record: the data key wrapped under one sealer's key. */
export interface TpmSlot {
	kind: string;
	/** The passkey's credential id (base64url), for passkey slots. */
	id?: string;
	/** The wrapped data key (AES-KW), base64. */
	wrapped: string;
}

/** The parsed record (JSON in the store). */
interface TpmRecord {
	v: 1;
	uid: string;
	gen: number;
	slots: TpmSlot[];
	iv?: string;
	data?: string;
	/** The insecure mode: the permanent state as it is. */
	plain?: string;
}

/**
 * A way to open the record: derives the key that wraps the data key. A
 * sealer with `interactive` needs a user gesture (WebAuthn), so the TPM
 * waits locked for vm.tpm.unlock().
 */
export interface TpmSealer {
	readonly kind: string;
	readonly interactive?: boolean;
	/**
	 * The wrapping key for record `uid`. `slots` are the record's slots of this
	 * kind (empty: enrol a new one); the result's `id` names the slot used or made.
	 */
	kek(uid: Uint8Array, slots: TpmSlot[]): Promise<{ kek: CryptoKey; id?: string }>;
}

export function b64(bytes: Uint8Array): string {
	let s = "";
	for (let i = 0; i < bytes.length; i += 0x8000) s += String.fromCharCode(...bytes.subarray(i, i + 0x8000));
	return btoa(s);
}

export function unb64(s: string): Uint8Array {
	const bin = atob(s.replace(/-/g, "+").replace(/_/g, "/"));
	const out = new Uint8Array(bin.length);
	for (let i = 0; i < bin.length; i++) out[i] = bin.charCodeAt(i);
	return out;
}

/** The wrapping key from secret input keying material (HKDF-SHA256, salt the record's uid). */
export async function deriveTpmKek(ikm: Uint8Array, uid: Uint8Array): Promise<CryptoKey> {
	const base = await crypto.subtle.importKey("raw", ikm as Uint8Array<ArrayBuffer>, "HKDF", false, ["deriveKey"]);
	return crypto.subtle.deriveKey(
		{ name: "HKDF", hash: "SHA-256", salt: uid as Uint8Array<ArrayBuffer>, info: new TextEncoder().encode("kwtpm-kek-v1") },
		base, { name: "AES-KW", length: 256 }, false, ["wrapKey", "unwrapKey"]);
}

/** A sealer from 32 raw secret bytes: the CLI's --tpm-key file or UNKERNEL_TPM_KEY. */
export function keySealer(key: Uint8Array): TpmSealer {
	if (key.length < 32) throw new Error("tpm: the key must have at least 32 bytes");
	return { kind: "key", kek: async (uid) => ({ kek: await deriveTpmKek(key, uid) }) };
}

const B32 = "ABCDEFGHIJKLMNOPQRSTUVWXYZ234567";

/** A new recovery code: 128 random bits as 26 base32 characters, in groups of four. */
export function generateRecoveryCode(): string {
	const b = crypto.getRandomValues(new Uint8Array(17));
	let bits = 0, acc = 0, s = "";
	for (const x of b) {
		acc = (acc << 8) | x;
		bits += 8;
		while (bits >= 5 && s.length < 26) {
			s += B32[(acc >>> (bits - 5)) & 31];
			bits -= 5;
		}
	}
	return s.match(/.{1,4}/g)!.join("-");
}

/** A sealer from a recovery code (generateRecoveryCode()); case, spaces and dashes do not matter. */
export function recoverySealer(code: string): TpmSealer {
	const norm = code.toUpperCase().replace(/[^A-Z2-7]/g, "");
	if (norm.length !== 26) throw new Error("tpm: a recovery code has 26 letters and digits");
	return { kind: "recovery", kek: async (uid) => ({ kek: await deriveTpmKek(new TextEncoder().encode(norm), uid) }) };
}

function aad(kind: string, uid: string, gen: number): Uint8Array<ArrayBuffer> {
	return new TextEncoder().encode(`kwtpm-${kind}:${uid}:${gen}`);
}

async function seal(dek: CryptoKey, data: Uint8Array, ad: Uint8Array<ArrayBuffer>): Promise<{ iv: string; data: string }> {
	const iv = crypto.getRandomValues(new Uint8Array(12));
	const ct = await crypto.subtle.encrypt({ name: "AES-GCM", iv, additionalData: ad }, dek, data as Uint8Array<ArrayBuffer>);
	return { iv: b64(iv), data: b64(new Uint8Array(ct)) };
}

async function open(dek: CryptoKey, iv: string, data: string, ad: Uint8Array<ArrayBuffer>): Promise<Uint8Array> {
	try {
		return new Uint8Array(await crypto.subtle.decrypt({ name: "AES-GCM", iv: unb64(iv) as Uint8Array<ArrayBuffer>, additionalData: ad }, dek, unb64(data) as Uint8Array<ArrayBuffer>));
	} catch {
		throw new Error("the TPM's state did not decrypt (a wrong key, or a damaged record)");
	}
}

function parseRecord(bytes: Uint8Array): TpmRecord {
	let r: TpmRecord;
	try {
		r = JSON.parse(new TextDecoder().decode(bytes)) as TpmRecord;
	} catch {
		throw new Error("the TPM's record is not readable");
	}
	if (r.v !== 1 || typeof r.uid !== "string" || typeof r.gen !== "number" || !Array.isArray(r.slots)) throw new Error("the TPM's record has an unknown format");
	return r;
}

// ---- TpmHost.

export type TpmStatus = "starting" | "locked" | "ready" | "failed";

export interface TpmOption {
	/** Where the record lives (default: memoryTpmStore(), an ephemeral TPM). */
	store?: TpmStore;
	/** How the record opens. Required with a store unless `insecure`. */
	sealer?: TpmSealer;
	/** Store the permanent state unencrypted (development only; logged at every start). */
	insecure?: boolean;
	/** The engine (default: libtpms in a worker; FakeTpmBackend for tests). */
	backend?: TpmBackend;
	/** Extend PCRs 0, 4, 8 and 9 with what booted before the guest sees the TPM (eventLog()). */
	measure?: boolean;
	/** libtpms' profile at manufacture (default "default-v1"). */
	profile?: string;
	/** @internal Worker mode, in the kernel's worker: the commands go to the owner's TpmHost. */
	raw?: { send: (m: TpmDown) => void };
}

/**
 * What measured boot extends, in order: the kernel module compiled (PCR 4),
 * the command line (PCR 8), the initramfs and the distro image's content
 * identity (PCR 9). The image is read lazily, so its identity (from its
 * header) stands for its bytes.
 */
export async function tpmMeasurements(boot: { kernel?: Uint8Array; initrd?: Uint8Array | null; cmdline: string; distro?: string }): Promise<TpmEvent[]> {
	if (!boot.kernel) throw new Error("measured boot needs the kernel's bytes (a URL, a path or bytes, not a compiled module)");
	const out: TpmEvent[] = [
		{ pcr: 4, event: "kernel", digest: toHex(await sha256(boot.kernel)) },
		{ pcr: 8, event: `cmdline ${boot.cmdline}`, digest: toHex(await sha256(boot.cmdline)) },
	];
	if (boot.initrd) out.push({ pcr: 9, event: "initrd", digest: toHex(await sha256(boot.initrd)) });
	if (boot.distro) out.push({ pcr: 9, event: `distro ${boot.distro}`, digest: toHex(await sha256(boot.distro)) });
	return out;
}

export interface TpmStats {
	/** Commands answered. */
	commands: number;
	/** Saves of the record. */
	saves: number;
}

/** The TPM API on a VM (`vm.tpm`). */
export interface Tpm {
	readonly status: TpmStatus;
	/** Why it failed (status "failed"). */
	readonly error: string | undefined;
	/** The sealer waits for a user gesture: call unlock() from a click. */
	readonly needsUnlock: boolean;
	onChange(cb: (status: TpmStatus) => void): () => void;
	/** Open the record with the sealer (WebAuthn's prompt for a passkey); on a fresh store, enrol it. */
	unlock(): Promise<void>;
	/** Add another way in (a recovery code, a second passkey) to the open record. */
	addSlot(sealer: TpmSealer): Promise<void>;
	/** The record as stored: encrypted, for a backup. */
	export(): Promise<Uint8Array | null>;
	/** What measured boot extended (measure option), in order. */
	eventLog(): TpmEvent[];
	readonly stats: TpmStats;
}

export interface TpmHostOptions extends TpmOption {
	send: (ops: TpmUp[]) => void;
	log: (msg: string) => void;
	/** The real engine; without it and without `backend` the TPM fails at start. */
	platform?: TpmPlatform;
	/** What to measure (measure option), computed by the instance. */
	measurements?: () => Promise<TpmEvent[]>;
}

/**
 * The owner's end (`vm.tpm`): opens the record, runs the engine, stores the
 * permanent state before it answers a command that changed it, and gives
 * the snapshot its part.
 */
export class TpmHost implements Tpm {
	stats: TpmStats = { commands: 0, saves: 0 };
	#status: TpmStatus = "starting";
	#error: string | undefined;
	#listeners = new Set<(s: TpmStatus) => void>();
	#opts: TpmHostOptions;
	#store: TpmStore;
	#backend: TpmBackend | undefined;
	#record: TpmRecord | undefined;
	#dek: CryptoKey | undefined;
	#events: TpmEvent[] = [];
	#queue: Promise<unknown> = Promise.resolve();
	#unlocking: Promise<void> | undefined;
	#restore: TpmSnapshotPart | undefined;
	#started = false;
	#release: (() => void) | undefined;
	#closed = false;

	constructor(opts: TpmHostOptions) {
		this.#opts = opts;
		this.#store = opts.store ?? memoryTpmStore();
		if (!("ephemeral" in this.#store) && !opts.sealer && !opts.insecure) throw new Error("tpm: a store needs a sealer (or insecure: true)");
	}

	get status(): TpmStatus {
		return this.#status;
	}

	get error(): string | undefined {
		return this.#error;
	}

	get needsUnlock(): boolean {
		return this.#status === "locked";
	}

	get #ephemeral(): boolean {
		return "ephemeral" in this.#store;
	}

	onChange(cb: (s: TpmStatus) => void): () => void {
		this.#listeners.add(cb);
		return () => this.#listeners.delete(cb);
	}

	#set(s: TpmStatus, error?: string): void {
		this.#status = s;
		this.#error = error;
		for (const cb of this.#listeners) cb(s);
	}

	#fail(e: unknown): void {
		const msg = (e as Error)?.message ?? String(e);
		this.#opts.log(`[tpm] ${msg}`);
		this.#set("failed", msg);
	}

	/**
	 * A restore: open the record and load the engine from the snapshot
	 * before the kernel resumes, which may send a command at once. Rejects
	 * when the stored state moved on since the snapshot.
	 */
	async prepareRestore(part: TpmSnapshotPart): Promise<void> {
		if (!part.volatile) {
			// The engine had not started: as at boot (the restored driver waits for READY).
			this.#init();
			return;
		}
		this.#restore = part;
		await this.#begin();
		if (this.#status === "locked") await this.unlock();
		if (this.#status === "failed") throw new Error(`tpm: ${this.#error}`);
	}

	/** The kernel's driver probed: start (a fresh boot), unless a restore did already. */
	#init(): void {
		if (this.#started) {
			if (this.#status === "ready") this.#opts.send([{ op: "ready" }]);
			return;
		}
		this.#begin().catch((e) => this.#fail(e));
	}

	async #begin(): Promise<void> {
		this.#started = true;
		if (this.#store.lock) this.#release = await this.#store.lock();
		if (this.#opts.insecure && !this.#ephemeral) this.#opts.log("[tpm] WARNING: the TPM's state is stored unencrypted (insecure)");
		const bytes = await this.#store.load();
		this.#record = bytes ? parseRecord(bytes) : undefined;
		if (this.#restore?.uid !== undefined) {
			if (!this.#record || this.#record.uid !== this.#restore.uid || this.#record.gen !== this.#restore.gen)
				throw new Error("the TPM changed since this snapshot (its stored state was written after it)");
		}
		if (this.#opts.sealer?.interactive && !this.#opts.insecure) {
			this.#set("locked");
			this.#opts.log(`[tpm] locked: waiting for unlock (${this.#opts.sealer.kind})`);
			return;
		}
		await this.#open();
	}

	unlock(): Promise<void> {
		if (this.#status === "ready") return Promise.resolve();
		if (this.#status !== "locked") return this.#settled();
		this.#unlocking ??= this.#open().catch((e) => {
			this.#unlocking = undefined;
			// A dismissed prompt leaves it locked, to try again.
			if (this.#opts.sealer?.interactive && (e as Error)?.name === "NotAllowedError") {
				this.#opts.log("[tpm] unlock cancelled");
				throw e;
			}
			this.#fail(e);
			throw e;
		});
		return this.#unlocking;
	}

	/** Ready, or the failure: for an unlock() while it starts by itself. */
	#settled(): Promise<void> {
		if (this.#status === "failed") return Promise.reject(new Error(`tpm: ${this.#error}`));
		return new Promise((resolve, reject) => {
			const off = this.onChange((s) => {
				if (s === "ready") resolve();
				else if (s === "failed") reject(new Error(`tpm: ${this.#error}`));
				else return;
				off();
			});
		});
	}

	async #open(): Promise<void> {
		const sealer = this.#opts.sealer;
		let permanent: Uint8Array | undefined;
		let rec = this.#record;
		if (this.#opts.insecure || !sealer) {
			if (rec?.plain) permanent = unb64(rec.plain);
		} else if (rec) {
			const slots = rec.slots.filter((s) => s.kind === sealer.kind);
			if (!slots.length) throw new Error(`the TPM's record has no ${sealer.kind} slot`);
			const { kek, id } = await sealer.kek(unb64(rec.uid), slots);
			const slot = slots.find((s) => s.id === id) ?? slots[0]!;
			try {
				this.#dek = await crypto.subtle.unwrapKey("raw", unb64(slot.wrapped) as Uint8Array<ArrayBuffer>, kek, "AES-KW", "AES-GCM", true, ["encrypt", "decrypt"]);
			} catch {
				throw new Error(`the ${sealer.kind} does not open this TPM`);
			}
			permanent = await open(this.#dek, rec.iv!, rec.data!, aad("state", rec.uid, rec.gen));
		} else {
			// The sealer first: a passkey's create() must start in the click's task.
			const uid = crypto.getRandomValues(new Uint8Array(16));
			const { kek, id } = await sealer.kek(uid, []);
			this.#dek = await crypto.subtle.generateKey({ name: "AES-GCM", length: 256 }, true, ["encrypt", "decrypt"]);
			const wrapped = b64(new Uint8Array(await crypto.subtle.wrapKey("raw", this.#dek, kek, "AES-KW")));
			rec = { v: 1, uid: b64(uid), gen: 0, slots: [{ kind: sealer.kind, ...(id !== undefined && { id }), wrapped }] };
			this.#record = rec;
		}
		if (sealer || this.#opts.insecure) this.#opts.log(`[tpm] unlocked (${this.#opts.insecure ? "insecure" : sealer!.kind})`);
		await this.#startEngine(permanent);
	}

	async #addSlot(sealer: TpmSealer): Promise<void> {
		const rec = this.#record;
		if (!rec || !this.#dek) throw new Error("the TPM is not unlocked");
		const { kek, id } = await sealer.kek(unb64(rec.uid), []);
		const wrapped = b64(new Uint8Array(await crypto.subtle.wrapKey("raw", this.#dek, kek, "AES-KW")));
		rec.slots = [...rec.slots.filter((s) => !(s.kind === sealer.kind && s.id === id)), { kind: sealer.kind, ...(id !== undefined && { id }), wrapped }];
	}

	async addSlot(sealer: TpmSealer): Promise<void> {
		await this.#enqueue(async () => {
			await this.#addSlot(sealer);
			if (this.#backend) await this.#save(await this.#backend.state("permanent"));
		});
	}

	async #startEngine(permanent: Uint8Array | undefined): Promise<void> {
		const t0 = performance.now();
		const backend = this.#opts.backend ?? (this.#opts.platform && new WorkerTpmBackend(this.#opts.platform, this.#opts.log));
		if (!backend) throw new Error("no TPM engine on this platform (kwtpm.wasm is missing from this build)");
		this.#backend = backend;
		const part = this.#restore;
		if (part && this.#ephemeral && part.permanent) permanent = unb64(part.permanent);
		const volatile = part?.volatile ? await this.#openVolatile(part, part.volatile) : undefined;
		await backend.start({ permanent, volatile, profile: permanent ? undefined : JSON.stringify({ Name: this.#opts.profile ?? "default-v1" }) });
		this.#opts.log(`[tpm] engine started in ${Math.round(performance.now() - t0)} ms`);
		if (!part) {
			// A fresh boot: TPM2_Startup as firmware does, then the measurements, before the guest sees it.
			await this.#run(startupCommand());
			if (this.#opts.measure && this.#opts.measurements) {
				this.#events = await this.#opts.measurements();
				for (const e of this.#events) {
					const rc = tpmResponseCode(await this.#run(extendCommand(e.pcr, fromHex(e.digest))));
					if (rc) throw new Error(`measuring ${e.event} into PCR ${e.pcr}: TPM_RC 0x${rc.toString(16)}`);
				}
			}
		} else if (part && this.#opts.measure) this.#events = [];
		if (!this.#record?.gen) await this.#save(await backend.state("permanent"));
		this.#set("ready");
		this.#opts.send([{ op: "ready" }]);
	}

	async #openVolatile(part: TpmSnapshotPart, volatile: string): Promise<Uint8Array> {
		if (!this.#dek || !this.#record || part.uid === undefined) return unb64(volatile);
		const [iv, data] = volatile.split(".") as [string, string];
		return open(this.#dek, iv, data, aad("volatile", part.uid, part.gen!));
	}

	async #run(cmd: Uint8Array): Promise<Uint8Array> {
		const { rsp, permanent } = await this.#backend!.command(cmd);
		if (permanent) await this.#save(permanent);
		return rsp;
	}

	async #save(permanent: Uint8Array): Promise<void> {
		const rec = this.#record ?? { v: 1 as const, uid: b64(crypto.getRandomValues(new Uint8Array(16))), gen: 0, slots: [] };
		this.#record = rec;
		const gen = rec.gen + 1;
		const t0 = performance.now();
		let next: TpmRecord;
		if (this.#opts.insecure || !this.#dek) next = { v: 1, uid: rec.uid, gen, slots: [], plain: b64(permanent) };
		else next = { ...rec, gen, ...(await seal(this.#dek, permanent, aad("state", rec.uid, gen))) };
		const bytes = new TextEncoder().encode(JSON.stringify(next));
		await this.#store.save(bytes);
		this.#record = next;
		this.stats.saves++;
		if (!this.#ephemeral) this.#opts.log(`[tpm] state saved (${bytes.length} bytes, ${Math.round(performance.now() - t0)} ms)`);
	}

	#enqueue<T>(fn: () => Promise<T>): Promise<T> {
		const p = this.#queue.then(fn);
		this.#queue = p.catch(() => {});
		return p;
	}

	/** A down message from the kernel's end. */
	receive(m: TpmDown): void {
		if (this.#closed) return;
		switch (m.op) {
		case "init":
			this.#init();
			break;
		case "cmd":
			void this.#enqueue(async () => {
				try {
					const rsp = await this.#run(m.data);
					this.stats.commands++;
					this.#opts.send([{ op: "rsp", seq: m.seq, data: rsp }]);
				} catch (e) {
					this.#fail(e);
					// TPM_RC_FAILURE: the guest sees a failed TPM rather than a hung caller.
					this.#opts.send([{ op: "rsp", seq: m.seq, data: tpmCommand(TPM_ST_NO_SESSIONS, 0x101, new Uint8Array(0)) }]);
				}
			});
			break;
		case "snapshot":
			void this.#enqueue(async () => {
				try {
					this.#opts.send([{ op: "snapshot", part: await this.#snapshotPart() }]);
				} catch (e) {
					this.#opts.send([{ op: "snapshot", error: (e as Error)?.message ?? String(e) }]);
				}
			});
			break;
		}
	}

	async #snapshotPart(): Promise<TpmSnapshotPart> {
		const backend = this.#backend;
		if (!backend || this.#status !== "ready") return {};
		const volatile = await backend.state("volatile");
		const rec = this.#record;
		if (this.#ephemeral || !rec) return { volatile: b64(volatile), permanent: b64(await backend.state("permanent")) };
		if (!this.#dek) return { uid: rec.uid, gen: rec.gen, volatile: b64(volatile) };
		const s = await seal(this.#dek, volatile, aad("volatile", rec.uid, rec.gen));
		return { uid: rec.uid, gen: rec.gen, volatile: `${s.iv}.${s.data}` };
	}

	async export(): Promise<Uint8Array | null> {
		return this.#store.load();
	}

	eventLog(): TpmEvent[] {
		return this.#events.map((e) => ({ ...e }));
	}

	/** At exit: saves in flight finish first (the caller awaits it), then the engine and the store's lock go. */
	async shutdown(): Promise<void> {
		this.#closed = true;
		await this.#queue;
		this.#backend?.close();
		this.#backend = undefined;
		this.#release?.();
		this.#release = undefined;
	}
}
