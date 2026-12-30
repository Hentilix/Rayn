#include <ctype.h>
#include <errno.h>
#include <inttypes.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

enum { ROWS = 128, ITERS = 30 };
typedef struct { char *p; size_t len, cap; } Buffer;
typedef struct Node Node;
struct Node {
    enum { ARRAY, OBJECT, STRING, INTEGER, BOOLEAN, NIL } kind;
    Buffer key;
    union { Node *child; Buffer text; int64_t number; };
    Node *next;
};

static void append(Buffer *out, const char *p, size_t n) {
    if (out->len + n + 1 > out->cap) {
        out->cap = 2 * (out->len + n + 1);
        out->p = realloc(out->p, out->cap);
        if (!out->p) abort();
    }
    memcpy(out->p + out->len, p, n);
    out->len += n;
    out->p[out->len] = 0;
}

static void put(Buffer *out, char c) { append(out, &c, 1); }

static Buffer payload(void) {
    Buffer src = {0};
    put(&src, '[');
    for (int i = 0; i < ROWS; i++) {
        char row[256];
        int n = snprintf(row, sizeof row,
            "%s{\"id\":%d,\"active\":%s,\"note\":\"Sensor \\\"north\\\"\\nPath C:\\\\logs\\\\archive\\t"
            "Temperature reading recorded at the main station, batch %d\"}",
            i ? "," : "", i - 64, i % 3 ? "true" : "false", i);
        if (n < 0 || (size_t)n >= sizeof row) abort();
        append(&src, row, n);
    }
    put(&src, ']');
    return src;
}

static unsigned hex4(const char **p) {
    unsigned n = 0;
    for (int i = 0; i < 4; i++) {
        unsigned char c = *(*p)++;
        if (!isxdigit(c)) abort();
        n = n * 16 + (isdigit(c) ? c - '0' : tolower(c) - 'a' + 10);
    }
    return n;
}

static void unicode(Buffer *out, const char **p) {
    unsigned n = hex4(p);
    if (n >= 0xd800 && n <= 0xdbff) {
        if (strncmp(*p, "\\u", 2)) abort();
        *p += 2;
        unsigned low = hex4(p);
        if (low < 0xdc00 || low > 0xdfff) abort();
        n = 0x10000 + (n - 0xd800) * 1024 + low - 0xdc00;
    } else if (n >= 0xdc00 && n <= 0xdfff) abort();
    if (n < 128) { put(out, n); return; }
    if (n < 2048) put(out, 0xc0 | (n >> 6));
    else {
        if (n < 65536) put(out, 0xe0 | (n >> 12));
        else {
            put(out, 0xf0 | (n >> 18));
            put(out, 0x80 | ((n >> 12) & 63));
        }
        put(out, 0x80 | ((n >> 6) & 63));
    }
    put(out, 0x80 | (n & 63));
}

static const char escaped[] = "\"\\bfnrt", decoded[] = "\"\\\b\f\n\r\t";

static Buffer string(const char **p) {
    Buffer out = {0};
    if (*(*p)++ != '"') abort();
    while (**p != '"') {
        unsigned char c = *(*p)++;
        if (c < 32) abort();
        if (c == '\\') {
            c = *(*p)++;
            if (c == 'u') { unicode(&out, p); continue; }
            if (c != '/') {
                const char *at = strchr(escaped, c);
                if (!at || !c) abort();
                c = decoded[at - escaped];
            }
        }
        put(&out, c);
    }
    (*p)++;
    return out;
}

static void space(const char **p) { *p += strspn(*p, " \r\n\t"); }

static Node *parse(const char **p, int depth) {
    space(p);
    Node *v = calloc(1, sizeof *v);
    if (!v) abort();
    char c = **p;
    if (c == '[' || c == '{') {
        if (depth >= 128) abort();
        v->kind = c == '[' ? ARRAY : OBJECT;
        char end = c == '[' ? ']' : '}';
        (*p)++;
        space(p);
        Node **slot = &v->child;
        if (**p != end) {
            for (;;) {
                Buffer key = {0};
                if (v->kind == OBJECT) {
                    key = string(p);
                    space(p);
                    if (*(*p)++ != ':') abort();
                }
                *slot = parse(p, depth + 1);
                (*slot)->key = key;
                slot = &(*slot)->next;
                space(p);
                if (**p == end) break;
                if (*(*p)++ != ',') abort();
                space(p);
            }
        }
        (*p)++;
    } else if (c == '"') {
        v->kind = STRING;
        v->text = string(p);
    } else if (c == '-' || isdigit((unsigned char)c)) {
        const char *digits = *p + (c == '-');
        if (!isdigit((unsigned char)*digits) ||
            (*digits == '0' && isdigit((unsigned char)digits[1]))) abort();
        char *end;
        errno = 0;
        v->kind = INTEGER;
        v->number = strtoimax(*p, &end, 10);
        if (errno) abort();
        *p = end;
    } else {
        const char *word = c == 't' ? "true" : c == 'f' ? "false" : "null";
        if (strncmp(*p, word, strlen(word))) abort();
        v->kind = c == 'n' ? NIL : BOOLEAN;
        v->number = c == 't';
        *p += strlen(word);
    }
    return v;
}

static void quote(Buffer *out, Buffer s) {
    put(out, '"');
    for (size_t i = 0; i < s.len; i++) {
        unsigned char c = s.p[i];
        const char *at = strchr(decoded, c);
        if (c && at) {
            put(out, '\\');
            put(out, escaped[at - decoded]);
        } else if (c < 32) {
            char hex[7];
            snprintf(hex, sizeof hex, "\\u%04x", (unsigned)c);
            append(out, hex, 6);
        } else put(out, c);
    }
    put(out, '"');
}

static void stringify(Buffer *out, const Node *v) {
    switch (v->kind) {
    case ARRAY:
    case OBJECT:
        put(out, v->kind == ARRAY ? '[' : '{');
        for (const Node *item = v->child; item; item = item->next) {
            if (item != v->child) put(out, ',');
            if (v->kind == OBJECT) {
                quote(out, item->key);
                put(out, ':');
            }
            stringify(out, item);
        }
        put(out, v->kind == ARRAY ? ']' : '}');
        break;
    case STRING: quote(out, v->text); break;
    case INTEGER: {
        char buf[32];
        int n = snprintf(buf, sizeof buf, "%" PRId64, v->number);
        append(out, buf, n);
        break;
    }
    case BOOLEAN:
        if (v->number) append(out, "true", 4);
        else append(out, "false", 5);
        break;
    case NIL: append(out, "null", 4); break;
    }
}

static void destroy(Node *v) {
    while (v) {
        Node *next = v->next;
        if (v->kind == ARRAY || v->kind == OBJECT) destroy(v->child);
        if (v->kind == STRING) free(v->text.p);
        free(v->key.p);
        free(v);
        v = next;
    }
}

static const Node *get(const Node *obj, const char *key) {
    if (obj->kind != OBJECT) abort();
    for (const Node *v = obj->child; v; v = v->next) {
        if (v->key.len == strlen(key) && !memcmp(v->key.p, key, v->key.len)) return v;
    }
    abort();
}

int main(void) {
    Buffer src = payload();
    int64_t acc = 0;
    size_t lengths = 0, first = 0;
    for (int i = 0; i < ITERS; i++) {
        const char *p = src.p;
        Node *doc = parse(&p, 0);
        space(&p);
        if (*p || doc->kind != ARRAY) abort();
        for (const Node *row = doc->child; row; row = row->next) {
            const Node *id = get(row, "id"), *active = get(row, "active"), *note = get(row, "note");
            if (id->kind != INTEGER || active->kind != BOOLEAN || note->kind != STRING) abort();
            acc += (int64_t)note->text.len + (active->number ? id->number : -id->number);
        }
        Buffer text = {0};
        stringify(&text, doc);
        if (text.len != src.len || memcmp(text.p, src.p, src.len)) abort();
        if (!i) first = text.len;
        lengths += text.len;
        free(text.p);
        destroy(doc);
    }
    printf("%" PRId64 " %zu %zu\n", acc, lengths, first);
    free(src.p);
}
