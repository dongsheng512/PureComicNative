#import <Foundation/Foundation.h>
#import <CoreML/CoreML.h>

/// Writable compiled-model URL. An existing legacy sibling is reused so dev
/// trees do not recompile. Otherwise the destination is under
/// ~/Library/Caches/app.comic.enhance/coreml, which stays writable inside a
/// signed app bundle. *ready is YES when that URL already contains a model.
NSURL *comic_coreml_cache_destination(NSString *legacyPath, NSString *cacheLeaf, BOOL *ready);

/// Copy a Core ML compile result into dest. Logs and returns NO on failure;
/// the caller keeps the temporary compile.
BOOL comic_coreml_store_compiled(NSURL *tmp, NSURL *dest);

/// Load a compiled Core ML model with a 12s ANE watchdog fallback to Metal GPU,
/// plus optional PURECOMIC_COREML_COMPUTE=gpu|all override.
MLModel *comic_coreml_load_model(NSURL *compiled, MLModelConfiguration *cfg, NSError **err);

/// Release freed large/small malloc pages back to macOS immediately.
void comic_coreml_reclaim_memory(void);
