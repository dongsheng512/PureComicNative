//! Native macOS PDF comic support via CoreGraphics + ImageIO (zero external binaries).

use crate::error::{AppError, AppResult};
use std::path::Path;

/// Default maximum rendered long side in pixels for PDF pages (~144 DPI capped at 2400px).
pub const DEFAULT_PDF_MAX_LONG_SIDE: u32 = 2400;

#[cfg(target_os = "macos")]
mod ffi {
    use std::os::raw::{c_char, c_int};
    unsafe extern "C" {
        pub fn comic_pdf_page_count(path: *const c_char) -> c_int;
        pub fn comic_pdf_render_page_png(
            path: *const c_char,
            page_index: c_int,
            max_long_side: c_int,
            out_png_path: *const c_char,
        ) -> c_int;
    }
}

pub fn page_count(path: &Path) -> AppResult<u32> {
    #[cfg(not(target_os = "macos"))]
    {
        let _ = path;
        Err(AppError::unsupported("当前平台暂不支持 PDF 阅读"))
    }
    #[cfg(target_os = "macos")]
    {
        use std::ffi::CString;
        let c = CString::new(path.to_string_lossy().as_bytes())
            .map_err(|_| AppError::invalid("PDF 路径包含非法空字节"))?;
        let rc = unsafe { ffi::comic_pdf_page_count(c.as_ptr()) };
        match rc {
            n if n > 0 => Ok(n as u32),
            0 => Err(AppError::unsupported("PDF 不包含任何页面")),
            -3 => Err(AppError::unsupported("PDF 已加密，无法打开")),
            _ => Err(AppError::unsupported(format!(
                "无法打开 PDF 文件 ({rc}): {}",
                path.display()
            ))),
        }
    }
}

pub fn list_pdf_page_names(path: &Path) -> AppResult<Vec<String>> {
    let count = page_count(path)?;
    Ok((0..count)
        .map(|i| format!("page_{:04}.png", i + 1))
        .collect())
}

pub fn render_page_png(
    path: &Path,
    page_index: u32,
    max_long_side: u32,
    out_png: &Path,
) -> AppResult<()> {
    #[cfg(not(target_os = "macos"))]
    {
        let _ = (path, page_index, max_long_side, out_png);
        Err(AppError::unsupported("当前平台暂不支持 PDF 渲染"))
    }
    #[cfg(target_os = "macos")]
    {
        use std::ffi::CString;
        if let Some(parent) = out_png.parent() {
            std::fs::create_dir_all(parent)?;
        }
        let c_in = CString::new(path.to_string_lossy().as_bytes())
            .map_err(|_| AppError::invalid("PDF 路径包含非法空字节"))?;
        let c_out = CString::new(out_png.to_string_lossy().as_bytes())
            .map_err(|_| AppError::invalid("输出路径包含非法空字节"))?;
        let rc = unsafe {
            ffi::comic_pdf_render_page_png(
                c_in.as_ptr(),
                page_index as std::os::raw::c_int,
                max_long_side as std::os::raw::c_int,
                c_out.as_ptr(),
            )
        };
        if rc == 0 {
            Ok(())
        } else if rc == -3 {
            Err(AppError::unsupported("PDF 已加密，无法渲染"))
        } else if rc == -4 {
            Err(AppError::invalid(format!("PDF 页索引越界: {page_index}")))
        } else {
            Err(AppError::internal(format!(
                "PDF 第 {} 页渲染失败 ({rc})",
                page_index + 1
            )))
        }
    }
}
