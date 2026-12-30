#include <inttypes.h>
#include <stdio.h>
#include <stdlib.h>

enum { N = 65536, STEPS = 400 };

int main(void) {
    int64_t *x = malloc(N * sizeof *x), *y = malloc(N * sizeof *y);
    int64_t *vx = malloc(N * sizeof *vx), *vy = malloc(N * sizeof *vy);
    if (!x || !y || !vx || !vy) return 1;
    for (int i = 0; i < N; i++) {
        x[i] = i % 101;
        y[i] = i % 103;
        vx[i] = i % 17 - 8;
        vy[i] = i % 19 - 9;
    }
    int64_t total = 0;
    for (int step = 0; step < STEPS; step++) {
        for (int i = 0; i < N; i++) {
            x[i] += vx[i];
            y[i] += vy[i];
            total += x[i] * vx[i] + y[i] * vy[i];
        }
    }
    printf("%" PRId64 " %" PRId64 " %" PRId64 "\n", total, x[0], y[N-1]);
    free(x);
    free(y);
    free(vx);
    free(vy);
}
