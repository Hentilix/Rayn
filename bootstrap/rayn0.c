// Rayn Stage 0. All front-end objects live for one compilation.
#define _POSIX_C_SOURCE 200809L
#include <ctype.h>
#include <errno.h>
#include <inttypes.h>
#include <limits.h>
#include <stdarg.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <unistd.h>

// Keep the one-shot bootstrap build small. Inlining the recursive passes
// into their dispatchers substantially increases Clang's -O2 compile time.
#ifdef __clang__
#pragma clang attribute push(__attribute__((noinline)), apply_to=function)
#endif

static void *arena(size_t n) {
    static char *p;
    static size_t left;
    size_t a = _Alignof(max_align_t);
    n = (n + a - 1) / a * a;
    if (left < n) {
        left = n < 65536 ? 65536 : n;
        p = calloc(left, 1);
        if (!p) { perror("arena"); exit(1); }
    }
    left -= n;
    p += n;
    return p - n;
}
#define NEW(T) ((T *)arena(sizeof(T)))
static char *fmt(const char *f, ...) {
    va_list ap;
    va_start(ap, f);
    int n = vsnprintf(NULL, 0, f, ap);
    va_end(ap);
    char *s = arena(n + 1);
    va_start(ap, f);
    vsnprintf(s, n + 1, f, ap);
    va_end(ap);
    return s;
}

static bool eq(const char *a, const char *b) { return !strcmp(a, b); }
static bool oneof(const char *s, const char *list) {
    if (!*s) return false;
    size_t n = strlen(s);
    while (*list) {
        size_t l = strcspn(list, " ");
        if (n == l && !memcmp(s, list, n)) return true;
        list += l;
        if (*list) list++;
    }
    return false;
}

typedef struct Module Module;
typedef struct Node Node;
typedef struct { Module *file_id; int line, col; } Span;
struct Module {
    char *path;
    int id;
    bool loading;
    Node *items;
    Module *next;
};
static Module *modules, *root;
static char *dir;
static _Noreturn void error(Span pos, const char *f, ...) {
    fprintf(stderr, "%s:%d:%d: error: ", pos.file_id->path, pos.line, pos.col);
    va_list ap;
    va_start(ap, f);
    vfprintf(stderr, f, ap);
    va_end(ap);
    fputc('\n', stderr);
    exit(1);
}

// Newlines are tokens only where they can terminate a statement.
typedef struct Token {
    Span pos;
    char *s, *bytes;
    size_t len;
    struct Token *next;
} Token;
static Token *tok;
static const char *continuations =
    "+ - * / % == != < <= > >= && || & | ^ << >> = += -= *= /= %= , -> => .. ..=";
static int hex(char c, Span p) {
    if (isdigit((unsigned char)c)) return c - '0';
    c = tolower((unsigned char)c);
    if (c >= 'a' && c <= 'f') return c - 'a' + 10;
    error(p, "expected hex digit");
}

static Token *lex(Module *m) {
    Span pos = {m, 1, 1};
    FILE *fp = fopen(m->path, "rb");
    if (!fp) error(pos, "%s", strerror(errno));
    if (fseek(fp, 0, SEEK_END)) error(pos, "cannot seek input");
    long n = ftell(fp);
    if (n < 0) error(pos, "cannot size input");
    rewind(fp);
    unsigned char *s = arena(n + 4);
    if (fread(s, 1, n, fp) != (size_t)n || fclose(fp)) error(pos, "read failed");
    if (memchr(s, 0, n)) error(pos, "NUL in source");
    Token head = {.s = ""}, *last = &head;
    int depth = 0;
    while (*s) {
        unsigned char *start = s;
        Span p = pos;
        if (*s == '\n') {
            s++; pos.line++; pos.col = 1;
            if (depth || oneof(last->s, continuations) || eq(last->s, "\n")) continue;
        } else if (isspace(*s)) { s++; pos.col++; continue; }
        else if (*s == '/' && s[1] == '/') {
            while (*s && *s != '\n') s++;
            continue;
        } else if (*s == '"' || (*s == 'b' && s[1] == '\'')) {
            if (*s == 'b') s++;
            unsigned char quote = *s++;
            while (*s && *s != '\n' && *s != quote) {
                if (*s == '\\' && s[1] && s[1] != '\n') s++;
                s++;
            }
            if (*s != quote) error(p, "unterminated literal");
            s++;
        } else if (isalpha(*s) || *s == '_') {
            while (isalnum(*s) || *s == '_') s++;
        } else if (isdigit(*s)) {
            while (isalnum(*s)) s++;
        } else {
            if (!strchr("()[]{}.,:;+-*/%<>=!~&|^", *s)) error(p, "unexpected character");
            if (strchr("([", *s)) depth++;
            if (strchr(")]", *s)) depth--;
            char pair[] = {s[0], s[1], 0};
            if (!memcmp(s, "..=", 3)) s += 3;
            else if (s[1] && oneof(pair, continuations)) s += 2;
            else s++;
        }
        if (*start != '\n') pos.col += s - start;
        Token *t = last->next = NEW(Token);
        last = t; t->pos = p;
        if (*start == '"' || (*start == 'b' && start[1] == '\'')) {
            bool byte = *start == 'b';
            t->s = byte ? "'" : "\"";
            t->bytes = arena(s - start);
            for (unsigned char *q = start + 1 + byte; q < s - 1; q++) {
                unsigned char c = *q;
                if (c == '\\') {
                    c = *++q;
                    switch (c) {
                    case 'n': c = '\n'; break;
                    case 't': c = '\t'; break;
                    case 'r': c = '\r'; break;
                    case '0': c = 0; break;
                    case 'x':
                        if (q + 2 >= s - 1) error(p, "short hex escape");
                        c = hex(q[1], p) * 16 + hex(q[2], p); q += 2; break;
                    case '\\': case '"': case '\'': break;
                    default: error(p, "unknown escape");
                    }
                }
                t->bytes[t->len++] = c;
            }
            if (byte && t->len != 1) error(p, "expected one byte");
        } else {
            t->s = arena(s - start + 1);
            memcpy(t->s, start, s - start);
        }
    }
    last->next = NEW(Token);
    last->next->s = ""; last->next->pos = pos;
    return head.next;
}

// Nodes form singly linked sibling lists. Declarations double as symbols;
// named type declarations and interned Vec nodes are canonical types.
typedef enum {
    INT, BYTE, BOOL, STR, VOID, TY_NEVER, VEC, STRUCT, ENUM,
    USE, IMPL, FN, FIELD, VARIANT, PARAM, TYPE, NAME, LITERAL, DOT,
    CALL, INDEX, INIT, ARG, BINARY, UNARY, BLOCK, LET, ASSIGN, IF, MATCH,
    ARM, WHILE, FOR, RETURN, BREAK, CONTINUE, BUILTIN
} Kind;
struct Node {
    Kind k;
    Span pos;
    char *s;
    Node *a, *b, *c, *list, *next;
    bool mut, pub, semi, inclusive, payload;
    Module *module;
    Node *type, *sym, *owner, *base, *scope;
    int index, state;
    size_t size, align;
    char *ir, *addr, *copy_fn;
};
#define EACH(i,list_) for(Node *i=(list_);i;i=i->next)
static Node *node(Kind k, Token *t) {
    Node *x = NEW(Node);
    x->k = k; x->pos = t->pos; x->s = t->s;
    return x;
}

static bool at(char *s) { return eq(tok->s, s); }
static bool eat(char *s) {
    if (!at(s)) return false;
    tok = tok->next;
    return true;
}

static void need(char *s) { if (!eat(s)) error(tok->pos, "expected '%s'", s); }
static void lines(void) { while (eat("\n")) {} }
static bool ident(void) { return isalpha((unsigned char) * tok->s) || *tok->s == '_'; }
static Node *name(Kind k) {
    if (!ident() || oneof(tok->s, "fn pub var let if else for in while match return break continue struct enum impl use mut true false"))
        error(tok->pos, "expected identifier");
    Node *x = node(k, tok);
    tok = tok->next;
    return x;
}

static void separator(char *end) {
    if (!at(end) && !eat(",") && !eat("\n")) error(tok->pos, "expected ',' or newline");
    lines();
}

static Node *typename_node(void) {
    Node *x = name(TYPE);
    if (eat(".")) { Node *y = name(TYPE); y->a = x; x = y; }
    if (eq(x->s, "Vec") && eat("[")) { x->b = typename_node(); need("]"); }
    return x;
}

static Node *expr(int min, bool head);
static Node *block(void);
static Node *statement(void);
static Node *condition(void) {
    Node *x = node(IF, tok);
    need("if");
    x->a = expr(1, true);
    x->b = block();
    Token *save = tok;
    lines();
    if (eat("else")) {
        lines();
        x->c = at("if") ? condition() : block();
    } else tok = save;
    return x;
}

static Node *match_expr(void) {
    Node *x = node(MATCH, tok);
    need("match");
    x->a = expr(1, true);
    need("{"); lines();
    Node **tail = &x->list;
    while (!eat("}")) {
        Node *arm = *tail = node(ARM, tok);
        arm->a = expr(1, false);
        need("=>");
        arm->b = at("{") ? block() : statement();
        tail = &arm->next;
        separator("}");
    }
    return x;
}

static int prec(char *s) {
    static char *groups[] = {"||", "&&", "== != < <= > >=", "|", "^", "&", "<< >>", "+ -", "* / %"};
    for (int i = 0; i < 9; i++) if (oneof(s, groups[i])) return i + 1;
    return 0;
}

static Node *expr(int min, bool head) {
    Token *t = tok;
    Node *x;
    if (eat("(")) { x = expr(1, false); need(")"); }
    else if (at("if")) x = condition();
    else if (at("match")) x = match_expr();
    else if (eat(".")) x = name(DOT);
    else if (eat("-") || eat("!") || eat("~")) {
        x = node(UNARY, t); x->a = expr(10, head);
    } else if (t->bytes || isdigit((unsigned char) * t->s) || oneof(t->s, "true false")) {
        tok = tok->next;
        x = node(LITERAL, t);
        if (t->bytes) {
            x->size = t->len; x->ir = t->bytes;
        }
    } else if (at("Vec") && eq(tok->next->s, "[")) x = typename_node();
    else x = name(NAME);
    for (;;) {
        t = tok;
        if (eat(".")) { Node *y = name(DOT); y->a = x; x = y; }
        else if (eat("[")) {
            Node *y = node(INDEX, t); y->a = x; y->b = expr(1, false); need("]"); x = y;
        } else if (eat("(")) {
            Node *y = node(CALL, t); y->a = x; x = y;
            Node **tail = &x->list;
            while (!eat(")")) {
                Node *arg = *tail = node(ARG, tok);
                arg->mut = eat("mut"); arg->a = expr(1, false);
                tail = &arg->next; separator(")");
            }
        } else if (!head && (x->k == NAME || x->k == DOT) && eat("{")) {
            Node *y = node(INIT, t); y->a = x; x = y;
            Node **tail = &x->list;
            lines();
            while (!eat("}")) {
                Node *arg = *tail = name(ARG); need(":"); arg->a = expr(1, false);
                tail = &arg->next; separator("}");
            }
        } else break;
    }
    bool comparison = false;
    while (prec(tok->s) >= min) {
        int p = prec(tok->s);
        if (p == 3 && comparison) error(tok->pos, "chained comparison");
        comparison = p == 3;
        Node *y = node(BINARY, tok); tok = tok->next;
        y->a = x; y->b = expr(p + 1, head); x = y;
    }
    return x;
}

static Node *statement(void) {
    Token *t = tok;
    if (eat("let") || eat("var")) {
        Node *x = name(LET); x->mut = eq(t->s, "var");
        if (eat(":")) x->b = typename_node();
        need("="); x->a = expr(1, false); return x;
    }
    if (eat("return")) {
        Node *x = node(RETURN, t);
        if (!oneof(tok->s, "; } , \n")) x->a = expr(1, false);
        return x;
    }
    if (eat("break")) return node(BREAK, t);
    if (eat("continue")) return node(CONTINUE, t);
    if (eat("while")) {
        Node *x = node(WHILE, t); x->a = expr(1, true); x->c = block(); return x;
    }
    if (eat("for")) {
        Node *x = name(FOR); need("in"); x->a = expr(1, true);
        if (eat("..") || (x->inclusive = eat("..="))) x->b = expr(1, true);
        x->c = block(); return x;
    }
    Node *x = expr(1, false);
    if (!oneof(tok->s, "= += -= *= /= %=")) return x;
    Node *y = node(ASSIGN, tok); tok = tok->next;
    y->a = x; y->b = expr(1, false); return y;
}

static Node *block(void) {
    Node *x = node(BLOCK, tok); need("{"); lines();
    Node **tail = &x->list;
    while (!eat("}")) {
        Node *s = *tail = statement();
        s->semi = eat(";");
        if (!s->semi && !at("}") && !at("\n")) error(tok->pos, "expected statement separator");
        lines(); tail = &s->next;
    }
    return x;
}

static Node *function(bool method) {
    need("fn");
    Node *f = name(FN);
    need("(");
    Node **tail = &f->list;
    while (!eat(")")) {
        bool mut = eat("mut");
        Node *p = *tail = name(PARAM); p->mut = mut;
        if (!(method && p == f->list && eq(p->s, "self"))) {
            need(":"); p->a = typename_node();
        }
        tail = &p->next; separator(")");
    }
    if (eat("->")) f->a = typename_node();
    f->b = block();
    return f;
}

static Module *load_module(char *path, Span from);
static Node *declaration(void) {
    bool pub = eat("pub");
    Node *x;
    if (at("fn")) x = function(false);
    else if (at("struct") || at("enum")) {
        Kind kind = at("struct") ? STRUCT : ENUM;
        tok = tok->next;
        x = name(kind); need("{"); lines();
        Node **tail = &x->list;
        while (!eat("}")) {
            bool visible = kind == STRUCT && eat("pub");
            Node *f = *tail = name(kind == STRUCT ? FIELD : VARIANT);
            f->pub = visible;
            if (kind == STRUCT) { need(":"); f->a = typename_node(); }
            else if (eat("(")) {
                Node **arg = &f->list;
                do {
                    *arg = typename_node(); arg = &(*arg)->next; separator(")");
                } while (!eat(")"));
            }
            tail = &f->next; separator("}");
        }
    } else if (!pub && eat("impl")) {
        x = name(IMPL); need("{"); lines();
        Node **tail = &x->list;
        while (!eat("}")) {
            bool visible = eat("pub");
            Node *f = *tail = function(true); f->pub = visible;
            tail = &f->next; lines();
        }
    } else if (!pub && eat("use")) {
        char *path = dir;
        do {
            if (at("*")) error(tok->pos, "wildcard import forbidden");
            x = name(USE);
            path = fmt("%s/%s", path, x->s);
            if (!eat(".")) break;
            if (eat("{")) {
                lines();
                Node **tail = &x->list;
                do {
                    if (at("*")) error(tok->pos, "wildcard import forbidden");
                    *tail = name(NAME); tail = &(*tail)->next; separator("}");
                } while (!eat("}"));
                break;
            }
        } while (true);
        x->module = load_module(fmt("%s.rn", path), x->pos);
    } else error(tok->pos, "expected declaration");
    x->pub = pub; return x;
}

static Module *load_module(char *path, Span from) {
    static int count;
    for (Module *m = modules; m; m = m->next) if (eq(m->path, path)) {
        if (m->loading) error(from, "cyclic use of %s", path);
        return m;
    }
    Module *m = NEW(Module);
    m->path = path; m->id = ++count; m->loading = true;
    m->next = modules; modules = m;
    Token *save = tok;
    tok = lex(m); lines();
    Node **tail = &m->items;
    while (!at("")) {
        *tail = declaration();
        tail = &(*tail)->next;
        if (!at("") && !at("\n") && !eat(";")) error(tok->pos, "expected newline");
        lines();
    }
    tok = save; m->loading = false; return m;
}

// Declaration and layout pass.
static Node *integer, *byte, *boolean, *string, *unit, *never, *vectors, *builtins;
static Node *locals, *current, *entry;
static int loops, serial;
static Node *scalar(Kind k, char *s, char *ir, size_t size) {
    Node *t = NEW(Node);
    t->pos = (Span){root, 1, 1};
    t->k = k; t->s = s; t->ir = ir; t->size = size; t->align = size > 8 ? 8 : size;
    return t;
}

static Node *vec(Node *elem) {
    EACH(t, vectors) if (t->a == elem) return t;
    Node *t = scalar(VEC, fmt("Vec[%s]", elem->s), "%rn.vec", 24);
    t->copy_fn = fmt("@copy%d", ++serial);
    t->a = elem; t->next = vectors; vectors = t;
    return t;
}

static Node *lookup(Node *xs, char *s) {
    EACH(x, xs) if (eq(x->s, s)) return x;
    return NULL;
}

static Node *visible(Node *use, Node *def) {
    if (!def) error(use->pos, "unknown member '%s'", use->s);
    if (def->pos.file_id != use->pos.file_id && !def->pub)
        error(use->pos, "private member '%s'", use->s);
    return def;
}

static Node *exported(Module *m, Node *ref) {
    EACH(d, m->items)
        if (d->k != USE && d->k != IMPL && eq(d->s, ref->s)) return visible(ref, d);
    error(ref->pos, "unknown export '%s'", ref->s);
}

static Node *global(Module *m, char *s) {
    EACH(d, m->items) {
        if (d->k == IMPL) continue;
        if (d->k == USE && d->list) {
            Node *i = lookup(d->list, s);
            if (i) return i->sym;
        } else if (eq(d->s, s)) return d;
    }
    return NULL;
}

static Node *resolve(Node *ref) {
    Node *t;
    if (ref->a) {
        Node *mod = global(ref->pos.file_id, ref->a->s);
        if (!mod || mod->k != USE) error(ref->pos, "expected module");
        t = exported(mod->module, ref);
    } else if (eq(ref->s, "Vec") && ref->b) t = vec(resolve(ref->b));
    else if (eq(ref->s, "i64")) t = integer;
    else if (eq(ref->s, "u8")) t = byte;
    else if (eq(ref->s, "bool")) t = boolean;
    else if (eq(ref->s, "str")) t = string;
    else t = global(ref->pos.file_id, ref->s);
    if (!t || t->k > ENUM || t->k == VOID) error(ref->pos, "unknown type '%s'", ref->s);
    return ref->type = t;
}

static void distinct(Node *list, Node *x) {
    if (lookup(list, x->s) != x) error(x->pos, "duplicate '%s'", x->s);
}

static size_t round_up(size_t size, size_t align) {
    return (size + align - 1) / align * align;
}

static char *memtype(Node *t) { return t == boolean ? "i8" : t->ir; }
static void layout(Node *t) {
    if (t->k != STRUCT && t->k != ENUM) return;
    if (t->state == 2) return;
    if (t->state == 1) error(t->pos, "recursive value type '%s'", t->s);
    t->state = 1;
    t->align = t->k == ENUM ? 8 : 1;
    int index = 0;
    EACH(f, t->list) {
        distinct(t->list, f);
        f->index = index++; f->owner = t;
        if (t->k == STRUCT) {
            Node *u = f->type = resolve(f->a);
            layout(u);
            if (u->copy_fn && !t->copy_fn) t->copy_fn = fmt("@copy%d", ++serial);
            if (u->align > t->align) t->align = u->align;
            t->size = round_up(t->size, u->align) + u->size;
        } else {
            f->type = t;
            if (f->list) t->payload = true;
            size_t size = 0;
            f->ir = "{ ";
            EACH(p, f->list) {
                Node *u = resolve(p);
                layout(u);
                if (u->copy_fn && !t->copy_fn) t->copy_fn = fmt("@copy%d", ++serial);
                size = round_up(size, u->align) + u->size;
                f->ir = fmt("%s%s%s", f->ir, p == f->list ? "" : ", ", memtype(u));
            }
            f->ir = fmt("%s }", f->ir);
            if (size > t->size) t->size = size;
        }
    }
    t->size = round_up(t->size, t->align);
    if (t->k == ENUM) t->size += 8;
    t->state = 2;
}

static Node *method(Node *t, char *s) {
    EACH(d, t->pos.file_id->items)
        if (d->k == IMPL && eq(d->s, t->s)) {
            Node *f = lookup(d->list, s);
            if (f) return f;
        }
    return NULL;
}

static void signature(Node *f, Node *owner) {
    f->owner = owner;
    f->ir = fmt("@m%d_f%d", f->pos.file_id->id, ++serial);
    f->type = (!f->a || (!f->a->a && eq(f->a->s, "void"))) ? unit : resolve(f->a);
    EACH(p, f->list) {
        distinct(f->list, p);
        p->type = p->a ? resolve(p->a) : owner;
    }
}

static void declare(void) {
    integer = scalar(INT, "i64", "i64", 8);
    byte = scalar(BYTE, "u8", "i8", 1);
    boolean = scalar(BOOL, "bool", "i1", 1);
    string = scalar(STR, "str", "%rn.str", 16);
    unit = scalar(VOID, "void", "void", 0);
    never = scalar(TY_NEVER, "never", "void", 0);
    for (Module *m = modules; m; m = m->next) EACH(d, m->items) {
        if (d->k == IMPL) continue;
        if (d->k == USE && d->list) {
            EACH(i, d->list) {
                i->sym = exported(d->module, i);
                distinct(d->list, i);
                for (Node *prev = m->items; prev != d; prev = prev->next)
                    if (prev->k == USE && lookup(prev->list, i->s)) error(i->pos, "duplicate import");
                if (global(m, i->s) != i->sym) error(i->pos, "duplicate import");
            }
        } else if (global(m, d->s) != d) error(d->pos, "duplicate '%s'", d->s);
        if (d->k == STRUCT || d->k == ENUM) d->ir = fmt("%%t%d", ++serial);
    }
    for (Module *m = modules; m; m = m->next) EACH(d, m->items) {
        if (d->k == STRUCT || d->k == ENUM) layout(d);
        if (d->k == FN) signature(d, NULL);
        if (d->k == IMPL) {
            Node *t = global(m, d->s);
            if (!t || (t->k != STRUCT && t->k != ENUM) || t->pos.file_id != m)
                error(d->pos, "expected local type for impl");
            EACH(f, d->list) {
                if (method(t, f->s) != f) error(f->pos, "duplicate method");
                signature(f, t);
            }
        }
    }
    entry = global(root, "main");
    if (!entry || entry->pos.file_id != root || entry->k != FN || entry->list ||
        (entry->type != unit && entry->type != integer))
        error(((Span){root, 1, 1}), "expected fn main() or fn main() -> i64");
}

// Signatures shared by the checker and C ABI lowering.
static void builtin(Node *owner, char *s, Node *ret, Node *a, Node *b, bool mut) {
    Node *f = scalar(BUILTIN, s, NULL, 0);
    f->owner = owner; f->type = ret; f->next = builtins; builtins = f;
    if (a) {
        f->list = scalar(PARAM, "", NULL, 0);
        f->list->type = a; f->list->mut = mut;
        if (b) {
            f->list->next = scalar(PARAM, "", NULL, 0);
            f->list->next->type = b;
        }
    }
}

static void primitives(void) {
    builtin(NULL, "print", unit, string, NULL, false);
    builtin(NULL, "println", unit, string, NULL, false);
    builtin(NULL, "eprintln", unit, string, NULL, false);
    builtin(NULL, "read_stdin", string, NULL, NULL, false);
    builtin(NULL, "args_len", integer, NULL, NULL, false);
    builtin(NULL, "args_get", string, integer, NULL, false);
    builtin(NULL, "get_env", string, string, NULL, false);
    builtin(NULL, "has_env", boolean, string, NULL, false);
    builtin(NULL, "mktemp_dir", string, string, NULL, false);
    builtin(NULL, "get_pid", integer, NULL, NULL, false);
    builtin(NULL, "read_link", string, string, NULL, false);
    builtin(NULL, "same_inode", boolean, string, string, false);
    builtin(NULL, "file_exists", boolean, string, NULL, false);
    builtin(NULL, "read_file", string, string, NULL, false);
    builtin(NULL, "write_file", boolean, string, string, false);
    builtin(NULL, "remove_file", boolean, string, NULL, false);
    builtin(NULL, "remove_dir", boolean, string, NULL, false);
    builtin(NULL, "exec", integer, string, vec(string), false);
    builtin(NULL, "i64_to_str", string, integer, NULL, false);
    builtin(NULL, "str_from_bytes", string, vec(byte), NULL, false);
    builtin(NULL, "vec_push_str", unit, vec(byte), string, true);
    builtin(NULL, "panic", never, string, NULL, false);
    builtin(NULL, "exit", never, integer, NULL, false);
    builtin(NULL, "assert", unit, boolean, string, false);
    builtin(integer, "from", integer, byte, NULL, false);
    builtin(byte, "truncate", byte, integer, NULL, false);
    builtin(string, "len", integer, NULL, NULL, false);
    builtin(string, "byte_at", byte, integer, NULL, false);
    builtin(string, "slice", string, integer, integer, false);
}

static Node *primitive(Node *owner, char *s) {
    EACH(f, builtins) if (owner == f->owner && eq(s, f->s)) return f;
    if (owner && owner->k == VEC) {
        Node *e = owner->a;
        if (eq(s, "new")) builtin(owner, s, owner, NULL, NULL, false);
        else if (eq(s, "len")) builtin(owner, s, integer, NULL, NULL, false);
        else if (eq(s, "push")) builtin(owner, s, unit, e, NULL, false);
        else if (eq(s, "pop")) builtin(owner, s, e, NULL, NULL, false);
        else if (eq(s, "get")) builtin(owner, s, e, integer, NULL, false);
        else if (eq(s, "set")) builtin(owner, s, unit, integer, e, false);
        else if (eq(s, "clear")) builtin(owner, s, unit, NULL, NULL, false);
        else return NULL;
        return builtins;
    }
    return NULL;
}

static Node *local(char *s) {
    for (Node *v = locals; v; v = v->scope) if (eq(v->s, s)) return v;
    return NULL;
}

static void bind(Node *x, Node *t) {
    x->type = t; x->scope = locals; locals = x;
}

static Node *check(Node *x, Node *want);
static Node *value(Node *x, Node *want) {
    // Discarding a statement's result never discards an operand's value.
    Node *t = check(x, want == unit || want == never ? NULL : want);
    if (t == unit) error(x->pos, "expected value");
    return t;
}

static void writable(Node *x) {
    if (!x->base || !x->base->mut) error(x->pos, "immutable or non-addressable target");
}

static Node *variant(Node *x, Node *t) {
    if (!t || t->k != ENUM) error(x->pos, "expected enum type for .%s", x->s);
    visible(x, t);
    Node *v = lookup(t->list, x->s);
    if (!v) error(x->pos, "unknown variant '%s'", x->s);
    return v;
}
// Resolve a module/type prefix without treating a local's field as a type.
static Node *prefix(Node *x, Node *want) {
    if (x->k == TYPE) return resolve(x);
    if (x->k == NAME && !local(x->s)) {
        if (eq(x->s, "Vec")) {
            if (!want || want->k != VEC) error(x->pos, "expected Vec type");
            return want;
        }
        if (eq(x->s, "i64")) return integer;
        if (eq(x->s, "u8")) return byte;
        return global(x->pos.file_id, x->s);
    }
    if (x->k == DOT && x->a && x->a->k == NAME) {
        Node *m = prefix(x->a, NULL);
        if (m && m->k == USE) return exported(m->module, x);
    }
    return NULL;
}

static Node *call(Node *x, Node *want) {
    Node *callee = x->a, *f = NULL, *receiver = NULL;
    if (callee->k == NAME) {
        f = global(x->pos.file_id, callee->s);
        if (!f) f = primitive(NULL, callee->s);
    } else if (callee->k == DOT) {
        Node *left = callee->a;
        if (!left) f = variant(callee, want);
        else {
            Node *t = prefix(left, want);
            if (t && t->k == USE) f = exported(t->module, callee);
            else if (t) {
                if (t->k == ENUM) f = lookup(t->list, callee->s);
                if (!f && (t->k == STRUCT || t->k == ENUM)) f = visible(callee, method(t, callee->s));
                if (!f && oneof(callee->s, "from truncate new")) f = primitive(t, callee->s);
            } else {
                receiver = left;
                t = value(left, NULL);
                // A terminating call still has a declared result for method lookup.
                if (t == never && left->k == CALL) t = left->sym->type;
                if (t->k == STRUCT || t->k == ENUM) f = visible(callee, method(t, callee->s));
                else if (!oneof(callee->s, "from truncate new")) f = primitive(t, callee->s);
            }
        }
    }
    if (!f || (f->k != FN && f->k != BUILTIN && f->k != VARIANT))
        error(callee->pos, "unknown function '%s'", callee->s);
    x->sym = f; x->b = receiver;
    Node *p = f->list, *borrow = NULL;
    if (f->k == FN) {
        bool self = p && !p->a;
        if (self != (receiver != NULL)) error(callee->pos, "invalid method receiver");
        if (self) {
            if (p->mut) { writable(receiver); borrow = receiver->base; }
            p = p->next;
        }
    } else if (receiver && oneof(f->s, "push pop set clear")) writable(receiver);
    bool stops = receiver && receiver->type == never;
    EACH(arg, x->list) {
        if (!p) error(arg->pos, "too many arguments");
        if (p->mut != arg->mut) error(arg->pos, "expected %smut argument", p->mut ? "" : "non-");
        if (value(arg->a, p->type) == never) stops = true;
        if (arg->mut) {
            writable(arg->a);
            if (borrow == arg->a->base) error(arg->pos, "mut alias with receiver");
            for (Node *i = x->list; i != arg; i = i->next)
                if (i->mut && i->a->base == arg->a->base) error(arg->pos, "duplicate mut alias");
        }
        p = p->next;
    }
    if (p) error(x->pos, "missing argument");
    return stops ? never : f->type;
}

static Node *unify(Node *x, Node *a, Node *b) {
    if (!a || a == never) return b;
    if (b != never && a != b) error(x->pos, "type mismatch: expected %s, got %s", a->s, b->s);
    return a;
}

static bool numeric(Node *t) { return t == integer || t == byte; }
static Node *binary(Node *x) {
    char *op = x->s;
    bool cmp = prec(op) == 3;
    if (oneof(op, "&& ||")) {
        value(x->a, boolean);
        value(x->b, boolean);
        return boolean;
    }
    Node *a, *b;
    if (cmp && x->a->k == DOT && !x->a->a) {
        b = value(x->b, NULL); a = value(x->a, b);
    } else {
        a = value(x->a, NULL);
        b = value(x->b, a);
    }
    Node *t = unify(x, a, b);
    if (t == never) return never;
    // A unit variant is fully identified by its tag, even in a mixed enum.
    bool tag_only = t->k == ENUM && (!t->payload ||
        (x->a->sym && x->a->sym->k == VARIANT && !x->a->sym->list) ||
        (x->b->sym && x->b->sym->k == VARIANT && !x->b->sym->list));
    if (numeric(t) || (t == string && eq(op, "+")) ||
        (oneof(op, "== !=") && (t == string || t == boolean || tag_only)))
        return (a == never || b == never) ? never : cmp ? boolean : t;
    error(x->pos, "invalid operator '%s' for %s", op, t->s);
}

static Node *check_match(Node *x, Node *want) {
    Node *t = value(x->a, NULL), *result = never;
    if (!numeric(t) && t != string && t != boolean && t->k != ENUM)
        error(x->pos, "invalid match type");
    bool wildcard = false, yes = false, no = false;
    int covered = 0;
    EACH(arm, x->list) {
        Node *p = arm->a, *save = locals;
        if (wildcard) error(p->pos, "unreachable pattern");
        if (p->k == NAME && eq(p->s, "_")) wildcard = true;
        else if (t->k == ENUM) {
            Node *tag = p->k == CALL ? p->a : p;
            if (tag->k != DOT || (tag->a && prefix(tag->a, NULL) != t))
                error(tag->pos, "expected enum pattern");
            Node *v = arm->sym = variant(tag, t);
            for (Node *prev = x->list; prev != arm; prev = prev->next)
                if (prev->sym == v) error(p->pos, "duplicate variant pattern");
            covered++;
            Node *field = v->list;
            EACH(arg, p->list) {
                Node *id = arg->a;
                if (!field || arg->mut || id->k != NAME) error(arg->pos, "invalid payload binding");
                if (!eq(id->s, "_")) {
                    for (Node *i = locals; i != save; i = i->scope)
                        if (eq(i->s, id->s)) error(id->pos, "duplicate binding");
                    bind(id, field->type);
                }
                field = field->next;
            }
            if (field) error(p->pos, "missing payload binding");
        } else {
            if (p->k != LITERAL && !(p->k == UNARY && eq(p->s, "-") && p->a->k == LITERAL))
                error(p->pos, "expected literal pattern");
            value(p, t);
            yes |= eq(p->s, "true"); no |= eq(p->s, "false");
        }
        Node *hint = want ? want : (result == never ? NULL : result);
        Node *u = check(arm->b, hint);
        if (want == unit && u != never) u = unit;
        result = unify(arm, result, u);
        locals = save;
    }
    if (t->k == ENUM) { EACH(v, t->list) covered--; }
    if (!x->list || (!wildcard && !(t == boolean && yes && no) && !(t->k == ENUM && !covered)))
        error(x->pos, "non-exhaustive match");
    return result;
}

static Node *infer(Node *x, Node *want) {
    Node *a = x->a, *b = x->b, *t, *save = locals;
    switch (x->k) {
    case LITERAL:
        if (eq(x->s, "\"")) return string;
        if (eq(x->s, "'")) { x->ir = fmt("%u", (unsigned char)x->ir[0]); return byte; }
        if (oneof(x->s, "true false")) { x->ir = x->s; return boolean; }
        errno = 0;
        char *end;
        int64_t n = strtoll(x->s, &end, !strncmp(x->s, "0x", 2) ? 16 : 10);
        if (errno || *end) error(x->pos, "invalid i64 literal");
        x->ir = fmt("%"PRId64, n);
        return integer;
    case NAME:
        x->base = x->sym = local(x->s);
        if (!x->sym) error(x->pos, "unknown variable '%s'", x->s);
        return x->sym->type;
    case DOT:
        t = a ? prefix(a, NULL) : want;
        if (!a || t) {
            x->sym = variant(x, t);
            if (x->sym->list) error(x->pos, "missing variant payload");
        } else {
            t = value(a, NULL);
            if (t->k != STRUCT) error(x->pos, "expected struct");
            x->sym = visible(x, lookup(t->list, x->s));
            x->base = a->base;
        }
        return x->sym->type;
    case CALL: return call(x, want);
    case INIT:
        t = prefix(a, NULL);
        if (!t || t->k != STRUCT) error(a->pos, "expected struct type");
        EACH(arg, x->list) {
            distinct(x->list, arg);
            arg->sym = visible(arg, lookup(t->list, arg->s));
            value(arg->a, arg->sym->type);
        }
        EACH(f, t->list) if (!lookup(x->list, f->s)) error(x->pos, "missing field '%s'", f->s);
        return t;
    case INDEX:
        t = value(a, NULL);
        if (t->k != VEC) error(x->pos, "expected Vec");
        value(b, integer);
        x->base = a->base;
        return t->a;
    case BINARY: return binary(x);
    case UNARY:
        if (eq(x->s, "!")) { value(a, boolean); return boolean; }
        if (eq(x->s, "-") && a->k == LITERAL && eq(a->s, "9223372036854775808")) {
            a->type = integer; a->ir = a->s; return integer;
        }
        t = value(a, NULL);
        if (t != never && !numeric(t)) error(x->pos, "expected integer");
        return t;
    case LET:
        t = value(a, b ? resolve(b) : NULL);
        if (t == never) error(x->pos, "binding has no value");
        bind(x, t);
        return unit;
    case ASSIGN: {
        t = value(a, NULL); writable(a);
        Node *rhs = value(b, t);
        if (!eq(x->s, "=") && !numeric(t) && !(t == string && eq(x->s, "+=")))
            error(x->pos, "invalid compound assignment");
        // The target keeps its element type even when an index never returns.
        for (Node *p = a; p->k == DOT || p->k == INDEX; p = p->a)
            if (p->k == INDEX && p->b->type == never) return never;
        return rhs == never ? never : unit;
    }
    case RETURN:
        if (a) {
            if (current->type == unit) error(x->pos, "unexpected return value");
            value(a, current->type);
        } else if (current->type != unit) error(x->pos, "missing return value");
        return never;
    case BREAK: case CONTINUE:
        if (!loops) error(x->pos, "%s outside loop", x->s);
        return never;
    case WHILE: case FOR:
        t = value(a, x->k == WHILE ? boolean : b ? integer : NULL);
        if (x->k == FOR) {
            if (b) value(b, integer);
            else if (t->k != VEC) error(x->pos, "expected Vec or range");
            bind(x, b ? integer : t->a);
        }
        loops++; check(x->c, unit); loops--;
        locals = save;
        return unit;
    case IF: {
        value(a, boolean);
        Node *u = check(b, x->c ? want : unit);
        if (!x->c) return unit;
        Node *v = check(x->c, want ? want : u == never ? NULL : u);
        if (want == unit && (u != never || v != never)) return unit;
        return unify(x, u, v);
    }
    case MATCH: return check_match(x, want);
    case BLOCK: {
        Node *result = unit;
        EACH(s, x->list) {
            bool tail = !s->next && !s->semi && result != never;
            t = check(s, tail ? want : unit);
            if (result != never) result = t == never ? never : tail && want != unit ? t : unit;
        }
        locals = save;
        return result;
    }
    default: error(x->pos, "expected expression");
    }
}

static Node *check(Node *x, Node *want) {
    Node *t = infer(x, want);
    if (x->k != LET && x->k != FOR) x->type = t;
    if (want && want != unit && want != never) {
        if (t == unit) error(x->pos, "missing return value or expression");
        unify(x, want, t);
    }
    return t;
}

static void check_fn(Node *f) {
    current = f; locals = NULL;
    EACH(p, f->list) bind(p, p->type);
    check(f->b, f->type);
}

static void functions(void (*visit)(Node *)) {
    for (Module *m = modules; m; m = m->next) EACH(d, m->items) {
        if (d->k == FN) visit(d);
        if (d->k == IMPL) { EACH(f, d->list) visit(f); }
    }
}

// LLVM emission. Buffer each body while writing allocas to the entry block.
// Module constants go straight to the output, before the function definition.
static FILE *out, *allocas, *body;
static bool terminated;
static char *stop, *step;
static char *reg(void) { return fmt("%%r%d", ++serial); }
static char *label(void) { return fmt("L%d", ++serial); }
static void emit(char *f, ...) {
    if (terminated) return;
    va_list ap;
    va_start(ap, f);
    fputs("  ", body); vfprintf(body, f, ap); fputc('\n', body);
    va_end(ap);
}

static char *ins(char *f, ...) {
    if (terminated) return "poison";
    char *r = reg();
    fprintf(body, "  %s = ", r);
    va_list ap;
    va_start(ap, f); vfprintf(body, f, ap); va_end(ap);
    fputc('\n', body);
    return r;
}

static void begin(char *l) { fprintf(body, "%s:\n", l); terminated = false; }
static void jump(char *l) { emit("br label %%%s", l); terminated = true; }
static void branch(char *v, char *yes, char *no) {
    emit("br i1 %s, label %%%s, label %%%s", v, yes, no);
    terminated = true;
}

static void unreachable(void) { emit("unreachable"); terminated = true; }
static char *slot(Node *t) {
    if (t == unit || t == never) return NULL;
    char *p = reg();
    fprintf(allocas, "  %s = alloca %s\n", p, memtype(t));
    return p;
}

static char *load(Node *t, char *p) {
    if (!p) return "poison";
    char *r = ins("load %s, ptr %s", memtype(t), p);
    return t == boolean ? ins("trunc i8 %s to i1", r) : r;
}

static void store(Node *t, char *v, char *p) {
    if (!p) return;
    if (t == boolean) v = ins("zext i1 %s to i8", v);
    emit("store %s %s, ptr %s", memtype(t), v, p);
}

static char *spill(Node *t, char *v) {
    char *p = slot(t);
    store(t, v, p); return p;
}

static char *field(char *type, char *ptr, int i) {
    return ins("getelementptr %s, ptr %s, i32 0, i32 %d", type, ptr, i);
}

static char *extract(Node *t, char *v, int i) {
    return ins("extractvalue %s %s, %d", t->ir, v, i);
}

// A stored value owns its Vec buffers. Detach a temporary before writing
// the destination, which may itself occur inside the source value.
static char *owned(Node *t, char *v) {
    if (!t->copy_fn) return v;
    char *p = spill(t, v);
    emit("call void %s(ptr %s)", t->copy_fn, p);
    return load(t, p);
}

static void copy_fields(Node *decl, char *p) {
    int i = 0;
    EACH(f, decl->list) {
        if (f->type->copy_fn)
            emit("call void %s(ptr %s)", f->type->copy_fn, field(decl->ir, p, i));
        i++;
    }
}

// One helper per Vec-bearing type also handles recursion through Vec[Tree].
static void gen_copy(Node *t) {
    if (!t->copy_fn) return;
    body = allocas = out;
    terminated = false;
    char *p = reg();
    fprintf(out, "define internal void %s(ptr %s) {\n", t->copy_fn, p);
    if (t->k == VEC) {
        Node *elem = t->a;
        char *index = elem->copy_fn ? spill(integer, "0") : NULL;
        char *len = load(integer, field(t->ir, p, 1));
        char *empty = label(), *copy = label(), *done = label();
        branch(ins("icmp eq i64 %s, 0", len), empty, copy);
        begin(empty);
        store(t, "zeroinitializer", p);
        jump(done);
        begin(copy);
        // grow allocates a distinct buffer and copies len elements. Base
        // capacity on len so repeated copies don't double spare capacity.
        store(integer, len, field(t->ir, p, 2));
        emit("call void @rn_vec_grow(ptr %s, i64 %zu)", p, elem->size);
        if (index) {
            char *data = ins("load ptr, ptr %s", p);
            char *next = label();
            jump(next); begin(next);
            char *i = load(integer, index);
            char *item = ins("getelementptr %s, ptr %s, i64 %s", memtype(elem), data, i);
            emit("call void %s(ptr %s)", elem->copy_fn, item);
            char *inc = ins("add i64 %s, 1", i);
            store(integer, inc, index);
            branch(ins("icmp eq i64 %s, %s", inc, len), done, next);
        } else jump(done);
        begin(done);
    } else if (t->k == STRUCT) copy_fields(t, p);
    else {
        char *tag = load(integer, p);
        EACH(v, t->list) if (v->list) {
            char *hit = label(), *next = label();
            branch(ins("icmp eq i64 %s, %d", tag, v->index), hit, next);
            begin(hit);
            copy_fields(v, field(t->ir, p, 1));
            jump(next); begin(next);
        }
    }
    emit("ret void");
    fputs("}\n", out);
}

static char *constant(char *s, size_t n) {
    char *g = fmt("@s%d", ++serial);
    fprintf(out, "%s = private constant [%zu x i8] c\"", g, n);
    for (size_t i = 0; i < n; i++) {
        unsigned char c = s[i];
        if (c < 32 || c > 126 || c == '"' || c == '\\') fprintf(out, "\\%02X", c);
        else fputc(c, out);
    }
    fputs("\"\n", out);
    return g;
}

static void guard(char *ok, char *msg) {
    if (terminated) return;
    char *pass = label(), *fail = label();
    branch(ok, pass, fail);
    begin(fail);
    size_t len = strlen(msg);
    emit("call void @rn_panic(ptr %s, i64 %zu)", constant(msg, len), len);
    unreachable(); begin(pass);
}

static char *generate(Node *x);
static char *element(Node *t, char *v, char *i) {
    char *len = extract(t, v, 1);
    guard(ins("icmp ult i64 %s, %s", i, len), "index out of bounds");
    return ins("getelementptr %s, ptr %s, i64 %s", t == string ? "i8" : memtype(t->a), extract(t, v, 0), i);
}

// Preserve left-to-right effects, but never keep a pointer into a Vec
// across an expression that might replace, grow or clear that Vec.
static void indices(Node *x) {
    if (!x->base || x->k == NAME) return;
    indices(x->a);
    if (terminated) return;
    if (x->k == INDEX && !x->ir) x->ir = generate(x->b);
}

static char *address(Node *x) {
    if (x->k == NAME) return x->sym->addr;
    if (x->k == DOT && x->sym->k == FIELD) {
        char *p = address(x->a);
        if (terminated) return "poison";
        return field(x->a->type->ir, p, x->sym->index);
    }
    if (x->k == INDEX) {
        indices(x);
        if (terminated) return "poison";
        char *v = generate(x->a);
        if (terminated) return "poison";
        char *i = x->base ? x->ir : generate(x->b);
        if (terminated) return "poison";
        return element(x->a->type, v, i);
    }
    char *v = generate(x);
    if (terminated) return "poison";
    return spill(x->type, v);
}

static char *strargs(char *v) {
    char *p = extract(string, v, 0);
    return fmt("ptr %s, i64 %s", p, extract(string, v, 1));
}

static char *operation(char *op, Node *t, char *a, char *b) {
    if (t == string) {
        char *left = strargs(a), *right = strargs(b);
        if (eq(op, "+")) {
            char *p = slot(string);
            emit("call void @rn_str_concat(%s, %s, ptr %s)", left, right, p);
            return load(string, p);
        }
        char *r = ins("call i64 @rn_str_eq(%s, %s)", left, right);
        return ins("icmp %s i64 %s, 0", eq(op, "==") ? "ne" : "eq", r);
    }
    if (t->k == ENUM) {
        a = extract(t, a, 0); b = extract(t, b, 0);
        t = integer;
    }
    static const char *ops[][3] = {
        {"+", "add", NULL}, {"-", "sub", NULL}, {"*", "mul", NULL},
        {"/", "sdiv", "udiv"}, {"%", "srem", "urem"},
        {"<<", "shl", NULL}, {">>", "ashr", "lshr"}, {"&", "and", NULL}, {"|", "or", NULL}, {"^", "xor", NULL},
        {"==", "icmp eq", NULL}, {"!=", "icmp ne", NULL}, {"<", "icmp slt", "icmp ult"},
        {">", "icmp sgt", "icmp ugt"}, {"<=", "icmp sle", "icmp ule"}, {">=", "icmp sge", "icmp uge"}
    };
    if (oneof(op, "/ %")) guard(ins("icmp ne %s %s, 0", t->ir, b), "division by zero");
    for (size_t i = 0; i < sizeof ops / sizeof *ops; i++)
        if (eq(op, ops[i][0]))
            return ins("%s %s %s, %s", ops[i][t == byte && ops[i][2] ? 2 : 1], t->ir, a, b);
    abort();
}

static char *logic(Node *x, char *a) {
    char *rhs = label(), *end = label(), *p = spill(boolean, a);
    if (eq(x->s, "&&")) branch(a, rhs, end); else branch(a, end, rhs);
    begin(rhs);
    char *v = generate(x->b);
    if (!terminated) {
        store(boolean, v, p);
        jump(end);
    }
    // The short-circuit edge still reaches end even if the RHS returned.
    begin(end);
    return load(boolean, p);
}

static char *make_enum(Node *x) {
    Node *v = x->sym, *t = v->type;
    char *p = slot(t);
    store(t, "zeroinitializer", p);
    store(integer, fmt("%d", v->index), p);
    if (v->list) {
        char *payload = field(t->ir, p, 1);
        int i = 0;
        EACH(arg, x->list) {
            char *val = generate(arg->a);
            if (terminated) return "poison";
            store(arg->a->type, val, field(v->ir, payload, i++));
        }
    }
    return load(t, p);
}

static char *vec_method(Node *x, char *name) {
    if (eq(name, "new")) return "zeroinitializer";
    Node *t = x->b->type, *elem = t->a;
    indices(x->b);
    char *p = x->b->base ? NULL : address(x->b);
    if (terminated) return "poison";
    char *a = x->list ? generate(x->list->a) : NULL;
    if (terminated) return "poison";
    char *b = x->list && x->list->next ? generate(x->list->next->a) : NULL;
    if (terminated) return "poison";
    if (x->b->base) p = address(x->b);
    char *v = load(t, p);
    char *len = extract(t, v, 1);
    if (eq(name, "len")) return len;
    if (eq(name, "get")) return load(elem, element(t, v, a));
    if (eq(name, "set")) {
        char *dest = element(t, v, a);
        store(elem, owned(elem, b), dest);
    } else {
        char *lenptr = field(t->ir, p, 1);
        if (eq(name, "clear")) store(integer, "0", lenptr);
        else if (eq(name, "pop")) {
            char *last = ins("sub i64 %s, 1", len);
            char *r = load(elem, element(t, v, last));
            store(integer, last, lenptr); return r;
        } else {
            char *grow = label(), *append = label();
            branch(ins("icmp eq i64 %s, %s", len, extract(t, v, 2)), grow, append);
            begin(grow);
            emit("call void @rn_vec_grow(ptr %s, i64 %zu)", p, elem->size);
            jump(append); begin(append);
            char *data = ins("load ptr, ptr %s", p);
            char *dest = ins("getelementptr %s, ptr %s, i64 %s", memtype(elem), data, len);
            store(elem, owned(elem, a), dest);
            store(integer, ins("add i64 %s, 1", len), lenptr);
        }
    }
    return "poison";
}

static char *intrinsic(Node *x) {
    Node *f = x->sym, *t = x->type;
    char *s = f->s;
    if (f->owner && f->owner->k == VEC) return vec_method(x, s);
    char *v = x->b ? generate(x->b) : NULL;
    if (terminated) return "poison";
    Node *first = x->list;
    if (first && first->mut) indices(first->a);
    char *a = first && !first->mut ? generate(first->a) : NULL;
    if (terminated) return "poison";
    char *b = first && first->next ? generate(first->next->a) : NULL;
    if (terminated) return "poison";
    if (first && first->mut) a = address(first->a);
    if (eq(s, "from")) return ins("zext i8 %s to i64", a);
    if (eq(s, "truncate")) return ins("trunc i64 %s to i8", a);
    if (eq(s, "len")) return extract(string, v, 1);
    if (eq(s, "byte_at")) return load(byte, element(string, v, a));
    if (eq(s, "slice")) {
        char *order = ins("icmp ule i64 %s, %s", a, b);
        char *limit = ins("icmp ule i64 %s, %s", b, extract(string, v, 1));
        guard(ins("and i1 %s, %s", order, limit), "slice out of bounds");
        char *start = ins("getelementptr i8, ptr %s, i64 %s", extract(string, v, 0), a);
        char *r = ins("insertvalue %%rn.str poison, ptr %s, 0", start);
        return ins("insertvalue %%rn.str %s, i64 %s, 1", r, ins("sub i64 %s, %s", b, a));
    }
    if (eq(s, "assert")) {
        char *ok = label(), *fail = label();
        branch(a, ok, fail); begin(fail);
        emit("call void @rn_panic(%s)", strargs(b));
        unreachable(); begin(ok);
        return "poison";
    }
    char *args = "";
    EACH(arg, first) {
        Node *u = arg->a->type;
        char *val = arg == first ? a : b;
        char *part = u == string ? strargs(val) : u->k == VEC ?
            fmt("ptr %s", arg->mut ? val : spill(u, val)) : fmt("i64 %s", val);
        args = fmt("%s%s%s", args, *args ? ", " : "", part);
    }
    if (t == string) {
        char *dest = slot(t);
        emit("call void @rn_%s(%s%sptr %s)", s, args, *args ? ", " : "", dest);
        return load(t, dest);
    }
    if (t == integer || t == boolean) {
        char *r = ins("call i64 @rn_%s(%s)", s, args);
        return t == boolean ? ins("icmp ne i64 %s, 0", r) : r;
    }
    emit("call void @rn_%s(%s)", s, args);
    if (t == never) unreachable();
    return "poison";
}

static char *invoke(Node *x) {
    Node *f = x->sym;
    if (f->k == VARIANT) return make_enum(x);
    if (f->k == BUILTIN) return intrinsic(x);
    char *self = NULL;
    if (x->b) {
        if (f->list->mut) indices(x->b);
        else self = generate(x->b);
        if (terminated) return "poison";
        if (!f->list->mut) self = owned(x->b->type, self);
    }
    // Snapshot each value before later arguments can mutate its Vec buffers.
    EACH(a, x->list) {
        if (a->mut) indices(a->a);
        else a->ir = generate(a->a);
        if (terminated) return "poison";
        if (!a->mut) a->ir = owned(a->a->type, a->ir);
    }
    Node *arg = x->list;
    char *args = "";
    EACH(p, f->list) {
        Node *e = p->a ? arg->a : x->b;
        char *v = p->mut ? address(e) : p->a ? arg->ir : self;
        args = fmt("%s%s%s %s", args, *args ? ", " : "", p->mut ? "ptr" : p->type->ir, v);
        if (p->a) arg = arg->next;
    }
    if (x->type == unit) {
        emit("call void %s(%s)", f->ir, args);
        return "poison";
    }
    return ins("call %s %s(%s)", x->type->ir, f->ir, args);
}

static bool emit_arm(Node *arm, Node *t, char *dest, char *end) {
    if (arm) {
        char *v = generate(arm);
        if (terminated) return false;
        store(t, v, dest);
    }
    jump(end);
    return true;
}

static char *selection(Node *x) {
    Node *t = x->type;
    char *v = generate(x->a);
    if (terminated) return "poison";
    char *dest = slot(t), *end = label();
    bool reaches_end = false;
    if (x->k == IF) {
        char *yes = label(), *no = label();
        branch(v, yes, no);
        begin(yes);
        reaches_end = emit_arm(x->b, t, dest, end);
        begin(no);
        reaches_end |= emit_arm(x->c, t, dest, end);
    } else {
        Node *u = x->a->type;
        char *obj = u->k == ENUM ? spill(u, v) : NULL;
        EACH(arm, x->list) {
            char *hit = label(), *next = label();
            Node *tag = arm->sym;
            if (tag)
                branch(ins("icmp eq i64 %s, %d", extract(u, v, 0), tag->index), hit, next);
            else if (arm->a->k == NAME) jump(hit);
            else branch(operation("==", u, v, generate(arm->a)), hit, next);
            begin(hit);
            if (tag && tag->list) {
                char *payload = field(u->ir, obj, 1);
                int i = 0;
                EACH(arg, arm->a->list) arg->a->addr = field(tag->ir, payload, i++);
            }
            reaches_end |= emit_arm(arm->b, t, dest, end);
            begin(next);
        }
        unreachable();
    }
    if (!reaches_end) return "poison";
    begin(end);
    return load(t, dest);
}

static void loop(Node *x) {
    char *oldstep = step, *oldstop = stop;
    char *cond = label(), *run = label(), *done = label(), *advance = label();
    char *index = NULL, *limit = NULL, *v = NULL;
    if (x->k == FOR) {
        v = generate(x->a);
        if (terminated) return;
        index = spill(integer, x->b ? v : "0");
        limit = x->b ? generate(x->b) : extract(x->a->type, v, 1);
        if (terminated) return;
        x->addr = slot(x->type);
    }
    jump(cond); begin(cond);
    char *i = NULL;
    if (x->k == WHILE) {
        char *test = generate(x->a);
        if (terminated) return;
        branch(test, run, done);
    } else {
        i = load(integer, index);
        branch(ins("icmp %s i64 %s, %s", x->inclusive ? "sle" : "slt", i, limit), run, done);
    }
    begin(run);
    if (index) {
        char *val = x->b ? i : load(x->type, element(x->a->type, v, i));
        store(x->type, val, x->addr);
    }
    step = index ? advance : cond; stop = done;
    generate(x->c); jump(step);
    if (index) {
        begin(advance);
        if (x->inclusive) {
            char *inc = label();
            branch(ins("icmp eq i64 %s, %s", i, limit), done, inc);
            begin(inc);
        }
        store(integer, ins("add i64 %s, 1", i), index);
        jump(cond);
    }
    begin(done); step = oldstep; stop = oldstop;
}

static char *generate(Node *x) {
    if (terminated) return "poison";
    Node *t = x->type, *a = x->a, *b = x->b;
    char *v, *p;
    switch (x->k) {
    case BLOCK:
        v = "poison";
        EACH(s, x->list) {
            v = generate(s);
            if (terminated) break;
        }
        return v;
    case LET:
        v = generate(a);
        if (terminated) return "poison";
        x->addr = spill(t, owned(t, v)); break;
    case LITERAL:
        if (t == string) return fmt("{ ptr %s, i64 %zu }", constant(x->ir, x->size), x->size);
        return x->ir;
    case DOT: case NAME: case INDEX:
        if (x->k == DOT && x->sym->k == VARIANT) return make_enum(x);
        p = address(x);
        if (terminated) return "poison";
        return load(t, p);
    case CALL: return invoke(x);
    case INIT:
        p = slot(t);
        EACH(arg, x->list) {
            v = generate(arg->a);
            if (terminated) return "poison";
            store(arg->sym->type, v, field(t->ir, p, arg->sym->index));
        }
        return load(t, p);
    case UNARY:
        v = generate(a);
        if (terminated) return "poison";
        if (eq(x->s, "-")) return ins("sub %s 0, %s", t->ir, v);
        return ins("xor %s %s, -1", t->ir, v);
    case BINARY:
        v = generate(a);
        if (terminated) return "poison";
        if (oneof(x->s, "&& ||")) return logic(x, v);
        p = generate(b);
        if (terminated) return "poison";
        return operation(x->s, a->type, v, p);
    case ASSIGN:
        indices(a);
        if (terminated) return "poison";
        p = eq(x->s, "=") ? NULL : load(a->type, address(a));
        v = generate(b);
        if (terminated) return "poison";
        if (p) v = operation(fmt("%c", x->s[0]), a->type, p, v);
        p = address(a);
        store(a->type, owned(a->type, v), p);
        break;
    case IF: case MATCH: return selection(x);
    case WHILE: case FOR: loop(x); break;
    case BREAK: jump(stop); break;
    case CONTINUE: jump(step); break;
    case RETURN:
        if (a) emit("ret %s %s", current->type->ir, generate(a));
        else emit("ret void");
        terminated = true; break;
    default: abort();
    }
    return "poison";
}

static void gen_fn(Node *f) {
    current = f;
    char *entry_text, *code;
    size_t n, m;
    allocas = open_memstream(&entry_text, &n);
    body = open_memstream(&code, &m);
    if (!allocas || !body) error(f->pos, "cannot open IR buffers");
    terminated = false;
    fprintf(allocas, "define %s %s(", f->type->ir, f->ir);
    EACH(p, f->list) {
        p->ir = reg();
        fprintf(allocas, "%s%s %s", p == f->list ? "" : ", ", p->mut ? "ptr" : p->type->ir, p->ir);
    }
    fputs(") {\nentry:\n", allocas);
    EACH(p, f->list) p->addr = p->mut ? p->ir : spill(p->type, p->ir);
    char *v = generate(f->b);
    if (f->type == unit) emit("ret void");
    else emit("ret %s %s", f->type->ir, v);
    if (fclose(allocas) || fclose(body)) error(f->pos, "IR buffer write failed");
    fprintf(out, "%s%s}\n\n", entry_text, code);
    free(entry_text); free(code);
}

static void irgen(void) {
    fputs("target triple = \"x86_64-pc-linux-gnu\"\n"
          "%rn.str = type { ptr, i64 }\n%rn.vec = type { ptr, i64, i64 }\n"
          "declare void @rn_rt_init(i32, ptr)\n"
          "declare void @rn_panic(ptr, i64) noreturn\n"
          "declare void @rn_exit(i64) noreturn\n"
          "declare void @rn_vec_grow(ptr, i64)\n"
          "declare i64 @rn_str_eq(ptr, i64, ptr, i64)\n"
          "declare void @rn_str_concat(ptr, i64, ptr, i64, ptr)\n"
          "declare void @rn_i64_to_str(i64, ptr)\n"
          "declare void @rn_str_from_bytes(ptr, ptr)\n"
          "declare void @rn_vec_push_str(ptr, ptr, i64)\n"
          "declare void @rn_print(ptr, i64)\n"
          "declare void @rn_println(ptr, i64)\n"
          "declare void @rn_eprintln(ptr, i64)\n"
          "declare void @rn_read_stdin(ptr)\n"
          "declare i64 @rn_args_len()\n"
          "declare void @rn_args_get(i64, ptr)\n"
          "declare void @rn_get_env(ptr, i64, ptr)\n"
          "declare i64 @rn_has_env(ptr, i64)\n"
          "declare void @rn_mktemp_dir(ptr, i64, ptr)\n"
          "declare i64 @rn_get_pid()\n"
          "declare void @rn_read_link(ptr, i64, ptr)\n"
          "declare i64 @rn_same_inode(ptr, i64, ptr, i64)\n"
          "declare i64 @rn_file_exists(ptr, i64)\n"
          "declare void @rn_read_file(ptr, i64, ptr)\n"
          "declare i64 @rn_write_file(ptr, i64, ptr, i64)\n"
          "declare i64 @rn_remove_file(ptr, i64)\n"
          "declare i64 @rn_remove_dir(ptr, i64)\n"
          "declare i64 @rn_exec(ptr, i64, ptr)\n", out);
    for (Module *m = modules; m; m = m->next) EACH(d, m->items) {
        if (d->k == STRUCT) {
            fprintf(out, "%s = type { ", d->ir);
            EACH(f, d->list) fprintf(out, "%s%s", f == d->list ? "" : ", ", memtype(f->type));
            fputs(" }\n", out);
        }
        if (d->k == ENUM) {
            fprintf(out, "%s = type { i64", d->ir);
            if (d->payload) fprintf(out, ", [%zu x i8]", d->size - 8);
            fputs(" }\n", out);
        }
    }
    EACH(t, vectors) gen_copy(t);
    for (Module *m = modules; m; m = m->next) EACH(d, m->items)
        if (d->k == STRUCT || d->k == ENUM) gen_copy(d);
    functions(gen_fn);
    fputs("define i32 @main(i32 %argc, ptr %argv) {\n  call void @rn_rt_init(i32 %argc, ptr %argv)\n", out);
    if (entry->type == unit) fprintf(out, "  call void %s()\n  ret i32 0\n", entry->ir);
    else fprintf(out, "  %%code = call i64 %s()\n  %%rc = trunc i64 %%code to i32\n  ret i32 %%rc\n", entry->ir);
    fputs("}\n", out);
}

static int spawn(char **av) {
    pid_t pid = fork();
    if (pid < 0) { perror("fork"); return 1; }
    if (!pid) {
        execvp(av[0], av);
        perror(av[0]); _exit(127);
    }
    int status;
    while (waitpid(pid, &status, 0) < 0)
        if (errno != EINTR) { perror("waitpid"); return 1; }
    return WIFEXITED(status) ? WEXITSTATUS(status) : 128 + WTERMSIG(status);
}

static char *runtime(void) {
    char *path = getenv("RAYN_RT_PATH");
    if (path) return path;
    char exe[PATH_MAX + 1];
    ssize_t n = readlink("/proc/self/exe", exe, PATH_MAX);
    if (n < 0 || n == PATH_MAX) error(entry->pos, "cannot locate executable");
    exe[n] = 0; *strrchr(exe, '/') = 0;
    path = fmt("%s/rayn_rt.o", exe);
    return access(path, F_OK) == 0 ? path : fmt("%s/../runtime/rayn_rt.c", exe);
}

static int usage(void) {
    fputs("usage: rayn0 check <input.rn>\n"
          "       rayn0 build <input.rn> -o <out> [--emit-llvm <out.ll>]\n"
          "       rayn0 run <input.rn> [-- args...]\n", stderr);
    return 2;
}

static bool same_inode(char *a, char *b) {
    struct stat sa, sb;
    return eq(a, b) || (stat(a, &sa) == 0 && stat(b, &sb) == 0 &&
                        sa.st_dev == sb.st_dev && sa.st_ino == sb.st_ino);
}

static char *parent_dir(char *path, char *slash) {
    if (!slash) return "./";
    return fmt("%.*s", (int)(slash - path + 1), path);
}

// stat cannot identify aliases of a file that hasn't been created yet.
// Resolve the last component, keeping relative targets local to their link.
static char *link_target(char *path) {
    char target[PATH_MAX + 1];
    for (int hops = 0; hops <= 40; hops++) {
        ssize_t n = readlink(path, target, PATH_MAX);
        if (n < 0) {
            if (errno == EINVAL || errno == ENOENT) return path;
            perror(path);
            return NULL;
        }
        if (n == PATH_MAX || hops == 40) break;
        target[n] = 0;
        path = target[0] == '/' ? fmt("%s", target) :
            fmt("%s%s", parent_dir(path, strrchr(path, '/')), target);
    }
    fprintf(stderr, "cannot resolve symbolic link: %s\n", path);
    return NULL;
}

static bool same_file(char *a, char *b) {
    if (same_inode(a, b)) return true;
    // New outputs have no inode yet. Compare names within resolved directories.
    char *sa = strrchr(a, '/'), *sb = strrchr(b, '/');
    return eq(sa ? sa + 1 : a, sb ? sb + 1 : b) &&
           same_inode(parent_dir(a, sa), parent_dir(b, sb));
}
#ifdef __clang__
#pragma clang attribute pop
#endif

int main(int argc, char **argv) {
    if (argc < 3 || argv[2][0] == '-') return usage();
    bool run = eq(argv[1], "run");
    char *bin = NULL, *ir = NULL;
    if (run) {
        if (argc > 3 && !eq(argv[3], "--")) return usage();
        bin = fmt("/tmp/rayn0_run_%ld", (long)getpid());
    } else if (eq(argv[1], "build")) {
        for (int i = 3; i < argc; i += 2) {
            if (i + 1 == argc || argv[i + 1][0] == '-') return usage();
            if (eq(argv[i], "-o") && !bin) bin = argv[i + 1];
            else if (eq(argv[i], "--emit-llvm") && !ir) ir = argv[i + 1];
            else return usage();
        }
        if (!bin) return usage();
    } else if (!eq(argv[1], "check") || argc != 3) return usage();
    char *path = argv[2];
    char *slash = strrchr(path, '/');
    dir = slash ? fmt("%.*s", (int)(slash - path), path) : ".";
    root = load_module(path, (Span){0});
    declare(); primitives(); functions(check_fn);
    if (!bin) return 0;
    char *rt = runtime();
    char *bin_path = link_target(bin), *rt_path = link_target(rt);
    char *ir_path = ir ? link_target(ir) : NULL;
    if (!bin_path || !rt_path || (ir && !ir_path)) return 2;
    if (ir && same_file(ir_path, bin_path)) return usage();
    for (Module *m = modules; m; m = m->next)
        if (same_file(bin_path, m->path) || (ir && same_file(ir_path, m->path)))
            error(m->items ? m->items->pos : (Span){m, 1, 1}, "output would overwrite input");
    if (same_file(bin_path, rt_path) || (ir && same_file(ir_path, rt_path)))
        error(entry->pos, "output would overwrite runtime input");
    char tmp[] = "/tmp/rayn0_XXXXXX";
    bool temporary = !ir;
    if (temporary) {
        if (!mkdtemp(tmp)) { perror("mkdtemp"); return 1; }
        ir_path = ir = fmt("%s/program.ll", tmp);
    }
    int status = 1;
    bool reserved = false;
    if (run) {
        FILE *file = fopen(bin, "wx");
        if (!file) { perror(bin); goto cleanup; }
        reserved = true;
        if (fclose(file)) { perror(bin); goto cleanup; }
    }
    out = fopen(ir_path, "wx");
    bool created = out != NULL;
    if (!out && errno == EEXIST) out = fopen(ir_path, "w");
    if (!out) { perror(ir); goto cleanup; }
    irgen();
    if (fclose(out)) { perror(ir); goto cleanup; }
    // A dangling link can now resolve. Recheck the actual linker inputs.
    if (same_inode(ir, bin) || same_inode(ir, rt) || same_inode(bin, rt)) {
        fprintf(stderr, "conflicting output or runtime paths\n");
        if (created && !temporary) unlink(ir_path);
        status = 2;
        goto cleanup;
    }
    char *cc[] = {"clang", "-O2", "-fuse-ld=lld", "-Wno-override-module", ir, rt, "-o", bin, NULL};
    if (!spawn(cc)) {
        status = 0;
        if (run) {
            int i = argc > 3 ? 3 : 2;
            argv[i] = bin;
            status = spawn(argv + i);
        }
    }
cleanup:
    if (temporary) { unlink(ir); rmdir(tmp); }
    if (reserved) unlink(bin);
    return status;
}
