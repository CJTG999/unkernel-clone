#!/usr/bin/env node
// SPDX-License-Identifier: MIT
// Copyright (C) 2026 vakharwalad23
// kwtpm with the real tools: boots Alpine (vendor/build/distro/alpine.erofs)
// with the host's network and a TPM (libtpms, kwtpm.wasm), installs
// tpm2-tools, and checks, through /dev/tpmrm0:
//  - tpm2_getcap properties-fixed (a TPM 2.0, revision 1.83), tpm2_getrandom,
//    also as the image's user (kwhotplug's mode for /dev/tpmrm0);
//  - tpm2_createprimary (ECC, and RSA-2048, timed), tpm2_create of a sealed
//    secret, tpm2_load, tpm2_unseal of it;
//  - measured boot (inline): tpm2_pcrread of PCRs 4, 8 and 9 against the
//    host's event log, and tpm2_createek, tpm2_createak and tpm2_quote over
//    them with a fresh nonce, checked here by verify-quote.mjs; the quote
//    must fail against a tampered event log.
// Needs the internet (apk). Prints each command's time.
//
//   node test/tpm/tools-check.mjs [--worker] [--cpus N] [--distro FILE]
import assert from "node:assert/strict";
import { createHash, randomBytes } from "node:crypto";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { createKernel, directBackend } from "../../js/node.ts";
import { verifyQuote } from "./verify-quote.mjs";

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "../..");
const arg = (name, def) => {
	const i = process.argv.indexOf(`--${name}`);
	return i >= 0 ? process.argv[i + 1] : def;
};
const worker = process.argv.includes("--worker");
const cpus = Number(arg("cpus", "1"));
const distro = arg("distro", path.join(root, "vendor/build/distro/alpine.erofs"));
const measure = !worker;

const logs = [];
const vm = await createKernel({
	distro, cpus, worker, memoryMiB: 1024,
	net: worker ? { kind: "net", backend: { kind: "direct" } } : directBackend(),
	tpm: { measure },
	log: (m) => logs.push(m),
});
const env = { TPM2TOOLS_TCTI: "device:/dev/tpmrm0" };
async function sh(cmd, check = true) {
	const t0 = performance.now();
	const r = await vm.exec("sh", ["-c", cmd], { user: "root", env });
	const ms = Math.round(performance.now() - t0);
	if (check) assert.equal(r.exitCode, 0, `${cmd}: ${r.stdout}${r.stderr}`);
	return { ...r, ms };
}
const step = (name, ms) => console.log(`ok   ${name} (${ms} ms)`);

try {
	for (let i = 0; i < 300 && (await vm.exec("ls", ["/dev/tpmrm0"])).exitCode !== 0; i++) await new Promise((r) => setTimeout(r, 100));
	assert.equal(vm.tpm.status, "ready", `the TPM: ${vm.tpm.status} ${vm.tpm.error ?? ""}`);
	step("/dev/tpm0 and /dev/tpmrm0", 0);
	let r = await sh("[ -x /etc/kw-apk-enable ] && /etc/kw-apk-enable; apk add -q tpm2-tools tpm2-tss-tcti-device");
	step("apk add tpm2-tools", r.ms);

	r = await sh("tpm2_getcap properties-fixed");
	assert.match(r.stdout, /TPM2_PT_FAMILY_INDICATOR:\s+raw: 0x322E3000\s+value: "2.0"/);
	assert.match(r.stdout, /TPM2_PT_REVISION:\s+raw: 0xB7\s+value: 1.83/);
	step("tpm2_getcap properties-fixed", r.ms);
	r = await sh("tpm2_getrandom --hex 16");
	assert.match(r.stdout, /^[0-9a-f]{32}$/);
	step("tpm2_getrandom", r.ms);
	// The image's user, not root: kwhotplug gives /dev/tpmrm0 mode 0666 when the chip registers.
	const u = await vm.exec("tpm2_getrandom", ["--hex", "8"], { env });
	assert.match(u.stdout, /^[0-9a-f]{16}$/, `as the image's user: ${u.stderr}`);
	step("tpm2_getrandom as the image's user", 0);

	r = await sh("cd /tmp && tpm2_createprimary -Q -C o -g sha256 -G ecc -c prim.ctx");
	step("tpm2_createprimary (ECC P-256)", r.ms);
	r = await sh("cd /tmp && echo 'kwtpm sealed secret' > s.txt && tpm2_create -Q -C prim.ctx -i s.txt -u s.pub -r s.priv");
	step("tpm2_create (sealed)", r.ms);
	r = await sh("cd /tmp && tpm2_load -Q -C prim.ctx -u s.pub -r s.priv -c s.ctx");
	step("tpm2_load", r.ms);
	r = await sh("cd /tmp && tpm2_unseal -c s.ctx");
	assert.equal(r.stdout, "kwtpm sealed secret\n");
	step("tpm2_unseal", r.ms);
	r = await sh("cd /tmp && tpm2_createprimary -Q -C o -G rsa2048 -c rsa.ctx");
	step("tpm2_createprimary (RSA-2048)", r.ms);

	if (measure) {
		const events = vm.tpm.eventLog();
		assert.deepEqual(events.map((e) => e.pcr), [4, 8, 9, 9]);
		r = await sh("tpm2_pcrread sha256:4,8,9");
		const replay = new Map();
		for (const e of events) replay.set(e.pcr, createHash("sha256").update(replay.get(e.pcr) ?? Buffer.alloc(32)).update(Buffer.from(e.digest, "hex")).digest());
		for (const [pcr, want] of replay) assert.match(r.stdout, new RegExp(`${pcr} : 0x${want.toString("hex").toUpperCase()}`), `PCR ${pcr}`);
		step("tpm2_pcrread matches the event log", r.ms);

		const nonce = randomBytes(16).toString("hex");
		r = await sh(`cd /tmp && tpm2_createek -Q -c ek.ctx -G ecc -u ek.pub && tpm2_createak -Q -C ek.ctx -c ak.ctx -G ecc -g sha256 -s ecdsa -u ak.pem -f pem && tpm2_quote -Q -c ak.ctx -l sha256:4,8,9 -q ${nonce} -m q.msg -s q.sig -g sha256`);
		step("tpm2_createek, tpm2_createak, tpm2_quote", r.ms);
		const file = async (f) => Buffer.from((await sh(`base64 -w0 /tmp/${f}`)).stdout, "base64");
		const quote = { ak: await file("ak.pem"), msg: new Uint8Array(await file("q.msg")), sig: new Uint8Array(await file("q.sig")), nonce };
		assert.equal(verifyQuote({ ...quote, events }), null);
		step("the quote verifies against the event log (verify-quote.mjs)", 0);
		const tampered = events.map((e, i) => (i === 0 ? { ...e, digest: "00".repeat(32) } : e));
		assert.match(verifyQuote({ ...quote, events: tampered }) ?? "", /PCR digest/);
		assert.match(verifyQuote({ ...quote, nonce: "00".repeat(16), events }) ?? "", /nonce/);
		step("a tampered event log and a wrong nonce are refused", 0);
	}
	const dmesg = (await vm.exec("dmesg", [])).stdout;
	assert.doesNotMatch(dmesg, /WARNING|BUG|Oops|kwtpm: (chip|register)/, dmesg);
	console.log(`ok   tools-check ${worker ? `worker, ${cpus} CPU(s)` : "inline"}: ${vm.tpm.stats.commands} TPM commands`);
} catch (e) {
	console.error(logs.filter((l) => l.startsWith("[tpm]")).join("\n"));
	throw e;
} finally {
	vm.stop();
}
