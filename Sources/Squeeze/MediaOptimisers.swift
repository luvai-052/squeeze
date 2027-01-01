import Foundation
import AVFoundation
import PDFKit

/// Videos go through ffmpeg using Apple's VideoToolbox *hardware* encoder and decoder,
/// so the CPU mostly idles while the media engine does the work.
enum VideoOptimiser {
    struct Info { var hasVideo = false; var fps: Double = 0; var hasAudio = true; var width = 0; var height = 0; var duration: Double = 0
        /// Filled in by ffmpegInfo only
        var audioCodec = "", videoCodec = "", audioMono = false
    }

    static func info(_ url: URL) -> Info {
        let asset = AVURLAsset(url: url)
        let sem = DispatchSemaphore(value: 0)
        var info = Info()
        Task.detached {
            if let v = try? await asset.loadTracks(withMediaType: .video).first {
                info.hasVideo = true
                info.fps = Double((try? await v.load(.nominalFrameRate)) ?? 0)
                if var s = try? await v.load(.naturalSize) {
                    // as displayed: portrait phone videos are stored sideways with a rotation
                    if let t = try? await v.load(.preferredTransform) { s = s.applying(t) }
                    info.width = Int(abs(s.width)); info.height = Int(abs(s.height))
                }
            }
            info.hasAudio = !((try? await asset.loadTracks(withMediaType: .audio)) ?? []).isEmpty
            if let d = try? await asset.load(.duration) { info.duration = d.seconds.isFinite ? d.seconds : 0 }
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + 15)
        // AVFoundation can't open MKV, WebM or AVI: ask ffmpeg, which is what encodes them
        if !info.hasVideo, !["mp4", "m4v", "mov"].contains(normExt(url.pathExtension)), let i = ffmpegInfo(url) { return i }
        return info
    }

    static func ffmpegInfo(_ url: URL) -> Info? {
        guard let ff = Tools.ffmpeg,
              let text = try? Tools.run(ff, ["-hide_banner", "-nostdin", "-i", url.path], timeout: 15, keep: 20_000).stderr else { return nil }
        var info = Info(); info.hasAudio = false
        for line in text.split(separator: "\n") {
            if let m = line.firstMatch(of: #/Duration: (\d+):(\d+):([\d.]+)/#) {
                info.duration = (Double(m.1) ?? 0) * 3600 + (Double(m.2) ?? 0) * 60 + (Double(m.3) ?? 0)
            }
            guard line.contains("Stream #") else { continue }
            if line.contains("Audio:"), !info.hasAudio {
                info.hasAudio = true
                if let m = line.firstMatch(of: #/Audio: (\w+)/#) { info.audioCodec = String(m.1) }
                info.audioMono = line.contains(", mono")
            }
            if line.contains("Video:"), !line.contains("attached pic"), !info.hasVideo {
                info.hasVideo = true
                if let m = line.firstMatch(of: #/Video: (\w+)/#) { info.videoCodec = String(m.1) }
                if let m = line.firstMatch(of: #/, (\d+)x(\d+)/#) { info.width = Int(m.1) ?? 0; info.height = Int(m.2) ?? 0 }
                if let m = line.firstMatch(of: #/([\d.]+) fps/#) { info.fps = Double(m.1) ?? 0 }
            }
        }
        return info
    }

    static func cropFilter(_ c: CropSpec) -> String {
        let ar = c.w / c.h
        var f = "crop=w=trunc(min(iw\\,ih*\(ar))/2)*2:h=trunc(min(ih\\,iw/\(ar))/2)*2"
        if c.exact { f += ",scale=w=\(Int(c.w)):h=\(Int(c.h)):force_original_aspect_ratio=decrease:force_divisible_by=2" }
        return f
    }

    static func atempo(_ s: Double) -> String {
        var parts: [String] = []
        var r = s
        while r > 2.0 { parts.append("atempo=2.0"); r /= 2 }
        while r < 0.5 { parts.append("atempo=0.5"); r /= 0.5 }
        parts.append("atempo=\(r)")
        return parts.joined(separator: ",")
    }

    static func run(_ input: URL, _ o: Options, _ work: URL) throws -> URL {
        guard let ff = Tools.ffmpeg else {
            if o.isTransform { throw OptError("This video action needs ffmpeg (brew install ffmpeg)") }
            return try avFoundationExport(input, work)
        }
        let inf = info(input)
        let base = ["-hide_banner", "-nostdin", "-y", "-loglevel", "error", "-threads", "2",
                    "-progress", "pipe:1", "-nostats", "-hwaccel", "videotoolbox", "-i", input.path]
        let progress = ProgressParse.ffmpeg(total: inf.duration / (o.speed ?? 1))

        if o.convert == "gif" {
            let out = work.appendingPathComponent("out.gif")
            var vf: [String] = []
            if let c = o.crop { vf.append(cropFilter(c)) }
            if let s = o.speed { vf.append("setpts=PTS/\(s)") }
            vf.append("fps=\(o.aggressive ? 10 : 15)")
            let maxW = Int(Double(o.aggressive ? 480 : 720) * (o.downscale ?? 1))
            vf.append("scale=w=min(\(maxW)\\,iw):h=-2:flags=lanczos")
            vf.append("split[a][b];[a]palettegen=stats_mode=diff[p];[b][p]paletteuse=dither=bayer:bayer_scale=5:diff_mode=rectangle")
            let r = try Tools.run(ff, base + ["-vf", vf.joined(separator: ","), "-an", "-loop", "0", out.path], progress: progress)
            guard r.status == 0 else { throw OptError("ffmpeg: \(r.stderr)") }
            return out
        }

        let inExt = normExt(input.pathExtension)
        let outExt = o.convert ?? (["mp4", "mov", "m4v"].contains(inExt) ? inExt : "mp4")
        let out = work.appendingPathComponent("out.\(outExt)")
        // Bitrate-targeted files are for sharing: H.264 plays everywhere (Discord, WhatsApp, mail)
        let codec = (o.convert == "mp4" || o.videoBitrateK != nil) ? "h264" : Prefs.videoCodec

        var vf: [String] = []
        if let c = o.crop { vf.append(cropFilter(c)) }
        if let f = o.downscale { vf.append("scale=trunc(iw*\(f)/2)*2:trunc(ih*\(f)/2)*2") }
        if let mh = o.maxHeight, min(inf.width, inf.height) > mh {
            // cap the short side, so portrait phone videos are handled the same way
            vf.append(inf.width >= inf.height ? "scale=-2:\(mh)" : "scale=\(mh):-2")
        }
        let cap = o.maxFPS ?? (Prefs.videoMaxFPS > 0 ? Prefs.videoMaxFPS : nil)
        if let cap, inf.fps > Double(cap) + 0.5 { vf.append("fps=\(cap)") }
        if let s = o.speed { vf.append("setpts=PTS/\(s)") }

        var args = base + ["-map", "0:v:0"]
        if !vf.isEmpty { args += ["-vf", vf.joined(separator: ",")] }

        let q = o.aggressive ? max(20, Prefs.videoQuality - 15) : Prefs.videoQuality
        let rate: [String]
        if let b = o.videoBitrateK {
            rate = ["-b:v", "\(b)k", "-maxrate", "\(b * 3 / 2)k", "-bufsize", "\(b * 2)k"]
        } else {
            rate = ["-q:v", String(q)]
        }
        if codec == "h264" {
            args += ["-c:v", "h264_videotoolbox"] + rate + ["-pix_fmt", "yuv420p"]
        } else {
            args += ["-c:v", "hevc_videotoolbox"] + rate + ["-tag:v", "hvc1"]
        }

        let dropAudio = o.removeAudio || Prefs.videoRemoveAudio || !inf.hasAudio
        if dropAudio {
            args += ["-an"]
        } else {
            args += ["-map", "0:a:0?"]
            if let s = o.speed { args += ["-af", atempo(s)] }
            args += ["-c:a", "aac_at", "-b:a", o.videoBitrateK != nil ? "96k" : (o.aggressive ? "96k" : "128k")]
        }
        args += ["-map_metadata", Prefs.stripMetadata ? "-1" : "0", "-movflags", "+faststart", out.path]

        let r = try Tools.run(ff, args, progress: progress)
        guard r.status == 0 else { throw OptError("ffmpeg: \(r.stderr)") }
        return out
    }

    /// No-ffmpeg fallback: AVFoundation HEVC export (also hardware-encoded).
    static func avFoundationExport(_ input: URL, _ work: URL) throws -> URL {
        // same kind of file as the original, so it's replaced instead of getting a .mov copy beside it
        let ext = ["mp4", "m4v"].contains(normExt(input.pathExtension)) ? normExt(input.pathExtension) : "mov"
        let out = work.appendingPathComponent("out.\(ext)")
        guard let s = AVAssetExportSession(asset: AVURLAsset(url: input), presetName: AVAssetExportPresetHEVCHighestQuality) else {
            throw OptError("Can't export this video")
        }
        s.outputURL = out
        s.outputFileType = ext == "mp4" ? .mp4 : ext == "m4v" ? .m4v : .mov
        s.shouldOptimizeForNetworkUse = true
        let sem = DispatchSemaphore(value: 0)
        s.exportAsynchronously { sem.signal() }
        let reporter = JobProgress.current
        while sem.wait(timeout: .now() + 0.5) == .timedOut {
            if reporter?.isCancelled == true { s.cancelExport() }
            reporter?.report(Double(s.progress))
        }
        try JobProgress.check()
        guard s.status == .completed else { throw OptError(s.error?.localizedDescription ?? "Export failed") }
        return out
    }
}

/// PDFs: Ghostscript when installed (best results), otherwise PDFKit's built-in image
/// recompression – the same engine as Preview's "Reduce File Size".
enum PDFOptimiser {
    static func run(_ input: URL, _ o: Options, _ work: URL) throws -> URL {
        if PDFUnlocker.protection(of: input) == .openPassword {
            throw OptError("Password protected · ⋯ → Remove password")
        }
        var src = input
        if let c = o.crop { src = try crop(input, c, work) }
        let out = work.appendingPathComponent("out.pdf")

        if let gs = Tools.gs {
            let level = o.aggressive ? "screen" : Prefs.pdfLevel
            // The presets alone leave already-JPEG images untouched (Ghostscript 10 passes them
            // through, often making files *bigger*), so downsampling and re-encoding are explicit.
            let dpi = o.pdfDPI ?? (level == "printer" ? 300 : level == "screen" ? 72 : 150)
            var args = ["-dNOPAUSE", "-dBATCH", "-dSAFER", "-sDEVICE=pdfwrite",
                        "-dCompatibilityLevel=1.6", "-dPDFSETTINGS=/\(level)",
                        "-dDetectDuplicateImages=true", "-dCompressFonts=true", "-dSubsetFonts=true",
                        "-dPassThroughJPEGImages=false",
                        // Keep colours as they are. The presets convert every image to sRGB,
                        // which Ghostscript does pixel by pixel through its colour management:
                        // over 90% of the time on image-heavy PDFs (54 s → 4 s on a brandbook)
                        // for no size gain, and it can drop images that carry ICC profiles.
                        "-sColorConversionStrategy=LeaveColorUnchanged",
                        // Write at 72 dpi. At the default 720, pages are wrapped in a 0.1× scale
                        // and macOS (Preview, Quick Look, Safari) applies that scale to soft masks
                        // twice: pages with transparency render as a tiny box or go blank.
                        "-r72"]
            for kind in ["Color", "Gray"] {
                args += ["-dDownsample\(kind)Images=true", "-d\(kind)ImageResolution=\(dpi)",
                         "-d\(kind)ImageDownsampleThreshold=1.0", "-d\(kind)ImageDownsampleType=/Bicubic",
                         "-dAutoFilter\(kind)Images=false", "-d\(kind)ImageFilter=/DCTEncode"]
            }
            let r = try Tools.run(gs, args + ["-sOutputFile=\(out.path)", src.path], progress: ProgressParse.ghostscript())
            guard r.status == 0 else { throw OptError("Ghostscript: \(r.stderr)") }
        } else {
            guard let doc = PDFDocument(url: src) else { throw OptError("Can't read PDF") }
            if doc.isLocked { throw OptError("PDF is password protected") }
            var opts: [PDFDocumentWriteOption: Any] = [.saveImagesAsJPEGOption: true, .optimizeImagesForScreenOption: true]
            if o.aggressive { opts[.burnInAnnotationsOption] = true }
            guard doc.write(to: out, withOptions: opts) else { throw OptError("PDF write failed") }
        }
        if o.crop != nil && fileSize(out) >= fileSize(src) { return src }
        return out
    }

    static func crop(_ input: URL, _ c: CropSpec, _ work: URL) throws -> URL {
        guard let doc = PDFDocument(url: input) else { throw OptError("Can't read PDF") }
        if doc.isLocked { throw OptError("PDF is password protected") }
        for i in 0..<doc.pageCount {
            guard let page = doc.page(at: i) else { continue }
            let box = page.bounds(for: .mediaBox)
            let rotated = page.rotation % 180 != 0
            let ar = rotated ? c.h / c.w : c.w / c.h
            var w = box.width, h = box.width / ar
            if h > box.height { h = box.height; w = box.height * ar }
            page.setBounds(CGRect(x: box.midX - w / 2, y: box.midY - h / 2, width: w, height: h), for: .cropBox)
        }
        let out = work.appendingPathComponent("cropped.pdf")
        guard doc.write(to: out) else { throw OptError("PDF crop failed") }
        return out
    }
}
