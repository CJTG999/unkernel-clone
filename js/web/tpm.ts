// SPDX-License-Identifier: MIT
// Copyright (C) 2026 vakharwalad23
// The TPM in browsers (core/tpm.ts): the engine, kwtpm.wasm next to the web
// entry, in a module Web Worker running web-tpm-entry.ts; passkeySealer()
// (WebAuthn's PRF extension) and idbTpmStore().
//
// From source (Vite) the worker is `new Worker(new URL(...), { type:
// "module" })` on the entry file. `pnpm build` (build.config.ts, WORKERS)
// replaces the URL below (the expression must appear exactly once in this
// file) with inlineTpmUrl(code): a Blob URL, revoked once the worker has
// started.

import { b64, deriveTpmKek, unb64, type TpmEngineEndpoint, type TpmFromEngine, type TpmPlatform, type TpmSealer, type TpmSlot, type TpmStore } from "../core/tpm.ts";

let blobUrl: string | undefined;

/** @internal The dist's TPM engine worker: its code (inlined by the build) as a Blob URL. */
export function inlineTpmUrl(code: string): URL {
	blobUrl = URL.createObjectURL(new Blob([code], { type: "text/javascript" }));
	return new URL(blobUrl);
}

export function spawnWebTpm(): TpmEngineEndpoint {
	blobUrl = undefined;
	const w = new Worker(new URL("./web-tpm-entry.ts", import.meta.url), { type: "module", name: "unkernel-tpm" });
	const url = blobUrl as string | undefined;
	if (url) w.addEventListener("message", () => URL.revokeObjectURL(url), { once: true });
	return {
		post: (msg, transfer) => w.postMessage(msg, transfer ?? []),
		listen(h) {
			w.addEventListener("message", (e: MessageEvent<TpmFromEngine>) => h.message(e.data));
			w.addEventListener("error", (e) => h.error(new Error(e.message || "the TPM engine's worker failed to start")));
		},
		terminate: () => w.terminate(),
	};
}

/** The real engine in browsers: `wasm` is kwtpm.wasm, fetched and compiled on first use. */
export function webTpm(wasm: URL): TpmPlatform {
	let module: Promise<WebAssembly.Module> | undefined;
	const load = async () => {
		const r = await fetch(wasm);
		if (!r.ok) throw new Error(`${wasm.href}: HTTP ${r.status} (is kwtpm.wasm deployed next to the SDK?)`);
		return typeof WebAssembly.compileStreaming === "function" && r.headers.get("content-type")?.startsWith("application/wasm")
			? WebAssembly.compileStreaming(r) : WebAssembly.compile(await r.arrayBuffer());
	};
	return {
		module: () => (module ??= load().catch((e) => {
			module = undefined;
			throw e;
		})),
		spawn: spawnWebTpm,
	};
}

/**
 * The TPM's record in IndexedDB (database `kwtpm:<name>`), written with
 * strict durability and held by one tab at a time (a Web Lock of the same
 * name). Code never clears it; only the user's "Clear TPM" deletes it.
 */
export function idbTpmStore(name = "main"): TpmStore {
	const dbName = `kwtpm:${name}`;
	const db = () => new Promise<IDBDatabase>((resolve, reject) => {
		const r = indexedDB.open(dbName, 1);
		r.onupgradeneeded = () => r.result.createObjectStore("record");
		r.onsuccess = () => resolve(r.result);
		r.onerror = () => reject(r.error ?? new Error(`cannot open IndexedDB ${dbName}`));
	});
	const tx = async <T>(mode: IDBTransactionMode, fn: (s: IDBObjectStore) => IDBRequest<T> | void): Promise<T | undefined> => {
		const d = await db();
		try {
			return await new Promise<T | undefined>((resolve, reject) => {
				const t = d.transaction("record", mode, { durability: "strict" });
				const req = fn(t.objectStore("record"));
				t.oncomplete = () => resolve(req ? req.result : undefined);
				t.onerror = t.onabort = () => reject(t.error ?? new Error(`IndexedDB ${dbName}: the transaction failed`));
			});
		} finally {
			d.close();
		}
	};
	return {
		label: `IndexedDB ${dbName}`,
		async load() {
			const v = await tx<unknown>("readonly", (s) => s.get("r"));
			return v instanceof Uint8Array ? v : v instanceof ArrayBuffer ? new Uint8Array(v) : null;
		},
		async save(record) {
			await tx("readwrite", (s) => void s.put(record, "r"));
		},
		lock() {
			return new Promise((resolve, reject) => {
				void navigator.locks.request(dbName, { ifAvailable: true }, (lock) => {
					if (!lock) {
						reject(new Error(`the TPM (${dbName}) is in use in another tab`));
						return;
					}
					return new Promise<void>((release) => resolve(release));
				}).catch(reject);
			});
		},
	};
}

/** Delete a TPM's record (the user's "Clear TPM"): everything sealed only to it is lost. */
export function deleteIdbTpmStore(name = "main"): Promise<void> {
	return new Promise((resolve, reject) => {
		const r = indexedDB.deleteDatabase(`kwtpm:${name}`);
		r.onsuccess = () => resolve();
		r.onerror = () => reject(r.error ?? new Error("cannot delete the TPM's record"));
		r.onblocked = () => reject(new Error("the TPM is in use (close the machine first)"));
	});
}

export interface PasskeySealerOptions {
	/** The relying party: the page's host by default. */
	rpId?: string;
	/** Names the passkey in the browser's and the password manager's lists. */
	userName?: string;
}

/** A passkeySealer(): also prefetch(), for an unlock that must come from a click long before the record is opened. */
export interface PasskeySealer extends TpmSealer {
	/**
	 * WebAuthn now (from a click) for record `uid` (a snapshot's TpmSnapshotPart.uid); the next kek() for it uses the result.
	 * `ids`: the record's passkey slots' ids, so the prompt offers only those (default: any passkey of the relying party).
	 */
	prefetch(uid: string, ids?: string[]): Promise<void>;
}

const enc = new TextEncoder();
const base64url = (b: Uint8Array) => b64(b).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");

/**
 * Seal the TPM with a passkey: the PRF extension's output for this record
 * (salt: "kwtpm-prf-v1:" and its uid; the browser hashes it again) is the
 * input of the key that wraps the data key. It never leaves this function's
 * scope and is zeroed after use. Enrolment creates a discoverable credential
 * with user verification; an authenticator without PRF is refused, so the
 * caller can offer a recovery code instead. Call unlock() from a click:
 * WebAuthn needs a user gesture.
 */
export function passkeySealer(opts: PasskeySealerOptions = {}): PasskeySealer {
	const rpId = opts.rpId ?? location.hostname;
	let cached: { uid: string; prf: Uint8Array; id: string } | undefined;
	// Synchronous, so that create() and get() start in the click's task.
	const saltOf = (uid: Uint8Array) => {
		const s = new Uint8Array(13 + uid.length);
		s.set(enc.encode("kwtpm-prf-v1:"));
		s.set(uid, 13);
		return s;
	};
	const prfOf = (cred: Credential | null): Uint8Array => {
		const pk = cred as PublicKeyCredential | null;
		const first = pk?.getClientExtensionResults().prf?.results?.first;
		if (!first) throw Object.assign(new Error("this passkey gives no PRF output (its authenticator lacks the PRF extension)"), { name: "NotSupportedError" });
		return new Uint8Array(ArrayBuffer.isView(first) ? first.buffer.slice(first.byteOffset, first.byteOffset + first.byteLength) : first);
	};
	const get = async (salt: Uint8Array, ids: string[]) => {
		const cred = await navigator.credentials.get({
			publicKey: {
				rpId, challenge: crypto.getRandomValues(new Uint8Array(32)), userVerification: "required",
				allowCredentials: ids.map((id) => ({ type: "public-key" as const, id: unb64(id) as Uint8Array<ArrayBuffer> })),
				extensions: { prf: { eval: { first: salt as Uint8Array<ArrayBuffer> } } },
			},
		}) as PublicKeyCredential | null;
		if (!cred) throw Object.assign(new Error("no passkey was chosen"), { name: "NotAllowedError" });
		return { prf: prfOf(cred), id: base64url(new Uint8Array(cred.rawId)) };
	};
	const enrol = async (salt: Uint8Array) => {
		const cred = await navigator.credentials.create({
			publicKey: {
				rp: { id: rpId, name: "unkernel TPM" },
				user: { id: crypto.getRandomValues(new Uint8Array(16)), name: opts.userName ?? "unkernel TPM", displayName: opts.userName ?? "unkernel TPM" },
				challenge: crypto.getRandomValues(new Uint8Array(32)),
				pubKeyCredParams: [{ type: "public-key", alg: -7 }, { type: "public-key", alg: -257 }],
				authenticatorSelection: { residentKey: "required", userVerification: "required" },
				extensions: { prf: { eval: { first: salt as Uint8Array<ArrayBuffer> } } },
			},
		}) as PublicKeyCredential | null;
		if (!cred) throw Object.assign(new Error("no passkey was made"), { name: "NotAllowedError" });
		const id = base64url(new Uint8Array(cred.rawId));
		const ext = cred.getClientExtensionResults().prf;
		if (ext?.results?.first) return { prf: prfOf(cred), id };
		if (ext?.enabled === false) prfOf(null);
		// PRF on, but no output at creation on this platform: one more tap.
		return get(salt, [id]);
	};
	return {
		kind: "passkey",
		interactive: true,
		async prefetch(uid, ids = []) {
			cached = { uid, ...(await get(saltOf(unb64(uid)), ids)) };
		},
		async kek(uid: Uint8Array, slots: TpmSlot[]) {
			const key = b64(uid);
			let r: { prf: Uint8Array; id: string };
			if (cached?.uid === key) r = cached;
			else r = slots.length ? await get(saltOf(uid), slots.flatMap((s) => (s.id ? [s.id] : []))) : await enrol(saltOf(uid));
			cached = undefined;
			try {
				return { kek: await deriveTpmKek(r.prf, uid), id: r.id };
			} finally {
				r.prf.fill(0);
			}
		},
	};
}
