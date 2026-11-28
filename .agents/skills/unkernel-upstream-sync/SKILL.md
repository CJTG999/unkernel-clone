---
name: unkernel-upstream-sync
description: Standard operating procedure for syncing upstream pithings/unkernel commits into the JeremySu0818/unkernel x64-main fork, preserving AArch64 isolation, updating linux-x64 patches, running full x86-64/i386/A64 regression tests, publishing a fork release, and updating the pinned release in arch.jeremysu0818.github.io.
---

# Unkernel Upstream Sync SOP

This skill defines the exact workflow for syncing upstream `pithings/unkernel` changes into `JeremySu0818/unkernel` (`x64-main`) while keeping the x86-64 + i386 (`IA32_EMULATION`) emulator and kernel patches clean, minimal-conflict, and fully verified.

## 1. Repository & Branch Architecture

- **Remotes**:
  - `upstream`: `https://github.com/pithings/unkernel.git`
  - `origin`: `https://github.com/JeremySu0818/unkernel.git`
- **Branches**:
  - `main`: Clean fast-forward mirror of `upstream/main`. Never commit fork-only changes directly to `main`.
  - `x64-main`: Default branch of `JeremySu0818/unkernel`, containing the `src/x64/` frontend, `kernel/patches/linux-x64/`, `.github/workflows/release-x64.yml`, and this skill.
- **Isolation Rules**:
  - Do NOT delete or rewrite `src/a64/` or `kernel/patches/linux/` or `.github/workflows/release.yml`.
  - Keep `src/emu/kwemu.zig`, `src/emu/jitcore.zig`, and `build.zig` changes strictly ISA-neutral (target-selected via `-Dkwemu-arch=x64` / `KW_ARCH=x64`), minimizing merge surface with upstream.
  - Keep `include/kw_emu_x64.h` separated from `include/kw_emu.h` wherever possible, or keep shared contract bumps synchronized with `KW_ABI_VERSION`.

## 2. Pre-Sync Audit

Fetch upstream and inspect what changed before merging:

```sh
git fetch upstream
git checkout main
git merge --ff-only upstream/main
git push origin main

git log --oneline x64-main..main
git diff --stat x64-main...main
```

Check specifically for changes in these high-impact areas:

1. **Contract & Shared Core**:
   - `include/kw_emu.h` (`KW_ABI_VERSION`, `struct kw_regs`, `KW_ISA_*`, `kw_run` semantics)
   - `src/emu/kwemu.zig`, `src/emu/jitcore.zig`, `src/emu/mmu.zig`, `src/cpu/`
   - `build.zig`, `build.zig.zon`
2. **Kernel & Drivers**:
   - `kernel/build.sh` (`LINUX_BASE`, `LLVM_TAG`, `LLVM_COMMIT`, `BINARYEN_VERSION`)
   - `kernel/patches/linux/` (generic patches, `arch/wasm`, `kwnet`, `kwblk`, `kwvsock`, `kwvirtio`, SMP, parking, snapshot)
   - `kernel/patches/llvm/`
3. **Guest & SDK**:
   - `guest/base/` (`kwbox.c`, `kwtest.c`, `abitest.c`, `pins.sh`, `build.sh`)
   - `js/` host interfaces (`kw_host_jit_*`, `kw_cpu_*`, `distros.json`, `bundle.mjs`)

## 3. Merge into `x64-main`

1. Switch to `x64-main` and merge `main`:
   ```sh
   git checkout x64-main
   git merge --no-ff main
   ```
2. Resolve any conflicts strictly on the minimal ISA-neutral touchpoints (`build.zig`, `src/emu/kwemu.zig`, `src/emu/jitcore.zig`, `kernel/build.sh`, `guest/base/build.sh`). Never overwrite upstream `src/a64/` or `kernel/patches/linux/` changes.
3. If `KW_ABI_VERSION` changed upstream in `include/kw_emu.h`, synchronize `include/kw_emu_x64.h` and `arch/wasm/include/asm/kw_emu.h` in `kernel/patches/linux-x64/`.
4. If `LLVM_TAG` / `LLVM_COMMIT` or `kernel/patches/llvm/` changed upstream, rebuild `vendor/toolchain`:
   ```sh
   rm -rf vendor/src/llvm22 vendor/build/lld22
   ZIG="$PWD/vendor/toolchain/zig/zig" kernel/build.sh toolchain
   ```

## 4. Rebase & Refresh `kernel/patches/linux-x64/`

Whenever `LINUX_BASE` or `kernel/patches/linux/` changes upstream:

1. Rebuild/update the upstream base kernel branch `kw-arm64-user` in `vendor/src/linux-wasm-kernel` (or a dedicated worktree):
   ```sh
   rm -rf vendor/src/linux-wasm-kernel
   KSRC="$PWD/vendor/src/linux-wasm-kernel"
   ```
2. Apply `kernel/patches/linux/*.patch` onto `LINUX_BASE` to form `kw-arm64-user`, then rebase the `linux-x64` patch series onto `kw-arm64-user` in a clean branch `kw-x64-user`:
   ```sh
   git -C vendor/src/linux-wasm-kernel checkout -b kw-x64-user kw-arm64-user
   git -C vendor/src/linux-wasm-kernel am "$PWD"/kernel/patches/linux-x64/*.patch
   ```
3. Resolve any conflicts on `arch/wasm/` or shared drivers (`kwnet`, `kwblk`, `kwvsock`, SMP, parking), ensuring `arch/wasm/include/asm/kw_emu.h` and `kw_emu_x64.h` match `include/`.
4. Re-export `kernel/patches/linux-x64/` cleanly with `-N`:
   ```sh
   rm -f kernel/patches/linux-x64/*.patch
   git -C vendor/src/linux-wasm-kernel format-patch -N -o "$PWD/kernel/patches/linux-x64" kw-arm64-user..kw-x64-user
   ```
5. Verify a clean worktree applies both `linux/*.patch` and `linux-x64/*.patch` without errors.

## 5. Mandatory Regression Gate

Before committing or tagging a synced release, ALL of the following must pass:

1. **Prerequisites & AArch64 Baseline**:
   ```sh
   ZIG="$PWD/vendor/toolchain/zig/zig"
   "$ZIG" build -Dkwemu-jit=true
   "$ZIG" build test
   ```
2. **x86-64 + i386 Emulator & JIT**:
   ```sh
   "$ZIG" build -Dkwemu-arch=x64 -Dkwemu-jit=true
   "$ZIG" build test -Dkwemu-arch=x64
   ```
   - `kwemu-harness` and `kwemu-harness-jit.wasm` (including `threshold=1` and lockstep/fuzz) must be 100% bit-for-bit identical to native x86-64 hardware with `jit.failed == 0`.
3. **x64 UP & SMP Kernel + Guest ABI**:
   ```sh
   KW_ARCH=x64 kernel/build.sh kernel
   KW_ARCH=x64 kernel/build.sh smp
   KW_ARCH=x64 kernel/build.sh base
   ```
   - Run `kwtest`, `abitest`, and `abitest32` on both `--cpus 1` and `--cpus 4` with 0 failures.
4. **Upstream Sync Commit**:
   Commit with Conventional Commits (`chore(sync): merge upstream <tag/sha> into x64-main` + body summarizing synced commits, ABI checks, and test results) and push `x64-main` to `origin`.

## 6. Release & Downstream Pin Update (`arch.jeremysu0818.github.io`)

1. **Version Naming**: `v<upstream-tag>-x64.<seq>` (e.g. `v0.2.0-261127-3b71fa5-x64.1`). Increment `<seq>` when releasing multiple fork revisions on the same upstream tag; reset `<seq>` to `1` when advancing to a new upstream tag.
2. **Publish Fork Release**:
   - Trigger `.github/workflows/release-x64.yml` via `workflow_dispatch` (with `release=true`) or push tag `v<upstream-tag>-x64.<seq>` on `x64-main`.
   - Verify the GitHub Release contains `unkernel.wasm`, `unkernel-up.wasm`, `unkernel-smp.wasm`, and `SHA256SUMS`.
3. **Update `arch.jeremysu0818.github.io`**:
   - Update the pinned release tag and `SHA-256` checksum in `/home/jeremy/dev/proj/Jeremy/arch.jeremysu0818.github.io/scripts/build-engine.sh`.
   - Rebuild the Arch root image, verify boot/benchmarks/32+64-bit coexistence and `npm run quality`, then commit and push.
