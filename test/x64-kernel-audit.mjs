// SPDX-License-Identifier: MIT
// Copyright (C) 2026 Jeremy Su
import { spawn, spawnSync } from "node:child_process";
import { mkdir, readFile, writeFile } from "node:fs/promises";
import { availableParallelism } from "node:os";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

const root = resolve(dirname(fileURLToPath(import.meta.url)), "..");
const build = resolve(process.env.KW_BUILD ?? join(root, "vendor/build"));
const guests = resolve(process.env.KWEMU_GUEST_PREFIX ?? join(root, "zig-out"));
const output = resolve(process.argv[2] ?? join(build, "x64-audit/kernel"));
// Schedule concurrently up to a total guest vCPU budget across all host CPUs
// by default; set KWEMU_KERNEL_JOBS=1 to run one VM at a time serially.
const jobs = Number(process.env.KWEMU_KERNEL_JOBS ?? availableParallelism());
if (!Number.isInteger(jobs) || jobs < 1) throw new Error("KWEMU_KERNEL_JOBS must be a positive integer");
let cases = [];
for (const program of ["kwtest", "abitest", "fault-audit", "fault-audit32", "rng-audit", "rng-audit32"]) {
  for (const width of ["32", "64"]) for (const nojit of [false, true]) {
    cases.push({ name: `${program}-up${width}${nojit ? "-nojit" : ""}`, program, cpus: 1,
      kernel: join(build, "kernel-x64", width === "32" ? "vmlinux32.wasm" : "vmlinux"),
      args: nojit ? ["--no-jit"] : [] });
  }
  for (const [cpus, nojit] of [[2, false], [2, true], [4, false]]) {
    if (program !== "kwtest" && cpus === 4) continue;
    cases.push({ name: `${program}-smp${cpus}${nojit ? "-nojit" : ""}`, program, cpus,
      kernel: join(build, "kernel-x64-smp/vmlinux32.wasm"),
      args: ["--cpus", String(cpus), ...(nojit ? ["--no-jit"] : [])] });
  }
}
for (let i = 1; i <= 5; i++) cases.push({ name: `smp-repeat-${i}`, program: "kwtest", cpus: 2,
  kernel: join(build, "kernel-x64-smp/vmlinux32.wasm"), args: ["--cpus", "2"], guestArgs: " -- smp" });

if (process.env.KWEMU_KERNEL_FILTER) cases = cases.filter((c) => c.name.includes(process.env.KWEMU_KERNEL_FILTER));
if (!cases.length) throw new Error("KWEMU_KERNEL_FILTER selected no cases");
await mkdir(output, { recursive: true });
const references = {};
const extraFiles = [];
for (const program of ["fault-audit", "fault-audit32", "rng-audit", "rng-audit32"]) {
  const elf = join(guests, "guest", program.endsWith("32") ? "i386" : "x64",
    `${program === "rng-audit32" ? "rng-audit" : program}.elf`);
  const native = spawnSync(elf, [], { encoding: "utf8", stdio: ["ignore", "pipe", "pipe"], timeout: 60000 });
  if (native.status !== 0) throw new Error(`${program} physical CPU reference failed: ${native.stdout}\n${native.stderr}`);
  references[program] = native.stdout;
  await writeFile(join(output, `${program}-native.log`), native.stdout);
  extraFiles.push(newcFile(`usr/bin/${program}`, await readFile(elf), 0o100755, extraFiles.length + 1));
}
function newcFile(name, data, mode, ino) {
  const path = Buffer.from(`${name}\0`);
  const fields = [ino, mode, 0, 0, 1, 0, data.length, 0, 0, 0, 0, path.length, 0];
  const header = Buffer.from("070701" + fields.map((n) => n.toString(16).padStart(8, "0")).join(""));
  return Buffer.concat([header, path, Buffer.alloc((4 - (header.length + path.length) % 4) % 4),
    data, Buffer.alloc((4 - data.length % 4) % 4)]);
}
const faultInitrd = join(output, "base-fault-test.cpio");
await writeFile(faultInitrd, Buffer.concat([
  await readFile(join(build, "initramfs-x64/base-test.cpio")),
  ...extraFiles,
  newcFile("TRAILER!!!", Buffer.alloc(0), 0, extraFiles.length + 1),
]));
async function check(c) {
  const args = [join(root, "js/cli.ts"), "--kernel", c.kernel, "--initrd", references[c.program] ? faultInitrd : join(build, "initramfs-x64/base-test.cpio"),
    "--distro", "none", "--timeout", "180", "--append", `console=hvc0 rdinit=/usr/bin/${c.program}${c.guestArgs ?? ""}`, ...c.args];
  const run = await new Promise((resolveRun) => {
    const child = spawn(process.execPath, args, { cwd: root, stdio: ["ignore", "pipe", "pipe"] });
    let text = "";
    child.stdout.on("data", (chunk) => { text += chunk; });
    child.stderr.on("data", (chunk) => { text += chunk; });
    child.on("error", (error) => { text += `${error}\n`; });
    const timer = setTimeout(() => child.kill("SIGKILL"), 240000);
    child.on("close", (code, signal) => { clearTimeout(timer); resolveRun({ code, signal, text }); });
  });
  await writeFile(join(output, `${c.name}.log`), run.text);
  const zero = c.program === "kwtest" ? /kwtest: 0 failure\(s\)/.test(run.text)
    : c.program.startsWith("fault-audit") ? /fault-audit: 0 failure\(s\)/.test(run.text)
    : c.program.startsWith("rng-audit") ? /rng-audit: rdrand .* ok=1/.test(run.text) && /rng-audit: rdseed .* ok=1/.test(run.text)
    : /abitest x86_64: 0x0+ failure\(s\)/.test(run.text) && /abitest32 i386: 0x0+ failure\(s\)/.test(run.text);
  const initExit = c.program !== "kwtest" && run.code === 253 && /Attempted to kill init! exitcode=0x0+(?:[^0-9a-fA-F]|$)/.test(run.text);
  const referenceMatched = !references[c.program] || run.text.replace(/\r/g, "").split("\n")
    .filter((line) => line.startsWith(c.program.startsWith("fault-audit") ? "fault-audit:" : "rng-audit:")).join("\n") + "\n" === references[c.program];
  const passed = zero && referenceMatched && !/\bFAIL\b/.test(run.text) && (run.code === 0 || initExit);
  const result = { name: c.name, exit: run.code, signal: run.signal, passed, referenceMatched, expectedInitExitPanic: initExit, hostParallelism: jobs };
  console.log(`${passed ? "ok  " : "FAIL"} ${c.name} exit=${run.code}${initExit ? " (PID 1 exited successfully)" : ""}`);
  return result;
}
const pending = cases.map((c, index) => ({ c, index, cost: Math.min(c.cpus, jobs) }));
const results = new Array(cases.length);
let used = 0;
const active = new Set();
while (pending.length || active.size) {
  let launched = false;
  for (let i = 0; i < pending.length; i++) {
    if (used + pending[i].cost <= jobs) {
      const item = pending.splice(i, 1)[0];
      used += item.cost;
      const p = check(item.c).then((res) => {
        results[item.index] = res;
      }).finally(() => {
        used -= item.cost;
        active.delete(p);
      });
      active.add(p);
      launched = true;
      i--;
    }
  }
  if (!launched) await Promise.race(active);
}
await writeFile(join(output, "summary.json"), JSON.stringify(results, null, 2) + "\n");
process.exitCode = results.every((result) => result.passed) ? 0 : 1;
