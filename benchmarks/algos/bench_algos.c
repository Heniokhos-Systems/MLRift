#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

static uint64_t time_ns(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000000000ULL + (uint64_t)ts.tv_nsec;
}

static void fill_lcg(uint64_t *buf, size_t n) {
    uint64_t s = 0x123456789ABCDEF1ULL;
    for (size_t i = 0; i < n; i++) {
        s = s * 6364136223846793005ULL + 1442695040888963407ULL;
        buf[i] = s;
    }
}

static int verify_sorted(const uint64_t *buf, size_t n) {
    for (size_t i = 1; i < n; i++) {
        if (buf[i] < buf[i - 1]) return 0;
    }
    return 1;
}

static void insertion_sort(uint64_t *buf, size_t lo, size_t hi) {
    for (size_t i = lo + 1; i <= hi; i++) {
        uint64_t key = buf[i];
        size_t j = i;
        while (j > lo && buf[j - 1] > key) {
            buf[j] = buf[j - 1];
            j--;
        }
        buf[j] = key;
    }
}

static void quicksort(uint64_t *buf, size_t n) {
    if (n < 2) return;
    size_t stk_lo[128], stk_hi[128];
    size_t sp = 0;
    stk_lo[0] = 0;
    stk_hi[0] = n - 1;
    sp = 1;
    while (sp > 0) {
        sp--;
        size_t lo = stk_lo[sp], hi = stk_hi[sp];
        while (hi > lo) {
            if (hi - lo <= 24) {
                insertion_sort(buf, lo, hi);
                break;
            }
            size_t mid = lo + ((hi - lo) >> 1);
            uint64_t a = buf[lo], b = buf[mid], c = buf[hi];
            uint64_t pivot;
            if ((a <= b && b <= c) || (c <= b && b <= a)) pivot = b;
            else if ((b <= a && a <= c) || (c <= a && a <= b)) pivot = a;
            else pivot = c;

            size_t i = lo, j = hi;
            for (;;) {
                while (buf[i] < pivot) i++;
                while (buf[j] > pivot) j--;
                if (i >= j) break;
                uint64_t t = buf[i]; buf[i] = buf[j]; buf[j] = t;
                i++; j--;
            }
            if (j - lo > hi - (j + 1)) {
                stk_lo[sp] = lo; stk_hi[sp] = j; sp++;
                lo = j + 1;
            } else {
                stk_lo[sp] = j + 1; stk_hi[sp] = hi; sp++;
                hi = j;
            }
        }
    }
}

static void sift_down(uint64_t *buf, size_t start, size_t end) {
    size_t root = start;
    uint64_t rval = buf[root];
    for (;;) {
        size_t child = root * 2 + 1;
        if (child >= end) break;
        uint64_t cval = buf[child];
        if (child + 1 < end && buf[child + 1] > cval) {
            child++;
            cval = buf[child];
        }
        if (cval <= rval) break;
        buf[root] = cval;
        root = child;
    }
    buf[root] = rval;
}

static void heapsort(uint64_t *buf, size_t n) {
    if (n < 2) return;
    for (size_t i = n >> 1; i > 0; ) {
        i--;
        sift_down(buf, i, n);
    }
    for (size_t end = n - 1; end > 0; end--) {
        uint64_t top = buf[0];
        buf[0] = buf[end];
        buf[end] = top;
        sift_down(buf, 0, end);
    }
}

static void mergesort(uint64_t *buf, uint64_t *tmp, size_t n) {
    uint64_t *src = buf, *dst = tmp;
    for (size_t width = 1; width < n; width *= 2) {
        for (size_t i = 0; i < n; i += width * 2) {
            size_t left = i;
            size_t mid = i + width; if (mid > n) mid = n;
            size_t right = i + width * 2; if (right > n) right = n;
            size_t a = left, b = mid, k = left;
            while (a < mid && b < right) {
                if (src[a] <= src[b]) dst[k++] = src[a++];
                else dst[k++] = src[b++];
            }
            while (a < mid) dst[k++] = src[a++];
            while (b < right) dst[k++] = src[b++];
        }
        uint64_t *sw = src; src = dst; dst = sw;
    }
    if (src != buf) memcpy(buf, src, n * sizeof(uint64_t));
}

static const uint32_t sha_k[64] = {
    0x428a2f98,0x71374491,0xb5c0fbcf,0xe9b5dba5,0x3956c25b,0x59f111f1,0x923f82a4,0xab1c5ed5,
    0xd807aa98,0x12835b01,0x243185be,0x550c7dc3,0x72be5d74,0x80deb1fe,0x9bdc06a7,0xc19bf174,
    0xe49b69c1,0xefbe4786,0x0fc19dc6,0x240ca1cc,0x2de92c6f,0x4a7484aa,0x5cb0a9dc,0x76f988da,
    0x983e5152,0xa831c66d,0xb00327c8,0xbf597fc7,0xc6e00bf3,0xd5a79147,0x06ca6351,0x14292967,
    0x27b70a85,0x2e1b2138,0x4d2c6dfc,0x53380d13,0x650a7354,0x766a0abb,0x81c2c92e,0x92722c85,
    0xa2bfe8a1,0xa81a664b,0xc24b8b70,0xc76c51a3,0xd192e819,0xd6990624,0xf40e3585,0x106aa070,
    0x19a4c116,0x1e376c08,0x2748774c,0x34b0bcb5,0x391c0cb3,0x4ed8aa4a,0x5b9cca4f,0x682e6ff3,
    0x748f82ee,0x78a5636f,0x84c87814,0x8cc70208,0x90befffa,0xa4506ceb,0xbef9a3f7,0xc67178f2
};

static inline uint32_t ror32(uint32_t x, unsigned n) { return (x >> n) | (x << (32 - n)); }

static uint64_t sha256_bench(const uint8_t *data, size_t nblocks) {
    uint32_t h0 = 0x6a09e667, h1 = 0xbb67ae85, h2 = 0x3c6ef372, h3 = 0xa54ff53a;
    uint32_t h4 = 0x510e527f, h5 = 0x9b05688c, h6 = 0x1f83d9ab, h7 = 0x5be0cd19;
    uint32_t w[64];
    for (size_t blk = 0; blk < nblocks; blk++) {
        const uint8_t *base = data + blk * 64;
        for (int i = 0; i < 16; i++) {
            const uint8_t *p = base + i * 4;
            w[i] = ((uint32_t)p[0] << 24) | ((uint32_t)p[1] << 16) | ((uint32_t)p[2] << 8) | p[3];
        }
        for (int i = 16; i < 64; i++) {
            uint32_t s0 = ror32(w[i - 15], 7) ^ ror32(w[i - 15], 18) ^ (w[i - 15] >> 3);
            uint32_t s1 = ror32(w[i - 2], 17) ^ ror32(w[i - 2], 19) ^ (w[i - 2] >> 10);
            w[i] = w[i - 16] + s0 + w[i - 7] + s1;
        }
        uint32_t a = h0, b = h1, c = h2, d = h3, e = h4, f = h5, g = h6, h = h7;
        for (int i = 0; i < 64; i++) {
            uint32_t S1 = ror32(e, 6) ^ ror32(e, 11) ^ ror32(e, 25);
            uint32_t ch = (e & f) ^ (~e & g);
            uint32_t t1 = h + S1 + ch + sha_k[i] + w[i];
            uint32_t S0 = ror32(a, 2) ^ ror32(a, 13) ^ ror32(a, 22);
            uint32_t maj = (a & b) ^ (a & c) ^ (b & c);
            uint32_t t2 = S0 + maj;
            h = g; g = f; f = e; e = d + t1;
            d = c; c = b; b = a; a = t1 + t2;
        }
        h0 += a; h1 += b; h2 += c; h3 += d;
        h4 += e; h5 += f; h6 += g; h7 += h;
    }
    return (((uint64_t)h0 << 32) | h1) ^ (((uint64_t)h2 << 32) | h3) ^
           (((uint64_t)h4 << 32) | h5) ^ (((uint64_t)h6 << 32) | h7);
}

static uint64_t sieve_bench(size_t limit) {
    uint8_t *flags = (uint8_t *)calloc(limit + 1, 1);
    for (size_t p = 2; p * p <= limit; p++) {
        if (!flags[p]) {
            for (size_t m = p * p; m <= limit; m += p) flags[m] = 1;
        }
    }
    uint64_t cnt = 0;
    for (size_t i = 2; i <= limit; i++) {
        if (!flags[i]) cnt++;
    }
    free(flags);
    return cnt;
}

static uint64_t nqueens_rec(uint64_t all_mask, uint64_t cols, uint64_t d1, uint64_t d2) {
    if (cols == all_mask) return 1;
    uint64_t avail = all_mask & ~(cols | d1 | d2);
    uint64_t cnt = 0;
    while (avail) {
        uint64_t bit = avail & (0ULL - avail);
        avail ^= bit;
        cnt += nqueens_rec(all_mask, cols | bit, (d1 | bit) << 1, (d2 | bit) >> 1);
    }
    return cnt;
}

static uint64_t matmul_bench(size_t n) {
    double *a = (double *)malloc(n * n * sizeof(double));
    double *b = (double *)malloc(n * n * sizeof(double));
    double *c = (double *)calloc(n * n, sizeof(double));
    for (size_t i = 0; i < n; i++) {
        for (size_t j = 0; j < n; j++) {
            a[i * n + j] = (double)(((i * 7 + j * 13) % 97) + 1);
            b[i * n + j] = (double)(((i * 11 + j * 5) % 89) + 1);
        }
    }
    for (size_t i = 0; i < n; i++) {
        for (size_t k = 0; k < n; k++) {
            double aik = a[i * n + k];
            double *crow = c + i * n;
            const double *brow = b + k * n;
            for (size_t j = 0; j < n; j++) {
                crow[j] += aik * brow[j];
            }
        }
    }
    double sum = 0.0;
    for (size_t i = 0; i < n * n; i++) sum += c[i];
    free(a); free(b); free(c);
    return (uint64_t)sum;
}

int main(void) {
    const size_t N = 1000000;
    uint64_t *arr = (uint64_t *)malloc(N * sizeof(uint64_t));
    uint64_t *tmp = (uint64_t *)malloc(N * sizeof(uint64_t));

    fill_lcg(arr, N);
    uint64_t t0 = time_ns();
    quicksort(arr, N);
    uint64_t t1 = time_ns();
    printf("quicksort: %.2f ms ok=%d chk=%llu\n", (t1 - t0) / 1e6, verify_sorted(arr, N),
           (unsigned long long)(arr[0] ^ arr[N / 2] ^ arr[N - 1]));

    fill_lcg(arr, N);
    t0 = time_ns();
    heapsort(arr, N);
    t1 = time_ns();
    printf("heapsort:  %.2f ms ok=%d chk=%llu\n", (t1 - t0) / 1e6, verify_sorted(arr, N),
           (unsigned long long)(arr[0] ^ arr[N / 2] ^ arr[N - 1]));

    fill_lcg(arr, N);
    t0 = time_ns();
    mergesort(arr, tmp, N);
    t1 = time_ns();
    printf("mergesort: %.2f ms ok=%d chk=%llu\n", (t1 - t0) / 1e6, verify_sorted(arr, N),
           (unsigned long long)(arr[0] ^ arr[N / 2] ^ arr[N - 1]));

    free(arr); free(tmp);

    const size_t sha_blocks = 524288;
    uint64_t *sha_buf = (uint64_t *)malloc(sha_blocks * 64);
    for (size_t i = 0; i < sha_blocks * 8; i++) {
        sha_buf[i] = i * 0x9E3779B97F4A7C15ULL + 0x123456789ABCDEF0ULL;
    }
    t0 = time_ns();
    uint64_t chk_s = sha256_bench((const uint8_t *)sha_buf, sha_blocks);
    t1 = time_ns();
    free(sha_buf);
    printf("sha256:    %.2f ms chk=%llu\n", (t1 - t0) / 1e6, (unsigned long long)chk_s);

    t0 = time_ns();
    uint64_t primes = sieve_bench(20000000);
    t1 = time_ns();
    printf("sieve20M:  %.2f ms cnt=%llu\n", (t1 - t0) / 1e6, (unsigned long long)primes);

    t0 = time_ns();
    uint64_t nq = nqueens_rec((1ULL << 13) - 1, 0, 0, 0);
    t1 = time_ns();
    printf("nqueens13: %.2f ms cnt=%llu\n", (t1 - t0) / 1e6, (unsigned long long)nq);

    t0 = time_ns();
    uint64_t mm = matmul_bench(384);
    t1 = time_ns();
    printf("matmul384: %.2f ms chk=%llu\n", (t1 - t0) / 1e6, (unsigned long long)mm);

    return 0;
}
