#ifndef COMIC_TENSOR_COREML_H
#define COMIC_TENSOR_COREML_H

#ifdef __cplusplus
extern "C" {
#endif

#define COMIC_TENSOR_SLOT_SPAN       0
#define COMIC_TENSOR_SLOT_APISR_2X   1
#define COMIC_TENSOR_SLOT_APISR_4X   2
#define COMIC_TENSOR_SLOT_MANGAJANAI 3
#define COMIC_TENSOR_SLOT_COUNT      4

/**
 * Load or replace the cached Core ML model in `slot` (0..COMIC_TENSOR_SLOT_COUNT-1).
 * If the exact same path is already loaded in `slot`, returns 0 without reloading.
 * Returns 0 on success.
 */
int comic_tensor_coreml_load(int slot, const char *model_path);

/** Unload the cached model and scratch buffers for `slot` and reclaim memory. */
void comic_tensor_coreml_unload(int slot);

/** Unload all cached tensor Core ML slots and reclaim memory. */
void comic_tensor_coreml_unload_all(void);

/**
 * Enhance one packed RGB8 image using the model loaded in `slot`.
 * Fixed tile input: 512x512, 8px border discard (496px usable core), 480px stride
 * (16px input overlap = 32px at 2x, 64px at 4x), edge-snapped last tile, replicate border clamp.
 * Supports `scale` == 2 or `scale` == 4.
 * blend_overlap != 0 performs exact separable 2D linear feathering across tile overlaps;
 * blend_overlap == 0 uses a hard midline crop while keeping edge-snapped tiles.
 * Writes packed RGB8 into out_rgb (capacity out_cap bytes).
 * Sets *out_w / *out_h to scale*width / scale*height.
 * cancel_flag: optional; if non-NULL and *cancel_flag != 0, abort with -9.
 */
int comic_tensor_coreml_enhance_rgb_ex(
    int slot,
    int scale,
    const unsigned char *rgb,
    int width,
    int height,
    unsigned char *out_rgb,
    int out_cap,
    int *out_w,
    int *out_h,
    const int *cancel_flag,
    int blend_overlap
);

/** Convenience wrapper calling `comic_tensor_coreml_enhance_rgb_ex(..., blend_overlap=1)`. */
int comic_tensor_coreml_enhance_rgb(
    int slot,
    int scale,
    const unsigned char *rgb,
    int width,
    int height,
    unsigned char *out_rgb,
    int out_cap,
    int *out_w,
    int *out_h,
    const int *cancel_flag
);

#ifdef __cplusplus
}
#endif

#endif
