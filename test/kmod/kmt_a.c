// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Pooya Parsa <pooya@pi0.io>
// Test module A (test/kmod/build.sh; test/kmod.test.ts): a module that the
// kernel calls through function pointers (proc_ops, an IPI callback), that
// calls the kernel and takes the address of kernel functions in a static
// initializer (GOT.func, data relocations), keeps .data and .bss, has a
// parameter, and exports a function and a variable to module B.
#include <linux/module.h>
#include <linux/init.h>
#include <linux/proc_fs.h>
#include <linux/seq_file.h>
#include <linux/slab.h>
#include <linux/smp.h>
#include <linux/atomic.h>
#include <linux/cpumask.h>
#include "kmt.h"

int kmt_a_counter = 1000;		/* .data, imported by B (GOT.mem) */
static unsigned int kmt_a_calls;	/* .bss */
static const int kmt_a_magic = 0x4b4d5441;	/* .rodata */
static char *kmt_a_buf;			/* kmalloc'd at init */
static atomic_t kmt_a_hits[NR_CPUS];	/* .bss: module code run on each CPU */
static int kmt_a_param = 7;
module_param_named(param, kmt_a_param, int, 0444);

/* Called by B through its import of a module function. */
int kmt_a_add(int a, int b)
{
	kmt_a_counter += a + b;
	return a + b;
}
EXPORT_SYMBOL(kmt_a_add);
EXPORT_SYMBOL(kmt_a_counter);

/* Run by every CPU through on_each_cpu(): the same table index on each instance. */
static void kmt_a_ipi(void *info)
{
	atomic_inc(&kmt_a_hits[smp_processor_id()]);
}

static int kmt_a_show(struct seq_file *m, void *v)
{
	int cpu;

	kmt_a_calls++;
	on_each_cpu(kmt_a_ipi, NULL, 1);
	seq_printf(m, "kmt_a calls=%u magic=%#x counter=%d buf=%s cpu=%d\n",
		   kmt_a_calls, kmt_a_magic, kmt_a_counter, kmt_a_buf,
		   raw_smp_processor_id());
	seq_puts(m, "kmt_a hits");
	for_each_online_cpu(cpu)
		seq_printf(m, " %d:%d", cpu, atomic_read(&kmt_a_hits[cpu]));
	seq_putc(m, '\n');
	return 0;
}

static int kmt_a_open(struct inode *inode, struct file *file)
{
	return single_open(file, kmt_a_show, NULL);
}

/* Its own functions and the kernel's, in a static initializer. */
static const struct proc_ops kmt_a_ops = {
	.proc_open = kmt_a_open,
	.proc_read = seq_read,
	.proc_lseek = seq_lseek,
	.proc_release = single_release,
};

static int __init kmt_a_init(void)
{
	kmt_a_buf = kstrdup("kmalloc-ok", GFP_KERNEL);
	if (!kmt_a_buf)
		return -ENOMEM;
	if (!proc_create("kmt_a", 0444, NULL, &kmt_a_ops)) {
		kfree(kmt_a_buf);
		return -ENOMEM;
	}
	pr_info("kmt_a: init on cpu %d, magic %#x, bss %u, param %d\n",
		raw_smp_processor_id(), kmt_a_magic, kmt_a_calls, kmt_a_param);
	return 0;
}

static void __exit kmt_a_exit(void)
{
	remove_proc_entry("kmt_a", NULL);
	kfree(kmt_a_buf);
	pr_info("kmt_a: exit\n");
}

module_init(kmt_a_init);
module_exit(kmt_a_exit);
MODULE_LICENSE("GPL");
MODULE_DESCRIPTION("test module A: called by the kernel, used by kmt_b");
