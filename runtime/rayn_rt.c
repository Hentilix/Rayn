#define _POSIX_C_SOURCE 200809L
#include <errno.h>
#include <inttypes.h>
#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <unistd.h>

typedef struct { const uint8_t *ptr; int64_t len; } RnStr;
typedef struct { uint8_t *data; int64_t len, cap; } RnVec;

static int32_t argc;
static char **argv;

void rn_rt_init(int32_t n, char **args) { argc = n; argv = args; }
void rn_exit(int64_t code) { exit((int)code); }

void rn_print(const uint8_t *s, int64_t len) { fwrite(s, 1, len, stdout); }
void rn_println(const uint8_t *s, int64_t len) { rn_print(s, len); putchar('\n'); }
void rn_eprintln(const uint8_t *s, int64_t len) {
    fwrite(s, 1, len, stderr);
    fputc('\n', stderr);
}
_Noreturn void rn_panic(const uint8_t *msg, int64_t len) {
    rn_eprintln(msg, len);
    exit(1);
}
#define FAIL(msg) rn_panic((const uint8_t *)(msg), sizeof(msg)-1)

void *rn_alloc(int64_t size) {
    void *p = calloc(1, size > 0 ? (size_t)size : 1);
    if (!p) FAIL("allocation failed");
    return p;
}
void rn_free(void *p) { free(p); }
static void *alloc_bytes(size_t n) {
    void *p = malloc(n ? n : 1);
    if (!p) FAIL("allocation failed");
    return p;
}

void rn_vec_grow(RnVec *v, int64_t size) {
    if (v->cap > INT64_MAX / 2) FAIL("Vec capacity overflow");
    int64_t cap = v->cap ? 2 * v->cap : 8;
    if (size > INT64_MAX / cap) FAIL("Vec size overflow");
    // Older value copies may still point at the previous backing store.
    uint8_t *p = alloc_bytes(cap * size);
    if (v->len) memcpy(p, v->data, v->len * size);
    v->data = p;
    v->cap = cap;
}

void *rn_soa_col(void *old, int64_t len, int64_t cap, int64_t size) {
    if (size > INT64_MAX / cap) FAIL("Vec size overflow");
    size_t n = (size_t)cap * (size_t)size;
    void *p = NULL;
    if (posix_memalign(&p, 32, n ? n : 1)) FAIL("allocation failed");
    if (len && old) memcpy(p, old, (size_t)len * (size_t)size);
    return p;
}
static void grow_owned(RnVec *v) {
    void *old = v->data;
    rn_vec_grow(v, 1);
    free(old);
}
void rn_vec_push_str(RnVec *v, const uint8_t *s, int64_t len) {
    if (len > INT64_MAX - v->len) FAIL("Vec size overflow");
    while (v->cap < v->len + len) grow_owned(v);
    if (len) memcpy(v->data + v->len, s, len);
    v->len += len;
}

int64_t rn_str_eq(const uint8_t *a, int64_t al, const uint8_t *b, int64_t bl) {
    return al == bl && (!al || memcmp(a, b, al) == 0);
}
void rn_str_concat(const uint8_t *a, int64_t al, const uint8_t *b, int64_t bl, RnStr *out) {
    if (bl > INT64_MAX - al) FAIL("str length overflow");
    uint8_t *p = alloc_bytes(al + bl);
    if (al) memcpy(p, a, al);
    if (bl) memcpy(p + al, b, bl);
    *out = (RnStr){p, al + bl};
}
void rn_str_from_bytes(const RnVec *v, RnStr *out) {
    rn_str_concat(v->data, v->len, NULL, 0, out);
}
void rn_i64_to_str(int64_t n, RnStr *out) {
    char *s = alloc_bytes(32);
    int len = snprintf(s, 32, "%" PRId64, n);
    *out = (RnStr){(uint8_t *)s, len};
}

int64_t rn_args_len(void) { return argc; }
void rn_args_get(int64_t idx, RnStr *out) {
    if (idx < 0 || idx >= argc) FAIL("argument index out of bounds");
    *out = (RnStr){(uint8_t *)argv[idx], strlen(argv[idx])};
}
static char *cstring(const uint8_t *s, int64_t len) {
    if (memchr(s, 0, len)) FAIL("NUL in OS string");
    char *p = alloc_bytes((size_t)len + 1);
    memcpy(p, s, len);
    p[len] = 0;
    return p;
}
void rn_get_env(const uint8_t *k, int64_t kl, RnStr *out) {
    char *key = cstring(k, kl);
    const char *value = getenv(key);
    free(key);
    *out = (RnStr){(const uint8_t *)value, value ? (int64_t)strlen(value) : 0};
}
int64_t rn_has_env(const uint8_t *k, int64_t kl) {
    char *key = cstring(k, kl);
    int present = getenv(key) != NULL;
    free(key);
    return present;
}
void rn_mktemp_dir(const uint8_t *prefix, int64_t pl, RnStr *out) {
    char *path = cstring(prefix, pl);
    if (!mkdtemp(path)) FAIL("cannot create temporary directory");
    *out = (RnStr){(const uint8_t *)path, pl};
}
int64_t rn_get_pid(void) { return (int64_t)getpid(); }
int64_t rn_same_inode(const uint8_t *a, int64_t al, const uint8_t *b, int64_t bl) {
    char *x = cstring(a, al), *y = cstring(b, bl);
    struct stat first, second;
    int same = !stat(x, &first) && !stat(y, &second) &&
        first.st_dev == second.st_dev && first.st_ino == second.st_ino;
    free(x);
    free(y);
    return same;
}
void rn_read_link(const uint8_t *p, int64_t pl, RnStr *out) {
    char *path = cstring(p, pl), buf[PATH_MAX];
    ssize_t n = readlink(path, buf, sizeof(buf));
    int err = errno;
    free(path);
    if (n >= 0 && n < PATH_MAX)
        rn_str_concat((const uint8_t *)buf, n, NULL, 0, out);
    else
        *out = (RnStr){(const uint8_t *)"", n < 0 && (err == EINVAL || err == ENOENT) ? 0 : 1};
}
static void read_all(FILE *file, RnStr *out) {
    RnVec v = {0};
    do {
        if (v.len == v.cap) grow_owned(&v);
        v.len += fread(v.data + v.len, 1, v.cap - v.len, file);
        if (ferror(file)) FAIL("read failed");
    } while (!feof(file));
    *out = (RnStr){v.data, v.len};
}
void rn_read_stdin(RnStr *out) { read_all(stdin, out); }
int64_t rn_file_exists(const uint8_t *p, int64_t pl) {
    char *path = cstring(p, pl);
    int ok = access(path, F_OK) == 0;
    free(path);
    return ok;
}
void rn_read_file(const uint8_t *p, int64_t pl, RnStr *out) {
    char *path = cstring(p, pl);
    FILE *file = fopen(path, "rb");
    free(path);
    if (!file) FAIL("cannot open file");
    read_all(file, out);
    if (fclose(file)) FAIL("cannot close file");
}
int64_t rn_write_file(const uint8_t *p, int64_t pl, const uint8_t *c, int64_t cl) {
    char *path = cstring(p, pl);
    FILE *file = fopen(path, "wb");
    free(path);
    if (!file) return 0;
    int ok = fwrite(c, 1, cl, file) == (size_t)cl;
    return fclose(file) == 0 && ok;
}
int64_t rn_remove_file(const uint8_t *p, int64_t pl) {
    char *path = cstring(p, pl);
    int ok = unlink(path) == 0;
    free(path);
    return ok;
}
int64_t rn_remove_dir(const uint8_t *p, int64_t pl) {
    char *path = cstring(p, pl);
    int ok = rmdir(path) == 0;
    free(path);
    return ok;
}

int64_t rn_exec(const uint8_t *cmd, int64_t cl, const RnVec *args) {
    char **av = alloc_bytes((args->len + 2) * sizeof(*av));
    av[0] = cstring(cmd, cl);
    const RnStr *strings = (const RnStr *)args->data;
    for (int64_t i = 0; i < args->len; i++)
        av[i + 1] = cstring(strings[i].ptr, strings[i].len);
    av[args->len + 1] = NULL;
    fflush(stdout);
    pid_t pid = fork();
    if (pid < 0) FAIL("fork failed");
    if (!pid) {
        execvp(av[0], av);
        perror(av[0]);
        _exit(127);
    }
    for (int64_t i = 0; i <= args->len; i++) free(av[i]);
    free(av);
    int status;
    while (waitpid(pid, &status, 0) < 0)
        if (errno != EINTR) FAIL("waitpid failed");
    return WIFEXITED(status) ? WEXITSTATUS(status) : 128 + WTERMSIG(status);
}
