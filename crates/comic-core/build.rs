fn main() {
    #[cfg(target_os = "macos")]
    {
        println!("cargo:rerun-if-changed=src/pdf_macos.m");
        cc::Build::new()
            .file("src/pdf_macos.m")
            .flag("-fobjc-arc")
            .compile("comic_pdf_macos");
        println!("cargo:rustc-link-lib=framework=CoreGraphics");
        println!("cargo:rustc-link-lib=framework=ImageIO");
        println!("cargo:rustc-link-lib=framework=CoreFoundation");
    }
}
