<!-- SPDX-License-Identifier: GPL-2.0-or-later -->
<!-- Copyright (C) 2026 Jeremy Su -->

# Native x86 ISA conformance audit

**Status: audit and repairs in progress.** The completion criterion is a
systematic source/specification review and useful independent validation with
no remaining concrete, demonstrated defects. It is not a proof of theoretical
absolute correctness. Encoding recognition and semantic correctness are
reported separately.

## Specification and target

The target remains the complete x86-64-v3 feature level, i386 user mode, and
every additional feature in `src/x64/state.zig` and `include/kw_emu.h`
(`KW_X64_ISA_*`).
No feature bits are removed. The JIT, SIMD optimization, and existing
softfloat precision remain enabled. There is no external emulator backend.

Primary references:

- [Intel SDM](https://www.intel.com/content/www/us/en/developer/articles/technical/intel-sdm.html),
  including [Volume 2, revision 079US](https://cdrdv2-public.intel.com/774492/325383-sdm-vol-2abcd.pdf)
  for instruction encodings, operations, flags and exception conditions.
- [x86-64 psABI microarchitecture levels](https://gitlab.com/x86-psABIs/x86-64-ABI/-/blob/master/x86-64-ABI/low-level-sys-info.tex)
  for the cumulative v3 feature requirements.
- [RFC 8032 section 7.1](https://www.rfc-editor.org/rfc/rfc8032.html#section-7.1)
  for the Ed25519 known-answer vectors.

## Implemented behavior covered by the repairs

- VTESTPS/VTESTPD test element sign bits, define all six arithmetic flags,
  preserve the complete source vectors, and reject reserved encodings.
  The exact reported bytes `c4 e2 79 0e c9` have a regression test.
- MMX packing and high unpacking use 64-bit lanes. MMX SSSE3 operations share
  their arithmetic with the SSE/AVX implementations without reading XMM state.
  PINSRW, PEXTRW and MOVNTQ are implemented in the MMX dispatch. Successful
  read-only MMX operations also enter MMX state. Immediate shifts consume
  the full immediate byte before applying architectural saturation rules.
- INSERTPS uses the selected register source element. VMOVSS/VMOVSD's
  register form with opcode 11 merges from the encoded first source.
- PCMPxSTRx's equal-ordered aggregation allows a matching prefix at the
  vector boundary and follows the invalid-element override rules. VEX mask
  forms clear YMM0's upper half; index forms preserve vector state.
- PHMINPOSUW, DPPS/DPPD, MPSADBW, CVTDQ2PD, CVTPD2DQ/CVTTPD2DQ and
  MOVNTDQ have execution paths. Non-temporal vector stores check alignment.
- AVX comparisons implement the 32 predicates' ordered/unordered and
  signaling/quiet distinctions. COMI/UCOMI use their respective NaN rules.
  The covered arithmetic and comparisons handle DAZ, denormal flags, and
  MIN/MAX's post-DAZ operands. Unmasked SIMD exceptions preserve destination
  registers and flags while updating MXCSR.
- FMA subtraction/negative-product forms preserve source NaN signs and
  payloads. ROUND preserves and quiets NaNs, honors DAZ, and handles its
  immediate precision-exception control. VCVTPS2PH records denormal inputs
  when DAZ is clear.
- RCP/RSQRT implement their prescribed signed-zero, denormal, infinity and
  NaN behavior without changing MXCSR. Tiny reciprocal results flush
  independently of MXCSR.FTZ; normal results retain the existing precision.
- Scalar FP, scalar FMA, rounding and widening conversion loads use their
  architectural memory widths instead of unconditionally loading a vector.
  The 128-bit MOVDDUP form reads only its 64-bit memory operand. SSE3
  duplicate instructions and VEX MXCSR instructions check their feature
  prerequisites; VEX MXCSR forms reject reserved encodings.
- AVX2 gathers normalize masks, preserve completed elements across faults,
  and apply address-size truncation before the segment base.
- Illegal LOCK and selected reserved VEX forms are rejected before either
  generic execution or decoded/JIT specialization can cause side effects.
- Near branches use rel32 and 64-bit call operands in long mode despite 66;
  taken 16-bit near branches in compatibility mode truncate EIP correctly.
- FXSAVE/FXRSTOR and XSAVE-family alignment faults propagate as traps.
  Restore validates MXCSR/header fields before committing registers. XSAVE
  preserves unrequested components and header fields; XRSTOR treats x87,
  XMM, MXCSR and YMM-high state independently, including the distinction
  between standard and compacted formats. XGETBV(1) has an execution path,
  and XSAVE feature gating precedes operand faults. FSGSBASE is restricted
  to long mode.

## Reproducible coverage

`zig build test-x64` builds the same guest sources for x86-64
and i386. Each ELF runs directly on physical x86 hardware to establish its
reference output, then runs through seven paths:

1. Native decoded interpreter.
2. Wasm64 interpreter.
3. Eager Wasm64 JIT with SIMD.
4. Threshold-driven Wasm64 JIT.
5. Lowered Wasm32 JIT.
6. Wasm64 JIT on a host refusing Wasm SIMD.
7. Decoded/reference single-instruction lockstep.

Every output and exit status must match the physical CPU. JIT instruction
retirement must also match the Wasm interpreter. Lockstep agreement alone
is not accepted as evidence of architectural correctness.

| Corpus | Named forms per guest mode | Operand/state cases per guest mode |
| --- | ---: | ---: |
| `test/guest/x64/isa-audit.c` | 2,995 | 71,880 |
| `test/guest/x64/fp-audit.c` | 629 | 120,768 |
| Combined x86-64 and i386 | 7,248 mode/form pairs | 385,296 |

The integer corpus combines edge values with deterministic random inputs,
register/memory sources, MMX, SSE, VEX.128/VEX.256, and selected immediate
boundaries. The FP corpus covers all 32 AVX comparison predicates, four
rounding modes, independent DAZ/FTZ settings, NaNs, infinities, signed zeros,
denormals, arithmetic, conversion, COMI/UCOMI, dot products, all FMA3
operation/permutation families, ROUND controls and F16C. String comparisons
exercise all 128 meaningful immediate controls in all four PCMPxSTRx
operations, SSE/VEX and register/memory forms, explicit signed-length edge
values, embedded terminators and vector-boundary partial matches.

Finite results and MXCSR are compared exactly. For DPPS/DPPD only, NaN
payload selection is normalized because the SDM explicitly leaves horizontal
NaN prioritization implementation-dependent. RCP/RSQRT results must pass
explicit special-value assertions and the architectural relative-error
bound; their finite approximations need not equal a particular CPU's bits.

`ed25519test.zig` uses the compiler's existing Ed25519 implementation as a
guest workload. It checks the public keys and signatures from three RFC
8032 vectors, strict and cofactored verification, rejection of corrupted
signatures, and 32 deterministic generated key/message cases. A SHA-512
digest of generated public keys/signatures is compared with the physical
CPU. This covers both guest modes and all seven runners; it is not an
OpenSSH integration test.

The pre-existing packing/broadcast/shift repair was rechecked. The expanded
corpus exposed additional MMX lane and immediate-count errors in the shared
dispatch, which are included in this repair. This independently tests the
same kinds of arithmetic/data movement used by cryptographic code, without
assuming that the earlier successful login established ISA correctness.

The architectural unit tests additionally check protected page boundaries,
precise gather restart state, unmasked FP traps, illegal encodings,
component-isolated XSAVE/XRSTOR, mode-dependent branch widths, MMX tags,
feature gating and the reported VTESTPS encoding.

## Validation environment and commands

2026-11-29: `ssh desktop`, Intel Core Ultra 7 270K Plus, 24 CPUs, Zig 0.16.0,
Node 24.21.0, Binaryen 133. Compilation/builds use that machine; source and
results are transferred with `scp`. The source checkout is isolated from
the existing desktop checkout. The results below were taken on the
separate x86-only build of that time (`-Dkwemu-arch=x64`, `KW_ARCH=x64`,
with i386 tasks); the same checks on the kernel that runs both ISAs
(i386 not yet in it) are now:

```sh
zig build test-x64 -j24
zig build test-x64 -j24 -Dkwemu-atomics=true
zig build test -j24
zig build test -j24 -Dkwemu-atomics=true
JOBS=24 kernel/build.sh kernel
JOBS=24 kernel/build.sh smp
JOBS=24 kernel/build.sh base
zig build install-x64
node test/x64-kernel-audit.mjs
```

The kernel checks use the actual built UP and SMP kernels and `base-test.cpio`:

| Check | Configurations |
| --- | --- |
| kwtest | UP memory32/memory64, each with/without JIT; SMP 2/4 CPUs with JIT; SMP 2 CPUs without JIT |
| abitest | UP memory32/memory64, each with/without JIT; SMP 2 CPUs with/without JIT |
| SMP race checks | Five additional 2-CPU runs of `kwtest -- smp` |

The kernel audit driver runs these 42 checks, writes each console log and
`summary.json` under `vendor/build/x64-audit/kernel/`, and rejects a nonzero
failure count, an unexpected exit or an arbitrary panic.
`test/x64-test.mjs` (`KWEMU_X64_TEST_JOBS`) and `test/x64-kernel-audit.mjs`
(`KWEMU_KERNEL_JOBS`) both default to full host CPU parallelism, with
`test/x64-kernel-audit.mjs` scheduling VMs by guest vCPU budget (`KWEMU_KERNEL_JOBS=1`
for serial execution). Placement timing assertions have failed both with
concurrent host VMs and in serial runs; all failures are retained in the audit
record.

Recorded results on the environment above:

- x64 normal and atomics builds: all 112 guest/runner comparisons and both
  object-import checks pass in each build. Both Wasm JIT unit configurations
  report 25 passed, zero skipped and zero failed.
- A64 normal and atomics builds: the guest, unit and interpreter/JIT
  lockstep checks pass. Each Wasm JIT unit configuration reports 138 passed,
  one expected skip and zero failed; qemu comparison is unavailable.
- UP/SMP kernels and the base test image build successfully. All seven
  full kwtest configurations and six dual-ABI abitest configurations report
  zero failures in the initial matrix. Five additional SMP race repetitions
  and a built-bundle SMP boot pass. After the final repairs, the repeated
  18-case kernel matrix passes 18/18; the rebuilt bundle's SMP kwtest also
  reports zero failures and exits successfully.

Subsequent kernel stress is **not wholly passing**: the concurrent-host
18-case run passes 17, failing one wakeup-placement deadline; a serial
18-case run also passes 17, failing that assertion in full SMP no-JIT
kwtest. Neither failing run reports register, FP, TLS, atomic-operation or
code-coherence corruption. Twenty isolated SMP race runs pass. Comparisons
with an unmodified baseline pass 20/20 for each build with concurrent JIT
VMs, and 20/20 for each build with serial no-JIT SMP-only checks. These
non-reproductions do not establish that the failure is pre-existing or rule
out a regression. Full no-JIT kwtest comparisons additionally pass 12/12
on each build. The placement failure's cause remains unresolved.

Successful x64/ia32 abitest prints zero failures for both ABIs, then exits
PID 1. Linux consequently panics with `Attempted to kill init! exitcode=0`,
and the CLI returns 253. That existing test termination behavior is recorded
separately from the assertion results; an arbitrary panic is not a pass.

## Current verification checkpoint (2026-11-30)

All compilation, builds and execution are on `ssh desktop`, in the isolated
`/home/jeremy/unkernel-isa-audit-20261129` checkout. The local computer is used
for source edits and inspection. No feature is removed, no optimization is
disabled, and no external emulator is used as an execution backend.

- The feature-controlled Intel XED inventory probes 62,914,560 encodings and
  retains 194,147 representatives across 32-bit and 64-bit modes. Its table
  contains 3,308 decoder templates; 3,222 have sampled representatives and
  86 remain explicitly listed. Some templates describe alternative CPU
  encodings or code/stack modes. These are not counted as semantic passes.
  Dispatch comparison reports zero decoder failures, zero length differences
  and zero unclassified illegal-instruction candidates. Intentional UD
  instructions, RSM outside SMM, and Intel-incompatible-mode SYSCALL/SYSRET
  have explicit classifications. XED is an offline decoder reference only.
- The complete normal and atomics x64 matrices after the final repairs pass
  all 196 physical-CPU guest/runner comparisons (`28` x86-64/i386 guests
  across 7 runners), both object-import checks, and all 42 Wasm64 JIT unit
  tests (both with and without host Wasm SIMD). Logs: `audit-logs/final-x64.log`,
  `audit-logs/final-x64-par.log` (40.4s across 24 CPUs), and
  `audit-logs/final-x64-atomics.log`.
- The rebuilt x64 UP/SMP kernels and `base-test.cpio` run through
  `test/x64-kernel-audit.mjs`: the vCPU-budgeted parallel run passes 42/42 in
  9.6s (`audit-logs/final-kernel-par-summary.log`); the serial run passes
  41/42 (`audit-logs/final-kernel-summary.log`), failing the existing
  intermittent `kwtest-smp4` wakeup-placement timing check (`0 away, 60 better
  CPUs named`) with no register, FP, TLS, atomic, or coherence failures.
- A64 normal and atomics regressions pass after the final changes
  (`audit-logs/final-a64.log` and `audit-logs/final-a64-atomics.log`): 77
  guest/runner checks, both object-import checks, and 138 passed / 1 expected
  skip / 0 failed in both `a64` and `a64-nosimd` Wasm64 JIT unit tests. The
  independent qemu-aarch64 oracle is unavailable on desktop.
- The original VTESTPS bytes are tested directly. Independent Ed25519 tests
  cover RFC 8032 vectors and generated/corrupted signatures. The llama CPU
  backend's 115 unary and 30 IQ2_XXS matrix cases passed earlier in UP/SMP with
  JIT on and off. Full CLI/model/browser integration is deferred as requested.

Additional implemented repairs include architectural GP propagation for
noncanonical addresses; fresh kernel/host entropy for RDRAND/RDSEED with
explicit success/failure completion (x64 ABI 6, A64 unchanged); precise SIMD
exception priority; REX.W/66 stack-width priority; privilege and reserved
control/debug-register checks; INT1/INT3 retirement and signal differences;
Linux signal trap/error metadata; descriptor queries, segment caches/limits/rights,
REP partial-progress preservation, and the Linux x64 TLS GDT slots; far
calls/returns and IRET; BOUND/INTO exception classification; Intel SYSCALL mode
restrictions and RCX/R11 effects; x87 pending, rounding, stack, environment,
conversion, constant, and transcendental (`PE`/argument-reduction) semantics;
scalar integer/zero-count shifts; overlength `#GP`, UD0 page-boundary,
`PROT_NONE`, `#AC`, and read-only RMW fault-flag semantics; `POPF` NT and
`WRFSBASE`/`WRGSBASE` canonical checks; `TF` single-stepping; and `MOV/POP SS`/
`LSS` `interrupt_shadow` preservation across `runRef`, kernel `user_mode_loop`,
and JIT `reload()`/`regionSide`. Their focused tests are in the source tree
and the remote `audit-logs` directory.

## Outstanding verification and limits

- Invalid prefix/register combinations, feature-mask combinations, and all
  memory-restart and segmentation states are not exhaustive. An encoding
  inventory is not an ISA completeness percentage.
- Timing and entropy are checked by architectural properties and source
  behavior; random bytes and cycle counts are not compared for equality.
- Kernel runs still exhibit an intermittent SMP `kwtest` wakeup-placement
  timing failure (observed in `kwtest-smp4` during the serial final run,
  though passing in the parallel final run); baseline comparisons and earlier
  failures are preserved, and its cause is not yet established.
- The SMP matrix runs on an x86 host. It does not establish x86 TSO on an
  AArch64 host, every unaligned atomic case, or browser-engine behavior.
- Browser tests were not requested and are not run. Existing browser data
  is preserved. The original Arch llama ELF/model/browser CLI and an actual
  OpenSSH login have not been rerun after the latest repairs.
- The test bundle has no persistent data-disk template. Release, distro,
  persistence and network matrices are not represented by these results.

The final report must distinguish repaired behavior, directly verified
behavior, and these remaining limits; it must not equate sampled coverage
with a proof of every architectural behavior.
