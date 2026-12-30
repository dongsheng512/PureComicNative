import AppKit
import CoreGraphics
import Foundation
import Metal

/// Lightweight real-time color adjustments applied via Metal compute shader.
public struct ReaderColorFilter: Codable, Sendable, Equatable {
    /// Paper whitening / yellowing neutralization (`0.0...1.0`).
    public var deyellow: Float
    /// Midtone contrast multiplier around 0.5 (`0.8...1.4`).
    public var contrast: Float
    /// Power-law gamma adjustment (`0.7...1.4`).
    public var gamma: Float
    /// Warm night reading tint reducing blue channel (`0.0...1.0`).
    public var warmNight: Float

    public init(
        deyellow: Float = 0.0,
        contrast: Float = 1.0,
        gamma: Float = 1.0,
        warmNight: Float = 0.0
    ) {
        self.deyellow = deyellow
        self.contrast = contrast
        self.gamma = gamma
        self.warmNight = warmNight
    }

    public var isIdentity: Bool {
        abs(deyellow) < 1e-4
            && abs(contrast - 1.0) < 1e-4
            && abs(gamma - 1.0) < 1e-4
            && abs(warmNight) < 1e-4
    }

    public static let identity = ReaderColorFilter()

    fileprivate var clamped: ReaderColorFilter {
        ReaderColorFilter(
            deyellow: min(max(deyellow, 0.0), 1.0),
            contrast: min(max(contrast, 0.8), 1.4),
            gamma: min(max(gamma, 0.7), 1.4),
            warmNight: min(max(warmNight, 0.0), 1.0)
        )
    }
}

/// Hardware-accelerated (~5-15ms) Metal compute shader providing an instant
/// contrast-adaptive line-art sharpening & deblur preview while full Core ML
/// super-resolution runs asynchronously in the background.
public final class MetalInstantEnhancer: @unchecked Sendable {
    public static let shared = MetalInstantEnhancer()

    private struct ColorFilterUniforms {
        var deyellow: Float
        var contrast: Float
        var gamma: Float
        var warmNight: Float
    }

    private let device: MTLDevice?
    private let queue: MTLCommandQueue?
    private let pipeline: MTLComputePipelineState?
    private let colorFilterPipeline: MTLComputePipelineState?

    private static let shaderSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct ColorFilterUniforms {
        float deyellow;
        float contrast;
        float gamma;
        float warmNight;
    };

    inline float luma601(float3 c) {
        return dot(c, float3(0.299f, 0.587f, 0.114f));
    }

    kernel void comic_instant_enhance(
        texture2d<float, access::read> inTex [[texture(0)]],
        texture2d<float, access::write> outTex [[texture(1)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        uint w = inTex.get_width();
        uint h = inTex.get_height();
        if (gid.x >= w || gid.y >= h) {
            return;
        }

        int x = int(gid.x);
        int y = int(gid.y);
        int xm1 = max(x - 1, 0);
        int xp1 = min(x + 1, int(w) - 1);
        int ym1 = max(y - 1, 0);
        int yp1 = min(y + 1, int(h) - 1);

        float4 c4 = inTex.read(gid);
        float3 c  = c4.rgb;
        float3 n  = inTex.read(uint2(x, ym1)).rgb;
        float3 s  = inTex.read(uint2(x, yp1)).rgb;
        float3 w3 = inTex.read(uint2(xm1, y)).rgb;
        float3 e3 = inTex.read(uint2(xp1, y)).rgb;

        float3 nw = inTex.read(uint2(xm1, ym1)).rgb;
        float3 ne = inTex.read(uint2(xp1, ym1)).rgb;
        float3 sw = inTex.read(uint2(xm1, yp1)).rgb;
        float3 se = inTex.read(uint2(xp1, yp1)).rgb;

        // FidelityFX CAS-style local min/max contrast-adaptive sharpening
        float3 mnRGB = min(min(min(n, s), min(w3, e3)), c);
        float3 mxRGB = max(max(max(n, s), max(w3, e3)), c);
        float3 mnRGB2 = min(mnRGB, min(min(nw, ne), min(sw, se)));
        float3 mxRGB2 = max(mxRGB, max(max(nw, ne), max(sw, se)));
        mnRGB = (mnRGB + mnRGB2) * 0.5f;
        mxRGB = (mxRGB + mxRGB2) * 0.5f;

        float3 rcpMRGB = 1.0f / max(mxRGB, float3(1e-4f));
        float3 ampRGB = saturate(min(mnRGB, 2.0f - mxRGB) * rcpMRGB);
        ampRGB = sqrt(ampRGB);

        // Strong enough to crisp scanned manga lines without ringing screentones
        const float peak = -1.0f / mix(8.0f, 5.0f, 0.72f);
        float3 wCAS = ampRGB * peak;
        float3 rcpWeight = 1.0f / (1.0f + 4.0f * wCAS);

        float3 sharpened = saturate((c + (n + s + w3 + e3) * wCAS) * rcpWeight);

        // Gentle ink-edge micro-contrast boost while keeping pure white paper clean
        float lc = luma601(c);
        float lAvg = (luma601(n) + luma601(s) + luma601(w3) + luma601(e3)) * 0.25f;
        float edgeDiff = lAvg - lc;
        if (lc < 0.94f && edgeDiff > 0.025f) {
            float inkBoost = clamp(edgeDiff * 0.38f, 0.0f, 0.10f);
            sharpened = saturate(sharpened - inkBoost);
        } else if (lc > 0.96f && abs(edgeDiff) < 0.015f) {
            sharpened = mix(sharpened, float3(1.0f), 0.25f);
        }

        outTex.write(float4(sharpened, c4.a), gid);
    }

    kernel void comic_color_filter(
        texture2d<float, access::read> inTex [[texture(0)]],
        texture2d<float, access::write> outTex [[texture(1)]],
        constant ColorFilterUniforms &u [[buffer(0)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        uint w = inTex.get_width();
        uint h = inTex.get_height();
        if (gid.x >= w || gid.y >= h) {
            return;
        }

        float4 c4 = inTex.read(gid);
        float3 c = c4.rgb;

        // 1. Paper whitening / yellowing neutralization on bright warm pixels
        if (u.deyellow > 0.0f) {
            float l = luma601(c);
            float rbDiff = c.r - c.b;
            float brightMask = smoothstep(0.60f, 0.92f, l);
            float yellowMask = smoothstep(0.0f, 0.06f, rbDiff);
            float strength = u.deyellow * brightMask * yellowMask;
            float targetWhite = max(max(c.r, c.g), l);
            float3 neutral = float3(targetWhite);
            c = mix(c, neutral, clamp(strength * 0.85f, 0.0f, 1.0f));
            float lift = u.deyellow * brightMask * 0.04f;
            c = saturate(c + lift);
        }

        // 2. Power-law gamma adjustment
        if (abs(u.gamma - 1.0f) > 1e-4f) {
            c = pow(max(c, float3(0.0f)), float3(u.gamma));
        }

        // 3. Contrast adjustment around mid-gray 0.5
        if (abs(u.contrast - 1.0f) > 1e-4f) {
            c = saturate((c - 0.5f) * u.contrast + 0.5f);
        }

        // 4. Warm night tint (reduces blue channel with gentle green softening)
        if (u.warmNight > 0.0f) {
            float wn = clamp(u.warmNight, 0.0f, 1.0f);
            float3 gain = float3(1.0f, 1.0f - wn * 0.12f, 1.0f - wn * 0.32f);
            c = saturate(c * gain);
        }

        outTex.write(float4(c, c4.a), gid);
    }
    """

    private init() {
        guard let dev = MTLCreateSystemDefaultDevice(),
              let q = dev.makeCommandQueue(),
              let lib = try? dev.makeLibrary(source: Self.shaderSource, options: nil),
              let fn = lib.makeFunction(name: "comic_instant_enhance"),
              let pso = try? dev.makeComputePipelineState(function: fn) else {
            self.device = nil
            self.queue = nil
            self.pipeline = nil
            self.colorFilterPipeline = nil
            return
        }
        self.device = dev
        self.queue = q
        self.pipeline = pso
        if let filterFn = lib.makeFunction(name: "comic_color_filter") {
            self.colorFilterPipeline = try? dev.makeComputePipelineState(function: filterFn)
        } else {
            self.colorFilterPipeline = nil
        }
    }

    public var isAvailable: Bool {
        device != nil && queue != nil && pipeline != nil
    }

    /// Enhance a `CGImage` in-place dimensions via Metal compute (~5-15ms on Apple Silicon).
    /// Uses a linear-texture-aligned shared `MTLBuffer` to avoid an extra CPU RGBA copy,
    /// and preserves 8-bit grayscale output when the source image is grayscale.
    public func enhance(cgImage: CGImage) -> CGImage? {
        guard let device, let queue, let pipeline else { return nil }
        let inputIsGray = (cgImage.bitsPerPixel == 8 && cgImage.colorSpace?.model == .monochrome)
        return runCompute(
            cgImage: cgImage,
            device: device,
            queue: queue,
            pipeline: pipeline,
            preserveGrayOutput: inputIsGray,
            configureEncoder: nil
        )
    }

    /// Apply lightweight real-time color adjustments via Metal compute.
    /// Returns `cgImage` directly with zero GPU work when `filter.isIdentity`.
    /// When `deyellow > 0` or `warmNight > 0`, outputs RGB so color tinting is preserved.
    public func applyColorFilter(cgImage: CGImage, filter: ReaderColorFilter) -> CGImage? {
        if filter.isIdentity {
            return cgImage
        }
        guard let device, let queue, let colorFilterPipeline else { return nil }
        let clamped = filter.clamped
        var uniforms = ColorFilterUniforms(
            deyellow: clamped.deyellow,
            contrast: clamped.contrast,
            gamma: clamped.gamma,
            warmNight: clamped.warmNight
        )
        guard let uniformBuf = device.makeBuffer(
            bytes: &uniforms,
            length: MemoryLayout<ColorFilterUniforms>.stride,
            options: .storageModeShared
        ) else {
            return nil
        }
        let inputIsGray = (cgImage.bitsPerPixel == 8 && cgImage.colorSpace?.model == .monochrome)
        let preserveGray = inputIsGray && clamped.deyellow <= 1e-4 && clamped.warmNight <= 1e-4
        return runCompute(
            cgImage: cgImage,
            device: device,
            queue: queue,
            pipeline: colorFilterPipeline,
            preserveGrayOutput: preserveGray
        ) { encoder in
            encoder.setBuffer(uniformBuf, offset: 0, index: 0)
        }
    }

    private func runCompute(
        cgImage: CGImage,
        device: MTLDevice,
        queue: MTLCommandQueue,
        pipeline: MTLComputePipelineState,
        preserveGrayOutput: Bool,
        configureEncoder: ((MTLComputeCommandEncoder) -> Void)?
    ) -> CGImage? {
        let width = cgImage.width
        let height = cgImage.height
        guard width > 0, height > 0 else { return nil }

        let rawRowBytes = width * 4
        let align = max(1, device.minimumLinearTextureAlignment(for: .rgba8Unorm))
        let bytesPerRow = ((rawRowBytes + align - 1) / align) * align
        let byteCount = bytesPerRow * height
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        let region = MTLRegionMake2D(0, 0, width, height)

        return autoreleasepool {
            let desc = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .rgba8Unorm,
                width: width,
                height: height,
                mipmapped: false
            )
            desc.storageMode = .shared
            desc.usage = [.shaderRead]

            let inTex: MTLTexture
            if let sharedBuf = device.makeBuffer(length: byteCount, options: .storageModeShared),
               let ctx = CGContext(
                   data: sharedBuf.contents(),
                   width: width,
                   height: height,
                   bitsPerComponent: 8,
                   bytesPerRow: bytesPerRow,
                   space: colorSpace,
                   bitmapInfo: bitmapInfo
               ),
               let bufTex = sharedBuf.makeTexture(descriptor: desc, offset: 0, bytesPerRow: bytesPerRow) {
                ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
                inTex = bufTex
            } else {
                // Fallback for devices/alignments that reject linear buffer textures.
                guard let tex = device.makeTexture(descriptor: desc) else { return nil }
                var rgba = [UInt8](repeating: 0, count: rawRowBytes * height)
                let drawn = rgba.withUnsafeMutableBytes { buf -> Bool in
                    guard let base = buf.baseAddress,
                          let ctx = CGContext(
                              data: base,
                              width: width,
                              height: height,
                              bitsPerComponent: 8,
                              bytesPerRow: rawRowBytes,
                              space: colorSpace,
                              bitmapInfo: bitmapInfo
                          ) else {
                        return false
                    }
                    ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
                    return true
                }
                guard drawn else { return nil }
                rgba.withUnsafeBytes { buf in
                    if let base = buf.baseAddress {
                        tex.replace(region: region, mipmapLevel: 0, withBytes: base, bytesPerRow: rawRowBytes)
                    }
                }
                inTex = tex
            }

            let outDesc = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .rgba8Unorm,
                width: width,
                height: height,
                mipmapped: false
            )
            outDesc.storageMode = .shared
            outDesc.usage = [.shaderWrite]
            guard let outTex = device.makeTexture(descriptor: outDesc) else { return nil }

            guard let cmdBuf = queue.makeCommandBuffer(),
                  let encoder = cmdBuf.makeComputeCommandEncoder() else {
                return nil
            }
            encoder.setComputePipelineState(pipeline)
            encoder.setTexture(inTex, index: 0)
            encoder.setTexture(outTex, index: 1)
            configureEncoder?(encoder)

            let tgW = min(16, pipeline.threadExecutionWidth)
            let tgH = max(1, min(16, pipeline.maxTotalThreadsPerThreadgroup / tgW))
            let threadsPerGroup = MTLSize(width: tgW, height: tgH, depth: 1)
            let gridSize = MTLSize(width: width, height: height, depth: 1)
            encoder.dispatchThreads(gridSize, threadsPerThreadgroup: threadsPerGroup)
            encoder.endEncoding()

            cmdBuf.commit()
            cmdBuf.waitUntilCompleted()
            guard cmdBuf.status == .completed else { return nil }

            if preserveGrayOutput {
                let outByteCount = rawRowBytes * height
                var outBytes = [UInt8](repeating: 0, count: outByteCount)
                outBytes.withUnsafeMutableBytes { buf in
                    if let base = buf.baseAddress {
                        outTex.getBytes(base, bytesPerRow: rawRowBytes, from: region, mipmapLevel: 0)
                    }
                }
                let graySpace = CGColorSpaceCreateDeviceGray()
                guard let gctx = CGContext(
                    data: nil,
                    width: width,
                    height: height,
                    bitsPerComponent: 8,
                    bytesPerRow: 0,
                    space: graySpace,
                    bitmapInfo: CGImageAlphaInfo.none.rawValue
                ), let dstRaw = gctx.data else {
                    return nil
                }
                let dstPtr = dstRaw.assumingMemoryBound(to: UInt8.self)
                let dstBpr = gctx.bytesPerRow
                outBytes.withUnsafeBufferPointer { srcBuf in
                    guard let src = srcBuf.baseAddress else { return }
                    for y in 0..<height {
                        let srcRow = src + y * rawRowBytes
                        let dstRow = dstPtr + y * dstBpr
                        for x in 0..<width {
                            dstRow[x] = srcRow[x * 4 + 1]
                        }
                    }
                }
                return gctx.makeImage()
            }

            guard let outCtx = CGContext(
                data: nil,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: colorSpace,
                bitmapInfo: bitmapInfo
            ), let dst = outCtx.data else {
                return nil
            }
            outTex.getBytes(dst, bytesPerRow: outCtx.bytesPerRow, from: region, mipmapLevel: 0)
            return outCtx.makeImage()
        }
    }
}
