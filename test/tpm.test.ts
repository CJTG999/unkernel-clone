// SPDX-License-Identifier: MIT
// Copyright (C) 2026 vakharwalad23
// kwtpm end to end: the kernel's chip driver (drivers/char/tpm/kwtpm.c) on
// the SDK's TpmHost (js/core/tpm.ts) with FakeTpmBackend and with libtpms
// (kwtpm.wasm). The guest program test/tpm/tpmtest.c (built here with zig
// cc, static aarch64 musl, from a host directory mounted over 9p) sends raw
// TPM 2.0 commands through /dev/tpm0 and /dev/tpmrm0. On the UP kernel, and
// on the SMP kernel in worker mode with the program on CPU 1. Also: no TPM
// without the option, state that persists sealed with a key (and does not
// open with another), and a snapshot restored with the TPM's volatile state
// (PCRs, an object the resource manager holds), refused once the stored
// state moved on.
//
//   node --test test/tpm.test.ts
//   UNKERNEL_TEST_KERNEL=path ...        another bundle instead of vendor/build/bundle/unkernel.wasm
//   ZIG=path ...                         zig for the guest program (default: zig on PATH)
import test, { after, before, describe } from "node:test";
import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { existsSync, mkdtempSync, readFileSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { FakeTpmBackend, bundledKernelUrl, createKernel, fileTpmStore, keySealer, loadKernelModule, nodeFs } from "../js/node.ts";

type Instance = Awaited<ReturnType<typeof createKernel>>;

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");
const testKernel = process.env.UNKERNEL_TEST_KERNEL ? path.resolve(process.env.UNKERNEL_TEST_KERNEL) : undefined;
const kernelFile = testKernel ?? fileURLToPath(bundledKernelUrl);
const KERNEL_TROUBLE = /WARNING|BUG|Oops|Call trace|INFO: rcu| stall|blocked for more|kwtpm: (chip|register)/;
const sleep = (ms: number) => new Promise<void>((r) => setTimeout(r, ms));

const hasDriver = WebAssembly.Module.imports(await loadKernelModule(readFileSync(kernelFile))).some((i) => i.name === "wasm_driver_tpm_init");
const hasSmp = WebAssembly.Module.imports(await loadKernelModule(readFileSync(kernelFile), { smp: true })).some((i) => i.name === "wasm_cpu_start");
const hasEngine = existsSync(fileURLToPath(new URL("./kwtpm.wasm", bundledKernelUrl)));
const noDriver = !hasDriver && "the kernel has no kwtpm";
const noEngine = !hasEngine && "no kwtpm.wasm (tpm/build.sh)";

const dir = mkdtempSync(path.join(tmpdir(), "kw-tpm-test-"));
const mounts = { "/mnt/tpm": { fs: nodeFs(dir), readOnly: true } };
const TPMTEST = "/mnt/tpm/tpmtest";
const KEY = new Uint8Array(32).fill(7);

before(() => {
	const cc = spawnSync(process.env.ZIG ?? "zig", ["cc", "-target", "aarch64-linux-musl", "-mcpu=generic", "-static", "-O2", "-s", "-o", path.join(dir, "tpmtest"), path.join(root, "test/tpm/tpmtest.c")], { encoding: "utf8" });
	assert.equal(cc.status, 0, `building tpmtest: ${cc.stderr}`);
});
after(() => rmSync(dir, { recursive: true, force: true }));

async function trouble(vm: Instance): Promise<string> {
	const r = await vm.exec("dmesg", []);
	return r.stdout.split("\n").filter((l) => KERNEL_TROUBLE.test(l)).join("\n");
}

async function tpmtest(vm: Instance, args: string[], env: Record<string, string> = {}): Promise<string> {
	const r = await vm.exec(TPMTEST, args, { env });
	assert.equal(r.exitCode, 0, `tpmtest ${args.join(" ")}: ${r.stdout}${r.stderr}`);
	return r.stdout;
}

async function boot(opts: Parameters<typeof createKernel>[0]): Promise<Instance> {
	const vm = await createKernel({ kernel: testKernel, mounts, log: () => {}, ...opts });
	assert.equal(await tpmtest(vm, ["wait", "30"]), "present\n");
	return vm;
}

describe("kwtpm", { skip: noDriver }, () => {
	test("no TPM without the option", { timeout: 120000 }, async () => {
		const vm = await createKernel({ kernel: testKernel, mounts, log: () => {} });
		try {
			const r = await vm.exec("ls", ["/dev/tpm0", "/dev/tpmrm0"]);
			assert.notEqual(r.exitCode, 0);
			assert.equal(vm.tpm, undefined);
			assert.doesNotMatch((await vm.exec("dmesg", [])).stdout, /kwtpm/);
		} finally {
			vm.stop();
		}
	});

	test("FakeTpmBackend: the chip registers and answers through both devices", { timeout: 120000 }, async () => {
		const vm = await boot({ tpm: { backend: new FakeTpmBackend() } });
		try {
			assert.equal(await tpmtest(vm, ["caps"]), "family 2.0 revision 183 manufacturer KWFT\n");
			assert.equal(await tpmtest(vm, ["caps"], { TPMTEST_DEV: "/dev/tpm0" }), "family 2.0 revision 183 manufacturer KWFT\n");
			assert.match(await tpmtest(vm, ["random", "16"]), /^[0-9a-f]{32}\n$/);
			assert.equal(vm.tpm!.status, "ready");
			assert.equal(await trouble(vm), "");
		} finally {
			vm.stop();
		}
	});

	for (const c of [
		{ name: "UP", opts: {}, env: {} as Record<string, string> },
		{ name: "SMP, 2 CPUs in a worker, the program on CPU 1", opts: { cpus: 2, worker: true }, env: { TPMTEST_CPU: "1" }, skip: !hasSmp && "the bundle has no SMP patch" },
	]) {
		test(`libtpms: commands through the resource manager (${c.name})`, { skip: noEngine || c.skip, timeout: 300000 }, async () => {
			const vm = await boot({ ...c.opts, tpm: true });
			try {
				assert.match(await tpmtest(vm, ["caps"], c.env), /^family 2\.0 revision 183 manufacturer IBM\n$/);
				assert.match(await tpmtest(vm, ["random", "32"], c.env), /^[0-9a-f]{64}\n$/);
				const zero = "0".repeat(64);
				assert.equal(await tpmtest(vm, ["pcr", "16"], c.env), `${zero}\n`);
				await tpmtest(vm, ["extend", "16", "11".repeat(32)], c.env);
				// SHA-256(32 zero bytes || 32 bytes of 0x11)
				assert.equal(await tpmtest(vm, ["pcr", "16"], c.env), "8878b15a7d6a3a4f464e8f9f42591dbc0cf4bedea0ec309003d2b2ee53655ef8\n");
				assert.match(await tpmtest(vm, ["hold", "/mnt/tpm"], c.env), /^held 0x80[0-9a-f]+\npublic ok\n$/);
				assert.equal(await trouble(vm), "");
			} finally {
				vm.stop();
			}
		});
	}

	test("libtpms: state persists sealed with a key, and does not open with another", { skip: noEngine, timeout: 300000 }, async () => {
		const state = path.join(dir, "state.tpm");
		let vm = await boot({ tpm: { store: fileTpmStore(state), sealer: keySealer(KEY) } });
		try {
			assert.equal(await tpmtest(vm, ["persist", "0x81000001"]), "persisted\n");
		} finally {
			vm.stop();
		}
		await vm.exited;
		const rec = readFileSync(state, "utf8");
		assert.doesNotMatch(rec, /"plain"/);
		vm = await boot({ tpm: { store: fileTpmStore(state), sealer: keySealer(KEY) } });
		try {
			assert.equal(await tpmtest(vm, ["public", "0x81000001"]), "public ok\n");
		} finally {
			vm.stop();
		}
		await vm.exited;
		const logs: string[] = [];
		vm = await createKernel({ kernel: testKernel, mounts, log: (m) => logs.push(m), tpm: { store: fileTpmStore(state), sealer: keySealer(new Uint8Array(32).fill(8)) } });
		try {
			for (let i = 0; i < 50 && vm.tpm!.status !== "failed"; i++) await sleep(100);
			assert.equal(vm.tpm!.status, "failed");
			assert.match(vm.tpm!.error ?? "", /does not open this TPM/);
			assert.notEqual((await vm.exec("ls", ["/dev/tpm0"])).exitCode, 0);
		} finally {
			vm.stop();
		}
	});

	test("libtpms: a snapshot keeps PCRs and the resource manager's object; a restore after the state moved on is refused", { skip: noEngine, timeout: 300000 }, async () => {
		const state = path.join(dir, "snap.tpm");
		const tpm = () => ({ store: fileTpmStore(state), sealer: keySealer(KEY) });
		let snap;
		const vm = await boot({ tpm: tpm() });
		try {
			await tpmtest(vm, ["extend", "16", "22".repeat(32)]);
			await vm.exec("sh", ["-c", `setsid ${TPMTEST} hold /tmp/go > /tmp/hold.log 2>&1 < /dev/null &`]);
			let held = false;
			for (let i = 0; i < 100 && !held; i++) {
				held = /^held /.test((await vm.exec("cat", ["/tmp/hold.log"])).stdout);
				if (!held) await sleep(100);
			}
			assert.ok(held, "tpmtest hold said held");
			snap = await vm.snapshot({ stop: true });
		} finally {
			vm.stop();
		}
		await vm.exited;
		assert.ok(snap.devices.tpm?.part?.volatile, "the snapshot has the TPM's volatile state");
		assert.doesNotMatch(JSON.stringify(snap.devices.tpm), /"permanent"/);
		const pcr = (await (async () => {
			const vm2 = await createKernel({ kernel: testKernel, mounts, log: () => {}, restore: snap, tpm: tpm() });
			try {
				await vm2.exec("touch", ["/tmp/go"]);
				let log = "";
				for (let i = 0; i < 100 && !/public ok/.test(log); i++) {
					log = (await vm2.exec("cat", ["/tmp/hold.log"])).stdout;
					await sleep(100);
				}
				assert.match(log, /^held 0x[0-9a-f]+\npublic ok\n$/);
				const value = await tpmtest(vm2, ["pcr", "16"]);
				// The restored machine writes the TPM's NV: the snapshot is stale from here on.
				await tpmtest(vm2, ["persist", "0x81000002"]);
				assert.equal(await trouble(vm2), "");
				return value;
			} finally {
				vm2.stop();
			}
		})());
		// SHA-256(32 zero bytes || 32 bytes of 0x22)
		assert.equal(pcr, "ee4b0e933b56cdf12a42b1e3f3b9ed1aa70cf9f3cf37325693255c8bfbcb8ba8\n");
		await assert.rejects(createKernel({ kernel: testKernel, mounts, log: () => {}, restore: snap, tpm: tpm() }), /the TPM changed since this snapshot/);
	});
});
