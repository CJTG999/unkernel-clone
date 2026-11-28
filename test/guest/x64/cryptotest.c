#include <stdint.h>
#include <stdio.h>

int main(void) {
    uint64_t __attribute__((aligned(16))) state[2] = { 0x0011223344556677ULL, 0x8899aabbccddeeffULL };
    uint64_t __attribute__((aligned(16))) key[2] = { 0x0f0e0d0c0b0a0908ULL, 0x0706050403020100ULL };
    uint64_t __attribute__((aligned(16))) out[2] = { 0 };
    __asm__ volatile("movdqa %1, %%xmm0; movdqa %2, %%xmm1; aesenc %%xmm1, %%xmm0; aesenclast %%xmm1, %%xmm0; aesdec %%xmm1, %%xmm0; aesdeclast %%xmm1, %%xmm0; aesimc %%xmm0, %%xmm0; aeskeygenassist $1, %%xmm0, %%xmm0; movdqa %%xmm0, %0"
                     : "=m"(out) : "m"(state), "m"(key) : "xmm0", "xmm1");
    printf("aes=%016llx:%016llx\n", (unsigned long long)out[0], (unsigned long long)out[1]);

    uint64_t __attribute__((aligned(16))) pcl[2] = { 0 };
    __asm__ volatile("movdqa %1, %%xmm0; movdqa %2, %%xmm1; pclmulqdq $0x11, %%xmm1, %%xmm0; movdqa %%xmm0, %0"
                     : "=m"(pcl) : "m"(state), "m"(key) : "xmm0", "xmm1");
    printf("pclmul=%016llx:%016llx\n", (unsigned long long)pcl[0], (unsigned long long)pcl[1]);

    uint64_t __attribute__((aligned(16))) sha1_a[2] = { 0x0123456789abcdefULL, 0xfedcba9876543210ULL };
    uint64_t __attribute__((aligned(16))) sha1_b[2] = { 0x1111222233334444ULL, 0x5555666677778888ULL };
    uint64_t __attribute__((aligned(16))) sha1_o[2] = { 0 };
    __asm__ volatile("movdqa %1, %%xmm0; movdqa %2, %%xmm1; sha1rnds4 $1, %%xmm1, %%xmm0; sha1nexte %%xmm1, %%xmm0; sha1msg1 %%xmm1, %%xmm0; sha1msg2 %%xmm1, %%xmm0; movdqa %%xmm0, %0"
                     : "=m"(sha1_o) : "m"(sha1_a), "m"(sha1_b) : "xmm0", "xmm1");
    printf("sha1=%016llx:%016llx\n", (unsigned long long)sha1_o[0], (unsigned long long)sha1_o[1]);

    uint64_t __attribute__((aligned(16))) sha2_o[2] = { 0 };
    __asm__ volatile("movdqa %1, %%xmm0; movdqa %2, %%xmm1; movdqa %2, %%xmm2; sha256rnds2 %%xmm2, %%xmm1; sha256msg1 %%xmm1, %%xmm2; sha256msg2 %%xmm1, %%xmm2; movdqa %%xmm2, %0"
                     : "=m"(sha2_o) : "m"(sha1_a), "m"(sha1_b) : "xmm0", "xmm1", "xmm2");
    printf("sha256=%016llx:%016llx\n", (unsigned long long)sha2_o[0], (unsigned long long)sha2_o[1]);
    return 0;
}
