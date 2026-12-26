#import "coreml_cache.h"
#include <malloc/malloc.h>
#include <stdlib.h>
#include <string.h>

static int g_ane_wedged = 0;

static NSString *comic_coreml_cache_dir(void) {
    const char *envDir = getenv("PURECOMIC_COREML_CACHE_DIR");
    NSString *dir = nil;
    if (envDir && envDir[0] != '\0') {
        dir = [NSString stringWithUTF8String:envDir];
    } else {
        NSArray<NSString *> *roots =
            NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES);
        NSString *root = roots.firstObject;
        if (root.length == 0) {
            root = NSTemporaryDirectory();
        }
        dir = [root stringByAppendingPathComponent:@"app.comic.enhance/coreml"];
    }
    NSError *err = nil;
    if (![[NSFileManager defaultManager] createDirectoryAtPath:dir
                                   withIntermediateDirectories:YES
                                                    attributes:nil
                                                         error:&err]) {
        NSLog(@"PureComic: Core ML cache dir %@ : %@", dir, err);
    }
    return dir;
}

NSURL *comic_coreml_cache_destination(NSString *legacyPath, NSString *cacheLeaf, BOOL *ready) {
    NSFileManager *fm = [NSFileManager defaultManager];
    BOOL isDir = NO;
    if (legacyPath.length > 0 && [fm fileExistsAtPath:legacyPath isDirectory:&isDir] && isDir) {
        if (ready) {
            *ready = YES;
        }
        return [NSURL fileURLWithPath:legacyPath isDirectory:YES];
    }
    NSString *dest = [comic_coreml_cache_dir() stringByAppendingPathComponent:cacheLeaf];
    isDir = NO;
    if ([fm fileExistsAtPath:dest isDirectory:&isDir] && isDir) {
        if (ready) {
            *ready = YES;
        }
        return [NSURL fileURLWithPath:dest isDirectory:YES];
    }
    if (ready) {
        *ready = NO;
    }
    return [NSURL fileURLWithPath:dest isDirectory:YES];
}

BOOL comic_coreml_store_compiled(NSURL *tmp, NSURL *dest) {
    if (!tmp || !dest) {
        return NO;
    }
    NSFileManager *fm = [NSFileManager defaultManager];
    [fm removeItemAtURL:dest error:nil];
    NSError *err = nil;
    if ([fm copyItemAtURL:tmp toURL:dest error:&err]) {
        return YES;
    }
    NSLog(@"PureComic: Core ML compile cache copy failed (%@): %@", dest.path, err);
    return NO;
}

MLModel *comic_coreml_load_model(NSURL *compiled, MLModelConfiguration *cfg, NSError **err) {
    if (!compiled || !cfg) {
        return nil;
    }
    const char *env = getenv("PURECOMIC_COREML_COMPUTE");
    BOOL forceGpu = (env && strcmp(env, "gpu") == 0);
    BOOL forceAll = (env && strcmp(env, "all") == 0);

    if (forceGpu) {
        cfg.computeUnits = MLComputeUnitsCPUAndGPU;
    } else if (!forceAll && __atomic_load_n(&g_ane_wedged, __ATOMIC_ACQUIRE) != 0) {
        cfg.computeUnits = MLComputeUnitsCPUAndGPU;
    }

    if (cfg.computeUnits != MLComputeUnitsAll) {
        return [MLModel modelWithContentsOfURL:compiled configuration:cfg error:err];
    }

    __block MLModel *aneModel = nil;
    __block NSError *aneErr = nil;
    __block int timedOut = 0;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    MLModelConfiguration *aneCfg = [cfg copy];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        BOOL lateDrop = NO;
        @autoreleasepool {
            NSError *localErr = nil;
            MLModel *loaded = [MLModel modelWithContentsOfURL:compiled configuration:aneCfg error:&localErr];
            if (__atomic_load_n(&timedOut, __ATOMIC_ACQUIRE) != 0) {
                loaded = nil;
                localErr = nil;
                lateDrop = YES;
            } else {
                aneModel = loaded;
                aneErr = localErr;
            }
        }
        if (lateDrop) {
            comic_coreml_reclaim_memory();
        }
        dispatch_semaphore_signal(sem);
    });

    dispatch_time_t deadline = dispatch_time(DISPATCH_TIME_NOW, (int64_t)(12 * NSEC_PER_SEC));
    if (dispatch_semaphore_wait(sem, deadline) == 0) {
        if (err && !aneModel) {
            *err = aneErr;
        }
        return aneModel;
    }

    __atomic_store_n(&timedOut, 1, __ATOMIC_RELEASE);
    NSLog(@"PureComic: Core ML ANE load timed out (>12s); falling back to Metal GPU (%@)", compiled.lastPathComponent);
    __atomic_store_n(&g_ane_wedged, 1, __ATOMIC_RELEASE);
    MLModelConfiguration *gpuCfg = [cfg copy];
    gpuCfg.computeUnits = MLComputeUnitsCPUAndGPU;
    return [MLModel modelWithContentsOfURL:compiled configuration:gpuCfg error:err];
}

void comic_coreml_reclaim_memory(void) {
    malloc_zone_pressure_relief(NULL, 0);
}
