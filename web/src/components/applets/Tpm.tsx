// SPDX-License-Identifier: MIT
// Copyright (C) 2026 vakharwalad23
// The TPM applet (#tb-tpm, its panel #tb-tpm-panel), only while this boot
// has the TPM (config.ts tpm; tpm.ts; Settings, TPM, is the rest).
// - The item: a padlock, amber while locked (Unlock waits for a click), red
//   when failed, plain when ready, dim before it starts; under sm only while
//   it needs the user (locked, failed).
// - The panel: the state as the pill (Starting, Locked, Ready, Failed, Not
//   running), a line on what it means (#tb-tpm-detail: the error when
//   failed), why the last passkey prompt came to nothing (#tb-tpm-note), and
//   what seals it. Monitor is the kernel log (the [tpm] lines), Settings is
//   TPM. The footer: TPM settings... (#tb-tpm-open) and, while locked, Unlock
//   (#tb-tpm-unlock, the primary action), which calls vm.tpm.unlock() from
//   the click itself (tpm.ts unlockTpm()); the panel stays open, so the
//   state shows the result.
import { KW } from "../../kw.ts";
import { openSection } from "../../sysapps.ts";
import { unlockTpm, useTpm, type TpmView } from "../../tpm.ts";
import type { PopoverProps } from "../ControlCenter.tsx";
import { LockIcon } from "../icons.tsx";
import { AppletButton, AppletFacts, AppletPanel, AppletSection, ICON, type AppletItemProps, type AppletTone } from "./Applet.tsx";

const ID = "tpm";

/** The applet's state: the pill's word and tone, a one-line summary (the item's tooltip) and the panel's line. */
function summary(v: TpmView): { word: string; tone: AppletTone; line: string; detail: string } {
	switch (v.status) {
		case "starting": return { word: "Starting", tone: "pending", line: "TPM: starting", detail: "The TPM's engine is starting." };
		case "locked": return {
			word: "Locked", tone: "warn", line: "TPM: locked; Unlock opens it with your passkey",
			detail: v.slots ? "Locked: Unlock opens it with your passkey, then the guest gets /dev/tpm0." : "Locked: Unlock makes the passkey that seals it, then the guest gets /dev/tpm0.",
		};
		case "ready": return { word: "Ready", tone: "ok", line: "TPM: ready", detail: "The guest has /dev/tpm0 and /dev/tpmrm0 (tpm2-tools, systemd-cryptenroll)." };
		case "failed": return { word: "Failed", tone: "err", line: `TPM: failed${v.error ? `: ${v.error}` : ""}`, detail: `${v.note ? "Failed." : `Failed: ${v.error}.`} Reboot to try again.` };
		default: return { word: "Not running", tone: "off", line: "TPM: once the system runs", detail: "The TPM starts with the system." };
	}
}

export function TpmItem(props: AppletItemProps) {
	const v = useTpm();
	if (!KW.config.tpm) return null;
	const s = summary(v);
	return (
		<AppletButton id={ID} title={s.line} wide={s.tone !== "warn" && s.tone !== "err"} off={!v.status || v.status === "starting"} tone={s.tone} {...props}>
			<LockIcon size={ICON} />
		</AppletButton>
	);
}

export function TpmPanel(props: PopoverProps) {
	const v = useTpm();
	const s = summary(v);
	return (
		<AppletPanel id={ID} title="TPM" icon={<LockIcon size={16} />} state={s.word} tone={s.tone} monitor="log" settings="tpm" {...props}
			actions={(pick) => (
				<>
					<button id="tb-tpm-open" type="button" className="btn btn-sm my-1 pointer-coarse:h-9"
						onClick={() => pick({ id: "tb-tpm-open", label: "TPM settings", run: () => openSection("tpm") })}>TPM settings...</button>
					{v.status === "locked" && (
						<button id="tb-tpm-unlock" type="button" data-autofocus="" className="btn btn-sm btn-primary my-1 pointer-coarse:h-9" disabled={v.asking}
							title="Open the TPM with your passkey" onClick={() => unlockTpm()}>Unlock</button>
					)}
				</>
			)}>
			<AppletSection>
				<p id="tb-tpm-detail" className={`font-sans text-[12px] leading-snug ${s.tone === "err" ? "text-err" : "text-muted"}`}>{s.detail}</p>
				{v.note && <p id="tb-tpm-note" className="font-sans text-[11.5px] leading-snug text-warn">{v.note}</p>}
				<AppletFacts items={[
					["Sealed by", v.byCode ? "the recovery code (this boot)" : "a passkey"],
					v.slots && ["Opens with", [v.slots.passkeys && `${v.slots.passkeys} passkey${v.slots.passkeys > 1 ? "s" : ""}`, v.slots.recovery && "recovery code"].filter(Boolean).join(", ") || "none"],
				]} />
			</AppletSection>
		</AppletPanel>
	);
}
