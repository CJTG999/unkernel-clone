import { readFile } from "node:fs/promises";
import { spawnSync } from "node:child_process";
import { join, resolve } from "node:path";

const prefix = resolve(process.argv[2] ?? "zig-out");
const dec = new TextDecoder();

const cases = [
  { dir: "x64", guest: "hello", args: ["x", "y z"], status: 42 },
  { dir: "x64", guest: "inttest", args: [], status: 0 },
  { dir: "x64", guest: "x87test", args: [], status: 0 },
  { dir: "x64", guest: "ssetest", args: [], status: 0 },
  { dir: "x64", guest: "avxtest", args: [], status: 0 },
  { dir: "x64", guest: "cryptotest", args: [], status: 0 },
  { dir: "x64", guest: "atomictest", args: [], status: 0 },
  { dir: "x64", guest: "edgetest", args: [], status: 0 },
  { dir: "i386", guest: "hello32", args: ["a", "b c"], status: 7 },
  { dir: "i386", guest: "ia32test", args: [], status: 0 },
];

let failed = 0;

for (const name of ["kwemu.o"]) {
  const obj = await WebAssembly.compile(await readFile(join(prefix, "lib", name)));
  const bad = WebAssembly.Module.imports(obj).filter((i) => i.kind === "function" && !i.name.startsWith("kw_host_jit_"));
  if (bad.length) {
    failed++;
    console.log(`FAIL x64 ${name} imports functions: ${bad.map((i) => i.name).join(", ")}`);
  } else {
    console.log(`ok   x64 ${name} imports no functions`);
  }
}

const env = { HOME: "/", PATH: "/bin", TERM: "dumb" };

function runHost(elf, args) {
  const p = spawnSync(elf, args, { encoding: "utf8", env, timeout: 30000 });
  return { status: p.status, out: p.stdout ?? "", err: p.stderr ?? "" };
}

function runNative(elf, args) {
  const p = spawnSync(join(prefix, "bin", "kwemu-harness"), ["--stats", elf, ...args], { encoding: "utf8", timeout: 30000 });
  return { status: p.status, out: p.stdout ?? "", err: p.stderr ?? "" };
}

function runLockstep(elf, args) {
  const p = spawnSync(join(prefix, "bin", "kwemu-harness"), ["--stats", "--lockstep", "1", elf, ...args], { encoding: "utf8", timeout: 30000 });
  return { status: p.status, out: p.stdout ?? "", err: p.stderr ?? "" };
}

const wasmModule = await WebAssembly.compile(await readFile(join(prefix, "bin", "kwemu-harness.wasm")));

async function runWasm(elf, args) {
  let out = "", err = "", mem;
  const imports = {
    env: {
      host_write: (fd, ptr, len) => {
        const s = dec.decode(new Uint8Array(mem.buffer, Number(ptr), Number(len)));
        if (fd === 2) err += s; else out += s;
      },
      host_now_ns: () => Number(process.hrtime.bigint()),
    },
  };
  const inst = await WebAssembly.instantiate(wasmModule, imports);
  const ex = inst.exports;
  mem = ex.memory;
  const image = await readFile(elf);
  const argBytes = new TextEncoder().encode([elf, ...args].join("\0") + "\0");
  const total = image.length + argBytes.length;
  const ptr = Number(ex.kwh_buf(BigInt(total)));
  if (!ptr) throw new Error("image too large");
  new Uint8Array(mem.buffer, ptr, total).set(image);
  new Uint8Array(mem.buffer, ptr + image.length, argBytes.length).set(argBytes);
  const status = ex.kwh_run(BigInt(image.length), BigInt(argBytes.length), 1);
  return { status, out, err };
}

function firstDiff(a, b) {
  const x = a.split("\n"), y = b.split("\n");
  for (let i = 0; i < Math.max(x.length, y.length); i++) {
    if (x[i] !== y[i]) return `line ${i + 1}: host ${JSON.stringify(x[i])}, kwemu ${JSON.stringify(y[i])}`;
  }
  return "";
}

function stats(r) {
  const m = /instret=(\d+).*MIPS=([\d.]+)/.exec(r.err);
  return m ? `${(Number(m[1]) / 1e6).toFixed(2)}M insns, ${m[2]} MIPS` : "";
}

const modes = [
  ["native", runNative],
  ["wasm64", runWasm],
  ["lockstep", runLockstep],
];

for (const c of cases) {
  const elf = join(prefix, "guest", c.dir, `${c.guest}.elf`);
  const ref = runHost(elf, c.args);
  if (ref.status !== c.status) {
    failed++;
    console.log(`FAIL x64 host ${c.guest}: status ${ref.status}, want ${c.status}\n${ref.err}`);
    continue;
  }
  for (const [mode, fn] of modes) {
    const r = await fn(elf, c.args);
    let why = "";
    if (r.status !== c.status) why = `status ${r.status}, want ${c.status}`;
    else if (r.out !== ref.out) why = `stdout differs from physical CPU (${firstDiff(ref.out, r.out)})`;
    if (why) {
      failed++;
      console.log(`FAIL x64 ${mode.padEnd(8)} ${c.guest}: ${why}\n--- stdout ---\n${r.out}--- stderr ---\n${r.err}`);
    } else {
      console.log(`ok   x64 ${mode.padEnd(8)} ${c.guest.padEnd(11)} = physical CPU (${stats(r)})`);
    }
  }
}

if (failed) {
  console.log(`${failed} x64 test(s) failed`);
  process.exit(1);
}
