#ifndef SILICO_GPU_MOCK_ERL_NIF_H
#define SILICO_GPU_MOCK_ERL_NIF_H

#include <stdarg.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

typedef enum {
    MOCK_T_NIL = 0,
    MOCK_T_ATOM,
    MOCK_T_INT,
    MOCK_T_UINT,
    MOCK_T_BIN,
    MOCK_T_CONS,
    MOCK_T_TUPLE2,
    MOCK_T_MAP,
    MOCK_T_BADARG
} MockTermKind;

typedef struct MockTerm MockTerm;

typedef struct {
    MockTerm *key;
    MockTerm *val;
} MockMapEntry;

struct MockTerm {
    MockTermKind kind;
    struct MockTerm *next_alloc;
    union {
        char *atom;
        int64_t iv;
        uint64_t uv;
        struct {
            unsigned char *data;
            size_t size;
        } bin;
        struct {
            MockTerm *head;
            MockTerm *tail;
        } cons;
        struct {
            MockTerm *a;
            MockTerm *b;
        } tuple2;
        struct {
            MockMapEntry *entries;
            size_t count;
            size_t cap;
        } map;
    } u;
};

typedef MockTerm *ERL_NIF_TERM;

typedef struct {
    MockTerm *allocs;
    MockTerm nil_term;
    MockTerm badarg_term;
    void *priv_data;
} ErlNifEnv;

typedef struct {
    size_t size;
    unsigned char *data;
} ErlNifBinary;

typedef struct {
    const char *name;
    unsigned int arity;
    ERL_NIF_TERM (*fptr)(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]);
    unsigned int flags;
} ErlNifFunc;

#define ERL_NIF_DIRTY_JOB_IO_BOUND 2u
#define ERL_NIF_INIT(NAME, FUNCS, LOAD, RELOAD, UPGRADE, UNLOAD) \
    static inline void silico_mock_nif_init_unused(void) { \
        (void)(FUNCS); (void)(LOAD); (void)(UPGRADE); (void)(UNLOAD); \
    }

static inline void mock_env_init(ErlNifEnv *env) {
    memset(env, 0, sizeof(*env));
    env->nil_term.kind = MOCK_T_NIL;
    env->badarg_term.kind = MOCK_T_BADARG;
}

static inline void mock_env_init_with_priv(ErlNifEnv *env, void *priv_data) {
    mock_env_init(env);
    env->priv_data = priv_data;
}

static inline void *enif_priv_data(ErlNifEnv *env) {
    return env ? env->priv_data : NULL;
}

static inline void mock_env_destroy(ErlNifEnv *env) {
    MockTerm *cur = env->allocs;
    while (cur) {
        MockTerm *next = cur->next_alloc;
        if (cur->kind == MOCK_T_ATOM) {
            free(cur->u.atom);
        } else if (cur->kind == MOCK_T_BIN) {
            free(cur->u.bin.data);
        } else if (cur->kind == MOCK_T_MAP) {
            free(cur->u.map.entries);
        }
        free(cur);
        cur = next;
    }
    env->allocs = NULL;
}

static inline MockTerm *mock_alloc_term(ErlNifEnv *env, MockTermKind kind) {
    MockTerm *t = (MockTerm *)calloc(1, sizeof(MockTerm));
    if (!t) abort();
    t->kind = kind;
    t->next_alloc = env->allocs;
    env->allocs = t;
    return t;
}

static inline void *enif_alloc(size_t size) {
    return malloc(size);
}

static inline void enif_free(void *ptr) {
    free(ptr);
}

static inline ERL_NIF_TERM enif_make_badarg(ErlNifEnv *env) {
    return &env->badarg_term;
}

static inline ERL_NIF_TERM enif_make_atom(ErlNifEnv *env, const char *name) {
    MockTerm *t = mock_alloc_term(env, MOCK_T_ATOM);
    size_t len = strlen(name);
    t->u.atom = (char *)malloc(len + 1);
    if (!t->u.atom) abort();
    memcpy(t->u.atom, name, len + 1);
    return t;
}

static inline unsigned char *enif_make_new_binary(ErlNifEnv *env, size_t size, ERL_NIF_TERM *term) {
    MockTerm *t = mock_alloc_term(env, MOCK_T_BIN);
    t->u.bin.size = size;
    t->u.bin.data = (unsigned char *)calloc(size > 0 ? size : 1, 1);
    if (!t->u.bin.data) abort();
    *term = t;
    return t->u.bin.data;
}

static inline int enif_inspect_binary(ErlNifEnv *env, ERL_NIF_TERM term, ErlNifBinary *bin) {
    (void)env;
    if (!term || term->kind != MOCK_T_BIN) return 0;
    bin->data = term->u.bin.data;
    bin->size = term->u.bin.size;
    return 1;
}

static inline ERL_NIF_TERM enif_make_int(ErlNifEnv *env, int i) {
    MockTerm *t = mock_alloc_term(env, MOCK_T_INT);
    t->u.iv = (int64_t)i;
    return t;
}

static inline ERL_NIF_TERM enif_make_int64(ErlNifEnv *env, int64_t i) {
    MockTerm *t = mock_alloc_term(env, MOCK_T_INT);
    t->u.iv = i;
    return t;
}

static inline ERL_NIF_TERM enif_make_uint(ErlNifEnv *env, unsigned int u) {
    MockTerm *t = mock_alloc_term(env, MOCK_T_UINT);
    t->u.uv = (uint64_t)u;
    return t;
}

static inline ERL_NIF_TERM enif_make_uint64(ErlNifEnv *env, uint64_t u) {
    MockTerm *t = mock_alloc_term(env, MOCK_T_UINT);
    t->u.uv = u;
    return t;
}

static inline ERL_NIF_TERM enif_make_list(ErlNifEnv *env, unsigned int cnt, ...) {
    if (cnt == 0) return &env->nil_term;
    va_list ap;
    va_start(ap, cnt);
    ERL_NIF_TERM *items = (ERL_NIF_TERM *)malloc(sizeof(ERL_NIF_TERM) * cnt);
    if (!items) abort();
    for (unsigned int i = 0; i < cnt; i++) {
        items[i] = va_arg(ap, ERL_NIF_TERM);
    }
    va_end(ap);
    ERL_NIF_TERM acc = &env->nil_term;
    for (unsigned int i = cnt; i > 0; i--) {
        MockTerm *c = mock_alloc_term(env, MOCK_T_CONS);
        c->u.cons.head = items[i - 1];
        c->u.cons.tail = acc;
        acc = c;
    }
    free(items);
    return acc;
}

static inline ERL_NIF_TERM enif_make_list_cell(ErlNifEnv *env, ERL_NIF_TERM head, ERL_NIF_TERM tail) {
    MockTerm *c = mock_alloc_term(env, MOCK_T_CONS);
    c->u.cons.head = head;
    c->u.cons.tail = tail;
    return c;
}

static inline ERL_NIF_TERM enif_make_list_from_array(ErlNifEnv *env, const ERL_NIF_TERM arr[], unsigned int cnt) {
    ERL_NIF_TERM acc = &env->nil_term;
    for (unsigned int i = cnt; i > 0; i--) {
        acc = enif_make_list_cell(env, arr[i - 1], acc);
    }
    return acc;
}

static inline int enif_get_list_cell(ErlNifEnv *env, ERL_NIF_TERM list, ERL_NIF_TERM *head, ERL_NIF_TERM *tail) {
    (void)env;
    if (!list || list->kind != MOCK_T_CONS) return 0;
    *head = list->u.cons.head;
    *tail = list->u.cons.tail;
    return 1;
}

static inline int enif_is_empty_list(ErlNifEnv *env, ERL_NIF_TERM term) {
    (void)env;
    return term && term->kind == MOCK_T_NIL;
}

static inline ERL_NIF_TERM enif_make_tuple2(ErlNifEnv *env, ERL_NIF_TERM a, ERL_NIF_TERM b) {
    MockTerm *t = mock_alloc_term(env, MOCK_T_TUPLE2);
    t->u.tuple2.a = a;
    t->u.tuple2.b = b;
    return t;
}

static inline int mock_term_key_eq(const MockTerm *a, const MockTerm *b) {
    if (!a || !b || a->kind != b->kind) return 0;
    if (a->kind == MOCK_T_ATOM) return strcmp(a->u.atom, b->u.atom) == 0;
    if (a->kind == MOCK_T_BIN) {
        return a->u.bin.size == b->u.bin.size &&
               (a->u.bin.size == 0 || memcmp(a->u.bin.data, b->u.bin.data, a->u.bin.size) == 0);
    }
    if (a->kind == MOCK_T_INT) return a->u.iv == b->u.iv;
    if (a->kind == MOCK_T_UINT) return a->u.uv == b->u.uv;
    return 0;
}

static inline ERL_NIF_TERM enif_make_new_map(ErlNifEnv *env) {
    return mock_alloc_term(env, MOCK_T_MAP);
}

static inline int enif_make_map_put(
    ErlNifEnv *env,
    ERL_NIF_TERM map_in,
    ERL_NIF_TERM key,
    ERL_NIF_TERM val,
    ERL_NIF_TERM *map_out
) {
    if (!map_in || map_in->kind != MOCK_T_MAP) return 0;
    MockTerm *m = mock_alloc_term(env, MOCK_T_MAP);
    size_t n = map_in->u.map.count;
    m->u.map.entries = (MockMapEntry *)malloc(sizeof(MockMapEntry) * (n + 1));
    if (!m->u.map.entries) abort();
    m->u.map.cap = n + 1;
    int replaced = 0;
    for (size_t i = 0; i < n; i++) {
        m->u.map.entries[i] = map_in->u.map.entries[i];
        if (mock_term_key_eq(m->u.map.entries[i].key, key)) {
            m->u.map.entries[i].val = val;
            replaced = 1;
        }
    }
    if (!replaced) {
        m->u.map.entries[n].key = key;
        m->u.map.entries[n].val = val;
        m->u.map.count = n + 1;
    } else {
        m->u.map.count = n;
    }
    *map_out = m;
    return 1;
}

static inline int enif_get_map_value(
    ErlNifEnv *env,
    ERL_NIF_TERM map,
    ERL_NIF_TERM key,
    ERL_NIF_TERM *val
) {
    (void)env;
    if (!map || map->kind != MOCK_T_MAP) return 0;
    for (size_t i = 0; i < map->u.map.count; i++) {
        if (mock_term_key_eq(map->u.map.entries[i].key, key)) {
            *val = map->u.map.entries[i].val;
            return 1;
        }
    }
    return 0;
}

#endif /* SILICO_GPU_MOCK_ERL_NIF_H */
