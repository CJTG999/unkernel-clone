// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Pooya Parsa <pooya@pi0.io>
// Test module (test/kmod.test.ts): kmt_host.c with a host import no host
// has; on SMP, loaded from another CPU, it is CPU 0's host that refuses it.
#define KMT_NO_SUCH_IMPORT
#include "kmt_host.c"
