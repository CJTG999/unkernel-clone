// SPDX-License-Identifier: MIT
// Copyright (C) 2026 vakharwalad23
// The TPM on Node (core/tpm.ts): the engine, kwtpm.wasm next to the kernel,
// in a worker_threads Worker running tpm-entry.ts, and fileTpmStore().
//
// From source, Node starts the worker from tpm-entry.ts itself. `pnpm
// build` (build.config.ts, WORKERS) replaces the URL below (it must appear
// exactly once in this file) with the bundled entry as a string literal.

import { open, readFile, rename, rm } from "node:fs/promises";
import { dirname } from "node:path";
import { Worker } from "node:worker_threads";
import type { TpmEngineEndpoint, TpmFromEngine, TpmPlatform, TpmStore } from "../core/tpm.ts";

export function spawnNodeTpm(): TpmEngineEndpoint {
	const entry: URL | string = new URL("./tpm-entry.ts", import.meta.url);
	const opts = { name: "unkernel-tpm" };
	const w = typeof entry === "string" ? new Worker(entry, { ...opts, eval: true }) : new Worker(entry, opts);
	// The engine belongs to the machine, whose end ends it.
	w.unref();
	return {
		post: (msg, transfer) => w.postMessage(msg, transfer ?? []),
		listen(h) {
			w.on("message", (m: TpmFromEngine) => h.message(m));
			w.on("error", h.error);
		},
		terminate: () => void w.terminate(),
	};
}

/** The real engine on Node: `wasm` is kwtpm.wasm (compiled once, on first use). */
export function nodeTpm(wasm: URL): TpmPlatform {
	let module: Promise<WebAssembly.Module> | undefined;
	return {
		module: () => (module ??= readFile(wasm).then((b) => WebAssembly.compile(b), (e: NodeJS.ErrnoException) => {
			module = undefined;
			throw new Error(e.code === "ENOENT" ? `${wasm.pathname} is missing (build it with tpm/build.sh)` : e.message);
		})),
		spawn: spawnNodeTpm,
	};
}

/**
 * The TPM's record in a file (the CLI's --tpm-state): written to a temporary
 * file, synced and renamed over it, and held by one process at a time
 * through `<path>.lock`.
 */
export function fileTpmStore(path: string): TpmStore {
	const lockPath = `${path}.lock`;
	return {
		label: `file ${path}`,
		async load() {
			try {
				return new Uint8Array(await readFile(path));
			} catch (e) {
				if ((e as NodeJS.ErrnoException).code === "ENOENT") return null;
				throw e;
			}
		},
		async save(record) {
			const tmp = `${path}.tmp`;
			const f = await open(tmp, "w", 0o600);
			try {
				await f.write(record);
				await f.sync();
			} finally {
				await f.close();
			}
			await rename(tmp, path);
			const d = await open(dirname(path), "r");
			try {
				await d.sync();
			} finally {
				await d.close();
			}
		},
		async lock() {
			for (let tries = 0; ; tries++) {
				try {
					const f = await open(lockPath, "wx", 0o600);
					await f.write(String(process.pid));
					await f.close();
					return () => void rm(lockPath, { force: true });
				} catch (e) {
					if ((e as NodeJS.ErrnoException).code !== "EEXIST" || tries) throw e;
					const pid = Number((await readFile(lockPath, "utf8").catch(() => "")).trim());
					if (pid && pidAlive(pid)) throw new Error(`${path} is in use by process ${pid}`);
					// Left by a process that died: take it over.
					await rm(lockPath, { force: true });
				}
			}
		},
	};
}

function pidAlive(pid: number): boolean {
	try {
		process.kill(pid, 0);
		return true;
	} catch (e) {
		return (e as NodeJS.ErrnoException).code === "EPERM";
	}
}
