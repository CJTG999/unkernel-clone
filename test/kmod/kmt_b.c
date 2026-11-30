// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Pooya Parsa <pooya@pi0.io>
// Test module B (test/kmod/build.sh; test/kmod.test.ts): imports from module
// A a function it calls (env), a function whose address it takes (GOT.func)
// and a variable (GOT.mem), and hands a function of its own to the kernel.
#include <linux/module.h>
#include <linux/init.h>
#include <linux/proc_fs.h>
#include <linux/seq_file.h>
#include "kmt.h"

/* A's function as a pointer, initialised by B's data relocations. */
static int (*kmt_b_add)(int, int) = kmt_a_add;

static int kmt_b_show(struct seq_file *m, void *v)
{
	int direct = kmt_a_add(2, 3);
	int indirect = kmt_b_add(4, 5);

	seq_printf(m, "kmt_b direct=%d indirect=%d counter=%d same=%d\n",
		   direct, indirect, kmt_a_counter, kmt_b_add == kmt_a_add);
	return 0;
}

static int __init kmt_b_init(void)
{
	if (!proc_create_single("kmt_b", 0444, NULL, kmt_b_show))
		return -ENOMEM;
	pr_info("kmt_b: init, counter %d\n", kmt_a_counter);
	return 0;
}

static void __exit kmt_b_exit(void)
{
	remove_proc_entry("kmt_b", NULL);
}

module_init(kmt_b_init);
module_exit(kmt_b_exit);
MODULE_LICENSE("GPL");
MODULE_DESCRIPTION("test module B: uses kmt_a");
