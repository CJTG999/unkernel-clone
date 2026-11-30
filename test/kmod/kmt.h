/* SPDX-License-Identifier: GPL-2.0-or-later */
/* Copyright (C) 2026 Pooya Parsa <pooya@pi0.io> */
/* What test module A exports to B (test/kmod/kmt_a.c, kmt_b.c). */
#ifndef KMT_H
#define KMT_H
extern int kmt_a_counter;
int kmt_a_add(int a, int b);
#endif
