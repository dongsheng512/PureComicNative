//! NEON SIMD Lanczos3 resizing via `fast_image_resize` with scalar fallback.

use fast_image_resize::images::{Image, ImageRef};
use fast_image_resize::{FilterType, PixelType, ResizeAlg, ResizeOptions, Resizer};
use image::{DynamicImage, GrayAlphaImage, GrayImage, RgbImage, RgbaImage};

fn lanczos3_options() -> ResizeOptions {
    ResizeOptions::new().resize_alg(ResizeAlg::Convolution(FilterType::Lanczos3))
}

/// Resize an `RgbImage` to `(dst_w, dst_h)` using SIMD Lanczos3.
pub fn resize_rgb_lanczos3(src: &RgbImage, dst_w: u32, dst_h: u32) -> RgbImage {
    let dst_w = dst_w.max(1);
    let dst_h = dst_h.max(1);
    let src_w = src.width();
    let src_h = src.height();
    if src_w == 0 || src_h == 0 || (src_w == dst_w && src_h == dst_h) {
        return src.clone();
    }
    if let Ok(src_img) = ImageRef::new(src_w, src_h, src.as_raw(), PixelType::U8x3) {
        let mut dst_img = Image::new(dst_w, dst_h, PixelType::U8x3);
        let mut resizer = Resizer::new();
        if resizer
            .resize(&src_img, &mut dst_img, Some(&lanczos3_options()))
            .is_ok()
        {
            if let Some(rgb) = RgbImage::from_raw(dst_w, dst_h, dst_img.into_vec()) {
                return rgb;
            }
        }
    }
    image::imageops::resize(src, dst_w, dst_h, image::imageops::FilterType::Lanczos3)
}

/// Aspect-ratio-preserving fit matching `DynamicImage::resize(max_w, max_h, Lanczos3)`.
pub fn resize_dynamic_lanczos3(src: &DynamicImage, max_w: u32, max_h: u32) -> DynamicImage {
    let w = src.width();
    let h = src.height();
    if w == 0 || h == 0 || max_w == 0 || max_h == 0 || (w <= max_w && h <= max_h) {
        return src.clone();
    }
    let scale = (f64::from(max_w) / f64::from(w)).min(f64::from(max_h) / f64::from(h));
    let nw = (f64::from(w) * scale).round().max(1.0) as u32;
    let nh = (f64::from(h) * scale).round().max(1.0) as u32;
    if nw == w && nh == h {
        return src.clone();
    }
    let opts = lanczos3_options();
    let mut resizer = Resizer::new();
    match src {
        DynamicImage::ImageRgb8(rgb) => DynamicImage::ImageRgb8(resize_rgb_lanczos3(rgb, nw, nh)),
        DynamicImage::ImageRgba8(rgba) => {
            if let Ok(src_img) = ImageRef::new(w, h, rgba.as_raw(), PixelType::U8x4) {
                let mut dst_img = Image::new(nw, nh, PixelType::U8x4);
                if resizer.resize(&src_img, &mut dst_img, Some(&opts)).is_ok() {
                    if let Some(out) = RgbaImage::from_raw(nw, nh, dst_img.into_vec()) {
                        return DynamicImage::ImageRgba8(out);
                    }
                }
            }
            src.resize_exact(nw, nh, image::imageops::FilterType::Lanczos3)
        }
        DynamicImage::ImageLuma8(gray) => {
            if let Ok(src_img) = ImageRef::new(w, h, gray.as_raw(), PixelType::U8) {
                let mut dst_img = Image::new(nw, nh, PixelType::U8);
                if resizer.resize(&src_img, &mut dst_img, Some(&opts)).is_ok() {
                    if let Some(out) = GrayImage::from_raw(nw, nh, dst_img.into_vec()) {
                        return DynamicImage::ImageLuma8(out);
                    }
                }
            }
            src.resize_exact(nw, nh, image::imageops::FilterType::Lanczos3)
        }
        DynamicImage::ImageLumaA8(ga) => {
            if let Ok(src_img) = ImageRef::new(w, h, ga.as_raw(), PixelType::U8x2) {
                let mut dst_img = Image::new(nw, nh, PixelType::U8x2);
                if resizer.resize(&src_img, &mut dst_img, Some(&opts)).is_ok() {
                    if let Some(out) = GrayAlphaImage::from_raw(nw, nh, dst_img.into_vec()) {
                        return DynamicImage::ImageLumaA8(out);
                    }
                }
            }
            src.resize_exact(nw, nh, image::imageops::FilterType::Lanczos3)
        }
        _ => src.resize_exact(nw, nh, image::imageops::FilterType::Lanczos3),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn simd_lanczos3_matches_scalar_dimensions_and_pixels() {
        let mut src = RgbImage::new(160, 120);
        for y in 0..120u32 {
            for x in 0..160u32 {
                let r = ((x * 3 + y * 5) % 256) as u8;
                let g = ((x * 7 + y * 2) % 256) as u8;
                let b = ((x * 11 + y * 13) % 256) as u8;
                src.put_pixel(x, y, image::Rgb([r, g, b]));
            }
        }
        let simd = resize_rgb_lanczos3(&src, 80, 60);
        let scalar = image::imageops::resize(&src, 80, 60, image::imageops::FilterType::Lanczos3);
        assert_eq!(simd.dimensions(), (80, 60));
        let mut sum_abs = 0u64;
        for (a, b) in simd.as_raw().iter().zip(scalar.as_raw().iter()) {
            sum_abs += a.abs_diff(*b) as u64;
        }
        let mad = sum_abs as f64 / simd.as_raw().len() as f64;
        assert!(mad < 1.5, "mean abs diff too high: {mad}");

        let dyn_src = DynamicImage::ImageRgb8(src);
        let dyn_out = resize_dynamic_lanczos3(&dyn_src, 100, 100);
        assert_eq!((dyn_out.width(), dyn_out.height()), (100, 75));
    }
}
