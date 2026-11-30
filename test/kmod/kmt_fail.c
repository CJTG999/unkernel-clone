// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Pooya Parsa <pooya@pi0.io>
// Test module (test/kmod.test.ts): its init fails, so the loader frees it.
#include <linux/module.h>
#include <linux/init.h>

static int kmt_fail_data = 7;

static int __init kmt_fail_init(void)
{
	pr_info("kmt_fail: init returns -EINVAL (data %d)\n", kmt_fail_data);
	return -EINVAL;
}

module_init(kmt_fail_init);
MODULE_LICENSE("GPL");
MODULE_DESCRIPTION("test module: an init that fails");
