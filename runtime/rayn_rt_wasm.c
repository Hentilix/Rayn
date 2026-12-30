#include <stddef.h>
#include <stdint.h>

typedef struct { const uint8_t *ptr; int64_t len; } RnStr;
typedef struct { uint8_t *data; int64_t len, cap; } RnVec;
_Static_assert(sizeof(RnStr) == 16 && offsetof(RnStr, len) == 8, "RnStr ABI");
_Static_assert(sizeof(RnVec) == 24 && offsetof(RnVec, len) == 8 && offsetof(RnVec, cap) == 16, "RnVec ABI");

__attribute__((import_module("wasi_snapshot_preview1"), import_name("fd_write")))
extern int32_t wasi_fd_write(int32_t fd, const void *iovs, int32_t iovs_len, int32_t *nwritten);
__attribute__((import_module("wasi_snapshot_preview1"), import_name("proc_exit")))
extern _Noreturn void wasi_proc_exit(int32_t code);

_Noreturn void rn_exit(int64_t code) { wasi_proc_exit((int32_t)(code & 255)); }

static void write_all(int32_t fd, const uint8_t *s, int64_t len) {
    while (len > 0) {
        struct { const uint8_t *ptr; int32_t len; } iov = {s, len > INT32_MAX ? INT32_MAX : (int32_t)len};
        int32_t n;
        if (wasi_fd_write(fd, &iov, 1, &n) || n <= 0 || n > iov.len) wasi_proc_exit(1);
        s += n;
        len -= n;
    }
}
void rn_print(const uint8_t *s, int64_t len) { write_all(1, s, len); }
void rn_println(const uint8_t *s, int64_t len) {
    rn_print(s, len);
    write_all(1, (const uint8_t *)"\n", 1);
}
void rn_eprintln(const uint8_t *s, int64_t len) {
    write_all(2, s, len);
    write_all(2, (const uint8_t *)"\n", 1);
}
_Noreturn void rn_panic(const uint8_t *msg, int64_t len) {
    rn_eprintln(msg, len);
    wasi_proc_exit(1);
}
#define FAIL(msg) rn_panic((const uint8_t *)(msg), sizeof(msg)-1)

extern unsigned char __heap_base;
static uintptr_t top;

// Keep address and page arithmetic wide until the entire allocation fits.
static void *alloc_bytes(uint64_t n) {
    uint64_t base = top ? top : (uintptr_t)&__heap_base;
    uint64_t start = (base + 31) & ~UINT64_C(31);
    if (start >= UINT32_MAX || n > UINT32_MAX - start) FAIL("allocation failed");
    uint64_t end = start + (n ? n : 1);
    size_t pages = (end + 65535) / 65536;
    size_t current = __builtin_wasm_memory_size(0);
    if (pages > current && __builtin_wasm_memory_grow(0, pages - current) == SIZE_MAX)
        FAIL("allocation failed");
    top = (uintptr_t)end;
    return (void *)(uintptr_t)start;
}

// Only continuation frames have explicit lifetimes. Reserve a full alignment
// unit for the header so SIMD fields remain aligned on reuse.
typedef struct Frame { struct Frame *next; size_t size; } Frame;
static Frame *available;

void *rn_alloc(int64_t size) {
    if (size < 0 || size > UINT32_MAX - 32) FAIL("allocation failed");
    size_t n = size ? (size_t)size : 1;
    Frame **slot = &available;
    while (*slot && (*slot)->size < n) slot = &(*slot)->next;
    Frame *frame = *slot;
    if (frame) {
        *slot = frame->next;
    } else {
        frame = alloc_bytes(32 + n);
        frame->size = n;
    }
    return __builtin_memset((uint8_t *)frame + 32, 0, n);
}
void rn_free(void *p) {
    if (!p) return;
    Frame *frame = (Frame *)((uint8_t *)p - 32);
    frame->next = available;
    available = frame;
}

static void *grow(void *old, int64_t len, int64_t cap, int64_t size) {
    if (size > INT64_MAX / cap || cap * size > UINT32_MAX) FAIL("Vec size overflow");
    void *p = alloc_bytes(cap * size);
    if (len && old) __builtin_memcpy(p, old, len * size);
    return p;
}
void rn_vec_grow(RnVec *v, int64_t size) {
    if (v->cap > INT64_MAX / 2) FAIL("Vec capacity overflow");
    int64_t cap = v->cap ? 2 * v->cap : 8;
    // Older value copies may still point at the previous backing store.
    v->data = grow(v->data, v->len, cap, size);
    v->cap = cap;
}
void *rn_soa_col(void *old, int64_t len, int64_t cap, int64_t size) {
    return grow(old, len, cap, size);
}
void rn_vec_push_str(RnVec *v, const uint8_t *s, int64_t len) {
    if (len > INT64_MAX - v->len) FAIL("Vec size overflow");
    while (v->cap < v->len + len) rn_vec_grow(v, 1);
    if (len) __builtin_memcpy(v->data + v->len, s, len);
    v->len += len;
}

int64_t rn_str_eq(const uint8_t *a, int64_t al, const uint8_t *b, int64_t bl) {
    if (al != bl) return 0;
    for (int64_t i = 0; i < al; i++) if (a[i] != b[i]) return 0;
    return 1;
}
void rn_str_concat(const uint8_t *a, int64_t al, const uint8_t *b, int64_t bl, RnStr *out) {
    if (bl > INT64_MAX - al || al + bl > UINT32_MAX) FAIL("str length overflow");
    uint8_t *p = alloc_bytes(al + bl);
    if (al) __builtin_memcpy(p, a, al);
    if (bl) __builtin_memcpy(p + al, b, bl);
    *out = (RnStr){p, al + bl};
}
void rn_str_from_bytes(const RnVec *v, RnStr *out) {
    rn_str_concat(v->data, v->len, NULL, 0, out);
}
void rn_i64_to_str(int64_t n, RnStr *out) {
    uint8_t *s = alloc_bytes(20);
    uint64_t magnitude = n < 0 ? 0 - (uint64_t)n : (uint64_t)n;
    int i = 20;
    do {
        s[--i] = '0' + magnitude % 10;
        magnitude /= 10;
    } while (magnitude);
    if (n < 0) s[--i] = '-';
    *out = (RnStr){s + i, 20 - i};
}
