#define _POSIX_C_SOURCE 200809L

#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

typedef struct nvmlDevice_st *nvmlDevice_t;
typedef unsigned int nvmlReturn_t;

#define NVML_SUCCESS                   0u
#define NVML_ERROR_INVALID_ARGUMENT    2u
#define NVML_ERROR_NOT_SUPPORTED       3u
#define NVML_ERROR_NO_PERMISSION       4u
#define NVML_ERROR_NOT_FOUND           6u

#define NVML_CLOCK_SM                  1u
#define NVML_CLOCK_MEM                 2u
#define NVML_FI_DEV_NVLINK_LINK_COUNT  91u
#define NVML_VALUE_TYPE_UNSIGNED_INT   1u

typedef struct nvmlMemory_st {
    unsigned long long total;
    unsigned long long free;
    unsigned long long used;
} nvmlMemory_t;

typedef struct nvmlMemory_v2_st {
    unsigned int version;
    unsigned long long total;
    unsigned long long reserved;
    unsigned long long free;
    unsigned long long used;
} nvmlMemory_v2_t;

#define NVML_MEMORY_V2_VERSION ((unsigned int)(sizeof(nvmlMemory_v2_t) | (2u << 24)))

typedef union nvmlValue_st {
    double dVal;
    unsigned int uiVal;
    unsigned long ulVal;
    unsigned long long ullVal;
    signed long long sllVal;
    signed int siVal;
    unsigned short usVal;
} nvmlValue_t;

typedef struct nvmlFieldValue_st {
    unsigned int fieldId;
    unsigned int scopeId;
    long long timestamp;
    long long latencyUsec;
    unsigned int valueType;
    nvmlReturn_t nvmlReturn;
    nvmlValue_t value;
} nvmlFieldValue_t;

static _Atomic long long g_inits = 0;
static _Atomic long long g_shutdowns = 0;
static _Atomic long long g_active = 0;
static _Atomic long long g_nvlink_oob_calls = 0;

static unsigned int read_env_uint(const char *name, unsigned int fallback) {
    const char *v = getenv(name);
    if (!v || v[0] == '\0') return fallback;
    char *end = NULL;
    unsigned long parsed = strtoul(v, &end, 10);
    if (end == v || *end != '\0') return fallback;
    return (unsigned int)parsed;
}

static void write_stats_if_configured(void) {
    const char *path = getenv("SILICO_FAKE_NVML_STATS_FILE");
    if (!path || path[0] == '\0') return;
    FILE *f = fopen(path, "w");
    if (!f) return;
    fprintf(
        f,
        "inits=%lld shutdowns=%lld active=%lld nvlink_oob=%lld\n",
        atomic_load(&g_inits),
        atomic_load(&g_shutdowns),
        atomic_load(&g_active),
        atomic_load(&g_nvlink_oob_calls)
    );
    fclose(f);
}

__attribute__((destructor))
static void fake_nvml_destructor(void) {
    if (atomic_load(&g_inits) > 0 || atomic_load(&g_shutdowns) > 0) {
        write_stats_if_configured();
    }
}

static uintptr_t dev_id(nvmlDevice_t dev) {
    return (uintptr_t)dev;
}

#ifndef FAKE_NVML_BROKEN_ABI
nvmlReturn_t nvmlInit_v2(void) {
    unsigned int rc = read_env_uint("SILICO_FAKE_NVML_INIT_RC", NVML_SUCCESS);
    if (rc != NVML_SUCCESS) {
        return rc;
    }
    atomic_fetch_add(&g_inits, 1);
    atomic_fetch_add(&g_active, 1);
    return NVML_SUCCESS;
}
#endif

nvmlReturn_t nvmlShutdown(void) {
    atomic_fetch_add(&g_shutdowns, 1);
    atomic_fetch_sub(&g_active, 1);
    write_stats_if_configured();
    return read_env_uint("SILICO_FAKE_NVML_SHUTDOWN_RC", NVML_SUCCESS);
}

nvmlReturn_t nvmlSystemGetCudaDriverVersion_v2(int *cudaDriverVersion) {
    if (!cudaDriverVersion) return NVML_ERROR_INVALID_ARGUMENT;
    unsigned int rc = read_env_uint("SILICO_FAKE_NVML_CUDA_RC", NVML_SUCCESS);
    if (rc != NVML_SUCCESS) return rc;
    *cudaDriverVersion = 13030;
    return NVML_SUCCESS;
}

static int parse_two_hex(const char *s, unsigned int *out) {
    unsigned int v = 0;
    for (int i = 0; i < 2; i++) {
        unsigned char c = (unsigned char)s[i];
        unsigned int d;
        if (c >= '0' && c <= '9') d = (unsigned int)(c - '0');
        else if (c >= 'a' && c <= 'f') d = (unsigned int)(c - 'a' + 10);
        else if (c >= 'A' && c <= 'F') d = (unsigned int)(c - 'A' + 10);
        else return 0;
        v = (v << 4) | d;
    }
    *out = v;
    return 1;
}

nvmlReturn_t nvmlDeviceGetHandleByPciBusId_v2(const char *pciBusId, nvmlDevice_t *device) {
    if (!pciBusId || !device) return NVML_ERROR_INVALID_ARGUMENT;

    const char *entered_path = getenv("SILICO_FAKE_NVML_ENTERED_FILE");
    const char *release_path = getenv("SILICO_FAKE_NVML_RELEASE_FILE");
    if (entered_path && entered_path[0] != '\0') {
        char tmp_path[1024];
        int n = snprintf(tmp_path, sizeof(tmp_path), "%s.tmp.%ld", entered_path, (long)getpid());
        if (n > 0 && (size_t)n < sizeof(tmp_path)) {
            FILE *ef = fopen(tmp_path, "wb");
            if (ef) {
                fputs("1\n", ef);
                fclose(ef);
                if (rename(tmp_path, entered_path) != 0) {
                    (void)unlink(tmp_path);
                }
            }
        }
    }
    if (release_path && release_path[0] != '\0') {
        struct stat st;
        for (unsigned int iter = 0; iter < 10000u; iter++) {
            if (stat(release_path, &st) == 0) {
                break;
            }
            struct timespec ts = {0, 1000000L};
            nanosleep(&ts, NULL);
        }
    }

    if (strcmp(pciBusId, "0000:06:00.0") == 0) {
        *device = (nvmlDevice_t)(uintptr_t)1u;
        return NVML_SUCCESS;
    }
    if (strcmp(pciBusId, "0000:01:00.0") == 0) {
        *device = (nvmlDevice_t)(uintptr_t)2u;
        return NVML_SUCCESS;
    }
    if (strcmp(pciBusId, "0000:02:00.0") == 0) {
        *device = (nvmlDevice_t)(uintptr_t)3u;
        return NVML_SUCCESS;
    }
    if (strcmp(pciBusId, "0000:03:00.0") == 0) {
        *device = (nvmlDevice_t)(uintptr_t)4u;
        return NVML_SUCCESS;
    }
    if (strcmp(pciBusId, "0000:04:00.0") == 0) {
        *device = (nvmlDevice_t)(uintptr_t)5u;
        return NVML_SUCCESS;
    }
    if (strcmp(pciBusId, "0000:05:00.0") == 0) {
        *device = (nvmlDevice_t)(uintptr_t)6u;
        return NVML_SUCCESS;
    }
    if (strlen(pciBusId) == 12 &&
        strncmp(pciBusId, "0000:", 5) == 0 &&
        strcmp(pciBusId + 7, ":00.0") == 0) {
        unsigned int bus = 0;
        if (parse_two_hex(pciBusId + 5, &bus) && bus >= 0x07u && bus <= 0x5fu) {
            *device = (nvmlDevice_t)(uintptr_t)(100u + bus);
            return NVML_SUCCESS;
        }
    }
    return NVML_ERROR_NOT_FOUND;
}

nvmlReturn_t nvmlDeviceGetMemoryInfo_v2(nvmlDevice_t device, nvmlMemory_v2_t *memory) {
    if (!memory || memory->version != NVML_MEMORY_V2_VERSION) {
        return NVML_ERROR_INVALID_ARGUMENT;
    }
    uintptr_t id = dev_id(device);
    if (id == 1u) {
        memory->total = 34190917632ULL;
        memory->reserved = 536870912ULL;
        memory->free = 30000000000ULL;
        memory->used = 3654046720ULL;
        return NVML_SUCCESS;
    }
    if (id == 2u || id >= 100u) {
        memory->total = 85899345920ULL;
        memory->reserved = 1073741824ULL;
        memory->free = 80000000000ULL;
        memory->used = 4825604096ULL;
        return NVML_SUCCESS;
    }
    if (id == 3u) {
        return NVML_ERROR_NOT_SUPPORTED;
    }
    if (id == 4u) {
        return NVML_ERROR_NO_PERMISSION;
    }
    if (id == 5u) {
        memory->total = 17179869184ULL;
        return NVML_SUCCESS;
    }
    if (id == 6u) {
        memory->total = 292057776128ULL;
        return NVML_SUCCESS;
    }
    return NVML_ERROR_NOT_FOUND;
}

nvmlReturn_t nvmlDeviceGetMemoryInfo(nvmlDevice_t device, nvmlMemory_t *memory) {
    if (!memory) return NVML_ERROR_INVALID_ARGUMENT;
    uintptr_t id = dev_id(device);
    if (id == 3u) {
        memory->total = 25769803776ULL;
        memory->free = 24000000000ULL;
        memory->used = 1769803776ULL;
        return NVML_SUCCESS;
    }
    if (id == 4u) {
        /* Returns SUCCESS on v1 so tests prove a v2 NO_PERMISSION error is NOT
         * masked by falling back to v1. */
        memory->total = 123456789ULL;
        memory->free = 100000000ULL;
        memory->used = 23456789ULL;
        return NVML_SUCCESS;
    }
    return NVML_ERROR_NOT_SUPPORTED;
}

nvmlReturn_t nvmlDeviceGetCudaComputeCapability(nvmlDevice_t device, int *major, int *minor) {
    if (!major || !minor) return NVML_ERROR_INVALID_ARGUMENT;
    uintptr_t id = dev_id(device);
    if (id == 1u) { *major = 12; *minor = 0; return NVML_SUCCESS; }
    if (id == 2u || id >= 100u) { *major = 9; *minor = 0; return NVML_SUCCESS; }
    if (id == 3u) { *major = 8; *minor = 6; return NVML_SUCCESS; }
    if (id == 4u) { *major = 9; *minor = 0; return NVML_SUCCESS; }
    if (id == 5u) { *major = 10; *minor = 0; return NVML_SUCCESS; }
    if (id == 6u) { *major = 13; *minor = 0; return NVML_SUCCESS; }
    return NVML_ERROR_NOT_FOUND;
}

nvmlReturn_t nvmlDeviceGetArchitecture(nvmlDevice_t device, unsigned int *arch) {
    if (!arch) return NVML_ERROR_INVALID_ARGUMENT;
    uintptr_t id = dev_id(device);
    if (id == 1u) { *arch = 10u; return NVML_SUCCESS; }
    if (id == 2u || id >= 100u) { *arch = 9u; return NVML_SUCCESS; }
    if (id == 3u) { *arch = 7u; return NVML_SUCCESS; }
    if (id == 4u) { *arch = 9u; return NVML_SUCCESS; }
    if (id == 5u) { *arch = 10u; return NVML_SUCCESS; }
    if (id == 6u) { *arch = 13u; return NVML_SUCCESS; }
    return NVML_ERROR_NOT_FOUND;
}

nvmlReturn_t nvmlDeviceGetNumGpuCores(nvmlDevice_t device, unsigned int *numCores) {
    if (!numCores) return NVML_ERROR_INVALID_ARGUMENT;
    uintptr_t id = dev_id(device);
    if (id == 1u) { *numCores = 21760u; return NVML_SUCCESS; }
    if (id == 2u || id >= 100u) { *numCores = 16896u; return NVML_SUCCESS; }
    if (id == 3u) { *numCores = 10496u; return NVML_SUCCESS; }
    if (id == 6u) { *numCores = 32768u; return NVML_SUCCESS; }
    return NVML_ERROR_NOT_SUPPORTED;
}

nvmlReturn_t nvmlDeviceGetMaxClockInfo(nvmlDevice_t device, unsigned int clockType, unsigned int *clock) {
    if (!clock) return NVML_ERROR_INVALID_ARGUMENT;
    uintptr_t id = dev_id(device);
    if (id == 1u) {
        if (clockType == NVML_CLOCK_SM) { *clock = 3150u; return NVML_SUCCESS; }
        if (clockType == NVML_CLOCK_MEM) { *clock = 14001u; return NVML_SUCCESS; }
    } else if (id == 2u || id >= 100u) {
        if (clockType == NVML_CLOCK_SM) { *clock = 1980u; return NVML_SUCCESS; }
        if (clockType == NVML_CLOCK_MEM) { *clock = 2619u; return NVML_SUCCESS; }
    } else if (id == 3u) {
        if (clockType == NVML_CLOCK_SM) { *clock = 1710u; return NVML_SUCCESS; }
        if (clockType == NVML_CLOCK_MEM) { *clock = 9751u; return NVML_SUCCESS; }
    } else if (id == 6u) {
        if (clockType == NVML_CLOCK_SM) { *clock = 2400u; return NVML_SUCCESS; }
        if (clockType == NVML_CLOCK_MEM) { *clock = 4000u; return NVML_SUCCESS; }
    }
    return NVML_ERROR_NOT_SUPPORTED;
}

nvmlReturn_t nvmlDeviceGetGpuMaxPcieLinkGeneration(nvmlDevice_t device, unsigned int *maxGen) {
    if (!maxGen) return NVML_ERROR_INVALID_ARGUMENT;
    uintptr_t id = dev_id(device);
    if (id == 1u || id == 2u || id >= 100u) { *maxGen = 5u; return NVML_SUCCESS; }
    if (id == 6u) { *maxGen = 6u; return NVML_SUCCESS; }
    return NVML_ERROR_NOT_SUPPORTED;
}

nvmlReturn_t nvmlDeviceGetMaxPcieLinkGeneration(nvmlDevice_t device, unsigned int *maxGen) {
    if (!maxGen) return NVML_ERROR_INVALID_ARGUMENT;
    uintptr_t id = dev_id(device);
    if (id == 1u) { *maxGen = 4u; return NVML_SUCCESS; }
    if (id == 2u || id >= 100u) { *maxGen = 5u; return NVML_SUCCESS; }
    if (id == 6u) { *maxGen = 6u; return NVML_SUCCESS; }
    return NVML_ERROR_NOT_SUPPORTED;
}

nvmlReturn_t nvmlDeviceGetMaxPcieLinkWidth(nvmlDevice_t device, unsigned int *maxWidth) {
    if (!maxWidth) return NVML_ERROR_INVALID_ARGUMENT;
    uintptr_t id = dev_id(device);
    if (id == 1u || id == 2u || id == 6u || id >= 100u) { *maxWidth = 16u; return NVML_SUCCESS; }
    return NVML_ERROR_NOT_SUPPORTED;
}

nvmlReturn_t nvmlDeviceGetPowerManagementDefaultLimit(nvmlDevice_t device, unsigned int *limit) {
    if (!limit) return NVML_ERROR_INVALID_ARGUMENT;
    uintptr_t id = dev_id(device);
    if (id == 1u) { *limit = 600000u; return NVML_SUCCESS; }
    if (id == 2u || id >= 100u) { *limit = 700000u; return NVML_SUCCESS; }
    return NVML_ERROR_NOT_SUPPORTED;
}

nvmlReturn_t nvmlDeviceGetEnforcedPowerLimit(nvmlDevice_t device, unsigned int *limit) {
    if (!limit) return NVML_ERROR_INVALID_ARGUMENT;
    uintptr_t id = dev_id(device);
    if (id == 1u) { *limit = 400000u; return NVML_SUCCESS; }
    if (id == 2u || id >= 100u) { *limit = 700000u; return NVML_SUCCESS; }
    return NVML_ERROR_NOT_SUPPORTED;
}

nvmlReturn_t nvmlDeviceGetMigMode(nvmlDevice_t device, unsigned int *cur, unsigned int *pend) {
    if (!cur || !pend) return NVML_ERROR_INVALID_ARGUMENT;
    uintptr_t id = dev_id(device);
    if (id == 2u) { *cur = 1u; *pend = 1u; return NVML_SUCCESS; }
    return NVML_ERROR_NOT_SUPPORTED;
}

nvmlReturn_t nvmlDeviceGetEccMode(nvmlDevice_t device, unsigned int *cur, unsigned int *pend) {
    if (!cur || !pend) return NVML_ERROR_INVALID_ARGUMENT;
    uintptr_t id = dev_id(device);
    if (id == 1u) { *cur = 0u; *pend = 0u; return NVML_SUCCESS; }
    if (id == 2u) { *cur = 1u; *pend = 1u; return NVML_SUCCESS; }
    return NVML_ERROR_NOT_SUPPORTED;
}

nvmlReturn_t nvmlDeviceGetFieldValues(nvmlDevice_t device, int valuesCount, nvmlFieldValue_t *values) {
    if (!values || valuesCount <= 0) return NVML_ERROR_INVALID_ARGUMENT;
    uintptr_t id = dev_id(device);
    for (int i = 0; i < valuesCount; i++) {
        if (values[i].fieldId == NVML_FI_DEV_NVLINK_LINK_COUNT) {
            if (id == 2u) {
                values[i].nvmlReturn = NVML_SUCCESS;
                values[i].valueType = NVML_VALUE_TYPE_UNSIGNED_INT;
                values[i].value.uiVal = 18u;
            } else if (id == 5u) {
                values[i].nvmlReturn = NVML_SUCCESS;
                values[i].valueType = NVML_VALUE_TYPE_UNSIGNED_INT;
                values[i].value.uiVal = 72u;
            } else {
                values[i].nvmlReturn = NVML_ERROR_NOT_SUPPORTED;
            }
        } else {
            values[i].nvmlReturn = NVML_ERROR_NOT_SUPPORTED;
        }
    }
    return NVML_SUCCESS;
}

nvmlReturn_t nvmlDeviceGetNvLinkState(nvmlDevice_t device, unsigned int link, unsigned int *isActive) {
    if (!isActive) return NVML_ERROR_INVALID_ARGUMENT;
    uintptr_t id = dev_id(device);
    if (id == 2u && link < 18u) {
        *isActive = 1u;
        return NVML_SUCCESS;
    }
    if (id == 5u) {
        atomic_fetch_add(&g_nvlink_oob_calls, 1);
        return NVML_ERROR_INVALID_ARGUMENT;
    }
    return NVML_ERROR_NOT_SUPPORTED;
}
