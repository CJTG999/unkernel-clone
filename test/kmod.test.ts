// SPDX-License-Identifier: MIT
// Copyright (C) 2026 Pooya Parsa <pooya@pi0.io>
// Loadable kernel modules end to end (kernel arch/wasm/kernel/module.c and
// kmod.c, host js/core/kmod.ts; .agents/kernel/kmod.md) on the kernels of
// `kernel/build.sh modules`: the test modules of test/kmod/ (built here as
// external Kbuild modules, test/kmod/build.sh) loaded with insmod,
// init_module(2) and finit_module(2) into the base shell, and the kernel's
// own modules (iso9660, Bluetooth with kwbt) from modules.cpio with
// modprobe. On the UP kernel inline and in worker mode, and on the SMP
// kernel with 2, 4 and 8 CPUs from CPUs other than 0; lowered
// (vmlinux32.wasm) and wasm64 (vmlinux). Module code called by the kernel
// and through function pointers on every CPU, a module calling the kernel
// and another module, parameters, the memory /proc/modules counts, the
// failure paths, unloading, and snapshots restored with their modules.
// One modules.cpio holds both kernels' sets (their releases differ:
// 7.3.4+ and 7.3.4-smp+): the bundle of the two kernels with modules boots
// it with 1 CPU and with 2, and modprobe and request_module() find the
// booted kernel's set.
//
//   node --test test/kmod.test.ts       (pnpm test:kmod runs the parser's tests too)
//   UNKERNEL_TEST_KOUT=dir ...          the UP kernel with modules (default vendor/build/kernel-mod)
//   UNKERNEL_TEST_KOUT_SMP=dir ...      the SMP one (default vendor/build/kernel-mod-smp; KW_SMP=1 kernel/build.sh modules)
//   UNKERNEL_TEST_KMOD=dir ...          their installed modules (default vendor/build/kmod: lib/modules/RELEASE, modules.cpio)
//   UNKERNEL_TEST_BASE=file ...         the base initramfs (default vendor/build/initramfs/base.cpio)
//   UNKERNEL_TEST_CPUS=2,4,8 ...        CPU counts of the SMP tests
//   UNKERNEL_TEST_KOUT_OTHER=dir ...    a UP kernel with modules of another build or configuration
//                                       (another KOUT_MOD): the test modules built against it are refused
//   ZIG=path ...                        zig for the guest programs
//
// Each kernel's tests skip, saying why, when it or its modules are not built.
import test, { describe } from "node:test";
import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";

const sdk: typeof import("../js/node.ts") = await import("../js/node.ts");
const { createKernel, FakeGattCentral, VirtualLeController, fakeDemoPeripheral, deviceAddress, formatAddress } = sdk;
type Instance = Awaited<ReturnType<typeof createKernel>>;
type BootOptions = NonNullable<Parameters<typeof createKernel>[0]>;

const root = fileURLToPath(new URL("..", import.meta.url));
const env = (name: string, def: string) => path.resolve(process.env[name] ?? path.join(root, def));
const koutUp = env("UNKERNEL_TEST_KOUT", "vendor/build/kernel-mod");
const koutSmp = env("UNKERNEL_TEST_KOUT_SMP", "vendor/build/kernel-mod-smp");
const kmodDir = env("UNKERNEL_TEST_KMOD", "vendor/build/kmod");
const baseCpio = env("UNKERNEL_TEST_BASE", "vendor/build/initramfs/base.cpio");
const cpuCounts = (process.env.UNKERNEL_TEST_CPUS ?? "2,4,8").split(",").map(Number).filter((n) => n > 1);
const zig = process.env.ZIG ?? "zig";
/** Kernel messages that must not appear. */
const KERNEL_TROUBLE = /WARNING|BUG|Oops|Call trace|INFO: rcu| stall|blocked for more/;

/** One kernel under test: its build directory, its installed modules, the test modules built against it. */
interface Variant {
	name: "UP" | "SMP";
	kout: string;
	skip: string | false;
	/** Its uname -r: its modules are in /lib/modules/<release>. */
	release: string;
	/** vmlinux32.wasm and vmlinux. */
	lowered: string;
	wasm64: string;
	/** base.cpio + modules.cpio. */
	initrd?: Uint8Array;
	/** Where test/kmod/build.sh put the test modules and kmt. */
	out?: string;
}

const work = mkdtempSync(path.join(tmpdir(), "kmod-test-"));
process.on("exit", () => rmSync(work, { recursive: true, force: true }));

/** modules.cpio: every installed kernel's modules, in /lib/modules/RELEASE. */
const modulesCpio = path.join(kmodDir, "modules.cpio");

function variant(name: "UP" | "SMP", kout: string): Variant {
	const releaseFile = path.join(kout, "include/config/kernel.release");
	const v: Variant = { name, kout, skip: false, release: "", lowered: path.join(kout, "vmlinux32.wasm"), wasm64: path.join(kout, "vmlinux") };
	const build = `kernel/build.sh modules${name === "SMP" ? ", KW_SMP=1" : ""}`;
	for (const [f, why] of [
		[path.join(kout, ".config"), `no kernel with modules in ${kout} (${build})`],
		[releaseFile, `no ${releaseFile}`],
		[v.lowered, `no ${v.lowered}`],
		[v.wasm64, `no ${v.wasm64}`],
		[path.join(kout, "Module.symvers"), `no ${kout}/Module.symvers`],
		[modulesCpio, `no ${modulesCpio} (${build})`],
		[baseCpio, `no ${baseCpio} (kernel/build.sh base)`],
	] as const) {
		if (!existsSync(f)) return { ...v, skip: why };
	}
	if (!/^CONFIG_MODULES=y$/m.test(readFileSync(path.join(kout, ".config"), "utf8"))) return { ...v, skip: `${kout} has no CONFIG_MODULES` };
	v.release = readFileSync(releaseFile, "utf8").trim();
	const dep = path.join(kmodDir, "lib/modules", v.release, "modules.dep");
	if (!existsSync(dep)) return { ...v, skip: `no ${dep}: its modules are not installed (${build})` };
	v.initrd = new Uint8Array(Buffer.concat([readFileSync(baseCpio), readFileSync(modulesCpio)]));
	return v;
}

const UP = variant("UP", koutUp);
const SMP = variant("SMP", koutSmp);

/** Build the test modules (and the guest programs) against `v` once; a failure fails the test that needs them. */
function built(v: Variant): string {
	if (v.out) return v.out;
	const out = path.join(work, v.name);
	const r = spawnSync(path.join(root, "test/kmod/build.sh"), [v.kout, out], { encoding: "utf8" });
	assert.equal(r.status, 0, `test/kmod/build.sh ${v.kout}:\n${r.stdout}${r.stderr}`);
	const cc = spawnSync(zig, ["cc", "-target", "aarch64-linux-musl", "-mcpu=generic", "-static", "-O2", "-s", "-o", path.join(out, "kwbt"), path.join(root, "test/bluetooth/kwbt.c")], { encoding: "utf8" });
	assert.equal(cc.status, 0, `building kwbt: ${cc.stderr}`);
	v.out = out;
	return out;
}

const boot = async (t: { after(fn: () => unknown): void }, opts: BootOptions) => {
	const vm = await createKernel({ log: () => {}, ...opts });
	t.after(() => vm.stop({ reason: "test cleanup" }));
	return vm;
};

/** A shell command's output; a failure is an error with its output. */
async function sh(vm: Instance, cmd: string): Promise<string> {
	const r = await vm.exec("sh", ["-c", cmd]);
	if (r.exitCode !== 0) throw new Error(`${cmd}: exit ${r.exitCode}: ${r.stderr}${r.stdout}`);
	return r.stdout;
}

/** A command that must fail: its stderr. */
async function shFails(vm: Instance, cmd: string): Promise<string> {
	const r = await vm.exec("sh", ["-c", cmd]);
	assert.notEqual(r.exitCode, 0, `${cmd} should fail; printed ${r.stdout}`);
	return r.stderr;
}

/**
 * A snapshot that stops the machine, encoded and decoded. snapshot() refuses
 * while vsock packets are in flight (an exec's last ones may still be).
 */
async function snapshot(vm: Instance): Promise<ReturnType<typeof sdk.decodeSnapshot>> {
	for (let i = 0; ; i++) {
		try {
			return sdk.decodeSnapshot(sdk.encodeSnapshot(await vm.snapshot({ stop: true })));
		} catch (e) {
			if (i >= 40 || !/in flight/.test(String((e as Error)?.message))) throw e;
			await new Promise((done) => setTimeout(done, 50));
		}
	}
}

/** Kernel messages since the last call (dmesg -c). */
const dmesg = (vm: Instance) => sh(vm, "dmesg -c");

const MODULES = ["kmt_a", "kmt_b", "kmt_c", "kmt_fail", "kmt_host", "kmt_nohost"];

/** Copy files into the guest's /tmp/kmod. */
async function put(vm: Instance, files: Record<string, Uint8Array>): Promise<void> {
	await sh(vm, "mkdir -p /tmp/kmod");
	for (const [name, bytes] of Object.entries(files)) {
		const r = await vm.exec("sh", ["-c", `cat > /tmp/kmod/${name}`], { input: bytes });
		assert.equal(r.exitCode, 0, `copying ${name}: ${r.stderr}`);
	}
	await sh(vm, "chmod +x /tmp/kmod/kmt /tmp/kmod/kwbt 2>/dev/null; true");
}

/** The test modules and the guest programs of `v`, in /tmp/kmod. */
async function install(vm: Instance, v: Variant): Promise<void> {
	const out = built(v);
	const files: Record<string, Uint8Array> = {};
	for (const n of [...MODULES.map((m) => `${m}.ko`), "kmt", "kwbt"]) files[n] = readFileSync(path.join(out, n));
	await put(vm, files);
	// Modules load from /lib/modules on request (request_module()): the base shell has no /sbin.
	await sh(vm, "echo /bin/modprobe > /proc/sys/kernel/modprobe");
}

/** Run `cmd` on CPU `cpu` (kmt pin). */
const on = (cpu: number, cmd: string) => `/tmp/kmod/kmt pin ${cpu} sh -c '${cmd}'`;
const ins = (name: string, params = "") => `insmod /tmp/kmod/${name}.ko ${params}`;
const rm = (name: string) => `rmmod ${name}`;

/** An ELF section of a .ko (the 64-bit header kwko writes). */
interface KoSection {
	name: string;
	/** Where its header is in the file. */
	header: number;
	type: number;
	flags: bigint;
	offset: number;
	size: number;
	/** Its name's offset in the section name table. */
	nameAt: number;
}

function koSections(b: Uint8Array): Map<string, KoSection> {
	const dv = new DataView(b.buffer, b.byteOffset, b.byteLength);
	const shoff = Number(dv.getBigUint64(0x28, true)), shentsize = dv.getUint16(0x3a, true), shnum = dv.getUint16(0x3c, true), shstrndx = dv.getUint16(0x3e, true);
	const strtab = Number(dv.getBigUint64(shoff + shstrndx * shentsize + 0x18, true));
	const out = new Map<string, KoSection>();
	for (let i = 1; i < shnum; i++) {
		const h = shoff + i * shentsize, nameAt = strtab + dv.getUint32(h, true);
		let end = nameAt;
		while (b[end]) end++;
		const name = new TextDecoder().decode(b.subarray(nameAt, end));
		out.set(name, { name, header: h, type: dv.getUint32(h + 4, true), flags: dv.getBigUint64(h + 8, true), offset: Number(dv.getBigUint64(h + 0x18, true)), size: Number(dv.getBigUint64(h + 0x20, true)), nameAt });
	}
	return out;
}

/** A copy of a .ko with `edit` applied (to the copy and its sections). */
function koEdit(ko: Uint8Array, edit: (b: Uint8Array, dv: DataView, s: Map<string, KoSection>) => void): Uint8Array {
	const b = new Uint8Array(ko);
	edit(b, new DataView(b.buffer), koSections(b));
	return b;
}

/** A .ko's vermagic (its .modinfo) and where its value is in the file. */
function vermagic(ko: Uint8Array): { value: string; at: number } {
	const m = koSections(ko).get(".modinfo")!;
	const text = Buffer.from(ko.subarray(m.offset, m.offset + m.size)).toString("latin1");
	const i = text.split("\0").find((e) => e.startsWith("vermagic="));
	assert.ok(i, "the .ko has a vermagic");
	return { value: i.slice("vermagic=".length), at: m.offset + text.indexOf(i) + "vermagic=".length };
}

/** A copy of a .ko whose vermagic has `field`'s ("build:" or "config:") last character changed: as if built against another kernel build. */
function otherBuild(ko: Uint8Array, field: "build:" | "config:"): Uint8Array {
	return koEdit(ko, (b) => {
		const { value, at } = vermagic(b);
		const f = value.indexOf(field);
		assert.ok(f >= 0, `vermagic ${value} has ${field}`);
		const sp = value.indexOf(" ", f), end = at + (sp < 0 ? value.length : sp);
		b[end - 1] = b[end - 1] === 0x30 ? 0x31 : 0x30;
	});
}

/** /proc/modules: name -> size, users, the modules using it. */
async function modules(vm: Instance): Promise<Map<string, { size: number; refs: number; by: string[] }>> {
	const out = await sh(vm, "cat /proc/modules");
	return new Map(out.split("\n").filter(Boolean).map((l) => {
		const [name, size, refs, by] = l.split(" ");
		return [name!, { size: Number(size), refs: Number(refs), by: by === "-" ? [] : by!.split(",").filter(Boolean) }];
	}));
}

/** /proc/kmt_a's fields. */
function parseA(out: string): { calls: number; counter: number; cpu: number; hits: Map<number, number> } {
	const m = /kmt_a calls=(\d+) magic=0x4b4d5441 counter=(\d+) buf=kmalloc-ok cpu=(\d+)\nkmt_a hits((?: \d+:\d+)+)\n/.exec(out);
	assert.ok(m, `unexpected /proc/kmt_a: ${out}`);
	const hits = new Map(m[4]!.trim().split(" ").map((p) => p.split(":").map(Number) as [number, number]));
	return { calls: Number(m[1]), counter: Number(m[2]), cpu: Number(m[3]), hits };
}

const B_OK = /^kmt_b direct=5 indirect=9 counter=(\d+) same=1$/m;

/** The two forms of a kernel: lowered (the default), wasm64. */
const forms = (v: Variant) => [
	{ form: "lowered", kernel: v.lowered },
	{ form: "wasm64", kernel: v.wasm64 },
];

const reEscape = (s: string) => s.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");

/**
 * The vermagic of `v`'s modules names its build (the banner's build id) and
 * its configuration; a module of another build or configuration is refused
 * at load, the message naming both; the module as built then loads.
 */
async function refusesOtherBuilds(t: { after(fn: () => unknown): void }, v: Variant, kernel: string, cpus: number): Promise<void> {
	const vm = await boot(t, { kernel, initrd: v.initrd, ...(cpus > 1 ? { cpus } : {}) });
	await install(vm, v);
	const id = /^#(\S+) /.exec(await sh(vm, "uname -v"))?.[1];
	assert.ok(id?.endsWith("-mod"), `the build id of a kernel with modules: ${id}`);
	const ko = readFileSync(path.join(built(v), "kmt_a.ko"));
	const ours = vermagic(ko).value;
	assert.match(ours, new RegExp(`^${reEscape(v.release)} ${v.name === "SMP" ? "SMP " : ""}mod_unload wasm build:${reEscape(id!)} config:[0-9a-f]{12}$`));
	// The kernel's own modules (kernel/build.sh modules) say the same as those built outside the tree against it.
	assert.equal(vermagic(readFileSync(path.join(kmodDir, "lib/modules", v.release, "kernel/fs/isofs/isofs.ko"))).value, ours);
	const other = { build: otherBuild(ko, "build:"), config: otherBuild(ko, "config:") };
	await put(vm, { "build.ko": other.build, "config.ko": other.config });
	await dmesg(vm);
	for (const [f, bytes] of Object.entries(other)) {
		const theirs = vermagic(bytes).value;
		assert.notEqual(theirs, ours);
		assert.match(await shFails(vm, `insmod /tmp/kmod/${f}.ko`), /Exec format error|invalid module format/i);
		const log = await dmesg(vm);
		assert.ok(log.includes(`kmt_a: version magic '${theirs}' should be '${ours}'`), `the refusal names both: ${log}`);
	}
	assert.ok(!(await modules(vm)).has("kmt_a"));
	await sh(vm, `${ins("kmt_a")} && ${ins("kmt_b")}`);
	assert.match(await sh(vm, "cat /proc/kmt_b"), B_OK);
	assert.doesNotMatch(await sh(vm, "dmesg"), KERNEL_TROUBLE);
}

describe("kmod: UP kernel", { skip: UP.skip }, () => {
	const kernel = UP.lowered;

	test("a module calls the kernel, is called through function pointers, keeps its data and has a parameter; a second uses the first's function, function address and variable; unload and reload by init_module and finit_module", async (t) => {
		const vm = await boot(t, { kernel, initrd: UP.initrd });
		await install(vm, UP);
		await dmesg(vm);
		await sh(vm, ins("kmt_a", "param=42"));
		const log = await dmesg(vm);
		assert.match(log, /kmt_a: init on cpu 0, magic 0x4b4d5441, bss 0, param 42/);
		// The module core asked which form this kernel runs: no refusal of the other one.
		assert.doesNotMatch(log, /kmod: .*built for/);
		assert.equal((await sh(vm, "cat /sys/module/kmt_a/parameters/param")).trim(), "42");
		let a = parseA(await sh(vm, "cat /proc/kmt_a"));
		assert.deepEqual([a.calls, a.counter, a.cpu], [1, 1000, 0]);
		a = parseA(await sh(vm, "cat /proc/kmt_a"));
		assert.equal(a.calls, 2, "its .bss keeps counting");
		assert.equal(a.hits.get(0), 2, "the kernel ran its IPI callback (on_each_cpu)");

		await sh(vm, ins("kmt_b"));
		assert.equal(Number(B_OK.exec(await sh(vm, "cat /proc/kmt_b"))?.[1]), 1014);
		assert.equal(parseA(await sh(vm, "cat /proc/kmt_a")).counter, 1014, "B changed A's variable through A's function");
		const mods = await modules(vm);
		assert.deepEqual([mods.get("kmt_a")!.refs, mods.get("kmt_a")!.by], [1, ["kmt_b"]]);
		assert.deepEqual([mods.get("kmt_b")!.refs, mods.get("kmt_b")!.by], [0, []]);
		// Its size counts what it holds: the struct module, the side module this kernel runs, its data.
		const s = koSections(readFileSync(path.join(built(UP), "kmt_a.ko")));
		const least = s.get(".kw.wasm32")!.size + s.get(".kw.mem")!.size + s.get(".gnu.linkonce.this_module")!.size;
		assert.ok(mods.get("kmt_a")!.size >= least && mods.get("kmt_a")!.size < least + 4096, `kmt_a's size ${mods.get("kmt_a")!.size}, at least ${least}`);

		// A module in use stays; unloaded in order, they are gone, and a reload starts afresh.
		assert.match(await shFails(vm, rm("kmt_a")), /Resource temporarily unavailable/);
		await sh(vm, `${rm("kmt_b")} && ${rm("kmt_a")}`);
		assert.match(await dmesg(vm), /kmt_a: exit/);
		assert.ok(![...(await modules(vm)).keys()].some((n) => n.startsWith("kmt_")));
		assert.match(await shFails(vm, "cat /proc/kmt_a"), /No such file/);
		await sh(vm, "/tmp/kmod/kmt finit /tmp/kmod/kmt_a.ko param=5");
		a = parseA(await sh(vm, "cat /proc/kmt_a"));
		assert.deepEqual([a.calls, a.counter], [1, 1000], "a fresh copy");
		await sh(vm, `${rm("kmt_a")} && /tmp/kmod/kmt init /tmp/kmod/kmt_a.ko && /tmp/kmod/kmt init /tmp/kmod/kmt_b.ko`);
		assert.match(await sh(vm, "cat /proc/kmt_b"), B_OK);
		assert.equal((await sh(vm, "cat /sys/module/kmt_a/parameters/param")).trim(), "7");
		assert.doesNotMatch(await sh(vm, "dmesg"), KERNEL_TROUBLE);
	});

	test("failures: a missing symbol, bytes that are not a module, truncated, a broken or missing side module, the other form, an unknown host import, an init that fails; the kernel goes on", async (t) => {
		const vm = await boot(t, { kernel, initrd: UP.initrd });
		await install(vm, UP);
		const ko = readFileSync(path.join(built(UP), "kmt_a.ko"));
		const form = koSections(ko).get(".kw.wasm32")!;
		await put(vm, {
			// The other form under this one's name: the names are as long.
			"swapped.ko": koEdit(ko, (_b, dv, s) => {
				const h32 = s.get(".kw.wasm32")!.header, h64 = s.get(".kw.wasm64")!.header;
				const n32 = dv.getUint32(h32, true);
				dv.setUint32(h32, dv.getUint32(h64, true), true);
				dv.setUint32(h64, n32, true);
			}),
			"noform.ko": koEdit(ko, (b, _dv, s) => b.set(new TextEncoder().encode(".kw.wasmXX"), s.get(".kw.wasm32")!.nameAt)),
			"junk.ko": koEdit(ko, (b) => b.fill(0xff, form.offset, form.offset + 64)),
			"short.ko": koEdit(ko, (_b, dv) => dv.setBigUint64(form.header + 0x20, 200n, true)),
		});
		await dmesg(vm);

		assert.match(await shFails(vm, ins("kmt_b")), /unknown symbol|No such file|Invalid/i);
		assert.match(await dmesg(vm), /kmt_b: Unknown symbol kmt_a_add/);

		await sh(vm, "head -c 3000 /dev/urandom > /tmp/kmod/random.ko; head -c 900 /tmp/kmod/kmt_a.ko > /tmp/kmod/truncated.ko; : > /tmp/kmod/empty.ko");
		assert.match(await shFails(vm, "/tmp/kmod/kmt finit /tmp/kmod/random.ko"), /Exec format error/);
		assert.match(await shFails(vm, "/tmp/kmod/kmt finit /tmp/kmod/truncated.ko"), /Exec format error|Invalid argument/);
		assert.match(await shFails(vm, `/tmp/kmod/kmt init /tmp/kmod/kmt_a.ko "" ${Math.floor(ko.length / 2)}`), /Exec format error|Invalid argument/);
		await shFails(vm, "/tmp/kmod/kmt finit /tmp/kmod/empty.ko");
		await dmesg(vm);
		assert.match(await shFails(vm, "/tmp/kmod/kmt finit /tmp/kmod/junk.ko"), /Exec format error/);
		assert.match(await dmesg(vm), /kmod: kmt_a: not a wasm module/);
		assert.match(await shFails(vm, "/tmp/kmod/kmt finit /tmp/kmod/short.ko"), /Exec format error/);
		assert.match(await dmesg(vm), /kmod: kmt_a: (malformed module|does not compile)/);
		assert.match(await shFails(vm, "/tmp/kmod/kmt finit /tmp/kmod/swapped.ko"), /Exec format error/);
		assert.match(await dmesg(vm), /kmod: kmt_a: it is built for a wasm64 \(vmlinux\) kernel, this one is lowered/);
		assert.match(await shFails(vm, "/tmp/kmod/kmt finit /tmp/kmod/noform.ko"), /Exec format error/);
		assert.match(await dmesg(vm), /kmt_a: no \.kw\.wasm32 side module, which this kernel runs/);
		assert.match(await shFails(vm, ins("kmt_nohost")), /Exec format error|Invalid/i);
		assert.match(await dmesg(vm), /kmod: kmt_nohost: this host has no unkernel\.wasm_kmt_no_such_import/);
		assert.match(await shFails(vm, "/tmp/kmod/kmt finit /tmp/kmod/kmt_fail.ko"), /Invalid argument/);
		assert.match(await dmesg(vm), /kmt_fail: init returns -EINVAL \(data 7\)/);

		assert.ok(![...(await modules(vm)).keys()].some((n) => n.startsWith("kmt_")), "nothing that failed stays loaded");
		// What failed left the table and memory reusable: A and B load and work.
		await sh(vm, `${ins("kmt_a")} && ${ins("kmt_b")}`);
		assert.equal(parseA(await sh(vm, "cat /proc/kmt_a")).calls, 1);
		assert.match(await sh(vm, "cat /proc/kmt_b"), B_OK);
		assert.doesNotMatch(await sh(vm, "dmesg"), KERNEL_TROUBLE);
	});

	test("weak symbols nobody defines are 0, constructors run before init, a module calls a host import", async (t) => {
		const vm = await boot(t, { kernel, initrd: UP.initrd });
		await install(vm, UP);
		await sh(vm, `${ins("kmt_c")} && ${ins("kmt_host")}`);
		const log = await sh(vm, "dmesg");
		assert.match(log, /kmt_c: weak fn 0 data 0, constructor ran 1/);
		assert.match(log, /kmt_host: console \d+x\d+ from the host/);
		await sh(vm, `${rm("kmt_c")} && ${rm("kmt_host")}`);
	});

	for (const { form, kernel: k } of forms(UP)) {
		test(`${form}: vermagic names the kernel's build and configuration; a module of another is refused, naming both`, async (t) => {
			await refusesOtherBuilds(t, UP, k, 1);
		});
	}

	const koutOther = process.env.UNKERNEL_TEST_KOUT_OTHER;
	test("a module built against another build of the kernel (UNKERNEL_TEST_KOUT_OTHER) is refused, naming both", { skip: !koutOther && "UNKERNEL_TEST_KOUT_OTHER not set" }, async (t) => {
		const out = path.join(work, "OTHER");
		const r = spawnSync(path.join(root, "test/kmod/build.sh"), [path.resolve(koutOther!), out], { encoding: "utf8" });
		assert.equal(r.status, 0, `test/kmod/build.sh ${koutOther}:\n${r.stdout}${r.stderr}`);
		const theirs = readFileSync(path.join(out, "kmt_a.ko")), ours = vermagic(readFileSync(path.join(built(UP), "kmt_a.ko"))).value;
		assert.notEqual(vermagic(theirs).value, ours, `${koutOther} is the same build and configuration as ${UP.kout}`);
		const vm = await boot(t, { kernel, initrd: UP.initrd });
		await install(vm, UP);
		await put(vm, { "other.ko": theirs });
		await dmesg(vm);
		assert.match(await shFails(vm, "insmod /tmp/kmod/other.ko"), /Exec format error|invalid module format/i);
		assert.ok((await dmesg(vm)).includes(`kmt_a: version magic '${vermagic(theirs).value}' should be '${ours}'`));
		await sh(vm, ins("kmt_a"));
	});

	for (const { form, kernel: k } of forms(UP)) {
		for (const worker of [false, true]) {
			test(`snapshot (${form}, ${worker ? "worker" : "inline"}): the modules are instantiated again in the restored kernel at their bases, their data as it was`, async (t) => {
				const vm = await boot(t, { kernel: k, initrd: UP.initrd, worker });
				await install(vm, UP);
				await sh(vm, `${ins("kmt_a")} && ${ins("kmt_b")} && ${ins("kmt_c")}`);
				await sh(vm, "cat /proc/kmt_a /proc/kmt_b");
				const before = parseA(await sh(vm, "cat /proc/kmt_a"));
				const snap = await snapshot(vm);
				const vm2 = await boot(t, { kernel: k, worker, restore: snap });
				const after = parseA(await sh(vm2, "cat /proc/kmt_a"));
				assert.equal(after.calls, before.calls + 1, "its .bss as it was");
				assert.equal(after.counter, before.counter, "its .data as it was");
				assert.equal(Number(B_OK.exec(await sh(vm2, "cat /proc/kmt_b"))?.[1]), before.counter + 14, "B's relocated pointer to A still works");
				// The restored kernel unloads, loads again and keeps the modules' bookkeeping.
				assert.deepEqual((await modules(vm2)).get("kmt_a")!.by, ["kmt_b"]);
				await sh(vm2, `${rm("kmt_c")} && ${rm("kmt_b")} && ${rm("kmt_a")} && ${ins("kmt_a")} && ${ins("kmt_b")}`);
				assert.equal(Number(B_OK.exec(await sh(vm2, "cat /proc/kmt_b"))?.[1]), 1014);
				assert.doesNotMatch(await sh(vm2, "dmesg"), KERNEL_TROUBLE);
			});
		}
	}
});

describe("kmod: SMP kernel", { skip: SMP.skip }, () => {
	/** Read /proc/kmt_a on each CPU: each read runs there and every CPU runs the module's IPI callback. */
	async function readEverywhere(vm: Instance, cpus: number): Promise<ReturnType<typeof parseA>[]> {
		const everyCpu = [...Array(cpus).keys()];
		const out: ReturnType<typeof parseA>[] = [];
		for (const c of everyCpu) {
			const a = parseA(await sh(vm, on(c, "cat /proc/kmt_a")));
			assert.equal(a.cpu, c, `the read ran on CPU ${c}`);
			assert.deepEqual([...a.hits.keys()], everyCpu, "every CPU is listed");
			out.push(a);
		}
		const first = out[0]!, last = out.at(-1)!;
		for (const c of everyCpu) assert.equal(last.hits.get(c)! - first.hits.get(c)!, cpus - 1, `CPU ${c} ran the module's callback for each read`);
		return out;
	}

	for (const cpus of cpuCounts) {
		test(`${cpus} CPUs: loaded from CPUs other than 0, every CPU runs the modules' code; failures and a late one rolled back; unloaded and loaded again from another CPU; a snapshot`, async (t) => {
			const everyCpu = [...Array(cpus).keys()];
			const vm = await boot(t, { kernel: SMP.lowered, initrd: SMP.initrd, cpus });
			assert.equal(vm.stats().cpus, cpus);
			await install(vm, SMP);
			await dmesg(vm);
			await sh(vm, on(cpus - 1, ins("kmt_a")));
			assert.match(await dmesg(vm), new RegExp(`kmt_a: init on cpu ${cpus - 1},`));
			await sh(vm, on(cpus - 2, ins("kmt_b")));
			const reads = await readEverywhere(vm, cpus);
			assert.deepEqual(reads.map((r) => r.calls), everyCpu.map((c) => c + 1), "one .bss for every CPU");
			for (const c of everyCpu) assert.equal(Number(B_OK.exec(await sh(vm, on(c, "cat /proc/kmt_b")))?.[1]), 1014 + 14 * c);
			// Failures from another CPU too; one refused by CPU 0's host after this CPU linked it is taken off every CPU again.
			assert.match(await shFails(vm, on(1, "/tmp/kmod/kmt finit /tmp/kmod/kmt_fail.ko")), /Invalid argument/);
			assert.match(await shFails(vm, on(1, ins("kmt_nohost"))), /Exec format error|Invalid/i);
			assert.match(await dmesg(vm), /kmod: kmt_nohost: CPU0: kmt_nohost: this host has no unkernel\.wasm_kmt_no_such_import/);
			// A host import of a module loaded on CPU 1, called on CPU 0 (kw_host_call()); weak symbols and constructors.
			await sh(vm, on(1, `${ins("kmt_host")} && ${ins("kmt_c")}`));
			const log = await dmesg(vm);
			assert.match(log, /kmt_host: console \d+x\d+ from the host/);
			assert.match(log, /kmt_c: weak fn 0 data 0, constructor ran 1/);
			await sh(vm, on(cpus - 1, `${rm("kmt_host")} && ${rm("kmt_c")} && ${rm("kmt_b")} && ${rm("kmt_a")}`));
			assert.ok(![...(await modules(vm)).keys()].some((n) => n.startsWith("kmt_")));
			await sh(vm, on(cpus - 1, `/tmp/kmod/kmt finit /tmp/kmod/kmt_a.ko && /tmp/kmod/kmt init /tmp/kmod/kmt_b.ko`));
			assert.equal(parseA(await sh(vm, on(0, "cat /proc/kmt_a"))).calls, 1);
			const before = (await readEverywhere(vm, cpus)).at(-1)!;

			const snap = await snapshot(vm);
			assert.equal(snap.cpus, cpus);
			const vm2 = await boot(t, { kernel: SMP.lowered, restore: snap });
			assert.equal(vm2.stats().cpus, cpus);
			const after = await readEverywhere(vm2, cpus);
			assert.equal(after[0]!.calls, before.calls + 1, "its .bss as it was");
			assert.equal(after[0]!.counter, before.counter, "its .data as it was");
			for (const c of everyCpu) assert.equal(after[0]!.hits.get(c), before.hits.get(c)! + 1, `CPU ${c}'s count as it was`);
			for (const c of everyCpu) assert.match(await sh(vm2, on(c, "cat /proc/kmt_b")), B_OK);
			await sh(vm2, on(cpus - 1, `${rm("kmt_b")} && ${ins("kmt_b")}`));
			for (const c of everyCpu) assert.match(await sh(vm2, on(c, "cat /proc/kmt_b")), B_OK);
			assert.doesNotMatch(await sh(vm2, "dmesg"), KERNEL_TROUBLE);
			assert.doesNotMatch(await sh(vm2, "dmesg"), /kmod: .*CPU\d/);
		});
	}

	for (const { form, kernel } of forms(SMP)) {
		test(`2 CPUs, ${form}: vermagic names the kernel's build and configuration; a module of another is refused, naming both`, async (t) => {
			await refusesOtherBuilds(t, SMP, kernel, 2);
		});
	}

	for (const { form, kernel } of forms(SMP)) {
		for (const worker of [false, true]) {
			test(`2 CPUs, snapshot (${form}, ${worker ? "worker" : "inline"}): loaded from CPU 1, run on both, restored`, async (t) => {
				const vm = await boot(t, { kernel, initrd: SMP.initrd, cpus: 2, worker });
				await install(vm, SMP);
				await sh(vm, on(1, `${ins("kmt_a")} && ${ins("kmt_b")}`));
				for (const c of [0, 1]) assert.match(await sh(vm, on(c, "cat /proc/kmt_a")), new RegExp(`cpu=${c}\nkmt_a hits 0:${c + 1} 1:${c + 1}`));
				const snap = await snapshot(vm);
				const vm2 = await boot(t, { kernel, worker, restore: snap });
				for (const c of [0, 1]) assert.match(await sh(vm2, on(c, "cat /proc/kmt_a")), new RegExp(`calls=${c + 3} .*cpu=${c}\nkmt_a hits 0:${c + 3} 1:${c + 3}`));
				assert.match(await sh(vm2, on(1, "cat /proc/kmt_b")), B_OK);
				assert.doesNotMatch(await sh(vm2, "dmesg"), KERNEL_TROUBLE);
			});
		}
	}
});

/** An ISO 9660 image with /hello.txt and /dir/two.txt, or why there is none. */
function isoImage(): Uint8Array | string {
	const src = path.join(work, "iso-src");
	mkdirSync(path.join(src, "dir"), { recursive: true });
	writeFileSync(path.join(src, "hello.txt"), "hello from iso9660\n");
	writeFileSync(path.join(src, "dir/two.txt"), "two\n");
	const iso = path.join(work, "t.iso");
	for (const [tool, args] of [["xorriso", ["-as", "mkisofs"]], ["mkisofs", []], ["genisoimage", []]] as const) {
		const r = spawnSync(tool, [...args, "-quiet", "-V", "KMT", "-J", "-R", "-o", iso, src], { encoding: "utf8" });
		if (r.status === 0) return readFileSync(iso);
	}
	return "no xorriso, mkisofs or genisoimage to make an ISO 9660 image";
}

describe("kmod: the kernel's modules (iso9660 on request, Bluetooth with kwbt), snapshots with them in use", () => {
	const ID = fakeDemoPeripheral().id;
	const ADDR = formatAddress(deviceAddress(ID));
	const controller = () => new VirtualLeController({ central: new FakeGattCentral([fakeDemoPeripheral()]), log: () => {} });
	const iso = (UP.skip && SMP.skip) ? "" : isoImage();

	for (const v of [UP, SMP]) {
		const cpus = v.name === "UP" ? 1 : 2;
		for (const worker of [false, true]) {
			test(`${v.name}${cpus > 1 ? `, ${cpus} CPUs` : ""}, ${worker ? "worker" : "inline"}: iso9660 mounted and Bluetooth up, snapshot, restored onto a new controller`, { skip: v.skip || (typeof iso === "string" && iso), timeout: 600000 }, async (t) => {
				const opts = { kernel: v.lowered, worker, ...(cpus > 1 ? { cpus } : {}) };
				const vm = await boot(t, { ...opts, initrd: v.initrd, bluetooth: { attach: controller() } });
				await install(vm, v);
				await put(vm, { "t.iso": iso as Uint8Array });
				// The mount asks for fs-iso9660 (request_module()): modprobe loads isofs.
				await sh(vm, "mkdir -p /tmp/iso && mount -o loop,ro -t iso9660 /tmp/kmod/t.iso /tmp/iso");
				assert.equal(await sh(vm, "cat /tmp/iso/hello.txt /tmp/iso/dir/two.txt"), "hello from iso9660\ntwo\n");
				// kwbt and what it needs: bluetooth (and the crypto it selects).
				await sh(vm, `${cpus > 1 ? "/tmp/kmod/kmt pin 1 " : ""}modprobe kwbt`);
				const mods = await modules(vm);
				for (const m of ["isofs", "kwbt", "bluetooth"]) assert.ok(mods.has(m), `${m} is loaded: ${[...mods.keys()]}`);
				assert.ok(mods.get("bluetooth")!.by.includes("kwbt"));
				assert.match(await sh(vm, `for i in $(seq 100); do [ -e /sys/class/bluetooth/hci0 ] && break; sleep 0.1; done; /tmp/kmod/kwbt find ${ADDR}`), new RegExp(`found ${ADDR}`));
				assert.match(await shFails(vm, rm("bluetooth")), /Resource temporarily unavailable/);

				const snap = await snapshot(vm);
				const vm2 = await boot(t, { ...opts, restore: snap, bluetooth: { attach: controller() } });
				// isofs's code reads the disc again: its dentries and pages dropped.
				await sh(vm2, "echo 3 > /proc/sys/vm/drop_caches");
				assert.equal(await sh(vm2, "cat /tmp/iso/hello.txt; ls /tmp/iso/dir"), "hello from iso9660\ntwo.txt\n");
				const r = await sh(vm2, `for i in $(seq 100); do [ "$(dmesg | grep -c 'kwbt: controller attached')" = 2 ] && [ -e /sys/class/bluetooth/hci0 ] && break; sleep 0.1; done; dmesg | grep -c 'kwbt: controller attached'; /tmp/kmod/kwbt find ${ADDR}`);
				assert.match(r, /^2\n/, "attached again after the restore");
				assert.match(r, new RegExp(`found ${ADDR}`));
				// The restored kernel unloads what is not in use.
				await sh(vm2, `umount /tmp/iso && ${rm("isofs")}`);
				assert.ok(!(await modules(vm2)).has("isofs"));
				assert.doesNotMatch(await sh(vm2, "dmesg"), KERNEL_TROUBLE);
			});
		}
	}
});

describe("kmod: one root for both kernels (the bundle of the kernels with modules, 1 CPU and 2): modprobe and request_module() use the booted kernel's set", () => {
	const skip = UP.skip || SMP.skip || (UP.release === SMP.release && `the UP and SMP kernels with modules have one release, ${UP.release}: one root cannot hold both sets (kw_modules_smp.config)`);
	const iso = skip ? "" : isoImage();
	/** The UP kernel with base.cpio + modules.cpio and the patch to the SMP one, as kernel/build.sh base bundles the default pair. */
	let bundled: Uint8Array | undefined;
	const bundleOfPair = async () => {
		if (bundled) return bundled;
		// @ts-expect-error: a build tool in plain JavaScript, without types
		const { bundle } = await import("../kernel/tools/bundle.mjs");
		const b = bundle(readFileSync(UP.lowered), UP.initrd, { cmdline: "console=hvc0 rdinit=/init", gzip: false, smp: readFileSync(SMP.lowered) });
		assert.ok(!b.smpSkipped && b.smpPatchBytes > 0, `the modules pair bundles with its SMP patch: ${b.smpSkipped}`);
		return (bundled = new Uint8Array(b.bytes));
	};

	for (const cpus of [1, 2]) {
		const v = cpus === 1 ? UP : SMP;
		test(`${cpus} CPU${cpus > 1 ? "s" : ""}: uname -r is ${v.release || "its release"}; iso9660 loads on request and modprobe -r unloads it, modprobe kwbt loads bluetooth and libaes`, { skip: skip || (typeof iso === "string" && iso), timeout: 600000 }, async (t) => {
			const controller = new VirtualLeController({ central: new FakeGattCentral([fakeDemoPeripheral()]), log: () => {} });
			const vm = await boot(t, { kernel: await bundleOfPair(), cpus, bluetooth: { attach: controller } });
			assert.equal(vm.stats().cpus, cpus);
			assert.equal((await sh(vm, "uname -r")).trim(), v.release);
			assert.equal(/ SMP /.test(await sh(vm, "uname -v")), cpus > 1);
			assert.deepEqual((await sh(vm, "ls /lib/modules")).trim().split(/\s+/).sort(), [UP.release, SMP.release].sort(), "the root holds both sets");
			// The base shell has no /sbin: request_module() runs its modprobe.
			await sh(vm, "echo /bin/modprobe > /proc/sys/kernel/modprobe");
			await put(vm, { "t.iso": iso as Uint8Array });
			await dmesg(vm);
			await sh(vm, "mkdir -p /tmp/iso && mount -o loop,ro -t iso9660 /tmp/kmod/t.iso /tmp/iso");
			assert.equal(await sh(vm, "cat /tmp/iso/hello.txt"), "hello from iso9660\n");
			await sh(vm, "modprobe kwbt");
			let mods = await modules(vm);
			for (const m of ["isofs", "kwbt", "bluetooth", "libaes"]) assert.ok(mods.has(m), `${m} is loaded: ${[...mods.keys()]}`);
			// modules.dep lists libaes for kwbt too (depmod's lists are transitive); bluetooth uses it.
			assert.deepEqual([mods.get("bluetooth")!.by, mods.get("libaes")!.by], [["kwbt"], ["bluetooth"]]);
			assert.match(await sh(vm, `for i in $(seq 100); do [ -e /sys/class/bluetooth/hci0 ] && break; sleep 0.1; done; ls /sys/class/bluetooth`), /hci0/);
			const log = await dmesg(vm);
			assert.doesNotMatch(log, /version magic|disagrees|Exec format error|kmod: /);
			assert.doesNotMatch(log, KERNEL_TROUBLE);
			// kwbt has no exit and holds what it needs; isofs, no longer in use, goes.
			assert.match(await shFails(vm, "modprobe -r bluetooth"), /in use|Resource temporarily unavailable/);
			await sh(vm, "umount /tmp/iso && modprobe -r isofs");
			mods = await modules(vm);
			assert.deepEqual([...mods.keys()].sort(), ["bluetooth", "kwbt", "libaes"], `left loaded: ${[...mods.keys()]}`);
		});
	}
});
