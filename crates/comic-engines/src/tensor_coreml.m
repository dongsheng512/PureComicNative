#import <Foundation/Foundation.h>
#import <CoreML/CoreML.h>
#import <Accelerate/Accelerate.h>
#include <Availability.h>
#include "tensor_coreml.h"
#include "coreml_cache.h"
#include <string.h>
#include <stdlib.h>

enum {
    kTensorIn = 512,
    kTensorDiscard = 8,
    kTensorUsable = 496, /* kTensorIn - 2 * kTensorDiscard */
    kTensorBlend = 16,   /* overlap between adjacent non-snapped tiles (2x: 32px, 4x: 64px) */
    kTensorInner = 480   /* kTensorUsable - kTensorBlend */
};

static int comic_tensor_axis_count(int dim) {
    if (dim <= kTensorUsable) {
        return 1;
    }
    return (dim - kTensorUsable + kTensorInner - 1) / kTensorInner + 1;
}

static int comic_tensor_tile_core(int idx, int count, int dim) {
    if (count <= 1 || idx <= 0) {
        return 0;
    }
    if (idx == count - 1) {
        int snapped = dim - kTensorUsable;
        return snapped > 0 ? snapped : 0;
    }
    return idx * kTensorInner;
}

@interface ComicTensorInput : NSObject <MLFeatureProvider>
@property (nonatomic, copy) NSString *featureName;
@property (nonatomic, strong) MLMultiArray *array;
@end

@implementation ComicTensorInput
- (NSSet<NSString *> *)featureNames {
    return [NSSet setWithObject:self.featureName ?: @"input"];
}
- (nullable MLFeatureValue *)featureValueForName:(NSString *)featureName {
    NSString *expected = self.featureName ?: @"input";
    if ([featureName isEqualToString:expected]) {
        return [MLFeatureValue featureValueWithMultiArray:self.array];
    }
    return nil;
}
@end

typedef struct {
    NSLock *lock;
    dispatch_queue_t pred_q;
    MLModel *model;
    NSString *loaded_path;
    NSString *input_name;
    NSString *output_name;
    MLMultiArray *in0;
    MLMultiArray *in1;
    ComicTensorInput *feat0;
    ComicTensorInput *feat1;
    MLMultiArrayDataType in_type;
    unsigned char *rgb_in;
    unsigned char *p8_in[3];
    unsigned char *p8_out[3];
    float *pf_out[3];
    int out_usable_cap;
    unsigned char *v_overlap_buf;
    size_t v_overlap_cap;
} ComicTensorSlot;

static ComicTensorSlot g_slots[COMIC_TENSOR_SLOT_COUNT];
static __fp16 g_u8_to_f16[256];

static void comic_tensor_ensure_lut(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        for (int i = 0; i < 256; i++) {
            g_u8_to_f16[i] = (__fp16)((float)i / 255.0f);
        }
    });
}

static void comic_tensor_ensure_slots(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        for (int i = 0; i < COMIC_TENSOR_SLOT_COUNT; i++) {
            g_slots[i].lock = [[NSLock alloc] init];
            NSString *qname = [NSString stringWithFormat:@"comic.tensor.coreml.slot%d", i];
            g_slots[i].pred_q = dispatch_queue_create(qname.UTF8String, DISPATCH_QUEUE_SERIAL);
            g_slots[i].in_type = MLMultiArrayDataTypeFloat32;
        }
    });
}

static int comic_tensor_cancelled(const int *flag) {
    return flag && __atomic_load_n(flag, __ATOMIC_ACQUIRE) != 0;
}

static NSString *comic_tensor_pick_input_name(MLModel *model) {
    NSDictionary<NSString *, MLFeatureDescription *> *inputs = model.modelDescription.inputDescriptionsByName;
    if (inputs[@"input"]) {
        return @"input";
    }
    NSString *first = inputs.allKeys.firstObject;
    return first.length > 0 ? first : @"input";
}

static NSString *comic_tensor_pick_output_name(MLModel *model) {
    NSDictionary<NSString *, MLFeatureDescription *> *outputs = model.modelDescription.outputDescriptionsByName;
    if (outputs[@"output"]) {
        return @"output";
    }
    NSString *first = outputs.allKeys.firstObject;
    return first.length > 0 ? first : @"output";
}

static MLMultiArrayDataType comic_tensor_model_input_type(MLModel *model, NSString *inputName) {
    MLFeatureDescription *inDesc = model.modelDescription.inputDescriptionsByName[inputName];
    if (inDesc && inDesc.multiArrayConstraint.dataType == MLMultiArrayDataTypeFloat16) {
        return MLMultiArrayDataTypeFloat16;
    }
    return MLMultiArrayDataTypeFloat32;
}

static void comic_tensor_free_output_scratch(ComicTensorSlot *s) {
    for (int i = 0; i < 3; i++) {
        free(s->p8_out[i]);
        s->p8_out[i] = NULL;
        free(s->pf_out[i]);
        s->pf_out[i] = NULL;
    }
    s->out_usable_cap = 0;
    free(s->v_overlap_buf);
    s->v_overlap_buf = NULL;
    s->v_overlap_cap = 0;
}

static void comic_tensor_free_input_scratch(ComicTensorSlot *s) {
    s->in0 = nil;
    s->in1 = nil;
    s->feat0 = nil;
    s->feat1 = nil;
    s->in_type = MLMultiArrayDataTypeFloat32;
    free(s->rgb_in);
    s->rgb_in = NULL;
    for (int i = 0; i < 3; i++) {
        free(s->p8_in[i]);
        s->p8_in[i] = NULL;
    }
}

static int comic_tensor_ensure_inputs(ComicTensorSlot *s, MLMultiArrayDataType wantType) {
    if (s->in0 && s->in0.dataType != wantType) {
        comic_tensor_free_input_scratch(s);
    }
    BOOL needFp32Scratch = (wantType == MLMultiArrayDataTypeFloat32);
    BOOL fp32Ready = !needFp32Scratch || (s->rgb_in && s->p8_in[0] && s->p8_in[1] && s->p8_in[2]);
    if (s->in0 && s->in1 && s->feat0 && s->feat1 && s->in_type == wantType && fp32Ready) {
        s->feat0.featureName = s->input_name;
        s->feat1.featureName = s->input_name;
        return 0;
    }
    NSError *err = nil;
    NSArray<NSNumber *> *shape = @[ @1, @3, @(kTensorIn), @(kTensorIn) ];
    if (!s->in0) {
        s->in0 = [[MLMultiArray alloc] initWithShape:shape dataType:wantType error:&err];
    }
    if (!s->in1) {
        s->in1 = [[MLMultiArray alloc] initWithShape:shape dataType:wantType error:&err];
    }
    if (!s->in0 || !s->in1 || !s->in0.dataPointer || !s->in1.dataPointer) {
        if (err) {
            NSLog(@"tensor-coreml input alloc failed: %@", err.localizedDescription);
        }
        return -5;
    }
    if (needFp32Scratch) {
        if (!s->rgb_in) {
            s->rgb_in = (unsigned char *)malloc((size_t)kTensorIn * kTensorIn * 3);
        }
        for (int i = 0; i < 3; i++) {
            if (!s->p8_in[i]) {
                s->p8_in[i] = (unsigned char *)malloc((size_t)kTensorIn * kTensorIn);
            }
        }
        if (!s->rgb_in || !s->p8_in[0] || !s->p8_in[1] || !s->p8_in[2]) {
            return -5;
        }
    }
    s->in_type = wantType;
    if (!s->feat0) {
        s->feat0 = [[ComicTensorInput alloc] init];
    }
    s->feat0.featureName = s->input_name;
    s->feat0.array = s->in0;
    if (!s->feat1) {
        s->feat1 = [[ComicTensorInput alloc] init];
    }
    s->feat1.featureName = s->input_name;
    s->feat1.array = s->in1;
    return 0;
}

static int comic_tensor_ensure_output_scratch(ComicTensorSlot *s, int out_usable, BOOL needFloat) {
    if (s->out_usable_cap < out_usable) {
        for (int i = 0; i < 3; i++) {
            free(s->p8_out[i]);
            s->p8_out[i] = NULL;
            free(s->pf_out[i]);
            s->pf_out[i] = NULL;
        }
        s->out_usable_cap = 0;
        size_t plane_u8 = (size_t)out_usable * (size_t)out_usable;
        for (int i = 0; i < 3; i++) {
            s->p8_out[i] = (unsigned char *)malloc(plane_u8);
            if (!s->p8_out[i]) {
                comic_tensor_free_output_scratch(s);
                return -5;
            }
        }
        s->out_usable_cap = out_usable;
    }
    if (needFloat) {
        size_t plane_f32 = (size_t)s->out_usable_cap * (size_t)s->out_usable_cap * sizeof(float);
        for (int i = 0; i < 3; i++) {
            if (!s->pf_out[i]) {
                s->pf_out[i] = (float *)malloc(plane_f32);
                if (!s->pf_out[i]) {
                    return -5;
                }
            }
        }
    }
    return 0;
}

static int comic_tensor_ensure_v_overlap(ComicTensorSlot *s, size_t need_bytes) {
    if (need_bytes == 0) {
        return 0;
    }
    if (s->v_overlap_cap < need_bytes) {
        unsigned char *nb = (unsigned char *)realloc(s->v_overlap_buf, need_bytes);
        if (!nb) {
            return -5;
        }
        s->v_overlap_buf = nb;
        s->v_overlap_cap = need_bytes;
    }
    return 0;
}

static MLModel *comic_tensor_compile_load(NSString *path, NSError **err) {
    BOOL isDir = NO;
    BOOL exists = [[NSFileManager defaultManager] fileExistsAtPath:path isDirectory:&isDir];
    if (!exists) {
        return nil;
    }

    NSURL *compiled = nil;
    NSURL *url = [NSURL fileURLWithPath:path isDirectory:isDir];
    if ([path hasSuffix:@".mlmodelc"] && isDir) {
        compiled = url;
    } else {
        NSString *legacy = [path hasSuffix:@".mlpackage"]
            ? [NSString stringWithFormat:@"%@.mlmodelc", [path stringByDeletingPathExtension]]
            : [NSString stringWithFormat:@"%@.i%d.mlmodelc", path, kTensorIn];
        NSString *parent = [[path stringByDeletingLastPathComponent] lastPathComponent];
        NSString *leaf = [NSString stringWithFormat:@"%@_%@", parent, legacy.lastPathComponent];
        BOOL ready = NO;
        NSURL *dest = comic_coreml_cache_destination(legacy, leaf, &ready);
        if (ready) {
            compiled = dest;
        } else {
            NSURL *tmp = [MLModel compileModelAtURL:url error:err];
            if (tmp && comic_coreml_store_compiled(tmp, dest)) {
                compiled = dest;
            } else if (tmp) {
                compiled = tmp;
            } else {
                compiled = url;
            }
        }
    }

    MLModelConfiguration *cfg = [[MLModelConfiguration alloc] init];
    cfg.computeUnits = MLComputeUnitsAll;
    if ([cfg respondsToSelector:@selector(setAllowLowPrecisionAccumulationOnGPU:)]) {
        cfg.allowLowPrecisionAccumulationOnGPU = YES;
    }
    MLModel *model = comic_coreml_load_model(compiled, cfg, err);
    if (!model && compiled != url) {
        model = comic_coreml_load_model(url, cfg, err);
    }
    return model;
}

int comic_tensor_coreml_load(int slot, const char *model_path) {
    if (slot < 0 || slot >= COMIC_TENSOR_SLOT_COUNT || !model_path || model_path[0] == '\0') {
        return -1;
    }
    comic_tensor_ensure_slots();
    ComicTensorSlot *s = &g_slots[slot];
    [s->lock lock];
    @autoreleasepool {
        NSString *path = [NSString stringWithUTF8String:model_path];
        if (!path) {
            [s->lock unlock];
            return -1;
        }
        if (s->model && s->loaded_path && [s->loaded_path isEqualToString:path]) {
            [s->lock unlock];
            return 0;
        }
        NSError *err = nil;
        MLModel *model = comic_tensor_compile_load(path, &err);
        if (!model) {
            if (err) {
                NSLog(@"tensor-coreml slot %d load failed (%@): %@", slot, path, err.localizedDescription);
            }
            [s->lock unlock];
            return -3;
        }
        s->model = model;
        s->loaded_path = [path copy];
        s->input_name = comic_tensor_pick_input_name(model);
        s->output_name = comic_tensor_pick_output_name(model);
    }
    [s->lock unlock];
    return 0;
}

static void comic_tensor_unload_locked(ComicTensorSlot *s) {
    @autoreleasepool {
        s->model = nil;
        s->loaded_path = nil;
        s->input_name = nil;
        s->output_name = nil;
        comic_tensor_free_input_scratch(s);
        comic_tensor_free_output_scratch(s);
    }
}

void comic_tensor_coreml_unload(int slot) {
    if (slot < 0 || slot >= COMIC_TENSOR_SLOT_COUNT) {
        return;
    }
    comic_tensor_ensure_slots();
    ComicTensorSlot *s = &g_slots[slot];
    [s->lock lock];
    BOOL hadModel = (s->model != nil || s->in0 != nil || s->out_usable_cap > 0 || s->v_overlap_buf != NULL);
    comic_tensor_unload_locked(s);
    [s->lock unlock];
    if (hadModel) {
        comic_coreml_reclaim_memory();
    }
}

void comic_tensor_coreml_unload_all(void) {
    comic_tensor_ensure_slots();
    BOOL any = NO;
    for (int i = 0; i < COMIC_TENSOR_SLOT_COUNT; i++) {
        ComicTensorSlot *s = &g_slots[i];
        [s->lock lock];
        if (s->model != nil || s->in0 != nil || s->out_usable_cap > 0 || s->v_overlap_buf != NULL) {
            any = YES;
        }
        comic_tensor_unload_locked(s);
        [s->lock unlock];
    }
    if (any) {
        comic_coreml_reclaim_memory();
    }
}

static int comic_tensor_fill_tile(
    ComicTensorSlot *s,
    MLMultiArray *arr,
    const unsigned char *rgb,
    int width,
    int height,
    int ox,
    int oy
) {
    if (!arr || !arr.dataPointer || arr.shape.count < 4 || arr.strides.count < 4) {
        return -5;
    }
    const NSInteger sc = arr.strides[1].integerValue;
    const NSInteger sh = arr.strides[2].integerValue;
    const NSInteger sw = arr.strides[3].integerValue;
    if (sw != 1 || arr.count < (NSInteger)3 * kTensorIn * kTensorIn) {
        return -5;
    }
    const int x_left = ox < 0 ? (-ox < kTensorIn ? -ox : kTensorIn) : 0;
    const int x_right_start_raw = width - ox;
    const int x_right_start = x_right_start_raw < 0 ? 0 : (x_right_start_raw > kTensorIn ? kTensorIn : x_right_start_raw);
    const int mid_start = x_left;
    const int mid_end = x_right_start > mid_start ? x_right_start : mid_start;

    if (arr.dataType == MLMultiArrayDataTypeFloat16) {
        comic_tensor_ensure_lut();
        __fp16 *din = (__fp16 *)arr.dataPointer;
        __fp16 *pr = din + 0 * sc;
        __fp16 *pg = din + 1 * sc;
        __fp16 *pb = din + 2 * sc;
        const __fp16 *lut = g_u8_to_f16;
        for (int y = 0; y < kTensorIn; y++) {
            int sy = oy + y;
            if (sy < 0) {
                sy = 0;
            } else if (sy >= height) {
                sy = height - 1;
            }
            const unsigned char *src_row = rgb + ((size_t)sy * (size_t)width) * 3;
            __fp16 *dr = pr + (size_t)y * (size_t)sh;
            __fp16 *dg = pg + (size_t)y * (size_t)sh;
            __fp16 *db = pb + (size_t)y * (size_t)sh;

            if (x_left > 0) {
                const __fp16 lr = lut[src_row[0]];
                const __fp16 lg = lut[src_row[1]];
                const __fp16 lb = lut[src_row[2]];
                for (int x = 0; x < x_left; x++) {
                    dr[x] = lr;
                    dg[x] = lg;
                    db[x] = lb;
                }
            }
            if (mid_end > mid_start) {
                const unsigned char *p = src_row + (size_t)(ox + mid_start) * 3;
                for (int x = mid_start; x < mid_end; x++) {
                    dr[x] = lut[p[0]];
                    dg[x] = lut[p[1]];
                    db[x] = lut[p[2]];
                    p += 3;
                }
            }
            if (mid_end < kTensorIn) {
                const unsigned char *last = src_row + (size_t)(width - 1) * 3;
                const __fp16 rr = lut[last[0]];
                const __fp16 rg = lut[last[1]];
                const __fp16 rb = lut[last[2]];
                for (int x = mid_end; x < kTensorIn; x++) {
                    dr[x] = rr;
                    dg[x] = rg;
                    db[x] = rb;
                }
            }
        }
        return 0;
    }

    if (arr.dataType != MLMultiArrayDataTypeFloat32 || !s->rgb_in) {
        return -5;
    }
    for (int y = 0; y < kTensorIn; y++) {
        int sy = oy + y;
        if (sy < 0) {
            sy = 0;
        } else if (sy >= height) {
            sy = height - 1;
        }
        const unsigned char *src_row = rgb + ((size_t)sy * (size_t)width) * 3;
        unsigned char *dst_row = s->rgb_in + (size_t)y * (size_t)kTensorIn * 3;
        for (int x = 0; x < x_left; x++) {
            dst_row[(size_t)x * 3 + 0] = src_row[0];
            dst_row[(size_t)x * 3 + 1] = src_row[1];
            dst_row[(size_t)x * 3 + 2] = src_row[2];
        }
        if (mid_end > mid_start) {
            memcpy(
                dst_row + (size_t)mid_start * 3,
                src_row + (size_t)(ox + mid_start) * 3,
                (size_t)(mid_end - mid_start) * 3
            );
        }
        const unsigned char *last = src_row + (size_t)(width - 1) * 3;
        for (int x = mid_end; x < kTensorIn; x++) {
            dst_row[(size_t)x * 3 + 0] = last[0];
            dst_row[(size_t)x * 3 + 1] = last[1];
            dst_row[(size_t)x * 3 + 2] = last[2];
        }
    }
    float *din = (float *)arr.dataPointer;
    vImage_Buffer src = {
        .data = s->rgb_in,
        .height = kTensorIn,
        .width = kTensorIn,
        .rowBytes = (size_t)kTensorIn * 3
    };
    vImage_Buffer r8 = { .data = s->p8_in[0], .height = kTensorIn, .width = kTensorIn, .rowBytes = kTensorIn };
    vImage_Buffer g8 = { .data = s->p8_in[1], .height = kTensorIn, .width = kTensorIn, .rowBytes = kTensorIn };
    vImage_Buffer b8 = { .data = s->p8_in[2], .height = kTensorIn, .width = kTensorIn, .rowBytes = kTensorIn };
    vImageConvert_RGB888toPlanar8(&src, &r8, &g8, &b8, kvImageNoFlags);
    vImage_Buffer pr = {
        .data = din + 0 * sc,
        .height = kTensorIn,
        .width = kTensorIn,
        .rowBytes = (size_t)sh * sizeof(float)
    };
    vImage_Buffer pg = {
        .data = din + 1 * sc,
        .height = kTensorIn,
        .width = kTensorIn,
        .rowBytes = (size_t)sh * sizeof(float)
    };
    vImage_Buffer pb = {
        .data = din + 2 * sc,
        .height = kTensorIn,
        .width = kTensorIn,
        .rowBytes = (size_t)sh * sizeof(float)
    };
    vImageConvert_Planar8toPlanarF(&r8, &pr, 1.0f, 0.0f, kvImageNoFlags);
    vImageConvert_Planar8toPlanarF(&g8, &pg, 1.0f, 0.0f, kvImageNoFlags);
    vImageConvert_Planar8toPlanarF(&b8, &pb, 1.0f, 0.0f, kvImageNoFlags);
    return 0;
}

static int comic_tensor_write_tile_out(
    ComicTensorSlot *s,
    MLMultiArray *res,
    int scale,
    unsigned char *out_rgb,
    int ow,
    int oh,
    int dx0,
    int dy0,
    int wx0,
    int wx1,
    int wy0,
    int wy1,
    int h_blend_w
) {
    if (!res || !res.dataPointer) {
        return -7;
    }
    if (res.dataType != MLMultiArrayDataTypeFloat16 && res.dataType != MLMultiArrayDataTypeFloat32) {
        return -7;
    }
    const NSUInteger nd = res.shape.count;
    if (nd < 3 || res.strides.count < nd) {
        return -7;
    }
    const int out_full = kTensorIn * scale;
    const int out_discard = kTensorDiscard * scale;
    const int out_usable = kTensorUsable * scale;
    const NSInteger expect_c = 3;
    NSInteger c_dim, h_dim, w_dim, sc, sh, sw;
    if (nd >= 4) {
        c_dim = res.shape[1].integerValue;
        h_dim = res.shape[2].integerValue;
        w_dim = res.shape[3].integerValue;
        sc = res.strides[1].integerValue;
        sh = res.strides[2].integerValue;
        sw = res.strides[3].integerValue;
    } else {
        c_dim = res.shape[0].integerValue;
        h_dim = res.shape[1].integerValue;
        w_dim = res.shape[2].integerValue;
        sc = res.strides[0].integerValue;
        sh = res.strides[1].integerValue;
        sw = res.strides[2].integerValue;
    }
    if (c_dim < expect_c || h_dim < out_full || w_dim < out_full || sw != 1) {
        return -7;
    }
    const NSInteger max_idx = 2 * sc + (NSInteger)(out_full - 1) * sh + (out_full - 1);
    if (sc <= 0 || sh <= 0 || max_idx < 0 || res.count <= max_idx) {
        return -7;
    }
    const int local_x0 = wx0 - dx0;
    const int local_y0 = wy0 - dy0;
    const int copy_w = wx1 - wx0;
    const int copy_h = wy1 - wy0;
    if (copy_w <= 0 || copy_h <= 0) {
        return 0;
    }
    if (local_x0 < 0 || local_y0 < 0 || local_x0 + copy_w > out_usable || local_y0 + copy_h > out_usable) {
        return -7;
    }
    if (wx0 < 0 || wy0 < 0 || wx1 > ow || wy1 > oh) {
        return -7;
    }
    if (h_blend_w < 0) {
        h_blend_w = 0;
    } else if (h_blend_w > copy_w) {
        h_blend_w = copy_w;
    }

    BOOL isFp16 = (res.dataType == MLMultiArrayDataTypeFloat16);
    if (comic_tensor_ensure_output_scratch(s, out_usable, isFp16) != 0) {
        return -5;
    }

    const size_t plane_stride_bytes = (size_t)out_usable;
    vImage_Buffer r8 = { .data = s->p8_out[0], .height = (vImagePixelCount)copy_h, .width = (vImagePixelCount)copy_w, .rowBytes = plane_stride_bytes };
    vImage_Buffer g8 = { .data = s->p8_out[1], .height = (vImagePixelCount)copy_h, .width = (vImagePixelCount)copy_w, .rowBytes = plane_stride_bytes };
    vImage_Buffer b8 = { .data = s->p8_out[2], .height = (vImagePixelCount)copy_h, .width = (vImagePixelCount)copy_w, .rowBytes = plane_stride_bytes };

    const NSInteger crop_off = (NSInteger)(out_discard + local_y0) * sh + (NSInteger)(out_discard + local_x0);
    if (isFp16) {
        uint16_t *base = (uint16_t *)res.dataPointer;
        const size_t src_row_bytes = (size_t)sh * sizeof(uint16_t);
        const size_t f32_row_bytes = (size_t)out_usable * sizeof(float);
        vImage_Buffer hr = { .data = base + 0 * sc + crop_off, .height = (vImagePixelCount)copy_h, .width = (vImagePixelCount)copy_w, .rowBytes = src_row_bytes };
        vImage_Buffer hg = { .data = base + 1 * sc + crop_off, .height = (vImagePixelCount)copy_h, .width = (vImagePixelCount)copy_w, .rowBytes = src_row_bytes };
        vImage_Buffer hb = { .data = base + 2 * sc + crop_off, .height = (vImagePixelCount)copy_h, .width = (vImagePixelCount)copy_w, .rowBytes = src_row_bytes };
        vImage_Buffer pr = { .data = s->pf_out[0], .height = (vImagePixelCount)copy_h, .width = (vImagePixelCount)copy_w, .rowBytes = f32_row_bytes };
        vImage_Buffer pg = { .data = s->pf_out[1], .height = (vImagePixelCount)copy_h, .width = (vImagePixelCount)copy_w, .rowBytes = f32_row_bytes };
        vImage_Buffer pb = { .data = s->pf_out[2], .height = (vImagePixelCount)copy_h, .width = (vImagePixelCount)copy_w, .rowBytes = f32_row_bytes };
        vImageConvert_Planar16FtoPlanarF(&hr, &pr, kvImageNoFlags);
        vImageConvert_Planar16FtoPlanarF(&hg, &pg, kvImageNoFlags);
        vImageConvert_Planar16FtoPlanarF(&hb, &pb, kvImageNoFlags);
        vImageConvert_PlanarFtoPlanar8(&pr, &r8, 1.0f, 0.0f, kvImageNoFlags);
        vImageConvert_PlanarFtoPlanar8(&pg, &g8, 1.0f, 0.0f, kvImageNoFlags);
        vImageConvert_PlanarFtoPlanar8(&pb, &b8, 1.0f, 0.0f, kvImageNoFlags);
    } else {
        float *base = (float *)res.dataPointer;
        const size_t src_row_bytes = (size_t)sh * sizeof(float);
        vImage_Buffer pr = { .data = base + 0 * sc + crop_off, .height = (vImagePixelCount)copy_h, .width = (vImagePixelCount)copy_w, .rowBytes = src_row_bytes };
        vImage_Buffer pg = { .data = base + 1 * sc + crop_off, .height = (vImagePixelCount)copy_h, .width = (vImagePixelCount)copy_w, .rowBytes = src_row_bytes };
        vImage_Buffer pb = { .data = base + 2 * sc + crop_off, .height = (vImagePixelCount)copy_h, .width = (vImagePixelCount)copy_w, .rowBytes = src_row_bytes };
        vImageConvert_PlanarFtoPlanar8(&pr, &r8, 1.0f, 0.0f, kvImageNoFlags);
        vImageConvert_PlanarFtoPlanar8(&pg, &g8, 1.0f, 0.0f, kvImageNoFlags);
        vImageConvert_PlanarFtoPlanar8(&pb, &b8, 1.0f, 0.0f, kvImageNoFlags);
    }

    if (h_blend_w > 0) {
        const int denom = 2 * h_blend_w;
        const unsigned char *sr_plane = s->p8_out[0];
        const unsigned char *sg_plane = s->p8_out[1];
        const unsigned char *sb_plane = s->p8_out[2];
        for (int r = 0; r < copy_h; r++) {
            const unsigned char *sr = sr_plane + (size_t)r * plane_stride_bytes;
            const unsigned char *sg = sg_plane + (size_t)r * plane_stride_bytes;
            const unsigned char *sb = sb_plane + (size_t)r * plane_stride_bytes;
            unsigned char *dst = out_rgb + ((size_t)(wy0 + r) * (size_t)ow + (size_t)wx0) * 3;
            for (int k = 0; k < h_blend_w; k++) {
                const int w_new = 2 * k + 1;
                const int w_old = denom - w_new;
                dst[0] = (unsigned char)((dst[0] * w_old + sr[k] * w_new + h_blend_w) / denom);
                dst[1] = (unsigned char)((dst[1] * w_old + sg[k] * w_new + h_blend_w) / denom);
                dst[2] = (unsigned char)((dst[2] * w_old + sb[k] * w_new + h_blend_w) / denom);
                dst += 3;
            }
        }
    }

    const int solid_w = copy_w - h_blend_w;
    if (solid_w > 0) {
        vImage_Buffer sr = { .data = s->p8_out[0] + h_blend_w, .height = (vImagePixelCount)copy_h, .width = (vImagePixelCount)solid_w, .rowBytes = plane_stride_bytes };
        vImage_Buffer sg = { .data = s->p8_out[1] + h_blend_w, .height = (vImagePixelCount)copy_h, .width = (vImagePixelCount)solid_w, .rowBytes = plane_stride_bytes };
        vImage_Buffer sb = { .data = s->p8_out[2] + h_blend_w, .height = (vImagePixelCount)copy_h, .width = (vImagePixelCount)solid_w, .rowBytes = plane_stride_bytes };
        vImage_Buffer dst = {
            .data = out_rgb + ((size_t)wy0 * (size_t)ow + (size_t)(wx0 + h_blend_w)) * 3,
            .height = (vImagePixelCount)copy_h,
            .width = (vImagePixelCount)solid_w,
            .rowBytes = (size_t)ow * 3
        };
        vImageConvert_Planar8toRGB888(&sr, &sg, &sb, &dst, kvImageNoFlags);
    }
    return 0;
}

static MLMultiArray *comic_tensor_extract_output(id<MLFeatureProvider> pred, NSString *preferredName) {
    if (!pred) {
        return nil;
    }
    MLFeatureValue *fv = preferredName.length > 0 ? [pred featureValueForName:preferredName] : nil;
    if (fv && fv.multiArrayValue) {
        return fv.multiArrayValue;
    }
    for (NSString *fname in pred.featureNames) {
        MLFeatureValue *cand = [pred featureValueForName:fname];
        if (cand && cand.multiArrayValue) {
            return cand.multiArrayValue;
        }
    }
    return nil;
}

static void comic_tensor_blend_v_overlap(
    const unsigned char *prev_rows,
    unsigned char *out_rgb,
    int ow,
    int by0,
    int bh
) {
    if (!prev_rows || bh <= 0) {
        return;
    }
    const size_t row_bytes = (size_t)ow * 3;
    const int denom = 2 * bh;
    for (int r = 0; r < bh; r++) {
        const int w_new = 2 * r + 1;
        const int w_old = denom - w_new;
        const unsigned char *old_row = prev_rows + (size_t)r * row_bytes;
        unsigned char *dst_row = out_rgb + (size_t)(by0 + r) * row_bytes;
        for (size_t c = 0; c < row_bytes; c++) {
            dst_row[c] = (unsigned char)((old_row[c] * w_old + dst_row[c] * w_new + bh) / denom);
        }
    }
}

static void comic_tensor_row_v_range(
    int ty,
    int ny,
    int height,
    int scale,
    int oh,
    int blend_overlap,
    int *out_dy0,
    int *out_wy0,
    int *out_wy1,
    int *out_v_blend_h
) {
    const int out_usable = kTensorUsable * scale;
    const int out_blend = kTensorBlend * scale;
    const int core_y = comic_tensor_tile_core(ty, ny, height);
    const int dy0 = core_y * scale;
    const int wy1 = (dy0 + out_usable < oh) ? (dy0 + out_usable) : oh;
    int wy0 = 0;
    int v_blend_h = 0;
    if (ty > 0) {
        const int prev_core_y = comic_tensor_tile_core(ty - 1, ny, height);
        const int prev_end_y = (prev_core_y + kTensorUsable) * scale;
        const int mid_y = (prev_end_y + dy0) / 2;
        if (blend_overlap) {
            const int overlap_y = prev_end_y - dy0;
            v_blend_h = (overlap_y < out_blend) ? overlap_y : out_blend;
            if (v_blend_h < 0) {
                v_blend_h = 0;
            }
            wy0 = mid_y - v_blend_h / 2;
        } else {
            wy0 = mid_y;
        }
    }
    *out_dy0 = dy0;
    *out_wy0 = wy0;
    *out_wy1 = wy1;
    *out_v_blend_h = v_blend_h;
}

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
) {
    if (slot < 0 || slot >= COMIC_TENSOR_SLOT_COUNT) {
        return -1;
    }
    if (scale != 2 && scale != 4) {
        return -1;
    }
    if (!rgb || !out_rgb || width <= 0 || height <= 0 || out_cap <= 0) {
        return -1;
    }
    const int64_t ow64 = (int64_t)width * (int64_t)scale;
    const int64_t oh64 = (int64_t)height * (int64_t)scale;
    if (ow64 <= 0 || oh64 <= 0 || ow64 > INT32_MAX || oh64 > INT32_MAX) {
        return -8;
    }
    const int64_t bytes64 = ow64 * oh64 * 3;
    if (bytes64 > (int64_t)out_cap) {
        return -8;
    }
    const int ow = (int)ow64;
    const int oh = (int)oh64;
    if (out_w) *out_w = ow;
    if (out_h) *out_h = oh;
    if (comic_tensor_cancelled(cancel_flag)) {
        return -9;
    }

    comic_tensor_ensure_slots();
    ComicTensorSlot *s = &g_slots[slot];
    [s->lock lock];
    MLModel *model = s->model;
    if (!model) {
        [s->lock unlock];
        return -4;
    }
    NSString *outName = s->output_name ?: @"output";
    if (comic_tensor_ensure_inputs(s, comic_tensor_model_input_type(model, s->input_name)) != 0) {
        [s->lock unlock];
        return -5;
    }

    int rc = 0;
    @autoreleasepool {
        const int nx = comic_tensor_axis_count(width);
        const int ny = comic_tensor_axis_count(height);
        const int ntiles = nx * ny;
        if (ntiles <= 0) {
            [s->lock unlock];
            return -1;
        }
        const int out_usable = kTensorUsable * scale;
        const int out_blend = kTensorBlend * scale;
        const size_t row_bytes = (size_t)ow * 3;

        /* Ping-pong input fill / prediction overlap, matching realcugan_coreml.m. */
        int fill_rc = comic_tensor_fill_tile(
            s,
            s->in0,
            rgb,
            width,
            height,
            comic_tensor_tile_core(0, nx, width) - kTensorDiscard,
            comic_tensor_tile_core(0, ny, height) - kTensorDiscard
        );
        if (fill_rc != 0) {
            [s->lock unlock];
            return fill_rc;
        }

        __block id<MLFeatureProvider> pred = nil;
        __block NSError *err = nil;
        dispatch_semaphore_t sem = dispatch_semaphore_create(0);
        {
            s->feat0.array = s->in0;
            ComicTensorInput *feat = s->feat0;
            dispatch_async(s->pred_q, ^{
                @autoreleasepool {
                    pred = [model predictionFromFeatures:feat error:&err];
                }
                dispatch_semaphore_signal(sem);
            });
        }

        int cur_dy0 = 0;
        int cur_wy0 = 0;
        int cur_wy1 = 0;
        int cur_v_blend_h = 0;
        int saved_row_ty = -1;

        for (int t = 0; t < ntiles; t++) {
            if (comic_tensor_cancelled(cancel_flag)) {
                dispatch_semaphore_wait(sem, DISPATCH_TIME_FOREVER);
                rc = -9;
                break;
            }
            if (t + 1 < ntiles) {
                const int ntx = (t + 1) % nx;
                const int nty = (t + 1) / nx;
                MLMultiArray *nxt = ((t + 1) % 2) == 0 ? s->in0 : s->in1;
                int nrc = comic_tensor_fill_tile(
                    s,
                    nxt,
                    rgb,
                    width,
                    height,
                    comic_tensor_tile_core(ntx, nx, width) - kTensorDiscard,
                    comic_tensor_tile_core(nty, ny, height) - kTensorDiscard
                );
                if (nrc != 0) {
                    dispatch_semaphore_wait(sem, DISPATCH_TIME_FOREVER);
                    rc = nrc;
                    break;
                }
            }

            dispatch_semaphore_wait(sem, DISPATCH_TIME_FOREVER);
            id<MLFeatureProvider> done = pred;
            NSError *doneErr = err;
            pred = nil;
            err = nil;

            const int tx = t % nx;
            const int ty = t / nx;
            BOOL kicked = NO;
            if (t + 1 < ntiles && done) {
                sem = dispatch_semaphore_create(0);
                MLMultiArray *nxtIn = ((t + 1) % 2) == 0 ? s->in0 : s->in1;
                ComicTensorInput *feat = ((t + 1) % 2) == 0 ? s->feat0 : s->feat1;
                feat.array = nxtIn;
                dispatch_async(s->pred_q, ^{
                    @autoreleasepool {
                        pred = [model predictionFromFeatures:feat error:&err];
                    }
                    dispatch_semaphore_signal(sem);
                });
                kicked = YES;
            }

            if (!done) {
                if (doneErr) {
                    NSLog(@"tensor-coreml slot %d predict failed: %@", slot, doneErr.localizedDescription);
                }
                rc = -6;
                break;
            }

            if (tx == 0) {
                comic_tensor_row_v_range(
                    ty, ny, height, scale, oh, blend_overlap,
                    &cur_dy0, &cur_wy0, &cur_wy1, &cur_v_blend_h
                );
                if (blend_overlap && ty > 0 && cur_v_blend_h > 0) {
                    const size_t save_bytes = (size_t)cur_v_blend_h * row_bytes;
                    if (comic_tensor_ensure_v_overlap(s, save_bytes) != 0) {
                        if (kicked) {
                            dispatch_semaphore_wait(sem, DISPATCH_TIME_FOREVER);
                        }
                        rc = -5;
                        break;
                    }
                    memcpy(
                        s->v_overlap_buf,
                        out_rgb + (size_t)cur_wy0 * row_bytes,
                        save_bytes
                    );
                    saved_row_ty = ty;
                } else {
                    saved_row_ty = -1;
                }
            }

            const int core_x = comic_tensor_tile_core(tx, nx, width);
            const int dx0 = core_x * scale;
            const int wx1 = (dx0 + out_usable < ow) ? (dx0 + out_usable) : ow;
            int wx0 = 0;
            int h_blend_w = 0;
            if (tx > 0) {
                const int prev_core_x = comic_tensor_tile_core(tx - 1, nx, width);
                const int prev_end_x = (prev_core_x + kTensorUsable) * scale;
                const int mid_x = (prev_end_x + dx0) / 2;
                if (blend_overlap) {
                    const int overlap_x = prev_end_x - dx0;
                    h_blend_w = (overlap_x < out_blend) ? overlap_x : out_blend;
                    if (h_blend_w < 0) {
                        h_blend_w = 0;
                    }
                    wx0 = mid_x - h_blend_w / 2;
                } else {
                    wx0 = mid_x;
                }
            }

            MLMultiArray *outArr = comic_tensor_extract_output(done, outName);
            int wrc = comic_tensor_write_tile_out(
                s,
                outArr,
                scale,
                out_rgb,
                ow,
                oh,
                dx0,
                cur_dy0,
                wx0,
                wx1,
                cur_wy0,
                cur_wy1,
                h_blend_w
            );
            if (wrc != 0) {
                if (kicked) {
                    dispatch_semaphore_wait(sem, DISPATCH_TIME_FOREVER);
                }
                rc = wrc;
                break;
            }

            if (tx == nx - 1 && saved_row_ty == ty && cur_v_blend_h > 0) {
                comic_tensor_blend_v_overlap(
                    s->v_overlap_buf,
                    out_rgb,
                    ow,
                    cur_wy0,
                    cur_v_blend_h
                );
            }
        }
    }
    [s->lock unlock];
    return rc;
}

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
) {
    return comic_tensor_coreml_enhance_rgb_ex(
        slot, scale, rgb, width, height, out_rgb, out_cap, out_w, out_h, cancel_flag, 1
    );
}
