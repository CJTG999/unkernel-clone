#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 Pooya Parsa <pooya@pi0.io>
# Build the test modules of test/kmod.test.ts (test/kmod/*.c, Kbuild) as
# external modules of a kernel with loadable modules (kernel/build.sh
# modules), through Kbuild as any module is built: modpost, then the wasm
# link, the lowering and kwko (arch/wasm/Makefile.modfinal), into
# OUT/NAME.ko. Also OUT/kmt, the test's guest program (test/kmod/kmt.c;
# aarch64, static; zig cc, $ZIG).
#
#   test/kmod/build.sh KOUT OUT     KOUT: e.g. vendor/build/kernel-mod
#
#   KSRC=dir      the kernel tree KOUT was built from (default vendor/src/linux-wasm-kernel)
#   WASM_OPT=path wasm-opt with --table64-lowering (default vendor/toolchain/binaryen/bin/wasm-opt)
set -euo pipefail
root="$(cd "$(dirname "$0")/../.." && pwd)"
[ $# -eq 2 ] || { echo "usage: $0 KOUT OUT" >&2; exit 2; }
kout="$(realpath "$1")"
out="$(realpath -m "$2")"
ksrc="$(realpath "${KSRC:-$root/vendor/src/linux-wasm-kernel}")"
wasm_opt="${WASM_OPT:-$root/vendor/toolchain/binaryen/bin/wasm-opt}"
grep -q '^CONFIG_MODULES=y' "$kout/.config" 2>/dev/null ||
	{ echo "$0: $kout is not a kernel with CONFIG_MODULES (kernel/build.sh modules)" >&2; exit 1; }
[ -f "$kout/Module.symvers" ] || { echo "$0: no $kout/Module.symvers: build its modules first" >&2; exit 1; }
mkdir -p "$out"
make -s -C "$ksrc" O="$kout" ARCH=wasm LLVM="$root/kernel/tools/fake-llvm/" \
	REAL_LLVM="$root/vendor/toolchain/bin/" CROSS_COMPILE=wasm64-unknown-unknown- \
	HOSTCC=gcc WASM_OPT="$wasm_opt" M="$root/test/kmod" MO="$out" -j"$(nproc)" modules
"${ZIG:-zig}" cc -target aarch64-linux-musl -mcpu=generic -static -O2 -s -o "$out/kmt" "$root/test/kmod/kmt.c"
echo "$out: $(ls "$out" | grep -c '\.ko$') modules"
