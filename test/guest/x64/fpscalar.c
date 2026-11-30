// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Gabriel Pérez
// fpscalar [reps]: scalar SSE float (addss/subss/mulss/divss, the sd forms, their VEX and memory forms, movss/movsd) on edge values,
// printing each result and MXCSR. The cases repeat in a loop long enough for the emulator's JIT to compile it, so
// its fast path (native wasm float when MXCSR allows) is checked against the CPU, including the cases it must refuse:
// PE clear, denormals, overflow, underflow, NaN, division by zero, exact zeros, and other rounding modes.
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static const uint32_t f32s[] = { 0x3f800000, 0x40490fdb, 0xbf000000, 0x00000000, 0x80000000, 0x00000001, 0x00800000,
  0x7f7fffff, 0x7f800000, 0xff800000, 0x7fc00000, 0x7fa00000, 0x3eaaaaab, 0x4b000001, 0x0d800000, 0x72000000 };
static const uint64_t f64s[] = { 0x3ff0000000000000, 0x400921fb54442d18, 0xbfe0000000000000, 0, 0x8000000000000000,
  1, 0x0010000000000000, 0x7fefffffffffffff, 0x7ff0000000000000, 0xfff0000000000000, 0x7ff8000000000000,
  0x7ff4000000000000, 0x3fd5555555555555, 0x4330000000000001, 0x1000000000000000, 0x6000000000000000 };
#define N 16

static inline uint32_t getcsr(void) { uint32_t m; __asm__ volatile("stmxcsr %0" : "=m"(m)); return m; }
static inline void setcsr(uint32_t m) { __asm__ volatile("ldmxcsr %0" : : "m"(m)); }

// one f32 op, register form (legacy and VEX) and memory form, and the movss load/store around them
#define OP32(ins, vins) \
  static uint64_t ins##_32(uint32_t a, uint32_t b, uint32_t *out, uint32_t *mem) { \
    uint32_t r, v, w; __asm__ volatile("movss %3, %%xmm1\n movss %4, %%xmm2\n " #ins " %%xmm2, %%xmm1\n movss %%xmm1, %0\n" \
      #vins " %%xmm2, %%xmm1, %%xmm3\n movss %%xmm3, %1\n movss %3, %%xmm4\n " #ins " %4, %%xmm4\n movss %%xmm4, %2" \
      : "=m"(r), "=m"(v), "=m"(w) : "m"(a), "m"(b) : "xmm1", "xmm2", "xmm3", "xmm4"); \
    *out = v; *mem = w; return r; }
#define OP64(ins, vins) \
  static uint64_t ins##_64(uint64_t a, uint64_t b, uint64_t *out, uint64_t *mem) { \
    uint64_t r, v, w; __asm__ volatile("movsd %3, %%xmm1\n movsd %4, %%xmm2\n " #ins " %%xmm2, %%xmm1\n movsd %%xmm1, %0\n" \
      #vins " %%xmm2, %%xmm1, %%xmm3\n movsd %%xmm3, %1\n movsd %3, %%xmm4\n " #ins " %4, %%xmm4\n movsd %%xmm4, %2" \
      : "=m"(r), "=m"(v), "=m"(w) : "m"(a), "m"(b) : "xmm1", "xmm2", "xmm3", "xmm4"); \
    *out = v; *mem = w; return r; }
OP32(addss, vaddss) OP32(subss, vsubss) OP32(mulss, vmulss) OP32(divss, vdivss)
OP64(addsd, vaddsd) OP64(subsd, vsubsd) OP64(mulsd, vmulsd) OP64(divsd, vdivsd)

// the merge rules: movss/movsd between registers keep the upper lanes; a load zeroes them; VEX takes them from vvvv
static void merges(void) {
  static const uint32_t a[4] = { 1, 2, 3, 4 }, b[4] = { 5, 6, 7, 8 }; uint32_t o[6][4];
  __asm__ volatile("movups %6, %%xmm1\n movups %7, %%xmm2\n movss %%xmm2, %%xmm1\n movups %%xmm1, %0\n"
    "movups %6, %%xmm1\n movsd %%xmm2, %%xmm1\n movups %%xmm1, %1\n"
    "movups %6, %%xmm1\n movss %7, %%xmm1\n movups %%xmm1, %2\n"
    "movups %6, %%xmm1\n movsd %7, %%xmm1\n movups %%xmm1, %3\n"
    "vmovss %%xmm2, %%xmm2, %%xmm1\n movups %6, %%xmm1\n vmovss %%xmm2, %%xmm1, %%xmm3\n movups %%xmm3, %4\n"
    "movups %6, %%xmm1\n addss %%xmm2, %%xmm1\n movups %%xmm1, %5\n"
    : "=m"(o[0]), "=m"(o[1]), "=m"(o[2]), "=m"(o[3]), "=m"(o[4]), "=m"(o[5]) : "m"(a), "m"(b) : "xmm1", "xmm2", "xmm3");
  for (int i = 0; i < 6; i++) printf("merge %d: %x %x %x %x\n", i, o[i][0], o[i][1], o[i][2], o[i][3]);
}

int main(int argc, char **argv) {
  int reps = argc > 1 ? atoi(argv[1]) : 400;
  // MXCSR: the default with PE clear first, then each rounding mode, FTZ and DAZ
  static const uint32_t csrs[] = { 0x1f80, 0x1f80, 0x3f80, 0x5f80, 0x7f80, 0x9f80, 0x1fc0 };
  uint64_t h = 1469598103934665603ull;
  merges();
  for (int rep = 0; rep < reps; rep++) {
    for (unsigned c = 0; c < sizeof csrs / sizeof *csrs; c++) {
      for (int i = 0; i < N; i++) for (int j = 0; j < N; j++) {
        uint64_t r[24]; uint32_t v32, m32; uint64_t v64, m64; int n = 0;
        // c == 0: flags cleared before every op (PE clear); otherwise sticky across the row
        if (c == 0 || j == 0) setcsr(csrs[c]);
#define R32(f) r[n++] = f##_32(f32s[i], f32s[j], &v32, &m32), r[n++] = v32 | (uint64_t)m32 << 32, r[n++] = getcsr(); \
          if (c == 0) setcsr(csrs[c]);
#define R64(f) r[n++] = f##_64(f64s[i], f64s[j], &v64, &m64), r[n++] = v64, r[n++] = m64 ^ getcsr(); \
          if (c == 0) setcsr(csrs[c]);
        R32(addss) R32(subss) R32(mulss) R32(divss) R64(addsd) R64(subsd) R64(mulsd) R64(divsd)
        for (int k = 0; k < n; k++) { h ^= r[k]; h *= 1099511628211ull; }
        if (rep == 0) {
          printf("%x %2d %2d:", csrs[c], i, j);
          for (int k = 0; k < n; k++) printf(" %llx", (unsigned long long)r[k]);
          printf("\n");
        }
      }
    }
    if (rep == 0 || rep == reps - 1) printf("rep %d hash %016llx\n", rep, (unsigned long long)h);
  }
  setcsr(0x1f80);
  return 0;
}
