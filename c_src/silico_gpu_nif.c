#ifndef _GNU_SOURCE
#define _GNU_SOURCE
#endif
#include <ctype.h>
#include <dirent.h>
#include <errno.h>
#include <limits.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/stat.h>
#include <sys/utsname.h>
#include <unistd.h>

#include <erl_nif.h>

#if defined(__APPLE__)
#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOKitLib.h>
#include <dlfcn.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdbool.h>
#define SILICO_GPU_HAS_METAL 1
#define SILICO_GPU_HAS_STATE 1
#endif

#if defined(__linux__)
#include <dlfcn.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdbool.h>
#define SILICO_GPU_HAS_VULKAN 1
#define SILICO_GPU_HAS_STATE 1
#if !defined(__ANDROID__) && defined(__LP64__)
#define SILICO_GPU_HAS_NVML 1
#endif
#endif

/* ---------------- Term Helpers ---------------- */

static ERL_NIF_TERM make_bin_len(ErlNifEnv *env, const char *s, size_t len) {
    ERL_NIF_TERM term;
    unsigned char *dst = enif_make_new_binary(env, len, &term);
    if (dst && len > 0) {
        memcpy(dst, s, len);
    }
    return term;
}

static ERL_NIF_TERM make_bin(ErlNifEnv *env, const char *s) {
    return make_bin_len(env, s, strlen(s));
}

static void map_put(ErlNifEnv *env, ERL_NIF_TERM *map, const char *key, ERL_NIF_TERM val) {
    ERL_NIF_TERM k = enif_make_atom(env, key);
    ERL_NIF_TERM next;
    if (enif_make_map_put(env, *map, k, val, &next)) {
        *map = next;
    }
}

static void map_put_bin_key(ErlNifEnv *env, ERL_NIF_TERM *map, const char *key, ERL_NIF_TERM val) {
    ERL_NIF_TERM k = make_bin(env, key);
    ERL_NIF_TERM next;
    if (enif_make_map_put(env, *map, k, val, &next)) {
        *map = next;
    }
}

static ERL_NIF_TERM make_host_arch(ErlNifEnv *env) {
#if defined(__aarch64__) || defined(_M_ARM64)
    return enif_make_atom(env, "aarch64");
#elif defined(__x86_64__) || defined(_M_X64)
    return enif_make_atom(env, "x86_64");
#elif defined(__riscv) && (__riscv_xlen == 64)
    return enif_make_atom(env, "riscv64");
#elif defined(__riscv) && (__riscv_xlen == 32)
    return enif_make_atom(env, "riscv32");
#elif defined(__arm__)
    return enif_make_atom(env, "arm");
#elif defined(__i386__)
    return enif_make_atom(env, "x86");
#else
    return enif_make_atom(env, "unknown");
#endif
}

static ERL_NIF_TERM make_host_os(ErlNifEnv *env) {
#if defined(__APPLE__)
    return enif_make_atom(env, "macos");
#elif defined(__linux__)
    return enif_make_atom(env, "linux");
#elif defined(__FreeBSD__)
    return enif_make_atom(env, "freebsd");
#else
    return enif_make_atom(env, "unknown");
#endif
}

static void add_kernel_release(ErlNifEnv *env, ERL_NIF_TERM *root, char *rel_out, size_t rel_cap) {
    struct utsname uts;
    if (uname(&uts) == 0 && uts.release[0] != '\0') {
        map_put(env, root, "kernel_release", make_bin(env, uts.release));
        if (rel_out && rel_cap > 0) {
            size_t len = strlen(uts.release);
            if (len < rel_cap) {
                memcpy(rel_out, uts.release, len + 1);
            }
        }
    }
}

static int is_ascii_hex_span(const char *s, size_t n) {
    for (size_t i = 0; i < n; i++) {
        unsigned char c = (unsigned char)s[i];
        if (!((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F'))) {
            return 0;
        }
    }
    return 1;
}

/* Matches PCI BDF hex{4,8} ":" hex{2} ":" [01]hex "." [0-7] (device 0x00..0x1f). */
static int is_pci_bdf_name(const char *name) {
    if (!name) return 0;
    const char *c1 = strchr(name, ':');
    if (!c1) return 0;
    size_t dom_len = (size_t)(c1 - name);
    if (dom_len < 4 || dom_len > 8 || !is_ascii_hex_span(name, dom_len)) return 0;
    const char *bus = c1 + 1;
    if (strlen(bus) != 7) return 0;
    if (!is_ascii_hex_span(bus, 2)) return 0;
    if (bus[2] != ':') return 0;
    if (bus[3] != '0' && bus[3] != '1') return 0;
    if (!is_ascii_hex_span(bus + 4, 1)) return 0;
    if (bus[5] != '.') return 0;
    if (bus[6] < '0' || bus[6] > '7') return 0;
    return 1;
}

/* ---------------- macOS Probe (Pure IOKit, Zero Metal Wake) ---------------- */

#if defined(__APPLE__)

static int cf_to_u64(CFTypeRef ref, uint64_t *out) {
    if (!ref) return 0;
    CFTypeID tid = CFGetTypeID(ref);
    if (tid == CFNumberGetTypeID()) {
        int64_t val = 0;
        if (!CFNumberGetValue((CFNumberRef)ref, kCFNumberSInt64Type, &val)) {
            return 0;
        }
        if (val >= 0) {
            *out = (uint64_t)val;
            return 1;
        }
        CFNumberType ntype = CFNumberGetType((CFNumberRef)ref);
        if (ntype == kCFNumberSInt32Type || ntype == kCFNumberIntType) {
            *out = (uint64_t)(uint32_t)(int32_t)val;
            return 1;
        }
        if (ntype == kCFNumberSInt16Type || ntype == kCFNumberShortType) {
            *out = (uint64_t)(uint16_t)(int16_t)val;
            return 1;
        }
        if (ntype == kCFNumberSInt8Type || ntype == kCFNumberCharType) {
            *out = (uint64_t)(uint8_t)(int8_t)val;
            return 1;
        }
        return 0;
    }
    if (tid == CFDataGetTypeID()) {
        CFIndex len = CFDataGetLength((CFDataRef)ref);
        const UInt8 *p = CFDataGetBytePtr((CFDataRef)ref);
        if (!p || len <= 0) return 0;
        if (len == 1) {
            *out = (uint64_t)p[0];
            return 1;
        }
        if (len == 2) {
            *out = (uint64_t)((uint16_t)p[0] | ((uint16_t)p[1] << 8));
            return 1;
        }
        if (len == 3) {
            uint32_t v = (uint32_t)p[0]
                | ((uint32_t)p[1] << 8)
                | ((uint32_t)p[2] << 16);
            *out = (uint64_t)v;
            return 1;
        }
        if (len == 4) {
            uint32_t v = (uint32_t)p[0]
                | ((uint32_t)p[1] << 8)
                | ((uint32_t)p[2] << 16)
                | ((uint32_t)p[3] << 24);
            *out = (uint64_t)v;
            return 1;
        }
        if (len == 8) {
            uint64_t v = 0;
            for (int i = 0; i < 8; i++) v |= ((uint64_t)p[i] << (i * 8));
            *out = v;
            return 1;
        }
    }
    return 0;
}

static int cf_to_bool(CFTypeRef ref, int *out) {
    if (!ref) return 0;
    if (CFGetTypeID(ref) == CFBooleanGetTypeID()) {
        *out = CFBooleanGetValue((CFBooleanRef)ref) ? 1 : 0;
        return 1;
    }
    return 0;
}

static int cf_to_str(CFTypeRef ref, char *buf, size_t cap) {
    if (!buf || cap == 0) return 0;
    buf[0] = '\0';
    if (!ref) return 0;
    CFTypeID tid = CFGetTypeID(ref);
    if (tid == CFStringGetTypeID()) {
        if (CFStringGetCString((CFStringRef)ref, buf, (CFIndex)cap, kCFStringEncodingUTF8)) {
            return strlen(buf) > 0;
        }
        buf[0] = '\0';
        return 0;
    }
    if (tid == CFDataGetTypeID()) {
        CFIndex len = CFDataGetLength((CFDataRef)ref);
        const UInt8 *p = CFDataGetBytePtr((CFDataRef)ref);
        if (!p || len <= 0) return 0;
        size_t n = (size_t)len;
        if (n >= cap) n = cap - 1;
        memcpy(buf, p, n);
        buf[n] = '\0';
        while (n > 0 && buf[n - 1] == '\0') n--;
        if (n == 0 || buf[0] == '\0') {
            buf[0] = '\0';
            return 0;
        }
        return 1;
    }
    return 0;
}

/* Parse Apple Silicon sgx perf-states: one or more contiguous {u32 freq, u32 mv}
 * sub-tables separated by <= 1 idle markers. Frequencies must share consistent
 * Hz or kHz units (50 MHz..10 GHz), voltage levels (when not 0xffffffff) must
 * be non-decreasing within each sub-table, and each sub-table's ending frequency
 * must be >= its starting frequency (allowing interleaved nominal/boost pairs
 * at adjacent voltage steps while rejecting descending clock-period tables). */
static int parse_perf_states_data(CFTypeRef ref, uint64_t *out_min_khz, uint64_t *out_max_khz) {
    if (!ref || CFGetTypeID(ref) != CFDataGetTypeID()) return 0;
    CFIndex len = CFDataGetLength((CFDataRef)ref);
    if (len < 8 || len > 8192 || (len % 8) != 0) return 0;
    const UInt8 *p = CFDataGetBytePtr((CFDataRef)ref);
    if (!p) return 0;

    size_t entries = (size_t)len / 8;
    int seen_any = 0;
    int unit_hz = -1;
    uint32_t prev_mv = 0;
    uint32_t run_first_raw = 0;
    uint32_t run_last_raw = 0;
    uint64_t min_khz = 0;
    uint64_t max_khz = 0;

    for (size_t i = 0; i < entries; i++) {
        const UInt8 *rec = p + i * 8;
        uint32_t raw_val = (uint32_t)rec[0]
            | ((uint32_t)rec[1] << 8)
            | ((uint32_t)rec[2] << 16)
            | ((uint32_t)rec[3] << 24);
        uint32_t mv = (uint32_t)rec[4]
            | ((uint32_t)rec[5] << 8)
            | ((uint32_t)rec[6] << 16)
            | ((uint32_t)rec[7] << 24);
        if (raw_val <= 1u) {
            if (run_first_raw > 0 && run_last_raw < run_first_raw) return 0;
            prev_mv = 0;
            run_first_raw = 0;
            run_last_raw = 0;
            continue;
        }
        int entry_unit = -1;
        if (raw_val >= 50000000u) {
            entry_unit = 1; /* Hz */
        } else if (raw_val >= 50000u && raw_val <= 20000000u) {
            entry_unit = 0; /* kHz */
        } else {
            return 0;
        }
        if (unit_hz < 0) {
            unit_hz = entry_unit;
        } else if (unit_hz != entry_unit) {
            return 0;
        }
        if (mv != 0xffffffffu) {
            if (prev_mv > 0 && mv < prev_mv) return 0;
            prev_mv = mv;
        }
        if (run_first_raw == 0) run_first_raw = raw_val;
        run_last_raw = raw_val;
        uint64_t khz = unit_hz ? ((uint64_t)raw_val / 1000ULL) : (uint64_t)raw_val;
        if (!seen_any || khz < min_khz) min_khz = khz;
        if (!seen_any || khz > max_khz) max_khz = khz;
        seen_any = 1;
    }

    if (run_first_raw > 0 && run_last_raw < run_first_raw) return 0;
    if (!seen_any || min_khz == 0 || max_khz < min_khz) return 0;
    *out_min_khz = min_khz;
    *out_max_khz = max_khz;
    return 1;
}

static int copy_iokit_service_path(io_registry_entry_t entry, ErlNifEnv *env, ERL_NIF_TERM *out_term) {
    CFStringRef path_ref = IORegistryEntryCopyPath(entry, kIOServicePlane);
    if (!path_ref) return 0;

    CFIndex max_size = CFStringGetMaximumSizeForEncoding(
        CFStringGetLength(path_ref), kCFStringEncodingUTF8
    ) + 1;
    if (max_size <= 1) {
        CFRelease(path_ref);
        return 0;
    }
    char *buf = (char *)enif_alloc((size_t)max_size);
    if (!buf) {
        CFRelease(path_ref);
        return 0;
    }
    int ok = 0;
    if (CFStringGetCString(path_ref, buf, max_size, kCFStringEncodingUTF8) && buf[0] != '\0') {
        *out_term = make_bin(env, buf);
        ok = 1;
    }
    enif_free(buf);
    CFRelease(path_ref);
    return ok;
}

static void strip_at_location_buf(char *s) {
    char *at = strchr(s, '@');
    if (at) *at = '\0';
}

static const char *macos_vendor_from_id(uint16_t vid) {
    switch (vid) {
        case 0x106bu: return "Apple";
        case 0x1002u: return "AMD";
        case 0x8086u: return "Intel";
        case 0x10deu: return "NVIDIA";
        default: return NULL;
    }
}

static void probe_macos_accelerators(
    ErlNifEnv *env,
    ERL_NIF_TERM *devices_list,
    ERL_NIF_TERM *warnings_list,
    int *complete
) {
    CFMutableDictionaryRef matching = IOServiceMatching("IOAccelerator");
    if (!matching) {
        *warnings_list = enif_make_list_cell(env, make_bin(env, "iokit_gpu_probe_failed"), *warnings_list);
        *complete = 0;
        return;
    }

    io_iterator_t iter = 0;
    if (IOServiceGetMatchingServices(MACH_PORT_NULL, matching, &iter) != KERN_SUCCESS) {
        *warnings_list = enif_make_list_cell(env, make_bin(env, "iokit_gpu_probe_failed"), *warnings_list);
        *complete = 0;
        return;
    }
    if (iter == 0) {
        return;
    }

    io_object_t svc;
    while ((svc = IOIteratorNext(iter)) != 0) {
        ERL_NIF_TERM dev = enif_make_new_map(env);
        ERL_NIF_TERM details = enif_make_new_map(env);

        ERL_NIF_TERM path_term;
        if (copy_iokit_service_path(svc, env, &path_term)) {
            map_put(env, &dev, "id", path_term);
        } else {
            *warnings_list = enif_make_list_cell(env, make_bin(env, "iokit_path_unavailable"), *warnings_list);
            *complete = 0;
        }

        uint64_t svc_reg_id = 0;
        if (IORegistryEntryGetRegistryEntryID(svc, &svc_reg_id) == KERN_SUCCESS && svc_reg_id > 0) {
            map_put_bin_key(env, &details, "iokit.registry_id", enif_make_uint64(env, svc_reg_id));
        }

        io_name_t cls_name = "";
        char io_class[128] = "";
        CFTypeRef cls_ref = IORegistryEntryCreateCFProperty(svc, CFSTR("IOClass"), kCFAllocatorDefault, 0);
        if (cls_ref && cf_to_str(cls_ref, io_class, sizeof(io_class))) {
            /* prefer IOClass property */
        } else if (IOObjectGetClass(svc, cls_name) == KERN_SUCCESS && cls_name[0] != '\0') {
            snprintf(io_class, sizeof(io_class), "%s", cls_name);
        }
        if (cls_ref) CFRelease(cls_ref);
        if (io_class[0] != '\0') {
            map_put_bin_key(env, &details, "iokit.class", make_bin(env, io_class));
        }

        char name_buf[128] = "";
        char parent_class[128] = "";
        char parent_model[256] = "";
        int parent_has_pci = 0;
        int parent_pci_tunnelled = 0;
        int parent_pci_external = -1;
        uint64_t parent_vram = 0;
        uint64_t ps_min_khz = 0, ps_max_khz = 0;
        int has_perf_states = 0;

        io_registry_entry_t parent = 0;
        if (IORegistryEntryGetParentEntry(svc, kIOServicePlane, &parent) == KERN_SUCCESS && parent != 0) {
            io_name_t pcls = "";
            if (IOObjectGetClass(parent, pcls) == KERN_SUCCESS && pcls[0] != '\0') {
                snprintf(parent_class, sizeof(parent_class), "%s", pcls);
            }

            CFTypeRef pname_ref = IORegistryEntryCreateCFProperty(parent, CFSTR("name"), kCFAllocatorDefault, 0);
            if (pname_ref) {
                cf_to_str(pname_ref, name_buf, sizeof(name_buf));
                CFRelease(pname_ref);
            }
            if (name_buf[0] == '\0') {
                io_name_t pion = "";
                if (IORegistryEntryGetName(parent, pion) == KERN_SUCCESS && pion[0] != '\0') {
                    snprintf(name_buf, sizeof(name_buf), "%s", pion);
                    strip_at_location_buf(name_buf);
                }
            }

            CFTypeRef pmodel_ref = IORegistryEntryCreateCFProperty(parent, CFSTR("model"), kCFAllocatorDefault, 0);
            if (pmodel_ref) {
                cf_to_str(pmodel_ref, parent_model, sizeof(parent_model));
                CFRelease(pmodel_ref);
            }

            CFTypeRef compat_ref = IORegistryEntryCreateCFProperty(parent, CFSTR("compatible"), kCFAllocatorDefault, 0);
            char compat_buf[128] = "";
            if (compat_ref && cf_to_str(compat_ref, compat_buf, sizeof(compat_buf))) {
                map_put_bin_key(env, &details, "dt.compatible", make_bin(env, compat_buf));
            }
            if (compat_ref) CFRelease(compat_ref);

            CFTypeRef ps_ref = IORegistryEntryCreateCFProperty(parent, CFSTR("perf-states"), kCFAllocatorDefault, 0);
            if (ps_ref) {
                if (parse_perf_states_data(ps_ref, &ps_min_khz, &ps_max_khz)) {
                    has_perf_states = 1;
                }
                CFRelease(ps_ref);
            }

            /* Parent PCI metadata if IOPCIDevice or has vendor-id + device-id */
            uint64_t pvid = 0, pdid = 0;
            CFTypeRef pvref = IORegistryEntryCreateCFProperty(parent, CFSTR("vendor-id"), kCFAllocatorDefault, 0);
            CFTypeRef pdref = IORegistryEntryCreateCFProperty(parent, CFSTR("device-id"), kCFAllocatorDefault, 0);
            if (pvref && cf_to_u64(pvref, &pvid) && pdref && cf_to_u64(pdref, &pdid)) {
                parent_has_pci = 1;
                ERL_NIF_TERM pci = enif_make_new_map(env);
                map_put(env, &pci, "vendor_id", enif_make_uint64(env, pvid & 0xffffu));
                map_put(env, &pci, "device_id", enif_make_uint64(env, pdid & 0xffffu));
                uint64_t uv = 0;
                CFTypeRef r;
                r = IORegistryEntryCreateCFProperty(parent, CFSTR("subsystem-vendor-id"), kCFAllocatorDefault, 0);
                if (r && cf_to_u64(r, &uv)) map_put(env, &pci, "subsystem_vendor_id", enif_make_uint64(env, uv & 0xffffu));
                if (r) CFRelease(r);
                r = IORegistryEntryCreateCFProperty(parent, CFSTR("subsystem-id"), kCFAllocatorDefault, 0);
                if (r && cf_to_u64(r, &uv)) map_put(env, &pci, "subsystem_device_id", enif_make_uint64(env, uv & 0xffffu));
                if (r) CFRelease(r);
                r = IORegistryEntryCreateCFProperty(parent, CFSTR("revision-id"), kCFAllocatorDefault, 0);
                if (r && cf_to_u64(r, &uv)) map_put(env, &pci, "revision", enif_make_uint64(env, uv & 0xffu));
                if (r) CFRelease(r);
                r = IORegistryEntryCreateCFProperty(parent, CFSTR("class-code"), kCFAllocatorDefault, 0);
                if (r && cf_to_u64(r, &uv)) map_put(env, &pci, "pci_class", enif_make_uint64(env, uv & 0xffffffu));
                if (r) CFRelease(r);
                map_put(env, &dev, "pci", pci);
            }
            if (pvref) CFRelease(pvref);
            if (pdref) CFRelease(pdref);

            CFTypeRef tun_ref = IORegistryEntryCreateCFProperty(parent, CFSTR("IOPCITunnelled"), kCFAllocatorDefault, 0);
            if (tun_ref) {
                int tun = 0;
                if (cf_to_bool(tun_ref, &tun) && tun) {
                    parent_pci_tunnelled = 1;
                }
                CFRelease(tun_ref);
            }

            CFTypeRef ext_ref = IORegistryEntryCreateCFProperty(parent, CFSTR("IOPCIExternal"), kCFAllocatorDefault, 0);
            if (ext_ref) {
                int ext = 0;
                if (cf_to_bool(ext_ref, &ext)) {
                    parent_pci_external = ext ? 1 : 0;
                }
                CFRelease(ext_ref);
            }

            /* Intel GPUs on macOS are always integrated (shared system RAM), so skip VRAM props. */
            if (!(parent_has_pci && (pvid & 0xffffu) == 0x8086u)) {
                uint64_t vram_tmp = 0;
                CFTypeRef vref = IORegistryEntryCreateCFProperty(parent, CFSTR("VRAM,totalsize"), kCFAllocatorDefault, 0);
                if (vref && cf_to_u64(vref, &vram_tmp) && vram_tmp > 0) {
                    parent_vram = vram_tmp;
                }
                if (vref) CFRelease(vref);
                if (parent_vram == 0) {
                    vref = IORegistryEntryCreateCFProperty(parent, CFSTR("ATY,memsize"), kCFAllocatorDefault, 0);
                    if (vref && cf_to_u64(vref, &vram_tmp) && vram_tmp > 0) parent_vram = vram_tmp;
                    if (vref) CFRelease(vref);
                }
                if (parent_vram == 0) {
                    vref = IORegistryEntryCreateCFProperty(parent, CFSTR("VRAM,totalMB"), kCFAllocatorDefault, 0);
                    if (vref && cf_to_u64(vref, &vram_tmp) && vram_tmp > 0 &&
                        vram_tmp <= UINT64_MAX / (1024ULL * 1024ULL)) {
                        parent_vram = vram_tmp * 1024ULL * 1024ULL;
                    }
                    if (vref) CFRelease(vref);
                }
            }

            IOObjectRelease(parent);
        }

        if (name_buf[0] == '\0') {
            io_name_t ion = "";
            if (IORegistryEntryGetName(svc, ion) == KERN_SUCCESS && ion[0] != '\0') {
                snprintf(name_buf, sizeof(name_buf), "%s", ion);
                strip_at_location_buf(name_buf);
            } else {
                snprintf(name_buf, sizeof(name_buf), "gpu");
            }
        }
        map_put(env, &dev, "name", make_bin(env, name_buf));
        map_put(env, &dev, "phase", enif_make_uint(env, 1));
        map_put(env, &dev, "priority", enif_make_uint(env, 10));

        char sbuf[256] = "";
        char prov_class[128] = "";
        CFTypeRef ref;

        ref = IORegistryEntryCreateCFProperty(svc, CFSTR("IOProviderClass"), kCFAllocatorDefault, 0);
        if (ref) {
            cf_to_str(ref, prov_class, sizeof(prov_class));
            CFRelease(ref);
        }

        const char *bus_atom = "unknown";
        if (strcmp(io_class, "AppleParavirtGPU") == 0) {
            bus_atom = parent_has_pci ? "pci" : "virtual";
        } else if (strcmp(prov_class, "IOPCIDevice") == 0 || strcmp(parent_class, "IOPCIDevice") == 0 || parent_has_pci) {
            bus_atom = "pci";
        } else if (strcmp(prov_class, "AppleARMIODevice") == 0 || strncmp(io_class, "AGXAccelerator", 14) == 0) {
            bus_atom = "soc";
        }
        map_put(env, &dev, "bus", enif_make_atom(env, bus_atom));

        int cmd_enabled = 1;
        ref = IORegistryEntryCreateCFProperty(svc, CFSTR("CommandSubmissionEnabled"), kCFAllocatorDefault, 0);
        if (ref && cf_to_bool(ref, &cmd_enabled)) {
            map_put(env, &dev, "state", enif_make_atom(env, cmd_enabled ? "ready" : "offline"));
        } else {
            map_put(env, &dev, "state", enif_make_atom(env, "ready"));
        }
        if (ref) CFRelease(ref);

        uint64_t own_vid = 0;
        ref = IORegistryEntryCreateCFProperty(svc, CFSTR("vendor-id"), kCFAllocatorDefault, 0);
        if (ref && cf_to_u64(ref, &own_vid)) {
            const char *vname = macos_vendor_from_id((uint16_t)(own_vid & 0xffffu));
            if (vname) map_put(env, &dev, "vendor", make_bin(env, vname));
        }
        if (ref) CFRelease(ref);

        ref = IORegistryEntryCreateCFProperty(svc, CFSTR("model"), kCFAllocatorDefault, 0);
        if (ref && cf_to_str(ref, sbuf, sizeof(sbuf))) {
            map_put(env, &dev, "model", make_bin(env, sbuf));
        } else if (parent_model[0] != '\0') {
            map_put(env, &dev, "model", make_bin(env, parent_model));
        }
        if (ref) CFRelease(ref);
        if (parent_pci_tunnelled) {
            map_put_bin_key(env, &details, "iokit.pci_tunnelled", enif_make_atom(env, "true"));
        }
        if (parent_pci_external >= 0) {
            map_put_bin_key(env, &details, "iokit.pci_external", enif_make_atom(env, parent_pci_external ? "true" : "false"));
        }

        ref = IORegistryEntryCreateCFProperty(svc, CFSTR("CFBundleIdentifier"), kCFAllocatorDefault, 0);
        if (ref && cf_to_str(ref, sbuf, sizeof(sbuf))) map_put(env, &dev, "driver", make_bin(env, sbuf));
        if (ref) CFRelease(ref);

        ref = IORegistryEntryCreateCFProperty(svc, CFSTR("IOSourceVersion"), kCFAllocatorDefault, 0);
        if (ref && cf_to_str(ref, sbuf, sizeof(sbuf))) map_put(env, &dev, "driver_version", make_bin(env, sbuf));
        if (ref) CFRelease(ref);

        ref = IORegistryEntryCreateCFProperty(svc, CFSTR("IONameMatched"), kCFAllocatorDefault, 0);
        if (ref && cf_to_str(ref, sbuf, sizeof(sbuf))) map_put_bin_key(env, &details, "iokit.name_matched", make_bin(env, sbuf));
        if (ref) CFRelease(ref);

        ref = IORegistryEntryCreateCFProperty(svc, CFSTR("MetalPluginName"), kCFAllocatorDefault, 0);
        if (ref && cf_to_str(ref, sbuf, sizeof(sbuf))) map_put_bin_key(env, &details, "iokit.metal_plugin_name", make_bin(env, sbuf));
        if (ref) CFRelease(ref);

        ref = IORegistryEntryCreateCFProperty(svc, CFSTR("MetalPluginClassName"), kCFAllocatorDefault, 0);
        if (ref && cf_to_str(ref, sbuf, sizeof(sbuf))) map_put_bin_key(env, &details, "iokit.metal_plugin_class_name", make_bin(env, sbuf));
        if (ref) CFRelease(ref);

        uint64_t core_count = 0;
        ref = IORegistryEntryCreateCFProperty(svc, CFSTR("gpu-core-count"), kCFAllocatorDefault, 0);
        if (ref) {
            (void)cf_to_u64(ref, &core_count);
            CFRelease(ref);
        }

        CFTypeRef cfg_ref = IORegistryEntryCreateCFProperty(svc, CFSTR("GPUConfigurationVariable"), kCFAllocatorDefault, 0);
        if (cfg_ref && CFGetTypeID(cfg_ref) == CFDictionaryGetTypeID()) {
            CFDictionaryRef dict = (CFDictionaryRef)cfg_ref;
            uint64_t uv = 0;
            CFTypeRef v;
            if (core_count == 0) {
                v = CFDictionaryGetValue(dict, CFSTR("num_cores"));
                if (v && cf_to_u64(v, &uv) && uv > 0) core_count = uv;
            }
            v = CFDictionaryGetValue(dict, CFSTR("gpu_gen"));
            if (v && cf_to_u64(v, &uv)) map_put_bin_key(env, &details, "iokit.gpu_gen", enif_make_uint64(env, uv));
            v = CFDictionaryGetValue(dict, CFSTR("gpu_var"));
            if (v && cf_to_str(v, sbuf, sizeof(sbuf))) map_put_bin_key(env, &details, "iokit.gpu_var", make_bin(env, sbuf));
            v = CFDictionaryGetValue(dict, CFSTR("num_mgpus"));
            if (v && cf_to_u64(v, &uv)) map_put_bin_key(env, &details, "iokit.num_mgpus", enif_make_uint64(env, uv));
            v = CFDictionaryGetValue(dict, CFSTR("num_gps"));
            if (v && cf_to_u64(v, &uv)) map_put_bin_key(env, &details, "iokit.num_gps", enif_make_uint64(env, uv));
        }
        if (cfg_ref) CFRelease(cfg_ref);

        if (core_count > 0) {
            map_put(env, &dev, "compute_units", enif_make_uint64(env, core_count));
        }
        if (parent_vram > 0) {
            map_put(env, &dev, "vram_bytes", enif_make_uint64(env, parent_vram));
        }
        if (has_perf_states) {
            map_put(env, &dev, "min_freq_khz", enif_make_uint64(env, ps_min_khz));
            map_put(env, &dev, "max_freq_khz", enif_make_uint64(env, ps_max_khz));
            map_put_bin_key(env, &details, "pmgr.freq_source", make_bin(env, "perf-states"));
        }

        map_put(env, &dev, "details", details);
        *devices_list = enif_make_list_cell(env, dev, *devices_list);
        IOObjectRelease(svc);
    }

    if (!IOIteratorIsValid(iter)) {
        *warnings_list = enif_make_list_cell(env, make_bin(env, "iokit_registry_changed"), *warnings_list);
        *complete = 0;
    }
    IOObjectRelease(iter);
}

static ERL_NIF_TERM probe_macos(ErlNifEnv *env) {
    ERL_NIF_TERM root = enif_make_new_map(env);
    map_put(env, &root, "os", make_host_os(env));
    map_put(env, &root, "arch", make_host_arch(env));
    add_kernel_release(env, &root, NULL, 0);

    ERL_NIF_TERM devices = enif_make_list(env, 0);
    ERL_NIF_TERM warnings = enif_make_list(env, 0);
    int complete = 1;

    probe_macos_accelerators(env, &devices, &warnings, &complete);

    map_put(env, &root, "complete", enif_make_atom(env, complete ? "true" : "false"));
    map_put(env, &root, "warnings", warnings);
    map_put(env, &root, "raw_devices", devices);
    return enif_make_tuple2(env, enif_make_atom(env, "ok"), root);
}

#endif /* __APPLE__ */

/* ---------------- Linux Probe (Safe Read-Only, Zero-Wake Sysfs/Procfs) ---------------- */

#if defined(__linux__)

static int copy_str_bounded(char *out, size_t cap, const char *src) {
    if (!out || !src || cap == 0) return 0;
    size_t len = strlen(src);
    if (len == 0 || len >= cap) return 0;
    memcpy(out, src, len + 1);
    return 1;
}

static int join_path(char *out, size_t cap, const char *a, const char *b) {
    if (!out || !a || !b || cap == 0) return 0;
    size_t alen = strlen(a);
    size_t blen = strlen(b);
    if (alen + blen + 1 > cap) return 0;
    memcpy(out, a, alen);
    memcpy(out + alen, b, blen + 1);
    return 1;
}

static int join_path3(char *out, size_t cap, const char *a, const char *b, const char *c) {
    if (!out || !a || !b || !c || cap == 0) return 0;
    size_t alen = strlen(a);
    size_t blen = strlen(b);
    size_t clen = strlen(c);
    if (alen + blen + clen + 1 > cap) return 0;
    memcpy(out, a, alen);
    memcpy(out + alen, b, blen);
    memcpy(out + alen + blen, c, clen + 1);
    return 1;
}

static int all_digits_str(const char *s) {
    if (!s || s[0] == '\0') return 0;
    for (const char *p = s; *p; p++) {
        if (!isdigit((unsigned char)*p)) return 0;
    }
    return 1;
}

static int is_ascii_trim_byte(unsigned char c) {
    return c == ' ' || c == '\t' || c == '\r' || c == '\n' || c == '\0';
}

static int read_file_str_ex(const char *path, char *buf, size_t cap, int reject_truncated) {
    if (!buf || cap == 0) return 0;
    buf[0] = '\0';
    if (!path) return 0;
    FILE *f = fopen(path, "rb");
    if (!f) return 0;
    size_t n = fread(buf, 1, cap - 1, f);
    int io_err = ferror(f);
    int truncated = 0;
    if (!io_err && reject_truncated && n == cap - 1) {
        int extra = fgetc(f);
        if (ferror(f)) {
            io_err = 1;
        } else if (extra != EOF) {
            truncated = 1;
        }
    }
    fclose(f);
    if (io_err || truncated || n == 0) {
        buf[0] = '\0';
        return 0;
    }
    buf[n] = '\0';
    while (n > 0 && is_ascii_trim_byte((unsigned char)buf[n - 1])) {
        buf[--n] = '\0';
    }
    size_t start = 0;
    while (start < n && is_ascii_trim_byte((unsigned char)buf[start])) {
        start++;
    }
    if (start > 0) {
        n -= start;
        memmove(buf, buf + start, n + 1);
    }
    if (n == 0 || memchr(buf, '\0', n) != NULL) {
        buf[0] = '\0';
        return 0;
    }
    return 1;
}

static int read_file_str(const char *path, char *buf, size_t cap) {
    return read_file_str_ex(path, buf, cap, 0);
}

static int parse_u64_str(const char *s, int base, uint64_t *out) {
    if (!s || !out || s[0] == '\0') return 0;
    const char *p = s;
    if (base == 16) {
        if (p[0] == '0' && (p[1] == 'x' || p[1] == 'X')) {
            p += 2;
        }
        if (p[0] == '\0') return 0;
        for (const char *q = p; *q != '\0'; q++) {
            if (!isxdigit((unsigned char)*q)) return 0;
        }
    } else if (base == 10) {
        for (const char *q = p; *q != '\0'; q++) {
            if (!isdigit((unsigned char)*q)) return 0;
        }
    } else {
        return 0;
    }
    char *end = NULL;
    errno = 0;
    unsigned long long v = strtoull(p, &end, base);
    if (errno != 0 || end == p || *end != '\0') return 0;
    *out = (uint64_t)v;
    return 1;
}

static int parse_u32_str(const char *s, uint32_t *out) {
    uint64_t v = 0;
    if (!out || !parse_u64_str(s, 10, &v) || v > UINT32_MAX) return 0;
    *out = (uint32_t)v;
    return 1;
}

static int parse_u32_span(const char *s, size_t len, uint32_t *out) {
    if (!s || !out || len == 0) return 0;
    for (size_t j = 0; j < len; j++) {
        if (!isdigit((unsigned char)s[j])) return 0;
    }
    size_t i = 0;
    while (i + 1 < len && s[i] == '0') i++;
    size_t sig_len = len - i;
    if (sig_len > 10) return 0;
    char tmp[16];
    memcpy(tmp, s + i, sig_len);
    tmp[sig_len] = '\0';
    return parse_u32_str(tmp, out);
}

static int parse_i64_str(const char *s, int64_t *out) {
    if (!s || !out || s[0] == '\0') return 0;
    const char *p = (s[0] == '-') ? (s + 1) : s;
    if (!all_digits_str(p)) return 0;
    char *end = NULL;
    errno = 0;
    long long v = strtoll(s, &end, 10);
    if (errno != 0 || end == s || *end != '\0') return 0;
    *out = (int64_t)v;
    return 1;
}

static int read_file_u64_base(const char *path, int base, uint64_t *out) {
    char buf[128] = "";
    if (!read_file_str_ex(path, buf, sizeof(buf), 1)) return 0;
    return parse_u64_str(buf, base, out);
}

static int read_file_i64(const char *path, int64_t *out) {
    char buf[128] = "";
    if (!read_file_str_ex(path, buf, sizeof(buf), 1)) return 0;
    return parse_i64_str(buf, out);
}

#define MAX_PROC_LINE_BYTES 511
#define MAX_KFD_KEY_BYTES 63
#define MAX_KFD_VAL_BYTES 63

/* Returns 1 on line read, 0 on clean EOF, -1 on stream read error (or invalid args). */
static int read_line_bounded(
    FILE *f,
    char *buf,
    size_t cap,
    size_t *out_len,
    int *out_truncated,
    int *out_has_nul
) {
    if (buf && cap > 0) buf[0] = '\0';
    if (out_len) *out_len = 0;
    if (out_truncated) *out_truncated = 0;
    if (out_has_nul) *out_has_nul = 0;
    if (!f || !buf || cap == 0) return -1;
    if (ferror(f)) return -1;
    if (feof(f)) return 0;

    size_t len = 0;
    int truncated = 0;
    int has_nul = 0;
    int saw_any = 0;
    int ended_nl = 0;
    int ch;

    while ((ch = fgetc(f)) != EOF) {
        saw_any = 1;
        if (ch == '\n') {
            ended_nl = 1;
            break;
        }
        if (ch == '\0') {
            has_nul = 1;
        }
        if (len < cap - 1) {
            buf[len++] = (char)ch;
        } else {
            truncated = 1;
        }
    }
    if (ferror(f)) {
        buf[0] = '\0';
        return -1;
    }
    if (!saw_any) {
        return 0;
    }
    if (!truncated && ended_nl && len > 0 && buf[len - 1] == '\r') {
        len--;
    }
    buf[len] = '\0';
    if (out_len) *out_len = len;
    if (out_truncated) *out_truncated = truncated;
    if (out_has_nul) *out_has_nul = has_nul;
    return 1;
}

static int parse_kfd_kv_u64_line(const char *line, char *key_out, size_t key_cap, uint64_t *val_out) {
    if (!line || !key_out || key_cap == 0 || !val_out) return 0;
    key_out[0] = '\0';
    const char *p = line;
    while (*p == ' ' || *p == '\t') p++;
    if (*p == '\0') return 0;
    const char *kstart = p;
    while (*p && *p != ' ' && *p != '\t') p++;
    size_t klen = (size_t)(p - kstart);
    if (klen == 0 || klen >= key_cap) return 0;
    if (*p != ' ' && *p != '\t') return 0;
    while (*p == ' ' || *p == '\t') p++;
    const char *vstart = p;
    while (*p && *p != ' ' && *p != '\t') p++;
    size_t vlen = (size_t)(p - vstart);
    if (vlen == 0 || vlen > MAX_KFD_VAL_BYTES) return 0;
    char vbuf[MAX_KFD_VAL_BYTES + 1];
    memcpy(vbuf, vstart, vlen);
    vbuf[vlen] = '\0';
    uint64_t v = 0;
    if (!parse_u64_str(vbuf, 10, &v)) return 0;
    memcpy(key_out, kstart, klen);
    key_out[klen] = '\0';
    *val_out = v;
    return 1;
}

static int read_link_basename(const char *link_path, char *buf, size_t cap) {
    char tmp[PATH_MAX];
    ssize_t n = readlink(link_path, tmp, sizeof(tmp));
    if (n <= 0 || (size_t)n >= sizeof(tmp)) return 0;
    tmp[n] = '\0';
    const char *base = strrchr(tmp, '/');
    base = base ? (base + 1) : tmp;
    return copy_str_bounded(buf, cap, base);
}

static int resolve_sysfs_realpath_buf(const char *path, char *out, size_t cap) {
    char resolved[PATH_MAX];
    if (!realpath(path, resolved)) return 0;
    if (strncmp(resolved, "/sys/", 5) != 0) return 0;
    return copy_str_bounded(out, cap, resolved);
}

static int is_sysfs_device_symlink(const char *path) {
    struct stat st;
    return (lstat(path, &st) == 0 && S_ISLNK(st.st_mode));
}

static DIR *open_sysfs_dir(
    const char *path,
    const char *label,
    ErlNifEnv *env,
    ERL_NIF_TERM *warnings_list,
    int *complete
) {
    DIR *d = opendir(path);
    if (!d && errno != ENOENT && errno != ENOTDIR) {
        char wbuf[128];
        if (join_path(wbuf, sizeof(wbuf), "sysfs_dir_unreadable:", label)) {
            *warnings_list = enif_make_list_cell(env, make_bin(env, wbuf), *warnings_list);
        }
        *complete = 0;
    }
    return d;
}

static void attach_numa_node(ErlNifEnv *env, const char *dev_dir, ERL_NIF_TERM *dev) {
    char path[PATH_MAX];
    int64_t iv = 0;
    if (join_path(path, sizeof(path), dev_dir, "/numa_node") && read_file_i64(path, &iv) && iv >= 0) {
        map_put(env, dev, "numa_node", enif_make_int64(env, iv));
    }
}

static int read_dt_compatible(const char *dev_dir, char *buf, size_t cap) {
    if (!buf || cap == 0) return 0;
    buf[0] = '\0';
    char path[PATH_MAX];
    if (!join_path(path, sizeof(path), dev_dir, "/of_node/compatible")) return 0;
    FILE *f = fopen(path, "rb");
    if (!f) return 0;
    size_t n = fread(buf, 1, cap - 1, f);
    int io_err = ferror(f);
    fclose(f);
    if (io_err || n == 0) {
        buf[0] = '\0';
        return 0;
    }
    buf[n] = '\0';
    return strlen(buf) > 0;
}

static int read_uevent_field(const char *dev_dir, const char *prefix, char *out, size_t cap) {
    char path[PATH_MAX];
    if (!join_path(path, sizeof(path), dev_dir, "/uevent")) return 0;
    FILE *f = fopen(path, "r");
    if (!f) return 0;
    size_t plen = strlen(prefix);
    char line[512];
    int found = 0;
    while (fgets(line, sizeof(line), f)) {
        if (strncmp(line, prefix, plen) == 0) {
            char *val = line + plen;
            size_t len = strlen(val);
            while (len > 0 && (val[len - 1] == '\n' || val[len - 1] == '\r')) val[--len] = '\0';
            if (len > 0 && copy_str_bounded(out, cap, val)) {
                found = 1;
                break;
            }
        }
    }
    fclose(f);
    return found;
}

static void read_driver_and_version(
    ErlNifEnv *env,
    const char *dev_dir,
    ERL_NIF_TERM *dev,
    char *driver_out,
    size_t driver_cap,
    int put_term
) {
    if (driver_out && driver_cap > 0) driver_out[0] = '\0';
    char drv_link[PATH_MAX];
    char drv_name[128] = "";
    if (!join_path(drv_link, sizeof(drv_link), dev_dir, "/driver")) return;
    if (read_link_basename(drv_link, drv_name, sizeof(drv_name))) {
        if (put_term) map_put(env, dev, "driver", make_bin(env, drv_name));
        if (driver_out && driver_cap > 0) copy_str_bounded(driver_out, driver_cap, drv_name);
        char ver_path[PATH_MAX];
        char ver_buf[128] = "";
        if (put_term && join_path(ver_path, sizeof(ver_path), dev_dir, "/driver/module/version") &&
            read_file_str(ver_path, ver_buf, sizeof(ver_buf))) {
            map_put(env, dev, "driver_version", make_bin(env, ver_buf));
        }
    }
}

static int read_module_name(const char *dev_dir, char *out, size_t cap) {
    char mlink[PATH_MAX];
    if (!join_path(mlink, sizeof(mlink), dev_dir, "/driver/module")) return 0;
    return read_link_basename(mlink, out, cap);
}

static void read_iommu_group_into_list(ErlNifEnv *env, const char *dev_dir, ERL_NIF_TERM *groups_list) {
    char path[PATH_MAX];
    char base[64] = "";
    if (!join_path(path, sizeof(path), dev_dir, "/iommu_group")) return;
    if (!read_link_basename(path, base, sizeof(base))) return;
    uint64_t gid = 0;
    if (parse_u64_str(base, 10, &gid)) {
        *groups_list = enif_make_list_cell(env, enif_make_uint64(env, gid), *groups_list);
    }
}

static void attach_device_node_access(
    ErlNifEnv *env,
    const char *dev_path,
    ERL_NIF_TERM *dev,
    ERL_NIF_TERM *warnings_list
) {
    struct stat st;
    if (lstat(dev_path, &st) == 0) {
        map_put(env, dev, "device_path", make_bin(env, dev_path));
        int ok = (access(dev_path, R_OK | W_OK) == 0);
        map_put(env, dev, "accessible", enif_make_atom(env, ok ? "true" : "false"));
    } else {
        char wbuf[512];
        if (join_path(wbuf, sizeof(wbuf), "missing_device_node:", dev_path)) {
            *warnings_list = enif_make_list_cell(env, make_bin(env, wbuf), *warnings_list);
        }
    }
}

static void read_devfreq_info(ErlNifEnv *env, const char *dev_dir, int rt_safe, ERL_NIF_TERM *dev) {
    if (!rt_safe) return;
    char df_root[PATH_MAX];
    if (!join_path(df_root, sizeof(df_root), dev_dir, "/devfreq")) return;
    DIR *d = opendir(df_root);
    if (!d) return;

    char best_name[256] = "";
    struct dirent *ent;
    while ((ent = readdir(d)) != NULL) {
        if (ent->d_name[0] == '.') continue;
        if (best_name[0] == '\0' || strcmp(ent->d_name, best_name) < 0) {
            copy_str_bounded(best_name, sizeof(best_name), ent->d_name);
        }
    }
    closedir(d);
    if (best_name[0] == '\0') return;

    char df_dir[PATH_MAX];
    if (!join_path3(df_dir, sizeof(df_dir), df_root, "/", best_name)) return;

    uint64_t min_hz = 0, max_hz = 0;
    char path[PATH_MAX];
    if (join_path(path, sizeof(path), df_dir, "/available_frequencies")) {
        FILE *f = fopen(path, "r");
        if (f) {
            char avail_buf[8192];
            size_t n = fread(avail_buf, 1, sizeof(avail_buf) - 1, f);
            int io_err = ferror(f);
            int truncated = (!io_err && n == sizeof(avail_buf) - 1 && fgetc(f) != EOF);
            fclose(f);
            if (!io_err) {
                if (truncated) {
                    while (n > 0 && !isspace((unsigned char)avail_buf[n - 1])) n--;
                }
                avail_buf[n] = '\0';
                const char *p = avail_buf;
                while (*p) {
                    while (*p && isspace((unsigned char)*p)) p++;
                    if (!*p) break;
                    if (isdigit((unsigned char)*p)) {
                        char *end = NULL;
                        errno = 0;
                        unsigned long long hz = strtoull(p, &end, 10);
                        if (errno == 0 && end != p && (*end == '\0' || isspace((unsigned char)*end)) &&
                            hz >= 1000000ULL && hz <= 100000000000ULL) {
                            if (min_hz == 0 || (uint64_t)hz < min_hz) min_hz = (uint64_t)hz;
                            if ((uint64_t)hz > max_hz) max_hz = (uint64_t)hz;
                            p = end;
                            continue;
                        }
                    }
                    while (*p && !isspace((unsigned char)*p)) p++;
                }
            }
        }
    }
    uint64_t tmp_hz = 0;
    if (min_hz == 0 && join_path(path, sizeof(path), df_dir, "/min_freq") &&
        read_file_u64_base(path, 10, &tmp_hz) && tmp_hz >= 1000000ULL && tmp_hz <= 100000000000ULL) {
        min_hz = tmp_hz;
    }
    if (max_hz == 0 && join_path(path, sizeof(path), df_dir, "/max_freq") &&
        read_file_u64_base(path, 10, &tmp_hz) && tmp_hz >= 1000000ULL && tmp_hz <= 100000000000ULL) {
        max_hz = tmp_hz;
    }
    if (min_hz > 0) map_put(env, dev, "min_freq_khz", enif_make_uint64(env, min_hz / 1000ULL));
    if (max_hz > 0) map_put(env, dev, "max_freq_khz", enif_make_uint64(env, max_hz / 1000ULL));

    if (join_path(path, sizeof(path), df_dir, "/cur_freq") &&
        read_file_u64_base(path, 10, &tmp_hz) && tmp_hz >= 1000000ULL && tmp_hz <= 100000000000ULL) {
        map_put(env, dev, "cur_freq_khz", enif_make_uint64(env, tmp_hz / 1000ULL));
    }
}

static int is_valid_pci_link_width(uint64_t w) {
    return w == 1 || w == 2 || w == 4 || w == 8 || w == 12 || w == 16 || w == 32;
}

/* Matches PCI host bus root "pci" hex{4,8} ":" hex{2}. */
static int is_pci_host_bus_root_name(const char *name) {
    if (!name || strncmp(name, "pci", 3) != 0) return 0;
    const char *p = name + 3;
    const char *colon = strchr(p, ':');
    if (!colon) return 0;
    size_t dom_len = (size_t)(colon - p);
    if (dom_len < 4 || dom_len > 8 || !is_ascii_hex_span(p, dom_len)) return 0;
    const char *bus = colon + 1;
    if (strlen(bus) != 2 || !is_ascii_hex_span(bus, 2)) return 0;
    return 1;
}

typedef enum {
    RT_STATUS_ABSENT = 0,
    RT_STATUS_ACTIVE = 1,
    RT_STATUS_NON_ACTIVE = 2,
    RT_STATUS_UNREADABLE = 3
} RuntimeStatusKind;

static int is_ascii_line_ws(unsigned char c) {
    return c == ' ' || c == '\t' || c == '\r' || c == '\n';
}

static int is_known_non_active_runtime_status(const char *s) {
    return strcmp(s, "suspended") == 0 ||
           strcmp(s, "suspending") == 0 ||
           strcmp(s, "resuming") == 0 ||
           strcmp(s, "error") == 0 ||
           strcmp(s, "unsupported") == 0;
}

/* Distinguishes genuine absence (ENOENT on a resolved device directory) from
 * ENOTDIR, read errors, empty/malformed/non-UTF-8/unknown values, embedded NULs,
 * truncation (> 63 bytes), and non-"active" kernel pm_runtime_status states.
 * Only known ASCII Linux pm_runtime_status strings are emitted verbatim; all
 * other/unrecognized values map to RT_STATUS_UNREADABLE ("unreadable"). */
static RuntimeStatusKind read_runtime_status(const char *dir, char *val_out, size_t val_cap) {
    if (val_out && val_cap > 0) val_out[0] = '\0';
    char path[PATH_MAX];
    if (!dir || !join_path(path, sizeof(path), dir, "/power/runtime_status")) {
        return RT_STATUS_UNREADABLE;
    }
    errno = 0;
    FILE *f = fopen(path, "rb");
    if (!f) {
        if (errno == ENOENT) return RT_STATUS_ABSENT;
        return RT_STATUS_UNREADABLE;
    }
    char buf[64];
    size_t n = fread(buf, 1, sizeof(buf) - 1, f);
    int io_err = ferror(f);
    int truncated = 0;
    if (!io_err && n == sizeof(buf) - 1) {
        int extra = fgetc(f);
        if (ferror(f)) {
            io_err = 1;
        } else if (extra != EOF) {
            truncated = 1;
        }
    }
    fclose(f);
    if (io_err || truncated || n == 0 || memchr(buf, '\0', n) != NULL) {
        return RT_STATUS_UNREADABLE;
    }
    buf[n] = '\0';
    while (n > 0 && is_ascii_line_ws((unsigned char)buf[n - 1])) {
        buf[--n] = '\0';
    }
    size_t start = 0;
    while (start < n && is_ascii_line_ws((unsigned char)buf[start])) {
        start++;
    }
    if (start > 0) {
        n -= start;
        memmove(buf, buf + start, n + 1);
    }
    if (n == 0) {
        return RT_STATUS_UNREADABLE;
    }
    if (strcmp(buf, "active") == 0) {
        if (val_out && val_cap > 0 && !copy_str_bounded(val_out, val_cap, buf)) {
            return RT_STATUS_UNREADABLE;
        }
        return RT_STATUS_ACTIVE;
    }
    if (is_known_non_active_runtime_status(buf)) {
        if (val_out && val_cap > 0 && !copy_str_bounded(val_out, val_cap, buf)) {
            return RT_STATUS_UNREADABLE;
        }
        return RT_STATUS_NON_ACTIVE;
    }
    return RT_STATUS_UNREADABLE;
}

static int runtime_status_allows_wake_reads(RuntimeStatusKind kind) {
    return kind == RT_STATUS_ABSENT || kind == RT_STATUS_ACTIVE;
}

static void attach_runtime_status_detail(
    ErlNifEnv *env,
    RuntimeStatusKind kind,
    const char *val,
    ERL_NIF_TERM *details
) {
    if ((kind == RT_STATUS_ACTIVE || kind == RT_STATUS_NON_ACTIVE) && val && val[0] != '\0') {
        map_put_bin_key(env, details, "linux.power_runtime_status", make_bin(env, val));
    } else if (kind == RT_STATUS_UNREADABLE) {
        map_put_bin_key(env, details, "linux.power_runtime_status", make_bin(env, "unreadable"));
    }
}

static int read_pci_removable_state(const char *dir) {
    char path[PATH_MAX];
    char sbuf[64];
    if (!join_path(path, sizeof(path), dir, "/removable")) return -1;
    if (!read_file_str_ex(path, sbuf, sizeof(sbuf), 1)) return -1;
    if (strcmp(sbuf, "removable") == 0) return 1;
    if (strcmp(sbuf, "fixed") == 0) return 0;
    return -1;
}

static int is_pci_removable(const char *dir) {
    return read_pci_removable_state(dir) == 1;
}

/* Zero-wake removable/external PCI detection: reads only sysfs `removable` on
 * the endpoint and upstream PCI BDF bridges up to the host bus root without
 * touching PCI config space, link attributes, or waking D3cold devices.
 * Returns 1 if removable/external, 0 if fixed with no removable ancestor, -1 if unknown. */
static int detect_pci_removable(const char *pci_dir) {
    int self_state = read_pci_removable_state(pci_dir);
    if (self_state == 1) return 1;

    char cur[PATH_MAX];
    if (!copy_str_bounded(cur, sizeof(cur), pci_dir)) return self_state;
    size_t len = strlen(cur);
    while (len > 1 && cur[len - 1] == '/') {
        cur[--len] = '\0';
    }

    for (unsigned int hops = 0; hops < 32; hops++) {
        char *slash = strrchr(cur, '/');
        if (!slash || slash == cur) break;
        *slash = '\0';

        const char *base = strrchr(cur, '/');
        base = base ? (base + 1) : cur;
        if (base[0] == '\0' || is_pci_host_bus_root_name(base) || !is_pci_bdf_name(base)) {
            break;
        }
        if (is_pci_removable(cur)) {
            return 1;
        }
    }
    return self_state == 0 ? 0 : -1;
}

static void attach_pci_upstream_ports(ErlNifEnv *env, const char *pci_dir, ERL_NIF_TERM *pci) {
    if (is_pci_removable(pci_dir)) return;

    char cur[PATH_MAX];
    if (!copy_str_bounded(cur, sizeof(cur), pci_dir)) return;
    size_t len = strlen(cur);
    while (len > 1 && cur[len - 1] == '/') {
        cur[--len] = '\0';
    }

    ERL_NIF_TERM hops[32];
    unsigned int nhops = 0;

    for (;;) {
        char *slash = strrchr(cur, '/');
        if (!slash || slash == cur) return;
        *slash = '\0';

        const char *base = strrchr(cur, '/');
        base = base ? (base + 1) : cur;
        if (base[0] == '\0') return;

        if (is_pci_host_bus_root_name(base)) {
            if (nhops > 0) {
                map_put(env, pci, "upstream_ports", enif_make_list_from_array(env, hops, nhops));
            }
            return;
        }

        if (nhops >= 32) return;
        if (!is_pci_bdf_name(base)) return;
        if (is_pci_removable(cur)) return;

        char path[PATH_MAX];
        uint64_t cls = 0;
        if (!join_path(path, sizeof(path), cur, "/class") ||
            !read_file_u64_base(path, 16, &cls)) {
            return;
        }
        if (((cls & 0xffffffULL) >> 8) != 0x0604ULL) return;
        if (!runtime_status_allows_wake_reads(read_runtime_status(cur, NULL, 0))) return;

        ERL_NIF_TERM hop = enif_make_new_map(env);
        char sbuf[128];
        uint64_t w = 0;
        if (join_path(path, sizeof(path), cur, "/max_link_speed") &&
            read_file_str_ex(path, sbuf, sizeof(sbuf), 1)) {
            map_put(env, &hop, "max_link_speed_raw", make_bin(env, sbuf));
        }
        if (join_path(path, sizeof(path), cur, "/max_link_width") &&
            read_file_u64_base(path, 10, &w) &&
            is_valid_pci_link_width(w)) {
            map_put(env, &hop, "max_link_width", enif_make_uint64(env, w));
        }
        hops[nhops++] = hop;
    }
}

static void attach_pci_info(ErlNifEnv *env, const char *pci_dir, int link_reads_safe, ERL_NIF_TERM *dev) {
    ERL_NIF_TERM pci = enif_make_new_map(env);
    char path[PATH_MAX];
    char sbuf[128];
    uint64_t uv = 0;

    if (read_uevent_field(pci_dir, "PCI_SLOT_NAME=", sbuf, sizeof(sbuf))) {
        map_put(env, &pci, "slot", make_bin(env, sbuf));
    } else {
        const char *base = strrchr(pci_dir, '/');
        if (base && base[1] != '\0') map_put(env, &pci, "slot", make_bin(env, base + 1));
    }

    if (join_path(path, sizeof(path), pci_dir, "/vendor") && read_file_u64_base(path, 16, &uv))
        map_put(env, &pci, "vendor_id", enif_make_uint64(env, uv & 0xffffu));

    if (join_path(path, sizeof(path), pci_dir, "/device") && read_file_u64_base(path, 16, &uv))
        map_put(env, &pci, "device_id", enif_make_uint64(env, uv & 0xffffu));

    if (join_path(path, sizeof(path), pci_dir, "/subsystem_vendor") && read_file_u64_base(path, 16, &uv))
        map_put(env, &pci, "subsystem_vendor_id", enif_make_uint64(env, uv & 0xffffu));

    if (join_path(path, sizeof(path), pci_dir, "/subsystem_device") && read_file_u64_base(path, 16, &uv))
        map_put(env, &pci, "subsystem_device_id", enif_make_uint64(env, uv & 0xffffu));

    if (join_path(path, sizeof(path), pci_dir, "/revision") && read_file_u64_base(path, 16, &uv))
        map_put(env, &pci, "revision", enif_make_uint64(env, uv & 0xffu));

    if (join_path(path, sizeof(path), pci_dir, "/class") && read_file_u64_base(path, 16, &uv))
        map_put(env, &pci, "pci_class", enif_make_uint64(env, uv & 0xffffffu));

    int rem_state = detect_pci_removable(pci_dir);
    if (rem_state == 1) {
        map_put(env, &pci, "removable", enif_make_atom(env, "true"));
    } else if (rem_state == 0) {
        map_put(env, &pci, "removable", enif_make_atom(env, "false"));
    }

    if (link_reads_safe) {
        if (join_path(path, sizeof(path), pci_dir, "/current_link_speed") &&
            read_file_str_ex(path, sbuf, sizeof(sbuf), 1))
            map_put(env, &pci, "current_link_speed_raw", make_bin(env, sbuf));

        if (join_path(path, sizeof(path), pci_dir, "/current_link_width") &&
            read_file_u64_base(path, 10, &uv) && is_valid_pci_link_width(uv))
            map_put(env, &pci, "current_link_width", enif_make_uint64(env, uv));

        if (join_path(path, sizeof(path), pci_dir, "/max_link_speed") &&
            read_file_str_ex(path, sbuf, sizeof(sbuf), 1))
            map_put(env, &pci, "max_link_speed_raw", make_bin(env, sbuf));

        if (join_path(path, sizeof(path), pci_dir, "/max_link_width") &&
            read_file_u64_base(path, 10, &uv) && is_valid_pci_link_width(uv))
            map_put(env, &pci, "max_link_width", enif_make_uint64(env, uv));

        attach_pci_upstream_ports(env, pci_dir, &pci);
    }

    map_put(env, dev, "pci", pci);
}

/* ---------------- DRM Exclusion & Driver Enrichment ---------------- */

static int kernel_release_at_least(const char *rel, unsigned int req_maj, unsigned int req_min) {
    if (!rel || !isdigit((unsigned char)rel[0])) return 0;
    const char *p = rel;
    while (isdigit((unsigned char)*p)) p++;
    size_t maj_len = (size_t)(p - rel);
    if (maj_len == 0 || *p != '.') return 0;

    const char *min_start = p + 1;
    const char *q = min_start;
    while (isdigit((unsigned char)*q)) q++;
    size_t min_len = (size_t)(q - min_start);
    if (min_len == 0) return 0;
    if (*q != '\0' && *q != '.' && *q != '-' && *q != '_' && *q != ' ' && *q != '+') return 0;

    uint32_t maj = 0, min = 0;
    if (!parse_u32_span(rel, maj_len, &maj) || !parse_u32_span(min_start, min_len, &min)) return 0;
    return (maj > req_maj) || (maj == req_maj && min >= req_min);
}

static int path_exists_stat(const char *base, const char *suffix) {
    char path[PATH_MAX];
    struct stat st;
    if (!join_path(path, sizeof(path), base, suffix)) return 0;
    return stat(path, &st) == 0;
}

static int has_hwmon_named(const char *phys_dir, const char *expected_name) {
    char hwmon_dir[PATH_MAX];
    if (!join_path(hwmon_dir, sizeof(hwmon_dir), phys_dir, "/hwmon")) return 0;
    DIR *d = opendir(hwmon_dir);
    if (!d) return 0;
    int found = 0;
    struct dirent *ent;
    while ((ent = readdir(d)) != NULL) {
        if (strncmp(ent->d_name, "hwmon", 5) != 0) continue;
        char entry_dir[PATH_MAX], path[PATH_MAX], sbuf[64];
        if (!join_path3(entry_dir, sizeof(entry_dir), hwmon_dir, "/", ent->d_name)) continue;
        if (join_path(path, sizeof(path), entry_dir, "/name") &&
            read_file_str(path, sbuf, sizeof(sbuf)) &&
            strcmp(sbuf, expected_name) == 0) {
            found = 1;
            break;
        }
    }
    closedir(d);
    return found;
}

static int has_nonempty_devfreq_dir(const char *phys_dir) {
    char df_root[PATH_MAX];
    if (!join_path(df_root, sizeof(df_root), phys_dir, "/devfreq")) return 0;
    DIR *d = opendir(df_root);
    if (!d) return 0;
    int found = 0;
    struct dirent *ent;
    while ((ent = readdir(d)) != NULL) {
        if (ent->d_name[0] != '.') {
            found = 1;
            break;
        }
    }
    closedir(d);
    return found;
}

static int is_excluded_drm_driver(const char *name) {
    if (!name || name[0] == '\0') return 0;
    static const char *const excluded[] = {
        "simple-framebuffer", "simpledrm", "ofdrm",
        "ast", "mgag200", "bochs-drm", "bochs", "cirrus", "qxl",
        "hyperv_drm", "vboxvideo", "vkms", "vgem", "udl", "evdi",
        "linlondp", "komeda", "rockchip-drm", "sun4i-drm", "imx-drm",
        "meson-drm", "mediatek-drm", "exynos-drm", "tidss", "rcar-du",
        "armada-drm", "sti", "hdlcd", "mali-dp", "pl111_drm",
        "atmel-hlcdc-display-controller", "fsl-dcu", "stm32-display",
        "ingenic-drm", "mcde", "kirin-drm", "hibmc-drm", "msm_dpu",
        "omapdrm", "loongson", "nv_platform", "tegra_drm"
    };
    for (size_t i = 0; i < sizeof(excluded) / sizeof(excluded[0]); i++) {
        if (strcmp(name, excluded[i]) == 0) return 1;
    }
    return 0;
}

static int is_excluded_drm_phys(const char *phys_dir, const char *sub_name) {
    if (sub_name && strcmp(sub_name, "faux") == 0) return 1;
    if (!phys_dir || phys_dir[0] == '\0') return 0;
    const char *base = strrchr(phys_dir, '/');
    base = base ? (base + 1) : phys_dir;
    if (strcmp(base, "vgem") == 0 || strcmp(base, "vkms") == 0) return 1;
    if (strncmp(base, "amdgpu_xcp", 10) == 0) return 1;
    return 0;
}

static int is_known_gpu_drm_driver(const char *name) {
    if (!name || name[0] == '\0') return 0;
    static const char *const known[] = {
        "nvidia", "amdgpu", "radeon", "i915", "xe", "nouveau",
        "nova", "NovaCore", "nova-core", "nova_core", "nova_drm",
        "Nova.Nova", "nova-drm.nova-drm",
        "asahi", "panthor", "panfrost", "lima", "v3d", "etnaviv",
        "powervr", "pvrsrvkm", "vmwgfx"
    };
    for (size_t i = 0; i < sizeof(known) / sizeof(known[0]); i++) {
        if (strcmp(name, known[i]) == 0) return 1;
    }
    return 0;
}

static int is_msm_display_controller(const char *drv, const char *mod, const char *compat) {
    if (strcmp(drv, "msm_dpu") == 0 || strcmp(drv, "msm_mdp") == 0) return 1;
    if (strcmp(mod, "msm") == 0 && compat[0] != '\0') {
        if (strstr(compat, "dpu") || strstr(compat, "mdp") || strstr(compat, "mdss")) return 1;
    }
    return 0;
}

static int is_virtio_gpu_3d_capable(const char *phys_dir) {
    char path[PATH_MAX], fbuf[128];
    if (join_path(path, sizeof(path), phys_dir, "/features") &&
        read_file_str(path, fbuf, sizeof(fbuf))) {
        size_t len = strlen(fbuf);
        int has_virgl = (len >= 1 && fbuf[0] == '1');
        int has_ctx_init = (len >= 5 && fbuf[4] == '1');
        return has_virgl || has_ctx_init;
    }
    return 1;
}

static int should_include_drm(const char *phys_dir, const char *sub_name, const char *drv, const char *mod, int has_render) {
    if (is_excluded_drm_phys(phys_dir, sub_name)) return 0;
    if (is_excluded_drm_driver(drv) || is_excluded_drm_driver(mod)) return 0;
    if (strcmp(drv, "drm") == 0 && (strcmp(mod, "tegra_drm") == 0 || strcmp(mod, "tegra-drm") == 0)) return 0;
    if (strcmp(drv, "vc4") == 0 || strcmp(drv, "vc4-drm") == 0 || strcmp(mod, "vc4") == 0) {
        return has_render;
    }
    if (strcmp(drv, "virtio_gpu") == 0 || strcmp(mod, "virtio_gpu") == 0) {
        return has_render && is_virtio_gpu_3d_capable(phys_dir);
    }
    return has_render || is_known_gpu_drm_driver(drv) || is_known_gpu_drm_driver(mod);
}

static int detect_linux_amdgpu_is_apu(const char *phys_dir, int kernel_ge_6_7) {
    char path[PATH_MAX];
    char sbuf[64];

    /* 1. Optional forward-looking explicit kernel sysfs attribute (1 = APU, 0 = dGPU). */
    if (join_path(path, sizeof(path), phys_dir, "/apu") &&
        read_file_str(path, sbuf, sizeof(sbuf))) {
        if (strcmp(sbuf, "1") == 0) return 1;
        if (strcmp(sbuf, "0") == 0) return 0;
    }

    /* 2. board_info (Linux >= 6.7): unconditionally registered and hidden iff AMD_IS_APU.
     *    NEVER read its contents (unreferenced MMIO register read); stat() only. */
    if (path_exists_stat(phys_dir, "/board_info")) return 0;

    /* 3. uma/carveout (Linux >= 7.0): created only on AMD_IS_APU with ATCS UMA support. */
    if (path_exists_stat(phys_dir, "/uma/carveout")) return 1;

    /* 4. smartshift_apu_power and pcie_bw are never created on APUs; presence proves dGPU. */
    if (path_exists_stat(phys_dir, "/smartshift_apu_power") ||
        path_exists_stat(phys_dir, "/pcie_bw")) {
        return 0;
    }

    /* 5. Zero-wake hwmon check: amdgpu exposes in1_label ("vddnb") only on consumer APUs. */
    char hwmon_dir[PATH_MAX];
    if (join_path(hwmon_dir, sizeof(hwmon_dir), phys_dir, "/hwmon")) {
        DIR *d = opendir(hwmon_dir);
        if (d) {
            int found_vddnb = 0;
            struct dirent *ent;
            while ((ent = readdir(d)) != NULL) {
                if (strncmp(ent->d_name, "hwmon", 5) != 0) continue;
                char entry_dir[PATH_MAX], npath[PATH_MAX], lpath[PATH_MAX];
                if (!join_path3(entry_dir, sizeof(entry_dir), hwmon_dir, "/", ent->d_name)) continue;
                if (join_path(npath, sizeof(npath), entry_dir, "/name") &&
                    read_file_str(npath, sbuf, sizeof(sbuf)) &&
                    strcmp(sbuf, "amdgpu") == 0 &&
                    join_path(lpath, sizeof(lpath), entry_dir, "/in1_label") &&
                    read_file_str(lpath, sbuf, sizeof(sbuf)) &&
                    strcmp(sbuf, "vddnb") == 0) {
                    found_vddnb = 1;
                    break;
                }
            }
            closedir(d);
            if (found_vddnb) return 1;
        }
    }

    /* 6. On Linux >= 6.7, absence of board_info proves AMD_IS_APU (including MI300A / DPM=0). */
    if (kernel_ge_6_7) return 1;

    return -1;
}

static void enrich_linux_amdgpu(
    ErlNifEnv *env,
    const char *phys_dir,
    int is_suspended,
    int kernel_ge_6_7,
    ERL_NIF_TERM *dev,
    ERL_NIF_TERM *details
) {
    char path[PATH_MAX];
    char sbuf[256];
    uint64_t uv = 0;

    if (join_path(path, sizeof(path), phys_dir, "/mem_info_vram_total") &&
        read_file_u64_base(path, 10, &uv) && uv > 0) {
        map_put(env, dev, "vram_bytes", enif_make_uint64(env, uv));
        map_put_bin_key(env, details, "amdgpu.vram_total_bytes", enif_make_uint64(env, uv));
    }
    if (join_path(path, sizeof(path), phys_dir, "/mem_info_gtt_total") &&
        read_file_u64_base(path, 10, &uv) && uv > 0) {
        map_put_bin_key(env, details, "amdgpu.gtt_total_bytes", enif_make_uint64(env, uv));
    }
    if (join_path(path, sizeof(path), phys_dir, "/vbios_version") &&
        read_file_str(path, sbuf, sizeof(sbuf))) {
        map_put_bin_key(env, details, "amdgpu.vbios_version", make_bin(env, sbuf));
    }
    if (join_path(path, sizeof(path), phys_dir, "/product_name") &&
        read_file_str(path, sbuf, sizeof(sbuf))) {
        map_put(env, dev, "model", make_bin(env, sbuf));
    }
    int is_apu = detect_linux_amdgpu_is_apu(phys_dir, kernel_ge_6_7);
    if (is_apu == 1) {
        map_put_bin_key(env, details, "amdgpu.is_apu", enif_make_atom(env, "true"));
    } else if (is_apu == 0) {
        map_put_bin_key(env, details, "amdgpu.is_apu", enif_make_atom(env, "false"));
    }

    int64_t maj = -1, min = -1, rev = -1;
    if (join_path(path, sizeof(path), phys_dir, "/ip_discovery/die/0/GC/0/major") && read_file_i64(path, &maj) &&
        join_path(path, sizeof(path), phys_dir, "/ip_discovery/die/0/GC/0/minor") && read_file_i64(path, &min) &&
        join_path(path, sizeof(path), phys_dir, "/ip_discovery/die/0/GC/0/revision") && read_file_i64(path, &rev) &&
        maj >= 0 && min >= 0 && rev >= 0) {
        snprintf(sbuf, sizeof(sbuf), "%lld.%lld.%lld", (long long)maj, (long long)min, (long long)rev);
        map_put_bin_key(env, details, "amdgpu.gc_version", make_bin(env, sbuf));
    }

    if (!is_suspended && join_path(path, sizeof(path), phys_dir, "/pp_dpm_sclk")) {
        FILE *f = fopen(path, "r");
        if (f) {
            uint64_t min_mhz = 0, max_mhz = 0, cur_mhz = 0;
            char line[256];
            while (fgets(line, sizeof(line), f)) {
                int is_cur = (strchr(line, '*') != NULL);
                char *colon = strchr(line, ':');
                if (!colon) continue;
                char *p = colon + 1;
                while (*p) {
                    while (*p && (isspace((unsigned char)*p) || *p == '*')) p++;
                    if (!*p) break;
                    char *start = p;
                    while (*p && !isspace((unsigned char)*p) && *p != '*') p++;
                    size_t len = (size_t)(p - start);
                    if (len > 3 && strncasecmp(start + len - 3, "mhz", 3) == 0) {
                        char num[64];
                        size_t nlen = len - 3;
                        if (nlen > 0 && nlen < sizeof(num)) {
                            memcpy(num, start, nlen);
                            num[nlen] = '\0';
                            uint64_t mhz = 0;
                            if (parse_u64_str(num, 10, &mhz) && mhz > 0 && mhz <= UINT64_MAX / 1000ULL) {
                                if (min_mhz == 0 || mhz < min_mhz) min_mhz = mhz;
                                if (mhz > max_mhz) max_mhz = mhz;
                                if (is_cur) cur_mhz = mhz;
                                break;
                            }
                        }
                    }
                }
            }
            fclose(f);
            if (min_mhz > 0) map_put(env, dev, "min_freq_khz", enif_make_uint64(env, min_mhz * 1000ULL));
            if (max_mhz > 0) map_put(env, dev, "max_freq_khz", enif_make_uint64(env, max_mhz * 1000ULL));
            if (cur_mhz > 0) map_put(env, dev, "cur_freq_khz", enif_make_uint64(env, cur_mhz * 1000ULL));
        }
    }
}

static int find_i915_gt_dir(const char *card_dir, char *out, size_t cap) {
    char gt_root[PATH_MAX];
    if (!join_path(gt_root, sizeof(gt_root), card_dir, "/gt")) return 0;
    char gt0[PATH_MAX];
    struct stat st;
    if (join_path(gt0, sizeof(gt0), gt_root, "/gt0") && stat(gt0, &st) == 0 && S_ISDIR(st.st_mode)) {
        return copy_str_bounded(out, cap, gt0);
    }
    DIR *d = opendir(gt_root);
    if (!d) return 0;
    char best[64] = "";
    struct dirent *ent;
    while ((ent = readdir(d)) != NULL) {
        if (strncmp(ent->d_name, "gt", 2) != 0 || !all_digits_str(ent->d_name + 2)) continue;
        if (best[0] == '\0' || strcmp(ent->d_name, best) < 0) {
            copy_str_bounded(best, sizeof(best), ent->d_name);
        }
    }
    closedir(d);
    if (best[0] == '\0') return 0;
    return join_path3(out, cap, gt_root, "/", best);
}

static void enrich_linux_i915(
    ErlNifEnv *env,
    const char *phys_dir,
    const char *card_name,
    int is_suspended,
    ERL_NIF_TERM *dev,
    ERL_NIF_TERM *details
) {
    char card_dir[PATH_MAX], path[PATH_MAX];
    uint64_t uv = 0;

    if (has_hwmon_named(phys_dir, "i915")) {
        map_put_bin_key(env, details, "intel.is_discrete", enif_make_atom(env, "true"));
    }

    if (card_name && card_name[0] != '\0' &&
        join_path(card_dir, sizeof(card_dir), "/sys/class/drm/", card_name)) {
        /* lmem_total_bytes exists only on out-of-tree i915 backports, under cardN/. */
        if (join_path(path, sizeof(path), card_dir, "/lmem_total_bytes") &&
            read_file_u64_base(path, 10, &uv) && uv > 0) {
            map_put(env, dev, "vram_bytes", enif_make_uint64(env, uv));
            map_put_bin_key(env, details, "intel.is_discrete", enif_make_atom(env, "true"));
        }
        char gt_dir[PATH_MAX];
        if (find_i915_gt_dir(card_dir, gt_dir, sizeof(gt_dir))) {
            if (join_path(path, sizeof(path), gt_dir, "/rps_RPn_freq_mhz") &&
                read_file_u64_base(path, 10, &uv) && uv > 0 && uv <= UINT64_MAX / 1000ULL)
                map_put(env, dev, "min_freq_khz", enif_make_uint64(env, uv * 1000ULL));
            if (join_path(path, sizeof(path), gt_dir, "/rps_RP0_freq_mhz") &&
                read_file_u64_base(path, 10, &uv) && uv > 0 && uv <= UINT64_MAX / 1000ULL)
                map_put(env, dev, "max_freq_khz", enif_make_uint64(env, uv * 1000ULL));
            if (!is_suspended && join_path(path, sizeof(path), gt_dir, "/rps_act_freq_mhz") &&
                read_file_u64_base(path, 10, &uv) && uv > 0 && uv <= UINT64_MAX / 1000ULL)
                map_put(env, dev, "cur_freq_khz", enif_make_uint64(env, uv * 1000ULL));
        }
    }
}

static int find_xe_render_gt_dir(const char *phys_dir, char *out, size_t cap) {
    char tile_dir[PATH_MAX];
    if (!join_path(tile_dir, sizeof(tile_dir), phys_dir, "/tile0")) return 0;
    DIR *d = opendir(tile_dir);
    if (!d) return 0;

    char best_render[64] = "";
    char best_any[64] = "";
    struct dirent *ent;
    while ((ent = readdir(d)) != NULL) {
        if (strncmp(ent->d_name, "gt", 2) != 0 || !all_digits_str(ent->d_name + 2)) continue;
        char gt_dir[PATH_MAX], eng_dir[PATH_MAX];
        if (!join_path3(gt_dir, sizeof(gt_dir), tile_dir, "/", ent->d_name)) continue;
        if (best_any[0] == '\0' || strcmp(ent->d_name, best_any) < 0) {
            copy_str_bounded(best_any, sizeof(best_any), ent->d_name);
        }
        if (join_path(eng_dir, sizeof(eng_dir), gt_dir, "/engines")) {
            if (path_exists_stat(eng_dir, "/rcs") || path_exists_stat(eng_dir, "/ccs")) {
                if (best_render[0] == '\0' || strcmp(ent->d_name, best_render) < 0) {
                    copy_str_bounded(best_render, sizeof(best_render), ent->d_name);
                }
            }
        }
    }
    closedir(d);

    const char *chosen = best_render[0] != '\0' ? best_render : best_any;
    if (chosen[0] == '\0') return 0;
    return join_path3(out, cap, tile_dir, "/", chosen);
}

static void enrich_linux_xe(
    ErlNifEnv *env,
    const char *phys_dir,
    int is_suspended,
    ERL_NIF_TERM *dev,
    ERL_NIF_TERM *details
) {
    char gt_dir[PATH_MAX], freq_dir[PATH_MAX], path[PATH_MAX];
    uint64_t uv = 0;

    if (has_hwmon_named(phys_dir, "xe") ||
        path_exists_stat(phys_dir, "/survivability_mode") ||
        path_exists_stat(phys_dir, "/vram_d3cold_threshold")) {
        map_put_bin_key(env, details, "intel.is_discrete", enif_make_atom(env, "true"));
    }

    if (find_xe_render_gt_dir(phys_dir, gt_dir, sizeof(gt_dir)) &&
        join_path(freq_dir, sizeof(freq_dir), gt_dir, "/freq0")) {
        /* rpn_freq is cached and zero-wake across all kernels; rp0_freq wakes on 6.10-6.18. */
        if (join_path(path, sizeof(path), freq_dir, "/rpn_freq") &&
            read_file_u64_base(path, 10, &uv) && uv > 0 && uv <= UINT64_MAX / 1000ULL)
            map_put(env, dev, "min_freq_khz", enif_make_uint64(env, uv * 1000ULL));
        if (!is_suspended && join_path(path, sizeof(path), freq_dir, "/rp0_freq") &&
            read_file_u64_base(path, 10, &uv) && uv > 0 && uv <= UINT64_MAX / 1000ULL)
            map_put(env, dev, "max_freq_khz", enif_make_uint64(env, uv * 1000ULL));
        if (!is_suspended && join_path(path, sizeof(path), freq_dir, "/act_freq") &&
            read_file_u64_base(path, 10, &uv) && uv > 0 && uv <= UINT64_MAX / 1000ULL)
            map_put(env, dev, "cur_freq_khz", enif_make_uint64(env, uv * 1000ULL));
    }
}

static void maybe_promote_aux_to_pci(char *phys_dir, size_t cap) {
    char sub_link[PATH_MAX], sub_name[64] = "";
    if (!join_path(sub_link, sizeof(sub_link), phys_dir, "/subsystem")) return;
    if (!read_link_basename(sub_link, sub_name, sizeof(sub_name))) return;
    if (strcmp(sub_name, "auxiliary") != 0) return;

    char parent[PATH_MAX];
    if (!copy_str_bounded(parent, sizeof(parent), phys_dir)) return;
    char *slash = strrchr(parent, '/');
    if (!slash || slash == parent) return;
    *slash = '\0';

    char psub_link[PATH_MAX], psub_name[64] = "";
    if (join_path(psub_link, sizeof(psub_link), parent, "/subsystem") &&
        read_link_basename(psub_link, psub_name, sizeof(psub_name)) &&
        strcmp(psub_name, "pci") == 0) {
        copy_str_bounded(phys_dir, cap, parent);
    }
}

typedef struct {
    char phys_dir[PATH_MAX];
    char card_name[64];
    char render_name[64];
} DrmGroup;

static void probe_linux_drm(
    ErlNifEnv *env,
    int kernel_ge_6_7,
    ERL_NIF_TERM *devices_list,
    ERL_NIF_TERM *warnings_list,
    int *complete,
    char *msm_render_out,
    size_t msm_render_cap
) {
    DIR *d = open_sysfs_dir("/sys/class/drm", "drm", env, warnings_list, complete);
    if (!d) return;

    DrmGroup *groups = NULL;
    size_t count = 0;
    size_t cap = 0;

    struct dirent *ent;
    while ((ent = readdir(d)) != NULL) {
        const char *name = ent->d_name;
        if (name[0] == '.' || strchr(name, '-') != NULL) continue;
        int is_render = 0;
        int is_card = 0;
        if (strncmp(name, "renderD", 7) == 0 && all_digits_str(name + 7)) {
            is_render = 1;
        } else if (strncmp(name, "card", 4) == 0 && all_digits_str(name + 4)) {
            is_card = 1;
        } else {
            continue;
        }

        char cdir[PATH_MAX], dlink[PATH_MAX], phys_dir[PATH_MAX];
        if (!join_path(cdir, sizeof(cdir), "/sys/class/drm/", name)) continue;
        if (!join_path(dlink, sizeof(dlink), cdir, "/device")) continue;
        if (!resolve_sysfs_realpath_buf(dlink, phys_dir, sizeof(phys_dir))) {
            if (!resolve_sysfs_realpath_buf(cdir, phys_dir, sizeof(phys_dir))) {
                *warnings_list = enif_make_list_cell(env, make_bin(env, "vanished_sysfs_device:drm"), *warnings_list);
                continue;
            }
        }
        maybe_promote_aux_to_pci(phys_dir, sizeof(phys_dir));

        size_t idx = count;
        for (size_t i = 0; i < count; i++) {
            if (strcmp(groups[i].phys_dir, phys_dir) == 0) {
                idx = i;
                break;
            }
        }
        if (idx == count) {
            if (count == cap) {
                size_t new_cap = cap ? cap * 2 : 8;
                DrmGroup *next = (DrmGroup *)enif_alloc(new_cap * sizeof(DrmGroup));
                if (!next) continue;
                if (groups) {
                    memcpy(next, groups, count * sizeof(DrmGroup));
                    enif_free(groups);
                }
                groups = next;
                cap = new_cap;
            }
            memset(&groups[idx], 0, sizeof(DrmGroup));
            copy_str_bounded(groups[idx].phys_dir, sizeof(groups[idx].phys_dir), phys_dir);
            count++;
        }

        if (is_render) {
            if (groups[idx].render_name[0] == '\0' || strcmp(name, groups[idx].render_name) < 0) {
                copy_str_bounded(groups[idx].render_name, sizeof(groups[idx].render_name), name);
            }
        } else if (is_card) {
            if (groups[idx].card_name[0] == '\0' || strcmp(name, groups[idx].card_name) < 0) {
                copy_str_bounded(groups[idx].card_name, sizeof(groups[idx].card_name), name);
            }
        }
    }
    closedir(d);

    for (size_t i = 0; i < count; i++) {
        const char *phys_dir = groups[i].phys_dir;
        const char *card_name = groups[i].card_name;
        const char *render_name = groups[i].render_name;

        char drv[128] = "";
        char mod[128] = "";
        char compat[128] = "";
        char sub_link[PATH_MAX], sub_name[64] = "";
        read_driver_and_version(env, phys_dir, NULL, drv, sizeof(drv), 0);
        read_module_name(phys_dir, mod, sizeof(mod));
        read_dt_compatible(phys_dir, compat, sizeof(compat));
        if (join_path(sub_link, sizeof(sub_link), phys_dir, "/subsystem")) {
            (void)read_link_basename(sub_link, sub_name, sizeof(sub_name));
        }

        if (is_msm_display_controller(drv, mod, compat)) {
            if (msm_render_out) {
                const char *chosen = render_name[0] != '\0' ? render_name : card_name;
                if (chosen[0] != '\0') {
                    int chosen_is_render = (strncmp(chosen, "renderD", 7) == 0);
                    int prev_is_render = (strncmp(msm_render_out, "renderD", 7) == 0);
                    if (msm_render_out[0] == '\0' ||
                        (chosen_is_render && !prev_is_render) ||
                        (chosen_is_render == prev_is_render && strcmp(chosen, msm_render_out) < 0)) {
                        copy_str_bounded(msm_render_out, msm_render_cap, chosen);
                    }
                }
            }
            continue;
        }
        if (!should_include_drm(phys_dir, sub_name, drv, mod, render_name[0] != '\0')) {
            continue;
        }

        ERL_NIF_TERM dev = enif_make_new_map(env);
        ERL_NIF_TERM details = enif_make_new_map(env);
        ERL_NIF_TERM iommu = enif_make_list(env, 0);

        const char *primary_name = render_name[0] != '\0' ? render_name : card_name;
        map_put(env, &dev, "id", make_bin(env, phys_dir));
        map_put(env, &dev, "name", make_bin(env, primary_name));
        map_put(env, &dev, "phase", enif_make_uint(env, 1));
        map_put(env, &dev, "priority", enif_make_uint(env, 20));
        map_put(env, &dev, "state", enif_make_atom(env, "ready"));
        map_put_bin_key(env, &details, "linux.subsystem", make_bin(env, "drm"));

        char dev_node[128];
        if (render_name[0] != '\0' && join_path(dev_node, sizeof(dev_node), "/dev/dri/", render_name)) {
            map_put_bin_key(env, &details, "drm.render_node", make_bin(env, dev_node));
        }
        if (card_name[0] != '\0' && join_path(dev_node, sizeof(dev_node), "/dev/dri/", card_name)) {
            map_put_bin_key(env, &details, "drm.card_node", make_bin(env, dev_node));
        }
        if (join_path(dev_node, sizeof(dev_node), "/dev/dri/", primary_name)) {
            attach_device_node_access(env, dev_node, &dev, warnings_list);
        }

        char path[PATH_MAX], sbuf[256], rt_buf[64];
        RuntimeStatusKind rt_kind = read_runtime_status(phys_dir, rt_buf, sizeof(rt_buf));
        attach_runtime_status_detail(env, rt_kind, rt_buf, &details);
        int rt_safe = runtime_status_allows_wake_reads(rt_kind);
        int is_suspended = !rt_safe;

        int is_pci = 0;
        const char *bus_atom = "unknown";
        if (strcmp(sub_name, "pci") == 0) {
            is_pci = 1;
            bus_atom = "pci";
            attach_pci_info(env, phys_dir, rt_safe, &dev);
        } else if (strcmp(sub_name, "platform") == 0) {
            bus_atom = "soc";
        }
        if (!is_pci && (strcmp(drv, "virtio_gpu") == 0 || strcmp(mod, "virtio_gpu") == 0)) {
            bus_atom = "virtual";
        }
        map_put(env, &dev, "bus", enif_make_atom(env, bus_atom));
        attach_numa_node(env, phys_dir, &dev);

        if (drv[0] != '\0') {
            read_driver_and_version(env, phys_dir, &dev, NULL, 0, 1);
        } else if (mod[0] != '\0') {
            map_put(env, &dev, "driver", make_bin(env, mod));
        }
        read_iommu_group_into_list(env, phys_dir, &iommu);

        if (compat[0] != '\0') {
            map_put_bin_key(env, &details, "dt.compatible", make_bin(env, compat));
        }
        if (join_path(path, sizeof(path), phys_dir, "/firmware_node/hid") &&
            read_file_str(path, sbuf, sizeof(sbuf))) {
            map_put_bin_key(env, &details, "acpi.hid", make_bin(env, sbuf));
        }
        if (join_path(path, sizeof(path), phys_dir, "/modalias") &&
            read_file_str(path, sbuf, sizeof(sbuf))) {
            map_put_bin_key(env, &details, "linux.modalias", make_bin(env, sbuf));
        }

        if (strcmp(drv, "amdgpu") == 0) {
            enrich_linux_amdgpu(env, phys_dir, is_suspended, kernel_ge_6_7, &dev, &details);
        } else if (strcmp(drv, "i915") == 0) {
            enrich_linux_i915(env, phys_dir, card_name, is_suspended, &dev, &details);
        } else if (strcmp(drv, "xe") == 0) {
            enrich_linux_xe(env, phys_dir, is_suspended, &dev, &details);
        } else {
            read_devfreq_info(env, phys_dir, rt_safe, &dev);
            if (is_pci && (strcmp(drv, "nvidia") == 0 || strcmp(drv, "nouveau") == 0 ||
                           strcmp(drv, "NovaCore") == 0 || strcmp(drv, "nova-core") == 0) &&
                has_nonempty_devfreq_dir(phys_dir)) {
                map_put_bin_key(env, &details, "nvidia.has_devfreq", enif_make_atom(env, "true"));
            }
        }

        map_put(env, &dev, "iommu_groups", iommu);
        map_put(env, &dev, "details", details);
        *devices_list = enif_make_list_cell(env, dev, *devices_list);
    }

    if (groups) enif_free(groups);
}

/* ---------------- Probe 2: AMD KFD Topology ---------------- */

static uint64_t sum_kfd_fb_vram(const char *mem_banks_dir) {
    DIR *d = opendir(mem_banks_dir);
    if (!d) return 0;
    uint64_t total = 0;
    struct dirent *ent;
    while ((ent = readdir(d)) != NULL) {
        if (!all_digits_str(ent->d_name)) continue;
        char ppath[PATH_MAX];
        if (!join_path3(ppath, sizeof(ppath), mem_banks_dir, "/", ent->d_name)) continue;
        char fpath[PATH_MAX];
        if (!join_path(fpath, sizeof(fpath), ppath, "/properties")) continue;
        FILE *f = fopen(fpath, "rb");
        if (!f) continue;
        int has_heap_type = 0;
        uint64_t heap_type = 0;
        uint64_t size_bytes = 0;
        char line[MAX_PROC_LINE_BYTES + 1];
        size_t line_len = 0;
        int truncated = 0, has_nul = 0;
        int line_rc;
        while ((line_rc = read_line_bounded(f, line, sizeof(line), &line_len, &truncated, &has_nul)) > 0) {
            if (truncated || has_nul || line_len == 0) continue;
            char key[MAX_KFD_KEY_BYTES + 1];
            uint64_t val = 0;
            if (parse_kfd_kv_u64_line(line, key, sizeof(key), &val)) {
                if (strcmp(key, "heap_type") == 0) {
                    heap_type = val;
                    has_heap_type = 1;
                } else if (strcmp(key, "size_in_bytes") == 0) {
                    size_bytes = val;
                }
            }
        }
        int io_err = (line_rc < 0) || ferror(f);
        fclose(f);
        if (io_err) continue;
        if (has_heap_type && (heap_type == 1 || heap_type == 2) && size_bytes > 0) {
            if (size_bytes > UINT64_MAX - total) {
                total = UINT64_MAX;
            } else {
                total += size_bytes;
            }
        }
    }
    closedir(d);
    return total;
}

static void probe_linux_kfd(
    ErlNifEnv *env,
    ERL_NIF_TERM *devices_list,
    ERL_NIF_TERM *warnings_list,
    int *complete
) {
    const char *nodes_dir = "/sys/class/kfd/kfd/topology/nodes";
    DIR *d = open_sysfs_dir(nodes_dir, "kfd", env, warnings_list, complete);
    if (!d) return;

    struct stat st;
    int has_kfd_dev = (lstat("/dev/kfd", &st) == 0);
    int kfd_rw = has_kfd_dev ? (access("/dev/kfd", R_OK | W_OK) == 0) : 0;

    struct dirent *ent;
    while ((ent = readdir(d)) != NULL) {
        if (!all_digits_str(ent->d_name)) continue;
        char ndir[PATH_MAX], ppath[PATH_MAX];
        if (!join_path3(ndir, sizeof(ndir), nodes_dir, "/", ent->d_name)) continue;
        if (!join_path(ppath, sizeof(ppath), ndir, "/properties")) continue;

        FILE *f = fopen(ppath, "rb");
        if (!f) continue;
        uint64_t simd = 0, simd_per_cu = 0, gfx_ver = 0, max_clk = 0;
        uint64_t cpu_cores = 0, wave_size = 0, lds_kb = 0;
        uint64_t render_minor = 0, domain = 0, loc_id = 0;
        char line[MAX_PROC_LINE_BYTES + 1];
        size_t line_len = 0;
        int truncated = 0, has_nul = 0;
        int line_rc;
        while ((line_rc = read_line_bounded(f, line, sizeof(line), &line_len, &truncated, &has_nul)) > 0) {
            if (truncated || has_nul || line_len == 0) continue;
            char key[MAX_KFD_KEY_BYTES + 1];
            uint64_t val = 0;
            if (parse_kfd_kv_u64_line(line, key, sizeof(key), &val)) {
                if (strcmp(key, "simd_count") == 0) simd = val;
                else if (strcmp(key, "simd_per_cu") == 0) simd_per_cu = val;
                else if (strcmp(key, "gfx_target_version") == 0) gfx_ver = val;
                else if (strcmp(key, "max_engine_clk_fcompute") == 0) max_clk = val;
                else if (strcmp(key, "cpu_cores_count") == 0) cpu_cores = val;
                else if (strcmp(key, "wave_front_size") == 0) wave_size = val;
                else if (strcmp(key, "lds_size_in_kb") == 0) lds_kb = val;
                else if (strcmp(key, "drm_render_minor") == 0) render_minor = val;
                else if (strcmp(key, "domain") == 0) domain = val;
                else if (strcmp(key, "location_id") == 0) loc_id = val;
            }
        }
        int io_err = (line_rc < 0) || ferror(f);
        fclose(f);
        if (io_err) continue;
        if (simd == 0 && gfx_ver == 0) continue;

        char phys_id[PATH_MAX] = "";
        if (render_minor > 0) {
            char rdir[128];
            snprintf(rdir, sizeof(rdir), "/sys/class/drm/renderD%llu/device", (unsigned long long)render_minor);
            (void)resolve_sysfs_realpath_buf(rdir, phys_id, sizeof(phys_id));
        }
        if (phys_id[0] == '\0' && loc_id > 0 && domain <= 0xffffffffULL) {
            char pdir[128];
            unsigned int bus = (unsigned int)((loc_id >> 8) & 0xffu);
            unsigned int devno = (unsigned int)((loc_id >> 3) & 0x1fu);
            unsigned int fn = (unsigned int)(loc_id & 0x7u);
            snprintf(pdir, sizeof(pdir), "/sys/bus/pci/devices/%04x:%02x:%02x.%x",
                     (unsigned int)domain, bus, devno, fn);
            (void)resolve_sysfs_realpath_buf(pdir, phys_id, sizeof(phys_id));
        }
        if (phys_id[0] == '\0') {
            if (!join_path(phys_id, sizeof(phys_id), "kfd:", ent->d_name)) continue;
        }

        ERL_NIF_TERM dev = enif_make_new_map(env);
        ERL_NIF_TERM details = enif_make_new_map(env);
        char name_buf[300];
        if (!join_path(name_buf, sizeof(name_buf), "kfd", ent->d_name)) continue;

        map_put(env, &dev, "id", make_bin(env, phys_id));
        map_put(env, &dev, "name", make_bin(env, name_buf));
        map_put(env, &dev, "vendor", make_bin(env, "AMD"));
        map_put(env, &dev, "family", make_bin(env, "amdgpu"));
        map_put(env, &dev, "bus", enif_make_atom(env, "pci"));
        map_put(env, &dev, "driver", make_bin(env, "amdgpu"));
        map_put(env, &dev, "phase", enif_make_uint(env, 1));
        map_put(env, &dev, "priority", enif_make_uint(env, 30));
        map_put(env, &dev, "state", enif_make_atom(env, "ready"));

        if (gfx_ver >= 10000ULL) {
            uint64_t maj = gfx_ver / 10000ULL;
            uint64_t min = (gfx_ver / 100ULL) % 100ULL;
            uint64_t step = gfx_ver % 100ULL;
            if (step <= 15ULL) {
                char arch_buf[32];
                snprintf(arch_buf, sizeof(arch_buf), "gfx%llu%llu%llx",
                         (unsigned long long)maj, (unsigned long long)min, (unsigned long long)step);
                map_put(env, &dev, "architecture", make_bin(env, arch_buf));
            }
        }
        if (simd > 0 && simd_per_cu > 0 && (simd % simd_per_cu) == 0) {
            map_put(env, &dev, "compute_units", enif_make_uint64(env, simd / simd_per_cu));
        }
        if (max_clk > 0 && max_clk <= UINT64_MAX / 1000ULL) {
            map_put(env, &dev, "max_freq_khz", enif_make_uint64(env, max_clk * 1000ULL));
        }
        char mb_dir[PATH_MAX];
        if (join_path(mb_dir, sizeof(mb_dir), ndir, "/mem_banks")) {
            uint64_t fb_vram = sum_kfd_fb_vram(mb_dir);
            if (fb_vram > 0) {
                map_put_bin_key(env, &details, "kfd.local_mem_bytes", enif_make_uint64(env, fb_vram));
                if (cpu_cores == 0) {
                    map_put(env, &dev, "vram_bytes", enif_make_uint64(env, fb_vram));
                }
            }
        }

        uint64_t kfd_node_id = 0;
        if (parse_u64_str(ent->d_name, 10, &kfd_node_id)) {
            map_put_bin_key(env, &details, "kfd.node", enif_make_uint64(env, kfd_node_id));
        }
        if (has_kfd_dev) map_put_bin_key(env, &details, "kfd.accessible", enif_make_atom(env, kfd_rw ? "true" : "false"));
        if (simd > 0) map_put_bin_key(env, &details, "kfd.simd_count", enif_make_uint64(env, simd));
        if (wave_size > 0) map_put_bin_key(env, &details, "kfd.wave_front_size", enif_make_uint64(env, wave_size));
        if (lds_kb > 0) map_put_bin_key(env, &details, "kfd.lds_size_kb", enif_make_uint64(env, lds_kb));
        if (cpu_cores > 0) map_put_bin_key(env, &details, "kfd.cpu_cores_count", enif_make_uint64(env, cpu_cores));

        map_put(env, &dev, "details", details);
        *devices_list = enif_make_list_cell(env, dev, *devices_list);
    }
    closedir(d);
}

/* ---------------- Probe 3: Arm mali_kbase, Qualcomm adreno/kgsl, NVIDIA nvgpu ---------------- */

static void probe_linux_mali_kbase(
    ErlNifEnv *env,
    ERL_NIF_TERM *devices_list,
    ERL_NIF_TERM *warnings_list,
    int *complete
) {
    DIR *d = open_sysfs_dir("/sys/class/misc", "misc_mali", env, warnings_list, complete);
    if (!d) return;

    struct dirent *ent;
    while ((ent = readdir(d)) != NULL) {
        if (strncmp(ent->d_name, "mali", 4) != 0 || !all_digits_str(ent->d_name + 4)) continue;
        char cdir[PATH_MAX], dlink[PATH_MAX], phys_dir[PATH_MAX];
        if (!join_path(cdir, sizeof(cdir), "/sys/class/misc/", ent->d_name)) continue;
        if (!join_path(dlink, sizeof(dlink), cdir, "/device")) continue;
        if (!resolve_sysfs_realpath_buf(dlink, phys_dir, sizeof(phys_dir))) {
            if (!resolve_sysfs_realpath_buf(cdir, phys_dir, sizeof(phys_dir))) continue;
        }

        ERL_NIF_TERM dev = enif_make_new_map(env);
        ERL_NIF_TERM details = enif_make_new_map(env);
        ERL_NIF_TERM iommu = enif_make_list(env, 0);

        map_put(env, &dev, "id", make_bin(env, phys_dir));
        map_put(env, &dev, "name", make_bin(env, ent->d_name));
        map_put(env, &dev, "vendor", make_bin(env, "Arm"));
        map_put(env, &dev, "family", make_bin(env, "mali"));
        map_put(env, &dev, "kind", enif_make_atom(env, "integrated"));
        map_put(env, &dev, "bus", enif_make_atom(env, "soc"));
        map_put(env, &dev, "memory_model", enif_make_atom(env, "unified"));
        map_put(env, &dev, "phase", enif_make_uint(env, 1));
        map_put(env, &dev, "priority", enif_make_uint(env, 20));
        map_put(env, &dev, "state", enif_make_atom(env, "ready"));
        map_put_bin_key(env, &details, "linux.subsystem", make_bin(env, "misc"));

        char dev_node[128];
        if (join_path(dev_node, sizeof(dev_node), "/dev/", ent->d_name)) {
            attach_device_node_access(env, dev_node, &dev, warnings_list);
        }
        read_driver_and_version(env, phys_dir, &dev, NULL, 0, 1);
        char rt_buf[64];
        RuntimeStatusKind rt_kind = read_runtime_status(phys_dir, rt_buf, sizeof(rt_buf));
        attach_runtime_status_detail(env, rt_kind, rt_buf, &details);
        read_devfreq_info(env, phys_dir, runtime_status_allows_wake_reads(rt_kind), &dev);
        read_iommu_group_into_list(env, phys_dir, &iommu);
        attach_numa_node(env, phys_dir, &dev);

        char path[PATH_MAX], sbuf[256];
        if (join_path(path, sizeof(path), phys_dir, "/gpuinfo") && read_file_str(path, sbuf, sizeof(sbuf))) {
            map_put_bin_key(env, &details, "mali.gpuinfo", make_bin(env, sbuf));
            char copy[256] = "";
            if (copy_str_bounded(copy, sizeof(copy), sbuf)) {
                char *save = NULL;
                char *tok = strtok_r(copy, " \t\r\n", &save);
                if (tok && tok[0] != '\0') map_put(env, &dev, "model", make_bin(env, tok));
                char *prev = tok;
                while ((tok = strtok_r(NULL, " \t\r\n", &save)) != NULL) {
                    if ((strcmp(tok, "cores") == 0 || strcmp(tok, "core") == 0) && prev) {
                        uint64_t c = 0;
                        if (parse_u64_str(prev, 10, &c) && c > 0) {
                            map_put(env, &dev, "compute_units", enif_make_uint64(env, c));
                        }
                        break;
                    }
                    prev = tok;
                }
            }
        }
        if (join_path(path, sizeof(path), phys_dir, "/firmware_node/hid") && read_file_str(path, sbuf, sizeof(sbuf)))
            map_put_bin_key(env, &details, "acpi.hid", make_bin(env, sbuf));
        if (read_dt_compatible(phys_dir, sbuf, sizeof(sbuf)))
            map_put_bin_key(env, &details, "dt.compatible", make_bin(env, sbuf));
        if (join_path(path, sizeof(path), phys_dir, "/modalias") && read_file_str(path, sbuf, sizeof(sbuf)))
            map_put_bin_key(env, &details, "linux.modalias", make_bin(env, sbuf));

        map_put(env, &dev, "iommu_groups", iommu);
        map_put(env, &dev, "details", details);
        *devices_list = enif_make_list_cell(env, dev, *devices_list);
    }
    closedir(d);
}

static void attach_kgsl_max_gpuclk_fallback(
    ErlNifEnv *env,
    const char *cdir,
    int rt_safe,
    ERL_NIF_TERM *dev
) {
    if (!rt_safe) return;
    char path[PATH_MAX];
    uint64_t uv = 0;
    ERL_NIF_TERM dummy;
    if (!enif_get_map_value(env, *dev, enif_make_atom(env, "max_freq_khz"), &dummy) &&
        join_path(path, sizeof(path), cdir, "/max_gpuclk") &&
        read_file_u64_base(path, 10, &uv) && uv >= 1000000ULL) {
        map_put(env, dev, "max_freq_khz", enif_make_uint64(env, uv / 1000ULL));
    }
}

static void probe_linux_adreno_and_kgsl(
    ErlNifEnv *env,
    const char *msm_render_name,
    ERL_NIF_TERM *devices_list,
    ERL_NIF_TERM *warnings_list,
    int *complete
) {
    const char *adreno_dir = "/sys/bus/platform/drivers/adreno";
    DIR *d = open_sysfs_dir(adreno_dir, "adreno", env, warnings_list, complete);
    if (d) {
        struct dirent *ent;
        while ((ent = readdir(d)) != NULL) {
            if (ent->d_name[0] == '.' || strcmp(ent->d_name, "module") == 0) continue;
            char epath[PATH_MAX], phys_dir[PATH_MAX];
            if (!join_path3(epath, sizeof(epath), adreno_dir, "/", ent->d_name)) continue;
            if (!is_sysfs_device_symlink(epath)) continue;
            if (!resolve_sysfs_realpath_buf(epath, phys_dir, sizeof(phys_dir))) continue;

            ERL_NIF_TERM dev = enif_make_new_map(env);
            ERL_NIF_TERM details = enif_make_new_map(env);
            ERL_NIF_TERM iommu = enif_make_list(env, 0);

            const char *name = (msm_render_name && msm_render_name[0] != '\0') ? msm_render_name : ent->d_name;
            map_put(env, &dev, "id", make_bin(env, phys_dir));
            map_put(env, &dev, "name", make_bin(env, name));
            map_put(env, &dev, "vendor", make_bin(env, "Qualcomm"));
            map_put(env, &dev, "family", make_bin(env, "adreno"));
            map_put(env, &dev, "kind", enif_make_atom(env, "integrated"));
            map_put(env, &dev, "bus", enif_make_atom(env, "soc"));
            map_put(env, &dev, "memory_model", enif_make_atom(env, "unified"));
            map_put(env, &dev, "phase", enif_make_uint(env, 1));
            map_put(env, &dev, "priority", enif_make_uint(env, 20));
            map_put(env, &dev, "state", enif_make_atom(env, "ready"));
            map_put_bin_key(env, &details, "linux.subsystem", make_bin(env, "platform"));

            if (msm_render_name && msm_render_name[0] != '\0') {
                char dnode[128];
                if (join_path(dnode, sizeof(dnode), "/dev/dri/", msm_render_name)) {
                    attach_device_node_access(env, dnode, &dev, warnings_list);
                    const char *k = strncmp(msm_render_name, "renderD", 7) == 0 ? "drm.render_node" : "drm.card_node";
                    map_put_bin_key(env, &details, k, make_bin(env, dnode));
                }
            }
            read_driver_and_version(env, phys_dir, &dev, NULL, 0, 1);
            char rt_buf[64];
            RuntimeStatusKind rt_kind = read_runtime_status(phys_dir, rt_buf, sizeof(rt_buf));
            attach_runtime_status_detail(env, rt_kind, rt_buf, &details);
            read_devfreq_info(env, phys_dir, runtime_status_allows_wake_reads(rt_kind), &dev);
            read_iommu_group_into_list(env, phys_dir, &iommu);
            attach_numa_node(env, phys_dir, &dev);

            char path[PATH_MAX], sbuf[256];
            if (read_dt_compatible(phys_dir, sbuf, sizeof(sbuf)))
                map_put_bin_key(env, &details, "dt.compatible", make_bin(env, sbuf));
            if (join_path(path, sizeof(path), phys_dir, "/modalias") && read_file_str(path, sbuf, sizeof(sbuf)))
                map_put_bin_key(env, &details, "linux.modalias", make_bin(env, sbuf));

            map_put(env, &dev, "iommu_groups", iommu);
            map_put(env, &dev, "details", details);
            *devices_list = enif_make_list_cell(env, dev, *devices_list);
        }
        closedir(d);
    }

    DIR *kd = open_sysfs_dir("/sys/class/kgsl", "kgsl", env, warnings_list, complete);
    if (!kd) return;
    struct dirent *kent;
    while ((kent = readdir(kd)) != NULL) {
        if (strncmp(kent->d_name, "kgsl-3d", 7) != 0) continue;
        char cdir[PATH_MAX], dlink[PATH_MAX], phys_dir[PATH_MAX];
        if (!join_path(cdir, sizeof(cdir), "/sys/class/kgsl/", kent->d_name)) continue;
        if (!join_path(dlink, sizeof(dlink), cdir, "/device")) continue;
        if (!resolve_sysfs_realpath_buf(dlink, phys_dir, sizeof(phys_dir))) {
            if (!resolve_sysfs_realpath_buf(cdir, phys_dir, sizeof(phys_dir))) continue;
        }

        ERL_NIF_TERM dev = enif_make_new_map(env);
        ERL_NIF_TERM details = enif_make_new_map(env);
        ERL_NIF_TERM iommu = enif_make_list(env, 0);

        map_put(env, &dev, "id", make_bin(env, phys_dir));
        map_put(env, &dev, "name", make_bin(env, kent->d_name));
        map_put(env, &dev, "vendor", make_bin(env, "Qualcomm"));
        map_put(env, &dev, "family", make_bin(env, "adreno"));
        map_put(env, &dev, "kind", enif_make_atom(env, "integrated"));
        map_put(env, &dev, "bus", enif_make_atom(env, "soc"));
        map_put(env, &dev, "memory_model", enif_make_atom(env, "unified"));
        map_put(env, &dev, "phase", enif_make_uint(env, 1));
        map_put(env, &dev, "priority", enif_make_uint(env, 20));
        map_put(env, &dev, "state", enif_make_atom(env, "ready"));
        map_put_bin_key(env, &details, "linux.subsystem", make_bin(env, "kgsl"));

        char dev_node[128];
        if (join_path(dev_node, sizeof(dev_node), "/dev/", kent->d_name)) {
            attach_device_node_access(env, dev_node, &dev, warnings_list);
        }
        char drv[128] = "";
        read_driver_and_version(env, phys_dir, &dev, drv, sizeof(drv), 1);
        if (drv[0] == '\0') map_put(env, &dev, "driver", make_bin(env, "kgsl"));
        char rt_buf[64];
        RuntimeStatusKind rt_kind = read_runtime_status(phys_dir, rt_buf, sizeof(rt_buf));
        attach_runtime_status_detail(env, rt_kind, rt_buf, &details);
        int rt_safe = runtime_status_allows_wake_reads(rt_kind);
        read_devfreq_info(env, phys_dir, rt_safe, &dev);
        read_iommu_group_into_list(env, phys_dir, &iommu);
        attach_numa_node(env, phys_dir, &dev);

        attach_kgsl_max_gpuclk_fallback(env, cdir, rt_safe, &dev);
        char path[PATH_MAX], sbuf[128];
        if (join_path(path, sizeof(path), cdir, "/gpu_model") && read_file_str(path, sbuf, sizeof(sbuf)))
            map_put(env, &dev, "model", make_bin(env, sbuf));
        if (read_dt_compatible(phys_dir, sbuf, sizeof(sbuf)))
            map_put_bin_key(env, &details, "dt.compatible", make_bin(env, sbuf));

        map_put(env, &dev, "iommu_groups", iommu);
        map_put(env, &dev, "details", details);
        *devices_list = enif_make_list_cell(env, dev, *devices_list);
    }
    closedir(kd);
}

static void probe_linux_nvgpu(
    ErlNifEnv *env,
    ERL_NIF_TERM *devices_list,
    ERL_NIF_TERM *warnings_list,
    int *complete
) {
    /* L4T Jetson platform driver is registered as gk20a (module nvgpu). */
    const char *dir = "/sys/bus/platform/drivers/gk20a";
    DIR *d = open_sysfs_dir(dir, "gk20a", env, warnings_list, complete);
    if (!d) return;

    struct dirent *ent;
    while ((ent = readdir(d)) != NULL) {
        if (ent->d_name[0] == '.' || strcmp(ent->d_name, "module") == 0) continue;
        char epath[PATH_MAX], phys_dir[PATH_MAX];
        if (!join_path3(epath, sizeof(epath), dir, "/", ent->d_name)) continue;
        if (!is_sysfs_device_symlink(epath)) continue;
        if (!resolve_sysfs_realpath_buf(epath, phys_dir, sizeof(phys_dir))) continue;

        ERL_NIF_TERM dev = enif_make_new_map(env);
        ERL_NIF_TERM details = enif_make_new_map(env);
        ERL_NIF_TERM iommu = enif_make_list(env, 0);

        map_put(env, &dev, "id", make_bin(env, phys_dir));
        map_put(env, &dev, "name", make_bin(env, "nvhost-gpu"));
        map_put(env, &dev, "vendor", make_bin(env, "NVIDIA"));
        map_put(env, &dev, "family", make_bin(env, "nvidia"));
        map_put(env, &dev, "kind", enif_make_atom(env, "integrated"));
        map_put(env, &dev, "bus", enif_make_atom(env, "soc"));
        map_put(env, &dev, "memory_model", enif_make_atom(env, "unified"));
        map_put(env, &dev, "phase", enif_make_uint(env, 1));
        map_put(env, &dev, "priority", enif_make_uint(env, 20));
        map_put(env, &dev, "state", enif_make_atom(env, "ready"));
        map_put_bin_key(env, &details, "linux.subsystem", make_bin(env, "platform"));

        struct stat st;
        if (lstat("/dev/nvhost-gpu", &st) == 0) {
            attach_device_node_access(env, "/dev/nvhost-gpu", &dev, warnings_list);
        } else if (lstat("/dev/nvgpu/igpu0/ctrl", &st) == 0) {
            attach_device_node_access(env, "/dev/nvgpu/igpu0/ctrl", &dev, warnings_list);
        } else {
            attach_device_node_access(env, "/dev/nvhost-gpu", &dev, warnings_list);
        }

        char drv[128] = "";
        read_driver_and_version(env, phys_dir, &dev, drv, sizeof(drv), 1);
        if (drv[0] == '\0') map_put(env, &dev, "driver", make_bin(env, "gk20a"));
        char rt_buf[64];
        RuntimeStatusKind rt_kind = read_runtime_status(phys_dir, rt_buf, sizeof(rt_buf));
        attach_runtime_status_detail(env, rt_kind, rt_buf, &details);
        read_devfreq_info(env, phys_dir, runtime_status_allows_wake_reads(rt_kind), &dev);
        read_iommu_group_into_list(env, phys_dir, &iommu);
        attach_numa_node(env, phys_dir, &dev);

        char path[PATH_MAX], sbuf[256];
        if (read_dt_compatible(phys_dir, sbuf, sizeof(sbuf)))
            map_put_bin_key(env, &details, "dt.compatible", make_bin(env, sbuf));
        if (join_path(path, sizeof(path), phys_dir, "/modalias") && read_file_str(path, sbuf, sizeof(sbuf)))
            map_put_bin_key(env, &details, "linux.modalias", make_bin(env, sbuf));

        map_put(env, &dev, "iommu_groups", iommu);
        map_put(env, &dev, "details", details);
        *devices_list = enif_make_list_cell(env, dev, *devices_list);
    }
    closedir(d);
}

/* ---------------- Probe 4: NVIDIA /proc/driver/nvidia ---------------- */

static int is_dotted_version_str(const char *s) {
    size_t len = strlen(s);
    if (len < 3 || !isdigit((unsigned char)s[0]) || !isdigit((unsigned char)s[len - 1])) return 0;
    int dots = 0;
    for (size_t i = 0; i < len; i++) {
        if (s[i] == '.') dots++;
        else if (!isdigit((unsigned char)s[i])) return 0;
    }
    return dots >= 1;
}

static int is_ascii_space_byte(unsigned char c) {
    return c == ' ' || c == '\t' || c == '\n' || c == '\v' || c == '\f' || c == '\r';
}

static void trim_inplace(char *s) {
    char *start = s;
    while (*start && is_ascii_space_byte((unsigned char)*start)) start++;
    size_t len = strlen(start);
    while (len > 0 && is_ascii_space_byte((unsigned char)start[len - 1])) len--;
    memmove(s, start, len);
    s[len] = '\0';
}

static int is_nvidia_placeholder(const char *v) {
    if (!v || v[0] == '\0') return 1;
    if (strcasecmp(v, "N/A") == 0) return 1;
    if (strncmp(v, "??.", 3) == 0) return 1;
    return 0;
}

static int is_char_dev_path(const char *path) {
    struct stat st;
    return stat(path, &st) == 0 && S_ISCHR(st.st_mode);
}

static void check_nvidia_dev_node_paths(
    ErlNifEnv *env,
    const char *dev_node,
    const char *ctl_node,
    ERL_NIF_TERM *dev,
    ERL_NIF_TERM *warnings_list
) {
    if (is_char_dev_path(dev_node)) {
        map_put(env, dev, "device_path", make_bin(env, dev_node));
        int dev_rw = (access(dev_node, R_OK | W_OK) == 0);
        int ctl_rw = 0;
        if (is_char_dev_path(ctl_node)) {
            ctl_rw = (access(ctl_node, R_OK | W_OK) == 0);
        } else {
            char wbuf[512];
            if (join_path(wbuf, sizeof(wbuf), "missing_device_node:", ctl_node)) {
                *warnings_list = enif_make_list_cell(env, make_bin(env, wbuf), *warnings_list);
            }
        }
        map_put(env, dev, "accessible", enif_make_atom(env, (dev_rw && ctl_rw) ? "true" : "false"));
    } else {
        char wbuf[512];
        if (join_path(wbuf, sizeof(wbuf), "missing_device_node:", dev_node)) {
            *warnings_list = enif_make_list_cell(env, make_bin(env, wbuf), *warnings_list);
        }
    }
}

static void probe_linux_nvidia_proc(
    ErlNifEnv *env,
    ERL_NIF_TERM *devices_list,
    ERL_NIF_TERM *warnings_list,
    int *complete
) {
    char drv_ver[64] = "";
    int has_open_mod = 0;
    int open_mod = 0;

    FILE *vf = fopen("/proc/driver/nvidia/version", "r");
    if (vf) {
        char vbuf[1024];
        size_t n = fread(vbuf, 1, sizeof(vbuf) - 1, vf);
        fclose(vf);
        vbuf[n] = '\0';
        has_open_mod = 1;
        open_mod = (strstr(vbuf, "Open Kernel Module") != NULL);
        char *nl = strpbrk(vbuf, "\r\n");
        if (nl) *nl = '\0';
        char *save = NULL;
        for (char *tok = strtok_r(vbuf, " \t", &save); tok != NULL; tok = strtok_r(NULL, " \t", &save)) {
            if (is_dotted_version_str(tok)) {
                copy_str_bounded(drv_ver, sizeof(drv_ver), tok);
                break;
            }
        }
    }

    int has_uvm = is_char_dev_path("/dev/nvidia-uvm");
    int uvm_rw = has_uvm ? (access("/dev/nvidia-uvm", R_OK | W_OK) == 0) : 0;

    const char *gpus_dir = "/proc/driver/nvidia/gpus";
    DIR *d = open_sysfs_dir(gpus_dir, "nvidia_proc", env, warnings_list, complete);
    if (!d) return;

    struct dirent *ent;
    while ((ent = readdir(d)) != NULL) {
        if (ent->d_name[0] == '.') continue;
        char gdir[PATH_MAX], ipath[PATH_MAX];
        if (!join_path3(gdir, sizeof(gdir), gpus_dir, "/", ent->d_name)) continue;
        if (!join_path(ipath, sizeof(ipath), gdir, "/information")) continue;

        FILE *inf = fopen(ipath, "rb");
        if (!inf) continue;

        char model[128] = "", vbios[64] = "", bus_type[64] = "", dma_size[64] = "";
        char slot[64] = "", firmware[64] = "";
        int has_minor = 0;
        uint64_t minor = 0;
        int excluded = 0;

        char line[MAX_PROC_LINE_BYTES + 1];
        size_t line_len = 0;
        int truncated = 0, has_nul = 0;
        int line_rc;
        while ((line_rc = read_line_bounded(inf, line, sizeof(line), &line_len, &truncated, &has_nul)) > 0) {
            if (truncated || has_nul || line_len == 0) continue;
            char *colon = strchr(line, ':');
            if (!colon) continue;
            *colon = '\0';
            char *k = line;
            char *v = colon + 1;
            trim_inplace(k);
            trim_inplace(v);
            if (v[0] == '\0' || strcmp(k, "GPU UUID") == 0) continue;

            if (strcmp(k, "Model") == 0) {
                if (!is_nvidia_placeholder(v)) copy_str_bounded(model, sizeof(model), v);
            } else if (strcmp(k, "Video BIOS") == 0) {
                if (!is_nvidia_placeholder(v)) copy_str_bounded(vbios, sizeof(vbios), v);
            } else if (strcmp(k, "Bus Type") == 0) {
                copy_str_bounded(bus_type, sizeof(bus_type), v);
            } else if (strcmp(k, "DMA Size") == 0) {
                copy_str_bounded(dma_size, sizeof(dma_size), v);
            } else if (strcmp(k, "Bus Location") == 0) {
                copy_str_bounded(slot, sizeof(slot), v);
            } else if (strcmp(k, "GPU Firmware") == 0) {
                if (!is_nvidia_placeholder(v)) copy_str_bounded(firmware, sizeof(firmware), v);
            } else if (strcmp(k, "Device Minor") == 0) {
                uint64_t mv = 0;
                if (parse_u64_str(v, 10, &mv)) {
                    minor = mv;
                    has_minor = 1;
                }
            } else if (strcmp(k, "GPU Excluded") == 0) {
                excluded = (strcasecmp(v, "yes") == 0);
            }
        }
        int io_err = (line_rc < 0) || ferror(inf);
        fclose(inf);
        if (io_err) continue;

        if (slot[0] == '\0') copy_str_bounded(slot, sizeof(slot), ent->d_name);

        ERL_NIF_TERM dev = enif_make_new_map(env);
        ERL_NIF_TERM details = enif_make_new_map(env);
        ERL_NIF_TERM iommu = enif_make_list(env, 0);

        char pci_lookup[PATH_MAX], phys_dir[PATH_MAX];
        if (join_path(pci_lookup, sizeof(pci_lookup), "/sys/bus/pci/devices/", slot) &&
            resolve_sysfs_realpath_buf(pci_lookup, phys_dir, sizeof(phys_dir))) {
            map_put(env, &dev, "id", make_bin(env, phys_dir));
            char rt_buf[64];
            RuntimeStatusKind rt_kind = read_runtime_status(phys_dir, rt_buf, sizeof(rt_buf));
            attach_runtime_status_detail(env, rt_kind, rt_buf, &details);
            int rt_safe = runtime_status_allows_wake_reads(rt_kind);
            attach_pci_info(env, phys_dir, rt_safe, &dev);
            attach_numa_node(env, phys_dir, &dev);
            read_iommu_group_into_list(env, phys_dir, &iommu);
            read_devfreq_info(env, phys_dir, rt_safe, &dev);
            if (has_nonempty_devfreq_dir(phys_dir)) {
                map_put_bin_key(env, &details, "nvidia.has_devfreq", enif_make_atom(env, "true"));
            }
        } else {
            char fallback_id[128];
            if (join_path(fallback_id, sizeof(fallback_id), "nvidia:", slot)) {
                map_put(env, &dev, "id", make_bin(env, fallback_id));
            }
            ERL_NIF_TERM pci = enif_make_new_map(env);
            map_put(env, &pci, "slot", make_bin(env, slot));
            map_put(env, &dev, "pci", pci);
            map_put_bin_key(env, &details, "linux.power_runtime_status", make_bin(env, "unreadable"));
        }

        char name_buf[64] = "";
        if (has_minor) {
            snprintf(name_buf, sizeof(name_buf), "nvidia%llu", (unsigned long long)minor);
            char dev_node[64];
            snprintf(dev_node, sizeof(dev_node), "/dev/nvidia%llu", (unsigned long long)minor);
            check_nvidia_dev_node_paths(env, dev_node, "/dev/nvidiactl", &dev, warnings_list);

            /* Count active MIG instances only (empty mig/ dir must not claim MIG active). */
            char mig_dir[128];
            snprintf(mig_dir, sizeof(mig_dir), "/proc/driver/nvidia/capabilities/gpu%llu/mig",
                     (unsigned long long)minor);
            DIR *md = opendir(mig_dir);
            if (md) {
                unsigned int mig_cnt = 0;
                struct dirent *ment;
                while ((ment = readdir(md)) != NULL) {
                    if (strncmp(ment->d_name, "gi", 2) == 0) mig_cnt++;
                }
                closedir(md);
                if (mig_cnt > 0) {
                    map_put_bin_key(env, &details, "nvidia.mig_active_instances", enif_make_uint(env, mig_cnt));
                }
            }
        } else {
            copy_str_bounded(name_buf, sizeof(name_buf), slot);
        }

        /* stat() only on numa_status (reading it invokes RM); created only on coherent NUMA GPUs. */
        if (path_exists_stat(gdir, "/numa_status")) {
            map_put_bin_key(env, &details, "nvidia.numa", enif_make_atom(env, "true"));
        }

        char ppath[PATH_MAX];
        if (join_path(ppath, sizeof(ppath), gdir, "/power")) {
            FILE *pf = fopen(ppath, "r");
            if (pf) {
                char pline[256];
                while (fgets(pline, sizeof(pline), pf)) {
                    char *colon = strchr(pline, ':');
                    if (!colon) continue;
                    *colon = '\0';
                    char *k = pline;
                    char *v = colon + 1;
                    trim_inplace(k);
                    trim_inplace(v);
                    if (strcmp(k, "Runtime D3 status") == 0 && v[0] != '\0') {
                        map_put_bin_key(env, &details, "nvidia.runtime_d3_status", make_bin(env, v));
                    } else if (strcmp(k, "Tegra iGPU Rail-Gating") == 0 && strcasecmp(v, "Enabled") == 0) {
                        map_put_bin_key(env, &details, "nvidia.tegra_igpu", enif_make_atom(env, "true"));
                    }
                }
                fclose(pf);
            }
        }

        map_put(env, &dev, "name", make_bin(env, name_buf));
        map_put(env, &dev, "vendor", make_bin(env, "NVIDIA"));
        map_put(env, &dev, "family", make_bin(env, "nvidia"));
        map_put(env, &dev, "bus", enif_make_atom(env, "pci"));
        map_put(env, &dev, "driver", make_bin(env, "nvidia"));
        map_put(env, &dev, "phase", enif_make_uint(env, 1));
        map_put(env, &dev, "priority", enif_make_uint(env, 10));
        map_put(env, &dev, "state", enif_make_atom(env, excluded ? "offline" : "ready"));
        if (model[0] != '\0') map_put(env, &dev, "model", make_bin(env, model));
        if (drv_ver[0] != '\0') map_put(env, &dev, "driver_version", make_bin(env, drv_ver));

        map_put_bin_key(env, &details, "linux.subsystem", make_bin(env, "proc_nvidia"));
        if (has_open_mod) map_put_bin_key(env, &details, "nvidia.open_kernel_module", enif_make_atom(env, open_mod ? "true" : "false"));
        if (vbios[0] != '\0') map_put_bin_key(env, &details, "nvidia.vbios_version", make_bin(env, vbios));
        if (bus_type[0] != '\0') map_put_bin_key(env, &details, "nvidia.bus_type", make_bin(env, bus_type));
        if (dma_size[0] != '\0') map_put_bin_key(env, &details, "nvidia.dma_size", make_bin(env, dma_size));
        if (firmware[0] != '\0') map_put_bin_key(env, &details, "nvidia.firmware_version", make_bin(env, firmware));
        if (has_uvm) map_put_bin_key(env, &details, "nvidia.uvm_accessible", enif_make_atom(env, uvm_rw ? "true" : "false"));

        map_put(env, &dev, "iommu_groups", iommu);
        map_put(env, &dev, "details", details);
        *devices_list = enif_make_list_cell(env, dev, *devices_list);
    }
    closedir(d);
}

/* ---------------- Probe 5: PCI GPU Fallback (VFIO / Unbound / Headless) ---------------- */

static void probe_linux_pci_gpus(
    ErlNifEnv *env,
    ERL_NIF_TERM *devices_list,
    ERL_NIF_TERM *warnings_list,
    int *complete
) {
    DIR *d = open_sysfs_dir("/sys/bus/pci/devices", "pci", env, warnings_list, complete);
    if (!d) return;

    struct dirent *ent;
    while ((ent = readdir(d)) != NULL) {
        if (ent->d_name[0] == '.') continue;
        char pdir[PATH_MAX], vpath[PATH_MAX], cpath[PATH_MAX];
        if (!join_path(pdir, sizeof(pdir), "/sys/bus/pci/devices/", ent->d_name)) continue;
        if (!join_path(vpath, sizeof(vpath), pdir, "/vendor")) continue;
        if (!join_path(cpath, sizeof(cpath), pdir, "/class")) continue;

        uint64_t vid = 0, pclass = 0;
        if (!read_file_u64_base(vpath, 16, &vid) || !read_file_u64_base(cpath, 16, &pclass)) continue;
        uint16_t vid16 = (uint16_t)(vid & 0xffffu);
        if (vid16 != 0x10deu && vid16 != 0x1002u && vid16 != 0x8086u) continue;
        uint32_t base_sub = (uint32_t)((pclass >> 8) & 0xffffu);
        if (base_sub != 0x0300u && base_sub != 0x0302u && base_sub != 0x0380u) continue;

        char phys_dir[PATH_MAX];
        if (!resolve_sysfs_realpath_buf(pdir, phys_dir, sizeof(phys_dir))) continue;

        ERL_NIF_TERM dev = enif_make_new_map(env);
        ERL_NIF_TERM details = enif_make_new_map(env);
        ERL_NIF_TERM iommu = enif_make_list(env, 0);

        char drv[128] = "";
        read_driver_and_version(env, phys_dir, &dev, drv, sizeof(drv), 1);

        const char *state_atom = "ready";
        if (drv[0] == '\0') {
            state_atom = "unbound";
        } else if (strcmp(drv, "vfio-pci") == 0 || strcmp(drv, "pci-stub") == 0) {
            state_atom = "passthrough";
        }

        map_put(env, &dev, "id", make_bin(env, phys_dir));
        map_put(env, &dev, "name", make_bin(env, ent->d_name));
        map_put(env, &dev, "bus", enif_make_atom(env, "pci"));
        map_put(env, &dev, "phase", enif_make_uint(env, 2));
        map_put(env, &dev, "priority", enif_make_uint(env, 40));
        map_put(env, &dev, "state", enif_make_atom(env, state_atom));
        map_put_bin_key(env, &details, "linux.subsystem", make_bin(env, "pci"));

        char rt_buf[64];
        RuntimeStatusKind rt_kind = read_runtime_status(phys_dir, rt_buf, sizeof(rt_buf));
        attach_runtime_status_detail(env, rt_kind, rt_buf, &details);

        attach_pci_info(env, phys_dir, runtime_status_allows_wake_reads(rt_kind), &dev);
        attach_numa_node(env, phys_dir, &dev);
        read_iommu_group_into_list(env, phys_dir, &iommu);

        map_put(env, &dev, "iommu_groups", iommu);
        map_put(env, &dev, "details", details);
        *devices_list = enif_make_list_cell(env, dev, *devices_list);
    }
    closedir(d);
}

static ERL_NIF_TERM probe_linux(ErlNifEnv *env) {
    struct stat st;
    if (stat("/sys", &st) != 0 || !S_ISDIR(st.st_mode)) {
        return enif_make_tuple2(env, enif_make_atom(env, "error"), enif_make_atom(env, "sysfs_unavailable"));
    }

    ERL_NIF_TERM root = enif_make_new_map(env);
    map_put(env, &root, "os", make_host_os(env));
    map_put(env, &root, "arch", make_host_arch(env));

    char krel[128] = "";
    add_kernel_release(env, &root, krel, sizeof(krel));
    int kernel_ge_6_7 = kernel_release_at_least(krel, 6, 7);

    ERL_NIF_TERM devices = enif_make_list(env, 0);
    ERL_NIF_TERM warnings = enif_make_list(env, 0);
    int complete = 1;
    char msm_render[64] = "";

    probe_linux_drm(env, kernel_ge_6_7, &devices, &warnings, &complete, msm_render, sizeof(msm_render));
    probe_linux_kfd(env, &devices, &warnings, &complete);
    probe_linux_mali_kbase(env, &devices, &warnings, &complete);
    probe_linux_adreno_and_kgsl(env, msm_render, &devices, &warnings, &complete);
    probe_linux_nvgpu(env, &devices, &warnings, &complete);
    probe_linux_nvidia_proc(env, &devices, &warnings, &complete);
    probe_linux_pci_gpus(env, &devices, &warnings, &complete);

    map_put(env, &root, "complete", enif_make_atom(env, complete ? "true" : "false"));
    map_put(env, &root, "warnings", warnings);
    map_put(env, &root, "raw_devices", devices);
    return enif_make_tuple2(env, enif_make_atom(env, "ok"), root);
}

#endif /* __linux__ */

/* ---------------- Opt-In Read-Only Linux NVML C11 ABI Enrichment ---------------- */

#define NVML_MAX_SLOTS 64u
#define NVML_MAX_SLOT_LEN 31u
#define NVML_MAX_NVLINK_QUERY 64ULL

#if defined(SILICO_GPU_HAS_NVML)

typedef struct nvmlDevice_st *nvml_dev_t;
typedef unsigned int nvml_rc_t;

_Static_assert(sizeof(nvml_rc_t) == 4, "nvml_rc_t LP64 ABI size");

#define NVML_RC_SUCCESS                   0u
#define NVML_RC_UNINITIALIZED             1u
#define NVML_RC_INVALID_ARGUMENT          2u
#define NVML_RC_NOT_SUPPORTED             3u
#define NVML_RC_NO_PERMISSION             4u
#define NVML_RC_ALREADY_INITIALIZED       5u
#define NVML_RC_NOT_FOUND                 6u
#define NVML_RC_INSUFFICIENT_SIZE         7u
#define NVML_RC_INSUFFICIENT_POWER        8u
#define NVML_RC_DRIVER_NOT_LOADED         9u
#define NVML_RC_TIMEOUT                   10u
#define NVML_RC_IRQ_ISSUE                 11u
#define NVML_RC_LIBRARY_NOT_FOUND         12u
#define NVML_RC_FUNCTION_NOT_FOUND        13u
#define NVML_RC_CORRUPTED_INFOROM         14u
#define NVML_RC_GPU_IS_LOST               15u
#define NVML_RC_RESET_REQUIRED            16u
#define NVML_RC_OPERATING_SYSTEM          17u
#define NVML_RC_LIB_RM_VERSION_MISMATCH   18u
#define NVML_RC_IN_USE                    19u
#define NVML_RC_MEMORY                    20u
#define NVML_RC_NO_DATA                   21u
#define NVML_RC_VGPU_ECC_NOT_SUPPORTED    22u
#define NVML_RC_INSUFFICIENT_RESOURCES    23u
#define NVML_RC_FREQ_NOT_SUPPORTED        24u
#define NVML_RC_ARGUMENT_VERSION_MISMATCH 25u
#define NVML_RC_DEPRECATED                26u
#define NVML_RC_NOT_READY                 27u
#define NVML_RC_GPU_NOT_FOUND             28u
#define NVML_RC_INVALID_STATE             29u
#define NVML_RC_RESET_TYPE_NOT_SUPPORTED  30u
#define NVML_RC_UNKNOWN                   999u

#define NVML_CLOCK_SM_ID                  1u
#define NVML_CLOCK_MEM_ID                 2u
#define NVML_FI_DEV_NVLINK_LINK_COUNT     91u

#define NVML_VAL_DOUBLE                   0u
#define NVML_VAL_UINT                     1u
#define NVML_VAL_ULONG                    2u
#define NVML_VAL_ULLONG                   3u
#define NVML_VAL_SLLONG                   4u
#define NVML_VAL_SINT                     5u
#define NVML_VAL_USHORT                   6u

typedef struct nvmlMemory_st {
    unsigned long long total;
    unsigned long long free;
    unsigned long long used;
} nvml_memory_t;

_Static_assert(sizeof(nvml_memory_t) == 24, "nvml_memory_t LP64 ABI size");
_Static_assert(offsetof(nvml_memory_t, total) == 0, "nvml_memory_t.total LP64 offset");

typedef struct nvmlMemory_v2_st {
    unsigned int version;
    unsigned long long total;
    unsigned long long reserved;
    unsigned long long free;
    unsigned long long used;
} nvml_memory_v2_t;

#define NVML_MEMORY_V2_VERSION ((unsigned int)(sizeof(nvml_memory_v2_t) | (2u << 24)))
_Static_assert(sizeof(nvml_memory_v2_t) == 40, "nvml_memory_v2_t LP64 ABI size");
_Static_assert(offsetof(nvml_memory_v2_t, total) == 8, "nvml_memory_v2_t.total LP64 offset");
_Static_assert(NVML_MEMORY_V2_VERSION == 0x02000028u, "nvml_memory_v2_t version tag");

typedef union nvmlValue_st {
    double dVal;
    unsigned int uiVal;
    unsigned long ulVal;
    unsigned long long ullVal;
    signed long long sllVal;
    signed int siVal;
    unsigned short usVal;
} nvml_value_t;

typedef struct nvmlFieldValue_st {
    unsigned int fieldId;
    unsigned int scopeId;
    long long timestamp;
    long long latencyUsec;
    unsigned int valueType;
    nvml_rc_t nvmlReturn;
    nvml_value_t value;
} nvml_field_value_t;

_Static_assert(sizeof(nvml_field_value_t) == 40, "nvml_field_value_t LP64 ABI size");
_Static_assert(offsetof(nvml_field_value_t, valueType) == 24, "nvml_field_value_t.valueType LP64 offset");
_Static_assert(offsetof(nvml_field_value_t, nvmlReturn) == 28, "nvml_field_value_t.nvmlReturn LP64 offset");
_Static_assert(offsetof(nvml_field_value_t, value) == 32, "nvml_field_value_t.value LP64 offset");

typedef nvml_rc_t (*nvml_init_v2_fn)(void);
typedef nvml_rc_t (*nvml_shutdown_fn)(void);
typedef nvml_rc_t (*nvml_get_handle_by_pci_bus_id_v2_fn)(const char *pci_bus_id, nvml_dev_t *device);
typedef nvml_rc_t (*nvml_sys_get_cuda_drv_ver_v2_fn)(int *cuda_driver_version);
typedef nvml_rc_t (*nvml_get_memory_info_v2_fn)(nvml_dev_t device, nvml_memory_v2_t *memory);
typedef nvml_rc_t (*nvml_get_memory_info_fn)(nvml_dev_t device, nvml_memory_t *memory);
typedef nvml_rc_t (*nvml_get_cuda_cc_fn)(nvml_dev_t device, int *major, int *minor);
typedef nvml_rc_t (*nvml_get_arch_fn)(nvml_dev_t device, unsigned int *arch);
typedef nvml_rc_t (*nvml_get_num_gpu_cores_fn)(nvml_dev_t device, unsigned int *num_cores);
typedef nvml_rc_t (*nvml_get_max_clock_info_fn)(nvml_dev_t device, unsigned int clock_type, unsigned int *clock);
typedef nvml_rc_t (*nvml_get_uint_fn)(nvml_dev_t device, unsigned int *val);
typedef nvml_rc_t (*nvml_get_mode_fn)(nvml_dev_t device, unsigned int *current_mode, unsigned int *pending_mode);
typedef nvml_rc_t (*nvml_get_field_values_fn)(nvml_dev_t device, int values_count, nvml_field_value_t *values);
typedef nvml_rc_t (*nvml_get_nvlink_state_fn)(nvml_dev_t device, unsigned int link, unsigned int *is_active);

typedef struct {
    void *handle;
    nvml_init_v2_fn init_v2;
    nvml_shutdown_fn shutdown;
    nvml_get_handle_by_pci_bus_id_v2_fn get_handle_by_pci_bus_id_v2;
    nvml_sys_get_cuda_drv_ver_v2_fn system_get_cuda_driver_version_v2;
    nvml_get_memory_info_v2_fn get_memory_info_v2;
    nvml_get_memory_info_fn get_memory_info;
    nvml_get_cuda_cc_fn get_cuda_compute_capability;
    nvml_get_arch_fn get_architecture;
    nvml_get_num_gpu_cores_fn get_num_gpu_cores;
    nvml_get_max_clock_info_fn get_max_clock_info;
    nvml_get_uint_fn get_gpu_max_pcie_link_gen;
    nvml_get_uint_fn get_max_pcie_link_gen;
    nvml_get_uint_fn get_max_pcie_link_width;
    nvml_get_uint_fn get_power_default_limit;
    nvml_get_uint_fn get_enforced_power_limit;
    nvml_get_mode_fn get_mig_mode;
    nvml_get_mode_fn get_ecc_mode;
    nvml_get_field_values_fn get_field_values;
    nvml_get_nvlink_state_fn get_nvlink_state;
} NvmlTable;

#define SILICO_NVML_STATE_MAGIC   0x53474E56u /* "SGNV" */
#define SILICO_NVML_STATE_ABI_VSN 2u

#endif /* SILICO_GPU_HAS_NVML */

/* Shared versioned refcounted NIF priv_data preserved across hot upgrades of
 * distinct .so images. Each optional runtime API (NVML, Vulkan, Metal) has its
 * own non-blocking session mutex acquired via pthread_mutex_trylock so
 * contending callers return *_unavailable:busy immediately. */
#if defined(SILICO_GPU_HAS_STATE)

#if !defined(SILICO_NVML_STATE_MAGIC)
#define SILICO_NVML_STATE_MAGIC   0x53474E56u /* "SGNV" */
#define SILICO_NVML_STATE_ABI_VSN 2u
#endif

typedef struct {
    uint32_t magic;
    uint32_t abi_vsn;
    size_t struct_size;
    _Atomic uint32_t refcount;
#if defined(SILICO_GPU_HAS_NVML)
    pthread_mutex_t load_mutex;
    pthread_mutex_t session_mutex;
    int loaded;
    NvmlTable table;
#endif
#if defined(SILICO_GPU_HAS_VULKAN)
    pthread_mutex_t vulkan_session_mutex;
#endif
#if defined(SILICO_GPU_HAS_METAL)
    pthread_mutex_t metal_session_mutex;
#endif
} SilicoNifState;

typedef SilicoNifState SilicoNvmlState;

static SilicoNifState *silico_nif_state_create(void) {
    SilicoNifState *st = (SilicoNifState *)calloc(1, sizeof(SilicoNifState));
    if (!st) return NULL;
    st->magic = SILICO_NVML_STATE_MAGIC;
    st->abi_vsn = SILICO_NVML_STATE_ABI_VSN;
    st->struct_size = sizeof(SilicoNifState);
    atomic_init(&st->refcount, 1u);
#if defined(SILICO_GPU_HAS_NVML)
    if (pthread_mutex_init(&st->load_mutex, NULL) != 0) {
        free(st);
        return NULL;
    }
    if (pthread_mutex_init(&st->session_mutex, NULL) != 0) {
        pthread_mutex_destroy(&st->load_mutex);
        free(st);
        return NULL;
    }
#endif
#if defined(SILICO_GPU_HAS_VULKAN)
    if (pthread_mutex_init(&st->vulkan_session_mutex, NULL) != 0) {
#if defined(SILICO_GPU_HAS_NVML)
        pthread_mutex_destroy(&st->session_mutex);
        pthread_mutex_destroy(&st->load_mutex);
#endif
        free(st);
        return NULL;
    }
#endif
#if defined(SILICO_GPU_HAS_METAL)
    if (pthread_mutex_init(&st->metal_session_mutex, NULL) != 0) {
        free(st);
        return NULL;
    }
#endif
    return st;
}

static int silico_nif_state_valid(const SilicoNifState *st) {
    return st != NULL &&
           st->magic == SILICO_NVML_STATE_MAGIC &&
           st->abi_vsn == SILICO_NVML_STATE_ABI_VSN &&
           st->struct_size == sizeof(SilicoNifState);
}

#if defined(SILICO_GPU_HAS_NVML)
static int silico_nvml_state_valid(const SilicoNvmlState *st) {
    return silico_nif_state_valid(st);
}
#endif

_Static_assert(sizeof(void *) == sizeof(void (*)(void)), "POSIX dlsym function pointer size");

static void load_dl_sym(void *handle, const char *name, void *dst_fn_ptr) {
    void *sym = dlsym(handle, name);
    memcpy(dst_fn_ptr, &sym, sizeof(sym));
}

#endif /* SILICO_GPU_HAS_STATE */

#if defined(SILICO_GPU_HAS_NVML)

static void load_nvml_sym(void *handle, const char *name, void *dst_fn_ptr) {
    load_dl_sym(handle, name, dst_fn_ptr);
}

static void format_nvml_rc_name(nvml_rc_t rc, char *buf, size_t cap) {
    const char *name = NULL;
    switch (rc) {
        case NVML_RC_UNINITIALIZED: name = "uninitialized"; break;
        case NVML_RC_INVALID_ARGUMENT: name = "invalid_argument"; break;
        case NVML_RC_NOT_SUPPORTED: name = "not_supported"; break;
        case NVML_RC_NO_PERMISSION: name = "no_permission"; break;
        case NVML_RC_ALREADY_INITIALIZED: name = "already_initialized"; break;
        case NVML_RC_NOT_FOUND: name = "not_found"; break;
        case NVML_RC_INSUFFICIENT_SIZE: name = "insufficient_size"; break;
        case NVML_RC_INSUFFICIENT_POWER: name = "insufficient_power"; break;
        case NVML_RC_DRIVER_NOT_LOADED: name = "driver_not_loaded"; break;
        case NVML_RC_TIMEOUT: name = "timeout"; break;
        case NVML_RC_IRQ_ISSUE: name = "irq_issue"; break;
        case NVML_RC_LIBRARY_NOT_FOUND: name = "library_not_found"; break;
        case NVML_RC_FUNCTION_NOT_FOUND: name = "function_not_found"; break;
        case NVML_RC_CORRUPTED_INFOROM: name = "corrupted_inforom"; break;
        case NVML_RC_GPU_IS_LOST: name = "gpu_is_lost"; break;
        case NVML_RC_RESET_REQUIRED: name = "reset_required"; break;
        case NVML_RC_OPERATING_SYSTEM: name = "operating_system"; break;
        case NVML_RC_LIB_RM_VERSION_MISMATCH: name = "lib_rm_version_mismatch"; break;
        case NVML_RC_IN_USE: name = "in_use"; break;
        case NVML_RC_MEMORY: name = "memory"; break;
        case NVML_RC_NO_DATA: name = "no_data"; break;
        case NVML_RC_VGPU_ECC_NOT_SUPPORTED: name = "vgpu_ecc_not_supported"; break;
        case NVML_RC_INSUFFICIENT_RESOURCES: name = "insufficient_resources"; break;
        case NVML_RC_FREQ_NOT_SUPPORTED: name = "freq_not_supported"; break;
        case NVML_RC_ARGUMENT_VERSION_MISMATCH: name = "argument_version_mismatch"; break;
        case NVML_RC_DEPRECATED: name = "deprecated"; break;
        case NVML_RC_NOT_READY: name = "not_ready"; break;
        case NVML_RC_GPU_NOT_FOUND: name = "gpu_not_found"; break;
        case NVML_RC_INVALID_STATE: name = "invalid_state"; break;
        case NVML_RC_RESET_TYPE_NOT_SUPPORTED: name = "reset_type_not_supported"; break;
        case NVML_RC_UNKNOWN: name = "unknown"; break;
        default: break;
    }
    if (name) {
        snprintf(buf, cap, "%s", name);
    } else {
        snprintf(buf, cap, "error_%u", rc);
    }
}

static int nvml_is_benign_unsupported(nvml_rc_t rc) {
    return rc == NVML_RC_NOT_SUPPORTED || rc == NVML_RC_FUNCTION_NOT_FOUND;
}

static void nvml_note_err(nvml_rc_t rc, int *partial) {
    if (rc != NVML_RC_SUCCESS && !nvml_is_benign_unsupported(rc)) {
        *partial = 1;
    }
}

static int nvml_field_value_to_u64(const nvml_field_value_t *fv, uint64_t *out) {
    if (!fv || !out) return 0;
    switch (fv->valueType) {
        case NVML_VAL_UINT:
            *out = (uint64_t)fv->value.uiVal;
            return 1;
        case NVML_VAL_ULONG:
            *out = (uint64_t)fv->value.ulVal;
            return 1;
        case NVML_VAL_ULLONG:
            *out = (uint64_t)fv->value.ullVal;
            return 1;
        case NVML_VAL_SLLONG:
            if (fv->value.sllVal < 0) return 0;
            *out = (uint64_t)fv->value.sllVal;
            return 1;
        case NVML_VAL_SINT:
            if (fv->value.siVal < 0) return 0;
            *out = (uint64_t)fv->value.siVal;
            return 1;
        case NVML_VAL_USHORT:
            *out = (uint64_t)fv->value.usVal;
            return 1;
        default:
            return 0;
    }
}

static int ensure_nvml_loaded(SilicoNvmlState *state, NvmlTable *out, const char **err_warning_out) {
    pthread_mutex_lock(&state->load_mutex);
    if (state->loaded) {
        *out = state->table;
        pthread_mutex_unlock(&state->load_mutex);
        return 1;
    }

    void *h = dlopen("libnvidia-ml.so.1", RTLD_NOW | RTLD_LOCAL);
    if (!h) {
        pthread_mutex_unlock(&state->load_mutex);
        *err_warning_out = "nvml_unavailable:dlopen_failed";
        return 0;
    }

    NvmlTable tmp;
    memset(&tmp, 0, sizeof(tmp));
    tmp.handle = h;
    load_nvml_sym(h, "nvmlInit_v2", &tmp.init_v2);
    load_nvml_sym(h, "nvmlShutdown", &tmp.shutdown);
    load_nvml_sym(h, "nvmlDeviceGetHandleByPciBusId_v2", &tmp.get_handle_by_pci_bus_id_v2);

    if (!tmp.init_v2 || !tmp.shutdown || !tmp.get_handle_by_pci_bus_id_v2) {
        dlclose(h);
        pthread_mutex_unlock(&state->load_mutex);
        *err_warning_out = "nvml_unavailable:abi_mismatch";
        return 0;
    }

    load_nvml_sym(h, "nvmlSystemGetCudaDriverVersion_v2", &tmp.system_get_cuda_driver_version_v2);
    load_nvml_sym(h, "nvmlDeviceGetMemoryInfo_v2", &tmp.get_memory_info_v2);
    load_nvml_sym(h, "nvmlDeviceGetMemoryInfo", &tmp.get_memory_info);
    load_nvml_sym(h, "nvmlDeviceGetCudaComputeCapability", &tmp.get_cuda_compute_capability);
    load_nvml_sym(h, "nvmlDeviceGetArchitecture", &tmp.get_architecture);
    load_nvml_sym(h, "nvmlDeviceGetNumGpuCores", &tmp.get_num_gpu_cores);
    load_nvml_sym(h, "nvmlDeviceGetMaxClockInfo", &tmp.get_max_clock_info);
    load_nvml_sym(h, "nvmlDeviceGetGpuMaxPcieLinkGeneration", &tmp.get_gpu_max_pcie_link_gen);
    load_nvml_sym(h, "nvmlDeviceGetMaxPcieLinkGeneration", &tmp.get_max_pcie_link_gen);
    load_nvml_sym(h, "nvmlDeviceGetMaxPcieLinkWidth", &tmp.get_max_pcie_link_width);
    load_nvml_sym(h, "nvmlDeviceGetPowerManagementDefaultLimit", &tmp.get_power_default_limit);
    load_nvml_sym(h, "nvmlDeviceGetEnforcedPowerLimit", &tmp.get_enforced_power_limit);
    load_nvml_sym(h, "nvmlDeviceGetMigMode", &tmp.get_mig_mode);
    load_nvml_sym(h, "nvmlDeviceGetEccMode", &tmp.get_ecc_mode);
    load_nvml_sym(h, "nvmlDeviceGetFieldValues", &tmp.get_field_values);
    load_nvml_sym(h, "nvmlDeviceGetNvLinkState", &tmp.get_nvlink_state);

#if defined(RTLD_NOLOAD) && defined(RTLD_NODELETE)
    /* Pin validated libnvidia-ml.so.1 resident with exact refcount 1 so NIF
     * hot-upgrades never unload NVML's internal library state. */
    void *pinned = dlopen("libnvidia-ml.so.1", RTLD_NOLOAD | RTLD_NOW | RTLD_LOCAL | RTLD_NODELETE);
    if (pinned) {
        dlclose(pinned);
    }
#endif

    state->table = tmp;
    state->loaded = 1;
    *out = tmp;
    pthread_mutex_unlock(&state->load_mutex);
    return 1;
}

static ERL_NIF_TERM query_nvml_device(
    ErlNifEnv *env,
    const NvmlTable *tbl,
    nvml_dev_t dev,
    int *partial_out
) {
    ERL_NIF_TERM info = enif_make_new_map(env);
    int partial = 0;

    /* Dedicated VRAM total bytes only (never free/used).
     * Fall back to v1 only when v2 is absent or unsupported (NOT_SUPPORTED /
     * FUNCTION_NOT_FOUND); preserve real v2 errors (e.g. NO_PERMISSION) directly. */
    int try_mem_v1 = 0;
    if (tbl->get_memory_info_v2) {
        nvml_memory_v2_t m2;
        memset(&m2, 0, sizeof(m2));
        m2.version = NVML_MEMORY_V2_VERSION;
        nvml_rc_t rc = tbl->get_memory_info_v2(dev, &m2);
        if (rc == NVML_RC_SUCCESS) {
            if (m2.total > 0) {
                map_put(env, &info, "vram_total_bytes", enif_make_uint64(env, (uint64_t)m2.total));
            }
        } else if (nvml_is_benign_unsupported(rc)) {
            try_mem_v1 = 1;
        } else {
            nvml_note_err(rc, &partial);
        }
    } else {
        try_mem_v1 = 1;
    }
    if (try_mem_v1 && tbl->get_memory_info) {
        nvml_memory_t m1;
        memset(&m1, 0, sizeof(m1));
        nvml_rc_t rc = tbl->get_memory_info(dev, &m1);
        if (rc == NVML_RC_SUCCESS) {
            if (m1.total > 0) {
                map_put(env, &info, "vram_total_bytes", enif_make_uint64(env, (uint64_t)m1.total));
            }
        } else {
            nvml_note_err(rc, &partial);
        }
    }

    if (tbl->get_cuda_compute_capability) {
        int maj = 0, min = 0;
        nvml_rc_t rc = tbl->get_cuda_compute_capability(dev, &maj, &min);
        if (rc == NVML_RC_SUCCESS) {
            if (maj >= 1 && min >= 0) {
                map_put(env, &info, "cc_major", enif_make_int(env, maj));
                map_put(env, &info, "cc_minor", enif_make_int(env, min));
            }
        } else {
            nvml_note_err(rc, &partial);
        }
    }

    if (tbl->get_architecture) {
        unsigned int arch = 0;
        nvml_rc_t rc = tbl->get_architecture(dev, &arch);
        if (rc == NVML_RC_SUCCESS) {
            if (arch != 0xffffffffu) {
                map_put(env, &info, "arch_enum", enif_make_uint(env, arch));
            }
        } else {
            nvml_note_err(rc, &partial);
        }
    }

    if (tbl->get_num_gpu_cores) {
        unsigned int cores = 0;
        nvml_rc_t rc = tbl->get_num_gpu_cores(dev, &cores);
        if (rc == NVML_RC_SUCCESS) {
            if (cores > 0) {
                map_put(env, &info, "gpu_cores", enif_make_uint(env, cores));
            }
        } else {
            nvml_note_err(rc, &partial);
        }
    }

    if (tbl->get_max_clock_info) {
        unsigned int sm_mhz = 0;
        nvml_rc_t rc = tbl->get_max_clock_info(dev, NVML_CLOCK_SM_ID, &sm_mhz);
        if (rc == NVML_RC_SUCCESS) {
            if (sm_mhz > 0) {
                map_put(env, &info, "max_clock_sm_mhz", enif_make_uint(env, sm_mhz));
            }
        } else {
            nvml_note_err(rc, &partial);
        }

        unsigned int mem_mhz = 0;
        rc = tbl->get_max_clock_info(dev, NVML_CLOCK_MEM_ID, &mem_mhz);
        if (rc == NVML_RC_SUCCESS) {
            if (mem_mhz > 0) {
                map_put(env, &info, "max_clock_mem_mhz", enif_make_uint(env, mem_mhz));
            }
        } else {
            nvml_note_err(rc, &partial);
        }
    }

    if (tbl->get_gpu_max_pcie_link_gen) {
        unsigned int gen = 0;
        nvml_rc_t rc = tbl->get_gpu_max_pcie_link_gen(dev, &gen);
        if (rc == NVML_RC_SUCCESS) {
            if (gen > 0) {
                map_put(env, &info, "pcie_device_max_gen", enif_make_uint(env, gen));
            }
        } else {
            nvml_note_err(rc, &partial);
        }
    }

    if (tbl->get_max_pcie_link_gen) {
        unsigned int gen = 0;
        nvml_rc_t rc = tbl->get_max_pcie_link_gen(dev, &gen);
        if (rc == NVML_RC_SUCCESS) {
            if (gen > 0) {
                map_put(env, &info, "pcie_system_max_gen", enif_make_uint(env, gen));
            }
        } else {
            nvml_note_err(rc, &partial);
        }
    }

    if (tbl->get_max_pcie_link_width) {
        unsigned int w = 0;
        nvml_rc_t rc = tbl->get_max_pcie_link_width(dev, &w);
        if (rc == NVML_RC_SUCCESS) {
            if (is_valid_pci_link_width((uint64_t)w)) {
                map_put(env, &info, "pcie_system_max_width", enif_make_uint(env, w));
            }
        } else {
            nvml_note_err(rc, &partial);
        }
    }

    if (tbl->get_power_default_limit) {
        unsigned int mw = 0;
        nvml_rc_t rc = tbl->get_power_default_limit(dev, &mw);
        if (rc == NVML_RC_SUCCESS) {
            if (mw > 0) {
                map_put(env, &info, "power_limit_default_mw", enif_make_uint(env, mw));
            }
        } else {
            nvml_note_err(rc, &partial);
        }
    }

    if (tbl->get_enforced_power_limit) {
        unsigned int mw = 0;
        nvml_rc_t rc = tbl->get_enforced_power_limit(dev, &mw);
        if (rc == NVML_RC_SUCCESS) {
            if (mw > 0) {
                map_put(env, &info, "power_limit_enforced_mw", enif_make_uint(env, mw));
            }
        } else {
            nvml_note_err(rc, &partial);
        }
    }

    if (tbl->get_mig_mode) {
        unsigned int cur = 0, pend = 0;
        nvml_rc_t rc = tbl->get_mig_mode(dev, &cur, &pend);
        if (rc == NVML_RC_SUCCESS) {
            if (cur == 0u || cur == 1u) {
                map_put(env, &info, "mig_mode", enif_make_uint(env, cur));
            }
        } else {
            nvml_note_err(rc, &partial);
        }
    }

    if (tbl->get_ecc_mode) {
        unsigned int cur = 0, pend = 0;
        nvml_rc_t rc = tbl->get_ecc_mode(dev, &cur, &pend);
        if (rc == NVML_RC_SUCCESS) {
            if (cur == 0u || cur == 1u) {
                map_put(env, &info, "ecc_mode", enif_make_uint(env, cur));
            }
        } else {
            nvml_note_err(rc, &partial);
        }
    }

    if (tbl->get_field_values) {
        nvml_field_value_t fv;
        memset(&fv, 0, sizeof(fv));
        fv.fieldId = NVML_FI_DEV_NVLINK_LINK_COUNT;
        fv.scopeId = 0u;
        nvml_rc_t rc = tbl->get_field_values(dev, 1, &fv);
        if (rc == NVML_RC_SUCCESS) {
            if (fv.nvmlReturn == NVML_RC_SUCCESS) {
                uint64_t link_cnt = 0;
                if (nvml_field_value_to_u64(&fv, &link_cnt) && link_cnt > 0) {
                    map_put(env, &info, "nvlink_max_links", enif_make_uint64(env, link_cnt));
                    if (link_cnt <= NVML_MAX_NVLINK_QUERY && tbl->get_nvlink_state) {
                        unsigned int max_links = (unsigned int)link_cnt;
                        unsigned int active_links = 0;
                        int all_ok = 1;
                        for (unsigned int link = 0; link < max_links; link++) {
                            unsigned int is_active = 0;
                            nvml_rc_t lrc = tbl->get_nvlink_state(dev, link, &is_active);
                            if (lrc == NVML_RC_SUCCESS) {
                                if (is_active == 1u) active_links++;
                            } else {
                                all_ok = 0;
                                nvml_note_err(lrc, &partial);
                            }
                        }
                        if (all_ok) {
                            map_put(env, &info, "nvlink_active_links", enif_make_uint(env, active_links));
                        }
                    }
                }
            } else {
                nvml_note_err(fv.nvmlReturn, &partial);
            }
        } else {
            nvml_note_err(rc, &partial);
        }
    }

    *partial_out = partial;
    return info;
}

#endif /* SILICO_GPU_HAS_NVML */

static ERL_NIF_TERM nif_nvml_query(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    if (argc != 1) return enif_make_badarg(env);

    char slots[NVML_MAX_SLOTS][NVML_MAX_SLOT_LEN + 1];
    ERL_NIF_TERM slot_terms[NVML_MAX_SLOTS];
    unsigned int len = 0;
    ERL_NIF_TERM cur = argv[0];
    ERL_NIF_TERM head, tail;
    while (enif_get_list_cell(env, cur, &head, &tail)) {
        if (len >= NVML_MAX_SLOTS) {
            return enif_make_badarg(env);
        }
        ErlNifBinary bin;
        if (!enif_inspect_binary(env, head, &bin) ||
            bin.size == 0 || bin.size > NVML_MAX_SLOT_LEN) {
            return enif_make_badarg(env);
        }
        memcpy(slots[len], bin.data, bin.size);
        slots[len][bin.size] = '\0';
        if (memchr(slots[len], '\0', bin.size) != NULL ||
            !is_pci_bdf_name(slots[len])) {
            return enif_make_badarg(env);
        }
        slot_terms[len] = head;
        len++;
        cur = tail;
    }
    if (!enif_is_empty_list(env, cur)) {
        return enif_make_badarg(env);
    }

    ERL_NIF_TERM result = enif_make_new_map(env);
    ERL_NIF_TERM dev_map = enif_make_new_map(env);
    ERL_NIF_TERM warnings = enif_make_list(env, 0);

    if (len == 0) {
        map_put(env, &result, "devices", dev_map);
        map_put(env, &result, "warnings", warnings);
        return enif_make_tuple2(env, enif_make_atom(env, "ok"), result);
    }

#if defined(SILICO_GPU_HAS_NVML)
    SilicoNvmlState *state = (SilicoNvmlState *)enif_priv_data(env);
    if (!silico_nvml_state_valid(state)) {
        warnings = enif_make_list_cell(env, make_bin(env, "nvml_unavailable:not_initialized"), warnings);
        map_put(env, &result, "devices", dev_map);
        map_put(env, &result, "warnings", warnings);
        return enif_make_tuple2(env, enif_make_atom(env, "ok"), result);
    }

    if (pthread_mutex_trylock(&state->session_mutex) != 0) {
        warnings = enif_make_list_cell(env, make_bin(env, "nvml_unavailable:busy"), warnings);
        map_put(env, &result, "devices", dev_map);
        map_put(env, &result, "warnings", warnings);
        return enif_make_tuple2(env, enif_make_atom(env, "ok"), result);
    }

    NvmlTable tbl;
    memset(&tbl, 0, sizeof(tbl));
    const char *load_warn = NULL;
    if (!ensure_nvml_loaded(state, &tbl, &load_warn)) {
        pthread_mutex_unlock(&state->session_mutex);
        warnings = enif_make_list_cell(env, make_bin(env, load_warn), warnings);
        map_put(env, &result, "devices", dev_map);
        map_put(env, &result, "warnings", warnings);
        return enif_make_tuple2(env, enif_make_atom(env, "ok"), result);
    }

    nvml_rc_t init_rc = tbl.init_v2();
    if (init_rc != NVML_RC_SUCCESS) {
        pthread_mutex_unlock(&state->session_mutex);
        char rc_name[48];
        char wbuf[96];
        format_nvml_rc_name(init_rc, rc_name, sizeof(rc_name));
        snprintf(wbuf, sizeof(wbuf), "nvml_init_failed:%.47s", rc_name);
        warnings = enif_make_list_cell(env, make_bin(env, wbuf), warnings);
        map_put(env, &result, "devices", dev_map);
        map_put(env, &result, "warnings", warnings);
        return enif_make_tuple2(env, enif_make_atom(env, "ok"), result);
    }

    if (tbl.system_get_cuda_driver_version_v2) {
        int cuda_ver = 0;
        nvml_rc_t crc = tbl.system_get_cuda_driver_version_v2(&cuda_ver);
        if (crc == NVML_RC_SUCCESS) {
            if (cuda_ver > 0) {
                map_put(env, &result, "cuda_driver_version", enif_make_int(env, cuda_ver));
            }
        } else if (!nvml_is_benign_unsupported(crc)) {
            warnings = enif_make_list_cell(env, make_bin(env, "nvml_partial:cuda_driver"), warnings);
        }
    }

    for (unsigned int i = 0; i < len; i++) {
        nvml_dev_t dev = NULL;
        nvml_rc_t hrc = tbl.get_handle_by_pci_bus_id_v2(slots[i], &dev);
        if (hrc != NVML_RC_SUCCESS || !dev) {
            char rc_name[48];
            char wbuf[128];
            format_nvml_rc_name(hrc == NVML_RC_SUCCESS ? NVML_RC_NOT_FOUND : hrc, rc_name, sizeof(rc_name));
            snprintf(wbuf, sizeof(wbuf), "nvml_device_failed:%.31s:%.47s", slots[i], rc_name);
            warnings = enif_make_list_cell(env, make_bin(env, wbuf), warnings);
            continue;
        }
        int partial = 0;
        ERL_NIF_TERM info = query_nvml_device(env, &tbl, dev, &partial);
        ERL_NIF_TERM next_map;
        if (enif_make_map_put(env, dev_map, slot_terms[i], info, &next_map)) {
            dev_map = next_map;
        }
        if (partial) {
            char wbuf[96];
            snprintf(wbuf, sizeof(wbuf), "nvml_partial:%.31s", slots[i]);
            warnings = enif_make_list_cell(env, make_bin(env, wbuf), warnings);
        }
    }

    nvml_rc_t shut_rc = tbl.shutdown();
    pthread_mutex_unlock(&state->session_mutex);

    if (shut_rc != NVML_RC_SUCCESS) {
        char rc_name[48];
        char wbuf[96];
        format_nvml_rc_name(shut_rc, rc_name, sizeof(rc_name));
        snprintf(wbuf, sizeof(wbuf), "nvml_shutdown_failed:%.47s", rc_name);
        warnings = enif_make_list_cell(env, make_bin(env, wbuf), warnings);
    }

    map_put(env, &result, "devices", dev_map);
    map_put(env, &result, "warnings", warnings);
    return enif_make_tuple2(env, enif_make_atom(env, "ok"), result);
#else
    (void)slots;
    (void)slot_terms;
#if defined(__linux__) && !defined(__ANDROID__)
    warnings = enif_make_list_cell(env, make_bin(env, "nvml_unavailable:unsupported_arch"), warnings);
#else
    warnings = enif_make_list_cell(env, make_bin(env, "nvml_unavailable:unsupported_os"), warnings);
#endif
    map_put(env, &result, "devices", dev_map);
    map_put(env, &result, "warnings", warnings);
    return enif_make_tuple2(env, enif_make_atom(env, "ok"), result);
#endif
}

/* ---------------- Opt-In Read-Only Linux/Android Vulkan 1.1+ Probe ---------------- */

#if defined(SILICO_GPU_HAS_VULKAN)

#define SG_VK_MAX_PHYSICAL_DEVICES 64u
#define SG_VK_MAX_EXTENSIONS       4096u

#define SG_VK_SUCCESS                     0
#define SG_VK_INCOMPLETE                  5
#define SG_VK_ERROR_OUT_OF_HOST_MEMORY    (-1)
#define SG_VK_ERROR_INITIALIZATION_FAILED (-3)
#define SG_VK_ERROR_LAYER_NOT_PRESENT     (-6)
#define SG_VK_ERROR_EXTENSION_NOT_PRESENT (-7)
#define SG_VK_ERROR_INCOMPATIBLE_DRIVER   (-9)

#define SG_VK_MAKE_API_VERSION(maj, min, pat) \
    (((uint32_t)(maj) << 22) | ((uint32_t)(min) << 12) | (uint32_t)(pat))
#define SG_VK_API_VERSION_1_0 SG_VK_MAKE_API_VERSION(1, 0, 0)
#define SG_VK_API_VERSION_1_1 SG_VK_MAKE_API_VERSION(1, 1, 0)
#define SG_VK_API_VERSION_1_2 SG_VK_MAKE_API_VERSION(1, 2, 0)
#define SG_VK_API_VERSION_1_3 SG_VK_MAKE_API_VERSION(1, 3, 0)

#define SG_VK_STYPE_APPLICATION_INFO                  0
#define SG_VK_STYPE_INSTANCE_CREATE_INFO              1
#define SG_VK_STYPE_PHYSICAL_DEVICE_FEATURES_2        1000059000
#define SG_VK_STYPE_PHYSICAL_DEVICE_PROPERTIES_2      1000059001
#define SG_VK_STYPE_SUBGROUP_PROPERTIES               1000094000
#define SG_VK_STYPE_DRIVER_PROPERTIES                 1000196000
#define SG_VK_STYPE_PCI_BUS_INFO_PROPERTIES_EXT       1000212000
#define SG_VK_STYPE_SUBGROUP_SIZE_CONTROL_PROPERTIES  1000225000
#define SG_VK_STYPE_SHADER_FLOAT16_INT8_FEATURES      1000082000
#define SG_VK_STYPE_BUFFER_DEVICE_ADDRESS_FEATURES    1000257000
#define SG_VK_STYPE_RAY_QUERY_FEATURES_KHR            1000348013
#define SG_VK_STYPE_RAY_TRACING_PIPELINE_FEATURES_KHR 1000347000
#define SG_VK_STYPE_ACCEL_STRUCTURE_FEATURES_KHR      1000150013
#define SG_VK_STYPE_COOPERATIVE_MATRIX_FEATURES_KHR   1000506000
#define SG_VK_STYPE_MESH_SHADER_FEATURES_EXT          1000328000

typedef int32_t sg_vk_result_t;
typedef struct sg_vk_instance_s *sg_vk_instance_t;
typedef struct sg_vk_phys_dev_s *sg_vk_phys_dev_t;
typedef void (*sg_vk_void_fn)(void);

typedef struct {
    int32_t sType;
    const void *pNext;
    const char *pApplicationName;
    uint32_t applicationVersion;
    const char *pEngineName;
    uint32_t engineVersion;
    uint32_t apiVersion;
} sg_vk_app_info_t;

typedef struct {
    int32_t sType;
    const void *pNext;
    uint32_t flags;
    const sg_vk_app_info_t *pApplicationInfo;
    uint32_t enabledLayerCount;
    const char *const *ppEnabledLayerNames;
    uint32_t enabledExtensionCount;
    const char *const *ppEnabledExtensionNames;
} sg_vk_instance_create_info_t;

typedef struct {
    char extensionName[256];
    uint32_t specVersion;
} sg_vk_ext_props_t;

typedef struct {
    uint32_t apiVersion;
    uint32_t driverVersion;
    uint32_t vendorID;
    uint32_t deviceID;
    uint32_t deviceType;
    char deviceName[256];
    uint8_t pipelineCacheUUID[16];
    union {
        uint64_t align_u64;
        uint8_t raw[504];
    } limits;
    uint32_t sparseProperties[5];
} sg_vk_phys_props_t;

typedef struct {
    int32_t sType;
    void *pNext;
    sg_vk_phys_props_t properties;
} sg_vk_phys_props2_t;

typedef struct {
    uint32_t features[55];
} sg_vk_phys_feats_t;

typedef struct {
    int32_t sType;
    void *pNext;
    sg_vk_phys_feats_t features;
} sg_vk_phys_feats2_t;

typedef struct {
    int32_t sType;
    void *pNext;
    uint32_t subgroupSize;
    uint32_t supportedStages;
    uint32_t supportedOperations;
    uint32_t quadOperationsInAllStages;
} sg_vk_subgroup_props_t;

typedef struct {
    int32_t sType;
    void *pNext;
    uint32_t minSubgroupSize;
    uint32_t maxSubgroupSize;
    uint32_t maxComputeWorkgroupSubgroups;
    uint32_t requiredSubgroupSizeStages;
} sg_vk_subgroup_size_ctrl_props_t;

typedef struct {
    int32_t sType;
    void *pNext;
    uint32_t driverID;
    char driverName[256];
    char driverInfo[256];
    uint8_t conformanceVersion[4];
} sg_vk_driver_props_t;

typedef struct {
    int32_t sType;
    void *pNext;
    uint32_t pciDomain;
    uint32_t pciBus;
    uint32_t pciDevice;
    uint32_t pciFunction;
} sg_vk_pci_bus_info_props_t;

typedef struct {
    int32_t sType;
    void *pNext;
    uint32_t shaderFloat16;
    uint32_t shaderInt8;
} sg_vk_float16_int8_feats_t;

typedef struct {
    int32_t sType;
    void *pNext;
    uint32_t bufferDeviceAddress;
    uint32_t bufferDeviceAddressCaptureReplay;
    uint32_t bufferDeviceAddressMultiDevice;
} sg_vk_bda_feats_t;

typedef struct {
    int32_t sType;
    void *pNext;
    uint32_t rayQuery;
} sg_vk_ray_query_feats_t;

typedef struct {
    int32_t sType;
    void *pNext;
    uint32_t rayTracingPipeline;
    uint32_t rayTracingPipelineShaderGroupHandleCaptureReplay;
    uint32_t rayTracingPipelineShaderGroupHandleCaptureReplayMixed;
    uint32_t rayTracingPipelineTraceRaysIndirect;
    uint32_t rayTraversalPrimitiveCulling;
} sg_vk_rt_pipeline_feats_t;

typedef struct {
    int32_t sType;
    void *pNext;
    uint32_t accelerationStructure;
    uint32_t accelerationStructureCaptureReplay;
    uint32_t accelerationStructureIndirectBuild;
    uint32_t accelerationStructureHostCommands;
    uint32_t descriptorBindingAccelerationStructureUpdateAfterBind;
} sg_vk_accel_struct_feats_t;

typedef struct {
    int32_t sType;
    void *pNext;
    uint32_t cooperativeMatrix;
    uint32_t cooperativeMatrixRobustBufferAccess;
} sg_vk_coop_matrix_feats_t;

typedef struct {
    int32_t sType;
    void *pNext;
    uint32_t taskShader;
    uint32_t meshShader;
    uint32_t multiviewMeshShader;
    uint32_t primitiveFragmentShadingRateMeshShader;
    uint32_t meshShaderQueries;
} sg_vk_mesh_shader_feats_t;

#if defined(__LP64__)
_Static_assert(sizeof(sg_vk_app_info_t) == 48, "VkApplicationInfo LP64 size");
_Static_assert(offsetof(sg_vk_app_info_t, apiVersion) == 44, "VkApplicationInfo.apiVersion offset");
_Static_assert(sizeof(sg_vk_instance_create_info_t) == 64, "VkInstanceCreateInfo LP64 size");
_Static_assert(sizeof(sg_vk_ext_props_t) == 260, "VkExtensionProperties size");
_Static_assert(sizeof(sg_vk_phys_props_t) == 824, "VkPhysicalDeviceProperties LP64 size");
_Static_assert(offsetof(sg_vk_phys_props_t, limits) == 296, "VkPhysicalDeviceProperties.limits offset");
_Static_assert(sizeof(sg_vk_phys_props2_t) == 840, "VkPhysicalDeviceProperties2 LP64 size");
_Static_assert(offsetof(sg_vk_phys_props2_t, properties) == 16, "VkPhysicalDeviceProperties2.properties offset");
_Static_assert(sizeof(sg_vk_phys_feats_t) == 220, "VkPhysicalDeviceFeatures size");
_Static_assert(sizeof(sg_vk_phys_feats2_t) == 240, "VkPhysicalDeviceFeatures2 LP64 size");
_Static_assert(offsetof(sg_vk_phys_feats2_t, features) == 16, "VkPhysicalDeviceFeatures2.features offset");
_Static_assert(sizeof(sg_vk_subgroup_props_t) == 32, "VkPhysicalDeviceSubgroupProperties LP64 size");
_Static_assert(sizeof(sg_vk_subgroup_size_ctrl_props_t) == 32, "VkPhysicalDeviceSubgroupSizeControlProperties LP64 size");
_Static_assert(sizeof(sg_vk_driver_props_t) == 536, "VkPhysicalDeviceDriverProperties LP64 size");
_Static_assert(offsetof(sg_vk_driver_props_t, driverName) == 20, "VkPhysicalDeviceDriverProperties.driverName offset");
_Static_assert(offsetof(sg_vk_driver_props_t, driverInfo) == 276, "VkPhysicalDeviceDriverProperties.driverInfo offset");
_Static_assert(sizeof(sg_vk_pci_bus_info_props_t) == 32, "VkPhysicalDevicePCIBusInfoPropertiesEXT LP64 size");
_Static_assert(sizeof(sg_vk_float16_int8_feats_t) == 24, "VkPhysicalDeviceShaderFloat16Int8Features LP64 size");
_Static_assert(sizeof(sg_vk_bda_feats_t) == 32, "VkPhysicalDeviceBufferDeviceAddressFeatures LP64 size");
_Static_assert(sizeof(sg_vk_ray_query_feats_t) == 24, "VkPhysicalDeviceRayQueryFeaturesKHR LP64 size");
_Static_assert(sizeof(sg_vk_rt_pipeline_feats_t) == 40, "VkPhysicalDeviceRayTracingPipelineFeaturesKHR LP64 size");
_Static_assert(sizeof(sg_vk_accel_struct_feats_t) == 40, "VkPhysicalDeviceAccelerationStructureFeaturesKHR LP64 size");
_Static_assert(sizeof(sg_vk_coop_matrix_feats_t) == 24, "VkPhysicalDeviceCooperativeMatrixFeaturesKHR LP64 size");
_Static_assert(sizeof(sg_vk_mesh_shader_feats_t) == 40, "VkPhysicalDeviceMeshShaderFeaturesEXT LP64 size");
_Static_assert(offsetof(sg_vk_mesh_shader_feats_t, meshShader) == 20, "VkPhysicalDeviceMeshShaderFeaturesEXT.meshShader offset");
#endif

#define SG_VK_LIMIT_OFF_MAX_PUSH_CONSTANTS_SIZE      32u
#define SG_VK_LIMIT_OFF_MAX_COMPUTE_SHARED_MEM_SIZE  216u
#define SG_VK_FEAT_IDX_TEXTURE_COMPRESSION_ASTC_LDR  21u
#define SG_VK_FEAT_IDX_TEXTURE_COMPRESSION_BC        22u
#define SG_VK_FEAT_IDX_SHADER_INT64                  40u

typedef sg_vk_void_fn (*sg_vk_get_instance_proc_addr_fn)(sg_vk_instance_t, const char *);
typedef sg_vk_result_t (*sg_vk_enumerate_instance_version_fn)(uint32_t *);
typedef sg_vk_result_t (*sg_vk_create_instance_fn)(const sg_vk_instance_create_info_t *, const void *, sg_vk_instance_t *);
typedef void (*sg_vk_destroy_instance_fn)(sg_vk_instance_t, const void *);
typedef sg_vk_result_t (*sg_vk_enumerate_phys_devs_fn)(sg_vk_instance_t, uint32_t *, sg_vk_phys_dev_t *);
typedef void (*sg_vk_get_phys_props_fn)(sg_vk_phys_dev_t, sg_vk_phys_props_t *);
typedef void (*sg_vk_get_phys_feats_fn)(sg_vk_phys_dev_t, sg_vk_phys_feats_t *);
typedef void (*sg_vk_get_phys_props2_fn)(sg_vk_phys_dev_t, sg_vk_phys_props2_t *);
typedef void (*sg_vk_get_phys_feats2_fn)(sg_vk_phys_dev_t, sg_vk_phys_feats2_t *);
typedef sg_vk_result_t (*sg_vk_enum_dev_exts_fn)(sg_vk_phys_dev_t, const char *, uint32_t *, sg_vk_ext_props_t *);

static void load_vk_proc(
    sg_vk_get_instance_proc_addr_fn get_proc,
    sg_vk_instance_t inst,
    const char *name,
    void *dst_fn_ptr
) {
    sg_vk_void_fn fn = get_proc(inst, name);
    memcpy(dst_fn_ptr, &fn, sizeof(fn));
}

static const char *vk_device_type_str(uint32_t dtype) {
    switch (dtype) {
        case 1u: return "integrated";
        case 2u: return "discrete";
        case 3u: return "virtual";
        case 4u: return "cpu";
        default: return "other";
    }
}

static void format_vk_rc_name(sg_vk_result_t rc, char *buf, size_t cap) {
    switch (rc) {
        case SG_VK_ERROR_OUT_OF_HOST_MEMORY: snprintf(buf, cap, "out_of_host_memory"); break;
        case SG_VK_ERROR_INITIALIZATION_FAILED: snprintf(buf, cap, "initialization_failed"); break;
        case SG_VK_ERROR_LAYER_NOT_PRESENT: snprintf(buf, cap, "layer_not_present"); break;
        case SG_VK_ERROR_EXTENSION_NOT_PRESENT: snprintf(buf, cap, "extension_not_present"); break;
        case SG_VK_ERROR_INCOMPATIBLE_DRIVER: snprintf(buf, cap, "incompatible_driver"); break;
        default: snprintf(buf, cap, "error_%d", (int)rc); break;
    }
}

static size_t bounded_cstr_len(const char *s, size_t cap) {
    size_t n = 0;
    while (n < cap && s[n] != '\0') n++;
    return n;
}

static ERL_NIF_TERM query_vulkan_physical_device(
    ErlNifEnv *env,
    sg_vk_phys_dev_t pdev,
    sg_vk_get_phys_props_fn get_props,
    sg_vk_get_phys_feats_fn get_feats,
    sg_vk_get_phys_props2_fn get_props2,
    sg_vk_get_phys_feats2_fn get_feats2,
    sg_vk_enum_dev_exts_fn enum_exts
) {
    sg_vk_phys_props_t base_props;
    memset(&base_props, 0, sizeof(base_props));
    get_props(pdev, &base_props);

    sg_vk_phys_feats_t base_feats;
    memset(&base_feats, 0, sizeof(base_feats));
    get_feats(pdev, &base_feats);

    uint32_t api_ver = base_props.apiVersion;
    uint32_t api_maj = (api_ver >> 22) & 0x7fu;
    uint32_t api_min = (api_ver >> 12) & 0x3ffu;
    uint32_t api_pat = api_ver & 0xfffu;

    int has_pci_bus_info = 0;
    int has_driver_props = (api_ver >= SG_VK_API_VERSION_1_2);
    int has_subgroup_size_ctrl = (api_ver >= SG_VK_API_VERSION_1_3);
    int has_fp16_int8 = (api_ver >= SG_VK_API_VERSION_1_2);
    int has_bda = (api_ver >= SG_VK_API_VERSION_1_2);
    int has_ray_query = 0;
    int has_rt_pipeline = 0;
    int has_accel_struct = 0;
    int has_coop_matrix = 0;
    int has_mesh_shader = 0;

    if (enum_exts) {
        uint32_t ext_cnt = 0;
        if (enum_exts(pdev, NULL, &ext_cnt, NULL) == SG_VK_SUCCESS && ext_cnt > 0) {
            if (ext_cnt > SG_VK_MAX_EXTENSIONS) ext_cnt = SG_VK_MAX_EXTENSIONS;
            sg_vk_ext_props_t *exts = (sg_vk_ext_props_t *)calloc(ext_cnt, sizeof(sg_vk_ext_props_t));
            if (exts) {
                sg_vk_result_t erc = enum_exts(pdev, NULL, &ext_cnt, exts);
                if (erc == SG_VK_SUCCESS || erc == SG_VK_INCOMPLETE) {
                    for (uint32_t i = 0; i < ext_cnt; i++) {
                        exts[i].extensionName[255] = '\0';
                        const char *en = exts[i].extensionName;
                        if (strcmp(en, "VK_EXT_pci_bus_info") == 0) has_pci_bus_info = 1;
                        else if (strcmp(en, "VK_KHR_driver_properties") == 0) has_driver_props = 1;
                        else if (strcmp(en, "VK_EXT_subgroup_size_control") == 0) has_subgroup_size_ctrl = 1;
                        else if (strcmp(en, "VK_KHR_shader_float16_int8") == 0) has_fp16_int8 = 1;
                        else if (strcmp(en, "VK_KHR_buffer_device_address") == 0) has_bda = 1;
                        else if (strcmp(en, "VK_KHR_ray_query") == 0) has_ray_query = 1;
                        else if (strcmp(en, "VK_KHR_ray_tracing_pipeline") == 0) has_rt_pipeline = 1;
                        else if (strcmp(en, "VK_KHR_acceleration_structure") == 0) has_accel_struct = 1;
                        else if (strcmp(en, "VK_KHR_cooperative_matrix") == 0) has_coop_matrix = 1;
                        else if (strcmp(en, "VK_EXT_mesh_shader") == 0) has_mesh_shader = 1;
                    }
                }
                free(exts);
            }
        }
    }

    sg_vk_subgroup_props_t sub_props;
    memset(&sub_props, 0, sizeof(sub_props));
    sg_vk_subgroup_size_ctrl_props_t sub_ctrl_props;
    memset(&sub_ctrl_props, 0, sizeof(sub_ctrl_props));
    sg_vk_driver_props_t drv_props;
    memset(&drv_props, 0, sizeof(drv_props));
    sg_vk_pci_bus_info_props_t pci_props;
    memset(&pci_props, 0, sizeof(pci_props));

    int queried_props2 = 0;
    if (get_props2 && api_ver >= SG_VK_API_VERSION_1_1) {
        sg_vk_phys_props2_t props2;
        memset(&props2, 0, sizeof(props2));
        props2.sType = SG_VK_STYPE_PHYSICAL_DEVICE_PROPERTIES_2;
        void *pnext = NULL;

        sub_props.sType = SG_VK_STYPE_SUBGROUP_PROPERTIES;
        sub_props.pNext = pnext;
        pnext = &sub_props;

        if (has_subgroup_size_ctrl) {
            sub_ctrl_props.sType = SG_VK_STYPE_SUBGROUP_SIZE_CONTROL_PROPERTIES;
            sub_ctrl_props.pNext = pnext;
            pnext = &sub_ctrl_props;
        }
        if (has_driver_props) {
            drv_props.sType = SG_VK_STYPE_DRIVER_PROPERTIES;
            drv_props.pNext = pnext;
            pnext = &drv_props;
        }
        if (has_pci_bus_info) {
            pci_props.sType = SG_VK_STYPE_PCI_BUS_INFO_PROPERTIES_EXT;
            pci_props.pNext = pnext;
            pnext = &pci_props;
        }
        props2.pNext = pnext;
        get_props2(pdev, &props2);
        queried_props2 = 1;
    }

    sg_vk_float16_int8_feats_t fp16_feats;
    memset(&fp16_feats, 0, sizeof(fp16_feats));
    sg_vk_bda_feats_t bda_feats;
    memset(&bda_feats, 0, sizeof(bda_feats));
    sg_vk_ray_query_feats_t rq_feats;
    memset(&rq_feats, 0, sizeof(rq_feats));
    sg_vk_rt_pipeline_feats_t rtp_feats;
    memset(&rtp_feats, 0, sizeof(rtp_feats));
    sg_vk_accel_struct_feats_t as_feats;
    memset(&as_feats, 0, sizeof(as_feats));
    sg_vk_coop_matrix_feats_t cm_feats;
    memset(&cm_feats, 0, sizeof(cm_feats));
    sg_vk_mesh_shader_feats_t ms_feats;
    memset(&ms_feats, 0, sizeof(ms_feats));

    if (get_feats2 && api_ver >= SG_VK_API_VERSION_1_1) {
        sg_vk_phys_feats2_t feats2;
        memset(&feats2, 0, sizeof(feats2));
        feats2.sType = SG_VK_STYPE_PHYSICAL_DEVICE_FEATURES_2;
        void *pnext = NULL;

        if (has_fp16_int8) {
            fp16_feats.sType = SG_VK_STYPE_SHADER_FLOAT16_INT8_FEATURES;
            fp16_feats.pNext = pnext;
            pnext = &fp16_feats;
        }
        if (has_bda) {
            bda_feats.sType = SG_VK_STYPE_BUFFER_DEVICE_ADDRESS_FEATURES;
            bda_feats.pNext = pnext;
            pnext = &bda_feats;
        }
        if (has_ray_query) {
            rq_feats.sType = SG_VK_STYPE_RAY_QUERY_FEATURES_KHR;
            rq_feats.pNext = pnext;
            pnext = &rq_feats;
        }
        if (has_rt_pipeline) {
            rtp_feats.sType = SG_VK_STYPE_RAY_TRACING_PIPELINE_FEATURES_KHR;
            rtp_feats.pNext = pnext;
            pnext = &rtp_feats;
        }
        if (has_accel_struct) {
            as_feats.sType = SG_VK_STYPE_ACCEL_STRUCTURE_FEATURES_KHR;
            as_feats.pNext = pnext;
            pnext = &as_feats;
        }
        if (has_coop_matrix) {
            cm_feats.sType = SG_VK_STYPE_COOPERATIVE_MATRIX_FEATURES_KHR;
            cm_feats.pNext = pnext;
            pnext = &cm_feats;
        }
        if (has_mesh_shader) {
            ms_feats.sType = SG_VK_STYPE_MESH_SHADER_FEATURES_EXT;
            ms_feats.pNext = pnext;
            pnext = &ms_feats;
        }
        feats2.pNext = pnext;
        get_feats2(pdev, &feats2);
    }

    ERL_NIF_TERM info = enif_make_new_map(env);

    char ver_buf[32];
    snprintf(ver_buf, sizeof(ver_buf), "%u.%u.%u", api_maj, api_min, api_pat);
    map_put(env, &info, "api_version", make_bin(env, ver_buf));
    map_put(env, &info, "vendor_id", enif_make_uint(env, base_props.vendorID));
    map_put(env, &info, "device_id", enif_make_uint(env, base_props.deviceID));
    map_put(env, &info, "device_type", make_bin(env, vk_device_type_str(base_props.deviceType)));

    size_t dname_len = bounded_cstr_len(base_props.deviceName, sizeof(base_props.deviceName));
    if (dname_len > 0) {
        map_put(env, &info, "device_name", make_bin_len(env, base_props.deviceName, dname_len));
    }

    if (queried_props2 && has_driver_props) {
        size_t dn_len = bounded_cstr_len(drv_props.driverName, sizeof(drv_props.driverName));
        if (dn_len > 0) {
            map_put(env, &info, "driver_name", make_bin_len(env, drv_props.driverName, dn_len));
        }
        size_t di_len = bounded_cstr_len(drv_props.driverInfo, sizeof(drv_props.driverInfo));
        if (di_len > 0) {
            map_put(env, &info, "driver_info", make_bin_len(env, drv_props.driverInfo, di_len));
        }
    }

    if (queried_props2 && has_pci_bus_info) {
        map_put(env, &info, "pci_domain", enif_make_uint(env, pci_props.pciDomain));
        map_put(env, &info, "pci_bus", enif_make_uint(env, pci_props.pciBus));
        map_put(env, &info, "pci_device", enif_make_uint(env, pci_props.pciDevice));
        map_put(env, &info, "pci_function", enif_make_uint(env, pci_props.pciFunction));
    }

    if (queried_props2 && sub_props.subgroupSize > 0) {
        map_put(env, &info, "subgroup_size", enif_make_uint(env, sub_props.subgroupSize));
    }
    if (queried_props2 && has_subgroup_size_ctrl) {
        if (sub_ctrl_props.minSubgroupSize > 0) {
            map_put(env, &info, "min_subgroup_size", enif_make_uint(env, sub_ctrl_props.minSubgroupSize));
        }
        if (sub_ctrl_props.maxSubgroupSize > 0) {
            map_put(env, &info, "max_subgroup_size", enif_make_uint(env, sub_ctrl_props.maxSubgroupSize));
        }
    }

    int bc_ok = base_feats.features[SG_VK_FEAT_IDX_TEXTURE_COMPRESSION_BC] != 0;
    int astc_ok = base_feats.features[SG_VK_FEAT_IDX_TEXTURE_COMPRESSION_ASTC_LDR] != 0;
    int int64_ok = base_feats.features[SG_VK_FEAT_IDX_SHADER_INT64] != 0;
    int fp16_ok = has_fp16_int8 && fp16_feats.shaderFloat16 != 0;
    int bda_ok = has_bda && bda_feats.bufferDeviceAddress != 0;
    int rq_ok = has_ray_query && rq_feats.rayQuery != 0;
    int rtp_ok = has_rt_pipeline && rtp_feats.rayTracingPipeline != 0;
    int as_ok = has_accel_struct && as_feats.accelerationStructure != 0;
    int cm_ok = has_coop_matrix && cm_feats.cooperativeMatrix != 0;
    int ms_ok = has_mesh_shader && ms_feats.meshShader != 0;

    map_put(env, &info, "ray_query", enif_make_atom(env, rq_ok ? "true" : "false"));
    map_put(env, &info, "ray_tracing_pipeline", enif_make_atom(env, rtp_ok ? "true" : "false"));
    map_put(env, &info, "acceleration_structure", enif_make_atom(env, as_ok ? "true" : "false"));
    map_put(env, &info, "bc_compression", enif_make_atom(env, bc_ok ? "true" : "false"));
    map_put(env, &info, "astc", enif_make_atom(env, astc_ok ? "true" : "false"));
    map_put(env, &info, "fp16", enif_make_atom(env, fp16_ok ? "true" : "false"));
    map_put(env, &info, "int64", enif_make_atom(env, int64_ok ? "true" : "false"));
    map_put(env, &info, "bda", enif_make_atom(env, bda_ok ? "true" : "false"));
    map_put(env, &info, "coop_matrix", enif_make_atom(env, cm_ok ? "true" : "false"));
    map_put(env, &info, "mesh_shader", enif_make_atom(env, ms_ok ? "true" : "false"));

    uint32_t max_shared = 0;
    uint32_t max_push = 0;
    memcpy(&max_shared, base_props.limits.raw + SG_VK_LIMIT_OFF_MAX_COMPUTE_SHARED_MEM_SIZE, sizeof(max_shared));
    memcpy(&max_push, base_props.limits.raw + SG_VK_LIMIT_OFF_MAX_PUSH_CONSTANTS_SIZE, sizeof(max_push));
    if (max_shared > 0) {
        map_put(env, &info, "max_shared_memory_bytes", enif_make_uint(env, max_shared));
    }
    if (max_push > 0) {
        map_put(env, &info, "max_push_constant_bytes", enif_make_uint(env, max_push));
    }

    return info;
}

#endif /* SILICO_GPU_HAS_VULKAN */

static ERL_NIF_TERM nif_vulkan_query(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    (void)argv;
    if (argc != 0) return enif_make_badarg(env);

    ERL_NIF_TERM result = enif_make_new_map(env);
    ERL_NIF_TERM devices = enif_make_list(env, 0);
    ERL_NIF_TERM warnings = enif_make_list(env, 0);

#if defined(SILICO_GPU_HAS_VULKAN)
    SilicoNifState *state = (SilicoNifState *)enif_priv_data(env);
    if (!silico_nif_state_valid(state)) {
        warnings = enif_make_list_cell(env, make_bin(env, "vulkan_unavailable:not_initialized"), warnings);
        map_put(env, &result, "devices", devices);
        map_put(env, &result, "warnings", warnings);
        return enif_make_tuple2(env, enif_make_atom(env, "ok"), result);
    }

    if (pthread_mutex_trylock(&state->vulkan_session_mutex) != 0) {
        warnings = enif_make_list_cell(env, make_bin(env, "vulkan_unavailable:busy"), warnings);
        map_put(env, &result, "devices", devices);
        map_put(env, &result, "warnings", warnings);
        return enif_make_tuple2(env, enif_make_atom(env, "ok"), result);
    }

    void *vk_handle = dlopen("libvulkan.so.1", RTLD_NOW | RTLD_LOCAL);
    if (!vk_handle) {
        pthread_mutex_unlock(&state->vulkan_session_mutex);
        warnings = enif_make_list_cell(env, make_bin(env, "vulkan_unavailable:dlopen_failed"), warnings);
        map_put(env, &result, "devices", devices);
        map_put(env, &result, "warnings", warnings);
        return enif_make_tuple2(env, enif_make_atom(env, "ok"), result);
    }

    sg_vk_get_instance_proc_addr_fn get_proc = NULL;
    load_dl_sym(vk_handle, "vkGetInstanceProcAddr", &get_proc);
    if (!get_proc) {
        dlclose(vk_handle);
        pthread_mutex_unlock(&state->vulkan_session_mutex);
        warnings = enif_make_list_cell(env, make_bin(env, "vulkan_unavailable:abi_mismatch"), warnings);
        map_put(env, &result, "devices", devices);
        map_put(env, &result, "warnings", warnings);
        return enif_make_tuple2(env, enif_make_atom(env, "ok"), result);
    }

    sg_vk_create_instance_fn create_inst = NULL;
    sg_vk_enumerate_instance_version_fn enum_ver = NULL;
    load_vk_proc(get_proc, NULL, "vkCreateInstance", &create_inst);
    load_vk_proc(get_proc, NULL, "vkEnumerateInstanceVersion", &enum_ver);
    if (!create_inst) {
        dlclose(vk_handle);
        pthread_mutex_unlock(&state->vulkan_session_mutex);
        warnings = enif_make_list_cell(env, make_bin(env, "vulkan_unavailable:abi_mismatch"), warnings);
        map_put(env, &result, "devices", devices);
        map_put(env, &result, "warnings", warnings);
        return enif_make_tuple2(env, enif_make_atom(env, "ok"), result);
    }

    uint32_t inst_api = SG_VK_API_VERSION_1_0;
    if (enum_ver) {
        uint32_t loader_ver = 0;
        if (enum_ver(&loader_ver) == SG_VK_SUCCESS && loader_ver >= SG_VK_API_VERSION_1_1) {
            inst_api = (loader_ver > SG_VK_API_VERSION_1_3) ? SG_VK_API_VERSION_1_3 : loader_ver;
        }
    }

    sg_vk_app_info_t app_info;
    memset(&app_info, 0, sizeof(app_info));
    app_info.sType = SG_VK_STYPE_APPLICATION_INFO;
    app_info.pApplicationName = "silico_gpu";
    app_info.applicationVersion = 1;
    app_info.apiVersion = inst_api;

    sg_vk_instance_create_info_t create_info;
    memset(&create_info, 0, sizeof(create_info));
    create_info.sType = SG_VK_STYPE_INSTANCE_CREATE_INFO;
    create_info.pApplicationInfo = &app_info;

    sg_vk_instance_t inst = NULL;
    sg_vk_result_t irc = create_inst(&create_info, NULL, &inst);
    if (irc != SG_VK_SUCCESS || !inst) {
        dlclose(vk_handle);
        pthread_mutex_unlock(&state->vulkan_session_mutex);
        char rc_name[48];
        char wbuf[96];
        format_vk_rc_name(irc, rc_name, sizeof(rc_name));
        snprintf(wbuf, sizeof(wbuf), "vulkan_init_failed:%.47s", rc_name);
        warnings = enif_make_list_cell(env, make_bin(env, wbuf), warnings);
        map_put(env, &result, "devices", devices);
        map_put(env, &result, "warnings", warnings);
        return enif_make_tuple2(env, enif_make_atom(env, "ok"), result);
    }

    sg_vk_destroy_instance_fn destroy_inst = NULL;
    sg_vk_enumerate_phys_devs_fn enum_phys = NULL;
    sg_vk_get_phys_props_fn get_props = NULL;
    sg_vk_get_phys_feats_fn get_feats = NULL;
    sg_vk_get_phys_props2_fn get_props2 = NULL;
    sg_vk_get_phys_feats2_fn get_feats2 = NULL;
    sg_vk_enum_dev_exts_fn enum_exts = NULL;

    load_vk_proc(get_proc, inst, "vkDestroyInstance", &destroy_inst);
    load_vk_proc(get_proc, inst, "vkEnumeratePhysicalDevices", &enum_phys);
    load_vk_proc(get_proc, inst, "vkGetPhysicalDeviceProperties", &get_props);
    load_vk_proc(get_proc, inst, "vkGetPhysicalDeviceFeatures", &get_feats);
    load_vk_proc(get_proc, inst, "vkGetPhysicalDeviceProperties2", &get_props2);
    if (!get_props2) load_vk_proc(get_proc, inst, "vkGetPhysicalDeviceProperties2KHR", &get_props2);
    load_vk_proc(get_proc, inst, "vkGetPhysicalDeviceFeatures2", &get_feats2);
    if (!get_feats2) load_vk_proc(get_proc, inst, "vkGetPhysicalDeviceFeatures2KHR", &get_feats2);
    load_vk_proc(get_proc, inst, "vkEnumerateDeviceExtensionProperties", &enum_exts);

    if (!enum_phys || !get_props || !get_feats) {
        if (destroy_inst) destroy_inst(inst, NULL);
        dlclose(vk_handle);
        pthread_mutex_unlock(&state->vulkan_session_mutex);
        warnings = enif_make_list_cell(env, make_bin(env, "vulkan_unavailable:abi_mismatch"), warnings);
        map_put(env, &result, "devices", devices);
        map_put(env, &result, "warnings", warnings);
        return enif_make_tuple2(env, enif_make_atom(env, "ok"), result);
    }

    uint32_t dev_cnt = 0;
    sg_vk_result_t erc = enum_phys(inst, &dev_cnt, NULL);
    if (erc == SG_VK_SUCCESS && dev_cnt > 0) {
        if (dev_cnt > SG_VK_MAX_PHYSICAL_DEVICES) dev_cnt = SG_VK_MAX_PHYSICAL_DEVICES;
        sg_vk_phys_dev_t phys[SG_VK_MAX_PHYSICAL_DEVICES];
        memset(phys, 0, sizeof(phys));
        erc = enum_phys(inst, &dev_cnt, phys);
        if (erc == SG_VK_SUCCESS || erc == SG_VK_INCOMPLETE) {
            ERL_NIF_TERM dev_terms[SG_VK_MAX_PHYSICAL_DEVICES];
            unsigned int out_cnt = 0;
            for (uint32_t i = 0; i < dev_cnt && out_cnt < SG_VK_MAX_PHYSICAL_DEVICES; i++) {
                if (!phys[i]) continue;
                dev_terms[out_cnt++] = query_vulkan_physical_device(
                    env, phys[i], get_props, get_feats, get_props2, get_feats2, enum_exts
                );
            }
            devices = enif_make_list_from_array(env, dev_terms, out_cnt);
        } else {
            char rc_name[48];
            char wbuf[96];
            format_vk_rc_name(erc, rc_name, sizeof(rc_name));
            snprintf(wbuf, sizeof(wbuf), "vulkan_enumerate_failed:%.47s", rc_name);
            warnings = enif_make_list_cell(env, make_bin(env, wbuf), warnings);
        }
    } else if (erc != SG_VK_SUCCESS) {
        char rc_name[48];
        char wbuf[96];
        format_vk_rc_name(erc, rc_name, sizeof(rc_name));
        snprintf(wbuf, sizeof(wbuf), "vulkan_enumerate_failed:%.47s", rc_name);
        warnings = enif_make_list_cell(env, make_bin(env, wbuf), warnings);
    }

    if (destroy_inst) destroy_inst(inst, NULL);
    dlclose(vk_handle);
    pthread_mutex_unlock(&state->vulkan_session_mutex);

    map_put(env, &result, "devices", devices);
    map_put(env, &result, "warnings", warnings);
    return enif_make_tuple2(env, enif_make_atom(env, "ok"), result);
#else
    warnings = enif_make_list_cell(env, make_bin(env, "vulkan_unavailable:unsupported_os"), warnings);
    map_put(env, &result, "devices", devices);
    map_put(env, &result, "warnings", warnings);
    return enif_make_tuple2(env, enif_make_atom(env, "ok"), result);
#endif
}

/* ---------------- Opt-In Read-Only macOS Metal Probe ---------------- */

#if defined(SILICO_GPU_HAS_METAL)

typedef void *(*sg_mtl_copy_all_devices_fn)(void);
typedef void *(*sg_objc_sel_reg_fn)(const char *);
typedef void *(*sg_objc_pool_push_fn)(void);
typedef void (*sg_objc_pool_pop_fn)(void *);
typedef size_t (*sg_objc_msg_usize_fn)(void *, void *);
typedef uint64_t (*sg_objc_msg_u64_fn)(void *, void *);
typedef void *(*sg_objc_msg_id_fn)(void *, void *);
typedef void *(*sg_objc_msg_id_usize_fn)(void *, void *, size_t);
typedef const char *(*sg_objc_msg_cstr_fn)(void *, void *);
typedef uint8_t (*sg_objc_msg_bool_fn)(void *, void *);
typedef uint8_t (*sg_objc_msg_bool_sel_fn)(void *, void *, void *);
typedef uint8_t (*sg_objc_msg_bool_iptr_fn)(void *, void *, intptr_t);

typedef struct {
    intptr_t id;
    const char *name;
} sg_mtl_family_entry_t;

static const sg_mtl_family_entry_t sg_mtl_families[] = {
    {1001, "apple1"},
    {1002, "apple2"},
    {1003, "apple3"},
    {1004, "apple4"},
    {1005, "apple5"},
    {1006, "apple6"},
    {1007, "apple7"},
    {1008, "apple8"},
    {1009, "apple9"},
    {1010, "apple10"},
    {1011, "apple11"},
    {2002, "mac2"},
    {3001, "common1"},
    {3002, "common2"},
    {3003, "common3"},
    {5001, "metal3"},
    {5002, "metal4"}
};

#endif /* SILICO_GPU_HAS_METAL */

static ERL_NIF_TERM nif_metal_query(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    (void)argv;
    if (argc != 0) return enif_make_badarg(env);

    ERL_NIF_TERM result = enif_make_new_map(env);
    ERL_NIF_TERM devices = enif_make_list(env, 0);
    ERL_NIF_TERM warnings = enif_make_list(env, 0);

#if defined(SILICO_GPU_HAS_METAL)
    SilicoNifState *state = (SilicoNifState *)enif_priv_data(env);
    if (!silico_nif_state_valid(state)) {
        warnings = enif_make_list_cell(env, make_bin(env, "metal_unavailable:not_initialized"), warnings);
        map_put(env, &result, "devices", devices);
        map_put(env, &result, "warnings", warnings);
        return enif_make_tuple2(env, enif_make_atom(env, "ok"), result);
    }

    if (pthread_mutex_trylock(&state->metal_session_mutex) != 0) {
        warnings = enif_make_list_cell(env, make_bin(env, "metal_unavailable:busy"), warnings);
        map_put(env, &result, "devices", devices);
        map_put(env, &result, "warnings", warnings);
        return enif_make_tuple2(env, enif_make_atom(env, "ok"), result);
    }

    void *mtl_handle = dlopen("/System/Library/Frameworks/Metal.framework/Metal", RTLD_NOW | RTLD_LOCAL);
    if (!mtl_handle) {
        pthread_mutex_unlock(&state->metal_session_mutex);
        warnings = enif_make_list_cell(env, make_bin(env, "metal_unavailable:dlopen_failed"), warnings);
        map_put(env, &result, "devices", devices);
        map_put(env, &result, "warnings", warnings);
        return enif_make_tuple2(env, enif_make_atom(env, "ok"), result);
    }

    sg_mtl_copy_all_devices_fn copy_all = NULL;
    sg_objc_sel_reg_fn sel_reg = NULL;
    sg_objc_pool_push_fn pool_push = NULL;
    sg_objc_pool_pop_fn pool_pop = NULL;
    void *msg_send_sym = dlsym(RTLD_DEFAULT, "objc_msgSend");

    load_dl_sym(mtl_handle, "MTLCopyAllDevices", &copy_all);
    load_dl_sym(RTLD_DEFAULT, "sel_registerName", &sel_reg);
    load_dl_sym(RTLD_DEFAULT, "objc_autoreleasePoolPush", &pool_push);
    load_dl_sym(RTLD_DEFAULT, "objc_autoreleasePoolPop", &pool_pop);

    if (!copy_all || !sel_reg || !msg_send_sym || !pool_push || !pool_pop) {
        dlclose(mtl_handle);
        pthread_mutex_unlock(&state->metal_session_mutex);
        warnings = enif_make_list_cell(env, make_bin(env, "metal_unavailable:abi_mismatch"), warnings);
        map_put(env, &result, "devices", devices);
        map_put(env, &result, "warnings", warnings);
        return enif_make_tuple2(env, enif_make_atom(env, "ok"), result);
    }

    sg_objc_msg_usize_fn msg_usize = NULL;
    sg_objc_msg_u64_fn msg_u64 = NULL;
    sg_objc_msg_id_fn msg_id = NULL;
    sg_objc_msg_id_usize_fn msg_id_usize = NULL;
    sg_objc_msg_cstr_fn msg_cstr = NULL;
    sg_objc_msg_bool_fn msg_bool = NULL;
    sg_objc_msg_bool_sel_fn msg_bool_sel = NULL;
    sg_objc_msg_bool_iptr_fn msg_bool_iptr = NULL;

    memcpy(&msg_usize, &msg_send_sym, sizeof(msg_send_sym));
    memcpy(&msg_u64, &msg_send_sym, sizeof(msg_send_sym));
    memcpy(&msg_id, &msg_send_sym, sizeof(msg_send_sym));
    memcpy(&msg_id_usize, &msg_send_sym, sizeof(msg_send_sym));
    memcpy(&msg_cstr, &msg_send_sym, sizeof(msg_send_sym));
    memcpy(&msg_bool, &msg_send_sym, sizeof(msg_send_sym));
    memcpy(&msg_bool_sel, &msg_send_sym, sizeof(msg_send_sym));
    memcpy(&msg_bool_iptr, &msg_send_sym, sizeof(msg_send_sym));

    void *sel_responds = sel_reg("respondsToSelector:");
    void *sel_count = sel_reg("count");
    void *sel_obj_at = sel_reg("objectAtIndex:");
    void *sel_name = sel_reg("name");
    void *sel_utf8 = sel_reg("UTF8String");
    void *sel_reg_id = sel_reg("registryID");
    void *sel_unified = sel_reg("hasUnifiedMemory");
    void *sel_low_power = sel_reg("isLowPower");
    void *sel_removable = sel_reg("isRemovable");
    void *sel_raytracing = sel_reg("supportsRaytracing");
    void *sel_bc = sel_reg("supportsBCTextureCompression");
    void *sel_tg_mem = sel_reg("maxThreadgroupMemoryLength");
    void *sel_workset = sel_reg("recommendedMaxWorkingSetSize");
    void *sel_supports_fam = sel_reg("supportsFamily:");

    void *pool = pool_push();
    void *arr = copy_all();
    if (arr) {
        size_t count = msg_usize(arr, sel_count);
        if (count > 64) count = 64;
        ERL_NIF_TERM dev_terms[64];
        unsigned int out_cnt = 0;

        for (size_t i = 0; i < count; i++) {
            void *dev = msg_id_usize(arr, sel_obj_at, i);
            if (!dev) continue;

            ERL_NIF_TERM info = enif_make_new_map(env);

            if (msg_bool_sel(dev, sel_responds, sel_name)) {
                void *ns_name = msg_id(dev, sel_name);
                if (ns_name) {
                    const char *cname = msg_cstr(ns_name, sel_utf8);
                    if (cname && cname[0] != '\0') {
                        map_put(env, &info, "name", make_bin(env, cname));
                    }
                }
            }
            if (msg_bool_sel(dev, sel_responds, sel_reg_id)) {
                uint64_t rid = msg_u64(dev, sel_reg_id);
                if (rid > 0) {
                    map_put(env, &info, "registry_id", enif_make_uint64(env, rid));
                }
            }
            if (msg_bool_sel(dev, sel_responds, sel_unified)) {
                int v = msg_bool(dev, sel_unified) != 0;
                map_put(env, &info, "has_unified_memory", enif_make_atom(env, v ? "true" : "false"));
            }
            if (msg_bool_sel(dev, sel_responds, sel_low_power)) {
                int v = msg_bool(dev, sel_low_power) != 0;
                map_put(env, &info, "is_low_power", enif_make_atom(env, v ? "true" : "false"));
            }
            if (msg_bool_sel(dev, sel_responds, sel_removable)) {
                int v = msg_bool(dev, sel_removable) != 0;
                map_put(env, &info, "is_removable", enif_make_atom(env, v ? "true" : "false"));
            }
            if (msg_bool_sel(dev, sel_responds, sel_raytracing)) {
                int v = msg_bool(dev, sel_raytracing) != 0;
                map_put(env, &info, "supports_raytracing", enif_make_atom(env, v ? "true" : "false"));
            }
            if (msg_bool_sel(dev, sel_responds, sel_bc)) {
                int v = msg_bool(dev, sel_bc) != 0;
                map_put(env, &info, "supports_bc", enif_make_atom(env, v ? "true" : "false"));
            }
            if (msg_bool_sel(dev, sel_responds, sel_tg_mem)) {
                uint64_t tg = (uint64_t)msg_usize(dev, sel_tg_mem);
                if (tg > 0) {
                    map_put(env, &info, "max_threadgroup_memory_bytes", enif_make_uint64(env, tg));
                }
            }
            if (msg_bool_sel(dev, sel_responds, sel_workset)) {
                uint64_t ws = msg_u64(dev, sel_workset);
                if (ws > 0) {
                    map_put(env, &info, "recommended_max_working_set_bytes", enif_make_uint64(env, ws));
                }
            }

            int supports_fp16 = 0;
            if (msg_bool_sel(dev, sel_responds, sel_supports_fam)) {
                ERL_NIF_TERM fam_terms[sizeof(sg_mtl_families) / sizeof(sg_mtl_families[0])];
                unsigned int fam_cnt = 0;
                for (size_t f = 0; f < sizeof(sg_mtl_families) / sizeof(sg_mtl_families[0]); f++) {
                    if (msg_bool_iptr(dev, sel_supports_fam, sg_mtl_families[f].id) != 0) {
                        fam_terms[fam_cnt++] = make_bin(env, sg_mtl_families[f].name);
                        supports_fp16 = 1;
                    }
                }
                if (fam_cnt > 0) {
                    map_put(env, &info, "gpu_families", enif_make_list_from_array(env, fam_terms, fam_cnt));
                }
            }
            map_put(env, &info, "supports_fp16", enif_make_atom(env, supports_fp16 ? "true" : "false"));

            dev_terms[out_cnt++] = info;
        }

        devices = enif_make_list_from_array(env, dev_terms, out_cnt);
        CFRelease((CFTypeRef)arr);
    }

    pool_pop(pool);
    dlclose(mtl_handle);
    pthread_mutex_unlock(&state->metal_session_mutex);

    map_put(env, &result, "devices", devices);
    map_put(env, &result, "warnings", warnings);
    return enif_make_tuple2(env, enif_make_atom(env, "ok"), result);
#else
    warnings = enif_make_list_cell(env, make_bin(env, "metal_unavailable:unsupported_os"), warnings);
    map_put(env, &result, "devices", devices);
    map_put(env, &result, "warnings", warnings);
    return enif_make_tuple2(env, enif_make_atom(env, "ok"), result);
#endif
}

/* ---------------- NIF Entrypoints ---------------- */

static ERL_NIF_TERM nif_is_loaded(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    (void)argc;
    (void)argv;
    return enif_make_atom(env, "true");
}

static ERL_NIF_TERM nif_probe_raw(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    (void)argv;
    if (argc != 0) return enif_make_badarg(env);
#if defined(__APPLE__)
    return probe_macos(env);
#elif defined(__linux__)
    return probe_linux(env);
#else
    return enif_make_tuple2(env, enif_make_atom(env, "error"), enif_make_atom(env, "unsupported_os"));
#endif
}

/* Allocate versioned refcounted NIF state in priv_data so hot upgrades across
 * distinct .so images share the same session admission mutexes and NVML symbol
 * table. Validated libnvidia-ml.so.1 stays resident via RTLD_NODELETE. */
static int on_load(ErlNifEnv *env, void **priv_data, ERL_NIF_TERM load_info) {
    (void)env;
    (void)load_info;
#if defined(SILICO_GPU_HAS_STATE)
    SilicoNifState *st = silico_nif_state_create();
    if (!st) return -1;
    *priv_data = st;
#else
    *priv_data = NULL;
#endif
    return 0;
}

static int on_upgrade(ErlNifEnv *env, void **priv_data, void **old_priv_data, ERL_NIF_TERM load_info) {
    (void)env;
    (void)load_info;
#if defined(SILICO_GPU_HAS_STATE)
    if (old_priv_data && *old_priv_data != NULL) {
        SilicoNifState *old = (SilicoNifState *)(*old_priv_data);
        if (silico_nif_state_valid(old)) {
            atomic_fetch_add_explicit(&old->refcount, 1u, memory_order_acq_rel);
            *priv_data = old;
            return 0;
        }
    }
    SilicoNifState *st = silico_nif_state_create();
    if (!st) return -1;
    *priv_data = st;
#else
    (void)old_priv_data;
    *priv_data = NULL;
#endif
    return 0;
}

static void on_unload(ErlNifEnv *env, void *priv_data) {
    (void)env;
#if defined(SILICO_GPU_HAS_STATE)
    SilicoNifState *st = (SilicoNifState *)priv_data;
    if (!silico_nif_state_valid(st)) return;
    if (atomic_fetch_sub_explicit(&st->refcount, 1u, memory_order_acq_rel) == 1u) {
#if defined(SILICO_GPU_HAS_NVML)
        if (st->table.handle != NULL) {
            dlclose(st->table.handle);
            st->table.handle = NULL;
        }
        pthread_mutex_destroy(&st->session_mutex);
        pthread_mutex_destroy(&st->load_mutex);
#endif
#if defined(SILICO_GPU_HAS_VULKAN)
        pthread_mutex_destroy(&st->vulkan_session_mutex);
#endif
#if defined(SILICO_GPU_HAS_METAL)
        pthread_mutex_destroy(&st->metal_session_mutex);
#endif
        free(st);
    }
#else
    (void)priv_data;
#endif
}

static ErlNifFunc nif_funcs[] = {
    {"is_loaded", 0, nif_is_loaded, 0},
    {"probe_raw", 0, nif_probe_raw, ERL_NIF_DIRTY_JOB_IO_BOUND},
    {"nvml_query", 1, nif_nvml_query, ERL_NIF_DIRTY_JOB_IO_BOUND},
    {"vulkan_query", 0, nif_vulkan_query, ERL_NIF_DIRTY_JOB_IO_BOUND},
    {"metal_query", 0, nif_metal_query, ERL_NIF_DIRTY_JOB_IO_BOUND}
};

ERL_NIF_INIT(silico_gpu_nif, nif_funcs, on_load, NULL, on_upgrade, on_unload)
