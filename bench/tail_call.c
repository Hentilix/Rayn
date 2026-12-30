#include <inttypes.h>
#include <stdio.h>

static int64_t state_a(int64_t n, int64_t acc, int64_t hits);
static int64_t state_b(int64_t n, int64_t acc, int64_t hits);
static int64_t state_c(int64_t n, int64_t acc, int64_t hits);
static int64_t state_d(int64_t n, int64_t acc, int64_t hits);

static int64_t state_a(int64_t n, int64_t acc, int64_t hits) {
    if (n == 0) return (acc << 22) | hits;
    int64_t next = (acc * 33 + n + (acc >> 7)) & 2147483647;
    if (((acc ^ n) & 3) == 0) {
        __attribute__((musttail)) return state_b(n - 1, next, hits + 1);
    }
    __attribute__((musttail)) return state_c(n - 1, next, hits);
}

static int64_t state_b(int64_t n, int64_t acc, int64_t hits) {
    if (n == 0) return (acc << 22) | hits;
    int64_t next = (acc * 65 + n + (acc >> 7)) & 2147483647;
    if (((acc ^ n) & 3) == 0) {
        __attribute__((musttail)) return state_c(n - 1, next, hits + 1);
    }
    __attribute__((musttail)) return state_d(n - 1, next, hits);
}

static int64_t state_c(int64_t n, int64_t acc, int64_t hits) {
    if (n == 0) return (acc << 22) | hits;
    int64_t next = (acc * 97 + n + (acc >> 7)) & 2147483647;
    if (((acc ^ n) & 3) == 0) {
        __attribute__((musttail)) return state_d(n - 1, next, hits + 1);
    }
    __attribute__((musttail)) return state_a(n - 1, next, hits);
}

static int64_t state_d(int64_t n, int64_t acc, int64_t hits) {
    if (n == 0) return (acc << 22) | hits;
    int64_t next = (acc * 129 + n + (acc >> 7)) & 2147483647;
    if (((acc ^ n) & 3) == 0) {
        __attribute__((musttail)) return state_a(n - 1, next, hits + 1);
    }
    __attribute__((musttail)) return state_b(n - 1, next, hits);
}

int main(void) {
    int64_t result = state_a(4000000, 17, 0);
    printf("%" PRId64 " %" PRId64 "\n", result >> 22, result & 4194303);
}
