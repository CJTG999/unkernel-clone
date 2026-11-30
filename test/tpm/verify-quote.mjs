#!/usr/bin/env node
// SPDX-License-Identifier: MIT
// Copyright (C) 2026 vakharwalad23
// A remote verifier for kwtpm's measured boot: checks a TPM2_Quote that
// tpm2_quote made in the guest against the event log the host measured
// (vm.tpm.eventLog(), the CLI's --tpm-event-log FILE).
//
//   node test/tpm/verify-quote.mjs --ak ak.pem --msg quote.msg --sig quote.sig --nonce HEX --events events.json
//
// It checks the signature over the attestation with the attestation key's
// public key (tpm2_createak -f pem; ECDSA or RSASSA, SHA-256), that the
// attestation is a quote with the verifier's nonce, and that its PCR digest
// is the one the event log replays to (each PCR from zero, extended by each
// event's digest in order). Prints "quote ok" and exits 0, or the first
// mismatch and exits 1. The key itself is trusted on first use: there is no
// manufacturer certificate for a software TPM.

import { createHash, createPublicKey, verify } from "node:crypto";
import { readFileSync } from "node:fs";

export function verifyQuote({ ak, msg, sig, nonce, events }) {
	const v = new DataView(msg.buffer, msg.byteOffset, msg.byteLength);
	let at = 0;
	const u16 = () => ((at += 2), v.getUint16(at - 2));
	const u32 = () => ((at += 4), v.getUint32(at - 4));
	const b2 = () => {
		const n = u16();
		at += n;
		return msg.subarray(at - n, at);
	};
	if (u32() !== 0xff544347) return "not a TPM attestation (magic)";
	if (u16() !== 0x8018) return "the attestation is not a quote";
	b2(); // qualifiedSigner
	const extra = Buffer.from(b2()).toString("hex");
	if (extra !== nonce.toLowerCase()) return `the quote's nonce is ${extra}, not ${nonce}`;
	at += 17 + 8; // clockInfo, firmwareVersion
	const selected = [];
	for (let banks = u32(); banks > 0; banks--) {
		const alg = u16();
		const n = msg[at++];
		const bits = msg.subarray(at, at + n);
		at += n;
		if (alg !== 0x000b) return `the quote selects PCRs of hash algorithm 0x${alg.toString(16)}; this verifier replays SHA-256`;
		for (let pcr = 0; pcr < n * 8; pcr++) if (bits[pcr >> 3] & (1 << (pcr & 7))) selected.push(pcr);
	}
	const digest = Buffer.from(b2()).toString("hex");

	const pcrs = new Map();
	for (const e of events) {
		const old = pcrs.get(e.pcr) ?? Buffer.alloc(32);
		pcrs.set(e.pcr, createHash("sha256").update(old).update(Buffer.from(e.digest, "hex")).digest());
	}
	const h = createHash("sha256");
	for (const p of selected) h.update(pcrs.get(p) ?? Buffer.alloc(32));
	const want = h.digest("hex");
	if (digest !== want) return `the quote's PCR digest ${digest} is not the event log's ${want} (PCRs ${selected.join(",")})`;

	const s = new DataView(sig.buffer, sig.byteOffset, sig.byteLength);
	const alg = s.getUint16(0);
	if (s.getUint16(2) !== 0x000b) return "the signature's hash is not SHA-256";
	const key = createPublicKey(ak);
	let ok;
	if (alg === 0x0018) { // TPM_ALG_ECDSA: r and s as TPM2B, verified in IEEE P1363 form
		const r = sig.subarray(6, 6 + s.getUint16(4));
		const sOff = 6 + r.length;
		const ss = sig.subarray(sOff + 2, sOff + 2 + s.getUint16(sOff));
		const size = Math.max(r.length, ss.length);
		const p1363 = Buffer.concat([Buffer.alloc(size - r.length), r, Buffer.alloc(size - ss.length), ss]);
		ok = verify("sha256", msg, { key, dsaEncoding: "ieee-p1363" }, p1363);
	} else if (alg === 0x0014) { // TPM_ALG_RSASSA
		ok = verify("sha256", msg, key, sig.subarray(6, 6 + s.getUint16(4)));
	} else return `unknown signature algorithm 0x${alg.toString(16)}`;
	if (!ok) return "the signature does not verify with the attestation key";
	return null;
}

if (import.meta.url === `file://${process.argv[1]}`) {
	const arg = (name) => {
		const i = process.argv.indexOf(`--${name}`);
		if (i < 0 || !process.argv[i + 1]) {
			process.stderr.write(`usage: verify-quote.mjs --ak ak.pem --msg quote.msg --sig quote.sig --nonce HEX --events events.json (missing --${name})\n`);
			process.exit(2);
		}
		return process.argv[i + 1];
	};
	const why = verifyQuote({
		ak: readFileSync(arg("ak")),
		msg: new Uint8Array(readFileSync(arg("msg"))),
		sig: new Uint8Array(readFileSync(arg("sig"))),
		nonce: arg("nonce"),
		events: JSON.parse(readFileSync(arg("events"), "utf8")),
	});
	process.stdout.write(why ? `quote bad: ${why}\n` : "quote ok\n");
	process.exit(why ? 1 : 0);
}
