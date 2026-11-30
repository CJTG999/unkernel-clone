#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 vakharwalad23
# Build kwtpm, the TPM 2.0 engine: libtpms (TPM 2.0 only) on a slim OpenSSL
# libcrypto, with the glue in kwtpm.c, as one wasm32-wasi (preview 1)
# reactor that js/core/tpm-engine.ts runs. Everything is built with zig cc
# (Zig 0.16 bundles clang and wasi-libc); libtpms longjmps into its failure
# mode, which wasm exception handling carries.
#
#   tpm/build.sh [source|openssl|libtpms|module|all]   (default: all)
#
#   source    OpenSSL $OPENSSL_VERSION (pins.sh), fetched and checked, into
#             vendor/src/tpm-openssl-$OPENSSL_VERSION; libtpms $LIBTPMS_TAG into
#             vendor/src/tpm-libtpms, branch kw-wasm = the tag + tpm/patches/libtpms/*.patch
#   openssl   libcrypto, static (vendor/build/tpm/openssl, installed into
#             vendor/build/tpm/sysroot)
#   libtpms   libtpms, static (vendor/build/tpm/libtpms, installed there too)
#   module    kwtpm.c linked against both, then wasm-opt -Oz:
#             vendor/build/tpm/kwtpm.wasm
#
# Re-running resumes: a configured build is configured again only when its
# options change. An existing kw-wasm branch is never re-applied (rename or
# delete it to re-apply the series); a commit there is exported with
#   git -C vendor/src/tpm-libtpms format-patch -N -o "$PWD/tpm/patches/libtpms" $LIBTPMS_COMMIT..kw-wasm
#
# Check the module with `node --test test/tpm-engine.test.ts`.
#
# Environment:
#   KW_BUILD=dir   the outputs go to dir/tpm (as kernel/build.sh)
#   ZIG=path       Zig 0.16 (default: zig on PATH)
#   WASM_OPT=path  wasm-opt (default: vendor/toolchain/binaryen, then PATH);
#                  without one the module is left as linked, about 20% larger
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
. "$here/../kernel/tools/env.sh"   # root, vendor, build, zig, fetch_verified, need_zig
. "$here/pins.sh"

ossl_src="$vendor/src/tpm-openssl-$OPENSSL_VERSION"
tpms_src="$vendor/src/tpm-libtpms"
out="$build/tpm"
sys="$out/sysroot/usr/local"
jobs="$(nproc)"

# signal(), clock(), mmap() and getpid(), which OpenSSL calls, come from
# wasi-libc's emulation libraries.
wasi_defs=(-D_WASI_EMULATED_SIGNAL -D_WASI_EMULATED_PROCESS_CLOCKS -D_WASI_EMULATED_MMAN -D_WASI_EMULATED_GETPID)
wasi_libs=(-lwasi-emulated-signal -lwasi-emulated-process-clocks -lwasi-emulated-mman -lwasi-emulated-getpid)
# the file names in libtpms's assert() messages name no local directory
cflags=(-Oz -ffunction-sections -fdata-sections "-ffile-prefix-map=$root/=")

# OpenSSL without the algorithms and protocols libtpms never calls (it uses
# AES, Camellia, 3DES, SHA-1/2, bignum and EC, ECDSA, RSA, SSKDF and the
# DRBG): the module is 38% smaller.
ossl_slim=(no-argon2 no-aria no-bf no-blake2 no-cast no-chacha no-cmac no-cmp no-cms
	no-comp no-ct no-dgram no-dh no-dsa no-ec2m no-ecx no-err no-filenames no-gost
	no-http no-idea no-md2 no-md4 no-mdc2 no-ml-dsa no-ml-kem no-ocb no-ocsp
	no-poly1305 no-psk no-quic no-rc2 no-rc4 no-rc5 no-rfc3779 no-rmd160 no-scrypt
	no-seed no-siphash no-siv no-slh-dsa no-sm2 no-sm3 no-sm4 no-srp no-srtp no-ssl
	no-tls no-dtls no-ts no-whirlpool no-legacy no-multiblock no-nextprotoneg)

need() {
	local t
	for t in "$@"; do
		command -v "$t" >/dev/null || { echo "$t not found (needed by tpm/build.sh)" >&2; exit 1; }
	done
}

# configured DIR STAMP: true if DIR was configured with STAMP; a different
# STAMP empties DIR, so that it is configured afresh.
configured() {
	local dir="$1" stamp="$2"
	if [ -f "$dir/Makefile" ] && [ "$(cat "$dir/kw-config" 2>/dev/null)" = "$stamp" ]; then
		return 0
	fi
	rm -rf "$dir"
	mkdir -p "$dir"
	return 1
}

# git_am DIR PATCH...: as in kernel/build.sh.
git_am() {
	local dir="$1"
	shift
	if ! git -C "$dir" -c user.name=unkernel -c user.email=unkernel@localhost am -q "$@"; then
		git -C "$dir" am --abort || true
		echo "patches did not apply in $dir" >&2
		return 1
	fi
}

prepare_source() {
	need curl tar git sha256sum
	if [ ! -f "$ossl_src/Configure" ]; then
		local tarball="$vendor/downloads/openssl-$OPENSSL_VERSION.tar.gz"
		fetch_verified "$OPENSSL_URL" "$tarball" "$OPENSSL_SHA256"
		rm -rf "$ossl_src.tmp"
		mkdir -p "$ossl_src.tmp"
		tar -xzf "$tarball" -C "$ossl_src.tmp" --strip-components=1
		mv "$ossl_src.tmp" "$ossl_src"
	fi
	if [ ! -e "$tpms_src/.git" ]; then
		mkdir -p "$vendor/src"
		rm -rf "$tpms_src.tmp"
		git -c advice.detachedHead=false clone -q --depth 1 --branch "$LIBTPMS_TAG" "$LIBTPMS_REPO" "$tpms_src.tmp"
		if [ "$(git -C "$tpms_src.tmp" rev-parse HEAD)" != "$LIBTPMS_COMMIT" ]; then
			echo "libtpms $LIBTPMS_TAG is not $LIBTPMS_COMMIT; refusing to build it" >&2
			exit 1
		fi
		mv "$tpms_src.tmp" "$tpms_src"
	fi
	if ! git -C "$tpms_src" rev-parse -q --verify kw-wasm >/dev/null; then
		git -C "$tpms_src" checkout -q --detach "$LIBTPMS_COMMIT"
		git_am "$tpms_src" "$here"/patches/libtpms/*.patch
		git -C "$tpms_src" checkout -q -b kw-wasm
	fi
	local npatch ncommit
	npatch=$(ls "$here"/patches/libtpms/*.patch | wc -l)
	ncommit=$(git -C "$tpms_src" rev-list --count "$LIBTPMS_COMMIT..kw-wasm")
	if [ "$npatch" != "$ncommit" ]; then
		echo "warning: kw-wasm in $tpms_src has $ncommit commits on $LIBTPMS_TAG, tpm/patches/libtpms has $npatch patches" >&2
	fi
}

# wcc: zig cc for wasm32-wasi, with wasm exception handling for setjmp and
# longjmp when compiling only. With -mexception-handling at link time zig
# rebuilds wasi-libc with it, which fails (clang 21: "undefined tag symbol
# cannot be weak"); configure's test programs link through CC too.
write_wcc() {
	need_zig
	mkdir -p "$out/bin"
	cat >"$out/bin/wcc.tmp" <<-EOF
		#!/bin/sh
		for a in "\$@"; do
		  [ "\$a" = -c ] && exec "$zig" cc -target wasm32-wasi -mexception-handling -mllvm -wasm-enable-sjlj "\$@"
		done
		exec "$zig" cc -target wasm32-wasi "\$@"
	EOF
	chmod +x "$out/bin/wcc.tmp"
	mv "$out/bin/wcc.tmp" "$out/bin/wcc"
}

build_openssl() {
	need perl make
	need_zig
	local b="$out/openssl"
	# --prefix stays /usr/local and the install goes through DESTDIR: libcrypto
	# keeps the prefix in its default paths, which then name no build directory.
	local opts=(linux-generic32 --libdir=lib --with-rand-seed=getrandom
		no-asm no-threads no-shared no-sock no-dso no-engine no-ui-console no-afalgeng
		no-async no-autoload-config no-module no-tests no-apps no-docs -static
		"${ossl_slim[@]}")
	# no secure heap: it needs mlock
	local cf="${cflags[*]} ${wasi_defs[*]} -DOPENSSL_NO_SECURE_MEMORY"
	if ! configured "$b" "$zig ${opts[*]} $cf"; then
		(cd "$b" && CC="$zig cc -target wasm32-wasi" AR="$zig ar" RANLIB="$zig ranlib" CFLAGS="$cf" \
			perl "$ossl_src/Configure" "${opts[@]}")
		printf '%s' "$zig ${opts[*]} $cf" >"$b/kw-config"
	fi
	make -C "$b" -j"$jobs" build_libs
	if [ "$b/libcrypto.a" -nt "$sys/lib/libcrypto.a" ]; then
		make -C "$b" install_dev DESTDIR="$out/sysroot"
	fi
	ls -l "$sys/lib/libcrypto.a"
}

build_libtpms() {
	need make autoreconf automake libtoolize
	write_wcc
	local b="$out/libtpms"
	[ -x "$tpms_src/configure" ] || (cd "$tpms_src" && NOCONFIGURE=1 ./autogen.sh)
	local opts=(--host=wasm32-unknown-wasi --with-tpm2 --without-tpm1 --with-openssl
		--disable-shared --enable-static --disable-hardening)
	local cf="${cflags[*]} ${wasi_defs[*]} -Wno-error"
	local stamp
	stamp="$zig ${opts[*]} $cf $(git -C "$tpms_src" rev-parse HEAD)"
	if ! configured "$b" "$stamp"; then
		(cd "$b" && "$tpms_src/configure" "${opts[@]}" \
			CC="$out/bin/wcc" AR="$zig ar" RANLIB="$zig ranlib" CFLAGS="$cf" \
			CPPFLAGS="-I$sys/include" LDFLAGS="-L$sys/lib" LIBS="${wasi_libs[*]}")
		printf '%s' "$stamp" >"$b/kw-config"
	fi
	make -C "$b" -j"$jobs"
	if [ "$b/src/.libs/libtpms.a" -nt "$sys/lib/libtpms.a" ]; then
		make -C "$b" install DESTDIR="$out/sysroot"
	fi
	ls -l "$sys/lib/libtpms.a"
}

find_wasm_opt() {
	local w
	for w in "${WASM_OPT:-}" "$vendor/toolchain/binaryen/bin/wasm-opt" "$(command -v wasm-opt || true)"; do
		if [ -n "$w" ] && [ -x "$w" ]; then
			echo "$w"
			return
		fi
	done
}

build_module() {
	write_wcc
	local o="$out/obj" libdir wasm_opt
	mkdir -p "$o"
	# zig's prebuilt wasi-libc has no setjmp runtime (it is built without
	# exception handling): compile wasi-libc's own.
	libdir="$("$zig" env | sed -n 's/^ *\.lib_dir = "\(.*\)",$/\1/p')"
	"$out/bin/wcc" -Oz -c "$libdir/libc/wasi/libc-top-half/musl/src/setjmp/wasm32/rt.c" -o "$o/sjlj_rt.o"
	"$zig" cc -target wasm32-wasi "${cflags[@]}" -std=gnu11 -Wall -Wextra -I"$sys/include" -c "$here/kwtpm.c" -o "$o/kwtpm.o"
	# 64 KiB of stack (zig's default is 16 MiB): libtpms keeps its big
	# buffers in globals and OpenSSL on the heap.
	"$zig" cc -target wasm32-wasi -mexec-model=reactor -Oz -s \
		"$o/kwtpm.o" "$o/sjlj_rt.o" "$sys/lib/libtpms.a" "$sys/lib/libcrypto.a" "${wasi_libs[@]}" \
		-Wl,-z,stack-size=65536 -o "$o/kwtpm.wasm"
	wasm_opt="$(find_wasm_opt)"
	if [ -n "$wasm_opt" ]; then
		"$wasm_opt" -Oz --enable-exception-handling --enable-bulk-memory --enable-sign-ext \
			--enable-nontrapping-float-to-int --enable-mutable-globals --enable-multivalue \
			--enable-reference-types --strip-debug --strip-producers \
			"$o/kwtpm.wasm" -o "$out/kwtpm.wasm.tmp"
	else
		echo "warning: no wasm-opt (kernel/build.sh binaryen, or set WASM_OPT): kwtpm.wasm is not optimized" >&2
		cp "$o/kwtpm.wasm" "$out/kwtpm.wasm.tmp"
	fi
	mv "$out/kwtpm.wasm.tmp" "$out/kwtpm.wasm"
	echo "$out/kwtpm.wasm: $(stat -c %s "$out/kwtpm.wasm") bytes"
}

case "${1:-all}" in
source) prepare_source ;;
openssl) prepare_source; build_openssl ;;
libtpms) prepare_source; build_openssl; build_libtpms ;;
module | all) prepare_source; build_openssl; build_libtpms; build_module ;;
*) sed -n '2,/^set -e/p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2 ;;
esac
