@preconcurrency import AVFAudio
import Foundation

/// Speech to text for one finished recording. Kept this small so the model can be swapped and a
/// streaming version can replace it later. Never Apple's speech recognition.
protocol DotTranscribing: Sendable {
    func transcribe(audio: URL, noteID: String) async throws -> String
}

/// The OpenAI transcription endpoint, with the API key the owner pasted into the app.
struct OpenAITranscriber: DotTranscribing {
    /// The one place the model is named.
    static let model = "gpt-transcribe"
    /// Context for the recogniser, as used in the benchmark. No language is ever forced.
    static let prompt = "A short voice note dictated to a personal assistant app: instructions with names, apps and dates."
    static let endpoint = URL(string: "https://api.openai.com/v1/audio/transcriptions")!
    static let uploadLimit = 25 * 1024 * 1024
    private static let item = "openai.key"

    static var keyPresence: DotKeychain.Presence { DotKeychain.load(item).presence }
    static var hasKey: Bool { keyPresence == .present }
    /// For the live socket, which authenticates the same way. Never logged.
    static func key() -> String? {
        DotKeychain.read(item).map { String(decoding: $0, as: UTF8.self) }.flatMap { $0.isEmpty ? nil : $0 }
    }

    /// Stores the key, or removes it when given nothing. Returns whether a key is now stored.
    @discardableResult
    static func setKey(_ key: String?) -> Bool {
        let clean = (key ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let status = clean.isEmpty ? DotKeychain.delete(item) : DotKeychain.write(item, Data(clean.utf8))
        DotLog.line("setup.openaiKey", "\(clean.isEmpty ? "removed" : "stored") length=\(clean.count) keychain=\(status)")
        return hasKey
    }

    func transcribe(audio: URL, noteID: String) async throws -> String {
        let stored = DotKeychain.load(Self.item)
        if stored.presence == .locked { throw DotError.locked }
        guard let key = stored.data.map({ String(decoding: $0, as: UTF8.self) }), !key.isEmpty else {
            throw DotError.noKey
        }
        // The recording is a CAF file, which the endpoint does not take: make a WAV first.
        let wav = FileManager.default.temporaryDirectory.appendingPathComponent("dot-upload-\(noteID).wav")
        defer { try? FileManager.default.removeItem(at: wav) }
        let began = DotLog.nowMs()
        let seconds: Double
        do {
            seconds = try await DotAudio.speechWAV(from: audio, to: wav)
        } catch {
            DotLog.line("transcribe.convert", "FAILED note=\(noteID) \(DotLog.describe(error))")
            throw DotError.audio
        }
        guard let sound = try? Data(contentsOf: wav), !sound.isEmpty else { throw DotError.audio }
        DotLog.line("transcribe.convert", "note=\(noteID) audioSeconds=\(String(format: "%.1f", seconds)) "
            + "wavBytes=\(sound.count) ms=\(Int(DotLog.nowMs() - began))")
        guard seconds > 0.2 else { throw DotError.noSpeech }
        guard sound.count <= Self.uploadLimit else { throw DotError.tooLong }

        let boundary = UUID().uuidString
        let keywords = DotSettings.keywords
        var body = Data()
        for (name, value) in [("model", Self.model), ("prompt", Self.prompt)] + keywords.map({ ("keywords[]", $0) }) {
            body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".utf8))
        }
        body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"note.wav\"\r\nContent-Type: audio/wav\r\n\r\n".utf8))
        body.append(sound)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))
        var q = URLRequest(url: Self.endpoint)
        q.httpMethod = "POST"
        q.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        q.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        q.setValue("application/json", forHTTPHeaderField: "Accept")
        q.httpBody = body

        let reply: DotHTTP.Reply
        do {
            reply = try await DotHTTP.send(q, label: "transcribe model=\(Self.model) keywords=\(keywords.count)", slow: true)
        } catch DotError.interrupted {
            throw DotError.interrupted
        } catch {
            throw DotError.transcription("no connection")
        }
        guard reply.ok else {
            let code = DotHTTP.errorCode(reply.data)
            throw DotError.transcription(reply.status == 401 ? "OpenAI rejected the API key" : "\(reply.status) \(code)")
        }
        guard let json = try? JSONSerialization.jsonObject(with: reply.data) as? [String: Any],
              let text = (json["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) else {
            throw DotError.transcription("unreadable answer")
        }
        guard !text.isEmpty else { throw DotError.noSpeech }
        return text
    }
}

enum DotAudio {
    /// Writes `source` as 16 kHz mono 16-bit WAV (about 2 MB a minute), which is all speech
    /// recognition needs. Plain software conversion: no encoder that the background could be
    /// refused. Returns the length in seconds.
    @concurrent
    static func speechWAV(from source: URL, to target: URL) async throws -> Double {
        let input = try AVAudioFile(forReading: source)
        let from = input.processingFormat
        guard input.length > 0,
              let to = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: from, to: to),
              let chunk = AVAudioPCMBuffer(pcmFormat: from, frameCapacity: 32_768) else { throw DotError.audio }
        try? FileManager.default.removeItem(at: target)
        let output = try AVAudioFile(
            forWriting: target,
            settings: [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: 16_000,
                AVNumberOfChannelsKey: 1,
                AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsBigEndianKey: false,
            ],
            commonFormat: .pcmFormatFloat32, interleaved: false)

        var readError: Error?
        var written: AVAudioFramePosition = 0
        while true {
            guard let converted = AVAudioPCMBuffer(pcmFormat: to, frameCapacity: 16_384) else { throw DotError.audio }
            var failure: NSError?
            let status = converter.convert(to: converted, error: &failure) { _, state in
                guard readError == nil, input.framePosition < input.length else {
                    state.pointee = .endOfStream
                    return nil
                }
                do {
                    try input.read(into: chunk)
                } catch {
                    readError = error
                }
                guard readError == nil, chunk.frameLength > 0 else {
                    state.pointee = .endOfStream
                    return nil
                }
                state.pointee = .haveData
                return chunk
            }
            if let failure { throw failure }
            if converted.frameLength > 0 {
                try output.write(from: converted)
                written += AVAudioFramePosition(converted.frameLength)
            }
            if status != .haveData { break }
        }
        output.close()
        if let readError { throw readError }
        return Double(written) / 16_000
    }
}
