#ifndef KW_EMU_X64_H
#define KW_EMU_X64_H

#ifdef __KERNEL__
#include <linux/types.h>
#else
#include <stdint.h>
#endif

#ifdef __cplusplus
extern "C" {
#endif

#define KW_ABI_VERSION 5

struct kw_x64_st {
	uint64_t sig;
	uint16_t exp;
	uint16_t _pad[3];
};

struct kw_regs {
	uint64_t gpr[16];
	uint64_t rip;
	uint64_t rflags;
	uint64_t orig_rax;
	uint64_t fs_base;
	uint64_t gs_base;
	uint16_t cs;
	uint16_t ss;
	uint16_t ds;
	uint16_t es;
	uint16_t fs;
	uint16_t gs;
	uint32_t is_compat;
	uint32_t tls_base[3];
	uint32_t tls_limit[3];
	uint32_t tls_flags[3];
	uint32_t mxcsr;
	uint64_t xcr0;
	uint16_t fpu_cw;
	uint16_t fpu_sw;
	uint16_t fpu_tw;
	uint16_t fpu_fop;
	uint64_t fpu_rip;
	uint64_t fpu_rdp;
	struct kw_x64_st st[8];
	uint64_t ymm[16][4] __attribute__((aligned(32)));
} __attribute__((aligned(32)));

enum kw_event_kind {
	KW_EV_BUDGET = 0,
	KW_EV_SYSCALL = 1,
	KW_EV_FAULT = 2,
	KW_EV_ILLEGAL = 3,
	KW_EV_BREAKPOINT = 4,
	KW_EV_MISALIGNED = 5,
	KW_EV_INTERRUPT = 6,
	KW_EV_FPE = 7,
	KW_EV_GPF = 8,
};

#define KW_SYSCALL_64       0
#define KW_SYSCALL_INT80    1
#define KW_SYSCALL_SYSENTER 2
#define KW_SYSCALL_COMPAT   3

#define KW_FPE_INTDIV 1
#define KW_FPE_INTOVF 2
#define KW_FPE_FLT    3

enum kw_access {
	KW_ACCESS_READ = 0,
	KW_ACCESS_WRITE = 1,
	KW_ACCESS_EXEC = 2,
};

struct kw_event {
	uint32_t kind;
	uint32_t access;
	uint64_t addr;
	uint64_t insn;
};

#define KW_CPU_SIZE (9 * 1024 * 1024)

struct kw_cpu {
	uint64_t phys_base;
	uint64_t pgd;
	const volatile uint32_t *irq_pending;
	uint64_t budget;
	uint64_t icount;
	struct kw_event ev;
	uint32_t jit_busy;
	uint32_t flush_all;
};

void kw_cpu_init(struct kw_cpu *cpu);
uint32_t kw_run(struct kw_cpu *cpu, struct kw_regs *regs);
void kw_set_pgd(struct kw_cpu *cpu, uint64_t pgd);
void kw_flush_tlb_all(struct kw_cpu *cpu);
void kw_flush_tlb_range(struct kw_cpu *cpu, uint64_t start, uint64_t end);
void kw_clear_reservation(struct kw_cpu *cpu);
uint32_t kw_abi_version(void);

#define KW_X64_ISA_SSE3      (1ULL << 0)
#define KW_X64_ISA_PCLMULQDQ (1ULL << 1)
#define KW_X64_ISA_SSSE3     (1ULL << 2)
#define KW_X64_ISA_FMA       (1ULL << 3)
#define KW_X64_ISA_CX16      (1ULL << 4)
#define KW_X64_ISA_SSE4_1    (1ULL << 5)
#define KW_X64_ISA_SSE4_2    (1ULL << 6)
#define KW_X64_ISA_MOVBE     (1ULL << 7)
#define KW_X64_ISA_POPCNT    (1ULL << 8)
#define KW_X64_ISA_AES       (1ULL << 9)
#define KW_X64_ISA_XSAVE     (1ULL << 10)
#define KW_X64_ISA_AVX       (1ULL << 11)
#define KW_X64_ISA_F16C      (1ULL << 12)
#define KW_X64_ISA_RDRAND    (1ULL << 13)
#define KW_X64_ISA_BMI1      (1ULL << 14)
#define KW_X64_ISA_AVX2      (1ULL << 15)
#define KW_X64_ISA_BMI2      (1ULL << 16)
#define KW_X64_ISA_RDSEED    (1ULL << 17)
#define KW_X64_ISA_SHA       (1ULL << 18)
#define KW_X64_ISA_LZCNT     (1ULL << 19)
#define KW_X64_ISA_LAHF_LM   (1ULL << 20)
#define KW_X64_ISA_XSAVEOPT  (1ULL << 21)
#define KW_X64_ISA_XSAVEC    (1ULL << 22)
#define KW_X64_ISA_FSGSBASE  (1ULL << 23)
#define KW_X64_ISA_IA32      (1ULL << 24)

uint64_t kw_isa_supported(void);
uint64_t kw_set_isa(struct kw_cpu *cpu, uint64_t isa);
void kw_host_reset(struct kw_cpu *cpu);

#ifdef __cplusplus
}
#endif

#endif
