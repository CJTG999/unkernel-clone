#include <stdint.h>
#include <stdio.h>
#include <string.h>

int main(void) {
    uint64_t __attribute__((aligned(32))) y0[4] = { 0x1111111111111111ULL, 0x2222222222222222ULL, 0xdeadbeefcafebabeULL, 0x0123456789abcdefULL };
    uint64_t __attribute__((aligned(32))) y1[4] = { 0x0102030405060708ULL, 0x1112131415161718ULL, 0, 0 };
    uint64_t __attribute__((aligned(32))) out[4] = { 0 };
    __asm__ volatile("vmovdqa %1, %%ymm0; vmovdqa %2, %%ymm1; paddq %%xmm1, %%xmm0; vmovdqa %%ymm0, %0; vzeroupper"
                     : "=m"(out) : "m"(y0), "m"(y1) : "ymm0", "ymm1");
    printf("sse_preserves_hi=%016llx:%016llx:%016llx:%016llx\n",
           (unsigned long long)out[0], (unsigned long long)out[1], (unsigned long long)out[2], (unsigned long long)out[3]);

    uint8_t s1[16] = "hello world 123";
    uint8_t s2[16] = "world";
    int idx = 0;
    uint64_t cf = 0;
    __asm__ volatile("movdqu %2, %%xmm0; movdqu %3, %%xmm1; pcmpistri $0x0c, %%xmm1, %%xmm0; pushfq; popq %1"
                     : "=c"(idx), "=r"(cf) : "m"(s2), "m"(s1) : "xmm0", "xmm1", "cc");
    printf("pcmpistri=%d cf=%llu\n", idx, (unsigned long long)(cf & 1));

    uint8_t __attribute__((aligned(16))) pmask[16] = { 0 };
    __asm__ volatile("movdqu %1, %%xmm0; movdqu %2, %%xmm1; pcmpistrm $0x08, %%xmm1, %%xmm0; movdqa %%xmm0, %0"
                     : "=m"(pmask) : "m"(s2), "m"(s1) : "xmm0", "xmm1", "cc");
    printf("pcmpistrm=%02x%02x\n", pmask[0], pmask[1]);

    uint32_t old_mxcsr = 0, new_mxcsr = 0x1f80 | (2 << 13);
    float fa = 1.0f, fb = 3.0f, fc = 0.0f;
    __asm__ volatile("stmxcsr %0; ldmxcsr %1; divss %3, %2; movss %2, %4; ldmxcsr %0"
                     : "=&m"(old_mxcsr), "+m"(new_mxcsr), "+x"(fa), "+x"(fb), "=m"(fc) : : "memory");
    uint32_t fbits = 0;
    memcpy(&fbits, &fc, 4);
    printf("mxcsr_div=%08x\n", fbits);
    return 0;
}
