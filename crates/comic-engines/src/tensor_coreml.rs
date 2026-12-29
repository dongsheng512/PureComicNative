//! Shared Rust bindings for the 4-slot tensor Core ML inference kernel (`tensor_coreml.m`).

use crate::EngineError;
use image::RgbImage;
use std::path::Path;
use std::sync::atomic::{AtomicI32, Ordering};
use std::sync::Arc;
use tokio_util::sync::CancellationToken;

pub const SLOT_SPAN: i32 = 0;
pub const SLOT_APISR_2X: i32 = 1;
pub const SLOT_APISR_4X: i32 = 2;
pub const SLOT_MANGAJANAI: i32 = 3;

#[cfg(target_os = "macos")]
mod ffi {
    use std::os::raw::{c_char, c_int, c_uchar};
    unsafe extern "C" {
        pub fn comic_tensor_coreml_load(slot: c_int, model_path: *const c_char) -> c_int;
        pub fn comic_tensor_coreml_unload(slot: c_int);
        pub fn comic_tensor_coreml_unload_all();
        pub fn comic_tensor_coreml_enhance_rgb_ex(
            slot: c_int,
            scale: c_int,
            rgb: *const c_uchar,
            width: c_int,
            height: c_int,
            out_rgb: *mut c_uchar,
            out_cap: c_int,
            out_w: *mut c_int,
            out_h: *mut c_int,
            cancel_flag: *const c_int,
            blend_overlap: c_int,
        ) -> c_int;
    }
}

pub(crate) fn load(slot: i32, model_path: &Path, label: &str) -> Result<(), EngineError> {
    #[cfg(not(target_os = "macos"))]
    {
        let _ = (slot, model_path, label);
        Err(EngineError::Process("仅 macOS 支持 Core ML".into()))
    }
    #[cfg(target_os = "macos")]
    {
        use std::ffi::CString;
        let c = CString::new(model_path.to_string_lossy().as_bytes())
            .map_err(|e| EngineError::Process(e.to_string()))?;
        let rc = unsafe { ffi::comic_tensor_coreml_load(slot, c.as_ptr()) };
        if rc != 0 {
            return Err(EngineError::Process(format!(
                "{label} Core ML 加载失败 ({rc}): {}",
                model_path.display()
            )));
        }
        Ok(())
    }
}

pub(crate) fn unload(slot: i32) {
    #[cfg(target_os = "macos")]
    unsafe {
        ffi::comic_tensor_coreml_unload(slot);
    }
    #[cfg(not(target_os = "macos"))]
    let _ = slot;
}

pub(crate) fn unload_all() {
    #[cfg(target_os = "macos")]
    unsafe {
        ffi::comic_tensor_coreml_unload_all();
    }
}

pub(crate) fn enhance_rgb(
    slot: i32,
    scale: u32,
    label: &str,
    rgb: &RgbImage,
    blend: bool,
    cancel: &CancellationToken,
) -> Result<RgbImage, EngineError> {
    if cancel.is_cancelled() {
        return Err(EngineError::Cancelled);
    }
    if scale != 2 && scale != 4 {
        return Err(EngineError::Process(format!("不支持的倍率: {scale}")));
    }
    let src_w = rgb.width();
    let src_h = rgb.height();
    if src_w == 0 || src_h == 0 {
        return Err(EngineError::Image("空图像".into()));
    }
    let out_w = src_w.saturating_mul(scale);
    let out_h = src_h.saturating_mul(scale);
    let cap = (out_w as usize)
        .checked_mul(out_h as usize)
        .and_then(|n| n.checked_mul(3))
        .ok_or_else(|| EngineError::Image("输出尺寸过大".into()))?;
    let cap_i32 = i32::try_from(cap).map_err(|_| EngineError::Image("输出尺寸过大".into()))?;

    #[cfg_attr(not(target_os = "macos"), allow(unused_mut))]
    let mut out_buf = vec![0u8; cap];
    #[cfg_attr(not(target_os = "macos"), allow(unused_mut))]
    let mut ow = 0i32;
    #[cfg_attr(not(target_os = "macos"), allow(unused_mut))]
    let mut oh = 0i32;

    let cancel_flag = Arc::new(AtomicI32::new(0));
    if cancel.is_cancelled() {
        cancel_flag.store(1, Ordering::Release);
    }
    let flag = cancel_flag.clone();
    let token = cancel.clone();
    let watcher = match tokio::runtime::Handle::try_current() {
        Ok(_) => Some(tokio::spawn(async move {
            token.cancelled().await;
            flag.store(1, Ordering::Release);
        })),
        Err(_) => None,
    };

    #[cfg(target_os = "macos")]
    let rc = unsafe {
        ffi::comic_tensor_coreml_enhance_rgb_ex(
            slot,
            scale as i32,
            rgb.as_raw().as_ptr(),
            src_w as i32,
            src_h as i32,
            out_buf.as_mut_ptr(),
            cap_i32,
            &mut ow,
            &mut oh,
            cancel_flag.as_ptr() as *const std::os::raw::c_int,
            i32::from(blend),
        )
    };
    #[cfg(not(target_os = "macos"))]
    let rc = {
        let _ = (
            slot,
            &out_buf,
            &ow,
            &oh,
            &cancel_flag,
            &rgb,
            cap_i32,
            scale,
            blend,
        );
        -1
    };
    if let Some(w) = watcher {
        w.abort();
    }

    if cancel.is_cancelled() || rc == -9 {
        return Err(EngineError::Cancelled);
    }
    if rc != 0 {
        return Err(EngineError::Process(format!(
            "{label} Core ML 推理失败 ({rc})"
        )));
    }
    let ow = if ow > 0 { ow as u32 } else { out_w };
    let oh = if oh > 0 { oh as u32 } else { out_h };
    if ow > out_w || oh > out_h || (ow as u64).saturating_mul(oh as u64) * 3 > cap as u64 {
        return Err(EngineError::Image(format!(
            "Core ML 返回异常输出尺寸 {ow}x{oh}（预期 ≤ {out_w}x{out_h}）"
        )));
    }
    out_buf.truncate(ow as usize * oh as usize * 3);
    RgbImage::from_raw(ow, oh, out_buf).ok_or_else(|| EngineError::Image("无法组装输出".into()))
}

#[cfg(test)]
pub(crate) fn test_lock() -> std::sync::MutexGuard<'static, ()> {
    static LOCK: std::sync::Mutex<()> = std::sync::Mutex::new(());
    LOCK.lock().unwrap_or_else(|e| e.into_inner())
}
