#include <CoreFoundation/CoreFoundation.h>
#include <CoreGraphics/CoreGraphics.h>
#include <ImageIO/ImageIO.h>
#include <math.h>
#include <stdlib.h>
#include <string.h>

static CFURLRef comic_cfurl_from_utf8(const char *path) {
    if (!path || path[0] == '\0') {
        return NULL;
    }
    return CFURLCreateFromFileSystemRepresentation(
        kCFAllocatorDefault,
        (const UInt8 *)path,
        (CFIndex)strlen(path),
        false
    );
}

int comic_pdf_page_count(const char *path) {
    CFURLRef url = comic_cfurl_from_utf8(path);
    if (!url) {
        return -1;
    }
    CGPDFDocumentRef doc = CGPDFDocumentCreateWithURL(url);
    CFRelease(url);
    if (!doc) {
        return -2;
    }
    if (CGPDFDocumentIsEncrypted(doc) && !CGPDFDocumentIsUnlocked(doc)) {
        CGPDFDocumentRelease(doc);
        return -3;
    }
    size_t count = CGPDFDocumentGetNumberOfPages(doc);
    CGPDFDocumentRelease(doc);
    return (int)count;
}

int comic_pdf_render_page_png(
    const char *path,
    int page_index,
    int max_long_side,
    const char *out_png_path
) {
    if (!path || !out_png_path || page_index < 0) {
        return -1;
    }
    CFURLRef url = comic_cfurl_from_utf8(path);
    if (!url) {
        return -1;
    }
    CGPDFDocumentRef doc = CGPDFDocumentCreateWithURL(url);
    CFRelease(url);
    if (!doc) {
        return -2;
    }
    if (CGPDFDocumentIsEncrypted(doc) && !CGPDFDocumentIsUnlocked(doc)) {
        CGPDFDocumentRelease(doc);
        return -3;
    }
    size_t count = CGPDFDocumentGetNumberOfPages(doc);
    if ((size_t)page_index >= count) {
        CGPDFDocumentRelease(doc);
        return -4;
    }
    /* CGPDFDocument pages are 1-based */
    CGPDFPageRef page = CGPDFDocumentGetPage(doc, (size_t)page_index + 1);
    if (!page) {
        CGPDFDocumentRelease(doc);
        return -5;
    }

    CGRect box = CGPDFPageGetBoxRect(page, kCGPDFCropBox);
    if (box.size.width <= 0.0 || box.size.height <= 0.0) {
        box = CGPDFPageGetBoxRect(page, kCGPDFMediaBox);
    }
    if (box.size.width <= 0.0 || box.size.height <= 0.0) {
        CGPDFDocumentRelease(doc);
        return -6;
    }

    int rot = CGPDFPageGetRotationAngle(page) % 360;
    if (rot < 0) {
        rot += 360;
    }
    double page_w = (rot == 90 || rot == 270) ? box.size.height : box.size.width;
    double page_h = (rot == 90 || rot == 270) ? box.size.width : box.size.height;
    double long_side = page_w > page_h ? page_w : page_h;

    double target_cap = max_long_side > 0 ? (double)max_long_side : 2400.0;
    /* 默认按 2x 渲染（约 144 DPI），同时夹在 target_cap 内避免超大 PDF 爆内存 */
    double scale = 2.0;
    if (long_side * scale > target_cap) {
        scale = target_cap / long_side;
    }
    if (scale < 0.25) {
        scale = 0.25;
    }

    size_t out_w = (size_t)llround(page_w * scale);
    size_t out_h = (size_t)llround(page_h * scale);
    if (out_w < 1) out_w = 1;
    if (out_h < 1) out_h = 1;

    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(
        NULL,
        out_w,
        out_h,
        8,
        out_w * 4,
        cs,
        kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big
    );
    CGColorSpaceRelease(cs);
    if (!ctx) {
        CGPDFDocumentRelease(doc);
        return -7;
    }

    /* 铺纯白底，避免透明背景 PDF 在暗色画布下变黑 */
    CGContextSetRGBFillColor(ctx, 1.0, 1.0, 1.0, 1.0);
    CGContextFillRect(ctx, CGRectMake(0, 0, (CGFloat)out_w, (CGFloat)out_h));
    CGContextSetInterpolationQuality(ctx, kCGInterpolationHigh);

    CGAffineTransform transform = CGPDFPageGetDrawingTransform(
        page,
        kCGPDFCropBox,
        CGRectMake(0, 0, (CGFloat)out_w, (CGFloat)out_h),
        0,
        true
    );
    CGContextConcatCTM(ctx, transform);
    CGContextDrawPDFPage(ctx, page);

    CGImageRef image = CGBitmapContextCreateImage(ctx);
    CGContextRelease(ctx);
    CGPDFDocumentRelease(doc);
    if (!image) {
        return -8;
    }

    CFURLRef out_url = comic_cfurl_from_utf8(out_png_path);
    if (!out_url) {
        CGImageRelease(image);
        return -9;
    }
    CGImageDestinationRef dest = CGImageDestinationCreateWithURL(
        out_url,
        CFSTR("public.png"),
        1,
        NULL
    );
    CFRelease(out_url);
    if (!dest) {
        CGImageRelease(image);
        return -10;
    }
    CGImageDestinationAddImage(dest, image, NULL);
    bool ok = CGImageDestinationFinalize(dest);
    CFRelease(dest);
    CGImageRelease(image);
    return ok ? 0 : -11;
}
