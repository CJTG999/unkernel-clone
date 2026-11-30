#!/usr/bin/env node
// SPDX-License-Identifier: MIT
// Copyright (C) 2026 vakharwalad23
// The page's TPM (Settings > TPM, the #tb-tpm applet; web/src/tpm.ts) in
// headless Chromium, with a virtual passkey (DevTools' WebAuthn domain: a
// platform authenticator with user verification and the PRF extension):
//   1  ?tpm=1: the TPM waits locked, and the guest has no /dev/tpmrm0 yet
//   2  the applet's Unlock (a click): the passkey is made, the TPM is ready,
//      the guest's /dev/tpmrm0 answers a TPM2_GetRandom as the image's user,
//      and the record in IndexedDB kwtpm:main is encrypted (no plain state)
//      with a passkey and a recovery-code slot
//   3  a reload: locked again; Unlock opens the same record with the passkey
//   4  Suspend, then a reload: the Resume card's "Unlock and resume" (one
//      click) restores the machine with its TPM, which answers again
//   5  ?tpm=0: no TPM, no applet
// Exit 0 when every check passed, 1 on a failure, 2 when it could not run.
//
//   node test/tpm/page-check.mjs [--port N] [--chrome BIN] [--inline] [--timeout S]
//
// Chromium as web/test/lib.mjs finds it, or CHROME= (on arm64 Linux, Playwright's
// chromium_headless_shell-*/chrome-linux/headless_shell). The page is on
// localhost: an IP address is not a valid WebAuthn relying party.
import { spawn } from "node:child_process";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { findChrome, sleep, startServer } from "../../web/test/lib.mjs";

const args = process.argv.slice(2);
const opt = (n, d) => (args.includes(n) ? args[args.indexOf(n) + 1] : d);
const port = Number(opt("--port", "8093"));
const timeout = Number(opt("--timeout", "900")) * 1000;
const inline = args.includes("--inline");
const chromeBin = opt("--chrome", process.env.CHROME || findChrome());
const t0 = performance.now();
const say = (s) => console.log(`[${((performance.now() - t0) / 1000).toFixed(1)}] ${s}`);
let fails = 0;
const report = (name, ok, detail = "") => {
	console.log(`${ok ? "PASS" : "FAIL"} ${name}  ${detail}`);
	if (!ok) fails++;
};

const base = `http://localhost:${port}`;
const server = await startServer({ port, host: "127.0.0.1", dev: true }).catch((e) => {
	console.error(`the dev server did not start: ${e.message}`);
	process.exit(2);
});
const profile = mkdtempSync(join(tmpdir(), "kw-tpmpage-"));
const dport = 30000 + Math.floor(Math.random() * 20000);
const chrome = spawn(chromeBin, ["--headless=new", "--no-sandbox", "--hide-scrollbars", `--remote-debugging-port=${dport}`, `--user-data-dir=${profile}`, "about:blank"], { stdio: "ignore" });
const cleanup = async () => {
	chrome.kill("SIGKILL");
	await server.kill();
	rmSync(profile, { recursive: true, force: true });
};
const watchdog = setTimeout(async () => {
	console.error(`no result within ${timeout / 1000} s`);
	await cleanup();
	process.exit(2);
}, timeout);

try {
	let target;
	for (let i = 0; i < 100 && !target; i++) {
		await sleep(100);
		try { target = (await (await fetch(`http://127.0.0.1:${dport}/json/list`)).json()).find((t) => t.type === "page"); } catch {}
	}
	if (!target) throw new Error(`${chromeBin} did not start`);
	const ws = new WebSocket(target.webSocketDebuggerUrl);
	await new Promise((r, j) => { ws.onopen = r; ws.onerror = j; });
	let id = 0;
	const pending = new Map();
	ws.onmessage = (m) => {
		const msg = JSON.parse(m.data);
		if (msg.id && pending.has(msg.id)) { pending.get(msg.id)(msg); pending.delete(msg.id); }
		if (msg.method === "Runtime.consoleAPICalled") {
			const line = msg.params.args.map((a) => a.value ?? a.description).join(" ");
			if (/\[tpm\]/.test(line)) say(`page: ${line}`);
		}
	};
	const send = (method, params = {}) => new Promise((r) => {
		pending.set(++id, r);
		ws.send(JSON.stringify({ id, method, params }));
	});
	// userGesture: the click counts as the user's, which WebAuthn needs.
	const evaluate = async (expression, userGesture = false) => {
		const r = await send("Runtime.evaluate", { expression, returnByValue: true, awaitPromise: true, userGesture });
		if (r.error) throw new Error(r.error.message);
		if (r.result?.exceptionDetails) throw new Error(r.result.exceptionDetails.exception?.description ?? r.result.exceptionDetails.text);
		return r.result?.result?.value;
	};
	const until = async (expr, ms = 60000) => {
		for (const end = Date.now() + ms; Date.now() < end; await sleep(200)) if (await evaluate(expr).catch(() => false)) return true;
		return false;
	};
	await send("Runtime.enable");
	await send("WebAuthn.enable", { enableUI: false });
	const auth = await send("WebAuthn.addVirtualAuthenticator", {
		options: { protocol: "ctap2", ctap2Version: "ctap2_1", transport: "internal", hasResidentKey: true, hasUserVerification: true, isUserVerified: true, hasPrf: true, automaticPresenceSimulation: true },
	});
	if (!auth.result?.authenticatorId) throw new Error(`no virtual authenticator: ${JSON.stringify(auth.error ?? auth)}`);

	const page = (q) => `${base}/?${q}&data=0&mem=1024&autosuspend=0&askleave=0&autohide=0${inline ? "&worker=0" : ""}`;
	const open = async (url) => {
		say(`open ${url}`);
		await send("Page.navigate", { url });
		await sleep(500);
		if (!(await until("typeof globalThis.KW?.ready === 'function'", 120000))) throw new Error("the page did not load");
	};
	const booted = () => evaluate("KW.ready().then(() => 1)");
	const status = () => evaluate("KW.vm?.tpm?.status ?? null");
	// TPM2_GetRandom(8) on /dev/tpmrm0 in the guest, as the image's user: the response's code and length.
	const getRandom = () => evaluate(`KW.vm.exec("sh", ["-c", "for i in $(seq 100); do [ -c /dev/tpmrm0 ] && break; sleep 0.1; done; exec 3<>/dev/tpmrm0 && printf '\\\\200\\\\001\\\\000\\\\000\\\\000\\\\014\\\\000\\\\000\\\\001\\\\173\\\\000\\\\010' >&3 && dd bs=4096 count=1 <&3 2>/dev/null | od -An -tx1 | tr -d ' \\\\n'"]).then((r) => r.stdout)`);
	const unlockClick = async () => {
		await evaluate("document.querySelector('#tb-tpm button, #tb-tpm').click()", true);
		await until("!!document.querySelector('#tb-tpm-unlock')", 10000);
		await evaluate("document.querySelector('#tb-tpm-unlock').click()", true);
	};
	const record = () => evaluate(`new Promise((ok, no) => { const r = indexedDB.open("kwtpm:main"); r.onsuccess = () => { const g = r.result.transaction("record").objectStore("record").get("r"); g.onsuccess = () => { ok(new TextDecoder().decode(g.result)); r.result.close(); }; g.onerror = no; }; r.onerror = no; })`);

	// 1
	await open(page("tpm=1"));
	await booted();
	await until("KW.vm?.tpm?.status === 'locked'", 30000);
	const dev1 = await evaluate(`KW.vm.exec("ls", ["/dev/tpmrm0"]).then((r) => r.exitCode)`);
	report("1 locked at boot, no /dev/tpmrm0 yet", (await status()) === "locked" && dev1 !== 0 && (await evaluate("!!document.querySelector('#tb-tpm')")), `status ${await status()}`);

	// 2
	await unlockClick();
	const ready2 = await until("KW.vm.tpm.status === 'ready'", 60000);
	const rsp2 = ready2 ? await getRandom() : "";
	await until("!!document.querySelector('#tpm-recovery-code') || true", 1000);
	let rec = {};
	try { rec = JSON.parse(await record()); } catch {}
	const kinds = (rec.slots ?? []).map((s) => s.kind).sort().join(",");
	report("2 Unlock makes the passkey; the guest's TPM answers; the record is sealed", ready2 && /^800100000014000000000008[0-9a-f]{16}$/.test(rsp2) && !rec.plain && !!rec.data && kinds === "passkey,recovery",
		`status ${await status()}; GetRandom ${rsp2}; slots ${kinds}`);
	const uid = rec.uid;

	// 3
	await open(page("tpm=1"));
	await booted();
	await until("KW.vm?.tpm?.status === 'locked'", 30000);
	await unlockClick();
	const ready3 = await until("KW.vm.tpm.status === 'ready'", 60000);
	const rsp3 = ready3 ? await getRandom() : "";
	let rec3 = {};
	try { rec3 = JSON.parse(await record()); } catch {}
	report("3 a reload: the passkey opens the same record", ready3 && rec3.uid === uid && /^800100000014000000000008/.test(rsp3), `status ${await status()}; uid ${rec3.uid === uid ? "same" : "other"}`);

	// 4
	await evaluate("KW.suspend()", true);
	const suspended = await until("KW.ui?.store?.getState?.().suspended === true || !!document.querySelector('#resume')", 60000);
	await open(page("tpm=1"));
	const card = await until("!!document.querySelector('#resume') && /Unlock and resume/.test(document.querySelector('#resume').textContent)", 60000);
	if (card) await evaluate("document.querySelector('#resume').click()", true);
	const resumed = card && (await until("KW.vm?.tpm?.status === 'ready'", 120000));
	const rsp4 = resumed ? await getRandom() : "";
	report("4 suspend, reload: one click unlocks and resumes the machine with its TPM", suspended && card && resumed && /^800100000014000000000008/.test(rsp4), `card ${card}; status ${await status()}`);

	// 5
	await open(page("tpm=0"));
	await booted();
	report("5 ?tpm=0: no TPM, no applet", (await status()) === null && !(await evaluate("!!document.querySelector('#tb-tpm')")));
} catch (e) {
	console.error(e);
	fails++;
} finally {
	clearTimeout(watchdog);
	await cleanup();
}
process.exit(fails ? 1 : 0);
