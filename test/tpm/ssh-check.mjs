#!/usr/bin/env node
// SPDX-License-Identifier: MIT
// Copyright (C) 2026 vakharwalad23
// An SSH key that lives in the TPM, with stock Debian packages: Debian
// (vendor/build/distro/debian.erofs) with the host's network and a TPM.
// As the image's user, tpm2-pkcs11 (tpm2_ptool) makes a P-256 key in a
// token whose private part only the TPM can use; ssh-agent loads it
// through the PKCS#11 module (the PIN from SSH_ASKPASS), and:
//  - ssh logs in to an sshd (in the guest, on 127.0.0.1:2222) that has
//    only the TPM key's public half in authorized_keys;
//  - git signs a commit with it (gpg.format ssh, the key from the agent)
//    and git verify-commit accepts the signature.
// Needs the internet (apt). Prints each step's time.
//
//   node test/tpm/ssh-check.mjs
import assert from "node:assert/strict";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { createKernel, directBackend } from "../../js/node.ts";

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "../..");
const PKGS = "libtpm2-pkcs11-1 libtpm2-pkcs11-tools openssh-client openssh-server git";
const LIB = "$(ls /usr/lib/*/pkcs11/libtpm2_pkcs11.so | head -1)";
const ENV = "export TPM2_PKCS11_TCTI=device:/dev/tpmrm0 TPM2TOOLS_TCTI=device:/dev/tpmrm0 TPM2_PKCS11_LOG_LEVEL=0";

const vm = await createKernel({
	distro: path.join(root, "vendor/build/distro/debian.erofs"), memoryMiB: 1024, net: directBackend(), tpm: true, log: () => {},
});
async function sh(cmd, user) {
	const t0 = performance.now();
	const r = await vm.exec("sh", ["-c", `${ENV}; ${cmd}`], user ? { user } : {});
	assert.equal(r.exitCode, 0, `${cmd}: ${r.stdout}${r.stderr}`);
	return { ...r, ms: Math.round(performance.now() - t0) };
}
const step = (name, ms) => console.log(`ok   ${name} (${ms} ms)`);

try {
	for (let i = 0; i < 300 && (await vm.exec("ls", ["/dev/tpmrm0"])).exitCode !== 0; i++) await new Promise((r) => setTimeout(r, 100));
	let r = await sh(`apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq ${PKGS} >/dev/null && mkdir -p /run/sshd && /usr/sbin/sshd -p 2222`, "root");
	step("apt install tpm2-pkcs11, openssh and git; sshd on port 2222", r.ms);

	r = await sh("tpm2_ptool init >/dev/null && tpm2_ptool addtoken --pid=1 --label=ssh --userpin=1234 --sopin=5678 >/dev/null && tpm2_ptool addkey --label=ssh --userpin=1234 --algorithm=ecc256 >/dev/null");
	step("tpm2_ptool: a token and a P-256 key in the TPM", r.ms);
	r = await sh(`ssh-keygen -D ${LIB} > ~/tpm.pub && mkdir -p ~/.ssh && chmod 700 ~/.ssh && cp ~/tpm.pub ~/.ssh/authorized_keys && cat ~/tpm.pub`);
	assert.match(r.stdout, /^ecdsa-sha2-nistp256 \S+/);
	step("ssh-keygen -D: the public half from the PKCS#11 module", r.ms);

	const agent = `eval "$(ssh-agent -s)" >/dev/null && printf '#!/bin/sh\\necho 1234\\n' > ~/pin.sh && chmod +x ~/pin.sh && SSH_ASKPASS=$HOME/pin.sh SSH_ASKPASS_REQUIRE=force ssh-add -s ${LIB} </dev/null >/dev/null 2>&1`;
	r = await sh(`${agent} && ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o BatchMode=yes -o LogLevel=ERROR -p 2222 user@127.0.0.1 echo logged-in-with-the-tpm-key`);
	assert.equal(r.stdout.trim(), "logged-in-with-the-tpm-key");
	step("ssh-agent with the PKCS#11 key; ssh logs in", r.ms);

	r = await sh(`${agent} && rm -rf ~/repo && git init -q ~/repo && cd ~/repo && git config user.name tpm && git config user.email tpm@example.com && git config gpg.format ssh && git config user.signingkey "key::$(cat ~/tpm.pub)" && echo "tpm@example.com $(cat ~/tpm.pub)" > ~/allowed && git config gpg.ssh.allowedSignersFile ~/allowed && echo signed > f && git add f && git commit -q -S -m "signed by the TPM" && git verify-commit HEAD 2>&1`);
	assert.match(r.stdout, /Good "git" signature for tpm@example.com with ECDSA key/);
	step("git commit -S with the TPM key; git verify-commit accepts it", r.ms);
	const dmesg = (await vm.exec("dmesg", [])).stdout;
	assert.doesNotMatch(dmesg, /WARNING|BUG|Oops/, dmesg);
	console.log(`ok   ssh-check: ${vm.tpm.stats.commands} TPM commands`);
} finally {
	vm.stop();
}
