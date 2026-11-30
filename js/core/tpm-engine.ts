// SPDX-License-Identifier: MIT
// Copyright (C) 2026 vakharwalad23
// The TPM 2.0 engine: a synchronous wrapper around kwtpm.wasm (tpm/build.sh:
// libtpms on OpenSSL's libcrypto, glue in tpm/kwtpm.c). One engine is one
// TPM, which takes TPM 2.0 command buffers and returns their responses; its
// state comes out as libtpms's permanent and volatile blobs, from which
// create() resumes it. RSA commands take up to hundreds of milliseconds, so
// a caller on a page's main thread should run it in a worker.
//
// The module's WASI preview 1 imports are served here: random_get and
// clock_time_get for real, fd_write on fds 1 and 2 to `log`, and ENOSYS for
// the rest (libtpms's unused file fallback and OpenSSL's stdio). Runs in
// browsers and Node. serveTpmEngine() runs it in the engine's worker.

export interface TpmEngineInit {
	/** A libtpms profile (JSON, e.g. `{"Name":"default-v1"}`) for a TPM manufactured now; ignored with `permanent`. */
	profile?: string;
	/** A permanent state blob (state("permanent")): the TPM resumes from it instead of being manufactured. */
	permanent?: Uint8Array;
	/** A volatile state blob (state("volatile")), with `permanent`: the TPM resumes where it was, without TPM2_Startup. */
	volatile?: Uint8Array;
	/** libtpms's error messages, one line each. */
	log?: (msg: string) => void;
}

interface Exports {
	memory: WebAssembly.Memory;
	_initialize?: () => void;
	kwtpm_alloc(n: number): number;
	kwtpm_free(p: number): void;
	kwtpm_init(profile: number, profileLen: number, perm: number, permLen: number, vol: number, volLen: number): number;
	kwtpm_cmd(cmd: number, len: number): number;
	kwtpm_rsp(): number;
	kwtpm_dirty(): number;
	kwtpm_state(kind: number): number;
	kwtpm_state_ptr(): number;
	kwtpm_terminate(): void;
}

import type { TpmFromEngine, TpmToEngine } from "./tpm.ts";

const WASI = "wasi_snapshot_preview1";
const EBADF = 8, EINVAL = 28, ENOSYS = 52;
const RANDOM_CHUNK = 65536; // getRandomValues' limit per call

type ImportFn = (...args: never[]) => unknown;

function wasiImports(module: WebAssembly.Module, memory: () => WebAssembly.Memory, log: (msg: string) => void): WebAssembly.Imports {
	const view = () => new DataView(memory().buffer);
	const lines = new Map<number, { dec: TextDecoder; text: string }>();
	const counts = (count: number, size: number) => {
		const v = view();
		v.setUint32(count, 0, true);
		v.setUint32(size, 0, true);
		return 0;
	};
	const wasi: Record<string, ImportFn> = {
		random_get(buf: number, len: number) {
			for (let off = 0; off < len; off += RANDOM_CHUNK)
				crypto.getRandomValues(new Uint8Array(memory().buffer, buf + off, Math.min(RANDOM_CHUNK, len - off)));
			return 0;
		},
		clock_time_get(id: number, _precision: bigint, out: number) {
			// 0 realtime; 1 monotonic, 2 and 3 process and thread CPU time: monotonic too
			if (id > 3) return EINVAL;
			view().setBigUint64(out, id === 0 ? BigInt(Date.now()) * 1000000n : BigInt(Math.round(performance.now() * 1e6)), true);
			return 0;
		},
		fd_write(fd: number, iovs: number, n: number, written: number) {
			if (fd !== 1 && fd !== 2) return EBADF;
			let l = lines.get(fd);
			if (!l) lines.set(fd, (l = { dec: new TextDecoder(), text: "" }));
			const v = view();
			let total = 0;
			for (let i = 0; i < n; i++) {
				const p = v.getUint32(iovs + 8 * i, true), len = v.getUint32(iovs + 8 * i + 4, true);
				l.text += l.dec.decode(new Uint8Array(memory().buffer, p, len), { stream: true });
				total += len;
			}
			const parts = l.text.split("\n");
			l.text = parts.pop() ?? "";
			for (const s of parts) log(`[tpm] ${s}`);
			v.setUint32(written, total, true);
			return 0;
		},
		// no preopened directories: wasi-libc stops looking at the first EBADF
		fd_prestat_get: () => EBADF,
		args_sizes_get: counts,
		environ_sizes_get: counts,
		args_get: () => 0,
		environ_get: () => 0,
		sched_yield: () => 0,
		proc_exit(code: number) {
			throw new Error(`kwtpm.wasm exited (${code})`);
		},
	};
	const imports: Record<string, Record<string, ImportFn>> = {};
	for (const imp of WebAssembly.Module.imports(module)) {
		if (imp.kind !== "function") continue;
		const ns = (imports[imp.module] ??= {});
		ns[imp.name] = imp.module === WASI
			? wasi[imp.name] ?? (() => ENOSYS)
			: () => { throw new Error(`kwtpm.wasm called ${imp.module}.${imp.name}, which the engine does not provide`); };
	}
	return imports;
}

export class TpmEngine {
	#ex: Exports;
	/** Terminated, or trapped: libtpms's globals are then in an unknown state. */
	#done = false;

	private constructor(ex: Exports) {
		this.#ex = ex;
	}

	static async create(module: WebAssembly.Module, init: TpmEngineInit = {}): Promise<TpmEngine> {
		if (init.volatile && !init.permanent) throw new TypeError("TpmEngine: a volatile state needs its permanent state");
		const log = init.log ?? (() => {});
		let memory: WebAssembly.Memory | undefined;
		const instance = await WebAssembly.instantiate(module, wasiImports(module, () => memory!, log));
		const ex = instance.exports as unknown as Exports;
		memory = ex.memory;
		ex._initialize?.();
		const engine = new TpmEngine(ex);
		const put = (b: Uint8Array | undefined) => (b?.length ? engine.#copyIn(b) : 0);
		const profile = init.profile ? new TextEncoder().encode(init.profile) : undefined;
		const pp = put(profile), pm = put(init.permanent), pv = put(init.volatile);
		const rc = engine.#run(() => ex.kwtpm_init(pp, profile?.length ?? 0, pm, init.permanent?.length ?? 0, pv, init.volatile?.length ?? 0));
		for (const p of [pp, pm, pv]) if (p) ex.kwtpm_free(p);
		if (rc !== 0) throw new Error(`TpmEngine: libtpms did not start (TPM_RESULT 0x${(rc >>> 0).toString(16)})`);
		return engine;
	}

	/** Runs one command and returns a copy of its response. */
	command(cmd: Uint8Array): Uint8Array<ArrayBuffer> {
		const ex = this.#live();
		const p = this.#copyIn(cmd);
		const n = this.#run(() => ex.kwtpm_cmd(p, cmd.length));
		ex.kwtpm_free(p);
		if (n <= 0) throw new Error(`TpmEngine: TPMLIB_Process failed (TPM_RESULT 0x${(-n).toString(16)})`);
		return new Uint8Array(ex.memory.buffer, ex.kwtpm_rsp() >>> 0, n).slice();
	}

	/** True if libtpms stored its permanent state since the last call: the caller should persist state("permanent"). */
	takeDirty(): boolean {
		return this.#live().kwtpm_dirty() !== 0;
	}

	/** A copy of the permanent or the volatile state blob. */
	state(kind: "permanent" | "volatile"): Uint8Array<ArrayBuffer> {
		const ex = this.#live();
		const n = this.#run(() => ex.kwtpm_state(kind === "permanent" ? 0 : 1));
		if (n < 0) throw new Error(`TpmEngine: no ${kind} state (TPM_RESULT 0x${(-n).toString(16)})`);
		return new Uint8Array(ex.memory.buffer, ex.kwtpm_state_ptr() >>> 0, n).slice();
	}

	terminate(): void {
		if (this.#done) return;
		this.#done = true;
		this.#ex.kwtpm_terminate();
	}

	#live(): Exports {
		if (this.#done) throw new Error("TpmEngine: terminated");
		return this.#ex;
	}

	#run<T>(f: () => T): T {
		try {
			return f();
		} catch (err) {
			this.#done = true;
			throw err;
		}
	}

	#copyIn(b: Uint8Array): number {
		const p = this.#ex.kwtpm_alloc(b.length) >>> 0;
		if (!p) throw new Error("TpmEngine: out of memory");
		new Uint8Array(this.#ex.memory.buffer, p, b.length).set(b);
		return p;
	}
}

/** The worker's side of its channel to WorkerTpmBackend (tpm.ts). */
export interface TpmEngineChannel {
	post(msg: TpmFromEngine, transfer?: ArrayBuffer[]): void;
	listen(handler: (msg: TpmToEngine) => void): void;
}

/**
 * The engine's worker: "start" brings the module and the state, then each
 * command is answered in order, with the permanent state when it changed
 * (the owner stores it before it passes the response on).
 */
export function serveTpmEngine(ch: TpmEngineChannel): void {
	let engine: TpmEngine | undefined;
	let queue: Promise<void> = Promise.resolve();
	const text = (e: unknown) => (e as Error)?.message ?? String(e);
	const handle = async (m: TpmToEngine) => {
		if (m.t === "start") {
			try {
				engine = await TpmEngine.create(m.module, { profile: m.profile, permanent: m.permanent, volatile: m.volatile, log: (msg) => ch.post({ t: "log", msg }) });
				ch.post({ t: "started" });
			} catch (e) {
				ch.post({ t: "error", message: `the TPM engine did not start: ${text(e)}` });
			}
			return;
		}
		try {
			if (!engine) throw new Error("the TPM engine is not started");
			if (m.t === "cmd") {
				const data = engine.command(m.data);
				const permanent = engine.takeDirty() ? engine.state("permanent") : undefined;
				ch.post({ t: "rsp", id: m.id, data, permanent }, permanent ? [data.buffer, permanent.buffer] : [data.buffer]);
			} else {
				const data = engine.state(m.kind);
				ch.post({ t: "state", id: m.id, data }, [data.buffer]);
			}
		} catch (e) {
			ch.post({ t: "error", id: m.id, message: text(e) });
		}
	};
	ch.listen((m) => {
		queue = queue.then(() => handle(m));
	});
}
