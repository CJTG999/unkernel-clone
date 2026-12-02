// SPDX-License-Identifier: MIT
// Copyright (C) 2026 Pooya Parsa <pooya@pi0.io>
// tlsIntercept() (net-tls.ts) with real guests: the distroless bundle and the
// Alpine and Debian images, on the direct backend. The CA is installed at
// boot (attachGuest), the guest's own clients verify the intercepted
// connections against it, a host TLS server reached through the gateway
// shows its own certificate (passthrough), and nothing of it reaches the
// data disk. Offline; UNKERNEL_TEST_ONLINE=1 adds the package managers over
// https and a real origin answered by the host's fetch().
//
//   node --test test/net-tls-distro.test.ts
//   UNKERNEL_TEST_BASE_KERNEL=path UNKERNEL_TEST_DISTRO_DIR=dir ...   # as test/distro.test.ts
//   UNKERNEL_TEST_ONLINE=1 ...                                        # needs the internet
//
// Skips what is not built (kernel/build.sh base, kernel/build.sh distro).
import test, { after, describe } from "node:test";
import assert from "node:assert/strict";
import { copyFileSync, existsSync, mkdtempSync, readFileSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import path from "node:path";
import tls from "node:tls";
import type { AddressInfo } from "node:net";
import { fileURLToPath } from "node:url";
import { NetStack, createKernel, bundledBoot, createImageFromKwsparse, directBackend, generateTlsCa, tlsIntercept } from "../js/node.ts";

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");
const kernelFile = path.resolve(process.env.UNKERNEL_TEST_BASE_KERNEL ?? path.join(root, "vendor/build/bundle/unkernel.wasm"));
const kernelBytes = existsSync(kernelFile) ? readFileSync(kernelFile) : undefined;
const module = kernelBytes && await WebAssembly.compile(kernelBytes);
const bundled = module && bundledBoot(module);
const noKernel = !kernelBytes ? `no ${kernelFile} (kernel/build.sh base)` : !bundled?.initrd ? `${kernelFile} has no bundled base initramfs` : false;
const distroDir = path.resolve(process.env.UNKERNEL_TEST_DISTRO_DIR ?? path.join(root, "vendor/build/distro"));
const online = process.env.UNKERNEL_TEST_ONLINE === "1";
const tmp = mkdtempSync(path.join(tmpdir(), "unkernel-tls-"));
after(() => rmSync(tmp, { recursive: true, force: true }));
const EXEC = { timeout: 600_000 };

function image(name: string): string | undefined {
	const src = path.join(distroDir, `${name}.erofs`);
	if (!existsSync(src)) return undefined;
	const file = path.join(tmp, `${name}.erofs`);
	if (!existsSync(file)) copyFileSync(src, file);
	return file;
}

type Vm = Awaited<ReturnType<typeof createKernel>>;
/** A command in a login shell (/etc/profile.d runs) of the image's user, or root's. */
async function sh(vm: Vm, cmd: string, user?: string): Promise<string> {
	const r = await vm.exec("sh", ["-lc", cmd], { ...EXEC, user });
	assert.equal(r.exitCode, 0, `${cmd}: exit ${r.exitCode}\n${r.stdout}\n${r.stderr}`);
	return r.stdout.trim();
}
async function fails(vm: Vm, cmd: string): Promise<string> {
	const r = await vm.exec("sh", ["-lc", cmd], EXEC);
	assert.notEqual(r.exitCode, 0, `${cmd} should fail: ${r.stdout}`);
	return r.stdout + r.stderr;
}

/** A TLS server on the host's loopback with a certificate of its own CA (the "real" server of a passthrough). */
async function hostServer(t: { after(fn: () => unknown): void }) {
	const own = await generateTlsCa({ extractable: true, id: "host server" });
	const pkcs8 = Buffer.from(await crypto.subtle.exportKey("pkcs8", own.key)).toString("base64");
	const srv = tls.createServer({ cert: own.cert, key: `-----BEGIN PRIVATE KEY-----\n${pkcs8}\n-----END PRIVATE KEY-----\n` }, (s) => {
		s.once("data", () => s.end("HTTP/1.1 200 OK\r\nContent-Length: 12\r\nConnection: close\r\n\r\nhost server\n"));
		s.on("error", () => {});
	});
	await new Promise<void>((r) => srv.listen(0, "127.0.0.1", r));
	t.after(() => srv.close());
	return (srv.address() as AddressInfo).port;
}

for (const name of ["alpine", "debian"]) {
	const img = noKernel ? undefined : image(name);
	const skip = noKernel || (!img && `no ${path.join(distroDir, `${name}.erofs`)} (kernel/build.sh distro ${name})`);
	describe(`tlsIntercept in ${name}`, { skip, concurrency: 1 }, () => {
		const boot = async (t: { after(fn: () => unknown): void }, intercept: string[], extra: Parameters<typeof createKernel>[0] = {}) => {
			const seen: string[] = [];
			const net = tlsIntercept(directBackend(), {
				hosts: ["svc.test"],
				intercept,
				handler: (req) => {
					const u = new URL(req.url);
					if (u.hostname !== "svc.test") return undefined;
					seen.push(`${req.method} ${u.pathname} ${req.headers.get("user-agent")}`);
					return new Response(`handler: ${req.method} ${u.pathname}\n`);
				},
				log: () => {},
			});
			// A NetStack of its own for hostLoopback (10.0.2.2 is the host's 127.0.0.1); createKernel finds the backend in it.
			const vm = await createKernel({ kernel: module, distro: img!, memoryMiB: 1024, net: new NetStack({ backend: net, hostLoopback: true }), log: () => {}, ...extra });
			t.after(() => vm.stop({ reason: "test cleanup" }));
			await net.ready;
			return { vm, net, seen };
		};

		test("the CA is installed at boot: an overlay on /etc/ssl/certs with a tmpfs upper, the bundle ends with it, login shells get the env", async (t) => {
			const { vm, net } = await boot(t, []);
			assert.match(await sh(vm, "grep '^kw-ca ' /proc/mounts"), /^kw-ca \/etc\/ssl\/certs overlay .*upperdir=\/run\/kw-ca\/upper/);
			const pem = (await net.certificate()).trim();
			const bundle = await sh(vm, "cat /etc/ssl/certs/ca-certificates.crt");
			assert.ok(bundle.includes(pem), "the bundle has the CA");
			assert.ok(bundle.split("BEGIN CERTIFICATE").length > 50, "and the image's own CAs");
			assert.equal(await sh(vm, "echo $NODE_EXTRA_CA_CERTS $REQUESTS_CA_BUNDLE"), "/run/kw-ca/ca.pem /etc/ssl/certs/ca-certificates.crt");
			assert.equal(await sh(vm, "cat /run/kw-ca/ca.pem"), pem);
			// What lands in the root's upper layer (a tmpfs here, the data disk with one): only the inert profile script.
			assert.equal(await sh(vm, "find /kw/tmp/upper /run/kw-lower/kw/tmp/upper -type f 2>/dev/null | grep -E 'ssl|kw-ca' || true", "root"), "/run/kw-lower/kw/tmp/upper/etc/profile.d/kw-ca.sh");
		});

		test("the image's clients verify the intercepted name against the CA (curl or wget, openssl), and fail without it", async (t) => {
			const { vm, net, seen } = await boot(t, []);
			const port = await hostServer(t);
			void port;
			const client = name === "debian" ? "curl -fsS" : "wget -qO-";
			assert.equal(await sh(vm, `${client} https://svc.test/one`), "handler: GET /one");
			if (name === "debian") {
				assert.equal(await sh(vm, "wget -qO- https://svc.test/two"), "handler: GET /two");
				assert.match(await sh(vm, "echo | openssl s_client -connect svc.test:443 -servername svc.test -verify_return_error 2>&1 | grep -E '^issuer=|Verify return'"),
					/issuer=O ?= ?unkernel, CN ?= ?unkernel local CA [^\n]*\nVerify return code: 0 \(ok\)/);
			}
			assert.equal(net.status.intercepted >= 1, true);
			assert.ok(seen.some((s) => s.startsWith("GET /one ")), seen.join("\n"));
			// Without the overlay the system bundle is the image's: the same request fails verification.
			await sh(vm, "umount /etc/ssl/certs", "root");
			const out = await fails(vm, `${client} https://svc.test/three`);
			assert.match(out, /certificate|verify|SSL|reset/i);
		});

		test("passthrough: a name not chosen reaches the host's own TLS server with its own certificate", async (t) => {
			const port = await hostServer(t);
			const { vm, net } = await boot(t, ["chosen.example"], {});
			// 10.0.2.2 is the host's loopback (hostLoopback): an address, no SNI match, so it passes through untouched.
			const opts = name === "debian" ? "-k -fsS" : "--no-check-certificate -qO-";
			const cmd = name === "debian" ? `curl ${opts} https://10.0.2.2:${port}/` : `wget ${opts} https://10.0.2.2:${port}/`;
			assert.equal(await sh(vm, cmd), "host server");
			assert.equal(net.status.intercepted, 0);
			if (name === "debian") {
				assert.match(await sh(vm, `echo | openssl s_client -connect 10.0.2.2:${port} -servername unchosen.example 2>/dev/null | grep '^issuer='`), /CN ?= ?unkernel local CA host server/);
			}
		});

		test("a data disk keeps no trust: after a boot with the feature, a boot without it has the image's bundle and an inert profile script", async (t) => {
			const tpl = bundled?.datadisk;
			if (!tpl) return t.skip("the bundle has no data disk template");
			const file = path.join(tmp, `${name}-data.img`);
			rmSync(file, { force: true });
			await createImageFromKwsparse(file, tpl);
			{
				const { vm } = await boot(t, [], { disks: [{ kind: "file", path: file }] });
				assert.match(await sh(vm, "tail -1 /etc/ssl/certs/ca-certificates.crt"), /^# kw-ca: end$/);
				vm.write("\npoweroff\n");
				assert.equal((await vm.exited).code, 0);
			}
			const vm = await createKernel({ kernel: module, distro: img!, memoryMiB: 1024, disks: [{ kind: "file", path: file }], net: directBackend(), log: () => {} });
			t.after(() => vm.stop({ reason: "test cleanup" }));
			assert.equal(await sh(vm, "grep -c '^kw-ca ' /proc/mounts || true"), "0");
			assert.equal(await sh(vm, "grep -c 'kw-ca' /etc/ssl/certs/ca-certificates.crt || true"), "0");
			assert.equal(await sh(vm, "echo \"[$NODE_EXTRA_CA_CERTS]\""), "[]");
			assert.equal(await sh(vm, "[ -f /etc/profile.d/kw-ca.sh ] && echo kept"), "kept");
			vm.write("\npoweroff\n");
			assert.equal((await vm.exited).code, 0);
		});

		test("online: the package manager over https through direct fetch, and a real origin", { skip: !online && "UNKERNEL_TEST_ONLINE=1 (needs the internet)" }, async (t) => {
			const mirror = name === "debian" ? "deb.debian.org" : "dl-cdn.alpinelinux.org";
			const { vm, net } = await boot(t, [mirror, "example.com"]);
			if (name === "debian") {
				await sh(vm, "sed -i 's|http://deb.debian.org|https://deb.debian.org|' /etc/apt/sources.list.d/debian.sources", "root");
				await sh(vm, "apt-get update -q >/dev/null && apt-get install -y -q --no-install-recommends hello >/dev/null && hello", "root");
				assert.equal(await sh(vm, "curl -fsS -o /dev/null -w '%{http_code}' https://example.com/"), "200");
				// Node (the kw layer's shim installs it from nodejs.org) trusts the CA through NODE_EXTRA_CA_CERTS only.
				const js = "fetch('https://svc.test/node').then((r) => r.text()).then((t) => console.log(t.trim()), (e) => console.log('ERR', e.cause?.code))";
				assert.equal((await sh(vm, `node -e "${js}" 2>/dev/null | tail -1`)), "handler: GET /node");
				assert.match(await sh(vm, `env -u NODE_EXTRA_CA_CERTS node -e "${js}" | tail -1`), /^ERR (UNABLE_TO_VERIFY_LEAF_SIGNATURE|UNABLE_TO_GET_ISSUER_CERT_LOCALLY)$/);
			} else {
				await sh(vm, "apk update -q && apk add -q curl", "root");
				assert.equal(await sh(vm, "curl -fsS -o /dev/null -w '%{http_code}' https://example.com/"), "200");
			}
			assert.ok(net.status.intercepted >= 2);
		});
	});
}
