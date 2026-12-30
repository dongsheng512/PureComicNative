import AppKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

public enum PageExporter {
    /// Builds a filesystem-safe default filename `<sanitizedTitle>_p<1BasedPage>.<ext>`.
    public static func suggestedFileName(
        title: String,
        pageIndex: Int,
        fileExtension: String
    ) -> String {
        let invalidChars = CharacterSet(charactersIn: "/\\:*?\"<>|\u{0000}")
            .union(.controlCharacters)
            .union(.newlines)
        let scalars = title.unicodeScalars.map { invalidChars.contains($0) ? Character("_") : Character($0) }
        var sanitized = String(scalars)
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
        while sanitized.contains("__") {
            sanitized = sanitized.replacingOccurrences(of: "__", with: "_")
        }
        sanitized = sanitized.trimmingCharacters(in: CharacterSet(charactersIn: "_ "))
        if sanitized.isEmpty {
            sanitized = "page"
        }

        let cleanedExt = fileExtension
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
            .lowercased()
        let ext = cleanedExt.isEmpty ? "png" : cleanedExt
        let pageNumber = max(1, pageIndex + 1)
        return "\(sanitized)_p\(pageNumber).\(ext)"
    }

    private enum ExportPayload {
        case file(URL)
        case image(NSImage)
    }

    @MainActor
    public static func exportCurrentPage(from vm: ReaderViewModel) {
        let idx = vm.pageIndex
        let preferEnhanced = vm.aiEnhanceOn && !vm.showOriginalComparison
        guard var payload = resolvePayload(from: vm, pageIndex: idx, preferEnhanced: preferEnhanced) else {
            vm.showEdgeToast("当前页面尚未加载，无法导出")
            return
        }

        if vm.autoCropMargins,
           let cropRect = vm.cropRects[idx],
           !MarginCropAnalyzer.isFullRect(cropRect),
           let croppedImage = applyCrop(to: payload, rect: cropRect) {
            payload = .image(croppedImage)
        }

        let ext: String
        switch payload {
        case .file(let url):
            let e = url.pathExtension.lowercased()
            ext = e.isEmpty ? "png" : e
        case .image:
            ext = "png"
        }

        let panel = NSSavePanel()
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        panel.nameFieldStringValue = suggestedFileName(
            title: vm.bookTitle,
            pageIndex: idx,
            fileExtension: ext
        )
        if let utType = UTType(filenameExtension: ext) {
            panel.allowedContentTypes = [utType]
        } else {
            panel.allowedContentTypes = [.png]
        }

        let finish: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .OK, let destination = panel.url else { return }
            do {
                try writePayload(payload, to: destination)
                vm.showEdgeToast("已导出第 \(idx + 1) 页")
            } catch {
                vm.showEdgeToast("导出失败：\(error.localizedDescription)")
            }
        }

        if let window = vm.hostWindow {
            panel.beginSheetModal(for: window, completionHandler: finish)
        } else {
            finish(panel.runModal())
        }
    }

    @MainActor
    private static func resolvePayload(
        from vm: ReaderViewModel,
        pageIndex idx: Int,
        preferEnhanced: Bool
    ) -> ExportPayload? {
        let fm = FileManager.default
        if preferEnhanced {
            if let enhPath = vm.enhancedFiles[idx]?.path, fm.fileExists(atPath: enhPath) {
                return .file(URL(fileURLWithPath: enhPath))
            }
            if let enhImg = vm.enhancedImages[idx] {
                return .image(enhImg)
            }
            if let instantImg = vm.instantPreviewImages[idx] {
                return .image(instantImg)
            }
            if let origPath = vm.originalFiles[idx]?.path, fm.fileExists(atPath: origPath) {
                return .file(URL(fileURLWithPath: origPath))
            }
            if let origImg = vm.originalImages[idx] {
                return .image(origImg)
            }
        } else {
            if let origPath = vm.originalFiles[idx]?.path, fm.fileExists(atPath: origPath) {
                return .file(URL(fileURLWithPath: origPath))
            }
            if let origImg = vm.originalImages[idx] {
                return .image(origImg)
            }
            if let enhPath = vm.enhancedFiles[idx]?.path, fm.fileExists(atPath: enhPath) {
                return .file(URL(fileURLWithPath: enhPath))
            }
            if let enhImg = vm.enhancedImages[idx] {
                return .image(enhImg)
            }
        }
        return nil
    }

    private static func applyCrop(to payload: ExportPayload, rect: CGRect) -> NSImage? {
        let sourceCG: CGImage?
        switch payload {
        case .file(let url):
            if let source = CGImageSourceCreateWithURL(url as CFURL, nil) {
                sourceCG = CGImageSourceCreateImageAtIndex(source, 0, nil)
            } else {
                sourceCG = nil
            }
        case .image(let image):
            sourceCG = image.cgImage(forProposedRect: nil, context: nil, hints: nil)
        }
        guard let cg = sourceCG,
              let cropped = MarginCropAnalyzer.cropping(cg, toNormalizedRect: rect) else {
            return nil
        }
        return NSImage(cgImage: cropped, size: NSSize(width: cropped.width, height: cropped.height))
    }

    private static func writePayload(_ payload: ExportPayload, to destination: URL) throws {
        let fm = FileManager.default
        switch payload {
        case .file(let sourceURL):
            if sourceURL.standardizedFileURL == destination.standardizedFileURL {
                return
            }
            if fm.fileExists(atPath: destination.path) {
                try fm.removeItem(at: destination)
            }
            try fm.copyItem(at: sourceURL, to: destination)
        case .image(let image):
            guard let tiff = image.tiffRepresentation,
                  let rep = NSBitmapImageRep(data: tiff),
                  let data = rep.representation(using: .png, properties: [:]) else {
                throw NSError(
                    domain: "PageExporter",
                    code: 1,
                    userInfo: [NSLocalizedDescriptionKey: "无法将当前页面编码为 PNG"]
                )
            }
            try data.write(to: destination, options: .atomic)
        }
    }
}
