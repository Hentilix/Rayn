#include <inttypes.h>
#include <stdio.h>
#include <stdlib.h>

enum { N = 200000 };

static uint64_t mix(uint64_t x) {
    uint64_t z = x + UINT64_C(0x9e3779b97f4a7c15);
    z = (z ^ (z >> 30)) * UINT64_C(0xbf58476d1ce4e5b9);
    z = (z ^ (z >> 27)) * UINT64_C(0x94d049bb133111eb);
    return z ^ (z >> 31);
}

static int64_t median(int64_t a, int64_t b, int64_t c) {
    if (a < b) return b < c ? b : (a < c ? c : a);
    return a < c ? a : (b < c ? c : b);
}

static void swap(int64_t *a, int64_t *b) {
    int64_t x = *a;
    *a = *b;
    *b = x;
}

static void sift(int64_t *v, size_t n, size_t root) {
    while (root < n / 2) {
        size_t child = root * 2 + 1;
        if (child + 1 < n && v[child] < v[child + 1]) child++;
        if (v[root] >= v[child]) break;
        swap(v + root, v + child);
        root = child;
    }
}

static void intro(int64_t *v, size_t n, int depth) {
    while (n > 16) {
        if (depth == 0) {
            for (size_t i = n / 2; i > 0; i--) sift(v, n, i - 1);
            while (n > 1) {
                swap(v, v + --n);
                sift(v, n, 0);
            }
            return;
        }
        depth--;
        int64_t pivot = median(v[0], v[n / 2], v[n - 1]);
        size_t left = 0, i = 0, right = n;
        while (i < right) {
            if (v[i] < pivot) swap(v + i++, v + left++);
            else if (v[i] > pivot) swap(v + i, v + --right);
            else i++;
        }
        if (left < n - right) {
            intro(v, left, depth);
            v += right;
            n -= right;
        } else {
            intro(v + right, n - right, depth);
            n = left;
        }
    }
    for (size_t i = 1; i < n; i++) {
        int64_t x = v[i];
        size_t j = i;
        while (j && x < v[j - 1]) {
            v[j] = v[j - 1];
            j--;
        }
        v[j] = x;
    }
}

int main(void) {
    int64_t *v = malloc(N * sizeof *v);
    if (!v) return 1;
    for (size_t i = 0; i < N; i++) {
        uint64_t x = mix(i * UINT64_C(0x9e3779b97f4a7c15));
        v[i] = (int64_t)(i % 4 == 0 ? x & 255 : x);
    }
    int depth = 0;
    for (size_t n = N; n > 1; n >>= 1) depth += 2;
    intro(v, N, depth);
    for (size_t i = 1; i < N; i++) if (v[i] < v[i - 1]) abort();
    uint64_t checksum = 0;
    for (size_t i = 0; i < N; i++) checksum ^= (uint64_t)v[i] + i;
    printf("%" PRId64 " %" PRId64 " %" PRId64 " %" PRId64 "\n",
           v[0], v[N / 2], v[N - 1], (int64_t)checksum);
    free(v);
}
