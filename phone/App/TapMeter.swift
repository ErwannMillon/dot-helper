import AVFAudio
import Foundation

/// Lives on the audio thread's side of the fence: measures what the microphone delivered and
/// writes it to the file. Nothing here touches the main actor.
///
/// The file write happens under the same lock as the counters. That is too much work for a
/// production tap, but it is kept here and measured instead: every callback is timed
/// (`callbackMaxMs`, mean) and gaps in the sample clock are counted (`droppedFrames`).
final class TapMeter: @unchecked Sendable {
    struct Stats: Sendable {
        /// Frames the tap delivered while the file was open, and how many of them were written.
        var receivedFrames: Int64 = 0
        var receivedBuffers = 0
        var writtenFrames: Int64 = 0
        var writeErrors = 0
        var firstWriteError: String?
        /// Frames delivered after the file was closed (mode c keeps the microphone open).
        var discardedFrames: Int64 = 0
        /// Buffers whose sample format this meter cannot read (their level counts as unknown).
        var unsupportedBuffers = 0
        var peak: Float = 0
        var sumSquares: Double = 0
        var samples: Int64 = 0
        var nonZeroSamples: Int64 = 0
        var firstBufferMs: Double?
        var lastBufferAtMs: Double?
        var longestGapMs: Double = 0
        /// Frames missing according to the tap's own sample clock, and how many times it jumped.
        var droppedFrames: Int64 = 0
        var discontinuities = 0
        var callbackMaxMs: Double = 0
        var callbackSumMs: Double = 0
        var callbacks = 0
        /// RMS level of each second of audio in dBFS (-120 = digital silence), oldest first.
        var secondRmsDb: [Int8] = []
        /// Seconds in which at least half of the samples were not exactly zero.
        var liveSeconds = 0

        var callbackMeanMs: Double { callbacks > 0 ? callbackSumMs / Double(callbacks) : 0 }
        var nonZeroRatio: Double { samples > 0 ? Double(nonZeroSamples) / Double(samples) : 0 }
        var rms: Double { samples > 0 ? (sumSquares / Double(samples)).squareRoot() : 0 }
    }

    /// Level of one buffer, read with the buffer's real sample format and stride.
    private struct Measure {
        var peak: Float = 0
        var squares: Double = 0
        var nonZero = 0
        var count = 0
        var supported = true
        /// The samples themselves (first channel), kept only when something listens live.
        var kept: [Float]?

        mutating func add(_ sample: Float) {
            kept?.append(sample)
            let magnitude = abs(sample)
            if magnitude > peak { peak = magnitude }
            squares += Double(sample) * Double(sample)
            if sample != 0 { nonZero += 1 }
            count += 1
        }
    }

    private static let maxSeconds = 3600

    private let lock = NSLock()
    private var file: AVAudioFile?
    private var stats = Stats()
    private var nextSampleTime: AVAudioFramePosition?
    private var windowSquares = 0.0
    private var windowSamples = 0
    private var windowNonZero = 0
    private var nextProgress: Int64
    private let progressEvery: Int64
    private let windowLength: Int
    private let enterMs: Double
    /// Gets every buffer's samples (first channel) while the file is open. It must return at
    /// once and never wait: it is called from the tap. Set before the tap is installed.
    private let live: (@Sendable ([Float]) -> Void)?

    init(file: AVAudioFile, sampleRate: Double, enterMs: Double, live: (@Sendable ([Float]) -> Void)? = nil) {
        self.file = file
        self.enterMs = enterMs
        self.live = live
        windowLength = max(1, Int(sampleRate))
        progressEvery = Int64(sampleRate * 10)
        nextProgress = progressEvery
    }

    /// iOS 26 tap. Built here, outside the main actor, so the block carries no actor isolation.
    func makeBlock() -> AVAudioNodeTapBlock {
        { [self] buffer, when in consume(buffer, when: when) }
    }

    /// iOS 27 tap: a Sendable closure over a read-only buffer.
    @available(iOS 27.0, *)
    func makeProvider() -> @Sendable (AVReadOnlyAudioPCMBuffer, AVAudioTime) -> Void {
        { [self] buffer, when in consumeReadOnly(buffer, when: when) }
    }

    private func consume(_ buffer: AVAudioPCMBuffer, when: AVAudioTime) {
        let began = DotLog.nowMs()
        let frames = Int(buffer.frameLength)
        let step = max(1, Int(buffer.stride))
        var measure = Measure()
        if live != nil { measure.kept = []; measure.kept?.reserveCapacity(frames) }
        if let channels = buffer.floatChannelData {
            let samples = channels[0]
            for frame in 0..<frames { measure.add(samples[frame * step]) }
        } else if let channels = buffer.int16ChannelData {
            let samples = channels[0]
            for frame in 0..<frames { measure.add(Float(samples[frame * step]) / 32768) }
        } else if let channels = buffer.int32ChannelData {
            let samples = channels[0]
            for frame in 0..<frames { measure.add(Float(Double(samples[frame * step]) / 2_147_483_648)) }
        } else {
            measure.supported = false
        }
        record(frames: frames, measure: measure, when: when, began: began) { file in
            try file.write(from: buffer)
        }
    }

    @available(iOS 27.0, *)
    private func consumeReadOnly(_ buffer: AVReadOnlyAudioPCMBuffer, when: AVAudioTime) {
        let began = DotLog.nowMs()
        let frames = buffer.frameLength
        let step = max(1, buffer.stride)
        var measure = Measure()
        if live != nil { measure.kept = []; measure.kept?.reserveCapacity(frames) }
        switch buffer.channelData(0) {
        case .float(let samples):
            var index = 0
            while index < samples.count, measure.count < frames {
                measure.add(samples[index])
                index += step
            }
        case .int16(let samples):
            var index = 0
            while index < samples.count, measure.count < frames {
                measure.add(Float(samples[index]) / 32768)
                index += step
            }
        case .int32(let samples):
            var index = 0
            while index < samples.count, measure.count < frames {
                measure.add(Float(Double(samples[index]) / 2_147_483_648))
                index += step
            }
        @unknown default:
            measure.supported = false
        }
        record(frames: frames, measure: measure, when: when, began: began) { file in
            try file.write(from: buffer)
        }
    }

    private func record(frames: Int, measure: Measure, when: AVAudioTime, began: Double,
                        write: (AVAudioFile) throws -> Void) {
        lock.lock()
        defer {
            let took = DotLog.nowMs() - began
            stats.callbacks += 1
            stats.callbackSumMs += took
            stats.callbackMaxMs = max(stats.callbackMaxMs, took)
            lock.unlock()
        }

        if let last = stats.lastBufferAtMs { stats.longestGapMs = max(stats.longestGapMs, began - last) }
        stats.lastBufferAtMs = began
        if when.isSampleTimeValid {
            if let expected = nextSampleTime, when.sampleTime > expected {
                stats.droppedFrames += when.sampleTime - expected
                stats.discontinuities += 1
            }
            nextSampleTime = when.sampleTime + AVAudioFramePosition(frames)
        }

        guard let file else {
            stats.discardedFrames += Int64(frames)      // mode c: microphone open, samples dropped
            return
        }
        stats.receivedFrames += Int64(frames)
        stats.receivedBuffers += 1
        if let live, let samples = measure.kept { live(samples) }
        do {
            try write(file)
            stats.writtenFrames += Int64(frames)
        } catch {
            stats.writeErrors += 1
            if stats.firstWriteError == nil {
                let text = DotLog.describe(error)
                stats.firstWriteError = text
                DotLog.lineAsync("audio.writeError.first", "afterFrames=\(stats.receivedFrames) \(text)")
            }
        }

        if measure.supported {
            stats.peak = max(stats.peak, measure.peak)
            stats.sumSquares += measure.squares
            stats.samples += Int64(measure.count)
            stats.nonZeroSamples += Int64(measure.nonZero)
            windowSquares += measure.squares
            windowSamples += measure.count
            windowNonZero += measure.nonZero
            if windowSamples >= windowLength { closeWindow() }
        } else {
            stats.unsupportedBuffers += 1
        }

        if stats.firstBufferMs == nil {
            let ms = began - enterMs
            stats.firstBufferMs = ms
            DotLog.lineAsync("audio.firstBuffer", "msSinceIntentEnter=\(Int(ms)) frames=\(frames) "
                + "peak=\(String(format: "%.5f", measure.peak)) readable=\(measure.supported)")
        }
        if stats.receivedFrames >= nextProgress {
            nextProgress += progressEvery
            DotLog.lineAsync("audio.progress", "frames=\(stats.receivedFrames) written=\(stats.writtenFrames) "
                + "peak=\(String(format: "%.5f", stats.peak)) lastSecondRmsDb=\(stats.secondRmsDb.last.map(String.init) ?? "none") "
                + "longestGapMs=\(Int(stats.longestGapMs)) callbackMaxMs=\(String(format: "%.2f", stats.callbackMaxMs))")
        }
    }

    private func closeWindow() {
        guard windowSamples > 0 else { return }
        let rms = (windowSquares / Double(windowSamples)).squareRoot()
        let decibels = rms > 0 ? max(-120, 20 * log10(rms)) : -120
        if stats.secondRmsDb.count < Self.maxSeconds { stats.secondRmsDb.append(Int8(decibels.rounded())) }
        if windowNonZero * 2 >= windowSamples { stats.liveSeconds += 1 }
        windowSquares = 0
        windowSamples = 0
        windowNonZero = 0
    }

    /// Stops writing and closes the file (later buffers are only counted as discarded), then
    /// returns the totals. Safe to call twice.
    func closeFile() -> Stats {
        lock.lock()
        defer { lock.unlock() }
        if let file {
            // A trailing part-second only counts if it is at least half a second long.
            if windowSamples * 2 >= windowLength { closeWindow() }
            file.close()
        }
        file = nil
        return stats
    }

    func snapshot() -> Stats {
        lock.lock()
        defer { lock.unlock() }
        return stats
    }
}
