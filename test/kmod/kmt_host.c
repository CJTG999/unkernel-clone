// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Pooya Parsa <pooya@pi0.io>
// Test module (test/kmod.test.ts): a driver of a host device imports the
// host's unkernel.* functions itself; they answer on CPU 0 only, so on SMP
// it calls them through kw_host_call(), as the kernel's drivers do.
#include <linux/module.h>
#include <linux/init.h>
#include <asm/wasm.h>

#ifndef KMT_NO_SUCH_IMPORT
static long kmt_host_size(void *unused)
{
	return wasm_driver_console_size();
}
#else
/* kmt_nohost: an import no host has, which its load must refuse. */
u32 wasm_kmt_no_such_import(void) __unkernel_import(wasm_kmt_no_such_import);

static long kmt_host_size(void *unused)
{
	return wasm_kmt_no_such_import();
}
#endif

static int __init kmt_host_init(void)
{
	long size;

#ifdef CONFIG_SMP
	size = kw_host_call(kmt_host_size, NULL);
#else
	size = kmt_host_size(NULL);
#endif
	pr_info("kmt_host: console %ldx%ld from the host\n", size & 0xffff, size >> 16);
	return 0;
}

static void __exit kmt_host_exit(void)
{
}

module_init(kmt_host_init);
module_exit(kmt_host_exit);
MODULE_LICENSE("GPL");
#ifndef KMT_NO_SUCH_IMPORT
MODULE_DESCRIPTION("test module: a host import");
#else
MODULE_DESCRIPTION("test module: a host import no host has");
#endif
