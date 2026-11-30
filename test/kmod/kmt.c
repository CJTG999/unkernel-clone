// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Pooya Parsa <pooya@pi0.io>
// A guest program for test/kmod.test.ts (test/kmod/build.sh builds it):
//
//   kmt pin CPU PROGRAM [ARG...]   run PROGRAM on CPU only (the base shell has no taskset)
//   kmt init FILE [PARAMS] [LEN]   load FILE with init_module(2): its first LEN bytes, or all
//   kmt finit FILE [PARAMS]        load FILE with finit_module(2)
//
// A failed system call prints its errno's text and exits 1.
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <sched.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <unistd.h>

static int fail(const char *what)
{
	fprintf(stderr, "kmt: %s: %s\n", what, strerror(errno));
	return 1;
}

int main(int argc, char **argv)
{
	if (argc >= 4 && !strcmp(argv[1], "pin")) {
		cpu_set_t set;

		CPU_ZERO(&set);
		CPU_SET(atoi(argv[2]), &set);
		if (sched_setaffinity(0, sizeof(set), &set))
			return fail("sched_setaffinity");
		execvp(argv[3], argv + 3);
		fail("exec");
		return 127;
	}
	if (argc >= 3 && (!strcmp(argv[1], "init") || !strcmp(argv[1], "finit"))) {
		const char *params = argc > 3 ? argv[3] : "";
		int fd = open(argv[2], O_RDONLY | O_CLOEXEC);
		struct stat st;

		if (fd < 0)
			return fail(argv[2]);
		if (!strcmp(argv[1], "finit")) {
			if (syscall(SYS_finit_module, fd, params, 0))
				return fail("finit_module");
			return 0;
		}
		if (fstat(fd, &st))
			return fail("fstat");
		size_t len = argc > 4 ? strtoul(argv[4], NULL, 0) : (size_t)st.st_size;
		char *buf = malloc(st.st_size ? st.st_size : 1);

		if (!buf || read(fd, buf, st.st_size) != st.st_size)
			return fail("read");
		if (syscall(SYS_init_module, buf, len, params))
			return fail("init_module");
		return 0;
	}
	fprintf(stderr, "usage: kmt pin CPU PROGRAM [ARG...] | kmt init FILE [PARAMS] [LEN] | kmt finit FILE [PARAMS]\n");
	return 2;
}
