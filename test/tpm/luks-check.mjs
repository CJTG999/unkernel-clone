#!/usr/bin/env node
// SPDX-License-Identifier: MIT
// Copyright (C) 2026 vakharwalad23
// A LUKS volume that the TPM unlocks, with stock systemd tools: Debian
// (vendor/build/distro/debian.erofs) on a data disk (the packages persist),
// a persistent sealed TPM (fileTpmStore with keySealer) and measured boot,
// and a raw disk image as /dev/wdc. It checks:
//  - boot 1: apt installs cryptsetup and systemd-cryptsetup with the TSS
//    libraries systemd loads; cryptsetup luksFormat the disk with a
//    passphrase; systemd-cryptenroll --tpm2-device=auto --tpm2-pcrs=4+8+9
//    binds a second key slot to the TPM and the measured kernel, command
//    line and distro; systemd-cryptsetup attach (no passphrase) opens it,
//    and a file is written on the ext4 inside;
//  - boot 2 (the same disks, TPM and boot): it attaches again with no
//    passphrase and the file is there, and a snapshot completes while the
//    mapping is open (dm-crypt's kthread parks);
//  - boot 3 (another kernel command line, so PCR 8 differs): the TPM
//    refuses to unseal and the attach fails.
// Needs the internet (apt). Prints each step's time.
//
//   node test/tpm/luks-check.mjs [--keep DIR]
import assert from "node:assert/strict";
import { mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { bundledBoot, bundledKernelUrl, createImageFromKwsparse, createKernel, directBackend, fileTpmStore, keySealer, loadKernelModule, openDisk } from "../../js/node.ts";

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "../..");
const keep = process.argv.includes("--keep") ? process.argv[process.argv.indexOf("--keep") + 1] : undefined;
const dir = keep ? (mkdirSync(keep, { recursive: true }), keep) : mkdtempSync(path.join(tmpdir(), "kw-luks-"));
const distro = path.join(root, "vendor/build/distro/debian.erofs");
const data = path.join(dir, "data.img");
const vol = path.join(dir, "vol.img");
const state = path.join(dir, "state.tpm");
const KEY = new Uint8Array(32).fill(9);
const PKGS = "cryptsetup systemd-cryptsetup libtss2-esys-3.0.2-0t64 libtss2-rc0t64 libtss2-mu-4.0.1-0t64 libtss2-tcti-device0t64 e2fsprogs";

const module = await loadKernelModule(readFileSync(fileURLToPath(bundledKernelUrl)));
await createImageFromKwsparse(data, bundledBoot(module).datadisk);
writeFileSync(vol, Buffer.alloc(64 << 20));

async function boot(append = "") {
	const vm = await createKernel({
		distro, memoryMiB: 1024, net: directBackend(),
		disks: [await openDisk(data), await openDisk(vol)],
		tpm: { store: fileTpmStore(state), sealer: keySealer(KEY), measure: true },
		...(append && { cmdline: `${bundledBoot(module).cmdline} ${append}` }),
		log: () => {},
	});
	for (let i = 0; i < 300 && (await vm.exec("ls", ["/dev/tpmrm0"])).exitCode !== 0; i++) await new Promise((r) => setTimeout(r, 100));
	return vm;
}
async function sh(vm, cmd, check = true) {
	const t0 = performance.now();
	const r = await vm.exec("sh", ["-c", cmd], { user: "root" });
	if (check) assert.equal(r.exitCode, 0, `${cmd}: ${r.stdout}${r.stderr}`);
	return { ...r, ms: Math.round(performance.now() - t0) };
}
const step = (name, ms) => console.log(`ok   ${name} (${ms} ms)`);
async function poweroff(vm) {
	await vm.exec("sh", ["-c", "sync"], { user: "root" });
	vm.write("\npoweroff\n");
	await vm.exited;
}
const ATTACH = "/usr/lib/systemd/systemd-cryptsetup attach vol /dev/wdc - tpm2-device=auto,headless=true";

try {
	let vm = await boot();
	let r = await sh(vm, `apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq ${PKGS} >/dev/null`);
	step("apt install cryptsetup systemd-cryptsetup and the TSS libraries", r.ms);
	r = await sh(vm, "echo -n correct-horse | cryptsetup luksFormat --batch-mode --pbkdf pbkdf2 --pbkdf-force-iterations 1000 /dev/wdc -");
	step("cryptsetup luksFormat /dev/wdc", r.ms);
	r = await sh(vm, "PASSWORD=correct-horse systemd-cryptenroll --tpm2-device=auto --tpm2-pcrs=4+8+9 /dev/wdc");
	step("systemd-cryptenroll --tpm2-device=auto --tpm2-pcrs=4+8+9", r.ms);
	r = await sh(vm, `${ATTACH} && mkfs.ext4 -q /dev/mapper/vol && mkdir -p /mnt/vol && mount /dev/mapper/vol /mnt/vol && echo sealed-by-the-tpm > /mnt/vol/note && umount /mnt/vol && /usr/lib/systemd/systemd-cryptsetup detach vol`);
	step("systemd-cryptsetup attach (TPM, no passphrase), mkfs, write, detach", r.ms);
	await poweroff(vm);

	vm = await boot();
	r = await sh(vm, `${ATTACH} && mkdir -p /mnt/vol && mount -o ro /dev/mapper/vol /mnt/vol && cat /mnt/vol/note`);
	assert.equal(r.stdout.trim(), "sealed-by-the-tpm");
	step("boot 2: attach with the TPM, the file is there", r.ms);
	// dm-crypt's dmcrypt_write kthread must park, or no snapshot completes while a mapping exists.
	const t0 = performance.now();
	await vm.snapshot();
	step("a snapshot with the mapping open", Math.round(performance.now() - t0));
	await sh(vm, "umount /mnt/vol && /usr/lib/systemd/systemd-cryptsetup detach vol");
	await poweroff(vm);

	vm = await boot("kw.luks-check=other");
	r = await sh(vm, ATTACH, false);
	assert.notEqual(r.exitCode, 0, "another command line (PCR 8) must not unseal");
	assert.equal((await sh(vm, "ls /dev/mapper/vol", false)).exitCode !== 0, true);
	step("boot 3, another command line: the TPM refuses, no mapping", r.ms);
	const dmesg = (await vm.exec("dmesg", [])).stdout;
	assert.doesNotMatch(dmesg, /WARNING|BUG|Oops/, dmesg);
	await poweroff(vm);
	console.log("ok   luks-check");
} finally {
	if (!keep) rmSync(dir, { recursive: true, force: true });
}
