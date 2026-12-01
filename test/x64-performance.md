<!-- SPDX-License-Identifier: GPL-2.0-or-later -->
<!-- Copyright (C) 2026 Jeremy Su -->

# Native x86 performance investigation

The native x86 front end retains the reference executor and uses the
shared kwemu MMU, decoded block cache and Wasm JIT. Box64 is a comparison
workload running through the AArch64 front end in the same kernel.
It is never part of the native executor.

The acceptance target is the fastest correct result from Box64 0.3.4 and
0.4.3 for every comparable workload in upstream PR #100, while preserving
startup and compatibility. This target is not yet met. The original
maintainer's scripts and input files are unavailable; reconstructed
workloads cover the published categories and sizes, but cannot establish
an exact reproduction of that table. PR #111 and `test/x64-audit.md`
define the correctness baseline.

## Measurement rules

Run builds and measurements on a physical x86-64 host. Use the same Node,
guest executables, inputs, kernel configuration and runtime flags for
each comparison. Keep timings separate from statistics and CPU profiling
builds, whose counters measurably affect generic instruction execution.
Do not run builds, audits or other benchmark jobs alongside a timed run.

`x64-bench.mjs` measures the CPU harness without Linux. It checks stdout,
exit status, guest instruction count and JIT errors against physical
execution. Each sample uses a fresh Wasm instance. Round zero is retained
as warmup; at least three measured rounds rotate variant order. Optional
inspector profiles run in an additional round excluded from the median.
Statistics instrumentation observed in harness output marks the report
`timingEligible: false` and replaces timing summaries with `DIAGNOSTIC`.
Keep per-sample eligibility as well, so profile rounds cannot be mistaken
for accepted timings when reading raw JSON.
Set `"diagnostic": "REASON"` in either driver's specification for a run
with concurrent validation, a custom preload or another reason to exclude
all timings. This forces the report, and CPU harness samples, to be
ineligible while retaining every correctness check.
`variableInstructions` is only for a workload with variable diagnostic
output such as CoreMark's elapsed time; deterministic workloads must have
identical retirement counts. `compareLines` selects validated outputs
when a workload also prints elapsed time.

`x86-kernel-bench.mjs` measures full guest processes. Every configured
engine runs the same executable and input on every configured kernel.
Each of three boots records first and immediately repeated executions;
kernel and engine order rotate between boots. These labels describe this
sequence, not a claim of completely cold host or guest caches. Box64's
default cache behavior remains enabled in disposable guest RAM. Wrong
output, a signal, a timeout or a kernel panic invalidates the sample.
A configuration with any invalid sample is reported as `INVALID`;
it cannot count as a speed win. Raw stdout hashes, stderr, timing samples,
input hashes, specifications, Node/V8 versions and hardware are retained
in JSON. Binary output, including gzip, is compared byte for byte.
Every sample also retains the starting and ending JIT counters and new
host warnings. The whole boot must retain zero JIT failures for a timing
to be accepted; a failure in an earlier workload can therefore invalidate
a later correct output. Keep both counter snapshots to identify the
originating sample. Do not silently discard host compilation warnings.
For a separate diagnostic run, preload `test/kwemu-jit-capture.mjs` with
`node --import ./test/kwemu-jit-capture.mjs ...`. Set
`KWEMU_JIT_CAPTURE_DIR` to choose the output directory; its default is
`vendor/build/jit-failures`. It saves the failed synchronous Wasm module
and original error without replacing that error or changing successful
module construction. Diagnostic timings do not count for acceptance.

For per-process CPU profiles, add `"profiles": "vendor/build/app-profiles"`
to a separate application specification. The driver starts and stops the
Node inspector around each guest execution, saves its `.cpuprofile`, and
retains the file name in the sample. It records before/after kwemu words
when the kernel exposes statistics (`kernel/build.sh stats`). Such a
profiled report, or one with observed kwemu instrumentation, sets
`timingEligible` to false and prints `DIAGNOSTIC` instead of timing medians.
Output, signal and cumulative host-JIT validation remain mandatory.

For generated-module names in CPU profiles, preload
`test/kwemu-jit-names.mjs` and set `KWEMU_PROFILE_MODULES` to an empty
output directory. It saves original module bytes under their SHA256 and
appends only a custom function-name section to the instantiated module.
Profiles then identify generated functions by that original hash. The
manifest records original and named sizes. This is a diagnostic run:
set the specification's `diagnostic` reason and exclude its timings.
The preload requires the generated code's current no-function-import
contract; it does not alter instructions or supply an execution backend.

CoreMark must receive `0 0 0x66 3000`: setting `ITERATIONS` at build time
does not prevent the argument-based port from auto-calibrating when
invoked without arguments. Check both the reported iteration count and
the list/matrix/state/final CRCs. A 3000-iteration elapsed time comparison
does not claim an official CoreMark score when the minimum duration is
not reached.

## Reproduce the inputs

Use Node 24, Zig 0.16.0, the project's patched linker/Binaryen toolchain,
`dpkg-deb`, Git and Python 3. Prepare the normal base initramfs and two
kernel binaries before measuring, and retain separate original and
modified CPU harness installation prefixes. All paths below are relative
to the checkout; choose output paths in the JSON specification explicitly.

```sh
zig build install-x64 --prefix vendor/perf-after
test/x86-perf-image.py python:3.13-slim vendor/perf-python-amd64 --arch amd64
test/x86-perf-image.py python:3.13-slim vendor/perf-python-arm64 --arch arm64
test/x86-perf-image.py node:24-slim vendor/perf-node-amd64 --arch amd64
test/x86-perf-prepare.sh vendor/perf-python-arm64
python3 test/x86-perf-workloads.py vendor/build/x86-perf \
  vendor/perf-python-amd64 vendor/perf-node-amd64 \
  vendor/perf-baseline/kernel.wasm vendor/build/kernel/vmlinux32.wasm
node test/x86-kernel-bench.mjs vendor/build/x86-perf/applications.json \
  vendor/build/x86-perf/applications-results.json
```

The image downloader resolves official Docker Hub images without a
container daemon or emulator and records the selected platform manifest
in `.oci-manifest.json`. For another run of the same inputs, replace the
mutable image tag with `python@sha256:...` or `node@sha256:...` from that
record. Layer and configuration sizes and digests are verified. Extraction
does not run package hooks. Existing unrelated output roots are rejected.
The preparation script pins both Box64 Debian packages by SHA256 and
CoreMark by source revision. Application inputs are deterministic and
their actual bytes are hashed, including every regular file in the
runtime roots. The benchmark copies files into RAM and uses no persistent
guest disk. Guest `/bin/sh` in these disposable copies is an AArch64 shell
so Box64 can run its host CPU discovery command; the spawn workload
explicitly executes x86 dash.

Each chroot bind-mounts the guest's `/proc`, `/sys` and `/dev` and checks
CPU discovery before timing. A preliminary application run omitted these
mounts and produced Box64 discovery errors; its timings and failures are
rejected, including the apparent Python/Node failures in that run.

The selected platform manifests on 2026-12-01 were:

| Root | Manifest SHA256 |
| --- | --- |
| python 3.13 slim, amd64 | `e123d49d13f666b842ae2b925bf30703910481c67c89edc0a6b42e09d2b2168d` |
| python 3.13 slim, arm64 | `23b1477718ab33f0a4ce93553ba085a09ac7ea65171c7f4af028a9aca223ab5d` |
| node 24 slim, amd64 | `e0e989b967dacc279681ed81774b2ce9eeebbb0efb8e0c427573235bebf1eda1` |

The generated application specification includes CoreMark 3000, gzip -6
on 8 MiB, sha256sum on 4 MiB, numeric sort of 200,000 lines, Python integer
and mixed library workloads, Node CPU and crypto workloads, Python and
Node startup, and dash spawning 40 external `true` processes. It tests
both Box64 releases with their defaults and with `DYNAREC_CALLRET=1`.
This is an explicit set of measured settings, not an exhaustive search
of Box64's configuration space.

For a CPU-only comparison, write a specification such as:

```json
{
  "rounds": 5,
  "variants": [
    { "name": "before-decoded", "mode": "decoded", "prefix": "vendor/perf-before" },
    { "name": "before-jit", "mode": "jit", "prefix": "vendor/perf-before" },
    { "name": "after-decoded", "mode": "decoded", "prefix": "vendor/perf-after" },
    { "name": "after-jit", "mode": "jit", "prefix": "vendor/perf-after" }
  ],
  "workloads": [
    { "name": "x64-sha", "elf": "vendor/build/x86-perf/assets/bench/kbench-x64", "args": ["sha", "1"] },
    { "name": "i386-sha", "elf": "vendor/build/x86-perf/assets/bench/kbench-i386", "args": ["sha", "1"] }
  ]
}
```

```sh
node test/x64-bench.mjs vendor/build/x86-perf/harness.json \
  vendor/build/x86-perf/harness-results.json
```

Use a separate `-Dkwemu-stats=true` installation prefix and a `profiles`
directory in the specification for diagnosis. Statistics builds preserve
Wasm function names and report decoded operation and generic encoding
families as well as compiled instruction and handback counts. x86 encoding
keys combine operand-register numbers while preserving ModRM.reg for opcode
extension groups (including integer, packed-shift, BMI and x87 groups).
Register and memory forms remain distinct. These normalized per-family keys
cannot be compared directly with earlier keys that retained every ModRM.reg;
total generic counts remain comparable. The last dictionary entry counts
unclassified overflow and must be included when reporting totals.
Statistics harnesses also print `[kwemu-cross]` dispatch counts by mode
and 48-bit PC; histogram handler `step_cross` separates these attempts
from budget-tail single steps. These are dispatch attempts, including
faults, rather than a count of retired instructions. Keys use tags 4/5 in
bits 48-63 and fit exactly in the SDK's numeric words. They share the
encoding dictionary, whose overflow must still be retained.

## Measured execution paths

2026-12-01: Intel Core Ultra 7 270K Plus, 24 logical CPUs, Node 24.21.0,
Zig 0.16.0, LLVM 23.1.5, patched LLD 22.1.8 and Binaryen 133. Timing
builds use ReleaseFast and no statistics. Portable kbench uses generic
x86-64/i686, `-O2`, and disabled loop/SLP vectorization for both versions.
The table shows five rotated measured rounds, median wall milliseconds,
before and after register rotations, memory-source register ALU operations
and memory-indirect branches were added to the decoded/JIT tiers.

| Workload | Before decoded | After decoded | Before JIT | After JIT |
| --- | ---: | ---: | ---: | ---: |
| x64 mem 2 | 80.47 | 63.83 | 27.74 | 14.17 |
| x64 fib 27 | 39.13 | 38.90 | 7.99 | 8.74 |
| x64 sha 1 | 923.17 | 268.62 | 561.34 | 31.69 |
| x64 interp 5 | 1076.17 | 714.63 | 665.49 | 253.73 |
| x64 fp 1 | 233.36 | 230.95 | 217.21 | 212.33 |
| i386 mem 2 | 443.06 | 416.97 | 254.48 | 232.48 |
| i386 fib 27 | 42.40 | 41.65 | 11.25 | 11.22 |
| i386 sha 1 | 1150.42 | 423.26 | 705.89 | 167.68 |
| i386 interp 5 | 1269.47 | 882.42 | 843.04 | 394.38 |
| i386 fp 1 | 295.67 | 302.10 | 281.11 | 289.30 |

These gains do not establish the Box64 acceptance target. The short x64
fib run becomes slower and i386 FP also becomes slower; longer runs and
profiles are needed to distinguish fixed compilation costs from sustained
execution regressions. These measurements precede the scalar FP paths below.
No instruction count, output or JIT compilation validation failed in this
CPU-only table.

With byte/word register ALU and TEST operations compiled, and with the
shared-TLB canonical-address correction enabled, a second five-round
comparison on the same host gives the following JIT medians (ms). The
control includes rotations, memory-source register ALU and indirect
branches. Both variants use the same input executable in each row.

| Workload | Control | Narrow ALU + address validation |
| --- | ---: | ---: |
| CoreMark 3000 | 7413.53 | 3409.09 |
| x64 mem 2 | 13.29 | 14.58 |
| x64 fib 34 | 114.83 | 126.70 |
| x64 sha 1 | 31.57 | 31.72 |
| x64 interp 5 | 248.80 | 254.90 |
| x64 fp 1 | 219.59 | 217.37 |
| i386 mem 2 | 238.83 | 234.49 |
| i386 fib 34 | 215.24 | 228.35 |
| i386 sha 1 | 166.71 | 140.69 |
| i386 interp 5 | 403.53 | 407.56 |
| i386 fp 1 | 292.32 | 289.27 |

All outputs, retirement counts and JIT checks pass. CoreMark's count is
allowed to vary only with its timing diagnostics; the selected output
still checks 3000 iterations and its CRCs. The longer fib run confirms a
sustained regression rather than only a short-run timing concern. Added
address checks and generated-code costs need further investigation.
These regressions remain part of the optimization target.

The narrow operations preserve unrelated GPR bits, distinguish AH..BH
from REX byte registers, and compute lazy arithmetic flags at their true
operand width. Differential tests cover accumulator, register, group
immediate and sign-extended immediate encodings, both operand directions,
partial-register aliases, every condition code and carry chains. The
shared-TLB regression fails with its address hook disabled and passes with
it enabled. Full normal/atomics x86 suites retain 196 physical guest
comparisons each and now pass 53 Wasm JIT units with and without SIMD;
both AArch64 configurations retain 77 oracle comparisons and 138 passing
JIT units with one expected skip. This does not replace the outstanding
final kernel and application validation.

A statistics/profile CoreMark 3000 run retires 1,098,207,098 instructions,
including 137,676,430 generic operations and 4,709,927 reference single
steps. Its most frequent remaining generic families are byte immediate
ALU (42.51 M), byte TEST register (16.87 M), byte XOR register (13.90 M),
byte TEST immediate (13.33 M), memory immediate ALU (12.75 M), word memory
CMP (8.77 M) and accumulator byte CMP (5.89 M). V8 samples put decoding,
generic dispatch and operand access among the largest costs. Statistics
accounting itself is visible, so those samples guide source investigation
and are not used as timing claims. The portable FP case executes 3.105 M
generic operations out of 4.76 M instructions, with scalar SIMD execution
and exact FP helpers prominent in the samples. The portable interpreter
case still calls memory ALU and multiply helpers 2.5 M times.

The added rotations preserve count masking, zero-count behavior and the
reference executor's CF/OF rules without changing SZAP. Memory-source
ALU operations validate the load before changing flags or the destination.
Memory-indirect branches validate the source and target before changing
the stack. All use the existing MMU and precise fault handback paths.
The reference instruction executor remains the oracle. Shared code-store
completion and compatibility-mode CS-limit corrections also have explicit
regressions.

## Scalar floating point

Scalar SSE/AVX moves and register add/subtract/multiply/divide now have
decoded operations. Legacy arithmetic also accepts memory operands; VEX
arithmetic with a memory operand retains the reference path. Scalar loads
and stores use the shared MMU and retain alignment, segment, canonical
address, page-fault and code-store handling. Register merges and zeroing
follow the legacy/VEX distinction, including the upper half of YMM.
The initial scalar design is adapted from
[upstream PR #113](https://github.com/pithings/unkernel/pull/113).

The decoded tier uses the existing exact FP helpers, with reference
execution whenever an exception is unmasked. The Wasm JIT accepts only
default rounding, exception masks and denormal controls, non-denormal
inputs, and results safely inside the normal exponent range or provably
exact zero. All other cases return to the existing executor before
changing architectural state. NaN handling, underflow/overflow boundaries,
nondefault rounding and unmasked exceptions retain that executor's behavior.

A scalar profile found 1,797,121 decoded double add/multiply attempts with
the precision flag clear in the portable FP workload. Requiring that flag
already be set would repeatedly reject exact arithmetic. The JIT therefore
proves exactness when PE is clear, without setting PE to enable a fast path:

- Add/subtract use a TwoSum residual at the operand's actual precision;
  subtraction consistently uses the negated second operand. A zero
  residual proves exactness under the guarded conditions. See Algorithm
  3.1 and Theorem 3.4 of
  [Ogita, Rump and Oishi, Accurate Sum and Dot Product (2005)](https://ogilab.w.waseda.jp/ogita/math/doc/2005_OgRuOi.pdf).
- Double multiply removes powers of two from both significands and
  checks whether their odd product fits 53 bits. Double divide checks
  divisibility of the odd significands. These are the predicates already
  used by `src/cpu/fpu.zig`; the guarded product comparison cannot accept
  an overflowing integer product, and the remainder divisor is nonzero.
- Single multiply compares its exact double product to the single result;
  single divide compares the exact double product of result and divisor
  to the dividend. Binary32 products fit within binary64's precision and
  exponent range. A guarded zero result is handled separately.

A successful guard leaves MXCSR unchanged. Its value can consequently
be reused within a compiled block member, in a dedicated local that SIMD
scratch operations cannot overwrite. Every member entry and unknown
helper reload invalidates this cache. Disabling the helper invalidation
makes the new LDMXCSR differential regression fail. The reference
executor and its precise exception path remain unchanged.

The first scalar implementation also slowed integer decoded execution.
V8 profiles showed the central dispatch function growing from a 936-byte
native frame to 1344 bytes, with SIMD temporaries contributing to the
larger frame. Keeping vector execution in a non-inlined function recovers
decoded integer throughput. A separate scalar-only helper did not recover
it and is not used. These profiler observations guide the change; the
following uninstrumented five-round measurements establish its effect.

The control below includes narrow ALU and canonical-address validation;
the scalar candidate includes exactness proofs and vector outlining,
before the additional MXCSR control cache. All times are median ms.

| Workload | Control decoded | Scalar decoded | Control JIT | Scalar JIT |
| --- | ---: | ---: | ---: | ---: |
| x64 fib 34 | 1082.46 | 824.20 | 126.37 | 126.56 |
| x64 interp 5 | 725.50 | 646.42 | 251.00 | 261.84 |
| x64 fp 1 | 237.24 | 43.41 | 214.47 | 20.09 |
| i386 fib 34 | 1163.41 | 912.92 | 227.00 | 226.60 |
| i386 interp 5 | 881.29 | 823.70 | 419.94 | 412.27 |
| i386 fp 1 | 306.17 | 298.34 | 293.60 | 292.04 |

The x64 interpreter workload's JIT regression is retained; this candidate
does not improve every path. Portable i386 FP uses x87, so scalar SSE
compilation does not remove its main execution cost. A separate rotated
comparison of the outlined candidate and the control-cache candidate
gives x64 FP 1 JIT 19.51 to 19.46 ms and FP 8 JIT 84.26 to 82.09 ms;
i386 FP JIT changes from 276.38 to 280.82 ms. These small variations do
not establish a general gain from control caching.

A subsequent five-round comparison covers the whole portable matrix,
including the cache. The earlier x64 interpreter JIT slowdown does not
recur in this run; retain both observations rather than attributing the
difference without further evidence. The longer fib regression relative
to the earlier rotation/memory implementation remains unresolved.

| Workload | Narrow decoded | Scalar decoded | Narrow JIT | Scalar JIT |
| --- | ---: | ---: | ---: | ---: |
| x64 mem 2 | 64.28 | 63.49 | 13.74 | 13.69 |
| x64 fib 34 | 1083.96 | 818.72 | 127.01 | 126.88 |
| x64 sha 1 | 281.15 | 257.62 | 33.02 | 32.38 |
| x64 interp 5 | 734.68 | 632.67 | 250.29 | 248.82 |
| x64 fp 1 | 237.97 | 42.97 | 219.91 | 19.31 |
| x64 fp 8 | 1857.76 | 314.67 | 1666.04 | 81.76 |
| i386 mem 2 | 416.58 | 370.86 | 233.13 | 233.13 |
| i386 fib 34 | 1164.59 | 912.22 | 226.88 | 225.83 |
| i386 sha 1 | 392.99 | 375.24 | 140.68 | 140.06 |
| i386 interp 5 | 900.15 | 846.68 | 408.65 | 405.75 |
| i386 fp 1 | 303.45 | 303.70 | 293.87 | 286.90 |

A separate interleaved CoreMark 3000 JIT comparison gives 3422.19 ms
with narrow ALU, 3397.09 ms with outlined scalar arithmetic, and
3375.47 ms with the control cache. None of these measurements establishes
the application or Box64 acceptance target.

`fpscalar.c` retains its edge-value, rounding and merge matrix and adds
393,216 randomized single-operation result/MXCSR comparisons per guest
mode. Each operation resets and immediately captures MXCSR, preventing
a later inexact operation from hiding a missing precision flag. JIT
differential tests cover masked/unmasked exceptions, nondefault controls,
memory fault priority, warmed noncanonical TLB entries and helper cache
invalidation. Full normal and atomics x86 suites each pass 210 physical
comparisons and 56 JIT units in both SIMD configurations. Both AArch64
builds each pass 77 guest comparisons and 138 JIT units with one expected
skip per SIMD configuration. Kernel integration checks are tracked below.

## Memory arithmetic

Unlocked memory-destination ALU and TEST, including immediate operands,
now use decoded operations and the shared JIT memory paths at every
integer width. Register-destination memory-source arithmetic also accepts
bytes and words, including AH..BH and REX byte registers. Locked operations
retain the existing serialized reference path. The 16-byte operation
format is retained: immediate forms pack the raw disp32 and imm32 together,
then reconstruct RIP/EIP-relative addresses at execution or emission time.
SIB, address-size truncation, partial registers and FS retain their existing
address and register rules.

The JIT loads the operand and completes write protection checks before
changing flags or registers. CMP/TEST require only read access. A temporary
value destination reuses the register ALU's exact lazy flag formulas;
address-check scratch locals cannot overwrite that value. Code writes
retain the shared code-store handback and completed-store invalidation.
Differentials cover aliases, all widths, group immediates, signed
displacements, relative addressing, partial writes, memory/segment faults,
alignment, noncanonical warm translations and self-modifying code.

The stronger fault checks found an existing reference error: an ALU
read-modify-write fault in its read phase reported a read access. Physical
execution reports a write fault, including when the second page is absent.
The old kernel's fault error code was 4 instead of 6 in the added cases;
the rebuilt kernel matches the physical CPU. The correction changes only
that fault classification, retaining the address, flags, retirement and
exception-validation order. CMP/TEST and register-destination reads retain
read faults. Explicit read/write fault assertions fail before this fix and
pass afterward in both guest modes and both SIMD configurations.

The added physical fault cases also exercise simultaneous page and
alignment faults. Intel SDM volume 3A, section 6.9, permits processors to
order exceptions within one priority class differently. Their raw outcomes
are retained on stderr; the physical comparison checks a permitted fault,
the precise instruction, preserved flags and unchanged memory. Separate
tier/JIT differentials require the reference executor's exact choice and
metadata, including these coincident faults. The existing audit tests are
unchanged. See
[Intel's priority classes](https://www.intel.it/content/dam/www/public/us/en/documents/manuals/64-ia-32-architectures-software-developer-vol-3a-part-1-manual.pdf#page=194).

A statistics/inspector CoreMark 3000 run reduces generic executions from
36,095,145 before memory arithmetic to 9,466,328. Crossing instructions
still take 4,709,927 reference steps. The two largest remaining generic
families are byte SHR with an immediate count (5,255,971) and count one
(875,980). Profiler samples still expose generic dispatch and decoding.
These counts guide the next investigation; the run's timings are excluded
because application diagnostics ran concurrently. A later isolated
five-round comparison measures CoreMark at 3414.48 ms before memory
arithmetic and 1887.09 ms afterward. x64 interpreter JIT time falls from
247.16 to 110.48 ms, and i386 from 407.97 to 189.95 ms. The same comparison
retains regressions: x64 decoded fib rises from 815.40 to 834.45 ms and
i386 JIT FP from 285.95 to 291.44 ms. Full application acceptance remains
outstanding.

## Narrow register shifts and rotations

Decode and compile byte/word SHL/SAL, SHR, SAR, ROL and ROR, including
immediate, count-one and CL forms, high bytes and REX aliases. Latch CL
before an aliased destination changes. Preserve zero masked counts,
nonzero full-width rotations, partial registers and the reference's
choices for undefined flags and oversized counts. Constant shifts defer
SZAP while keeping CF/OF exact; variable shifts and rotates preserve the
incoming flags whenever required. Memory shifts and RCL/RCR still use
the existing reference path.

Keep narrow execution in a separate helper and retain the original
specialized 32/64-bit rotations. Generalizing all widths in the central
decoded dispatcher increased decoded x64 SHA from 257.97 to 278.41 ms,
with unchanged retirement, decode and cache counts. Profiles locate the
extra time in `runOps`. A separate five-round comparison after separating
the narrow helper gives the complete table below (ms). All samples pass
the physical output, retirement-count and host-JIT checks.

| Workload | Memory decoded | Narrow decoded | Memory JIT | Narrow JIT |
| --- | ---: | ---: | ---: | ---: |
| x64 mem 2 | 66.35 | 66.39 | 13.76 | 14.10 |
| x64 fib 34 | 836.30 | 834.54 | 126.54 | 126.61 |
| x64 sha 1 | 258.86 | 261.35 | 27.48 | 27.69 |
| x64 interp 5 | 473.14 | 473.42 | 112.49 | 112.96 |
| x64 fp 1 | 43.61 | 43.75 | 19.24 | 19.43 |
| x64 fp 8 | 320.22 | 319.32 | 82.51 | 82.40 |
| i386 mem 2 | 372.62 | 375.06 | 237.40 | 238.43 |
| i386 fib 34 | 936.55 | 936.86 | 225.40 | 224.93 |
| i386 sha 1 | 360.54 | 366.83 | 133.27 | 132.94 |
| i386 interp 5 | 545.93 | 546.71 | 183.53 | 186.51 |
| i386 fp 1 | 299.82 | 302.63 | 288.85 | 290.62 |

CoreMark in that batch falls from 1851.27 to 1572.50 ms. Separating the
helper recovers most of the initial decoded SHA regression, but the table
retains smaller decoded SHA, i386 FP and i386 JIT interpreter regressions.
These results do not establish the Box64 target.

Two new differentials cover all widths, aliases, count forms, edge counts,
all 16 conditions and ADC/SBB carry chains after a lazy producer. The
physical integer guest adds low/high-byte shifts and rotates for every
CL value, retaining its existing cases and defined-flag masks. Normal and
atomics x86 builds pass 210 physical comparisons and 63 JIT units per
SIMD configuration; A64 builds pass 77 comparisons and 140 JIT units with
one expected skip per SIMD configuration.

## Kernel scheduling validation

The combined candidate passes the 79-case kernel matrix (2026-12-01),
including every repeated A64/x86 SMP placement check. Two independent
issues explain the earlier placement and unobserved-preemption failures.

WF_SYNC names a waker expected to sleep, as in `wake_affine_idle()`.
The held-task scheduler selected its CPU when it had only that waker,
but the arch later rejected the hint unless the CPU was already idle.
A fast wakee can reach user return before the waker sleeps. Preserve the
synchronous property in the hint and recheck that the target remains
active, allowed and idle or has only the synchronous waker. Ordinary
hints still require an idle target, and the source must have other work.
Keep the existing movable-stack migration and affinity machinery.

An eight-handshake regression deliberately keeps the waker runnable until
the reader returned from `read()` and `getcpu()`. All readers must leave
the busy CPU with intact messages; at least one must follow a placement
hint. With identical guest binaries, the old kernel fails all three
controlled boots with zero hints followed. The correction passes three
boots each of A64/x86 on two/four CPUs: 96/96 hinted handoffs, with all
original SMP checks passing. A retry-only experiment still failed the
original A64 placement checks and is excluded from the implementation.

A separate diagnostic reproduces two A64 vregs failures in 30 executions.
Its second child runs only about 11 ms and outlives the first competitor,
so it need not be involuntarily switched. Retain all original state
comparisons and at least six million spin iterations per child. Keep the
two children runnable until each observes an increased involuntary-switch
counter while its complete state is live, with a ten-second failure bound.
The handshake passes 30 JIT and three no-JIT diagnostic executions;
preventing preemption acknowledgment fails at the bound, and deliberately
corrupting V0 fails the state comparison. No assertion is removed or
converted to a skip.

## Integer moves and immediate stores

The Python mixed-workload diagnostic exposes byte-immediate stores,
word stores, SIMD unpack and MOVQ among the hot generic families. A
representative execution retires 6,954,958,351 instructions and enters
generic handling 403,535,341 times. SIMD and immediate-store costs appear
in both the encoding counters and the inspector profile, rather than
being inferred from the workload's name.

Extend register MOV and memory loads/stores to bytes and words, including
high-byte and REX aliases. Add immediate register forms and all widths of
memory-immediate stores. Pack raw disp32 and imm32 in one 16-byte op,
resolve RIP/EIP-relative addresses at execution/emission, and sign extend
imm32 only where the architectural destination requires it. Retain the
shared MMU, alignment/segment checks, precise flags on faults and completed
code-store publication. The reference executor is unchanged.

New differentials cover partial registers, direction aliases, relative,
indexed and segmented addressing, cold/warm faults after a lazy producer,
invalid LOCK prefixes, and writes into the current or a compiled target
instruction. The physical integer guest adds register, memory and
immediate MOV matrices, checking register values, the surrounding eight
memory bytes and unchanged flags. Normal and atomics builds each pass
210 physical comparisons and 69 JIT units in both SIMD configurations.

A second six-sample Python diagnostic produces correct output with zero
host JIT failures. Its representative generic count falls to 206,826,747;
reference steps remain about 11.76 million. SIMD unpack and MOVQ remain
large visible families. The dictionary is nearly full (250/255 entries),
with about 110 million generic calls in the overflow bucket; those calls
remain unclassified. These instrumented timings are excluded from
acceptance. Isolated application and broad CPU timing comparisons after
these moves remain outstanding.

## SIMD interleaves and scalar vector moves

The mixed Python diagnostic after integer MOV still identifies about
41.78 million register PUNPCKLWD operations, 21.56 million MOVQ stores and
20.95 million MOVQ loads in one representative execution. Add decoded and
JIT support for the complete register unpack family: low/high halves of
byte, word, dword and qword elements, legacy SSE2, VEX.128 and AVX2.256.
The Wasm shuffle is applied independently within each 128-bit lane. Read
both aliased sources before replacing their destination lane; preserve the
legacy upper half and zero it for VEX.128. Memory unpack forms retain the
reference path.

Add register MOVQ and scalar MOVD/MOVQ memory transfers through the existing
four/eight-byte vector memory operations. Preserve exact access widths,
legacy/VEX upper-lane rules, compatibility-mode VEX.W behavior, flags,
MXCSR, precise faults and completed code-store publication. No floating
point operation or approximate conversion implements a bitwise move.
The reference executor is unchanged.

Differentials cover all eight unpack operations, operand aliases and
extended registers, both modes, VEX.W and lane widths, randomized full
register canaries, feature/reserved-field faults before memory access,
cold/warm protection and split-page faults after a lazy ADD, and stores
into current/cached instructions. Add the twelve qword-unpack physical
forms at the end of the existing audit table, preserving previous form
indexes and cases. The physical audit covers 3,007 forms and 72,168 operand
cases per guest mode. Normal and atomics builds each pass 210 physical
comparisons and 75 JIT units in both host SIMD configurations; the combined
kernel matrix passes 79/79. The fresh XED sweep retains 194,147
representatives with no decode/length/unclassified-illegal errors and 86
explicitly unprobed templates. All 50,688 physical VEX combinations match.
The extended A64 fuzz and isolated performance comparisons remain pending.

A six-sample statistics-only diagnostic remains correct, with no host
warnings or JIT failures. One representative execution retires
6,954,621,911 instructions and performs 58,263,020 generic operations,
against 206,826,747 after integer MOV. Normalizing operand-register keys
leaves 157/255 dictionary entries occupied and only 324 unclassified
executions, rather than about 110 million. The largest remaining visible
families are PSHUFLW (41,834,219) and PALIGNR (4,533,574). This batch runs
beside correctness fuzzing to collect exact counters; all its timings are
ineligible. These are operation counts, not measured application speedups.

## Word shuffles and byte alignment

With interleaves and MOVQ specialized, the representative mixed Python
diagnostic attributes 41,834,219 remaining generic operations to PSHUFLW
and 4,533,574 to PALIGNR. Extend register PSHUFLW/PSHUFHW and PALIGNR across
legacy, VEX.128 and VEX.256 encodings. Keep memory operands on the reference
path. Word shuffles preserve the unselected half of each 128-bit lane;
byte alignment concatenates each lane's two sources, shifts by the full
unsigned imm8 and inserts zeros above that concatenation. Every immediate
of 32 or more produces zero, including 255. Legacy upper lanes, VEX
clearing, aliases, flags and MXCSR retain their architectural behavior.

JIT emission uses constant byte-shuffle masks, with a zero source for
alignments of 16 through 31 and constant zero for larger alignments. The
decoded executor independently selects source words/bytes. Preserve the
previous PSHUFD implementation. The 16-byte decoded slot and shared
multi-ISA core are unchanged.

Differentials cover all 256 immediates, lane widths, both guest modes,
operand aliases, extended registers and ignored W bits with randomized
full-state canaries and cold/warm executions. The physical audit appends
word-shuffle controls and missing byte-alignment boundaries without
renumbering old forms: 3,175 forms and 76,200 operand cases per guest mode.
Normal and atomics builds pass 210 physical comparisons each. Their 79-unit JIT runs pass with and without host SIMD, including the
complete alias/immediate cross-product and availability regressions.
The combined kernel matrix passes 79/79, and all five programs pass the
UP/SMP stack guards with JIT on/off. The preceding vector revision also passes 20,000-seed A64 fuzz runs in
each normal/atomics and host SIMD configuration; the availability update
passes the regular full A64 suites. Final extended audit and application
acceptance remain outstanding.

After word shuffles and the availability correction, six correct
statistics-only Python mixed-workload samples record no host warnings or
JIT failures. The representative generic count falls from 58,263,020 to
11,915,168 among 6,955,978,736 retired instructions; 6,790,301,189 execute
compiled. Only 340 executions remain unclassified. LEAVE, implicit MUL/DIV
and memory VPCMPEQB are the largest remaining families. These exact counts
are collected alongside correctness tests and provide no timing comparison.

A separate CoreMark statistics diagnostic now records 648,312 generic
operations among 1,098,207,108 retired instructions; 1,083,027,090 run in
compiled code. PMULUDQ and PMADDWD account for most of the remaining
generic calls. Exact counters identify this distribution but do not show
where compiled execution spends its time. All four diagnostic samples
reject timing acceptance. An isolated measurement and profile must guide
further CoreMark changes.

## Isolated move and SIMD measurements

2026-12-01, the same Core Ultra 7 270K Plus and Node 24.21.0 toolchain,
with the measurement process pinned to CPUs 0-7. No builds, audits or
other benchmark jobs overlap. Five rotated measured rounds follow a
retained warmup round; all 528 CPU samples and 24 CoreMark samples are
valid and timing-eligible. The four installations retain their binary
hashes. Each entry below is decoded / JIT median wall milliseconds.

| Workload | Outlined shifts | Integer MOV | Interleave/MOVQ | Word shuffle/align |
| --- | ---: | ---: | ---: | ---: |
| x64 mem 2 | 66.47 / 13.65 | 65.84 / 13.41 | 66.03 / 13.57 | 66.10 / 13.94 |
| x64 fib 34 | 831.84 / 126.63 | 829.16 / 126.74 | 830.85 / 126.60 | 830.62 / 125.92 |
| x64 sha 1 | 261.26 / 26.88 | 260.43 / 26.80 | 260.74 / 26.80 | 260.27 / 27.22 |
| x64 interp 5 | 459.14 / 110.43 | 460.13 / 111.34 | 465.16 / 111.99 | 470.68 / 111.64 |
| x64 fp 1 | 42.74 / 19.02 | 43.11 / 19.09 | 43.46 / 18.96 | 43.26 / 19.22 |
| x64 fp 8 | 314.64 / 82.09 | 315.92 / 81.93 | 317.81 / 81.81 | 316.72 / 81.45 |
| i386 mem 2 | 373.42 / 235.58 | 317.43 / 183.73 | 318.92 / 185.05 | 316.18 / 183.27 |
| i386 fib 34 | 933.90 / 225.11 | 932.61 / 225.40 | 934.36 / 225.08 | 934.33 / 224.74 |
| i386 sha 1 | 368.67 / 132.38 | 350.70 / 121.29 | 350.54 / 121.38 | 350.23 / 121.93 |
| i386 interp 5 | 525.64 / 188.40 | 533.11 / 190.70 | 530.29 / 180.78 | 537.45 / 186.22 |
| i386 fp 1 | 299.31 / 291.71 | 292.81 / 290.00 | 302.20 / 292.58 | 299.60 / 294.59 |

CoreMark 3000 JIT medians in the same comparison are 1576.35, 1550.39,
1381.77 and 1382.69 ms respectively. Word shuffles target the separately
identified Python generic work; this CoreMark result does not establish
a benefit from them. The table retains decoded interpreter and several
small JIT regressions instead of claiming uniform improvements. All
inputs use normal enabled vector state; these installations precede the
execution-window availability check. Its timing effect and the complete
application comparison appear below.

## XCR0 and cached AVX availability

The reference checks XCR0 XMM/YMM enable bits before SIMD VEX execution.
Decoded/JIT blocks were specialized only by hardware ISA features, so a
warm AVX block could run after the caller disabled YMM state. A directed
control reproduces two retired instructions and INT3 where the reference
raises #UD before retirement. This affects the existing VEX specialization
as well as the added vector paths.

Track AVX-state availability at the x86 execution-window boundary. When
it changes, release cached specializations using the same shared cache
reset used for an ISA change. Mask AVX only for decoded specialization;
keep raw hardware features intact for CPUID and reference execution.
XSETBV is privileged, so user code cannot change this availability inside
the window. Legacy instructions and integer BMI VEX forms continue to use
the decoded/JIT paths. A reserved private byte holds the availability flag;
compile-time layout checks retain the existing offsets and size, with no
change to `kw_emu.h` or the public ABI.

New differentials warm and toggle availability across calls for thirteen
VEX register/load/store families in both modes, including unmapped operands
when unavailable. Compare state, memory, exception metadata and retirement,
then re-enable the fast paths. CPUID, ANDN, RORX and SHLX controls keep their
hardware behavior and compiled integer paths with AVX state disabled.
The original control and separate copies with either cache reset or the
specialization mask removed all reproduce the error. The corrected native
differential passes. Normal and atomics x86 builds each pass 210 physical
comparisons and 79 JIT units with and without host SIMD; A64 builds each
pass 77 oracle comparisons and 140 JIT units with one expected skip per
configuration. The combined kernel matrix also passes 79/79 and all four UP/SMP stack
guards pass. The API rerun passes 156 tests with three optional skips;
five kernel patch/bundle checks pass. Disposable amd64 Alpine SSH and
twelve Python comparisons per configuration pass on one/two CPUs with
and without the JIT.

A separate enabled-state comparison on the same host, pinned to its eight
performance cores, retains 264 correct CPU samples and twelve correct
CoreMark samples. Five measured rounds rotate the two installations;
neither has statistics enabled and no other validation runs concurrently.
Columns show decoded/JIT median milliseconds before and after availability
tracking. These results measure the guard's cost, not the SIMD work above.

| Workload | Before XCR0 tracking | After XCR0 tracking |
| --- | --- | --- |
| x64 memory, 2 | 66.16 / 13.73 | 66.03 / 13.79 |
| x64 fib, 34 | 832.29 / 126.63 | 837.18 / 126.37 |
| x64 sha, 1 | 260.87 / 26.65 | 259.65 / 26.63 |
| x64 interp, 5 | 472.25 / 109.68 | 465.96 / 111.20 |
| x64 fp, 1 | 43.17 / 18.72 | 43.11 / 18.95 |
| x64 fp, 8 | 316.93 / 81.74 | 314.17 / 81.74 |
| i386 memory, 2 | 319.48 / 181.38 | 324.57 / 182.74 |
| i386 fib, 34 | 939.36 / 225.36 | 944.34 / 224.92 |
| i386 sha, 1 | 350.02 / 121.74 | 350.32 / 121.96 |
| i386 interp, 5 | 538.50 / 186.06 | 518.88 / 184.78 |
| i386 fp, 1 | 298.07 / 287.47 | 299.86 / 295.67 |

CoreMark JIT changes from 1385.60 to 1389.78 ms. Retain regressions,
including i386 FP and interpreter costs; these measurements do not
establish that the guard improves performance. The full application
comparison below still does not meet the fastest-valid Box64 target.

## Full application comparison

2026-12-01, the same physical host and Node 24.21.0, pinned to performance
cores 0-7. Run the word-shuffle/XCR0 kernel without statistics or a profiler,
with no concurrent builds, validation or other benchmarks. Three boots,
eleven reconstructed workloads, five engines and first/later executions
produce 330 samples. All 66 native samples pass. In total 246 samples are
valid and 84 fail output or compatibility checks; every boot retains zero
host warnings and zero cumulative JIT failures. The expected nonzero driver
exit retains all samples, including invalid Box64 configurations.

The comparison below selects the lowest median among four independently
validated Box64 configurations for each workload and execution phase:
0.3.4 and 0.4.3 with defaults and with `DYNAREC_CALLRET=1`. A configuration
must pass all three samples in that phase. Times are median milliseconds;
the first/later labels have the sequence meaning defined above.

| Workload | Native first / later | Fastest valid Box64 first / later | Selected Box64 first / later |
| --- | --- | --- | --- |
| CoreMark 3000 | 1411.42 / 1386.35 | 1303.35 / 1291.93 | 0.3.4 callret / same |
| gzip -6, 8 MiB | 939.98 / 940.04 | 923.32 / 962.39 | 0.4.3 callret / same |
| SHA256, 4 MiB | 40.41 / 40.28 | 78.04 / 78.92 | 0.4.3 default / same |
| numeric sort, 200k | 946.79 / 918.49 | 1188.47 / 1303.63 | 0.4.3 callret / same |
| Python loop | 12301.19 / 11048.80 | 18934.21 / 17403.23 | 0.3.4 default / 0.3.4 callret |
| Python mix | 9511.69 / 9729.57 | 10722.80 / 9542.72 | 0.4.3 callret / same |
| Python startup | 257.26 / 261.89 | 815.86 / 564.61 | 0.4.3 callret / same |
| dash spawning 40 true | 89.83 / 90.09 | 1087.14 / 1090.90 | 0.3.4 default / same |
| Node 24 CPU | 3597.99 / 3187.11 | invalid / invalid | no valid configuration |
| Node 24 crypto | 5528.54 / 5282.54 | invalid / invalid | no valid configuration |
| Node 24 startup | 374.36 / 418.89 | invalid / invalid | no valid configuration |

Both 0.3.4 configurations return incorrect Python mix output despite
status zero: twelve invalid samples. Every Box64 configuration fails all
three Node 24 workloads: 72 invalid samples. Those failures establish
compatibility differences, not speed ratios. The native executor retains
its process-start advantage, but CoreMark still loses to 0.3.4 callret,
gzip is near parity, and the later Python mix median is slightly slower
than 0.4.3 callret. The requirement to substantially exceed the fastest
valid Box64 result on every comparable workload is not met.

A separate comparison rotates the original ISA-audited kernel from before
this performance work and the same word-shuffle/XCR0 kernel across three
boots per kernel, using native execution only. All 132 samples pass with
eligible timings, zero host warnings and zero JIT failures. The same input
hashes, host, affinity and quiet-run rules apply. Keep this comparison
separate from the Box64 table: its native medians differ between runs.

| Workload | Original first / later (ms) | Optimized first / later (ms) |
| --- | --- | --- |
| CoreMark 3000 | 7730.68 / 7647.87 | 1397.83 / 1281.89 |
| gzip -6, 8 MiB | 4143.43 / 4325.41 | 942.26 / 944.70 |
| SHA256, 4 MiB | 114.21 / 113.11 | 41.91 / 40.35 |
| numeric sort, 200k | 3151.73 / 3137.70 | 933.61 / 919.26 |
| Python loop | 35127.82 / 33183.13 | 10873.09 / 12224.37 |
| Python mix | 46152.05 / 46267.79 | 9371.38 / 9848.60 |
| Python startup | 419.15 / 419.96 | 252.66 / 249.90 |
| dash spawning 40 true | 119.54 / 116.04 | 95.21 / 94.39 |
| Node 24 CPU | 6771.87 / 5895.80 | 3622.63 / 3270.98 |
| Node 24 crypto | 11779.94 / 11659.17 | 5500.71 / 5294.49 |
| Node 24 startup | 728.24 / 798.52 | 393.75 / 407.54 |

These medians show improvements across the reconstructed application
categories and retained startup behavior. They do not establish the
required advantage over the fastest valid Box64 configurations.

## Crossing instruction decode

A statistics-only CoreMark 3000 diagnostic retains four correct samples
and rejects all its timings. A representative run records 4,709,927
single-step dispatches, including 4,704,003 `step_cross` attempts. PC
counts identify 3,888,000 CMP dispatches at `0x1004fff`, 816,000 immediate
MOV dispatches at `0x1005ffc`, and three CALL dispatches at `0x1006ffd`.
Disassembly confirms that each instruction straddles a 4 KiB boundary.
This identifies repeated instruction fetching and decoding independently
of remaining unsupported SIMD families or the budget-tail path.

Cache a full decoded instruction in private slots after the wrapper's op
and first-page raw fragment. The existing nursery owns the storage;
crossing wrappers are not JIT-supported and cannot become compiled region
members. Preserve one active op per instruction, the one-page block
generation invariant, shared cache capacity, public CPU size and ABI.

On every reuse, fetch the current executable mapping of the first
fragment and compare its bytes, then do the same for the second fragment.
Never infer second-page validity from the first page's generation, a code
mark or a saved host pointer. A changed first fragment falls back to fresh
decoding before fetching the second page: shorter instructions and illegal
encodings must retain their original fetch/fault priority. This also
handles an unmarked second-page store, permission changes, remapping and
different address spaces sharing only the first code page. A mismatch
or empty entry decodes through the existing CPU reader. Both cases call
the unchanged reference instruction semantics with live task state.
The reference executor itself continues to fetch and decode afresh.

Nine differential groups cover all split positions of representative
integer, memory, vector, x87, branch and trap instructions, including a
fifteen-byte encoding; cold/hit reuse, live operands and MXCSR, unmasked
#XM, exact event metadata and retirement; both fragments' direct/tracked
stores, execute-permission removal/restoration and physical remapping;
address spaces sharing only the first page, short/illegal replacement
instructions before an absent second page, overlength prefix priority,
compatibility PC wrapping, partial REP progress, SS shadow/TF boundaries,
modified following code and nursery churn. Reference execution stays fresh.

Removing just the second-fragment byte comparisons in a separate control
returns old EAX `0x04030201` where the reference observes `0x0403aa01`.
The directed native test fails; retaining the comparisons passes. An
earlier new REPNE fixture incorrectly expected a fault after equal bytes,
which correctly stop the repeat. Change its input to unequal bytes while
retaining the partial-progress and fault assertions; retain those fixture
failures separately from the actual stale-decode negative control.

Normal/atomics x86 builds each pass 210 physical comparisons. The final
units, including the additional SS/TF boundary group, pass 88 tests per
host SIMD configuration with no host compile failures or module leaks.
Both A64 20,000-seed normal/atomics runs pass 77 oracle comparisons and
140 Wasm units with one expected skip per SIMD configuration. Their
identical cached native test executable independently reports 197 passed,
eight expected skips and zero failures without Zig's listener protocol.
This resolves the misleading `failed command` text printed after native
fuzz progress despite successful build exits. The kernel passes 79/79;
all four stack audits pass 14,653 UP or 15,068 SMP assignments and all five
programs. API passes 156 with three optional skips, kernel patch checks
pass five with no skips, and all four Alpine SSH/Python configurations pass.

Isolated, statistics-free timing on performance cores 0-7 retains 264 valid
CPU samples and twelve valid CoreMark samples over five measured rounds.
Long correctness jobs are stopped for the entire measurement interval and
resumed afterward, retaining their original tests. Columns show decoded/JIT
median milliseconds before and after crossing-decode caching.

| Workload | Before crossing cache | After crossing cache |
| --- | --- | --- |
| x64 memory, 2 | 66.22 / 13.56 | 66.02 / 13.57 |
| x64 fib, 34 | 866.03 / 126.57 | 829.94 / 125.86 |
| x64 sha, 1 | 262.43 / 26.92 | 260.03 / 26.90 |
| x64 interp, 5 | 479.43 / 112.21 | 461.26 / 110.66 |
| x64 fp, 1 | 43.85 / 19.05 | 43.97 / 18.92 |
| x64 fp, 8 | 321.85 / 81.18 | 323.78 / 81.32 |
| i386 memory, 2 | 317.77 / 181.93 | 318.78 / 183.43 |
| i386 fib, 34 | 960.81 / 225.22 | 935.40 / 225.18 |
| i386 sha, 1 | 351.01 / 121.92 | 349.82 / 122.04 |
| i386 interp, 5 | 527.06 / 185.74 | 522.49 / 181.26 |
| i386 fp, 1 | 298.16 / 292.97 | 298.12 / 297.84 |

CoreMark JIT changes from 1381.16 to 1291.20 ms. A separate isolated
application comparison retains 132 correct samples over three boots per
kernel, with zero warnings or JIT failures. These kernels both retain the
XCR0 guard; this comparison isolates the crossing cache.

| Workload | Before first / later (ms) | After first / later (ms) |
| --- | --- | --- |
| CoreMark 3000 | 1389.09 / 1281.24 | 1318.66 / 1260.64 |
| gzip -6, 8 MiB | 941.52 / 938.19 | 935.18 / 933.57 |
| SHA256, 4 MiB | 40.84 / 40.50 | 40.89 / 40.16 |
| numeric sort, 200k | 915.61 / 915.24 | 913.89 / 913.40 |
| Python loop | 11932.35 / 11232.50 | 12070.97 / 13304.62 |
| Python mix | 9598.20 / 9532.54 | 9144.69 / 9422.15 |
| Python startup | 251.36 / 249.95 | 254.25 / 254.51 |
| dash spawning 40 true | 96.78 / 90.45 | 95.98 / 94.03 |
| Node 24 CPU | 3839.24 / 3147.10 | 3519.93 / 3295.36 |
| Node 24 crypto | 5406.82 / 5317.20 | 5384.47 / 5186.22 |
| Node 24 startup | 394.17 / 426.23 | 389.77 / 378.48 |

Retain the Python loop, startup, i386 FP and other regressions. This is
not a uniform improvement and does not satisfy the Box64 acceptance target.
Three-boot Python loop ranges are wide: before first/later
11267.04–12368.82 / 11127.17–11883.09 ms; after
10600.02–15117.77 / 12283.80–13709.65 ms. Further diagnosis is required.

Twelve correct statistics-only Python loop samples observe about 8–20
million read page-table walks in both kernels, despite nearly identical
generic totals. A separate twelve-sample causal control disables guest
ASLR only in disposable diagnostic VMs: both kernels then record about
16.225 million read walks, matching single-step and generic counts and
almost identical guest instruction counts. Root block-entry counts still
vary. Twelve normal-code process profiles also pass and exclude all their
timings; these diagnostics run alongside correctness validation. Layout
explains a source of variation, but this does not establish the cause of
every regression or justify removing the original default-ASLR results.

Normal process profiles spend substantial time in `kw_x64_run`. Inspecting
the same unlowered and lowered kernel shows its disassembly growing from
about 1,400 to 57,000 lines during lowering and `-O2`, with decoder and
memory helpers inlined into the driver. [Binaryen 133's inlining policy](https://github.com/WebAssembly/binaryen/blob/version_133/src/passes/Inlining.cpp)
permits unlimited inlining for functions with one caller by default. An
isolated control lowers the identical unlowered kernel with the normal
options and with `--one-caller-inline-max-function-size=0`, `100` or `1000`
added to `wasm-opt` before `-O2`. The corresponding driver disassemblies
shrink to about 1,565, 1,700 and 4,284 lines. Three rotated boots per
variant retain 120 correct application samples with zero warnings or JIT
failures, statistics and profiling disabled, default guest ASLR and no
overlapping validation (2026-12-02).

| Workload | Default first / later (ms) | Limit 0 | Limit 100 | Limit 1000 |
| --- | --- | --- | --- | --- |
| CoreMark 3000 | 1288.39 / 1193.58 | 1326.10 / 1279.38 | 1323.16 / 1277.20 | 1313.70 / 1219.12 |
| gzip -6, 8 MiB | 867.01 / 939.21 | 935.71 / 826.52 | 932.02 / 933.20 | 957.04 / 956.29 |
| Python loop | 11017.46 / 11237.35 | 12280.00 / 11887.97 | 11407.40 / 10833.26 | 12314.67 / 11104.32 |
| Python startup | 246.12 / 250.09 | 249.00 / 249.56 | 251.23 / 248.46 | 244.63 / 247.12 |
| Node 24 startup | 482.72 / 423.19 | 438.87 / 390.57 | 458.01 / 368.58 | 443.50 / 400.89 |

Smaller driver code does not establish an overall speed improvement: every
limit regresses CoreMark, and Python loop results are mixed. Keep the
existing lowering policy. A final Box64 comparison must use the eventual common kernel and
cannot infer wins by mixing these separate runs' medians.

## Packed widening multiply

The CoreMark statistics diagnostic above identifies register PMULUDQ and
PMADDWD as the largest remaining generic families: 423,772 and 211,894
calls from compiled code, plus 8,222 and 4,106 decoded executions. Add a
shared decoded vector kind for these two operations, selected by its
auxiliary field, retaining the 16-byte op and existing CPU/ABI layout.
Legacy XMM, VEX.128 and AVX2 VEX.256 register forms specialize; MMX and
memory operands retain the reference path and its access checks.

The decoded executor computes unsigned dword-to-qword products or signed
word products with wrapping dword pair sums. Wasm SIMD emits an even-dword
shuffle followed by unsigned widening multiplication, or the signed-word
dot product. Each YMM half is independent. Read both source operands
before writing a destination half, retain legacy upper halves and clear
the VEX.128 upper half. Preserve flags and MXCSR. The
[Wasm SIMD specification](https://github.com/WebAssembly/simd/blob/main/proposals/simd/SIMD.md)
defines the corresponding widening and wrapping operations. Hosts without
SIMD use the existing generic JIT fallback or decoded executor.

New differential groups exercise both modes, widths, ignored W bits,
source/destination aliases and high registers, cold/warm runs, randomized
full-register canaries and a cross-product of integer edge values.
Independent assertions cover the signed minimum-word overflow and the
maximum unsigned-dword product. Feature-disabled and memory-fault cases
retain exact event metadata and retirement; warm XCR0 changes include both
new families. A separate scalar FP loop regression verifies #XM at a
repeated loop head preserves the preceding iteration's flags. The
suspected flag-liveness defect does not reproduce: the existing unmasked
MXCSR guard hands back before compiled arithmetic, so no FP semantics
change is needed.

The new illegal-prefix test exposes an existing reference error: invalid
VEX `pp` values for these two opcodes can read an operand before rejecting
the encoding, or execute it. Add their `pp == 1` condition to the shared
encoding validator, before either executor accesses memory. Retain fresh
reference decoding and its arithmetic implementation. The expanded
physical oracle covers 107 forms, 54,784 combinations and 45,864 #UD
results; 1,536 additional invalid-prefix accesses to an unmapped operand
all raise #UD. Both modes cover every vvvv, L, W and B value. Append the
native masks without renumbering existing forms. With the shared check
omitted, both the directed differential and native-mask test fail; with
it restored, the encoding dispatcher has zero mismatches. These counts
are encoding checks, not exhaustive semantic coverage.

On 2026-12-02, normal and atomics builds each pass 210 physical x86 guest
comparisons and 92 Wasm JIT units with and without host SIMD, without
compilation failures or module leaks. Both AArch64 configurations pass 77
oracle comparisons, 140 Wasm units with one expected skip per SIMD setting
and the 300-seed block fuzz. The identical cached native test executable
also passes independently: 197 passed, eight skipped and zero failures.
The extended 20,000-seed run remains part of final acceptance. XED's
194,147 representatives retain zero decode, length or unclassified-UD
mismatches. The kernel matrix passes 79/79. All four stack guards pass
their five programs, checking 14,653 UP or 15,068 SMP assignments.

The first API attempt incorrectly uses Node's file-concurrency option
instead of `UNKERNEL_TEST_CONCURRENCY`: it runs with host-sized suite
concurrency, lacks the existing Alpine image path, records four
camera/recording failures and skips ten tests. Retain it. With the image
available, `UNKERNEL_TEST_CPUS=2 UNKERNEL_TEST_CONCURRENCY=4` passes the full
suite: 156 passed, three optional skips and zero failures. No assertions
or timeouts change.

Eighteen correct statistics-only CoreMark, gzip and Python mix samples
retain zero warnings or JIT failures. All timings are ineligible because
instrumentation is enabled and correctness jobs overlap. A representative
CoreMark run retires 1,098,267,161 instructions with 1,125 generic
operations; six runs range from 1,011 to 1,126 generic operations. The
previous diagnostic's 648,312 generic operations mostly disappear. The
rebuilt kernel also passes all five patch/bundle checks and four disposable
Alpine SSH configurations, with twelve native Python comparisons each.

An isolated, statistics-free five-round comparison retains 264 correct
CPU harness samples and twelve correct CoreMark samples, rotating the
installations after the recorded warmup. No build, test, profile or other
workload overlaps; the measurement process runs on host CPUs 0-7. Values
are decoded / JIT medians:

| Workload | Crossing cache (ms) | With widening multiply (ms) |
| --- | --- | --- |
| x64 memory | 66.36 / 13.75 | 66.21 / 13.88 |
| x64 fibonacci | 830.17 / 126.84 | 832.77 / 125.58 |
| x64 SHA256 | 259.58 / 27.15 | 259.97 / 26.97 |
| x64 interpreter | 460.03 / 110.39 | 473.43 / 109.91 |
| x64 FP, scale 1 | 43.24 / 18.82 | 43.07 / 18.89 |
| x64 FP, scale 8 | 317.82 / 81.67 | 315.08 / 81.09 |
| i386 memory | 317.40 / 184.79 | 320.70 / 183.29 |
| i386 fibonacci | 935.88 / 224.86 | 942.42 / 225.36 |
| i386 SHA256 | 349.93 / 121.99 | 349.90 / 122.78 |
| i386 interpreter | 520.53 / 179.05 | 531.60 / 184.46 |
| i386 FP | 301.87 / 288.57 | 298.74 / 292.96 |

CoreMark JIT changes from 1289.03 to 1254.41 ms. This modest improvement
also demonstrates why generic counts alone cannot establish a large
speedup. Retain the interpreter, i386 FP and other regressions.

A separate isolated application comparison retains 132 correct samples
over three rotated boots per kernel, without instrumentation, warnings or
JIT failures. Both kernels use default guest ASLR and the same inputs:

| Workload | Crossing cache first / later (ms) | With widening multiply first / later (ms) |
| --- | --- | --- |
| CoreMark 3000 | 1327.19 / 1256.60 | 1345.56 / 1233.95 |
| gzip -6, 8 MiB | 937.82 / 936.71 | 951.38 / 940.46 |
| SHA256, 4 MiB | 41.37 / 40.19 | 40.21 / 40.48 |
| numeric sort, 200k | 919.06 / 910.39 | 918.96 / 918.17 |
| Python loop | 11821.32 / 12468.39 | 11947.99 / 12150.21 |
| Python mix | 9157.65 / 9448.41 | 9498.92 / 9406.92 |
| Python startup | 251.65 / 256.79 | 254.76 / 252.64 |
| dash spawning 40 true | 96.29 / 91.11 | 95.63 / 92.21 |
| Node 24 CPU | 3759.78 / 3231.06 | 3576.26 / 3314.18 |
| Node 24 crypto | 5304.68 / 5213.77 | 4683.29 / 4594.19 |
| Node 24 startup | 371.48 / 371.29 | 393.86 / 382.19 |

The cold CoreMark, gzip, sort, Python mix and Node startup regressions
remain visible. No uniform improvement or final Box64 acceptance is
established. The final comparison must run Box64 on the eventual common
kernel rather than reuse medians from earlier installations.

## Saturating packed arithmetic

The statistics-only gzip run after widening multiply records 2,095,196
generic operations among 820,578,235 retired instructions. PSUBUSW accounts
for 2,088,889 of them: 2,055,549 compiled calls and 33,340 decoded
executions. Implement the complete byte/word, signed/unsigned saturating
add/subtract family: PADDUSB, PADDUSW, PADDSB, PADDSW, PSUBUSB, PSUBUSW,
PSUBSB and PSUBSW. This is an instruction-family optimization, without
workload addresses, inputs or output substitutions.

Reuse the byte/word add/subtract vector kinds with auxiliary modes for
wrapping, unsigned saturation and signed saturation. Existing wrapping
forms keep auxiliary zero and their previous decoded arithmetic. No
selector renumbering, op growth or shared CPU layout change is needed.
The decoded helper saturates in the appropriate signed or unsigned type;
the SIMD JIT selects the matching standard Wasm saturating instruction
while emitting code, without adding a guest runtime mode branch. Legacy
XMM, VEX.128 and AVX2 VEX.256 register forms retain independent lanes,
source snapshots, flags, MXCSR and upper-half rules. MMX and memory forms
remain reference operations.

Differentials cover the existing wrapping forms as well as all eight
new operations, both modes, widths, ignored W bits, high registers and
aliases, cold/warm execution, full-state canaries and edge-value pairs.
An independent widened-integer oracle also checks every active lane.
Feature-disabled and invalid LOCK cases compare exact exceptions,
retirement and state. Extend XCR0 changes across all eight families.

The expanded physical VEX oracle adds 32 forms without renumbering the
previous ones: 139 forms, 71,168 combinations and 58,152 #UD results.
Another 6,144 invalid saturating-prefix accesses to an unmapped operand
all raise #UD, in addition to the previous 1,536 multiply cases. The old
shared validator misclassifies 12,288 new combinations; adding `pp == 1`
for these eight opcodes produces zero dispatcher mismatches. Reference
decoding and arithmetic remain independent of the optimized paths. An
initial test fixture incorrectly expects the generic handler for LOCK
before VEX; the raw decoder already rejects that prefix combination as
`trap_ill`. Correct the fixture to require that exact handler while
retaining all full-state, event and retirement comparisons. Keep its
failure separately from the actual prefix-validator defect.

The complete event comparison then exposes a distinct cached-decode
metadata error: `trap_ill` stores the first prefix byte although fresh
reference decoding returns zero when no instruction can be completed.
Keep the consumed raw bytes for invalidation, but emit zero metadata for
that cached failure. Leave the reference executor unchanged. The common
x86 machine comparison now includes `ev.insn` for every existing and new
differential. Add cold and repeated cached failures for LOCK, 66/F2/F3,
REX and invalid VEX maps in both applicable modes; require zero retirement
and unchanged state. The retained pre-fix test reports reference zero
against cached `0xf0`.

Normal and atomics builds pass 210 physical x86 comparisons each and 95
Wasm JIT units per SIMD setting, with zero compilation failures or module
leaks after the metadata correction. Both AArch64 configurations pass 77
oracle comparisons, 140 Wasm units with one expected skip per setting and
300-seed fuzz. The identical cached native image independently reports
197 passed, eight skipped and zero failures. The final rebuilt kernel
matrix passes 79/79; all four stack guards pass all five programs and
check 14,653 UP or 15,068 SMP assignments. All five final patch/bundle
checks pass, including byte-identical UP/SMP remapping. All four disposable
Alpine SSH configurations and their twelve Python comparisons pass.

Retain two API failures rather than changing assertions: a timed-out
snapshot commit's background counter under concurrent validation, and
capture replay already reporting `stop` during a separate suite run. A
full comparison using the preceding bundle passes 156 tests with three
optional skips; that control initially overlaps the patch check. A
subsequent isolated run of the unchanged final bundle also passes 156
with three skips. Both use two guest CPUs and suite concurrency four.
The intermittent snapshot causes remain unresolved verification limits.

Eighteen correct statistics samples have zero warnings or JIT failures;
their timings remain ineligible. The representative gzip generic count
falls to 6,307 with the same 820,578,235 retired instructions. CoreMark
records 1,126 generic operations and Python mix 11,895,215. A separate
normal-code diagnostic retains five correct CoreMark samples, excludes
every timing through the explicit diagnostic flag, and captures 43
original generated modules totaling 417,419 bytes. All saved SHA256
digests match their original bytes. Three C ABI anchors verify the
function-index offset used to symbolize the root module; the profile
still spends substantial time in generated code and `kw_x64_run`.
These profiles run alongside validation and cannot establish speedups.

An isolated five-round CPU comparison retains 264 correct harness samples
and twelve correct CoreMark samples, all statistics-free and eligible.
The process runs on host CPUs 0-7 without overlapping builds, tests or
profiles. Values below are decoded / JIT medians:

| Workload | Widening multiply (ms) | With saturating arithmetic (ms) |
| --- | --- | --- |
| x64 memory | 66.08 / 13.53 | 66.22 / 13.52 |
| x64 fibonacci | 832.19 / 126.17 | 832.03 / 125.93 |
| x64 SHA256 | 260.10 / 26.54 | 260.38 / 26.96 |
| x64 interpreter | 475.90 / 110.15 | 464.11 / 111.47 |
| x64 FP, scale 1 | 42.99 / 18.61 | 43.69 / 18.88 |
| x64 FP, scale 8 | 313.39 / 81.30 | 323.60 / 81.49 |
| i386 memory | 322.73 / 182.57 | 320.62 / 180.43 |
| i386 fibonacci | 935.88 / 224.14 | 941.41 / 224.48 |
| i386 SHA256 | 350.73 / 121.67 | 350.34 / 121.97 |
| i386 interpreter | 520.05 / 183.99 | 524.53 / 189.60 |
| i386 FP | 298.56 / 292.61 | 298.78 / 286.11 |

CoreMark JIT is effectively unchanged: 1252.81 to 1252.85 ms. The preceding
instruction distribution does not identify saturating arithmetic as a
CoreMark hot path. Retain the i386 interpreter, x64 FP and other regressions.

A separate isolated application comparison retains 132 correct samples
over three rotated boots per kernel, default guest ASLR, zero host
warnings and zero JIT failures:

| Workload | Widening multiply first / later (ms) | With saturating arithmetic first / later (ms) |
| --- | --- | --- |
| CoreMark 3000 | 1304.58 / 1234.43 | 1258.82 / 1163.68 |
| gzip -6, 8 MiB | 834.39 / 937.67 | 800.65 / 797.12 |
| SHA256, 4 MiB | 40.76 / 40.55 | 40.50 / 40.11 |
| numeric sort, 200k | 920.85 / 924.99 | 911.10 / 909.79 |
| Python loop | 12526.53 / 12001.05 | 11002.26 / 12043.97 |
| Python mix | 9542.90 / 9524.33 | 9145.11 / 9784.76 |
| Python startup | 256.41 / 254.51 | 250.92 / 254.07 |
| dash spawning 40 true | 97.83 / 91.83 | 94.96 / 95.12 |
| Node 24 CPU | 3822.90 / 3132.32 | 3341.50 / 2320.39 |
| Node 24 crypto | 4756.92 / 4550.37 | 4731.37 / 4626.06 |
| Node 24 startup | 418.93 / 439.26 | 440.80 / 395.40 |

These are net results of the complete implementation, including the
opcode-emission change and correctness repairs; improvements in workloads
without substantial saturating execution cannot be attributed to that
instruction family alone. Later Python mix, process spawning and crypto,
and first Node startup still regress. This is not a uniform improvement.
The final common-kernel fastest-valid Box64 comparison remains pending;
the overall acceptance target is not met.

## Unconditional branch state synchronization

Normal-code profiling after saturating arithmetic still identifies
generated code and the execution driver as substantial costs. Source
inspection finds repeated full flag materialization: several branch
terminators synchronize unconditionally, but retain the old symbolic flag
kind. Their subsequent region-target checks synchronize that same state
again. Conditional fault and side-exit arms need to retain symbolic state
when their arm is not taken; changing every synchronization to mark exact
would therefore be incorrect.

Add a separate `syncExact` emitter operation for unconditional paths. It
materializes the same complete state, then retains that knowledge for the
remaining emitted branch code. Use it at the existing unconditional
conditional-terminator, return and indirect-branch synchronization points,
and immediately before non-self direct exits. Keep conditional arms and
self-loop handling unchanged. No flags are discarded, and the shared
region guards, instruction charges, reference executor and CPU layout are
unchanged.

Two new differential groups cover all lazy flag widths and kinds, incoming
carry, partial flag writes, all sixteen conditions, direct and indirect
transfers, return, synthetic fallthrough, cold/warm execution and exact
budget boundaries. Require actual shared-region membership. A warm load
between the producer and branch skips its conditional hand-back arm,
exercising the distinction between unconditional and conditional state
knowledge. Subsequent stack, operand, noncanonical-target and target-fetch
faults compare complete state, metadata and retirement to fresh reference
execution.

Separate deliberately incorrect copies run only the directed fault test;
production suites remain unfiltered. Marking conditional synchronization
exact, or omitting the actual flag computation, both fail with cached
flags `0xad6` against reference `0x202`, with and without host SIMD. The
correct implementation passes 97 Wasm JIT units in each normal/atomics and
SIMD setting, with zero compilation failures or module leaks, plus 210
physical comparisons per build. AArch64 configurations retain 77 oracle
comparisons, 140 Wasm units with one expected skip per SIMD setting and
300-seed fuzz. The rebuilt kernel matrix passes 79/79 and all four stack
guards pass their complete workloads. The rebuilt native AArch64 image
independently reports 197 passed, eight skips and zero failures. The
isolated API suite passes 156 tests with three optional skips; all five
kernel patch checks and all four Alpine SSH/Python configurations pass.
Earlier intermittent snapshot failures remain recorded above; this pass
does not establish their cause or claim to fix them.

Five correct diagnostic CoreMark samples capture 43 modules with the same
ordered checked-entry PC sets as before. Their combined original size
changes from 417,419 to 388,851 bytes. One matching sixteen-member module
changes from 22,453 to 17,249 bytes and from 157 to 91 writes to the flag
local. The capture adds only function-name metadata and retains the
original bytes. These runs overlap validation and explicitly exclude all
timings. Smaller emitted code establishes no speedup by itself.

2026-12-02, isolated statistics-free measurements on the same physical
host, pinned to CPUs 0-7 with no concurrent builds, validation or profiles,
retain 264 correct CPU samples, twelve correct CoreMark samples and 132
correct application samples. All reports and samples are timing-eligible,
with zero host warnings or JIT failures. CPU values are decoded / JIT
medians over five rotated rounds after warmup:

| Workload | Before (ms) | With unconditional synchronization (ms) |
| --- | --- | --- |
| x64 memory | 66.19 / 13.88 | 66.06 / 13.81 |
| x64 fibonacci | 833.74 / 126.14 | 834.35 / 122.90 |
| x64 SHA256 | 260.20 / 26.83 | 260.61 / 26.53 |
| x64 interpreter | 462.23 / 110.88 | 463.87 / 104.66 |
| x64 FP, scale 1 | 43.19 / 18.79 | 42.91 / 18.79 |
| x64 FP, scale 8 | 315.23 / 81.32 | 315.48 / 81.28 |
| i386 memory | 321.96 / 181.73 | 321.81 / 182.84 |
| i386 fibonacci | 943.17 / 224.69 | 944.36 / 224.25 |
| i386 SHA256 | 350.54 / 122.37 | 350.70 / 121.48 |
| i386 interpreter | 517.00 / 185.30 | 517.75 / 177.06 |
| i386 FP | 299.56 / 291.94 | 299.56 / 289.43 |

CoreMark harness JIT changes from 1255.83 to 1242.05 ms. The i386 memory
JIT median regresses, and small decoded-tier differences remain in the
table although this change modifies only JIT emission.

The application comparison uses three boots per kernel with rotated
kernel order and default guest ASLR. Values are first / later medians:

| Workload | Before (ms) | With unconditional synchronization (ms) |
| --- | --- | --- |
| CoreMark, 3000 | 1308.33 / 1225.53 | 1221.83 / 1146.70 |
| gzip, 8 MiB | 794.47 / 794.78 | 783.92 / 782.00 |
| sha256sum, 4 MiB | 42.83 / 40.35 | 40.31 / 40.04 |
| sort, 200k | 913.10 / 912.18 | 891.65 / 897.05 |
| Python loop | 12517.23 / 11812.87 | 11689.37 / 10598.11 |
| Python mix | 9407.51 / 9656.55 | 9266.34 / 9086.78 |
| Python start | 256.16 / 260.72 | 253.88 / 249.03 |
| spawn 40 | 98.56 / 91.81 | 96.17 / 94.10 |
| Node CPU | 3693.21 / 3440.40 | 3453.93 / 3165.54 |
| Node crypto | 4781.88 / 4673.73 | 4993.12 / 4530.19 |
| Node start | 354.22 / 370.19 | 398.47 / 409.05 |

Retain the later spawn, first Node crypto and both Node startup
regressions. First CoreMark ranges from 1300.56 to 2125.52 ms before the
change and 1221.60 to 1246.55 ms after it; the Python loop also varies
substantially between boots. Raw ranges and all samples remain retained;
three boots do not explain every layout or startup effect. This is a net
implementation comparison, not proof that byte-count reductions predict
each workload's speed. The final fastest-valid Box64 comparison on one
common kernel and extended AArch64 audit remain pending. The overall
performance acceptance target is not met.

## PALIGNR feature checks

The reference PALIGNR case lacked a legacy SSSE3 check and a VEX.256
AVX2 check. [Intel's instruction reference](https://cdrdv2-public.intel.com/835757/325383-sdm-vol-2abcd.pdf#page=959)
and the retained XED templates assign SSSE3, AVX and AVX2 to the legacy,
VEX.128 and VEX.256 forms respectively. Check the required feature before
reading an operand, including an immediate that would otherwise zero the
result. Preserve the reference implementation as the execution oracle.

A new fourteen-case feature-disabled differential covers both modes,
register/unmapped-memory operands and immediate boundaries, together with
packed-shuffle controls. The original implementation reaches INT3 instead
of raising #UD with SSSE3 absent; fixing that check alone exposes the same
error with AVX2 absent. Both checks pass the native differential. Retain
those actual red/green controls separately from an earlier invalid fixture
that had not set the start PC. The combined normal/atomics x86, A64 and
kernel validation described above includes these checks.

## Shared region ISA identity

A longer application diagnostic captures malformed A64 JIT modules while
running Box64 and native x86 tasks in the same kernel. Errors include
`local count too large` and integer instructions receiving SIMD locals.
The block hash distinguishes A64 and x86 at the same PC, but either ISA
can occupy any set at different PCs. Region lookup previously matched
only the virtual page, and region rebuilding treated a reused guest slot
as if it still contained the compiling front end's ops. For example,
A64 `maddl` and x86 `vec_op` have the same handler number but incompatible
operand fields. Interpreting those fields as A64 register slots corrupts
the emitted local indexes and counts.

Record the ISA in unused high bits of the existing region page metadata.
Page joins and exit growth require that identity. Before reusing a guest
entry during rebuilding, verify its block hash belongs to this front end
before reading its decoded ops. This preserves the shared core, cache
sizes, ABI and existing execution-time op-index checks.

New differentials alternate A64 and x86 within one page in both orders,
and force an A64 region guest's block slot to be replaced by x86 code
before rebuilding. The first fails before region tagging. With tags kept
but the reused-slot check removed, the second fails in both SIMD modes,
reporting a mixed region with A64 owner PC `0x20040` and x86 member PC
`0x44014`. Restoring both checks passes 140 A64 Wasm units with one
expected skip in each SIMD mode, zero host compile failures and no
installed-module leaks. Both normal and atomics builds pass those units,
77 A64 guest comparisons and 210 x86 physical comparisons each. The
rebuilt kernel matrix passes 79/79. The complete application comparison
above uses this repair and retains zero host compilation failures.

## Correctness evidence and remaining limits

2026-12-01, the same physical host and Node 24.21.0:

- Normal and atomics x86 builds: 210 physical guest comparisons each;
  79 Wasm JIT unit tests each with SIMD enabled and disabled after the
  word-shuffle and XCR0 changes, no failures.
- Normal and atomics AArch64 builds: 77 guest comparisons each against
  qemu-aarch64; 140 Wasm JIT units pass with one expected skip per SIMD
  configuration. Both 20,000-seed normal/atomics block-fuzz runs pass,
  including SIMD and no-SIMD JITs. Independently rerunning each cached
  native fuzz executable reports 197 passed, eight expected skips and
  zero failures. Native unit and import checks also pass.
- XED inventory: 62,914,560 patterns, 194,147 representatives, 86 explicitly
  unprobed templates; zero decode, length or unclassified-UD mismatches.
  Physical VEX audit: 50,688 combinations over 99 forms, no mismatches.
  Regenerating the inventory after scalar FP changes produces identical
  representatives; dispatch and physical VEX checks still have zero errors.
- The rebuilt word-shuffle/XCR0 kernel matrix passes 79/79, including the
  stronger native fault and synchronous-handoff comparisons. The preceding scalar-FP matrix passed
  77/79: two x86 repeated cases, on two/four CPUs, failed wakeup placement
  with all 60 wakeups on the busy CPU and no incorrect read results. An
  earlier modified matrix passed 76/79 with three four-CPU placement
  failures. Retain those failures. The synchronous wakeup placement cause
  and controlled kernel correction are described above; this does not
  establish unrestricted scheduler-placement guarantees.
- All four UP/SMP JIT/no-JIT shadow-stack audits pass after word shuffles
  and XCR0 tracking, checking 14,649 UP or 15,064 SMP stack assignments and five
  workloads per configuration. The preceding scalar-FP SMP JIT audit
  stopped at a placement assertion, without a stack-overflow report; that
  incomplete run remains retained.
  All five rebuilt kernel patch/lowering/bundle checks pass. Disposable
  amd64 Alpine SSH and 12 Python comparisons per configuration pass on
  one/two CPUs, JIT and no JIT, after the word-shuffle/XCR0 changes.
- API suite: 156 pass, three optional skips with two guest CPUs and four
  concurrent tests. Default host-sized concurrency previously had two
  snapshot/audio timing failures, retained as a verification limitation.

The API rerun after scalar FP again passes 156 tests with three optional
skips. A corrected application run encountered one host JIT failure during
Box64 sort while its output still matched. Its cumulative counter also
invalidated later correct outputs. That run was interrupted and retained;
it is not an accepted application comparison. A six-boot diagnostic over
CoreMark, gzip, SHA and sort captures warnings and failing Wasm modules;
all 240 samples pass without reproducing the failure. Its timings are
excluded because CPU validation ran concurrently. The longer diagnostic
finishes 660 samples across six boots, with eight host compile warnings
across five boots, and captures the cross-ISA region failure described
above; its timings are also excluded. The corrected full application
comparison after that repair retains 330 samples with zero warnings or
JIT failures, as detailed above. i386 has CPU-harness coverage;
the unified Linux
kernel still has no CONFIG_COMPAT for i386 tasks. Tests on an x86 host do
not establish x86 memory ordering on a physical AArch64 host. Browser
tests have not been run. No existing ISA tests are removed or relaxed.
