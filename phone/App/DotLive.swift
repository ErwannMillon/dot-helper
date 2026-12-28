@preconcurrency import AVFAudio
import Foundation

/// Experiment, behind the "Live transcription" setting: the note is transcribed while it is
/// spoken, over a WebSocket, so the text is there about half a second after the stop press.
///
/// The recording file is always written as well, and the file upload (DotTranscriber) remains
/// the fallback whenever this path is not certain: socket not ready, not caught up, closed,
/// failed, empty, or no final text within 2 s of the stop press (the benchmark's rules).
///
/// The tap only hands its samples to `feed` (which never waits); everything else happens here,
/// off the audio thread.
actor DotLive {
    static let model = "gpt-live-transcribe"
    private static let endpoint = URL(string: "wss://api.openai.com/v1/realtime?intent=transcription")!
    private static let rate = 24_000.0                 // the only rate the service accepts
    private static let chunkBytes = 7200               // 150 ms of mono 16-bit samples at 24 kHz
    private static let finalWaitMs = 2000.0

    private let noteID: String
    private let stream: AsyncStream<[Float]>
    private let feed: AsyncStream<[Float]>.Continuation
    private let socket: URLSessionWebSocketTask
    private let source: AVAudioFormat
    private let target: AVAudioFormat
    private let converter: AVAudioConverter
    private let began = DotLog.nowMs()

    private var pump: Task<Void, Never>?
    private var pending = Data()
    private var sentBytes = 0
    private var draining = false
    private var ready = false
    private var flushedAtMs: Double?
    private var backlogSeconds = 0.0
    private var failure: String?
    private var itemID: String?
    private var final: String?
    private var heardPartial = false
    private var closed = false

    /// nil when there is no key to use, or the audio format cannot be converted.
    init?(noteID: String, sampleRate: Double, stream: AsyncStream<[Float]>, feed: AsyncStream<[Float]>.Continuation) {
        guard let key = OpenAITranscriber.key(),
              let source = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false),
              let target = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: Self.rate, channels: 1, interleaved: true),
              let converter = AVAudioConverter(from: source, to: target) else { return nil }
        var q = URLRequest(url: Self.endpoint)
        q.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        self.noteID = noteID
        self.stream = stream
        self.feed = feed
        self.source = source
        self.target = target
        self.converter = converter
        socket = DotHTTP.session.webSocketTask(with: q)
    }

    /// Opens the socket and starts taking audio. Returns at once.
    nonisolated func start() {
        Task { await self.run() }
    }

    /// The note was cancelled or failed, or is not going to the real Dot.
    nonisolated func cancel() {
        feed.finish()
        Task { await self.close(why: "cancelled") }
    }

    private func run() async {
        socket.resume()
        pump = Task { await self.pumpAudio() }
        await receive()
    }

    // MARK: Audio out

    private func pumpAudio() async {
        for await samples in stream {
            pending.append(convert(samples))
            await drain(everything: false)
        }
    }

    /// The tap's samples (first channel, hardware rate) as 24 kHz 16-bit.
    private func convert(_ samples: [Float]) -> Data {
        guard !samples.isEmpty,
              let input = AVAudioPCMBuffer(pcmFormat: source, frameCapacity: AVAudioFrameCount(samples.count)),
              let output = AVAudioPCMBuffer(
                pcmFormat: target,
                frameCapacity: AVAudioFrameCount(Double(samples.count) * Self.rate / source.sampleRate) + 256),
              let channel = input.floatChannelData?[0] else { return Data() }
        samples.withUnsafeBufferPointer { channel.update(from: $0.baseAddress!, count: samples.count) }
        input.frameLength = AVAudioFrameCount(samples.count)
        var given = false
        var error: NSError?
        converter.convert(to: output, error: &error) { _, state in
            if given {
                state.pointee = .noDataNow
                return nil
            }
            given = true
            state.pointee = .haveData
            return input
        }
        guard error == nil, let converted = output.int16ChannelData?[0] else { return Data() }
        return Data(bytes: converted, count: Int(output.frameLength) * 2)
    }

    /// Sends what is waiting, in 150 ms pieces and in order. Until the session is ready the
    /// audio simply stays in `pending`.
    private func drain(everything: Bool) async {
        guard ready, !draining, failure == nil else { return }
        draining = true
        defer { draining = false }
        while failure == nil, pending.count >= Self.chunkBytes || (everything && !pending.isEmpty) {
            let piece = pending.prefix(Self.chunkBytes)
            pending.removeFirst(piece.count)
            sentBytes += piece.count
            let event = "{\"type\":\"input_audio_buffer.append\",\"audio\":\"\(Data(piece).base64EncodedString())\"}"
            do {
                try await socket.send(.string(event))
            } catch {
                fail("sendFailed")
            }
        }
    }

    // MARK: Events in

    private func receive() async {
        while !closed, failure == nil {
            let message: URLSessionWebSocketTask.Message
            do {
                message = try await socket.receive()
            } catch {
                if !closed { fail("socketClosed urlError=\((error as? URLError)?.code.rawValue ?? 0)") }
                return
            }
            guard case .string(let text) = message, let event = Self.parse(text) else { continue }
            let type = event.type
            switch type {
            case "session.created":
                do {
                    try await socket.send(.string(Self.sessionUpdate()))
                } catch {
                    fail("updateNotSent")
                }
            case "session.updated":
                guard !ready else { continue }
                ready = true
                flushedAtMs = DotLog.nowMs()
                backlogSeconds = Double(pending.count) / (Self.rate * 2)
                DotLog.line("live.ready", "note=\(noteID) ms=\(Int(DotLog.nowMs() - began)) "
                    + "backlogS=\(String(format: "%.1f", backlogSeconds)) keywords=\(DotSettings.keywords.count)")
                await drain(everything: false)
            case "input_audio_buffer.committed":
                itemID = event.item
            case "conversation.item.input_audio_transcription.delta":
                if !heardPartial {
                    heardPartial = true
                    DotLog.line("live.firstPartial", "note=\(noteID) ms=\(Int(DotLog.nowMs() - began))")
                }
            case "conversation.item.input_audio_transcription.completed":
                if itemID == nil || event.item == itemID { final = event.transcript ?? "" }
            case "conversation.item.input_audio_transcription.failed", "error":
                fail(type == "error" ? "serverError" : "transcriptionFailed")
            default:
                break
            }
        }
    }

    /// The three fields this client reads from an event.
    private static func parse(_ text: String) -> (type: String, item: String?, transcript: String?)? {
        guard let json = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
              let type = json["type"] as? String else { return nil }
        return (type, json["item_id"] as? String, json["transcript"] as? String)
    }

    private static func sessionUpdate() -> String {
        var transcription: [String: Any] = ["model": model, "prompt": OpenAITranscriber.prompt]
        let keywords = DotSettings.keywords
        if !keywords.isEmpty { transcription["keywords"] = keywords }
        // No language is set, so notes can be in any language.
        let input: [String: Any] = [
            "format": ["type": "audio/pcm", "rate": Int(rate)],
            "transcription": transcription,
            "turn_detection": NSNull(),
        ]
        let event: [String: Any] = ["type": "session.update", "session": ["type": "transcription", "audio": ["input": input]]]
        return (try? JSONSerialization.data(withJSONObject: event)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
    }

    private func fail(_ why: String) {
        if failure == nil { failure = why }
    }

    private func close(why: String) {
        guard !closed else { return }
        closed = true
        socket.cancel(with: .normalClosure, reason: nil)
        DotLog.line("live.closed", "note=\(noteID) why=\(why) sentS=\(String(format: "%.1f", Double(sentBytes) / (Self.rate * 2)))")
    }

    // MARK: The stop press

    /// Called after the recording has ended. Returns the final text, or nil when the file
    /// upload should be used instead; the log says which and why. `stopMs`: the stop press.
    func finish(stopMs: Double) async -> String? {
        feed.finish()
        await pump?.value
        func fallBack(_ why: String) -> String? {
            DotLog.milestone("live.fallback", "note=\(noteID) why=\(why) ready=\(ready) "
                + "sinceStopMs=\(Int(DotLog.nowMs() - stopMs)) (the recording is uploaded instead)")
            close(why: "fallback")
            return nil
        }
        if let failure { return fallBack(failure) }
        guard ready, let flushedAtMs else { return fallBack("notReady") }
        // The benchmark's rule: never commit while a backlog may still be unprocessed.
        let caughtUpAfter = backlogSeconds / 3 + 1
        guard (stopMs - flushedAtMs) / 1000 >= caughtUpAfter else {
            return fallBack("backlogTooFresh backlogS=\(String(format: "%.1f", backlogSeconds))")
        }
        await drain(everything: true)
        if let failure { return fallBack(failure) }
        do {
            try await socket.send(.string("{\"type\":\"input_audio_buffer.commit\"}"))
        } catch {
            return fallBack("commitNotSent")
        }
        let deadline = stopMs + Self.finalWaitMs
        while final == nil, failure == nil, DotLog.nowMs() < deadline {
            try? await Task.sleep(for: .milliseconds(30))
        }
        if let failure { return fallBack(failure) }
        guard let text = final?.trimmingCharacters(in: .whitespacesAndNewlines) else { return fallBack("noFinalIn2s") }
        guard !text.isEmpty else { return fallBack("emptyTranscript") }
        DotLog.milestone("live.final", "note=\(noteID) stopToFinalMs=\(Int(DotLog.nowMs() - stopMs)) chars=\(text.count) "
            + "sentS=\(String(format: "%.1f", Double(sentBytes) / (Self.rate * 2)))")
        close(why: "done")
        return text
    }
}
