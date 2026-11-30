// SPDX-License-Identifier: MIT
// Copyright (C) 2026 vakharwalad23
// The TPM engine's worker thread on Node (started by tpm.ts): libtpms
// (core/tpm-engine.ts) for the module the first message brings.

import { parentPort } from "node:worker_threads";
import { serveTpmEngine } from "../core/tpm-engine.ts";

const port = parentPort;
if (!port) throw new Error("unkernel: the TPM engine runs only in a worker thread (tpm.ts)");
serveTpmEngine({
	post: (msg, transfer) => port.postMessage(msg, transfer ?? []),
	listen: (handler) => port.on("message", handler),
});
