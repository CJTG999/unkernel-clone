// SPDX-License-Identifier: MIT
// Copyright (C) 2026 vakharwalad23
// Settings > TPM (tpm.ts; a section of Settings.tsx): the option
// (Options.tsx TpmOptions, applied when you reboot), then, while this boot
// has the TPM, its state (#tpm-status: starting, locked, ready, failed and
// why; #tpm-note: why the last passkey prompt came to nothing) with Unlock
// (#tpm-unlock), Add a passkey (#tpm-add-passkey) and New recovery code
// (#tpm-new-recovery); the recovery code just made (#tpm-recovery: shown
// once, with Copy and what losing it means); Unlock with the recovery code
// (#tpm-code, #tpm-code-unlock: a reboot whose TPM opens with it) while it
// is locked or failed and has one; and the stored TPM: its ways in
// (#tpm-slots), Export (#tpm-export), Import (#tpm-import, #tpm-file) and
// Clear (#tpm-clear). Unlock and Add a passkey call tpm.ts from the click
// itself (WebAuthn). The stored record is read when the section shows.
import { useEffect, useRef, useState } from "react";
import { KW } from "../kw.ts";
import { useAppVisible } from "../sysapps.ts";
import { isStopped, useStore } from "../store.ts";
import { addPasskey, clearTpm, dismissRecovery, exportTpm, importTpm, newRecoveryCode, refreshTpmSlots, unlockTpm, unlockWithCode, useTpm, type TpmView } from "../tpm.ts";
import { H3, useSection } from "./AppShell.tsx";
import { TpmOptions } from "./Options.tsx";

/** The stored record's ways in, in words. */
function slotsText(s: TpmView["slots"]): string {
	if (!s) return "Nothing stored in this browser yet: the first Unlock makes the TPM and the passkey that seals it.";
	const ways = [s.passkeys ? `${s.passkeys} passkey${s.passkeys > 1 ? "s" : ""}` : "", s.recovery ? "its recovery code" : ""].filter(Boolean);
	return `Kept in this browser, encrypted; it opens with ${ways.join(" or ") || "nothing this page offers"}.`;
}

/** This boot's TPM in a line, and its colour; null where the option's note says it all. */
function statusLine(v: TpmView, on: boolean, stopped: boolean): { text: string; tone: string } | null {
	const cfg = KW.config;
	if (!cfg.tpm) {
		if (cfg.tpmBlocked) return null;
		return on ? { text: "On from the next boot: Reboot to apply.", tone: "text-warn" } : { text: "Off: the guest has no TPM.", tone: "text-faint" };
	}
	const next = on ? "" : " Off from the next boot.";
	switch (v.status) {
		case "starting": return { text: `Starting...${next}`, tone: "text-muted" };
		case "locked": return {
			text: `${v.slots ? "Locked: Unlock opens it with your passkey" : "Locked: Unlock makes the passkey that seals it"}, then the guest gets /dev/tpm0.${next}`,
			tone: "text-warn",
		};
		case "ready": return {
			text: `Ready: the guest has /dev/tpm0 and /dev/tpmrm0.${v.byCode ? " Opened with the recovery code for this boot: add a passkey for the next ones." : ""}${next}`,
			tone: "text-fg",
		};
		case "failed": return { text: `Failed${v.note ? "" : `: ${v.error}`}. Reboot to try again.${next}`, tone: "text-err" };
		default: return { text: stopped ? "Stopped with the system." : "Starts with the system.", tone: "text-faint" };
	}
}

export function TpmSettings() {
	const cfg = KW.config;
	const v = useTpm();
	const on = useStore((s) => s.options.tpm === "on");
	const stopped = useStore(isStopped);
	const section = useSection("settings");
	const visible = useAppVisible("settings");
	const shown = section === "tpm" && visible;
	useEffect(() => { if (shown) void refreshTpmSlots(); }, [shown]);
	const file = useRef<HTMLInputElement>(null);
	const [code, setCode] = useState("");
	const [codeNote, setCodeNote] = useState<string | null>(null);
	const line = statusLine(v, on, stopped);
	const ready = cfg.tpm && v.status === "ready";
	const byCode = cfg.tpm && !!v.slots?.recovery && (v.status === "locked" || v.status === "failed");
	const copy = () => {
		if (!v.recovery) return;
		navigator.clipboard.writeText(v.recovery).then(() => KW.ui!.toast("Recovery code copied"), () => KW.ui!.toast("Not copied: the browser refused; select the code and copy it"));
	};
	const replaceCode = async () => {
		if (v.slots?.recovery && !await KW.ui!.ask({ title: "new recovery code", msg: "Make a new recovery code? The one you stored stops working.", ok: "Make a new one" })) return;
		await newRecoveryCode();
	};
	const unlockByCode = () => {
		setCodeNote(null);
		unlockWithCode(code).catch((e: unknown) => setCodeNote(((e as Error)?.message ?? String(e)).replace(/^tpm: /, "")));
	};
	return (
		<>
			<TpmOptions />
			{line && <p id="tpm-status" className={`mt-4 ${line.tone}`}>{line.text}</p>}
			{cfg.tpm && v.note && <p id="tpm-note" className="mt-1 text-[11.5px] text-warn">{v.note}</p>}
			{cfg.tpm && (v.status === "locked" || ready) && (
				<div className="mt-3 flex flex-wrap gap-2">
					{v.status === "locked" && (
						<button id="tpm-unlock" type="button" className="btn btn-sm btn-primary" disabled={v.asking}
							title="Open the TPM with your passkey (the first time: make the passkey)" onClick={() => unlockTpm()}>Unlock</button>
					)}
					{ready && (
						<>
							<button id="tpm-add-passkey" type="button" className="btn btn-sm" disabled={v.asking}
								title="Another passkey that opens the TPM (a second device, a security key)" onClick={() => addPasskey()}>Add a passkey</button>
							<button id="tpm-new-recovery" type="button" className="btn btn-sm" disabled={v.asking}
								title="A new recovery code that opens the TPM without a passkey (it replaces the old one)" onClick={() => void replaceCode()}>New recovery code...</button>
						</>
					)}
				</div>
			)}
			{v.recovery && (
				<div id="tpm-recovery" className="mt-4 border-l-2 border-err pl-3">
					<p className="text-fg">Recovery code</p>
					<div className="mt-1.5 flex flex-wrap items-center gap-2">
						<code id="tpm-recovery-code" className="text-[15px] tracking-wider text-fg select-all">{v.recovery}</code>
						<button id="tpm-recovery-copy" type="button" className="btn btn-sm" onClick={copy}>Copy</button>
					</div>
					<p className="mt-1.5 text-[11.5px] text-err">
						Store it now, in a password manager or on paper: it is not shown again. It opens the TPM when no passkey can; without it and your passkeys the TPM is lost,
						with everything sealed to it (LUKS volumes, keys).
					</p>
					<button id="tpm-recovery-done" type="button" className="btn btn-sm mt-2" onClick={dismissRecovery}>I have stored it</button>
				</div>
			)}
			{byCode && (
				<>
					<H3>Unlock with the recovery code</H3>
					<p className="text-muted">When no passkey of this TPM can be used: the system reboots, and the TPM opens with the code for that boot (then add a passkey).</p>
					<div className="mt-3 flex flex-wrap items-center gap-2">
						<input id="tpm-code" type="text" autoCapitalize="characters" autoComplete="off" spellCheck={false} placeholder="ABCD-EFGH-..." value={code} aria-label="Recovery code"
							aria-describedby="tpm-code-note" onChange={(e) => setCode(e.currentTarget.value)} onKeyDown={(e) => { if (e.key === "Enter") { e.preventDefault(); unlockByCode(); } }}
							className="field h-8 min-w-0 flex-1 basis-56 px-2.5 text-[12.5px]" />
						<button id="tpm-code-unlock" type="button" className="btn btn-sm" disabled={!code.trim()} onClick={unlockByCode}>Unlock with code</button>
					</div>
					<small id="tpm-code-note" aria-live="polite" className="mt-1.5 block text-[11.5px] text-warn">{codeNote}</small>
				</>
			)}
			<H3>Stored TPM</H3>
			<p id="tpm-slots" className="text-muted">{slotsText(v.slots)}</p>
			<div className="mt-3 flex flex-wrap gap-2">
				<button id="tpm-export" type="button" className="btn btn-sm" disabled={!v.slots} title="Download the TPM as stored (encrypted) as a .json file" onClick={() => void exportTpm()}>Export</button>
				<button id="tpm-import" type="button" className="btn btn-sm" title="Replace this browser's TPM with an exported file"
					onClick={async () => { if (await importTpm() && file.current) { file.current.value = ""; file.current.click(); } }}>Import...</button>
				<button id="tpm-clear" type="button" className="btn btn-sm" disabled={!v.slots} title="Delete this browser's TPM and what is sealed to it" onClick={() => void clearTpm()}>Clear...</button>
				<input ref={file} type="file" id="tpm-file" accept=".json,application/json" hidden
					onChange={(e) => { const f = e.currentTarget.files?.[0]; if (f) void importTpm(f); }} />
			</div>
		</>
	);
}
