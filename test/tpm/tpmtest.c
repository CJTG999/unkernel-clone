// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 vakharwalad23
// kwtpm's guest side of test/tpm.test.ts: raw TPM 2.0 commands on
// /dev/tpm0 or /dev/tpmrm0 (the kernel's resource manager), so the test
// needs no TSS in the guest.
//
//   tpmtest wait SECONDS          until /dev/tpmrm0 exists
//   tpmtest caps                  GetCapability(properties-fixed): family, revision, manufacturer
//   tpmtest random N              GetRandom(N), hex
//   tpmtest extend PCR HEX        PCR_Extend(sha256)
//   tpmtest pcr PCR               PCR_Read(sha256), hex
//   tpmtest hold FILE             CreatePrimary (ECC P-256, owner) under the RM, "held", then once
//                                 FILE exists ReadPublic of it: "public ok" (a snapshot restored
//                                 meanwhile must keep the object)
//   tpmtest persist HANDLE        CreatePrimary and EvictControl to HANDLE (0x81......)
//   tpmtest public HANDLE         ReadPublic of HANDLE: "public ok"
// TPMTEST_DEV=/dev/tpm0 for the raw device, TPMTEST_CPU=N to run on CPU N.
// Every command prints "rc 0x..." for a TPM error and exits 1.

#define _GNU_SOURCE
#include <errno.h>
#include <sched.h>
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static uint8_t cmd[4096], rsp[4096];
static size_t clen;
static const char *dev = "/dev/tpmrm0";

static void u8(uint8_t v) { cmd[clen++] = v; }
static void u16(uint16_t v) { u8(v >> 8); u8(v); }
static void u32(uint32_t v) { u16(v >> 16); u16(v); }
static uint32_t get32(const uint8_t *p) { return (uint32_t)p[0] << 24 | p[1] << 16 | p[2] << 8 | p[3]; }
static uint16_t get16(const uint8_t *p) { return p[0] << 8 | p[1]; }

static void begin(uint16_t tag, uint32_t cc)
{
	clen = 0;
	u16(tag);
	u32(0);
	u32(cc);
}

/* An empty password session (TPM_RS_PW). */
static void pw_session(void)
{
	u32(9);
	u32(0x40000009);
	u16(0);
	u8(0);
	u16(0);
}

static size_t transact(int fd)
{
	cmd[2] = clen >> 24, cmd[3] = clen >> 16, cmd[4] = clen >> 8, cmd[5] = clen;
	if (write(fd, cmd, clen) != (ssize_t)clen) {
		printf("FAIL write: %s\n", strerror(errno));
		exit(1);
	}
	ssize_t n = read(fd, rsp, sizeof(rsp));
	if (n < 10) {
		printf("FAIL read: %zd %s\n", n, n < 0 ? strerror(errno) : "short");
		exit(1);
	}
	uint32_t rc = get32(rsp + 6);
	if (rc) {
		printf("rc 0x%x\n", rc);
		exit(1);
	}
	return n;
}

static int open_dev(void)
{
	int fd = open(dev, O_RDWR);
	if (fd < 0) {
		printf("FAIL open %s: %s\n", dev, strerror(errno));
		exit(1);
	}
	return fd;
}

static void hex(const uint8_t *p, size_t n)
{
	for (size_t i = 0; i < n; i++)
		printf("%02x", p[i]);
	printf("\n");
}

static void caps(int fd)
{
	begin(0x8001, 0x17a);
	u32(6);		/* TPM_CAP_TPM_PROPERTIES */
	u32(0x100);	/* TPM_PT_FIXED */
	u32(64);
	transact(fd);
	uint32_t count = get32(rsp + 15);
	char family[5] = "", manufacturer[5] = "";
	uint32_t revision = 0;
	for (uint32_t i = 0; i < count; i++) {
		const uint8_t *p = rsp + 19 + 8 * i;
		uint32_t prop = get32(p), v = get32(p + 4);
		char s[5] = { v >> 24, v >> 16, v >> 8, v, 0 };
		if (prop == 0x100)
			memcpy(family, s, 5);
		else if (prop == 0x102)
			revision = v;
		else if (prop == 0x105)
			memcpy(manufacturer, s, 5);
	}
	printf("family %s revision %u manufacturer %s\n", family, revision, manufacturer);
}

static uint32_t create_primary(int fd)
{
	begin(0x8002, 0x131);
	u32(0x40000001);	/* TPM_RH_OWNER */
	pw_session();
	u16(4); u16(0); u16(0);	/* inSensitive: no auth, no data */
	size_t at = clen;
	u16(0);			/* inPublic size, below */
	u16(0x0023);		/* TPM_ALG_ECC */
	u16(0x000b);		/* nameAlg SHA-256 */
	u32(0x00030072);	/* fixedTPM fixedParent sensitiveDataOrigin userWithAuth restricted decrypt */
	u16(0);			/* authPolicy */
	u16(0x0006); u16(128); u16(0x0043);	/* AES-128-CFB */
	u16(0x0010);		/* scheme NULL */
	u16(0x0003);		/* NIST P-256 */
	u16(0x0010);		/* kdf NULL */
	u16(0); u16(0);		/* unique */
	size_t len = clen - at - 2;
	cmd[at] = len >> 8, cmd[at + 1] = len;
	u16(0);			/* outsideInfo */
	u32(0);			/* creationPCR */
	transact(fd);
	return get32(rsp + 10);
}

static void read_public(int fd, uint32_t h)
{
	begin(0x8001, 0x173);
	u32(h);
	transact(fd);
	printf("public ok\n");
}

int main(int argc, char **argv)
{
	setvbuf(stdout, NULL, _IOLBF, 0);
	if (argc < 2)
		return 2;
	if (getenv("TPMTEST_DEV"))
		dev = getenv("TPMTEST_DEV");
	if (getenv("TPMTEST_CPU")) {
		cpu_set_t set;
		CPU_ZERO(&set);
		CPU_SET(atoi(getenv("TPMTEST_CPU")), &set);
		if (sched_setaffinity(0, sizeof(set), &set)) {
			printf("FAIL affinity: %s\n", strerror(errno));
			return 1;
		}
	}
	if (!strcmp(argv[1], "wait") && argc > 2) {
		for (int i = atoi(argv[2]) * 10; i > 0; i--) {
			if (!access(dev, F_OK)) {
				printf("present\n");
				return 0;
			}
			usleep(100000);
		}
		printf("FAIL no %s\n", dev);
		return 1;
	}
	int fd = open_dev();
	if (!strcmp(argv[1], "caps")) {
		caps(fd);
	} else if (!strcmp(argv[1], "random") && argc > 2) {
		begin(0x8001, 0x17b);
		u16(atoi(argv[2]));
		transact(fd);
		hex(rsp + 12, get16(rsp + 10));
	} else if (!strcmp(argv[1], "extend") && argc > 3) {
		const char *h = argv[3];
		if (strlen(h) != 64)
			return 2;
		begin(0x8002, 0x182);
		u32(atoi(argv[2]));
		pw_session();
		u32(1);
		u16(0x000b);
		for (int i = 0; i < 32; i++) {
			unsigned b;
			sscanf(h + 2 * i, "%2x", &b);
			u8(b);
		}
		transact(fd);
		printf("extended\n");
	} else if (!strcmp(argv[1], "pcr") && argc > 2) {
		int pcr = atoi(argv[2]);
		begin(0x8001, 0x17e);
		u32(1);
		u16(0x000b);
		u8(3);
		u8(pcr < 8 ? 1 << pcr : 0);
		u8(pcr >= 8 && pcr < 16 ? 1 << (pcr - 8) : 0);
		u8(pcr >= 16 ? 1 << (pcr - 16) : 0);
		transact(fd);
		/* updateCounter, pcrSelectionOut (count, alg, size, 3 bytes), digest count, size, digest */
		const uint8_t *d = rsp + 10 + 4 + 4 + 2 + 1 + 3 + 4;
		hex(d + 2, get16(d));
	} else if (!strcmp(argv[1], "hold") && argc > 2) {
		uint32_t h = create_primary(fd);
		printf("held 0x%x\n", h);
		while (access(argv[2], F_OK))
			usleep(100000);
		read_public(fd, h);
	} else if (!strcmp(argv[1], "persist") && argc > 2) {
		uint32_t h = create_primary(fd);
		begin(0x8002, 0x120);	/* EvictControl */
		u32(0x40000001);
		u32(h);
		pw_session();
		u32(strtoul(argv[2], NULL, 0));
		transact(fd);
		printf("persisted\n");
	} else if (!strcmp(argv[1], "public") && argc > 2) {
		read_public(fd, strtoul(argv[2], NULL, 0));
	} else {
		return 2;
	}
	return 0;
}
