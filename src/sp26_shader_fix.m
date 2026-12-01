/*
 * MW4 Apple Silicon Metal 4 Runtime Fix (Universal M3 / M4 / M5)
 * ==============================================================
 * Wraps the base SP26 compatibility `sp26.dylib` (`sp26.dylib.stock-v1`) and installs
 * lightweight Metal runtime hooks when D3DMetal loads:
 *
 *   1. Selective MTLHeap RenderTarget / MSAA Unaliasing (Water Fix):
 *      - Fixes neon blocky water caused by D3D12 placed-resource aliasing on Apple Silicon.
 *      - Keeps hardware lossless framebuffer compression ON (`allowGPUOptimizedContents = YES`)
 *        for unaliased non-MSAA color RenderTargets (disables only for MSAA water targets).
 *      - Skips depth/stencil buffers, 3D volume textures, and tiny <64x64 textures.
 *      - Auto-scales shadow heap cap to the Mac's physical unified RAM (`hw.memsize`).
 *
 *   2. Universal On-the-Fly Metal AIR Shader Auto-Patcher + Disk Cache:
 *      - Automatically detects and patches on first encounter (any graphics preset, any
 *        D3DMetal 4 build, any Apple Silicon chip), caching by SHA-256 on disk:
 *          * Fragment shaders with `early_fragment_tests` + `write_texture_3d`
 *            (fixes Apple M5 / AGX17 missing flashlight & indoor spotlights)
 *          * Volumetric fog accumulate & sky raymarching / moment fog shaders
 *            (fixes black NaN blocks in volumetric fog & sky)
 *          * Fog composite (`GetFogCircleDistance`) pixel shaders
 *          * Volumetric local/global scatter shaders (RGB9E5 HDR overflow + 3D writes)
 *          * Deferred effect lighting shaders (explosion/fire/smoke lighting)
 *      - 100% fail-safe: if any shader fails to patch, falls back cleanly to stock.
 *
 * MIT License — 100% original code, contains no game assets or copyrighted shaders.
 */

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <objc/runtime.h>
#include <CommonCrypto/CommonDigest.h>
#include <dlfcn.h>
#include <mach-o/dyld.h>
#include <pthread.h>
#include <spawn.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/sysctl.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

extern char **environ;

// Dynamic runtime paths (loaded from ~/.config/mw4-metal-fix/config — zero hardcoded user paths)
static char g_stock_dylib[1024] = {0};
static char g_patcher_py[1024]  = {0};
static char g_python_bin[512]   = "/usr/bin/python3";
static char g_metal_bin[1024]   = {0};
static char g_cache_dir[1024]   = {0};
static char g_log_path[1024]    = {0};
static int  g_max_shadow_heaps  = 16;

static atomic_int g_hooks_installed = 0;
static atomic_int g_patch_hits      = 0;
static atomic_int g_jit_compiles    = 0;
static atomic_int g_unaliased_count = 0;

static pthread_mutex_t g_lock = PTHREAD_MUTEX_INITIALIZER;
static id<MTLDevice> g_dev = nil;
static NSMutableArray<id<MTLHeap>> *g_shadow_heaps = nil;
static NSHashTable *g_residency_sets = nil;
static NSHashTable *g_patched_libs = nil;
static NSHashTable *g_patched_funcs = nil;

typedef id (*NewResSetIMP)(id, SEL, MTLResidencySetDescriptor *, NSError **);
typedef id (*HeapNewTexOffIMP)(id, SEL, MTLTextureDescriptor *, NSUInteger);
typedef id (*HeapNewTexIMP)(id, SEL, MTLTextureDescriptor *);
typedef id (*NewLibWithDataIMP)(id, SEL, dispatch_data_t, NSError **);
typedef id (*NewFnWithNameIMP)(id, SEL, NSString *);
typedef id (*NewRPSO1IMP)(id, SEL, MTLRenderPipelineDescriptor *, NSError **);
typedef id (*NewRPSO2IMP)(id, SEL, MTLRenderPipelineDescriptor *, MTLPipelineOption, MTLRenderPipelineReflection **, NSError **);
typedef id (*NewCPSO2IMP)(id, SEL, MTLComputePipelineDescriptor *, MTLPipelineOption, MTLComputePipelineReflection **, NSError **);

static NewResSetIMP      g_orig_newResSet = NULL;
static HeapNewTexOffIMP  g_orig_heapNewTexOff = NULL;
static HeapNewTexIMP     g_orig_heapNewTex = NULL;
static NewLibWithDataIMP g_orig_newLibraryWithData = NULL;
static NewFnWithNameIMP  g_orig_newFunctionWithName = NULL;
static NewRPSO1IMP       g_orig_newRPSO1 = NULL;
static NewRPSO2IMP       g_orig_newRPSO2 = NULL;
static NewCPSO2IMP       g_orig_newCPSO2 = NULL;

static void mkdir_p(const char *path) {
    char tmp[1024];
    snprintf(tmp, sizeof(tmp), "%s", path);
    for (char *p = tmp + 1; *p; p++) {
        if (*p == '/') {
            *p = '\0';
            mkdir(tmp, 0755);
            *p = '/';
        }
    }
    mkdir(tmp, 0755);
}

static void log_msg(const char *fmt, ...) {
    if (!g_log_path[0]) return;
    FILE *f = fopen(g_log_path, "a");
    if (!f) return;
    time_t now = time(NULL);
    struct tm tm_now;
    localtime_r(&now, &tm_now);
    char ts[32];
    strftime(ts, sizeof(ts), "%Y-%m-%d %H:%M:%S", &tm_now);
    fprintf(f, "[%s][pid=%d] ", ts, (int)getpid());
    va_list ap;
    va_start(ap, fmt);
    vfprintf(f, fmt, ap);
    va_end(ap);
    fprintf(f, "\n");
    fclose(f);
}

static void load_config(void) {
    const char *home = getenv("HOME");
    if (!home || !home[0]) home = "/tmp";

    snprintf(g_cache_dir, sizeof(g_cache_dir), "%s/Library/Caches/mw4-metal-fix", home);
    snprintf(g_log_path, sizeof(g_log_path), "%s/Library/Logs/mw4-metal-fix.log", home);
    snprintf(g_patcher_py, sizeof(g_patcher_py), "%s/.config/mw4-metal-fix/mw4_patch_shader.py", home);

    // Auto-scale shadow heap cap to unified memory (256 MB per heap)
    uint64_t membytes = 0;
    size_t sz = sizeof(membytes);
    if (sysctlbyname("hw.memsize", &membytes, &sz, NULL, 0) == 0 && membytes > 0) {
        uint64_t gb = membytes / (1024ULL * 1024ULL * 1024ULL);
        if (gb <= 24)      g_max_shadow_heaps = 8;   // up to 2.0 GB
        else if (gb <= 40) g_max_shadow_heaps = 14;  // up to 3.5 GB
        else               g_max_shadow_heaps = 24;  // up to 6.0 GB
    }

    char cfg_path[1024];
    snprintf(cfg_path, sizeof(cfg_path), "%s/.config/mw4-metal-fix/config", home);
    FILE *f = fopen(cfg_path, "r");
    if (f) {
        char line[1280];
        while (fgets(line, sizeof(line), f)) {
            if (line[0] == '#' || line[0] == '\n' || line[0] == '\r') continue;
            char *nl = strpbrk(line, "\r\n");
            if (nl) *nl = '\0';
            char *eq = strchr(line, '=');
            if (!eq) continue;
            *eq = '\0';
            const char *k = line;
            const char *v = eq + 1;
            if (strcmp(k, "STOCK_DYLIB") == 0)     snprintf(g_stock_dylib, sizeof(g_stock_dylib), "%s", v);
            else if (strcmp(k, "PATCHER_PY") == 0) snprintf(g_patcher_py, sizeof(g_patcher_py), "%s", v);
            else if (strcmp(k, "PYTHON_BIN") == 0) snprintf(g_python_bin, sizeof(g_python_bin), "%s", v);
            else if (strcmp(k, "METAL_BIN") == 0)  snprintf(g_metal_bin, sizeof(g_metal_bin), "%s", v);
            else if (strcmp(k, "CACHE_DIR") == 0)  snprintf(g_cache_dir, sizeof(g_cache_dir), "%s", v);
        }
        fclose(f);
    }

    // Fallback: look for sp26.dylib.stock-v1 right next to this dylib
    if (!g_stock_dylib[0]) {
        Dl_info info;
        if (dladdr((void *)&load_config, &info) && info.dli_fname) {
            char dir[1024];
            snprintf(dir, sizeof(dir), "%s", info.dli_fname);
            char *slash = strrchr(dir, '/');
            if (slash) {
                *slash = '\0';
                snprintf(g_stock_dylib, sizeof(g_stock_dylib), "%s/sp26.dylib.stock-v1", dir);
            }
        }
    }

    const char *cap_env = getenv("MW4_SHADOW_HEAP_CAP");
    if (cap_env && atoi(cap_env) >= 4 && atoi(cap_env) <= 48) {
        g_max_shadow_heaps = atoi(cap_env);
    }

    mkdir_p(g_cache_dir);
    // Rotate log if > 2 MB
    struct stat st;
    if (stat(g_log_path, &st) == 0 && st.st_size > 2 * 1024 * 1024) {
        unlink(g_log_path);
    }
}

static void compute_sha256_hex(const void *buf, size_t len, char out_hex[65]) {
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(buf, (CC_LONG)len, digest);
    static const char hex[] = "0123456789abcdef";
    for (int i = 0; i < CC_SHA256_DIGEST_LENGTH; i++) {
        out_hex[i * 2]     = hex[(digest[i] >> 4) & 0xF];
        out_hex[i * 2 + 1] = hex[digest[i] & 0xF];
    }
    out_hex[64] = '\0';
}

// --- 1. Selective Shadow Heap Unaliasing (Water Fix) ---
static id<MTLHeap> create_shadow_heap_locked(void) {
    if (!g_dev) return nil;
    MTLHeapDescriptor *hd = [MTLHeapDescriptor new];
    hd.type = MTLHeapTypeAutomatic;
    hd.size = 256ULL * 1024ULL * 1024ULL;
    hd.storageMode = MTLStorageModePrivate;
    hd.hazardTrackingMode = MTLHazardTrackingModeUntracked;
    id<MTLHeap> h = [g_dev newHeapWithDescriptor:hd];
    if (!h) return nil;
    if (!g_shadow_heaps) g_shadow_heaps = [NSMutableArray array];
    [g_shadow_heaps addObject:h];
    if (g_residency_sets) {
        for (id<MTLResidencySet> rs in g_residency_sets) {
            [rs addAllocation:h];
            [rs commit];
        }
    }
    log_msg("CREATED shadow heap #%lu/%d (256MB) in %lu residency sets",
            (unsigned long)g_shadow_heaps.count, g_max_shadow_heaps,
            (unsigned long)(g_residency_sets ? g_residency_sets.count : 0));
    return h;
}

static id hooked_newResSet(id self, SEL _cmd, MTLResidencySetDescriptor *desc, NSError **err) {
    id<MTLResidencySet> rs = g_orig_newResSet(self, _cmd, desc, err);
    if (rs) {
        pthread_mutex_lock(&g_lock);
        if (!g_residency_sets) g_residency_sets = [NSHashTable weakObjectsHashTable];
        [g_residency_sets addObject:rs];
        for (id<MTLHeap> h in g_shadow_heaps) [rs addAllocation:h];
        if (g_shadow_heaps.count > 0) [rs commit];
        pthread_mutex_unlock(&g_lock);
    }
    return rs;
}

static inline BOOL is_depth_or_stencil_fmt(MTLPixelFormat f) {
    NSUInteger v = (NSUInteger)f;
    return v >= 250 && v <= 262;
}

static inline BOOL is_msaa_tex(MTLTextureDescriptor *d) {
    return d && (d.textureType == MTLTextureType2DMultisample || d.sampleCount > 1);
}

static inline BOOL should_unalias(MTLTextureDescriptor *d) {
    if (!d || d.storageMode != MTLStorageModePrivate) return NO;
    if (is_depth_or_stencil_fmt(d.pixelFormat)) return NO;
    if (is_msaa_tex(d)) return YES;
    if (d.textureType == MTLTextureType3D) return NO;
    if (d.width < 64 && d.height < 64) return NO;
    if ((d.usage & MTLTextureUsageRenderTarget) != 0) return YES;
    return NO;
}

static id hooked_heapNewTexOff(id self, SEL _cmd, MTLTextureDescriptor *desc, NSUInteger offset) {
    if (should_unalias(desc)) {
        MTLTextureDescriptor *c = [desc copy];
        c.storageMode = MTLStorageModePrivate;
        c.hazardTrackingMode = MTLHazardTrackingModeUntracked;
        c.allowGPUOptimizedContents = is_msaa_tex(desc) ? NO : YES;

        id<MTLTexture> tex = nil;
        pthread_mutex_lock(&g_lock);
        if (!g_shadow_heaps || g_shadow_heaps.count == 0) create_shadow_heap_locked();
        for (id<MTLHeap> sh in g_shadow_heaps) {
            tex = g_orig_heapNewTex(sh, @selector(newTextureWithDescriptor:), c);
            if (tex) break;
        }
        if (!tex && (int)g_shadow_heaps.count < g_max_shadow_heaps) {
            id<MTLHeap> sh = create_shadow_heap_locked();
            if (sh) tex = g_orig_heapNewTex(sh, @selector(newTextureWithDescriptor:), c);
        }
        pthread_mutex_unlock(&g_lock);

        if (tex) {
            int cnt = atomic_fetch_add(&g_unaliased_count, 1) + 1;
            if (cnt == 1 || (cnt % 250) == 0) {
                log_msg("UNALIASED #%d fmt=%lu type=%lu %lux%lu ms=%lu",
                        cnt, (unsigned long)c.pixelFormat, (unsigned long)c.textureType,
                        (unsigned long)c.width, (unsigned long)c.height, (unsigned long)c.sampleCount);
            }
            return tex;
        }
    }
    return g_orig_heapNewTexOff(self, _cmd, desc, offset);
}

// --- 2. Universal On-the-Fly AIR Shader Patcher + Disk Cache ---
static void mark_patched_lib(id lib) {
    if (!lib) return;
    pthread_mutex_lock(&g_lock);
    if (!g_patched_libs)
        g_patched_libs = [NSHashTable hashTableWithOptions:NSPointerFunctionsOpaqueMemory | NSPointerFunctionsOpaquePersonality];
    [g_patched_libs addObject:lib];
    pthread_mutex_unlock(&g_lock);
}

static BOOL is_patched_lib(id lib) {
    if (!lib) return NO;
    pthread_mutex_lock(&g_lock);
    BOOL r = g_patched_libs ? [g_patched_libs containsObject:lib] : NO;
    pthread_mutex_unlock(&g_lock);
    return r;
}

static void mark_patched_func(id fn) {
    if (!fn) return;
    pthread_mutex_lock(&g_lock);
    if (!g_patched_funcs)
        g_patched_funcs = [NSHashTable hashTableWithOptions:NSPointerFunctionsOpaqueMemory | NSPointerFunctionsOpaquePersonality];
    [g_patched_funcs addObject:fn];
    pthread_mutex_unlock(&g_lock);
}

static BOOL is_patched_func(id fn) {
    if (!fn) return NO;
    pthread_mutex_lock(&g_lock);
    BOOL r = g_patched_funcs ? [g_patched_funcs containsObject:fn] : NO;
    pthread_mutex_unlock(&g_lock);
    return r;
}

static id hooked_newFunctionWithName(id self, SEL _cmd, NSString *name) {
    id fn = g_orig_newFunctionWithName(self, _cmd, name);
    if (fn && is_patched_lib(self)) mark_patched_func(fn);
    return fn;
}

static void hook_lib_class_if_needed(id lib) {
    static atomic_int lib_hooked = 0;
    if (!lib || atomic_exchange(&lib_hooked, 1) != 0) return;
    Class cls = object_getClass(lib);
    Method m = class_getInstanceMethod(cls, @selector(newFunctionWithName:));
    if (m) {
        g_orig_newFunctionWithName = (NewFnWithNameIMP)method_getImplementation(m);
        method_setImplementation(m, (IMP)hooked_newFunctionWithName);
    }
}

static const char *classify_shader(const void *buf, size_t len) {
    if (len < 128 || len > 512 * 1024) return NULL;
    if (memcmp(buf, "MTLB", 4) != 0) return NULL;

    // Fast header scan (first 2048 bytes contain MTLB NAME tags)
    size_t hdr_len = len < 2048 ? len : 2048;

    // 1. M5 / AGX17 flashlight & spotlight tile-culling PS (early_fragment_tests + write_texture_3d)
    if (len < 32768 &&
        memmem(buf, hdr_len, "ps_main", 7) &&
        memmem(buf, len, "early_fragment_tests", 20) &&
        memmem(buf, len, "write_texture_3d", 16)) {
        return "e059_lightvol";
    }

    // 2. Fog composite fragment shader (E078)
    if (len >= 40000 && len <= 120000 &&
        memmem(buf, hdr_len, "ps_main", 7) &&
        memmem(buf, len, "GetFogCircleDistance", 20) &&
        memmem(buf, len, "GetFog@@", 8)) {
        return "e078_fog_comp";
    }

    // 3. Volumetric forward-plus accumulate
    if (memmem(buf, hdr_len, "cs_volumetric_forwardplus_accumulate", 36)) {
        return "vol_accum";
    }

    // 4. Volumetric forward-plus scatter (local + global; RGB9E5 + 3D writes)
    if (memmem(buf, hdr_len, "cs_volumetric_forwardplus_scatter", 33)) {
        return "vol_scatter";
    }

    // 5. Sky fog raymarching / moment fog / lowpass compute passes
    if (memmem(buf, hdr_len, "cs_fog_raymarching_", 19) ||
        memmem(buf, hdr_len, "cs_moment_fog_", 14) ||
        (len < 16384 && memmem(buf, hdr_len, "cs_lowpass", 10))) {
        return "sky_fog";
    }

    // 6. Deferred effect lighting (explosions / fire / smoke particles)
    if (memmem(buf, hdr_len, "cs_deferred_effect_lighting_", 28)) {
        return "deferred_effect";
    }

    return NULL;
}

static NSData *jit_patch_or_load_cached(const void *buf, size_t len, const char *sha, const char *mode) {
    char cached_path[1280];
    char skip_path[1280];
    snprintf(cached_path, sizeof(cached_path), "%s/%s_%s.metallib", g_cache_dir, sha, mode);
    snprintf(skip_path, sizeof(skip_path), "%s/%s_%s.skip", g_cache_dir, sha, mode);

    // Fast path: already cached on disk
    struct stat st;
    if (stat(cached_path, &st) == 0 && st.st_size >= 64) {
        return [NSData dataWithContentsOfFile:[NSString stringWithUTF8String:cached_path]];
    }
    if (stat(skip_path, &st) == 0) {
        return nil;
    }

    if (!g_patcher_py[0] || access(g_patcher_py, R_OK) != 0) {
        return nil;
    }

    // Serialize JIT compilation per process to avoid duplicate concurrent work
    static pthread_mutex_t s_jit_lock = PTHREAD_MUTEX_INITIALIZER;
    pthread_mutex_lock(&s_jit_lock);

    if (stat(cached_path, &st) == 0 && st.st_size >= 64) {
        pthread_mutex_unlock(&s_jit_lock);
        return [NSData dataWithContentsOfFile:[NSString stringWithUTF8String:cached_path]];
    }

    char in_tmp[1280];
    snprintf(in_tmp, sizeof(in_tmp), "%s/.in_%s_%d.metallib", g_cache_dir, sha, (int)getpid());
    FILE *inf = fopen(in_tmp, "wb");
    if (!inf) {
        pthread_mutex_unlock(&s_jit_lock);
        return nil;
    }
    fwrite(buf, 1, len, inf);
    fclose(inf);

    if (g_metal_bin[0]) {
        setenv("MW4_METAL_BIN", g_metal_bin, 1);
    }

    char *argv[] = {
        g_python_bin,
        g_patcher_py,
        in_tmp,
        cached_path,
        (char *)mode,
        NULL
    };
    pid_t child = 0;
    int rc = posix_spawn(&child, g_python_bin, NULL, NULL, argv, environ);
    int exit_ok = 0;
    if (rc == 0 && child > 0) {
        int status = 0;
        if (waitpid(child, &status, 0) > 0 && WIFEXITED(status) && WEXITSTATUS(status) == 0) {
            exit_ok = 1;
        }
    }
    unlink(in_tmp);

    NSData *result = nil;
    if (exit_ok && stat(cached_path, &st) == 0 && st.st_size >= 64) {
        result = [NSData dataWithContentsOfFile:[NSString stringWithUTF8String:cached_path]];
        int jc = atomic_fetch_add(&g_jit_compiles, 1) + 1;
        log_msg("JIT PATCHED #%d [%s] sha=%.16s... (%zu -> %lu bytes)",
                jc, mode, sha, len, (unsigned long)result.length);
    } else {
        FILE *sf = fopen(skip_path, "wb");
        if (sf) fclose(sf);
        log_msg("JIT SKIPPED [%s] sha=%.16s... (fallback to stock)", mode, sha);
    }

    pthread_mutex_unlock(&s_jit_lock);
    return result;
}

static id hooked_newLibraryWithData(id self, SEL _cmd, dispatch_data_t data, NSError **error) {
    if (data) {
        const void *buf = NULL;
        size_t len = 0;
        dispatch_data_t mapped = dispatch_data_create_map(data, &buf, &len);
        if (buf && len >= 64) {
            const char *mode = classify_shader(buf, len);
            if (mode) {
                char sha[65];
                compute_sha256_hex(buf, len, sha);
                NSData *pd = jit_patch_or_load_cached(buf, len, sha, mode);
                if (pd && pd.length >= 64) {
                    dispatch_data_t pdd = dispatch_data_create(
                        pd.bytes, pd.length, NULL, DISPATCH_DATA_DESTRUCTOR_DEFAULT);
                    NSError *perr = nil;
                    id lib = g_orig_newLibraryWithData(self, _cmd, pdd, &perr);
                    if (lib) {
                        hook_lib_class_if_needed(lib);
                        mark_patched_lib(lib);
                        int hits = atomic_fetch_add(&g_patch_hits, 1) + 1;
                        log_msg("PATCHED HIT #%d [%s] sha=%.16s... (%zu -> %lu bytes)",
                                hits, mode, sha, len, (unsigned long)pd.length);
                        (void)mapped;
                        return lib;
                    } else {
                        log_msg("WARN: Metal rejected patched [%s] sha=%.16s... (%s) — falling back to stock",
                                mode, sha, perr ? perr.localizedDescription.UTF8String : "nil");
                    }
                }
            }
        }
        (void)mapped;
    }
    return g_orig_newLibraryWithData(self, _cmd, data, error);
}

static id hooked_newRPSO1(id self, SEL _cmd, MTLRenderPipelineDescriptor *desc, NSError **err) {
    if (desc && (is_patched_func(desc.fragmentFunction) || is_patched_func(desc.vertexFunction))) {
        MTLRenderPipelineDescriptor *copy = [desc copy];
        copy.binaryArchives = nil;
        return g_orig_newRPSO1(self, _cmd, copy, err);
    }
    return g_orig_newRPSO1(self, _cmd, desc, err);
}

static id hooked_newRPSO2(id self, SEL _cmd, MTLRenderPipelineDescriptor *desc, MTLPipelineOption opts, MTLRenderPipelineReflection **refl, NSError **err) {
    if (desc && (is_patched_func(desc.fragmentFunction) || is_patched_func(desc.vertexFunction))) {
        MTLRenderPipelineDescriptor *copy = [desc copy];
        copy.binaryArchives = nil;
        return g_orig_newRPSO2(self, _cmd, copy, opts, refl, err);
    }
    return g_orig_newRPSO2(self, _cmd, desc, opts, refl, err);
}

static id hooked_newCPSO2(id self, SEL _cmd, MTLComputePipelineDescriptor *desc, MTLPipelineOption opts, MTLComputePipelineReflection **refl, NSError **err) {
    if (desc && is_patched_func(desc.computeFunction)) {
        MTLComputePipelineDescriptor *copy = [desc copy];
        copy.binaryArchives = nil;
        return g_orig_newCPSO2(self, _cmd, copy, opts, refl, err);
    }
    return g_orig_newCPSO2(self, _cmd, desc, opts, refl, err);
}

static void install_metal_hooks(void) {
    if (atomic_exchange(&g_hooks_installed, 1) != 0) return;
    @autoreleasepool {
        g_dev = MTLCreateSystemDefaultDevice();
        if (!g_dev) return;
        Class devCls = object_getClass(g_dev);

        Method mRes = class_getInstanceMethod(devCls, @selector(newResidencySetWithDescriptor:error:));
        if (mRes) { g_orig_newResSet = (NewResSetIMP)method_getImplementation(mRes); method_setImplementation(mRes, (IMP)hooked_newResSet); }
        Method m1 = class_getInstanceMethod(devCls, @selector(newLibraryWithData:error:));
        if (m1) { g_orig_newLibraryWithData = (NewLibWithDataIMP)method_getImplementation(m1); method_setImplementation(m1, (IMP)hooked_newLibraryWithData); }
        Method m2 = class_getInstanceMethod(devCls, @selector(newRenderPipelineStateWithDescriptor:error:));
        if (m2) { g_orig_newRPSO1 = (NewRPSO1IMP)method_getImplementation(m2); method_setImplementation(m2, (IMP)hooked_newRPSO1); }
        Method m3 = class_getInstanceMethod(devCls, @selector(newRenderPipelineStateWithDescriptor:options:reflection:error:));
        if (m3) { g_orig_newRPSO2 = (NewRPSO2IMP)method_getImplementation(m3); method_setImplementation(m3, (IMP)hooked_newRPSO2); }
        Method m4 = class_getInstanceMethod(devCls, @selector(newComputePipelineStateWithDescriptor:options:reflection:error:));
        if (m4) { g_orig_newCPSO2 = (NewCPSO2IMP)method_getImplementation(m4); method_setImplementation(m4, (IMP)hooked_newCPSO2); }

        MTLHeapDescriptor *hd = [MTLHeapDescriptor new];
        hd.type = MTLHeapTypePlacement;
        hd.size = 65536;
        hd.storageMode = MTLStorageModePrivate;
        hd.hazardTrackingMode = MTLHazardTrackingModeUntracked;
        id<MTLHeap> dummyHeap = [g_dev newHeapWithDescriptor:hd];
        const char *heapClsName = "none";
        if (dummyHeap) {
            Class heapCls = object_getClass(dummyHeap);
            heapClsName = class_getName(heapCls);
            Method mh1 = class_getInstanceMethod(heapCls, @selector(newTextureWithDescriptor:offset:));
            Method mh2 = class_getInstanceMethod(heapCls, @selector(newTextureWithDescriptor:));
            if (mh2) g_orig_heapNewTex = (HeapNewTexIMP)method_getImplementation(mh2);
            if (mh1 && mh2) {
                g_orig_heapNewTexOff = (HeapNewTexOffIMP)method_getImplementation(mh1);
                method_setImplementation(mh1, (IMP)hooked_heapNewTexOff);
            }
        }
        log_msg("MW4 Metal 4 Universal Fix active: gpu=%s dev=%s heap=%s cap=%d cache=%s",
                g_dev.name.UTF8String, class_getName(devCls), heapClsName, g_max_shadow_heaps, g_cache_dir);
    }
}

static void on_dyld_image_added(const struct mach_header *mh, intptr_t vmaddr_slide) {
    (void)vmaddr_slide;
    Dl_info info;
    if (dladdr(mh, &info) && info.dli_fname && strstr(info.dli_fname, "D3DMetal")) {
        if (!atomic_load(&g_hooks_installed)) {
            install_metal_hooks();
        }
    }
}

__attribute__((constructor))
static void mw4_metal_fix_init(void) {
    load_config();
    if (g_stock_dylib[0] && access(g_stock_dylib, R_OK) == 0) {
        void *h = dlopen(g_stock_dylib, RTLD_NOW | RTLD_GLOBAL);
        if (!h) {
            log_msg("ERROR: dlopen(%s) failed: %s", g_stock_dylib, dlerror());
        }
    } else {
        log_msg("WARN: stock dylib not found at '%s' (continuing with Metal hooks only)", g_stock_dylib);
    }
    _dyld_register_func_for_add_image(on_dyld_image_added);
}
