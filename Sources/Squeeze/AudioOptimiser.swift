import Foundation
import AVFoundation
import AudioToolbox

/// Audio: only compressed when it's worth it.
/// - Lossless (WAV, AIFF, FLAC, Apple Lossless) becomes AAC in an .m4a, typically 7–10× smaller.
/// - Lossy files (MP3, AAC) are re-encoded only when their bitrate is well above what the content
///   needs (≥ 1.5× the target). Anything already lean is left alone: squeezing it again would
///   only lose quality for a few KB.
/// - HE-AAC and other already-efficient codecs are always skipped.
/// Tags and cover art are kept. Encoding uses Apple's AAC encoder (AudioToolbox).
enum AudioOptimiser {
    struct Info {
        var hasAudio = false
        var codec: AudioFormatID = 0
        var channels = 2
        var sampleRate: Double = 0
        var bitrate: Double = 0      // bits per second
        var duration: Double = 0
    }

    static let losslessCodecs: Set<AudioFormatID> = [kAudioFormatLinearPCM, kAudioFormatAppleLossless, kAudioFormatFLAC]
    /// Already as small as audio sensibly gets
    static let efficientCodecs: Set<AudioFormatID> = [kAudioFormatMPEG4AAC_HE, kAudioFormatMPEG4AAC_HE_V2, kAudioFormatOpus]

    static func info(_ url: URL) -> Info {
        let asset = AVURLAsset(url: url)
        let sem = DispatchSemaphore(value: 0)
        var info = Info()
        Task.detached {
            if let t = try? await asset.loadTracks(withMediaType: .audio).first {
                info.hasAudio = true
                if let rate = try? await t.load(.estimatedDataRate) { info.bitrate = Double(rate) }
                if let f = (try? await t.load(.formatDescriptions))?.first,
                   let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(f)?.pointee {
                    info.codec = asbd.mFormatID
                    info.channels = Int(asbd.mChannelsPerFrame)
                    info.sampleRate = asbd.mSampleRate
                }
            }
            if let d = try? await asset.load(.duration) { info.duration = d.seconds.isFinite ? d.seconds : 0 }
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + 15)
        if info.bitrate <= 0, info.duration > 0 { info.bitrate = Double(fileSize(url)) * 8 / info.duration }
        return info
    }

    /// Target bitrate in kbps. Speech (mostly mono) needs far less than music.
    static func target(channels: Int, lossless: Bool, aggressive: Bool) -> Int {
        let smaller = aggressive || Prefs.audioQuality == "small"
        let mono = channels < 2
        switch (lossless, smaller) {
        case (true, false): return mono ? 96 : 192     // transparent for music
        case (true, true), (false, false): return mono ? 64 : 128
        case (false, true): return mono ? 48 : 96
        }
    }

    static func run(_ input: URL, _ o: Options, _ work: URL) throws -> URL {
        let inf = info(input)
        guard inf.hasAudio else { throw OptError("No audio found") }
        let lossless = losslessCodecs.contains(inf.codec)
        let forced = o.audioBitrateK != nil   // a size target: always encode
        if !forced {
            if efficientCodecs.contains(inf.codec) { throw Unchanged() }
            if lossless && !Prefs.audioConvertLossless { throw Unchanged() }
        }
        let kbps = o.audioBitrateK ?? target(channels: inf.channels, lossless: lossless, aggressive: o.aggressive)
        // A lossy file only gets re-encoded when it's far above what it needs
        if !lossless, !forced, inf.bitrate < Double(kbps * 1000) * 1.5 { throw Unchanged() }

        let inExt = normExt(input.pathExtension)
        let outExt: String
        switch inExt {
        case "mp3": outExt = "mp3"
        case "m4a", "mp4", "m4v", "mov", "aac": outExt = inExt   // AAC goes back in the same kind of file
        default: outExt = "m4a"                                  // WAV, AIFF, FLAC, CAF
        }
        let out = work.appendingPathComponent("out.\(outExt)")

        if let ff = Tools.ffmpeg {
            try ffmpeg(ff, input, out, outExt: outExt, kbps: kbps, inf: inf)
        } else if outExt != "mp3" {
            // macOS's own converter: same Apple AAC encoder, though tags may not all carry over
            let r = try Tools.run("/usr/bin/afconvert", ["-f", outExt == "aac" ? "adts" : "m4af", "-d", "aac",
                                                         "-b", "\(kbps * 1000)", "-s", "0",
                                                         input.path, out.path])
            guard r.status == 0 else { throw OptError("afconvert: \(r.stderr)") }
        } else {
            throw Unchanged()   // re-encoding MP3 needs ffmpeg (LAME); leave it as it is
        }
        // Not worth a generation of lossy encoding for a small gain
        if !forced && !lossless && fileSize(out) > fileSize(input) * 85 / 100 { throw Unchanged() }
        return out
    }

    private static func ffmpeg(_ ff: String, _ input: URL, _ out: URL, outExt: String, kbps: Int, inf: Info) throws {
        var args = ["-hide_banner", "-nostdin", "-y", "-loglevel", "error", "-threads", "2",
                    "-progress", "pipe:1", "-nostats", "-i", input.path, "-map", "0:a:0"]
        let coverOK = ["mp3", "m4a", "mp4", "m4v", "mov"].contains(outExt)
        if coverOK { args += ["-map", "0:v?", "-c:v", "copy", "-disposition:v", "attached_pic"] }
        // Apple's AAC encoder tops out at 48 kHz; nobody hears above that anyway
        // Very low bitrates (tight size targets): stereo below ~56 kbps sounds worse than mono,
        // and the AAC encoder won't go that low for stereo anyway
        if kbps < 56 && inf.channels >= 2 { args += ["-ac", "1"] }
        if kbps < 32 { args += ["-ar", "22050"] }
        else if inf.sampleRate > 48000 { args += ["-ar", "48000"] }
        args += ["-b:a", "\(kbps)k", "-map_metadata", "0"]
        if ["m4a", "mp4", "m4v", "mov"].contains(outExt) { args += ["-movflags", "+faststart"] }
        let progress = ProgressParse.ffmpeg(total: inf.duration)
        func attempt(_ codec: String) throws -> Tools.Result {
            try Tools.run(ff, args + ["-c:a", codec, out.path], progress: progress)
        }
        if outExt == "mp3" {
            let r = try attempt("libmp3lame")
            guard r.status == 0 else { throw OptError("ffmpeg: \(r.stderr)") }
            return
        }
        // aac_at = Apple's encoder (best quality per bit); ffmpeg's own if this build lacks it
        var r = try attempt("aac_at")
        if r.status != 0 { r = try attempt("aac") }
        guard r.status == 0 else { throw OptError("ffmpeg: \(r.stderr)") }
    }
}
