// SPDX-License-Identifier: MIT
// Copyright (C) 2026 vakharwalad23
// The guest's TPM (the SDK's createKernel({ tpm }), js/core/tpm.ts): with
// the TPM option (config.ts, Settings > TPM) every boot gets one whose state
// is the record in IndexedDB kwtpm:main (idbTpmStore), encrypted under a key
// a passkey opens (passkeySealer: WebAuthn's PRF). Nothing here touches
// IndexedDB or WebAuthn without the option, or before Settings > TPM shows.
//  - The TPM waits locked until Unlock (Settings > TPM, the top bar's
//    #tb-tpm): WebAuthn needs the click, so unlockTpm() calls
//    vm.tpm.unlock() before any await. The first Unlock of an empty store
//    makes the passkey; a record without a recovery code then gets one
//    (generateRecoveryCode(), another slot), shown once (Settings > TPM).
//  - The sealer is fixed when the machine is made, so Unlock with the
//    recovery code (a passkey that is gone) reboots with recoverySealer() for
//    that one load.
//  - Export downloads the record as stored (encrypted). Import and Clear
//    replace or delete it under its Web Lock, which a running TPM (this
//    tab's or another's) holds: with this tab's machine up they reboot, and
//    the next load does it before its TPM opens (applyTpmPending()).
//  - A suspended session saved with the TPM resumes only once the passkey
//    opens the record again, and WebAuthn needs a click on the load that
//    restores it: the Resume card asks (resumeUnlock()); its button calls the
//    sealer's prefetch() for the snapshot's record, and the restore uses that
//    same sealer, so it needs no second gesture.
// The pending step crosses the reload in sessionStorage (this tab only),
// taken as the next boot starts. For Unlock with the recovery code that is
// the code itself: there is no other way to hand it to the next load, and it
// never goes to localStorage, the URL or a log.
import { useSyncExternalStore } from "react";
import { KW } from "./kw.ts";
import { fileStamp, saveBlob } from "./data.ts";
import { deleteIdbTpmStore, generateRecoveryCode, idbTpmStore, passkeySealer, recoverySealer, type KernelHandle, type PasskeySealer, type TpmOption, type TpmSealer, type TpmSlot, type TpmStatus } from "./sdk.ts";
import { isStopped, isUp, ui$ } from "./store.ts";
import { openSection } from "./sysapps.ts";

/** The record's name: IndexedDB kwtpm:main, Web Lock kwtpm:main. */
const STORE = "main";
/** sessionStorage: what the next load does before its TPM opens (see the top). */
const PENDING_KEY = "kw-tpm-pending";
type Pending = { op: "clear" } | { op: "import"; record: string } | { op: "recovery"; code: string };

export interface TpmView {
	/** This machine's TPM, or null while there is none (the option off, before the boot, the machine stopped). */
	status: TpmStatus | null;
	/** Why it failed (status "failed"). */
	error: string | null;
	/** A passkey prompt is open (Unlock, Add a passkey). */
	asking: boolean;
	/** Why the last prompt came to nothing (closed, no PRF), or null. */
	note: string | null;
	/** The recovery code just made: shown until the user has stored it. */
	recovery: string | null;
	/** The stored record's ways in (its slots), or null without a record (or before it was read). */
	slots: { passkeys: number; recovery: boolean } | null;
	/** This load opens the TPM with a recovery code instead of a passkey. */
	byCode: boolean;
	/** The suspended session waits for the passkey (the Resume card), or null. */
	resume: { asking: boolean; note: string | null } | null;
}

let view: TpmView = { status: null, error: null, asking: false, note: null, recovery: null, slots: null, byCode: false, resume: null };
const listeners = new Set<() => void>();
function set(patch: Partial<TpmView>): void {
	view = { ...view, ...patch };
	for (const l of listeners) l();
}

/** The TPM's state, for Settings > TPM, the applet and the Resume card. */
export function useTpm(): TpmView {
	return useSyncExternalStore((l) => {
		listeners.add(l);
		return () => listeners.delete(l);
	}, () => view);
}

let vm: KernelHandle | undefined;
let passkey: PasskeySealer | undefined;
/** One passkey sealer for the page's life: the Resume card's prefetch() is for the restore that follows. */
const sealer = (): PasskeySealer => (passkey ??= passkeySealer());
/** This load's recovery-code sealer (pending "recovery"), or null. */
let codeSealer: TpmSealer | null = null;

const msg = (e: unknown): string => (e as Error)?.message ?? String(e);

/** What core/tpm.ts writes into the store (JSON): the parts read here. */
interface RecordInfo { uid: string; gen: number; slots: TpmSlot[] }

/** The stored record's uid, generation and slots, or null without one; a record that does not parse has no slots. */
async function readRecord(): Promise<RecordInfo | null> {
	// Opening the store would make its (empty) database: not for a browser that never had the TPM.
	if (!(await indexedDB.databases()).some((d) => d.name === `kwtpm:${STORE}`)) return null;
	const bytes = await idbTpmStore(STORE).load();
	if (!bytes) return null;
	try {
		const r = JSON.parse(new TextDecoder().decode(bytes)) as Partial<RecordInfo>;
		return { uid: String(r.uid), gen: Number(r.gen), slots: Array.isArray(r.slots) ? r.slots : [] };
	} catch {
		return { uid: "", gen: -1, slots: [] };
	}
}

function showSlots(r: RecordInfo | null): void {
	set({ slots: r && { passkeys: r.slots.filter((s) => s.kind === "passkey").length, recovery: r.slots.some((s) => s.kind === "recovery") } });
}

/** Read the record's slots again (Settings > TPM when it shows, and after a change). */
export function refreshTpmSlots(): Promise<RecordInfo | null> {
	return readRecord().then((r) => { showSlots(r); return r; }, () => null);
}

/** Why a passkey prompt came to nothing, in words to act on. */
const NO_PRF = "This passkey cannot seal the TPM: its authenticator has no PRF extension (some password managers and older security keys lack it). " +
	"Reboot and try another, such as iCloud Keychain, Google Password Manager or a recent security key. A TPM sealed by a recovery code alone is not available yet.";
function promptNote(e: unknown): string {
	const name = (e as Error)?.name;
	if (name === "NotAllowedError") return "The passkey prompt was closed or timed out: try again.";
	if (name === "NotSupportedError") return NO_PRF;
	return msg(e);
}

/** The tpm option for createKernel() (boot.ts): the record, opened by a passkey (Unlock) or this load's recovery code; false without the TPM. */
export function tpmOption(): TpmOption | false {
	if (!KW.config.tpm) return false;
	return { store: idbTpmStore(STORE), sealer: codeSealer ?? sealer() };
}

/** This tab's TPM holds the record now, or will once its machine is up (booting or running, not stopped). */
const tpmUp = (): boolean => KW.config.tpm && !isStopped(ui$().get());

/** Leave `p` for the next load and reboot; false where sessionStorage refuses (said in a toast). */
function rebootWith(p: Pending): boolean {
	try {
		sessionStorage.setItem(PENDING_KEY, JSON.stringify(p));
	} catch {
		KW.ui!.toast("This browser refuses sessionStorage, which the reboot needs: turn the TPM off, reboot, then try again", { ms: 6000 });
		return false;
	}
	KW.ui!.reboot();
	return true;
}

/** Run `job` holding the record's Web Lock (refused while a TPM, this tab's or another's, has it open). */
async function withStoreLock(job: () => Promise<void>): Promise<void> {
	const release = await idbTpmStore(STORE).lock!();
	try {
		await job();
	} finally {
		release();
	}
}

/**
 * At the start of the boot (boot.ts), before the TPM opens: what the last
 * load left to do (rebootWith()): delete or replace the record, or open it
 * with a recovery code this load.
 */
export async function applyTpmPending(): Promise<void> {
	let p: Pending | null;
	try {
		p = JSON.parse(sessionStorage.getItem(PENDING_KEY) ?? "null") as Pending | null;
		sessionStorage.removeItem(PENDING_KEY);
	} catch {
		return;
	}
	if (!p) return;
	if (p.op === "recovery") {
		try {
			codeSealer = recoverySealer(p.code);
			set({ byCode: true });
		} catch { /* checked before the reboot */ }
		return;
	}
	const done = p.op === "clear" ? "cleared" : "imported";
	try {
		if (p.op === "clear") await withStoreLock(() => deleteIdbTpmStore(STORE));
		else {
			const bytes = new TextEncoder().encode(p.record);
			await withStoreLock(() => idbTpmStore(STORE).save(bytes));
		}
		KW.ui!.toast(`TPM ${done}`);
	} catch (e) {
		KW.ui!.toast(`TPM not ${done}: ${msg(e)}`, { ms: 6000 });
	}
}

/** The machine runs (boot.ts): the TPM's status follows vm.tpm. */
export function attachTpm(machine: KernelHandle): void {
	const t = machine.tpm;
	if (!t) return;
	vm = machine;
	const show = () => {
		set({ status: t.status, error: t.error ?? null });
		if (t.status === "ready") void refreshTpmSlots();
	};
	t.onChange(show);
	show();
	void refreshTpmSlots();
	void machine.exited.then(() => {
		if (vm !== machine) return;
		vm = undefined;
		set({ status: null, asking: false });
	});
}

/**
 * Unlock (from a click: WebAuthn needs it, so vm.tpm.unlock() comes before
 * any await). A record without a recovery code (the first Unlock made it)
 * then gets one.
 */
export function unlockTpm(): void {
	const t = vm?.tpm;
	if (!t || t.status !== "locked" || view.asking) return;
	const p = t.unlock();
	set({ asking: true, note: null });
	p.then(async () => {
		set({ asking: false });
		const r = await refreshTpmSlots();
		if (r && !r.slots.some((s) => s.kind === "recovery")) await newRecoveryCode();
	}, (e: unknown) => set({ asking: false, note: promptNote(e) }));
}

/** A new recovery code as a way in (it replaces an earlier one), shown once in Settings > TPM. */
export async function newRecoveryCode(): Promise<void> {
	const t = vm?.tpm;
	if (!t || t.status !== "ready") return;
	const code = generateRecoveryCode();
	try {
		await t.addSlot(recoverySealer(code));
	} catch (e) {
		KW.ui!.toast(`No recovery code was made: ${msg(e)}`, { ms: 6000 });
		return;
	}
	set({ recovery: code });
	void refreshTpmSlots();
	openSection("tpm");
}

/** The recovery code is stored: it is not shown again. */
export const dismissRecovery = (): void => set({ recovery: null });

/** Add a passkey (from a click: its create() starts before any await). */
export function addPasskey(): void {
	const t = vm?.tpm;
	if (!t || t.status !== "ready" || view.asking) return;
	const p = t.addSlot(passkeySealer());
	set({ asking: true, note: null });
	p.then(() => {
		set({ asking: false });
		void refreshTpmSlots();
		KW.ui!.toast("Passkey added: any of them unlocks the TPM");
	}, (e: unknown) => set({ asking: false, note: promptNote(e) }));
}

/** Unlock with a recovery code: a reboot whose TPM opens with it (see the top). Throws on a malformed code. */
export async function unlockWithCode(code: string): Promise<void> {
	recoverySealer(code);
	if (isUp(ui$().get()) && !await KW.ui!.ask({ title: "unlock with recovery code", msg: "The system reboots, and the TPM opens with this code for that boot. The running system's unsaved state is lost.", ok: "Reboot" })) return;
	rebootWith({ op: "recovery", code });
}

/** Download the record as stored (encrypted) as kwtpm-<date>.json. */
export async function exportTpm(): Promise<void> {
	let bytes: Uint8Array | null;
	try {
		bytes = await (vm?.tpm ? vm.tpm.export() : idbTpmStore(STORE).load());
	} catch (e) {
		KW.ui!.toast(`TPM not exported: ${msg(e)}`, { ms: 6000 });
		return;
	}
	if (!bytes) { KW.ui!.toast("There is no TPM to export yet: the first Unlock makes it"); return; }
	const name = `kwtpm-${fileStamp()}.json`;
	saveBlob(new Blob([bytes as Uint8Array<ArrayBuffer>], { type: "application/json" }), name);
	KW.ui!.toast(`Saved ${name}: it opens only with this TPM's passkeys or recovery code`);
}

/** Import: without a file, asks first (true: go on and pick it); with one, checks it and replaces the record. */
export async function importTpm(file?: File): Promise<boolean> {
	if (!file) {
		return KW.ui!.ask({ title: "import TPM", danger: true, ok: "Choose file...",
			msg: `Replace this browser's TPM with an exported kwtpm .json file? The TPM here now is lost, with what is sealed only to it (export it first). The file's TPM opens with its own passkeys or recovery code.${tpmUp() ? " The system reboots." : ""}` });
	}
	const text = await file.text();
	try {
		const r = JSON.parse(text) as { v?: unknown; uid?: unknown; slots?: unknown };
		if (r.v !== 1 || typeof r.uid !== "string" || !Array.isArray(r.slots)) throw new Error();
	} catch {
		KW.ui!.toast(`${file.name} is not an exported TPM (kwtpm-*.json)`, { ms: 6000 });
		return false;
	}
	if (tpmUp()) return rebootWith({ op: "import", record: text });
	try {
		const bytes = new TextEncoder().encode(text);
		await withStoreLock(() => idbTpmStore(STORE).save(bytes));
	} catch (e) {
		KW.ui!.toast(`TPM not imported: ${msg(e)}`, { ms: 6000 });
		return false;
	}
	set({ recovery: null });
	void refreshTpmSlots();
	KW.ui!.toast(`Imported ${file.name}: the next boot with the TPM opens it`);
	return true;
}

/** Clear: delete the record after a question that says what is lost; with this tab's TPM up, by a reboot. */
export async function clearTpm(): Promise<void> {
	const up = tpmUp();
	if (!await KW.ui!.ask({ title: "clear TPM", danger: true, required: true, ok: "Clear TPM",
		msg: "Delete this browser's TPM for good? Whatever is sealed to it is lost with it: LUKS volumes that unlock with it (systemd-cryptenroll --tpm2-device) " +
			"unless they have another way in, such as a passphrase, and every key made in it or sealed to it. An exported copy brings it back. " +
			`Its passkeys stay in your password manager; delete them there.${up ? " The system reboots." : ""}` })) return;
	if (up) { rebootWith({ op: "clear" }); return; }
	try {
		await withStoreLock(() => deleteIdbTpmStore(STORE));
	} catch (e) {
		KW.ui!.toast(`TPM not cleared: ${msg(e)}`, { ms: 6000 });
		return;
	}
	set({ slots: null, recovery: null });
	KW.ui!.toast("TPM cleared");
}

/**
 * Why a session saved with the TPM's record `saved` (SessionMeta.tpm) can
 * never resume, or null: the record was cleared, replaced or written since
 * (a restore needs the generation it was saved at, as a disk's).
 */
export async function tpmSessionMismatch(saved: { uid: string; gen: number }): Promise<string | null> {
	let r: RecordInfo | null;
	try {
		r = await readRecord();
	} catch {
		return null; // not known here: the restore checks it again
	}
	if (!r) return "its TPM was cleared since (Settings, TPM)";
	if (r.uid !== saved.uid) return "its TPM was replaced since (Settings, TPM: Import or Clear)";
	if (r.gen !== saved.gen) return "its TPM was written since (a later boot used it)";
	return null;
}

let resumeWait: { uid: string; ids: string[]; resolve: (go: boolean) => void } | null = null;

/**
 * A suspended session saved with the TPM's record `uid`, before its restore
 * (boot.ts): the Resume card asks for the passkey. True once its click has
 * the sealer's prefetch() done, false for Boot fresh; at once with this
 * load's recovery code, which needs no gesture.
 */
export function resumeUnlock(uid: string): Promise<boolean> {
	if (codeSealer) return Promise.resolve(true);
	return new Promise((resolve) => {
		const w = { uid, ids: [] as string[], resolve };
		resumeWait = w;
		// The prompt offers only this record's passkeys (read before the click: it must not wait).
		void readRecord().then((r) => { w.ids = r?.slots.flatMap((s) => (s.kind === "passkey" && s.id ? [s.id] : [])) ?? []; }, () => {});
		set({ resume: { asking: false, note: null } });
	});
}

/** The Resume card's Unlock and resume (from its click: the prompt starts before any await). */
export function resumeWithPasskey(): void {
	const w = resumeWait;
	if (!w || view.resume?.asking) return;
	const p = sealer().prefetch(w.uid, w.ids);
	set({ resume: { asking: true, note: null } });
	p.then(() => {
		resumeWait = null;
		set({ resume: null });
		w.resolve(true);
	}, (e: unknown) => set({ resume: { asking: false, note: promptNote(e) } }));
}

/** The Resume card's Boot fresh: the session is not resumed. */
export function resumeFresh(): void {
	const w = resumeWait;
	resumeWait = null;
	set({ resume: null });
	w?.resolve(false);
}
