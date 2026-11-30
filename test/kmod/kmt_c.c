// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Pooya Parsa <pooya@pi0.io>
// Test module (test/kmod.test.ts): weak symbols nobody defines resolve to 0,
// and a constructor runs before init (the kernel calls the module's
// __wasm_call_ctors, which arch/wasm/Makefile.modfinal exports).
#include <linux/module.h>
#include <linux/init.h>

extern int kmt_weak_fn(void) __attribute__((weak));
extern int kmt_weak_data __attribute__((weak));

static int kmt_c_ctor_ran;

static void __attribute__((constructor)) kmt_c_ctor(void)
{
	kmt_c_ctor_ran++;
}

static int __init kmt_c_init(void)
{
	pr_info("kmt_c: weak fn %d data %d, constructor ran %d\n",
		kmt_weak_fn != NULL, &kmt_weak_data != NULL, kmt_c_ctor_ran);
	return 0;
}

static void __exit kmt_c_exit(void)
{
}

module_init(kmt_c_init);
module_exit(kmt_c_exit);
MODULE_LICENSE("GPL");
MODULE_DESCRIPTION("test module: weak symbols and a constructor");
