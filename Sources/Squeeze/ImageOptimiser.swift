import Foundation
import ImageIO
import CoreGraphics
import UniformTypeIdentifiers

/// Images are handled in-process with ImageIO (hardware-accelerated JPEG/HEIC codecs on
/// Apple Silicon, no process spawn). pngquant / jpegoptim / gifsicle / cwebp are used
/// when installed; ffmpeg serves as a palette quantiser fallback for PNG and GIF.
enum ImageOptimiser {

    static func uti(_ ext: String) -> CFString? {
        switch ext {
        case "jpg": return UTType.jpeg.identifier as CFString
        case "png": return UTType.png.identifier as CFString
        case "heic": return UTType.heic.identifier as CFString
        case "avif": return "public.avif" as CFString
        case "gif": return UTType.gif.identifier as CFString
        case "tiff": return UTType.tiff.identifier as CFString
        default: return nil
        }
    }

    static func quality(_ ext: String, _ o: Options) -> Double {
        if let q = o.quality, ["jpg", "heic", "avif"].contains(ext) { return q }
        switch ext {
        case "jpg": return o.aggressive ? 0.65 : Prefs.jpegQuality
        case "heic": return o.aggressive ? 0.5 : 0.68
        case "avif": return o.aggressive ? 0.45 : 0.62
        default: return 0.8
        }
    }

    static func run(_ input: URL, _ o: Options, _ work: URL) throws -> URL {
        let inExt = normExt(input.pathExtension)
        let target = o.convert ?? inExt
        let srcOpts = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let src = CGImageSourceCreateWithURL(input as CFURL, srcOpts) else {
            throw OptError("Can't read image")
        }
        let frames = CGImageSourceGetCount(src)
        let props = (CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]) ?? [:]
        let w = props[kCGImagePropertyPixelWidth] as? Int ?? 0
        let h = props[kCGImagePropertyPixelHeight] as? Int ?? 0
        let needsPixels = o.downscale != nil || o.crop != nil || o.removeBackground

        // Animated GIF → GIF keeps its frames
        if inExt == "gif" && frames > 1 && target == "gif" {
            return try gif(input, o, work.appendingPathComponent("out.gif"), w, h)
        }
        // Multi-page TIFFs, animated PNG / WebP / HEIC: only the first page or frame would
        // survive, so the file is left alone.
        if frames > 1 && target == inExt && inExt != "jpg" && !o.removeBackground {
            if o.isTransform || o.targetBytes != nil { throw OptError("Has several pages or frames · left as it is") }
            throw Unchanged()
        }

        // Same format, no geometry change: format-specific fast paths
        if !needsPixels && target == inExt {
            switch target {
            case "png": return try png(input, src: src, props: props, o, work)
            case "jpg": return try jpeg(input, src: src, props: props, o, work)
            case "heic", "avif":
                let img = try decode(src, w, h, nil)
                let out = work.appendingPathComponent("out.\(target)")
                try write(img, to: out, ext: target, quality: quality(target, o), props: outProps(props, orientationApplied: true))
                return out
            case "tiff":
                let img = try decode(src, w, h, nil)
                let out = work.appendingPathComponent("out.tiff")
                var p = outProps(props, orientationApplied: true)
                var tiff = p[kCGImagePropertyTIFFDictionary] as? [CFString: Any] ?? [:]
                tiff[kCGImagePropertyTIFFCompression] = 5   // LZW
                p[kCGImagePropertyTIFFDictionary] = tiff
                try write(img, to: out, ext: "tiff", quality: 1, props: p)
                return out
            case "gif": return try gif(input, o, work.appendingPathComponent("out.gif"), w, h)
            case "webp":
                guard Tools.cwebp != nil else { throw Unchanged() }
            default:
                throw Unchanged()
            }
        }

        // Pixel pipeline: decode (downscaled at decode time – cheap), crop, encode
        var img = try decode(src, w, h, o.downscale)
        if let c = o.crop { img = try crop(img, c) }
        if o.removeBackground { img = try BackgroundRemover.cutout(img) }

        if target == "webp" {
            guard let cwebp = Tools.cwebp else { throw OptError("WebP output needs cwebp (brew install webp)") }
            let pre = work.appendingPathComponent("pre.png")
            try write(img, to: pre, ext: "png", quality: 1, props: outProps(props, orientationApplied: true))
            let out = work.appendingPathComponent("out.webp")
            let wq = o.quality.map { String(Int($0 * 100)) } ?? (o.aggressive ? "60" : "80")
            let r = try Tools.run(cwebp, ["-quiet", "-mt", "-q", wq, "-metadata", Prefs.stripMetadata ? "icc" : "all", pre.path, "-o", out.path])
            guard r.status == 0 else { throw OptError("cwebp failed: \(r.stderr)") }
            return out
        }

        if target == "jpg" { img = flattenIfNeeded(img) }
        let encoded = work.appendingPathComponent(target == "png" ? "pre.png" : "out.\(target)")
        try write(img, to: encoded, ext: target, quality: quality(target, o), props: outProps(props, orientationApplied: true))
        if target == "png" {
            guard let s2 = CGImageSourceCreateWithURL(encoded as CFURL, srcOpts) else { return encoded }
            let p2 = (CGImageSourceCopyPropertiesAtIndex(s2, 0, nil) as? [CFString: Any]) ?? [:]
            let q = (try? png(encoded, src: s2, props: p2, o, work)) ?? encoded
            return fileSize(q) < fileSize(encoded) ? q : encoded
        }
        if target == "jpg" { jpegoptimLossy(encoded, o) }
        return encoded
    }

    // MARK: - Decode / geometry

    /// Uses the thumbnail API: decodes straight to the target size (much less CPU and
    /// memory than decoding full-size then scaling) and applies EXIF orientation.
    static func decode(_ src: CGImageSource, _ w: Int, _ h: Int, _ factor: Double?) throws -> CGImage {
        let full = max(w, h)
        if full == 0 {
            guard let i = CGImageSourceCreateImageAtIndex(src, 0, nil) else { throw OptError("Can't decode image") }
            return i
        }
        let maxPx = max(1, Int((Double(full) * (factor ?? 1)).rounded()))
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPx,
            kCGImageSourceShouldCacheImmediately: false,
        ]
        guard let img = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else {
            throw OptError("Can't decode image")
        }
        return img
    }

    static func crop(_ img: CGImage, _ c: CropSpec) throws -> CGImage {
        let W = Double(img.width), H = Double(img.height)
        let ar = c.w / c.h
        var cw = W, ch = W / ar
        if ch > H { ch = H; cw = H * ar }
        let rect = CGRect(x: ((W - cw) / 2).rounded(.down), y: ((H - ch) / 2).rounded(.down),
                          width: max(1, cw.rounded(.down)), height: max(1, ch.rounded(.down)))
        guard var out = img.cropping(to: rect) else { throw OptError("Crop failed") }
        if c.exact && Double(out.width) > c.w {
            out = try resize(out, Int(c.w), Int(c.h))
        }
        return out
    }

    static func resize(_ img: CGImage, _ w: Int, _ h: Int) throws -> CGImage {
        let cs = img.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)!
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: cs,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            ?? CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                         space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { throw OptError("Resize failed") }
        ctx.interpolationQuality = .high
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
        guard let out = ctx.makeImage() else { throw OptError("Resize failed") }
        return out
    }

    static func hasAlpha(_ img: CGImage) -> Bool {
        switch img.alphaInfo {
        case .none, .noneSkipFirst, .noneSkipLast: return false
        default: return true
        }
    }

    /// JPEG has no alpha: composite on white instead of letting it go black.
    static func flattenIfNeeded(_ img: CGImage) -> CGImage {
        guard hasAlpha(img) else { return img }
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        guard let ctx = CGContext(data: nil, width: img.width, height: img.height, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: cs, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return img }
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: img.width, height: img.height))
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: img.width, height: img.height))
        return ctx.makeImage() ?? img
    }

    /// True if any pixel is semi-transparent (soft shadows etc). Those need pngquant –
    /// ffmpeg's palette quantiser only does on/off transparency.
    static func hasPartialAlpha(_ img: CGImage) -> Bool {
        guard hasAlpha(img) else { return false }
        let w = img.width, h = img.height
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return true }
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
        guard let data = ctx.data else { return true }
        let p = data.bindMemory(to: UInt8.self, capacity: w * h * 4)
        var i = 3
        let end = w * h * 4
        while i < end {
            let a = p[i]
            if a != 0 && a != 255 { return true }
            i += 4
        }
        return false
    }

    // MARK: - Encode

    static func outProps(_ props: [CFString: Any], orientationApplied: Bool) -> [CFString: Any] {
        var p: [CFString: Any] = [:]
        // Keep DPI so Retina screenshots still display at the right size
        if let x = props[kCGImagePropertyDPIWidth] { p[kCGImagePropertyDPIWidth] = x }
        if let y = props[kCGImagePropertyDPIHeight] { p[kCGImagePropertyDPIHeight] = y }
        if !Prefs.stripMetadata {
            for k in [kCGImagePropertyExifDictionary, kCGImagePropertyGPSDictionary, kCGImagePropertyIPTCDictionary,
                      kCGImagePropertyTIFFDictionary] {
                if let v = props[k] { p[k] = v }
            }
        }
        if orientationApplied {
            p[kCGImagePropertyOrientation] = 1
            if var tiff = p[kCGImagePropertyTIFFDictionary] as? [CFString: Any] {
                tiff[kCGImagePropertyTIFFOrientation] = 1
                p[kCGImagePropertyTIFFDictionary] = tiff
            }
        } else if let o = props[kCGImagePropertyOrientation] {
            p[kCGImagePropertyOrientation] = o
        }
        return p
    }

    static func write(_ img: CGImage, to url: URL, ext: String, quality: Double, props: [CFString: Any]) throws {
        guard let type = uti(ext), let dest = CGImageDestinationCreateWithURL(url as CFURL, type, 1, nil) else {
            throw OptError("Can't write .\(ext)")
        }
        var p = props
        p[kCGImageDestinationLossyCompressionQuality] = quality
        CGImageDestinationAddImage(dest, img, p as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { throw OptError("Encoding .\(ext) failed") }
    }

    // MARK: - Formats

    /// jpegoptim (libjpeg-turbo, 4:2:0, optimised Huffman, progressive) gives 2-4× smaller
    /// files than ImageIO at the same SSIM. `-m` only re-encodes when above that quality.
    /// Stripping keeps the colour profile: without it Display P3 photos (iPhone) look dull.
    private static var jpegStrip: [String] {
        Prefs.stripMetadata ? ["--strip-exif", "--strip-iptc", "--strip-com", "--strip-xmp"] : ["--strip-none"]
    }

    /// Stripping EXIF also drops the orientation, and a phone photo would then show sideways.
    /// Puts back a minimal EXIF block holding only that.
    static func keepOrientation(_ file: URL, _ props: [CFString: Any]) throws {
        guard let o = (props[kCGImagePropertyOrientation] as? NSNumber)?.uint8Value, (2...8).contains(o),
              let src = CGImageSourceCreateWithURL(file as CFURL, nil) else { return }
        let now = (CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any])?[kCGImagePropertyOrientation] as? NSNumber
        guard now?.uint8Value != o else { return }
        var data = try Data(contentsOf: file)
        // goes after the JFIF header when there is one, which must come first
        var at = 2
        if data.count > 6, data[2] == 0xFF, data[3] == 0xE0 { at = 4 + Int(data[4]) << 8 + Int(data[5]) }
        guard at < data.count else { return }
        let exif: [UInt8] = [0xFF, 0xE1, 0, 34, 0x45, 0x78, 0x69, 0x66, 0, 0,     // APP1, length, "Exif"
                             0x4D, 0x4D, 0, 42, 0, 0, 0, 8, 0, 1,                  // big-endian TIFF, one entry
                             0x01, 0x12, 0, 3, 0, 0, 0, 1, 0, o, 0, 0,             // Orientation, SHORT
                             0, 0, 0, 0]
        data.insert(contentsOf: exif, at: at)
        try data.write(to: file)
    }

    @discardableResult
    static func jpegoptimLossy(_ file: URL, _ o: Options) -> Bool {
        guard let jo = Tools.jpegoptim else { return false }
        let q = Int((quality("jpg", o) * 100).rounded())
        let r = try? Tools.run(jo, ["--quiet", "-m\(q)", "--all-progressive"] + jpegStrip + [file.path])
        return r?.status == 0
    }

    static func jpeg(_ input: URL, src: CGImageSource, props: [CFString: Any], _ o: Options, _ work: URL) throws -> URL {
        let out = work.appendingPathComponent("out.jpg")
        if Tools.jpegoptim != nil {
            try FileManager.default.copyItem(at: input, to: out)
            if jpegoptimLossy(out, o) { try keepOrientation(out, props); return out }
            try? FileManager.default.removeItem(at: out)
        }
        guard let dest = CGImageDestinationCreateWithURL(out as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw OptError("Can't write JPEG")
        }
        let q = quality("jpg", o)
        if Prefs.stripMetadata {
            guard let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else { throw OptError("Can't decode JPEG") }
            var p = outProps(props, orientationApplied: false)
            p[kCGImageDestinationLossyCompressionQuality] = q
            CGImageDestinationAddImage(dest, img, p as CFDictionary)
        } else {
            CGImageDestinationAddImageFromSource(dest, src, 0, [kCGImageDestinationLossyCompressionQuality: q] as CFDictionary)
        }
        guard CGImageDestinationFinalize(dest) else { throw OptError("JPEG encoding failed") }
        if let jo = Tools.jpegoptim {
            _ = try? Tools.run(jo, ["--quiet", "--all-progressive"] + jpegStrip + [out.path])
        }
        try keepOrientation(out, props)
        return out
    }

    static func png(_ input: URL, src: CGImageSource, props: [CFString: Any], _ o: Options, _ work: URL) throws -> URL {
        let out = work.appendingPathComponent("q-\(UUID().uuidString.prefix(6)).png")
        let lossy = o.aggressive || Prefs.lossyPNG

        if lossy, let pq = Tools.pngquant {
            let r = try Tools.run(pq, ["--force", "--skip-if-larger", "--speed", "3",
                                       "--quality", o.aggressive ? "0-75" : "65-95",
                                       "--output", out.path, "--", input.path])
            if r.status == 0, FileManager.default.fileExists(atPath: out.path) { return out }
            // 98/99 = quality target not met / not smaller → fall through to lossless
        } else if lossy, let ff = Tools.ffmpeg,
                  let img = CGImageSourceCreateImageAtIndex(src, 0, nil), !hasPartialAlpha(img) {
            let dpi = (props[kCGImagePropertyDPIWidth] as? NSNumber)?.intValue ?? 72
            let colors = o.aggressive ? 128 : 256
            let dither = o.aggressive ? "bayer:bayer_scale=3" : "sierra2_4a"
            let r = try Tools.run(ff, ["-hide_banner", "-nostdin", "-y", "-loglevel", "error", "-threads", "1",
                                       "-i", input.path,
                                       "-vf", "split[a][b];[a]palettegen=max_colors=\(colors):stats_mode=full[p];[b][p]paletteuse=dither=\(dither)",
                                       "-frames:v", "1", "-pred", "mixed", "-dpi", String(dpi), out.path])
            if r.status == 0, FileManager.default.fileExists(atPath: out.path) { return out }
        }

        // Lossless: re-encode with ImageIO (drops metadata chunks, picks filters)
        guard let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else { throw OptError("Can't decode PNG") }
        try write(img, to: out, ext: "png", quality: 1, props: outProps(props, orientationApplied: false))
        return out
    }

    static func gif(_ input: URL, _ o: Options, _ out: URL, _ w: Int, _ h: Int) throws -> URL {
        if let gs = Tools.gifsicle {
            // -O1 gives the same size as -O3 on real GIFs at a fifth of the CPU time.
            var args = [o.aggressive ? "-O2" : "-O1", "--lossy=\(o.aggressive ? 80 : 30)", "--no-warnings"]
            var scale = o.downscale ?? 1
            if let c = o.crop, w > 0, h > 0 {
                let ar = c.w / c.h
                let cw = max(1, min(w, Int(Double(h) * ar))), ch = max(1, min(h, Int(Double(w) / ar)))
                args += ["--crop", "\((w - cw) / 2),\((h - ch) / 2)+\(cw)x\(ch)"]
                if c.exact { scale = min(scale, c.w / Double(cw)) }
            }
            if scale < 1 { args += ["--scale", String(format: "%.4f", scale)] }
            args += ["-o", out.path, input.path]
            let r = try Tools.run(gs, args)
            guard r.status == 0 else { throw OptError("gifsicle failed: \(r.stderr)") }
            return out
        }
        guard let ff = Tools.ffmpeg else { throw Unchanged() }
        var vf: [String] = []
        if let c = o.crop { vf.append(VideoOptimiser.cropFilter(c)) }
        if let f = o.downscale { vf.append("scale=trunc(iw*\(f)/2)*2:-2:flags=lanczos") }
        vf.append("split[a][b];[a]palettegen=stats_mode=diff[p];[b][p]paletteuse=dither=bayer:bayer_scale=\(o.aggressive ? 3 : 5):diff_mode=rectangle")
        let r = try Tools.run(ff, ["-hide_banner", "-nostdin", "-y", "-loglevel", "error", "-threads", "2",
                                   "-i", input.path, "-vf", vf.joined(separator: ","), "-loop", "0", out.path])
        guard r.status == 0 else { throw OptError("ffmpeg failed: \(r.stderr)") }
        return out
    }
}
