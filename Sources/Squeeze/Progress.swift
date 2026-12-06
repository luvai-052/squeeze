import Foundation

/// Thrown when the user cancels a job. The original file is never touched: encoders only
/// ever write into a temp folder, and the result is checked for cancellation before it
/// replaces anything.
struct Cancelled: Error {}

/// The context of one job: live progress for its card, and cancellation. It's created when
/// the job is queued (so a waiting job can be cancelled too) and is current on the worker
/// thread while the job runs. Encoders report through `Tools.run(progress:)`; updates are
/// throttled to at most two a second and only when the fraction moved by 1% or more.
final class JobProgress {
    private static let key = "squeeze.jobProgress"
    private let send: (Double) -> Void
    private let lock = NSLock()
    private var last = -1.0
    private var lastTime = Date.distantPast
    private var cancelled = false
    private var process: Process?
    /// Files Squeeze picked up on its own (watched folders). Only these run at background
    /// priority in low-impact mode; anything the user started and is waiting for runs at full speed.
    var background = false

    init(_ send: @escaping (Double) -> Void) { self.send = send }

    static var current: JobProgress? { Thread.current.threadDictionary[key] as? JobProgress }

    static func run<T>(_ job: JobProgress, _ body: () throws -> T) rethrows -> T {
        Thread.current.threadDictionary[key] = job
        defer { Thread.current.threadDictionary[key] = nil }
        return try body()
    }

    /// Throws `Cancelled` if the job on this thread has been cancelled.
    static func check() throws {
        if current?.isCancelled == true { throw Cancelled() }
    }

    var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }

    /// Stops the encoder that's running right now (if any); everything after it is skipped.
    func cancel() {
        lock.lock()
        cancelled = true
        let p = process
        lock.unlock()
        if let p, p.isRunning { p.terminate() }
    }

    /// Returns false when the job was cancelled before the tool got going.
    func attach(_ p: Process) -> Bool {
        lock.lock(); defer { lock.unlock() }
        process = p
        return !cancelled
    }

    func detach() { lock.lock(); process = nil; lock.unlock() }

    func report(_ raw: Double) {
        let f = min(1, max(0, raw))
        lock.lock()
        let now = Date()
        let due = !cancelled && f - last >= 0.01 && now.timeIntervalSince(lastTime) >= 0.5
        if due { last = f; lastTime = now }
        lock.unlock()
        if due { send(f) }
    }
}

enum ProgressParse {
    /// ffmpeg `-progress pipe:1` → `out_time_us=12345678`
    static func ffmpeg(total seconds: Double) -> ((Substring) -> Double?)? {
        guard seconds > 0 else { return nil }
        return { line in
            guard line.hasPrefix("out_time_us="), let us = Double(line.dropFirst(12)) else { return nil }
            return us / 1_000_000 / seconds
        }
    }

    /// Ghostscript prints "Processing pages 1 through N." then "Page K" as each page is done.
    static func ghostscript() -> (Substring) -> Double? {
        var total = 0.0
        let lock = NSLock()
        return { line in
            lock.lock(); defer { lock.unlock() }
            if line.hasPrefix("Processing pages"), let n = line.split(separator: " ").last.flatMap({ Double($0.trimmingCharacters(in: .punctuationCharacters)) }) {
                total = n; return 0
            }
            if line.hasPrefix("Page "), total > 0, let k = Double(line.dropFirst(5)) { return (k - 1) / total }
            return nil
        }
    }
}
