# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 vakharwalad23
# Pinned inputs of the TPM engine (build.sh), sourced.
#
# OpenSSL 3.5 (LTS): only libcrypto is built, for libtpms. The hash is the
# one OpenSSL publishes next to the release tarball.
OPENSSL_VERSION=3.5.9
OPENSSL_URL="https://github.com/openssl/openssl/releases/download/openssl-$OPENSSL_VERSION/openssl-$OPENSSL_VERSION.tar.gz"
OPENSSL_SHA256=603f5602e2eef00d77fbd429d34dcd5822bb301757a1bc9cdb24c670f1eb859a
# libtpms 0.10.2: the tag and the commit it must resolve to; the series in
# tpm/patches/libtpms/ goes on top (branch kw-wasm).
LIBTPMS_REPO=https://github.com/stefanberger/libtpms.git
LIBTPMS_TAG=v0.10.2
LIBTPMS_COMMIT=03ff2481e133540be3b3ffe3daa1483d2a73d967
