// SPDX-License-Identifier: MIT
// Copyright (C) 2026 vakharwalad23
// The TPM engine's module Web Worker (started by tpm.ts): libtpms
// (core/tpm-engine.ts) for the module the first message brings.

import { serveTpmEngine } from "../core/tpm-engine.ts";

serveTpmEngine({
	post: (msg, transfer) => postMessage(msg, { transfer: transfer ?? [] }),
	listen: (handler) => addEventListener("message", (e: MessageEvent) => handler(e.data)),
});
