import AVFoundation
import Foundation

/// A video that clips are cut from. The file itself is never changed.
final class VideoSource {
    let url: URL
    let asset: AVURLAsset
    let video: AVAssetTrack
    let audio: [AVAssetTrack]
    let range: CMTimeRange                 // of the picture, on the video's own timeline
    let naturalSize: CGSize
    let transform: CGAffineTransform
    let fps: Double
    private let format: CMFormatDescription?
    private let sound: [AudioStreamBasicDescription]
    private let mediaOffset: CMTime        // between that timeline and the stored frames
    private let temp: URL?                 // a playable copy of an MKV, WebM or AVI

    var name: String { url.deletingPathExtension().lastPathComponent }
    /// As displayed: phones store portrait videos sideways, with a rotation
    var size: CGSize { let s = naturalSize.applying(transform); return CGSize(width: abs(s.width), height: abs(s.height)) }

    /// Blocks: call it off the main thread.
    convenience init(_ url: URL) throws {
        guard FileManager.default.fileExists(atPath: url.path) else { throw OptError("Can't find \(url.lastPathComponent)") }
        guard MediaKind.of(url) == .video else { throw OptError("\(url.lastPathComponent) isn't a video") }
        if let s = try VideoSource(url, playing: url, temp: nil) { self.init(s); return }
        let folder = try PDFTools.workFolder()
        do {
            let copy = try VideoSource.playable(url, in: folder)
            guard let s = try VideoSource(url, playing: copy, temp: folder) else { throw OptError("Can't read \(url.lastPathComponent)") }
            self.init(s)
            s.handedOver = true
        } catch { try? FileManager.default.removeItem(at: folder); throw error }
    }

    private var handedOver = false
    private init(_ s: VideoSource) {
        url = s.url; asset = s.asset; video = s.video; audio = s.audio; range = s.range; naturalSize = s.naturalSize; transform = s.transform
        fps = s.fps; format = s.format; sound = s.sound; mediaOffset = s.mediaOffset; temp = s.temp
    }

    /// nil when macOS can't play the file
    private init?(_ url: URL, playing file: URL, temp: URL?) throws {
        let a = AVURLAsset(url: file, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        typealias Loaded = (AVAssetTrack, [AVAssetTrack], CMTimeRange, CGSize, CGAffineTransform, Float, [CMFormatDescription], [AudioStreamBasicDescription], [AVAssetTrackSegment])
        let loaded: Loaded? = VideoTools.wait {
            guard let v = try await a.loadTracks(withMediaType: .video).first, try await a.load(.isPlayable), try await v.load(.isDecodable) else { return nil }
            let au = try await a.loadTracks(withMediaType: .audio)
            var desc: [AudioStreamBasicDescription] = []
            for t in au { if let d = try await t.load(.formatDescriptions).first?.audioStreamBasicDescription { desc.append(d) } }
            let (r, n, t, f, d, s) = try await v.load(.timeRange, .naturalSize, .preferredTransform, .nominalFrameRate, .formatDescriptions, .segments)
            return (v, au, r, n, t, f, d, desc, s)
        }
        guard let l = loaded, l.2.duration.seconds > 0, l.3.width > 0 else { return nil }
        self.url = url; self.temp = temp; asset = a
        video = l.0; audio = l.1; range = l.2; naturalSize = l.3; transform = l.4; fps = Double(l.5)
        format = l.6.count == 1 ? l.6[0] : nil; sound = l.7
        let real = l.8.filter { !$0.isEmpty }
        mediaOffset = real.first.map { $0.timeMapping.source.start - $0.timeMapping.target.start } ?? .zero
    }

    deinit { if let temp, !handedOver { try? FileManager.default.removeItem(at: temp) } }

    /// MKV, WebM and AVI: macOS can't open these, so ffmpeg puts them in an MP4 first. The
    /// picture is copied as it is when it can be.
    private static func playable(_ url: URL, in folder: URL) throws -> URL {
        guard let ff = Tools.ffmpeg else { throw OptError("\(url.lastPathComponent) needs ffmpeg (brew install ffmpeg)") }
        guard let i = VideoOptimiser.ffmpegInfo(url), i.hasVideo else { throw OptError("\(url.lastPathComponent) is damaged, or not a video") }
        let out = folder.appendingPathComponent("clip.mp4")
        let start = ["-hide_banner", "-nostdin", "-y", "-loglevel", "error", "-i", url.path, "-map", "0:v:0", "-map", "0:a:0?"]
        let end = ["-c:a", "aac_at", "-b:a", "192k", "-movflags", "+faststart", out.path]
        if ["h264", "hevc"].contains(i.videoCodec) {
            let r = try Tools.run(ff, start + ["-c:v", "copy"] + (i.videoCodec == "hevc" ? ["-tag:v", "hvc1"] : []) + end)
            if r.status == 0, try VideoSource(url, playing: out, temp: nil) != nil { return out }
        }
        let r = try Tools.run(ff, start + ["-c:v", "hevc_videotoolbox", "-q:v", "75", "-pix_fmt", "yuv420p", "-tag:v", "hvc1",
                                           "-vf", "scale=trunc(iw/2)*2:trunc(ih/2)*2"] + end)
        guard r.status == 0 else { throw OptError("ffmpeg: \(r.stderr)") }
        return out
    }

    /// The last frame at or before `t` that a video can start on without re-encoding.
    func cutPoint(_ t: CMTime) -> CMTime? {
        if t <= range.start { return range.start }
        guard let c = video.makeSampleCursor(presentationTimeStamp: t + mediaOffset) else { return nil }
        while !c.currentSampleSyncInfo.sampleIsFullSync.boolValue || c.presentationTimeStamp > t + mediaOffset {
            if c.stepInDecodeOrder(byCount: -1) != -1 { return range.start }
        }
        return max(range.start, c.presentationTimeStamp - mediaOffset)
    }

    /// Whether the two can share one video without re-encoding either
    func matches(_ o: VideoSource) -> Bool {
        if self === o { return true }
        guard let a = format, let b = o.format, a.mediaSubType == b.mediaSubType, transform == o.transform, naturalSize == o.naturalSize,
              atoms(a) == atoms(b), colour == o.colour, sound.count == o.sound.count else { return false }
        return zip(sound, o.sound).allSatisfy { $0.mFormatID == $1.mFormatID && $0.mSampleRate == $1.mSampleRate && $0.mChannelsPerFrame == $1.mChannelsPerFrame }
    }

    /// Whether a copy would play everywhere. An AVI can hold codecs that an MP4 shouldn't; a
    /// .mov stays a .mov, whatever it holds.
    var plays: Bool {
        if normExt(url.pathExtension) == "mov" { return true }
        guard let f = format else { return false }
        return [kCMVideoCodecType_H264, kCMVideoCodecType_HEVC].contains(f.mediaSubType.rawValue) && sound.allSatisfy { [kAudioFormatMPEG4AAC, kAudioFormatMPEG4AAC_HE].contains($0.mFormatID) }
    }

    /// The decoder's setup (avcC / hvcC). Players other than Apple's only read the first one.
    private func atoms(_ f: CMFormatDescription) -> [String: Data]? {
        let all = CMFormatDescriptionGetExtension(f, extensionKey: kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms) as? [String: Any]
        return all.map { $0.filter { ["avcC", "hvcC"].contains($0.key) }.compactMapValues { $0 as? Data } }
    }

    var colour: [String?] {
        [kCMFormatDescriptionExtension_ColorPrimaries, kCMFormatDescriptionExtension_TransferFunction, kCMFormatDescriptionExtension_YCbCrMatrix]
            .map { k in format.flatMap { CMFormatDescriptionGetExtension($0, extensionKey: k) as? String } }
    }
}

struct Clip: Identifiable, Equatable {
    let id = UUID()
    let source: VideoSource
    var start: CMTime
    var end: CMTime

    init(_ s: VideoSource) { source = s; start = s.range.start; end = s.range.end }
    var length: Double { (end - start).seconds }
    static func == (a: Clip, b: Clip) -> Bool { a.id == b.id && a.start == b.start && a.end == b.end }
}

/// Trims and joins videos, entirely on this Mac.
enum VideoTools {
    static let shortest = 0.1

    /// Runs async AVFoundation calls from a background thread. nil if they fail or take too long.
    static func wait<T>(_ body: @escaping () async throws -> T?) -> T? {
        let sem = DispatchSemaphore(value: 0)
        var out: T?
        Task.detached { out = try? await body(); sem.signal() }
        return sem.wait(timeout: .now() + 30) == .success ? out : nil
    }

    struct Plan {
        let clips: [Clip]
        /// The frames are copied as they are: quick, and nothing is lost
        let copies: Bool
        /// How much earlier than asked each clip starts, because of that
        let early: [Double]
        var ext: String { copies && clips.contains { normExt($0.source.url.pathExtension) == "mov" } ? "mov" : "mp4" }
    }

    /// A copied clip has to start on a full frame. It starts on the one before the chosen spot,
    /// rather than hiding the extra second in the file, where someone else could still find it.
    static func plan(_ clips: [Clip], exact: Bool) -> Plan {
        let reencode = Plan(clips: clips, copies: false, early: clips.map { _ in 0 })
        guard !exact, let first = clips.first?.source, clips.allSatisfy({ first.matches($0.source) && $0.source.plays }) else { return reencode }
        var moved = clips, early: [Double] = []
        for i in clips.indices {
            guard let t = clips[i].source.cutPoint(clips[i].start) else { return reencode }
            early.append((clips[i].start - t).seconds)
            moved[i].start = t
        }
        return Plan(clips: moved, copies: true, early: early)
    }

    /// Whether the clips differ in a way that needs re-encoding
    static func differ(_ clips: [Clip]) -> Bool {
        guard let first = clips.first?.source else { return false }
        return !clips.allSatisfy { first.matches($0.source) && $0.source.plays }
    }

    static func save(_ plan: Plan, to dest: URL) throws {
        guard let first = plan.clips.first?.source else { throw OptError("No video to save") }
        let work = try PDFTools.workFolder()
        defer { try? FileManager.default.removeItem(at: work) }
        let out = work.appendingPathComponent("out.\(dest.pathExtension)")
        try export(plan, out)
        try PDFTools.finish(out, at: dest, like: first.url)
    }

    private static func export(_ plan: Plan, _ out: URL) throws {
        let clips = plan.clips, first = clips[0].source
        let comp = AVMutableComposition()
        guard let v = comp.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else { throw OptError("Can't make a video") }
        let sounds = (0..<(clips.map(\.source.audio.count).max() ?? 0)).compactMap { _ in
            comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
        }
        var at = CMTime.zero
        var spans: [CMTimeRange] = []
        for c in clips {
            let r = CMTimeRange(start: c.start, end: c.end)
            try v.insertTimeRange(r, of: c.source.video, at: at)
            for (track, sound) in zip(c.source.audio, sounds) {
                guard let whole = wait({ try await track.load(.timeRange) }) else { continue }
                let part = whole.intersection(r)
                guard part.duration > .zero else { continue }
                let place = at + (part.start - r.start)
                // silence where a clip has no sound, so the rest stays in step
                let end = sound.timeRange.end.isValid ? sound.timeRange.end : .zero
                if place > end { sound.insertEmptyTimeRange(CMTimeRange(start: end, end: place)) }
                try sound.insertTimeRange(part, of: track, at: place)
            }
            spans.append(CMTimeRange(start: at, duration: r.duration))
            at = at + r.duration
        }

        let same = clips.allSatisfy { $0.source.size == first.size && $0.source.transform == first.transform && $0.source.colour == first.colour }
        if same { v.preferredTransform = first.transform }
        let preset = plan.copies ? AVAssetExportPresetPassthrough
            : Prefs.videoCodec == "h264" ? AVAssetExportPresetHighestQuality : AVAssetExportPresetHEVCHighestQuality
        guard let s = AVAssetExportSession(asset: comp, presetName: preset) else { throw OptError("Can't save this video") }
        if !plan.copies && !same { s.videoComposition = fit(clips, spans, v) }
        if !Prefs.stripMetadata, let m = wait({ try await first.asset.load(.metadata) }) { s.metadata = m }
        s.outputURL = out
        s.outputFileType = out.pathExtension == "mov" ? .mov : .mp4
        s.shouldOptimizeForNetworkUse = true
        let sem = DispatchSemaphore(value: 0)
        s.exportAsynchronously { sem.signal() }
        let job = JobProgress.current
        while sem.wait(timeout: .now() + 0.25) == .timedOut {
            if job?.isCancelled == true { s.cancelExport() }
            job?.report(Double(s.progress))
        }
        try JobProgress.check()
        guard s.status == .completed else { throw OptError(s.error?.localizedDescription ?? "Couldn't save the video") }
    }

    /// The first clip decides the shape. Others are fitted inside it with black bars, never stretched.
    private static func fit(_ clips: [Clip], _ spans: [CMTimeRange], _ track: AVMutableCompositionTrack) -> AVVideoComposition {
        let base = clips[0].source.size
        // big enough to keep the detail of the sharpest clip, up to 4K
        let long = { (s: CGSize) in max(s.width, s.height) }
        let k = max(1, min(clips.map { long($0.source.size) / long(base) }.max() ?? 1, 3840 / long(base)))
        let size = CGSize(width: (base.width * k / 2).rounded() * 2, height: (base.height * k / 2).rounded() * 2)
        let vc = AVMutableVideoComposition()
        vc.renderSize = size
        vc.frameDuration = CMTime(value: 1, timescale: CMTimeScale(min(60, max(24, clips.map(\.source.fps).max() ?? 30)).rounded()))
        // HDR stays HDR only when every clip is
        let c = clips[0].source.colour
        if clips.allSatisfy({ $0.source.colour == c }), let p = c[0], let t = c[1], let m = c[2] {
            (vc.colorPrimaries, vc.colorTransferFunction, vc.colorYCbCrMatrix) = (p, t, m)
        } else {
            vc.colorPrimaries = AVVideoColorPrimaries_ITU_R_709_2
            vc.colorTransferFunction = AVVideoTransferFunction_ITU_R_709_2
            vc.colorYCbCrMatrix = AVVideoYCbCrMatrix_ITU_R_709_2
        }
        vc.instructions = zip(clips, spans).map { clip, span in
            let s = clip.source
            let box = CGRect(origin: .zero, size: s.naturalSize).applying(s.transform)
            let f = min(size.width / box.width, size.height / box.height)
            let t = s.transform
                .concatenating(CGAffineTransform(translationX: -box.minX, y: -box.minY))
                .concatenating(CGAffineTransform(scaleX: f, y: f))
                .concatenating(CGAffineTransform(translationX: (size.width - box.width * f) / 2, y: (size.height - box.height * f) / 2))
            let layer = AVMutableVideoCompositionLayerInstruction(assetTrack: track)
            layer.setTransform(t, at: span.start)
            let i = AVMutableVideoCompositionInstruction()
            i.timeRange = span
            i.layerInstructions = [layer]
            return i
        }
        return vc
    }

    // MARK: Times

    /// "75", "1:15" or "1:02:03.5" in seconds
    static func seconds(_ text: String) -> Double? {
        let parts = text.split(separator: ":", omittingEmptySubsequences: false).map { Double($0) }
        guard (1...3).contains(parts.count), parts.allSatisfy({ $0 != nil && $0! >= 0 && $0!.isFinite }) else { return nil }
        return parts.reduce(0) { $0 * 60 + $1! }
    }

    static func clock(_ s: Double) -> String {
        let t = Int((max(0, s) * 10).rounded()), h = t / 36000, m = t / 600 % 60
        let sec = String(format: "%02d.%d", t / 10 % 60, t % 10)
        return h > 0 ? "\(h):" + String(format: "%02d:", m) + sec : "\(m):" + sec
    }
}
