// SPDX-License-Identifier: MIT
// Copyright (C) 2026 vakharwalad23
// kwtpm: libtpms (TPM 2.0) behind the exports js/core/tpm-engine.ts calls,
// built as a wasm32-wasi reactor by tpm/build.sh. One instance is one TPM:
// libtpms keeps its state in globals.
//
//   kwtpm_alloc, kwtpm_free        buffers the host fills (commands, state blobs)
//   kwtpm_init                     resume from state blobs, or manufacture
//   kwtpm_cmd, kwtpm_rsp           one command; the response stays here
//   kwtpm_dirty                    the permanent state changed since the last call
//   kwtpm_state, kwtpm_state_ptr   the permanent or volatile state blob
//   kwtpm_terminate
//
// The NV callbacks keep libtpms's permanent state ("permall") in memory, so
// libtpms touches no files; the host persists it with kwtpm_state() after a
// command that set the dirty flag.

#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#include <libtpms/tpm_error.h>
#include <libtpms/tpm_library.h>
#include <libtpms/tpm_nvfilename.h>

#define EXPORT(name) __attribute__((export_name(#name)))

static unsigned char *nv;
static uint32_t nv_len;
static int dirty;
static unsigned char *rsp;
static uint32_t rsp_size;
static unsigned char *state;

static TPM_RESULT nv_load(unsigned char **data, uint32_t *length, uint32_t tpm, const char *name)
{
	(void)tpm;
	// TPM_RETRY: no such blob, so that MainInit manufactures a TPM
	if (strcmp(name, TPM_PERMANENT_ALL_NAME) || !nv)
		return TPM_RETRY;
	*data = malloc(nv_len);
	if (!*data)
		return TPM_FAIL;
	memcpy(*data, nv, nv_len);
	*length = nv_len;
	return TPM_SUCCESS;
}

static TPM_RESULT nv_store(const unsigned char *data, uint32_t length, uint32_t tpm, const char *name)
{
	unsigned char *copy;

	(void)tpm;
	// libtpms's TPM 2.0 stores nothing else (the volatile state is the host's to take)
	if (strcmp(name, TPM_PERMANENT_ALL_NAME))
		return TPM_FAIL;
	copy = malloc(length ? length : 1);
	if (!copy)
		return TPM_FAIL;
	memcpy(copy, data, length);
	free(nv);
	nv = copy;
	nv_len = length;
	dirty = 1;
	return TPM_SUCCESS;
}

static TPM_RESULT nv_delete(uint32_t tpm, const char *name, TPM_BOOL must_exist)
{
	(void)tpm;
	if (strcmp(name, TPM_PERMANENT_ALL_NAME) || !nv)
		return must_exist ? TPM_FAIL : TPM_SUCCESS;
	free(nv);
	nv = NULL;
	nv_len = 0;
	return TPM_SUCCESS;
}

EXPORT(kwtpm_alloc) void *kwtpm_alloc(uint32_t n)
{
	return malloc(n ? n : 1);
}

EXPORT(kwtpm_free) void kwtpm_free(void *p)
{
	free(p);
}

// With `perm`, the TPM resumes from it (and from `vol` if given, which
// carries the state TPM2_Startup made); the host sends TPM2_Startup itself
// when it gives no `vol`. Without, MainInit manufactures a TPM with
// `profile` (libtpms's JSON, e.g. {"Name":"default-v1"}), or with libtpms's
// default profile when it is empty.
EXPORT(kwtpm_init) int kwtpm_init(const char *profile, uint32_t profile_len, const uint8_t *perm, uint32_t perm_len,
	const uint8_t *vol, uint32_t vol_len)
{
	static struct libtpms_callbacks cbs = {
		.sizeOfStruct = sizeof(cbs),
		.tpm_nvram_loaddata = nv_load,
		.tpm_nvram_storedata = nv_store,
		.tpm_nvram_deletename = nv_delete,
	};
	TPM_RESULT rc;
	char *p;

	rc = TPMLIB_ChooseTPMVersion(TPMLIB_TPM_VERSION_2);
	if (!rc)
		rc = TPMLIB_RegisterCallbacks(&cbs);
	if (rc)
		return rc;
	if (perm_len) {
		rc = TPMLIB_SetState(TPMLIB_STATE_PERMANENT, perm, perm_len);
		if (!rc && vol_len)
			rc = TPMLIB_SetState(TPMLIB_STATE_VOLATILE, vol, vol_len);
	} else if (profile_len) {
		p = malloc(profile_len + 1);
		if (!p)
			return TPM_SIZE;
		memcpy(p, profile, profile_len);
		p[profile_len] = 0;
		rc = TPMLIB_SetProfile(p);
		free(p);
	}
	if (rc)
		return rc;
	return TPMLIB_MainInit();
}

EXPORT(kwtpm_cmd) int kwtpm_cmd(const uint8_t *cmd, uint32_t len)
{
	uint32_t n = 0;
	// TPMLIB_Process takes a non-const command; the host's copy is scratch
	TPM_RESULT rc = TPMLIB_Process(&rsp, &n, &rsp_size, (unsigned char *)cmd, len);

	return rc ? -(int)rc : (int)n;
}

EXPORT(kwtpm_rsp) const uint8_t *kwtpm_rsp(void)
{
	return rsp;
}

EXPORT(kwtpm_dirty) int kwtpm_dirty(void)
{
	int d = dirty;

	dirty = 0;
	return d;
}

EXPORT(kwtpm_state) int kwtpm_state(int kind)
{
	unsigned char *b = NULL;
	uint32_t n = 0;
	TPM_RESULT rc;

	if (kind != 0 && kind != 1)
		return -TPM_BAD_PARAMETER;
	rc = TPMLIB_GetState(kind ? TPMLIB_STATE_VOLATILE : TPMLIB_STATE_PERMANENT, &b, &n);
	if (rc)
		return -(int)rc;
	free(state);
	state = b;
	return (int)n;
}

EXPORT(kwtpm_state_ptr) const uint8_t *kwtpm_state_ptr(void)
{
	return state;
}

EXPORT(kwtpm_terminate) void kwtpm_terminate(void)
{
	TPMLIB_Terminate();
	free(nv);
	free(rsp);
	free(state);
	nv = rsp = state = NULL;
	nv_len = rsp_size = 0;
	dirty = 0;
}
