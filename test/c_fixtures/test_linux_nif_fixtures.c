#define _GNU_SOURCE
#include <assert.h>
#include <errno.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

#include "../../c_src/silico_gpu_nif.c"

static char g_cleanup_root[PATH_MAX] = "";

static void rm_rf(const char *path) {
    struct stat st;
    if (!path || path[0] == '\0' || lstat(path, &st) != 0) return;
    if (S_ISDIR(st.st_mode)) {
        DIR *d = opendir(path);
        if (d) {
            struct dirent *ent;
            while ((ent = readdir(d)) != NULL) {
                if (strcmp(ent->d_name, ".") == 0 || strcmp(ent->d_name, "..") == 0) continue;
                char child[PATH_MAX];
                if (join_path3(child, sizeof(child), path, "/", ent->d_name)) {
                    rm_rf(child);
                }
            }
            closedir(d);
        }
        (void)rmdir(path);
    } else {
        (void)unlink(path);
    }
}

static void cleanup_registered_root(void) {
    if (g_cleanup_root[0] != '\0') {
        rm_rf(g_cleanup_root);
        g_cleanup_root[0] = '\0';
    }
}

static const char *create_temp_root(void) {
    const char *tmpdir = getenv("TMPDIR");
    if (!tmpdir || tmpdir[0] == '\0') tmpdir = "/tmp";
    int n = snprintf(g_cleanup_root, sizeof(g_cleanup_root), "%s/silico_gpu_c_fix_XXXXXX", tmpdir);
    assert(n > 0 && (size_t)n < sizeof(g_cleanup_root));
    assert(mkdtemp(g_cleanup_root) != NULL);
    atexit(cleanup_registered_root);
    return g_cleanup_root;
}

static void mkdir_p(const char *path) {
    char tmp[PATH_MAX];
    assert(copy_str_bounded(tmp, sizeof(tmp), path));
    for (char *p = tmp + 1; *p; p++) {
        if (*p == '/') {
            *p = '\0';
            (void)mkdir(tmp, 0755);
            *p = '/';
        }
    }
    (void)mkdir(tmp, 0755);
}

static void write_file_bytes(const char *dir, const char *rel, const void *data, size_t len) {
    char full[PATH_MAX];
    assert(join_path3(full, sizeof(full), dir, "/", rel));
    char parent[PATH_MAX];
    assert(copy_str_bounded(parent, sizeof(parent), full));
    char *slash = strrchr(parent, '/');
    if (slash && slash != parent) {
        *slash = '\0';
        mkdir_p(parent);
    }
    FILE *f = fopen(full, "wb");
    assert(f != NULL);
    if (len > 0) {
        assert(fwrite(data, 1, len, f) == len);
    }
    assert(fclose(f) == 0);
}

static void write_file_str(const char *dir, const char *rel, const char *text) {
    write_file_bytes(dir, rel, text, strlen(text));
}

static const MockTerm *map_get_atom(const MockTerm *map, const char *key) {
    assert(map && map->kind == MOCK_T_MAP);
    for (size_t i = 0; i < map->u.map.count; i++) {
        if (map->u.map.entries[i].key->kind == MOCK_T_ATOM &&
            strcmp(map->u.map.entries[i].key->u.atom, key) == 0) {
            return map->u.map.entries[i].val;
        }
    }
    return NULL;
}

static const MockTerm *map_get_bin(const MockTerm *map, const char *key) {
    assert(map && map->kind == MOCK_T_MAP);
    size_t klen = strlen(key);
    for (size_t i = 0; i < map->u.map.count; i++) {
        if (map->u.map.entries[i].key->kind == MOCK_T_BIN &&
            map->u.map.entries[i].key->u.bin.size == klen &&
            memcmp(map->u.map.entries[i].key->u.bin.data, key, klen) == 0) {
            return map->u.map.entries[i].val;
        }
    }
    return NULL;
}

static int term_bin_eq(const MockTerm *t, const char *expected) {
    if (!t || t->kind != MOCK_T_BIN) return 0;
    size_t len = strlen(expected);
    return t->u.bin.size == len && memcmp(t->u.bin.data, expected, len) == 0;
}

static int list_contains_bin(const MockTerm *list, const char *expected) {
    const MockTerm *cur = list;
    while (cur && cur->kind == MOCK_T_CONS) {
        if (term_bin_eq(cur->u.cons.head, expected)) return 1;
        cur = cur->u.cons.tail;
    }
    return 0;
}

static size_t list_len(const MockTerm *list) {
    size_t n = 0;
    const MockTerm *cur = list;
    while (cur && cur->kind == MOCK_T_CONS) {
        n++;
        cur = cur->u.cons.tail;
    }
    assert(cur && cur->kind == MOCK_T_NIL);
    return n;
}

static int dump_pci_dir(const char *pci_dir) {
    ErlNifEnv env;
    mock_env_init(&env);

    char rt_buf[64];
    RuntimeStatusKind rt_kind = read_runtime_status(pci_dir, rt_buf, sizeof(rt_buf));
    ERL_NIF_TERM dev = enif_make_new_map(&env);
    ERL_NIF_TERM details = enif_make_new_map(&env);
    attach_runtime_status_detail(&env, rt_kind, rt_buf, &details);
    attach_pci_info(&env, pci_dir, runtime_status_allows_wake_reads(rt_kind), &dev);

    const MockTerm *rt_detail = map_get_bin(details, "linux.power_runtime_status");
    if (rt_detail) {
        printf("rt=%.*s\n", (int)rt_detail->u.bin.size, (const char *)rt_detail->u.bin.data);
    }

    const MockTerm *pci = map_get_atom(dev, "pci");
    assert(pci && pci->kind == MOCK_T_MAP);

    const char *str_keys[] = {"slot", "current_link_speed_raw", "max_link_speed_raw"};
    for (size_t i = 0; i < sizeof(str_keys) / sizeof(str_keys[0]); i++) {
        const MockTerm *v = map_get_atom(pci, str_keys[i]);
        if (v) {
            assert(v->kind == MOCK_T_BIN);
            printf("%s=%.*s\n", str_keys[i], (int)v->u.bin.size, (const char *)v->u.bin.data);
        }
    }

    const char *u64_keys[] = {
        "vendor_id", "device_id", "subsystem_vendor_id", "subsystem_device_id",
        "revision", "pci_class", "current_link_width", "max_link_width"
    };
    for (size_t i = 0; i < sizeof(u64_keys) / sizeof(u64_keys[0]); i++) {
        const MockTerm *v = map_get_atom(pci, u64_keys[i]);
        if (v) {
            assert(v->kind == MOCK_T_UINT);
            printf("%s=%llu\n", u64_keys[i], (unsigned long long)v->u.uv);
        }
    }

    const MockTerm *rem = map_get_atom(pci, "removable");
    if (rem) {
        assert(rem->kind == MOCK_T_ATOM);
        printf("removable=%s\n", rem->u.atom);
    }

    const MockTerm *ups = map_get_atom(pci, "upstream_ports");
    if (ups) {
        size_t idx = 0;
        const MockTerm *cur = ups;
        while (cur && cur->kind == MOCK_T_CONS) {
            const MockTerm *hop = cur->u.cons.head;
            assert(hop && hop->kind == MOCK_T_MAP);
            const MockTerm *hs = map_get_atom(hop, "max_link_speed_raw");
            const MockTerm *hw = map_get_atom(hop, "max_link_width");
            printf("up[%zu]=", idx);
            if (hs) {
                printf("%.*s", (int)hs->u.bin.size, (const char *)hs->u.bin.data);
            }
            printf("|");
            if (hw) {
                printf("%llu", (unsigned long long)hw->u.uv);
            }
            printf("\n");
            idx++;
            cur = cur->u.cons.tail;
        }
        assert(cur && cur->kind == MOCK_T_NIL);
    }

    mock_env_destroy(&env);
    return 0;
}

static int dump_devfreq_dir(const char *dev_dir) {
    ErlNifEnv env;
    mock_env_init(&env);

    char rt_buf[64];
    RuntimeStatusKind rt_kind = read_runtime_status(dev_dir, rt_buf, sizeof(rt_buf));
    ERL_NIF_TERM dev = enif_make_new_map(&env);
    ERL_NIF_TERM details = enif_make_new_map(&env);
    attach_runtime_status_detail(&env, rt_kind, rt_buf, &details);
    read_devfreq_info(&env, dev_dir, runtime_status_allows_wake_reads(rt_kind), &dev);

    const MockTerm *rt_detail = map_get_bin(details, "linux.power_runtime_status");
    if (rt_detail) {
        printf("rt=%.*s\n", (int)rt_detail->u.bin.size, (const char *)rt_detail->u.bin.data);
    }

    const char *keys[] = {"min_freq_khz", "max_freq_khz", "cur_freq_khz"};
    for (size_t i = 0; i < sizeof(keys) / sizeof(keys[0]); i++) {
        const MockTerm *v = map_get_atom(dev, keys[i]);
        if (v) {
            assert(v->kind == MOCK_T_UINT);
            printf("%s=%llu\n", keys[i], (unsigned long long)v->u.uv);
        }
    }

    mock_env_destroy(&env);
    return 0;
}

static int dump_dt_dir(const char *dev_dir) {
    char compat[256] = "";
    if (read_dt_compatible(dev_dir, compat, sizeof(compat))) {
        printf("dt.compatible=%s\n", compat);
    }
    return 0;
}

static void test_d3cold_bridge_walk_and_soc_devfreq(const char *root) {
    /* 1. D3cold fail-closed gate across suspended, transitional, error, empty, NUL, truncated, EACCES. */
    char br[PATH_MAX], gpu[PATH_MAX];
    assert(join_path(br, sizeof(br), root, "/susp/pci0000:00/0000:00:02.4"));
    assert(join_path(gpu, sizeof(gpu), br, "/0000:06:00.0"));
    write_file_str(br, "class", "0x060400\n");
    write_file_str(br, "max_link_speed", "16.0 GT/s PCIe\n");
    write_file_str(br, "max_link_width", "32\n");
    write_file_str(gpu, "vendor", "0x10de\n");
    write_file_str(gpu, "device", "0x2b85\n");
    write_file_str(gpu, "class", "0x030000\n");
    write_file_str(gpu, "current_link_speed", "16.0 GT/s PCIe\n");
    write_file_str(gpu, "current_link_width", "16\n");
    write_file_str(gpu, "max_link_speed", "32.0 GT/s PCIe\n");
    write_file_str(gpu, "max_link_width", "16\n");

    const char *blocked_states[] = {
        "suspended\n", "suspending\n", "resuming\n", "error\n", "unsupported\n"
    };
    const char *blocked_expected[] = {
        "suspended", "suspending", "resuming", "error", "unsupported"
    };
    for (size_t i = 0; i < sizeof(blocked_states) / sizeof(blocked_states[0]); i++) {
        write_file_str(gpu, "power/runtime_status", blocked_states[i]);
        char rt_buf[64];
        RuntimeStatusKind k = read_runtime_status(gpu, rt_buf, sizeof(rt_buf));
        assert(k == RT_STATUS_NON_ACTIVE);
        assert(strcmp(rt_buf, blocked_expected[i]) == 0);
        assert(!runtime_status_allows_wake_reads(k));

        ErlNifEnv env;
        mock_env_init(&env);
        ERL_NIF_TERM dev = enif_make_new_map(&env);
        ERL_NIF_TERM details = enif_make_new_map(&env);
        attach_runtime_status_detail(&env, k, rt_buf, &details);
        assert(term_bin_eq(map_get_bin(details, "linux.power_runtime_status"), blocked_expected[i]));
        attach_pci_info(&env, gpu, runtime_status_allows_wake_reads(k), &dev);
        const MockTerm *pci = map_get_atom(dev, "pci");
        assert(map_get_atom(pci, "vendor_id")->u.uv == 0x10deu);
        assert(map_get_atom(pci, "current_link_speed_raw") == NULL);
        assert(map_get_atom(pci, "current_link_width") == NULL);
        assert(map_get_atom(pci, "max_link_speed_raw") == NULL);
        assert(map_get_atom(pci, "max_link_width") == NULL);
        assert(map_get_atom(pci, "upstream_ports") == NULL);
        mock_env_destroy(&env);
    }

    /* Empty, whitespace-only, embedded NUL, > 63-byte truncated, unknown, multiline, and
     * non-UTF-8 runtime_status values all map to RT_STATUS_UNREADABLE ("unreadable") and fail closed. */
    write_file_bytes(gpu, "power/runtime_status", "", 0);
    assert(read_runtime_status(gpu, NULL, 0) == RT_STATUS_UNREADABLE);

    write_file_str(gpu, "power/runtime_status", "   \t\n");
    assert(read_runtime_status(gpu, NULL, 0) == RT_STATUS_UNREADABLE);

    write_file_bytes(gpu, "power/runtime_status", "active\0", 7);
    assert(read_runtime_status(gpu, NULL, 0) == RT_STATUS_UNREADABLE);

    write_file_str(gpu, "power/runtime_status", "unexpected\n");
    assert(read_runtime_status(gpu, NULL, 0) == RT_STATUS_UNREADABLE);

    write_file_str(gpu, "power/runtime_status", "active\nextra\n");
    assert(read_runtime_status(gpu, NULL, 0) == RT_STATUS_UNREADABLE);

    const unsigned char bad_utf8[3] = {0xffu, 0xfeu, '\n'};
    write_file_bytes(gpu, "power/runtime_status", bad_utf8, sizeof(bad_utf8));
    {
        char rt_bad[64];
        RuntimeStatusKind bk = read_runtime_status(gpu, rt_bad, sizeof(rt_bad));
        assert(bk == RT_STATUS_UNREADABLE);
        assert(!runtime_status_allows_wake_reads(bk));
        ErlNifEnv env;
        mock_env_init(&env);
        ERL_NIF_TERM details = enif_make_new_map(&env);
        attach_runtime_status_detail(&env, bk, rt_bad, &details);
        assert(term_bin_eq(map_get_bin(details, "linux.power_runtime_status"), "unreadable"));
        mock_env_destroy(&env);
    }

    char long_rt[80];
    memset(long_rt, 'a', sizeof(long_rt) - 1);
    long_rt[sizeof(long_rt) - 1] = '\0';
    write_file_str(gpu, "power/runtime_status", long_rt);
    assert(read_runtime_status(gpu, NULL, 0) == RT_STATUS_UNREADABLE);

    /* ENOTDIR (regular file at <gpu>/power) must classify as unreadable, NOT absent. */
    char enotdir_gpu[PATH_MAX];
    assert(join_path(enotdir_gpu, sizeof(enotdir_gpu), root, "/enotdir/pci0000:00/0000:00:02.4/0000:06:00.0"));
    write_file_str(enotdir_gpu, "vendor", "0x10de\n");
    write_file_str(enotdir_gpu, "current_link_speed", "16.0 GT/s PCIe\n");
    write_file_str(enotdir_gpu, "current_link_width", "16\n");
    write_file_str(enotdir_gpu, "power", "not-a-dir\n");
    {
        RuntimeStatusKind ek = read_runtime_status(enotdir_gpu, NULL, 0);
        assert(ek == RT_STATUS_UNREADABLE);
        assert(!runtime_status_allows_wake_reads(ek));
        ErlNifEnv env;
        mock_env_init(&env);
        ERL_NIF_TERM dev = enif_make_new_map(&env);
        ERL_NIF_TERM details = enif_make_new_map(&env);
        attach_runtime_status_detail(&env, ek, "", &details);
        assert(term_bin_eq(map_get_bin(details, "linux.power_runtime_status"), "unreadable"));
        attach_pci_info(&env, enotdir_gpu, runtime_status_allows_wake_reads(ek), &dev);
        const MockTerm *pci = map_get_atom(dev, "pci");
        assert(map_get_atom(pci, "current_link_speed_raw") == NULL);
        assert(map_get_atom(pci, "upstream_ports") == NULL);
        mock_env_destroy(&env);
    }

    /* Non-ENOENT (EACCES when non-root) must fail closed rather than look absent. */
    if (geteuid() != 0) {
        char rt_path[PATH_MAX];
        assert(join_path(rt_path, sizeof(rt_path), gpu, "/power/runtime_status"));
        write_file_str(gpu, "power/runtime_status", "active\n");
        assert(chmod(rt_path, 0000) == 0);
        assert(read_runtime_status(gpu, NULL, 0) == RT_STATUS_UNREADABLE);
        assert(chmod(rt_path, 0644) == 0);
    }

    /* Active allows endpoint link reads and upstream walk. */
    write_file_str(gpu, "power/runtime_status", "active\n");
    char rt_buf[64];
    RuntimeStatusKind ak = read_runtime_status(gpu, rt_buf, sizeof(rt_buf));
    assert(ak == RT_STATUS_ACTIVE);
    assert(strcmp(rt_buf, "active") == 0);
    {
        ErlNifEnv env;
        mock_env_init(&env);
        ERL_NIF_TERM dev = enif_make_new_map(&env);
        attach_pci_info(&env, gpu, runtime_status_allows_wake_reads(ak), &dev);
        const MockTerm *pci = map_get_atom(dev, "pci");
        assert(term_bin_eq(map_get_atom(pci, "current_link_speed_raw"), "16.0 GT/s PCIe"));
        assert(map_get_atom(pci, "current_link_width")->u.uv == 16u);
        assert(term_bin_eq(map_get_atom(pci, "max_link_speed_raw"), "32.0 GT/s PCIe"));
        assert(map_get_atom(pci, "max_link_width")->u.uv == 16u);
        assert(list_len(map_get_atom(pci, "upstream_ports")) == 1u);
        mock_env_destroy(&env);
    }

    /* Removable upstream bridge at hop 1 or hop 2 aborts walk even when endpoint is fixed. */
    write_file_str(gpu, "removable", "fixed\n");
    write_file_str(br, "removable", "removable\n");
    {
        ErlNifEnv env;
        mock_env_init(&env);
        ERL_NIF_TERM dev = enif_make_new_map(&env);
        attach_pci_info(&env, gpu, 1, &dev);
        const MockTerm *pci = map_get_atom(dev, "pci");
        assert(map_get_atom(pci, "upstream_ports") == NULL);
        mock_env_destroy(&env);
    }
    write_file_str(br, "removable", "fixed\n");

    char sw_h3[PATH_MAX], sw_h2[PATH_MAX], sw_h1[PATH_MAX], sw_gpu[PATH_MAX];
    assert(join_path(sw_h3, sizeof(sw_h3), root, "/rem2/pci0000:00/0000:00:01.0"));
    assert(join_path(sw_h2, sizeof(sw_h2), sw_h3, "/0000:01:00.0"));
    assert(join_path(sw_h1, sizeof(sw_h1), sw_h2, "/0000:02:01.0"));
    assert(join_path(sw_gpu, sizeof(sw_gpu), sw_h1, "/0000:03:00.0"));
    write_file_str(sw_h3, "class", "0x060400\n");
    write_file_str(sw_h3, "max_link_speed", "32.0 GT/s PCIe\n");
    write_file_str(sw_h3, "max_link_width", "16\n");
    write_file_str(sw_h3, "removable", "fixed\n");
    write_file_str(sw_h2, "class", "0x060400\n");
    write_file_str(sw_h2, "max_link_speed", "32.0 GT/s PCIe\n");
    write_file_str(sw_h2, "max_link_width", "16\n");
    write_file_str(sw_h2, "removable", "fixed\n");
    write_file_str(sw_h1, "class", "0x060400\n");
    write_file_str(sw_h1, "max_link_speed", "32.0 GT/s PCIe\n");
    write_file_str(sw_h1, "max_link_width", "16\n");
    write_file_str(sw_h1, "removable", "fixed\n");
    write_file_str(sw_gpu, "vendor", "0x10de\n");
    write_file_str(sw_gpu, "device", "0x2b85\n");
    write_file_str(sw_gpu, "removable", "fixed\n");
    {
        ErlNifEnv env;
        mock_env_init(&env);
        ERL_NIF_TERM dev = enif_make_new_map(&env);
        attach_pci_info(&env, sw_gpu, 1, &dev);
        const MockTerm *pci = map_get_atom(dev, "pci");
        assert(list_len(map_get_atom(pci, "upstream_ports")) == 3u);
        mock_env_destroy(&env);
    }
    write_file_str(sw_h2, "removable", "removable\n");
    {
        ErlNifEnv env;
        mock_env_init(&env);
        ERL_NIF_TERM dev = enif_make_new_map(&env);
        attach_pci_info(&env, sw_gpu, 1, &dev);
        const MockTerm *pci = map_get_atom(dev, "pci");
        assert(map_get_atom(pci, "upstream_ports") == NULL);
        mock_env_destroy(&env);
    }

    /* Suspended or malformed upstream bridge aborts walk cleanly. */
    write_file_str(br, "power/runtime_status", "suspended\n");
    {
        ErlNifEnv env;
        mock_env_init(&env);
        ERL_NIF_TERM dev = enif_make_new_map(&env);
        attach_pci_info(&env, gpu, 1, &dev);
        const MockTerm *pci = map_get_atom(dev, "pci");
        assert(map_get_atom(pci, "upstream_ports") == NULL);
        mock_env_destroy(&env);
    }
    write_file_bytes(br, "power/runtime_status", "", 0);
    {
        ErlNifEnv env;
        mock_env_init(&env);
        ERL_NIF_TERM dev = enif_make_new_map(&env);
        attach_pci_info(&env, gpu, 1, &dev);
        const MockTerm *pci = map_get_atom(dev, "pci");
        assert(map_get_atom(pci, "upstream_ports") == NULL);
        mock_env_destroy(&env);
    }

    /* Invalid endpoint link width (3) rejected, matching upstream bridge width validation. */
    write_file_str(gpu, "current_link_width", "3\n");
    write_file_str(gpu, "max_link_width", "24\n");
    {
        ErlNifEnv env;
        mock_env_init(&env);
        ERL_NIF_TERM dev = enif_make_new_map(&env);
        attach_pci_info(&env, gpu, 1, &dev);
        const MockTerm *pci = map_get_atom(dev, "pci");
        assert(map_get_atom(pci, "current_link_width") == NULL);
        assert(map_get_atom(pci, "max_link_width") == NULL);
        mock_env_destroy(&env);
    }

    /* Genuine ENOENT allows wake reads (kernels without CONFIG_PM). */
    char absent_gpu[PATH_MAX];
    assert(join_path(absent_gpu, sizeof(absent_gpu), root, "/absent/pci0000:00/0000:00:03.0"));
    write_file_str(absent_gpu, "vendor", "0x10de\n");
    write_file_str(absent_gpu, "current_link_speed", "32.0 GT/s PCIe\n");
    write_file_str(absent_gpu, "current_link_width", "16\n");
    assert(read_runtime_status(absent_gpu, NULL, 0) == RT_STATUS_ABSENT);
    {
        ErlNifEnv env;
        mock_env_init(&env);
        ERL_NIF_TERM dev = enif_make_new_map(&env);
        attach_pci_info(&env, absent_gpu, 1, &dev);
        const MockTerm *pci = map_get_atom(dev, "pci");
        assert(term_bin_eq(map_get_atom(pci, "current_link_speed_raw"), "32.0 GT/s PCIe"));
        assert(map_get_atom(pci, "current_link_width")->u.uv == 16u);
        assert(map_get_atom(pci, "upstream_ports") == NULL);
        mock_env_destroy(&env);
    }

    /* SoC/non-PCI devfreq reads are gated uniformly on power/runtime_status. */
    char soc_gpu[PATH_MAX];
    assert(join_path(soc_gpu, sizeof(soc_gpu), root, "/soc/platform/fb000000.gpu"));
    write_file_str(soc_gpu, "devfreq/fb000000.gpu/available_frequencies", "300000000 600000000 1000000000\n");
    write_file_str(soc_gpu, "devfreq/fb000000.gpu/min_freq", "300000000\n");
    write_file_str(soc_gpu, "devfreq/fb000000.gpu/max_freq", "1000000000\n");
    write_file_str(soc_gpu, "devfreq/fb000000.gpu/cur_freq", "600000000\n");
    write_file_str(soc_gpu, "power/runtime_status", "suspended\n");
    {
        RuntimeStatusKind sk = read_runtime_status(soc_gpu, NULL, 0);
        assert(sk == RT_STATUS_NON_ACTIVE);
        ErlNifEnv env;
        mock_env_init(&env);
        ERL_NIF_TERM dev = enif_make_new_map(&env);
        read_devfreq_info(&env, soc_gpu, runtime_status_allows_wake_reads(sk), &dev);
        assert(map_get_atom(dev, "min_freq_khz") == NULL);
        assert(map_get_atom(dev, "max_freq_khz") == NULL);
        assert(map_get_atom(dev, "cur_freq_khz") == NULL);
        mock_env_destroy(&env);
    }
    write_file_str(soc_gpu, "power/runtime_status", "active\n");
    {
        RuntimeStatusKind sk = read_runtime_status(soc_gpu, NULL, 0);
        assert(sk == RT_STATUS_ACTIVE);
        ErlNifEnv env;
        mock_env_init(&env);
        ERL_NIF_TERM dev = enif_make_new_map(&env);
        read_devfreq_info(&env, soc_gpu, runtime_status_allows_wake_reads(sk), &dev);
        assert(map_get_atom(dev, "min_freq_khz")->u.uv == 300000ULL);
        assert(map_get_atom(dev, "max_freq_khz")->u.uv == 1000000ULL);
        assert(map_get_atom(dev, "cur_freq_khz")->u.uv == 600000ULL);
        mock_env_destroy(&env);
    }

    /* Tegra SoC device-tree compatible strings (single, multi-string NUL-delimited, empty, leading NUL). */
    {
        struct {
            const char *name;
            const char *data;
            size_t len;
            int expected_ok;
            const char *expected_str;
        } dt_cases[] = {
            {"gk20a", "nvidia,gk20a\0", 13, 1, "nvidia,gk20a"},
            {"gm20b", "nvidia,gm20b\0", 13, 1, "nvidia,gm20b"},
            {"tegra210_gm20b", "nvidia,tegra210-gm20b\0nvidia,gm20b\0", 35, 1, "nvidia,tegra210-gm20b"},
            {"gp10b", "nvidia,gp10b\0", 13, 1, "nvidia,gp10b"},
            {"gv11b", "nvidia,gv11b\0", 13, 1, "nvidia,gv11b"},
            {"ga10b", "nvidia,ga10b\0", 13, 1, "nvidia,ga10b"},
            {"empty", "", 0, 0, ""},
            {"nul_lead", "\0nvidia,gv11b\0", 14, 0, ""}
        };
        for (size_t i = 0; i < sizeof(dt_cases) / sizeof(dt_cases[0]); i++) {
            char dt_dir[PATH_MAX];
            assert(join_path3(dt_dir, sizeof(dt_dir), root, "/tegra_dt/", dt_cases[i].name));
            write_file_bytes(dt_dir, "of_node/compatible", dt_cases[i].data, dt_cases[i].len);
            char compat[256] = "sentinel";
            int ok = read_dt_compatible(dt_dir, compat, sizeof(compat));
            assert(ok == dt_cases[i].expected_ok);
            if (ok) {
                assert(strcmp(compat, dt_cases[i].expected_str) == 0);
            } else {
                assert(compat[0] == '\0');
            }
        }
        char missing_dt[PATH_MAX];
        assert(join_path(missing_dt, sizeof(missing_dt), root, "/tegra_dt/missing"));
        mkdir_p(missing_dt);
        char compat[256] = "sentinel";
        assert(read_dt_compatible(missing_dt, compat, sizeof(compat)) == 0);
        assert(compat[0] == '\0');
    }

    /* KGSL max_gpuclk fallback must obey the same runtime-PM gate as devfreq. */
    char kgsl_cdir[PATH_MAX];
    assert(join_path(kgsl_cdir, sizeof(kgsl_cdir), root, "/kgsl/kgsl-3d0"));
    write_file_str(kgsl_cdir, "max_gpuclk", "950000000\n");
    {
        ErlNifEnv env;
        mock_env_init(&env);
        ERL_NIF_TERM dev_susp = enif_make_new_map(&env);
        attach_kgsl_max_gpuclk_fallback(&env, kgsl_cdir, 0, &dev_susp);
        assert(map_get_atom(dev_susp, "max_freq_khz") == NULL);

        ERL_NIF_TERM dev_act = enif_make_new_map(&env);
        attach_kgsl_max_gpuclk_fallback(&env, kgsl_cdir, 1, &dev_act);
        assert(map_get_atom(dev_act, "max_freq_khz")->u.uv == 950000ULL);

        ERL_NIF_TERM dev_pre = enif_make_new_map(&env);
        map_put(&env, &dev_pre, "max_freq_khz", enif_make_uint64(&env, 1200000ULL));
        attach_kgsl_max_gpuclk_fallback(&env, kgsl_cdir, 1, &dev_pre);
        assert(map_get_atom(dev_pre, "max_freq_khz")->u.uv == 1200000ULL);
        mock_env_destroy(&env);
    }

    /* NVIDIA device-node checks require real character devices (S_ISCHR); plain files,
     * directories, and symlinks to non-devices must never pass as accessible nodes. */
    char dev_root[PATH_MAX], dev_reg[PATH_MAX], dev_dir[PATH_MAX];
    char dev_link_reg[PATH_MAX], dev_broken[PATH_MAX], dev_chr[PATH_MAX], ctl_chr[PATH_MAX];
    assert(join_path(dev_root, sizeof(dev_root), root, "/fake_dev"));
    mkdir_p(dev_root);
    assert(join_path(dev_reg, sizeof(dev_reg), dev_root, "/nvidia_reg"));
    assert(join_path(dev_dir, sizeof(dev_dir), dev_root, "/nvidia_dir"));
    assert(join_path(dev_link_reg, sizeof(dev_link_reg), dev_root, "/nvidia_link_reg"));
    assert(join_path(dev_broken, sizeof(dev_broken), dev_root, "/nvidia_broken"));
    assert(join_path(dev_chr, sizeof(dev_chr), dev_root, "/nvidia0"));
    assert(join_path(ctl_chr, sizeof(ctl_chr), dev_root, "/nvidiactl"));
    write_file_str(dev_root, "nvidia_reg", "fake\n");
    assert(chmod(dev_reg, 0666) == 0);
    mkdir_p(dev_dir);
    assert(chmod(dev_dir, 0777) == 0);
    assert(symlink(dev_reg, dev_link_reg) == 0);
    assert(symlink("/nonexistent_silico_gpu_target", dev_broken) == 0);
    assert(symlink("/dev/null", dev_chr) == 0);
    assert(symlink("/dev/null", ctl_chr) == 0);
    {
        const char *bad_nodes[] = {dev_reg, dev_dir, dev_link_reg, dev_broken};
        for (size_t i = 0; i < sizeof(bad_nodes) / sizeof(bad_nodes[0]); i++) {
            ErlNifEnv env;
            mock_env_init(&env);
            ERL_NIF_TERM dev = enif_make_new_map(&env);
            ERL_NIF_TERM warns = enif_make_list(&env, 0);
            check_nvidia_dev_node_paths(&env, bad_nodes[i], ctl_chr, &dev, &warns);
            assert(map_get_atom(dev, "device_path") == NULL);
            assert(map_get_atom(dev, "accessible") == NULL);
            char exp_warn[PATH_MAX + 32];
            assert(join_path(exp_warn, sizeof(exp_warn), "missing_device_node:", bad_nodes[i]));
            assert(list_contains_bin(warns, exp_warn));
            mock_env_destroy(&env);
        }

        /* Character device + character ctl -> accessible = true, zero warnings. */
        {
            ErlNifEnv env;
            mock_env_init(&env);
            ERL_NIF_TERM dev = enif_make_new_map(&env);
            ERL_NIF_TERM warns = enif_make_list(&env, 0);
            check_nvidia_dev_node_paths(&env, dev_chr, ctl_chr, &dev, &warns);
            assert(term_bin_eq(map_get_atom(dev, "device_path"), dev_chr));
            assert(strcmp(map_get_atom(dev, "accessible")->u.atom, "true") == 0);
            assert(list_len(warns) == 0u);
            mock_env_destroy(&env);
        }

        /* Character device + regular-file or directory ctl -> accessible = false + warning. */
        const char *bad_ctls[] = {dev_reg, dev_dir};
        for (size_t i = 0; i < sizeof(bad_ctls) / sizeof(bad_ctls[0]); i++) {
            ErlNifEnv env;
            mock_env_init(&env);
            ERL_NIF_TERM dev = enif_make_new_map(&env);
            ERL_NIF_TERM warns = enif_make_list(&env, 0);
            check_nvidia_dev_node_paths(&env, dev_chr, bad_ctls[i], &dev, &warns);
            assert(term_bin_eq(map_get_atom(dev, "device_path"), dev_chr));
            assert(strcmp(map_get_atom(dev, "accessible")->u.atom, "false") == 0);
            char exp_warn[PATH_MAX + 32];
            assert(join_path(exp_warn, sizeof(exp_warn), "missing_device_node:", bad_ctls[i]));
            assert(list_contains_bin(warns, exp_warn));
            mock_env_destroy(&env);
        }
    }
}

static void test_bdf_and_arg_validation(void) {
    assert(is_pci_bdf_name("0000:06:00.0") == 1);
    assert(is_pci_bdf_name("0000:06:1f.7") == 1);
    assert(is_pci_bdf_name("10000:e1:00.7") == 1);
    assert(is_pci_bdf_name("ffffffff:ff:1f.0") == 1);
    assert(is_pci_bdf_name("0000:06:20.0") == 0);
    assert(is_pci_bdf_name("0000:06:ff.0") == 0);
    assert(is_pci_bdf_name(".") == 0);
    assert(is_pci_bdf_name("abc") == 0);
    assert(is_pci_bdf_name("::::") == 0);
    assert(is_pci_bdf_name("deadbeef") == 0);
    assert(is_pci_bdf_name("000:06:00.0") == 0);
    assert(is_pci_bdf_name("123456789:06:00.0") == 0);
    assert(is_pci_bdf_name("0000:06:00.8") == 0);
    assert(is_pci_bdf_name("0000:06:00.0:extra") == 0);

    ErlNifEnv env;
    mock_env_init(&env);
    const char *bad_slots[] = {"", ".", "abc", "::::", "deadbeef", "0000:06:00.8", "0000:06:20.0", "0000:06:ff.0"};
    for (size_t i = 0; i < sizeof(bad_slots) / sizeof(bad_slots[0]); i++) {
        ERL_NIF_TERM slot = make_bin(&env, bad_slots[i]);
        ERL_NIF_TERM list = enif_make_list_cell(&env, slot, enif_make_list(&env, 0));
        ERL_NIF_TERM res = nif_nvml_query(&env, 1, &list);
        assert(res->kind == MOCK_T_BADARG);
    }

    /* 65 slots must be rejected with badarg via bounded cell walk. */
    ERL_NIF_TERM list65 = enif_make_list(&env, 0);
    for (int i = 0; i < 65; i++) {
        list65 = enif_make_list_cell(&env, make_bin(&env, "0000:06:00.0"), list65);
    }
    assert(nif_nvml_query(&env, 1, &list65)->kind == MOCK_T_BADARG);

    /* Improper list rejected with badarg. */
    ERL_NIF_TERM improper = enif_make_list_cell(&env, make_bin(&env, "0000:06:00.0"), enif_make_atom(&env, "tail"));
    assert(nif_nvml_query(&env, 1, &improper)->kind == MOCK_T_BADARG);

    mock_env_destroy(&env);
}

#if defined(SILICO_GPU_HAS_NVML)

static void wait_for_file(const char *path) {
    struct stat st;
    for (unsigned int iter = 0; iter < 10000u; iter++) {
        if (stat(path, &st) == 0) return;
        struct timespec ts = {0, 1000000L};
        nanosleep(&ts, NULL);
    }
    assert(0 && "timed out waiting for barrier file");
}

typedef struct {
    void *priv_data;
    int iterations;
    _Atomic int *ok_count;
    _Atomic int *busy_count;
} StressArgs;

static void *nvml_stress_worker(void *arg) {
    StressArgs *sa = (StressArgs *)arg;
    for (int i = 0; i < sa->iterations; i++) {
        ErlNifEnv env;
        mock_env_init_with_priv(&env, sa->priv_data);
        ERL_NIF_TERM s1 = make_bin(&env, "0000:06:00.0");
        ERL_NIF_TERM s2 = make_bin(&env, "0000:01:00.0");
        ERL_NIF_TERM list = enif_make_list(&env, 2, s1, s2);
        ERL_NIF_TERM res = nif_nvml_query(&env, 1, &list);
        assert(res->kind == MOCK_T_TUPLE2);
        assert(strcmp(res->u.tuple2.a->u.atom, "ok") == 0);
        const MockTerm *rmap = res->u.tuple2.b;
        const MockTerm *warns = map_get_atom(rmap, "warnings");
        if (list_contains_bin(warns, "nvml_unavailable:busy")) {
            atomic_fetch_add(sa->busy_count, 1);
        } else {
            assert(list_len(warns) == 0u);
            const MockTerm *devs = map_get_atom(rmap, "devices");
            assert(map_get_bin(devs, "0000:06:00.0") != NULL);
            assert(map_get_bin(devs, "0000:01:00.0") != NULL);
            atomic_fetch_add(sa->ok_count, 1);
        }
        mock_env_destroy(&env);
    }
    return NULL;
}

static void *nvml_holder_worker(void *arg) {
    void *priv_data = arg;
    ErlNifEnv env;
    mock_env_init_with_priv(&env, priv_data);
    ERL_NIF_TERM s1 = make_bin(&env, "0000:06:00.0");
    ERL_NIF_TERM list = enif_make_list(&env, 1, s1);
    ERL_NIF_TERM res = nif_nvml_query(&env, 1, &list);
    assert(res->kind == MOCK_T_TUPLE2);
    assert(strcmp(res->u.tuple2.a->u.atom, "ok") == 0);
    const MockTerm *rmap = res->u.tuple2.b;
    const MockTerm *warns = map_get_atom(rmap, "warnings");
    assert(list_len(warns) == 0u);
    const MockTerm *devs = map_get_atom(rmap, "devices");
    const MockTerm *d5090 = map_get_bin(devs, "0000:06:00.0");
    assert(d5090 && map_get_atom(d5090, "vram_total_bytes")->u.uv == 34190917632ULL);
    mock_env_destroy(&env);
    return NULL;
}

#if defined(__GLIBC__)
static int proc_maps_contains(const char *needle) {
    FILE *f = fopen("/proc/self/maps", "r");
    if (!f) return -1;
    char line[512];
    int found = 0;
    while (fgets(line, sizeof(line), f)) {
        if (strstr(line, needle) != NULL) {
            found = 1;
            break;
        }
    }
    fclose(f);
    return found;
}
#endif

static void test_nvml_normal_mode(const char *root) {
    void *priv1 = NULL;
    {
        ErlNifEnv load_env;
        mock_env_init(&load_env);
        assert(on_load(&load_env, &priv1, &load_env.nil_term) == 0);
        assert(priv1 != NULL);
        SilicoNvmlState *st = (SilicoNvmlState *)priv1;
        assert(silico_nvml_state_valid(st));
        assert(atomic_load(&st->refcount) == 1u);
        mock_env_destroy(&load_env);
    }

    /* Upgrade from NULL old_priv_data (v0.1.x compatibility) allocates fresh state cleanly. */
    {
        ErlNifEnv up_env;
        mock_env_init(&up_env);
        void *old_null = NULL;
        void *priv_fresh = NULL;
        assert(on_upgrade(&up_env, &priv_fresh, &old_null, &up_env.nil_term) == 0);
        assert(priv_fresh != NULL && priv_fresh != priv1);
        assert(atomic_load(&((SilicoNvmlState *)priv_fresh)->refcount) == 1u);
        on_unload(&up_env, priv_fresh);
        mock_env_destroy(&up_env);
    }

    /* 1. Multi-slot query covering 5090, H100 SXM, v1 fallback, v2 NO_PERMISSION non-fallback,
     *    NVLink > 64 without OOB, Rubin arch 13, and unknown slot not_found. */
    {
        ErlNifEnv env;
        mock_env_init_with_priv(&env, priv1);
        ERL_NIF_TERM slots = enif_make_list(
            &env, 7,
            make_bin(&env, "0000:06:00.0"),
            make_bin(&env, "0000:01:00.0"),
            make_bin(&env, "0000:02:00.0"),
            make_bin(&env, "0000:03:00.0"),
            make_bin(&env, "0000:04:00.0"),
            make_bin(&env, "0000:05:00.0"),
            make_bin(&env, "0000:ff:00.0")
        );
        ERL_NIF_TERM res = nif_nvml_query(&env, 1, &slots);
        assert(res->kind == MOCK_T_TUPLE2);
        assert(strcmp(res->u.tuple2.a->u.atom, "ok") == 0);
        const MockTerm *rmap = res->u.tuple2.b;
        assert(map_get_atom(rmap, "cuda_driver_version")->u.iv == 13030);
        const MockTerm *devs = map_get_atom(rmap, "devices");
        const MockTerm *warns = map_get_atom(rmap, "warnings");

        const MockTerm *d5090 = map_get_bin(devs, "0000:06:00.0");
        assert(d5090 && map_get_atom(d5090, "vram_total_bytes")->u.uv == 34190917632ULL);
        assert(map_get_atom(d5090, "arch_enum")->u.uv == 10u);

        const MockTerm *dh100 = map_get_bin(devs, "0000:01:00.0");
        assert(dh100 && map_get_atom(dh100, "nvlink_max_links")->u.uv == 18u);
        assert(map_get_atom(dh100, "nvlink_active_links")->u.uv == 18u);

        const MockTerm *dv1 = map_get_bin(devs, "0000:02:00.0");
        assert(dv1 && map_get_atom(dv1, "vram_total_bytes")->u.uv == 25769803776ULL);

        /* v2 NO_PERMISSION must NOT fall back to v1 (even though fake v1 returns SUCCESS). */
        const MockTerm *dv2err = map_get_bin(devs, "0000:03:00.0");
        assert(dv2err && map_get_atom(dv2err, "vram_total_bytes") == NULL);
        assert(list_contains_bin(warns, "nvml_partial:0000:03:00.0"));

        /* NVLink count 72 (> 64): reports actual 72 and omits nvlink_active_links cleanly. */
        const MockTerm *dnv72 = map_get_bin(devs, "0000:04:00.0");
        assert(dnv72 && map_get_atom(dnv72, "nvlink_max_links")->u.uv == 72u);
        assert(map_get_atom(dnv72, "nvlink_active_links") == NULL);
        assert(!list_contains_bin(warns, "nvml_partial:0000:04:00.0"));

        /* Rubin arch 13. */
        const MockTerm *drubin = map_get_bin(devs, "0000:05:00.0");
        assert(drubin && map_get_atom(drubin, "arch_enum")->u.uv == 13u);

        /* Unknown slot produces device_failed warning. */
        assert(list_contains_bin(warns, "nvml_device_failed:0000:ff:00.0:not_found"));
        mock_env_destroy(&env);
    }

    /* 2. Fault injection: CUDA driver error, shutdown error, and RC 30 init failure. */
    setenv("SILICO_FAKE_NVML_CUDA_RC", "10", 1);
    setenv("SILICO_FAKE_NVML_SHUTDOWN_RC", "17", 1);
    {
        ErlNifEnv env;
        mock_env_init_with_priv(&env, priv1);
        ERL_NIF_TERM list = enif_make_list(&env, 1, make_bin(&env, "0000:06:00.0"));
        ERL_NIF_TERM res = nif_nvml_query(&env, 1, &list);
        const MockTerm *warns = map_get_atom(res->u.tuple2.b, "warnings");
        assert(list_contains_bin(warns, "nvml_partial:cuda_driver"));
        assert(list_contains_bin(warns, "nvml_shutdown_failed:operating_system"));
        mock_env_destroy(&env);
    }
    unsetenv("SILICO_FAKE_NVML_CUDA_RC");
    unsetenv("SILICO_FAKE_NVML_SHUTDOWN_RC");

    setenv("SILICO_FAKE_NVML_INIT_RC", "30", 1);
    {
        ErlNifEnv env;
        mock_env_init_with_priv(&env, priv1);
        ERL_NIF_TERM list = enif_make_list(&env, 1, make_bin(&env, "0000:06:00.0"));
        ERL_NIF_TERM res = nif_nvml_query(&env, 1, &list);
        const MockTerm *warns = map_get_atom(res->u.tuple2.b, "warnings");
        assert(list_contains_bin(warns, "nvml_init_failed:reset_type_not_supported"));
        mock_env_destroy(&env);
    }
    unsetenv("SILICO_FAKE_NVML_INIT_RC");

    /* 3. Cross-upgrade priv_data handoff + barrier-synchronized contention across old/new instances. */
    void *priv2 = NULL;
    {
        ErlNifEnv up_env;
        mock_env_init(&up_env);
        assert(on_upgrade(&up_env, &priv2, &priv1, &up_env.nil_term) == 0);
        assert(priv2 == priv1);
        assert(atomic_load(&((SilicoNvmlState *)priv2)->refcount) == 2u);
        mock_env_destroy(&up_env);
    }

    char entered_file[PATH_MAX], release_file[PATH_MAX];
    assert(join_path(entered_file, sizeof(entered_file), root, "/barrier_entered"));
    assert(join_path(release_file, sizeof(release_file), root, "/barrier_release"));
    setenv("SILICO_FAKE_NVML_ENTERED_FILE", entered_file, 1);
    setenv("SILICO_FAKE_NVML_RELEASE_FILE", release_file, 1);
    {
        pthread_t holder;
        assert(pthread_create(&holder, NULL, nvml_holder_worker, priv1) == 0);
        wait_for_file(entered_file);

        /* Contending query via upgraded priv2 returns busy immediately while holder is pinned at barrier. */
        ErlNifEnv env;
        mock_env_init_with_priv(&env, priv2);
        ERL_NIF_TERM list = enif_make_list(&env, 1, make_bin(&env, "0000:06:00.0"));
        ERL_NIF_TERM res = nif_nvml_query(&env, 1, &list);
        const MockTerm *warns = map_get_atom(res->u.tuple2.b, "warnings");
        assert(list_contains_bin(warns, "nvml_unavailable:busy"));
        assert(map_get_atom(res->u.tuple2.b, "devices")->u.map.count == 0u);
        mock_env_destroy(&env);

        /* Release holder only AFTER contender returned busy, proving non-blocking admission. */
        write_file_str(root, "barrier_release", "go\n");
        assert(pthread_join(holder, NULL) == 0);
    }
    unsetenv("SILICO_FAKE_NVML_ENTERED_FILE");
    unsetenv("SILICO_FAKE_NVML_RELEASE_FILE");

    /* Unloading old instance decrements refcount 2 -> 1 while new instance stays fully functional. */
    {
        ErlNifEnv unload_env;
        mock_env_init(&unload_env);
        on_unload(&unload_env, priv1);
        assert(atomic_load(&((SilicoNvmlState *)priv2)->refcount) == 1u);
        mock_env_destroy(&unload_env);
    }

    /* 4. Concurrent 8-thread stress test on surviving priv2 (zero races under TSan, zero leaks under LSan). */
    {
        pthread_t threads[8];
        _Atomic int ok_count = 0;
        _Atomic int busy_count = 0;
        StressArgs sa = {priv2, 150, &ok_count, &busy_count};
        for (int i = 0; i < 8; i++) {
            assert(pthread_create(&threads[i], NULL, nvml_stress_worker, &sa) == 0);
        }
        for (int i = 0; i < 8; i++) {
            assert(pthread_join(threads[i], NULL) == 0);
        }
        assert(atomic_load(&ok_count) > 0);
        assert(atomic_load(&ok_count) + atomic_load(&busy_count) == 1200);
    }

    /* Final unload drops refcount 1 -> 0, calls dlclose(st->table.handle), and frees state cleanly. */
    {
        ErlNifEnv unload_env;
        mock_env_init(&unload_env);
        on_unload(&unload_env, priv2);
        mock_env_destroy(&unload_env);
    }

    /* 5. Full unload + fresh load cycle exercises balanced dlopen/dlclose across independent loads. */
    {
        void *priv3 = NULL;
        ErlNifEnv env;
        mock_env_init(&env);
        assert(on_load(&env, &priv3, &env.nil_term) == 0);
        assert(priv3 != NULL);
        mock_env_destroy(&env);

        mock_env_init_with_priv(&env, priv3);
        ERL_NIF_TERM list = enif_make_list(&env, 1, make_bin(&env, "0000:06:00.0"));
        ERL_NIF_TERM res = nif_nvml_query(&env, 1, &list);
        assert(res->kind == MOCK_T_TUPLE2);
        assert(strcmp(res->u.tuple2.a->u.atom, "ok") == 0);
        const MockTerm *devs = map_get_atom(res->u.tuple2.b, "devices");
        const MockTerm *d5090 = map_get_bin(devs, "0000:06:00.0");
        assert(d5090 && map_get_atom(d5090, "vram_total_bytes")->u.uv == 34190917632ULL);
        mock_env_destroy(&env);

        mock_env_init(&env);
        on_unload(&env, priv3);
        mock_env_destroy(&env);
    }
}

static void test_nvml_broken_abi_zero_leak(void) {
    void *priv = NULL;
    ErlNifEnv load_env;
    mock_env_init(&load_env);
    assert(on_load(&load_env, &priv, &load_env.nil_term) == 0);
    mock_env_destroy(&load_env);

    for (int i = 0; i < 50; i++) {
        ErlNifEnv env;
        mock_env_init_with_priv(&env, priv);
        ERL_NIF_TERM list = enif_make_list(&env, 1, make_bin(&env, "0000:06:00.0"));
        ERL_NIF_TERM res = nif_nvml_query(&env, 1, &list);
        assert(res->kind == MOCK_T_TUPLE2);
        assert(strcmp(res->u.tuple2.a->u.atom, "ok") == 0);
        const MockTerm *warns = map_get_atom(res->u.tuple2.b, "warnings");
        assert(list_contains_bin(warns, "nvml_unavailable:abi_mismatch"));
        mock_env_destroy(&env);
    }
#if defined(__GLIBC__)
    /* On glibc, dlclose() must drop the refcount to zero and unmap the invalid library. */
    assert(proc_maps_contains("libnvidia-ml.so.1") == 0);
#endif
    ErlNifEnv unload_env;
    mock_env_init(&unload_env);
    on_unload(&unload_env, priv);
    mock_env_destroy(&unload_env);
}

#endif /* SILICO_GPU_HAS_NVML */

static void test_zero_wake_pci_removable(const char *root) {
    /* 1. Suspended endpoint with removable="removable" reports removable=true without link reads. */
    char susp_br[PATH_MAX], susp_gpu[PATH_MAX];
    assert(join_path(susp_br, sizeof(susp_br), root, "/rem/pci0000:00/0000:00:01.0"));
    assert(join_path(susp_gpu, sizeof(susp_gpu), susp_br, "/0000:04:00.0"));
    write_file_str(susp_br, "class", "0x060400\n");
    write_file_str(susp_br, "removable", "fixed\n");
    write_file_str(susp_gpu, "vendor", "0x10de\n");
    write_file_str(susp_gpu, "device", "0x2b85\n");
    write_file_str(susp_gpu, "removable", "removable\n");
    write_file_str(susp_gpu, "power/runtime_status", "suspended\n");
    write_file_str(susp_gpu, "current_link_speed", "16.0 GT/s PCIe\n");
    {
        ErlNifEnv env;
        mock_env_init(&env);
        ERL_NIF_TERM dev = enif_make_new_map(&env);
        RuntimeStatusKind k = read_runtime_status(susp_gpu, NULL, 0);
        assert(!runtime_status_allows_wake_reads(k));
        attach_pci_info(&env, susp_gpu, 0, &dev);
        const MockTerm *pci = map_get_atom(dev, "pci");
        const MockTerm *rem = map_get_atom(pci, "removable");
        assert(rem && rem->kind == MOCK_T_ATOM && strcmp(rem->u.atom, "true") == 0);
        assert(map_get_atom(pci, "current_link_speed_raw") == NULL);
        mock_env_destroy(&env);
    }

    /* 2. Suspended fixed GPU behind removable Thunderbolt bridge reports removable=true. */
    write_file_str(susp_br, "removable", "removable\n");
    write_file_str(susp_gpu, "removable", "fixed\n");
    assert(detect_pci_removable(susp_gpu) == 1);

    /* 3. Fixed GPU with fixed bridge reports removable=false. */
    write_file_str(susp_br, "removable", "fixed\n");
    write_file_str(susp_gpu, "removable", "fixed\n");
    assert(detect_pci_removable(susp_gpu) == 0);

    /* 4. Unknown/absent removable reports -1 (omitted). */
    write_file_str(susp_gpu, "removable", "unknown\n");
    assert(detect_pci_removable(susp_gpu) == -1);
}

static void print_mock_map(const MockTerm *m) {
    assert(m && m->kind == MOCK_T_MAP);
    for (size_t i = 0; i < m->u.map.count; i++) {
        const MockTerm *k = m->u.map.entries[i].key;
        const MockTerm *v = m->u.map.entries[i].val;
        if (k->kind == MOCK_T_ATOM) printf("  %s=", k->u.atom);
        else if (k->kind == MOCK_T_BIN) printf("  %.*s=", (int)k->u.bin.size, (const char *)k->u.bin.data);
        else printf("  ?=");
        if (v->kind == MOCK_T_BIN) printf("%.*s\n", (int)v->u.bin.size, (const char *)v->u.bin.data);
        else if (v->kind == MOCK_T_ATOM) printf("%s\n", v->u.atom);
        else if (v->kind == MOCK_T_UINT) printf("%llu\n", (unsigned long long)v->u.uv);
        else if (v->kind == MOCK_T_INT) printf("%lld\n", (long long)v->u.iv);
        else printf("<other>\n");
    }
}

static int dump_vulkan_live(void) {
    void *priv = NULL;
    ErlNifEnv load_env;
    mock_env_init(&load_env);
    assert(on_load(&load_env, &priv, &load_env.nil_term) == 0);
    mock_env_destroy(&load_env);

    /* Call twice to verify clean vkDestroyInstance + dlclose + re-open cycle. */
    for (int iter = 0; iter < 2; iter++) {
        ErlNifEnv env;
        mock_env_init_with_priv(&env, priv);
        ERL_NIF_TERM res = nif_vulkan_query(&env, 0, NULL);
        assert(res && res->kind == MOCK_T_TUPLE2);
        assert(strcmp(res->u.tuple2.a->u.atom, "ok") == 0);
        const MockTerm *body = res->u.tuple2.b;
        const MockTerm *warns = map_get_atom(body, "warnings");
        const MockTerm *devs = map_get_atom(body, "devices");
        if (iter == 0) {
            printf("warnings=%zu\n", list_len(warns));
            const MockTerm *wc = warns;
            while (wc && wc->kind == MOCK_T_CONS) {
                printf("  warn=%.*s\n", (int)wc->u.cons.head->u.bin.size, (const char *)wc->u.cons.head->u.bin.data);
                wc = wc->u.cons.tail;
            }
            printf("devices=%zu\n", list_len(devs));
            size_t idx = 0;
            const MockTerm *dc = devs;
            while (dc && dc->kind == MOCK_T_CONS) {
                printf("device[%zu]:\n", idx++);
                print_mock_map(dc->u.cons.head);
                dc = dc->u.cons.tail;
            }
        }
        mock_env_destroy(&env);
    }

    /* Verify metal_query cleanly reports unsupported_os on Linux. */
    {
        ErlNifEnv env;
        mock_env_init_with_priv(&env, priv);
        ERL_NIF_TERM mres = nif_metal_query(&env, 0, NULL);
        assert(mres && mres->kind == MOCK_T_TUPLE2);
        const MockTerm *mwarns = map_get_atom(mres->u.tuple2.b, "warnings");
        assert(list_contains_bin(mwarns, "metal_unavailable:unsupported_os"));
        mock_env_destroy(&env);
    }

    ErlNifEnv unload_env;
    mock_env_init(&unload_env);
    on_unload(&unload_env, priv);
    mock_env_destroy(&unload_env);
    return 0;
}

int main(int argc, char **argv) {
    (void)silico_mock_nif_init_unused;

    if (argc == 3 && strcmp(argv[1], "--dump-pci") == 0) {
        return dump_pci_dir(argv[2]);
    }
    if (argc == 3 && strcmp(argv[1], "--dump-devfreq") == 0) {
        return dump_devfreq_dir(argv[2]);
    }
    if (argc == 3 && strcmp(argv[1], "--dump-dt") == 0) {
        return dump_dt_dir(argv[2]);
    }
    if (argc == 2 && strcmp(argv[1], "--dump-vulkan") == 0) {
        return dump_vulkan_live();
    }

    const char *root = create_temp_root();
    test_d3cold_bridge_walk_and_soc_devfreq(root);
    test_zero_wake_pci_removable(root);
    test_bdf_and_arg_validation();

#if defined(SILICO_GPU_HAS_NVML)
    const char *mode = getenv("SILICO_TEST_NVML_MODE");
    if (mode && strcmp(mode, "normal") == 0) {
        test_nvml_normal_mode(root);
    } else if (mode && strcmp(mode, "broken_abi") == 0) {
        test_nvml_broken_abi_zero_leak();
    }
#endif

    printf("test_linux_nif_fixtures: ok\n");
    return 0;
}
