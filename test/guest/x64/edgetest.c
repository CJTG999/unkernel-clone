#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/mman.h>

static int check_cpuid_v3(void) {
    uint32_t eax, ebx, ecx, edx;
    __asm__ volatile("cpuid" : "=a"(eax), "=b"(ebx), "=c"(ecx), "=d"(edx) : "a"(1), "c"(0));
    uint32_t need1_c = (1U << 0) | (1U << 1) | (1U << 9) | (1U << 12) | (1U << 13) | (1U << 19) | (1U << 20) | (1U << 22) | (1U << 23) | (1U << 25) | (1U << 26) | (1U << 27) | (1U << 28) | (1U << 29) | (1U << 30);
    if ((ecx & need1_c) != need1_c) return 0;
    __asm__ volatile("cpuid" : "=a"(eax), "=b"(ebx), "=c"(ecx), "=d"(edx) : "a"(7), "c"(0));
    uint32_t need7_b = (1U << 0) | (1U << 3) | (1U << 5) | (1U << 8) | (1U << 18) | (1U << 29);
    if ((ebx & need7_b) != need7_b) return 0;
    __asm__ volatile("cpuid" : "=a"(eax), "=b"(ebx), "=c"(ecx), "=d"(edx) : "a"(0x80000001U), "c"(0));
    if ((ecx & (1U << 5)) == 0) return 0;
    return 1;
}

int main(void) {
    uint32_t xeax, xedx;
    __asm__ volatile("xgetbv" : "=a"(xeax), "=d"(xedx) : "c"(0));
    printf("cpuid_v3=%d xcr0_has_7=%d\n", check_cpuid_v3(), (xeax & 7) == 7 ? 1 : 0);

    uint8_t *p = mmap(NULL, 8192, PROT_READ | PROT_WRITE | PROT_EXEC, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    if (p == MAP_FAILED) return 1;

    uint8_t *cross = p + 4096 - 2;
    cross[0] = 0xb8;
    cross[1] = 0x78;
    cross[2] = 0x56;
    cross[3] = 0x34;
    cross[4] = 0x12;
    cross[5] = 0xc3;
    uint32_t (*fn_cross)(void) = (uint32_t (*)(void))cross;
    printf("cross_page=%08x\n", fn_cross());

    uint8_t *smc = p;
    smc[0] = 0xb8;
    smc[1] = 0x01;
    smc[2] = 0x00;
    smc[3] = 0x00;
    smc[4] = 0x00;
    smc[5] = 0xc3;
    uint32_t (*fn_smc)(void) = (uint32_t (*)(void))smc;
    uint32_t r1 = fn_smc();
    smc[1] = 0x02;
    uint32_t r2 = fn_smc();
    printf("smc=%u,%u\n", r1, r2);
    return 0;
}
