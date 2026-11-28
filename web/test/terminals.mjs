// SPDX-License-Identifier: MIT
// Copyright (C) 2026 Andrey Sukharev
// Browser scenarios for the terminal integration, run by headless.mjs.
import assert from "node:assert/strict";
import { PROMPT } from "./lib.mjs";

function shell(page, n, command) {
	return page.evaluate(`KW.windows.send(${n}, ${JSON.stringify(command + "\r")})`);
}

async function key(page, key, code, modifiers = 0) {
	for (const type of ["keyDown", "keyUp"]) await page.send("Input.dispatchKeyEvent", { type, key, code, modifiers });
}

// Read from the pty as a script so the shell's interactive line editor cannot consume test input.
async function openShell(page) {
	await page.evaluate(`KW.windows.open({ file: "/bin/sh", args: ["-c", "echo tty-ready; exec sh /dev/stdin"] })`);
	await page.waitFor("/^tty-ready$/m.test(KW.windows.text(1))", "second shell ready");
}

const copyCommand = (text) => `printf '\\033]52;c;${Buffer.from(text).toString("base64")}\\007'`;
const copyOffer = "document.querySelector('#toast[data-show] #toast-action')?.textContent === 'Copy'";

// Keep the test independent of the system clipboard. The page and the guest still
// use the normal OSC 52 path, including the browser's Copy button.
async function watchCopies(page) {
	await page.send("Page.addScriptToEvaluateOnNewDocument", { source: `
		window.copies = [];
		navigator.clipboard.writeText = async text => {
			if (window.refuseCopy) {
				window.refusedText = text;
				throw new DOMException('User activation required', 'NotAllowedError');
			}
			copies.push(text);
		};
		window.copyOffers = new Set();
		new MutationObserver(() => {
			if (${copyOffer}) copyOffers.add(document.querySelector('#toast span').textContent);
		}).observe(document, { subtree: true, childList: true, characterData: true, attributes: true, attributeFilter: ['data-show'] });
	` });
}

export function terminalScenarios(base) {
	const url = base + "?distro=alpine&data=0&wisp=0&gl=0&mem=256";
	async function boot(page) {
		await page.emulate({ width: 1440, height: 900, deviceScaleFactor: 1, mobile: false });
		await page.goto(url);
		await page.waitScreen(PROMPT, "Alpine shell");
	}

	return {
		async "term-find"(page) {
			await boot(page);
			await shell(page, 0, "printf 'old-%s\\n' needle needle; seq 200");
			await page.waitScreen(/^200$/m, "both matches in scrollback");
			await page.waitFor("!document.querySelector('#term .term-grid').textContent.includes('old-needle')", "matches outside the painted rows");
			await page.click("#term");
			await key(page, "F", "KeyF", 2 | 8); // Ctrl-Shift-F
			await page.waitFor("document.activeElement?.matches('.term-find input')", "find field focused");
			await page.typeText("old-needle");
			const count = "document.querySelector('.term-find-count')?.textContent";
			const first = await page.waitFor(`/^[12]\\/2$/.test(${count}) && ${count}`, "two matches");
			await key(page, "Enter", "Enter");
			await page.waitFor(`${count} === '${first === "1/2" ? "2/2" : "1/2"}'`, "next match");
			await key(page, "Enter", "Enter", 8); // Shift-Enter
			await page.waitFor(`${count} === '${first}'`, "previous match");
			await openShell(page);
			assert.equal(await page.evaluate("document.querySelector('.term-find') === null"), true, "find closed on tab switch");
		},

		async "term-resize"(page) {
			await boot(page);
			const win = "#win-terminal-1", width = `document.querySelector('${win}').offsetWidth`;
			for (const live of [false, true]) {
				if (live) await page.evaluate("document.getElementById('opt-liveresize').click()");
				const before = await page.evaluate(`({ width: ${width}, cols: term.cols })`);
				const [x, y] = await page.center(win + " .wm-edge-e");
				const mouse = (type, x, buttons) => page.send("Input.dispatchMouseEvent", { type, x, y, button: "left", buttons, clickCount: 1 });
				await mouse("mousePressed", x, 1);
				await mouse("mouseMoved", x - 96, 1);
				await page.waitFor(`${width} <= ${before.width - 80}`, "window edge moved");
				// Let ResizeObserver and the terminal's next paint see the new geometry.
				await page.evaluate("new Promise(done => requestAnimationFrame(() => requestAnimationFrame(done)))");
				if (live) await page.waitFor(`term.cols < ${before.cols}`, "grid resized during drag");
				else assert.equal(await page.evaluate("term.cols"), before.cols, "grid held until release");
				await mouse("mouseReleased", x - 96, 0);
				await page.waitFor(`term.cols < ${before.cols}`, "grid fits after release");
				const { out } = await page.run("stty size");
				assert.equal(out, await page.evaluate("term.rows + ' ' + term.cols"), "guest tty fits the grid");
			}
		},

		async "term-session"(page) {
			await boot(page);
			await openShell(page);
			await page.click("#term-tab-0");
			await shell(page, 1, 'echo "$COLORTERM/$CLAUDE_CODE_NO_FLICKER"; printf "\\007"');
			await page.waitFor("/^truecolor\\/1$/m.test(KW.windows.text(1))", "spawned program received terminal settings");
			const marked = "document.getElementById('term-tab-1').title.includes('rang its bell')";
			await page.waitFor(marked, "hidden tab marked after a bell");
			await page.click("#term-tab-1");
			await page.waitFor(`!(${marked})`, "bell cleared on selecting its tab");
		},

		async "term-copy"(page) {
			await watchCopies(page);
			await boot(page);
			await page.click("#term");
			await shell(page, 0, copyCommand("console"));
			await page.waitFor("copies.includes('console')", "focused console copied after a click");
			await openShell(page);
			await page.click("#term-tab-0");
			await shell(page, 1, copyCommand("second shell"));
			await page.waitFor(copyOffer, "background terminal offered Copy");
			assert.deepEqual(await page.evaluate("copies"), ["console"]);
			await page.click("#toast-action");
			assert.deepEqual(await page.evaluate("copies"), ["console", "second shell"]);

			await page.click("#term");
			await page.evaluate("window.refuseCopy = true");
			await shell(page, 0, copyCommand("retry"));
			await page.waitFor(copyOffer, "Copy offered after browser refusal");
			assert.equal(await page.evaluate("window.refusedText"), "retry");
			await page.evaluate("window.refuseCopy = false");
			await page.click("#toast-action");
			assert.deepEqual(await page.evaluate("copies"), ["console", "second shell", "retry"]);
		},

		async "term-resume"(page) {
			await watchCopies(page);
			await boot(page);
			await openShell(page);
			// Make the saved copy fall beyond kwtty's first 16 KiB DATA frame.
			await shell(page, 1, "printf '%18000s\\n' x");
			for (const n of [0, 1]) {
				await shell(page, n, `kept=tty${n}; ${copyCommand("old tty " + n)}; echo saved-$kept`);
				await page.waitFor(`/^saved-tty${n}$/m.test(KW.windows.text(${n}))`, "shell variable set");
				await page.waitFor(`copyOffers.size === ${n + 1}`, "copy offered before suspend");
			}
			await page.evaluate("KW.suspend()");
			await boot(page);
			await page.waitFor("KW.windows.list().some(t => t.n === 1 && t.state === 'open')", "second shell reattached");
			for (const n of [0, 1]) {
				await page.waitFor(`/^saved-tty${n}$/m.test(KW.windows.text(${n}))`, "saved screen restored");
				await shell(page, n, "echo restored-$kept");
				await page.waitFor(`/^restored-tty${n}$/m.test(KW.windows.text(${n}))`, "original shell resumed");
			}
			assert.deepEqual(await page.evaluate("copies"), [], "replayed output wrote to clipboard");
			assert.deepEqual(await page.evaluate("[...copyOffers]"), [], "replayed output offered Copy");
			await shell(page, 1, copyCommand("old tty 1"));
			await page.waitFor(copyOffer, "fresh copy offered after resume");
			await page.click("#toast-action");
			assert.deepEqual(await page.evaluate("copies"), ["old tty 1"]);
		},

		async "term-fallback"(page) {
			await page.send("Network.enable");
			await page.send("Network.setBlockedURLs", { urls: ["*ghostty-vt*.wasm*"] });
			await boot(page);
			await page.waitFor("document.querySelector('#toast[data-show]')?.textContent.includes('basic emulation')", "fallback notice");
			assert.equal((await page.run("echo $((6*7))")).out, "42");
			await openShell(page);
			await shell(page, 1, "echo shell-$((6*7))");
			await page.waitFor("/^shell-42$/m.test(KW.windows.text(1))", "second terminal works on fallback");
		},
	};
}
