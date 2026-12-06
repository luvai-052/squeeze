import Foundation
import Vision
import CoreImage
import CoreGraphics

/// Cuts the subject out of a photo with Apple's on-device subject-lifting model – the one
/// behind "Remove Background" in Photos, Preview and Finder. It ships with macOS, runs on
/// the Neural Engine and needs no download, so Squeeze stays small and nothing leaves the Mac.
enum BackgroundRemover {

    /// Formats that can hold transparency; anything else is written as PNG.
    static let alphaFormats: Set<String> = ["png", "heic", "avif", "webp", "tiff"]

    private static let context = CIContext(options: [.cacheIntermediates: false])

    static func cutout(_ img: CGImage) throws -> CGImage {
        let request = VNGenerateForegroundInstanceMaskRequest()
        let handler = VNImageRequestHandler(cgImage: img, options: [:])
        do { try handler.perform([request]) } catch {
            throw OptError("Background removal failed: \(error.localizedDescription)")
        }
        guard let obs = request.results?.first, !obs.allInstances.isEmpty else {
            throw OptError("No subject found to cut out")
        }
        try JobProgress.check()
        // Soft (anti-aliased) mask at the image's full resolution: hair and fur edges
        // stay partly transparent instead of being cut with a hard edge.
        let mask: CVPixelBuffer
        do { mask = try obs.generateScaledMaskForImage(forInstances: obs.allInstances, from: handler) } catch {
            throw OptError("Background removal failed: \(error.localizedDescription)")
        }
        let source = CIImage(cgImage: img)
        let cut = source.applyingFilter("CIBlendWithMask", parameters: [
            kCIInputBackgroundImageKey: CIImage.empty(),
            kCIInputMaskImageKey: CIImage(cvPixelBuffer: mask),
        ])
        // Keep the photo's own colour space (Display P3 from iPhones etc.)
        let cs = img.colorSpace.flatMap { $0.model == .rgb ? $0 : nil } ?? CGColorSpace(name: CGColorSpace.sRGB)!
        let deep = img.bitsPerComponent > 8
        guard let out = context.createCGImage(cut, from: source.extent, format: deep ? .RGBA16 : .RGBA8, colorSpace: cs) else {
            throw OptError("Background removal failed")
        }
        return out
    }
}
