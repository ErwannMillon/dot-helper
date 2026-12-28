import Foundation

/// One real request to Dot and where it stands, kept in UserDefaults under the id of the note
/// whose card shows it: the process that checks for the reply (a wake, a button) is usually
/// not the one that sent the request. Every step that is done is written here at once, so a
/// run that is cut short can be picked up by the next one and sends exactly the same thing.
struct DotJob: Codable, Sendable {
    let noteID: String
    /// Request id and idempotency token: a retry reuses it, so nothing is ever posted twice.
    var requestID = UUID().uuidString.lowercased()
    /// The transcript, or the tapped choice in full. nil until the recording is transcribed.
    var text: String?
    /// For a tapped choice: the message of Dot's it replies to, and the label as shown.
    var parent: String?
    var choice: String?
    var began = Date()
    var attempts = 0
    /// The screenshot as uploaded to the room. A retry attaches this same file again.
    var fileID: String?
    /// A screenshot was taken but could not be attached; the note goes (or went) without it.
    var withoutScreenshot = false
    /// A post of this request has been tried. Before trying again, look for it in the room.
    var posted = false
    /// Set once Dot's service has confirmed the message. `sentAt` is this phone's clock.
    var sentAt: Date?
    var outbound: String?
    var created: Date?
    var room: String?
    /// Set BEFORE an answer goes on the card: the message a tapped choice replies to, and
    /// Dot's choices in full (the card may show, and hand back, a shortened label).
    var answer: String?
    var options: [String]?
    /// Dot's whole reply (Markdown) and the link it offered, for the app's Status section and
    /// for a tap on the card's link.
    var reply: String?
    var linkLabel: String?
    var linkURL: String?

    var pending: DotPending? {
        guard let outbound, let created, let room else { return nil }
        return DotPending(tag: String(requestID.prefix(8)), outbound: outbound, created: created, room: room)
    }
}

/// The real Dot: transcribe, send, and one check for the reply. Knows nothing about cards or
/// the microphone; DotRecorder decides when to call it and puts the outcome on the card.
@MainActor
enum DotReal {
    static let dot = DotService()
    static let transcriber: any DotTranscribing = OpenAITranscriber()
    /// How long one process goes on polling (and holding a keep-alive of modes c to e).
    static let pollCapSeconds = 900.0
    /// A request older than this is no longer waited for (as in dot-helper).
    static let giveUpSeconds = 86_400.0
    /// A note that failed this often is no longer sent by itself (Retry on its card still works).
    static let attemptLimit = 6

    enum Sent {
        case ok
        /// This process is already sending that note; nothing was started.
        case busy
        /// Stopped because background time ran out. What was done is saved; any later run resumes.
        case interrupted
        /// The job was removed or replaced while this ran (the card was dismissed).
        case dropped
        case failed(String, retry: Bool)
    }

    enum Reply {
        case none
        case answer(DotAnswer)
        /// Nothing more will come for this request; the text says why.
        case ended(String)
        case failed(String, fatal: Bool)
    }

    /// Why the real Dot cannot be used, or nil when it can. Only a certain "nothing stored"
    /// counts: a Keychain that cannot be read right now (locked since a restart) leaves the
    /// note real, and its send fails as "unlock the phone" with Retry.
    static var unavailable: String? {
        if DotAuth.presence == .missing { return "not signed in" }
        if OpenAITranscriber.keyPresence == .missing { return "no OpenAI key" }
        return nil
    }
    static var enabled: Bool { DotSettings.realDot && unavailable == nil }

    // MARK: Jobs

    private static let key = "real.jobs"
    private static var jobs: [String: DotJob] {
        get {
            UserDefaults.standard.data(forKey: key)
                .flatMap { try? JSONDecoder().decode([String: DotJob].self, from: $0) } ?? [:]
        }
        set { UserDefaults.standard.set(try? JSONEncoder().encode(newValue), forKey: key) }
    }
    /// Notes whose send is running in this process, so a wake does not start a second one.
    private(set) static var sending: Set<String> = []

    static func job(_ noteID: String) -> DotJob? { jobs[noteID] }
    /// The note whose answer arrived last, if its request is still on record.
    static var lastAnswered: String? {
        jobs.values.filter { $0.answer != nil }.max { $0.began < $1.began }?.noteID
    }
    static func save(_ job: DotJob) { jobs[job.noteID] = job }
    static func remove(_ noteID: String) {
        jobs[noteID] = nil
        dropLive(noteID)
    }

    /// Notes not yet confirmed by Dot's service, oldest first. Their files must not be pruned,
    /// and every wake tries them again whether or not a card still shows them.
    static var unsent: [DotJob] {
        jobs.values.filter { $0.outbound == nil && -$0.began.timeIntervalSinceNow < giveUpSeconds }
            .sorted { $0.began < $1.began }
    }

    /// A new note has replaced every card: requests that were sent are no longer waited for.
    /// A request still on its way out is always kept.
    static func prune() {
        jobs = jobs.filter { $0.value.outbound == nil && -$0.value.began.timeIntervalSinceNow < giveUpSeconds }
        let kept = jobs
        fileIDs = fileIDs.filter { kept[$0.key] != nil }
        stages = stages.filter { kept[$0.key] != nil }
        stops = stops.filter { kept[$0.key] != nil }
        for noteID in live.keys where kept[noteID] == nil { dropLive(noteID) }
    }

    // MARK: Send

    private enum Screenshot {
        case none
        case ready(Data)
        /// One was taken for this note, but the reduced JPEG is missing or empty.
        case unusable
    }

    private static func screenshot(_ noteID: String) -> Screenshot {
        let small = DotLog.documents.appendingPathComponent("screenshot-\(noteID)-small.jpg")
        if let data = try? Data(contentsOf: small), !data.isEmpty { return .ready(data) }
        let names = (try? FileManager.default.contentsOfDirectory(atPath: DotLog.documents.path)) ?? []
        return names.contains { $0.hasPrefix("screenshot-\(noteID).") || $0.hasPrefix("screenshot-\(noteID)-") } ? .unusable : .none
    }

    // MARK: Work done before the stop press

    /// At the start press, once the microphone runs: refresh the sign-in if needed, verify the
    /// room, and open the connections the stop press will use. Never waited for.
    static func prewarm(noteID: String) {
        guard enabled else { return }
        let dot = dot
        Task.detached(priority: .userInitiated) {
            let began = DotLog.nowMs()
            async let openai: Void = DotHTTP.warm("https://api.openai.com/v1/models", label: "warm.openai(noKeySent,401expected)")
            var result = "ok"
            do { try await dot.warm() } catch { result = "FAILED message=\"\(DotError.message(error))\"" }
            await openai
            DotLog.line("warm.done", "note=\(noteID) dot=\(result) ms=\(Int(DotLog.nowMs() - began))")
        }
    }

    /// Screenshots uploaded while the note was still being recorded: note id to file id. Kept
    /// in UserDefaults so a later process can still use the file.
    private static let filesKey = "real.files"
    private static var fileIDs: [String: String] {
        get { UserDefaults.standard.dictionary(forKey: filesKey) as? [String: String] ?? [:] }
        set { UserDefaults.standard.set(newValue, forKey: filesKey) }
    }
    private static var uploads: [String: Task<Void, Never>] = [:]

    /// The moment the screenshot is attached (usually within a second of the start press): send
    /// it to the room now, so the stop press has nothing left to upload. A cancelled note just
    /// leaves the file unused, as in dot-helper.
    static func uploadScreenshot(noteID: String) {
        guard enabled, uploads[noteID] == nil, fileIDs[noteID] == nil, job(noteID)?.fileID == nil,
              case .ready(let data) = screenshot(noteID) else { return }
        uploads[noteID] = Task { @MainActor in
            let began = DotLog.nowMs()
            do {
                let id = try await dot.upload(data)
                fileIDs[noteID] = id
                DotLog.line("send.screenshot", "note=\(noteID) uploaded early=true bytes=\(data.count) ms=\(Int(DotLog.nowMs() - began))")
            } catch {
                DotLog.line("send.screenshot", "note=\(noteID) early upload FAILED message=\"\(DotError.message(error))\" "
                    + "ms=\(Int(DotLog.nowMs() - began)) (tried again at the stop press)")
            }
            uploads[noteID] = nil
        }
    }

    /// Live transcription sessions by note id, and when each note's stop press was.
    private static var live: [String: DotLive] = [:]
    private static var stops: [String: Double] = [:]
    /// What each stage of the last send took, for the one summary line per note.
    private static var stages: [String: String] = [:]

    static func startLive(noteID: String, sampleRate: Double, stream: AsyncStream<[Float]>,
                          feed: AsyncStream<[Float]>.Continuation) {
        guard enabled, let session = DotLive(noteID: noteID, sampleRate: sampleRate, stream: stream, feed: feed) else {
            feed.finish()
            return
        }
        live[noteID] = session
        session.start()
    }

    /// The note will not be sent to the real Dot (cancelled, failed, or the fake path).
    static func dropLive(_ noteID: String) {
        live.removeValue(forKey: noteID)?.cancel()
    }

    static func stopped(_ noteID: String, atMs: Double) { stops[noteID] = atMs }

    /// The one line per note: every stage and the totals from the stop press.
    static func timeline(_ noteID: String, event: String, via: String) {
        guard let job = job(noteID) else { return }
        let sent = job.sentAt.map { String(Int($0.timeIntervalSince(job.began) * 1000)) } ?? "n/a"
        let answer = event == "answer" ? String(Int(-job.began.timeIntervalSinceNow * 1000)) : "n/a"
        if job.parent == nil {
            // For the app's status section: the same facts in plain words.
            func seconds(_ ms: String) -> String { Double(ms).map { String(format: "%.1f s", $0 / 1000) } ?? "n/a" }
            let marks = (stages[noteID] ?? "").split(separator: " ")
            let path = marks.first { $0.hasPrefix("transcribeMs=") }.flatMap { $0.split(separator: "(").last?.dropLast() }
            let shot = marks.first { $0.hasPrefix("screenshot=") }?.dropFirst("screenshot=".count)
            DotSettings.lastTimeline = "stop→sent \(seconds(sent)) · stop→answer \(seconds(answer)) · "
                + "transcription: \(path.map(String.init) ?? "n/a") · screenshot: \(shot.map(String.init) ?? "n/a")"
            DotHistory.shared.update(noteID) { $0.timing = DotSettings.lastTimeline }
        }
        DotLog.milestone("note.timeline", "note=\(noteID) at=\(event) kind=\(job.parent == nil ? "note" : "choice") "
            + "\(stages[noteID] ?? "stages=unknown(sentByAnotherProcess)") "
            + "stopToSentMs=\(sent) stopToAnswerMs=\(answer) via=\(via)")
    }

    // MARK: Send

    /// The transcript: from the live session when there is one and it is sure, else by upload.
    private static func transcript(_ noteID: String) async throws -> (text: String, path: String) {
        if let session = live.removeValue(forKey: noteID) {
            if let text = await session.finish(stopMs: stops[noteID] ?? DotLog.nowMs()) { return (text, "live") }
            let text = try await transcriber.transcribe(audio: DotRecorder.noteFile(noteID), noteID: noteID)
            return (text, "fileAfterLiveMiss")
        }
        return (try await transcriber.transcribe(audio: DotRecorder.noteFile(noteID), noteID: noteID), "file")
    }

    /// The screenshot's file id for this note: the one uploaded during recording if there is
    /// one (waiting for that upload if it is still running), else uploaded now.
    private static func attachment(_ job: DotJob, awaitScreenshot: @escaping @MainActor () async -> Void) async throws
        -> (fileID: String?, without: Bool, how: String) {
        let noteID = job.noteID
        if job.parent != nil { return (nil, false, "none") }
        if job.fileID != nil || job.withoutScreenshot { return (job.fileID, job.withoutScreenshot, "saved") }
        // A screenshot may still be on its way for a very short note.
        await awaitScreenshot()
        if let running = uploads[noteID] { await running.value }
        if let id = fileIDs[noteID] { return (id, false, "early") }
        switch screenshot(noteID) {
        case .ready(let data):
            let began = DotLog.nowMs()
            let id = try await dot.upload(data)
            DotLog.line("send.screenshot", "note=\(noteID) uploaded early=false bytes=\(data.count) ms=\(Int(DotLog.nowMs() - began))")
            return (id, false, "atStop")
        case .unusable:
            DotLog.milestone("send.screenshot", "note=\(noteID) UNUSABLE (taken, but the reduced JPEG is missing "
                + "or empty): the note is sent without it and the card says so")
            return (nil, true, "unusable")
        case .none:
            return (nil, false, "none")
        }
    }

    /// Transcribes the recording and makes sure the screenshot is uploaded, both at the same
    /// time (each only if not done already), then posts the request; for a choice, posts the
    /// choice as a reply. Each finished step is saved before the next begins, and the job is
    /// read again after every wait, so it can be cut short and called again at any point.
    /// `progress` must not wait for the card. `awaitScreenshot`: gives a late screenshot a moment.
    static func deliver(noteID: String, progress: @MainActor (String) -> Void,
                        awaitScreenshot: @escaping @MainActor () async -> Void = {}) async -> Sent {
        guard var job = job(noteID) else { return .failed(DotError.stateLost.message, retry: false) }
        guard job.outbound == nil else { return .ok }
        guard sending.insert(noteID).inserted else { return .busy }
        defer { sending.remove(noteID) }
        let began = DotLog.nowMs()
        let request = job.requestID
        var marks = "resumed=\(job.attempts > 0)"
        /// False once the job was removed or replaced while this run was waiting.
        func current() -> Bool { self.job(noteID)?.requestID == request }
        func confirmed(_ room: DotRoom, _ message: DotMessage, how: String) -> Sent {
            job.outbound = message.id
            job.created = message.date
            job.room = room.id
            job.sentAt = Date()
            save(job)
            fileIDs[noteID] = nil
            stages[noteID] = marks
            DotLog.milestone("send.done", "note=\(noteID) confirmed=\(how) picture=\(message.picture) "
                + "withoutScreenshot=\(job.withoutScreenshot) attempt=\(job.attempts) ms=\(Int(DotLog.nowMs() - began))")
            timeline(noteID, event: "sent", via: how)
            return .ok
        }
        job.attempts += 1
        save(job)
        do {
            // Side by side: the upload of the screenshot (normally finished long ago, during
            // the recording) and the transcription.
            let asStarted = job
            async let attached = attachment(asStarted, awaitScreenshot: awaitScreenshot)
            if job.text == nil {
                progress("Transcribing…")
                let (text, path) = try await transcript(noteID)
                guard current() else { return .dropped }
                job.text = text
                save(job)
                DotHistory.shared.update(noteID) { $0.transcript = text }
                marks += " transcribeMs=\(Int(DotLog.nowMs() - began))(\(path))"
                DotLog.sensitive("transcribe.done", "note=\(noteID) path=\(path) chars=\(text.count) ms=\(Int(DotLog.nowMs() - began))",
                                 content: "text=\"\(text.replacingOccurrences(of: "\n", with: " ").prefix(600))\"")
            }
            var file = try await attached
            // One that arrived after the stop press (a late double-tap): taken along if its
            // upload is done, or is done within a second. Otherwise the note goes without it.
            if file.how == "none", job.parent == nil, uploads[noteID] != nil || fileIDs[noteID] != nil {
                let waitBegan = DotLog.nowMs()
                while fileIDs[noteID] == nil, uploads[noteID] != nil, DotLog.nowMs() - waitBegan < 1000 {
                    try? await Task.sleep(for: .milliseconds(50))
                }
                if let late = fileIDs[noteID] {
                    file = (late, false, "late")
                } else {
                    file = (nil, true, "lateMissed")
                    DotLog.milestone("send.screenshot", "note=\(noteID) LATE_NOT_SENT waitedMs=\(Int(DotLog.nowMs() - waitBegan)) "
                        + "(it arrived after the stop press and its upload was not done in time)")
                }
            }
            guard current() else { return .dropped }
            job.fileID = file.fileID
            job.withoutScreenshot = file.without
            save(job)
            marks += " screenshot=\(file.how) readyToPostMs=\(Int(DotLog.nowMs() - began))"
            // The same request every time: the saved text, the saved file, the saved id.
            let note = DotRequest(id: job.requestID, text: job.text ?? "", screenshot: job.fileID != nil)
            progress(job.parent != nil ? "" : "Sending the note\(job.fileID == nil ? "" : " and screenshot") to Dot…")
            DotLog.line("send.begin", "note=\(noteID) kind=\(job.parent == nil ? "note" : "choice") chars=\(job.text?.count ?? 0) "
                + "screenshot=\(job.fileID != nil) attempt=\(job.attempts) postedBefore=\(job.posted) tag=\(note.tag)")
            let postBegan = DotLog.nowMs()
            if job.posted {
                // An earlier post may have arrived without its acknowledgement reaching us.
                if let (room, found) = try await dot.find(note, picture: job.fileID != nil) {
                    guard current() else { return .dropped }
                    marks += " postMs=\(Int(DotLog.nowMs() - postBegan))(found)"
                    return confirmed(room, found, how: "foundInRoom")
                }
                guard current() else { return .dropped }
            }
            job.posted = true
            save(job)
            let (room, ack) = try await dot.send(note, fileID: job.fileID, reply: job.parent)
            guard current() else { return .dropped }
            marks += " postMs=\(Int(DotLog.nowMs() - postBegan))"
            return confirmed(room, ack, how: "acknowledged")
        } catch {
            let cause = error as? DotError
            if cause == .interrupted || Task.isCancelled {
                DotLog.milestone("send.interrupted", "note=\(noteID) transcribed=\(job.text != nil) uploaded=\(job.fileID != nil) "
                    + "posted=\(job.posted) ms=\(Int(DotLog.nowMs() - began)) (saved; the next wake or Retry carries on)")
                return .interrupted
            }
            let message = DotError.message(error)
            let hopeless = cause?.hopeless ?? false
            if hopeless, current() { remove(noteID) }
            DotLog.milestone("send.failed", "note=\(noteID) transcribed=\(job.text != nil) uploaded=\(job.fileID != nil) "
                + "posted=\(job.posted) attempt=\(job.attempts) retryable=\(!hopeless) message=\"\(message)\" "
                + "ms=\(Int(DotLog.nowMs() - began))")
            DotHistory.shared.update(noteID) { $0.failure = message }
            return .failed(message, retry: !hopeless)
        }
    }

    // MARK: Check

    /// One look at the conversation: has Dot answered this note's request? dot-helper's rules:
    /// a reply counts when it is a direct reply to the request or carries its tag, and opens
    /// with Done or Input needed (or ends in a question mark); choice buttons count by themselves.
    static func check(noteID: String, via: String) async -> Reply {
        guard let job = job(noteID), let pending = job.pending else { return .none }
        let began = DotLog.nowMs()
        func log(_ result: String) {
            DotLog.line("check.real", "note=\(noteID) via=\(via) result=\(result) ms=\(Int(DotLog.nowMs() - began)) "
                + "sinceSentS=\(Int(-pending.created.timeIntervalSinceNow))")
        }
        do {
            let (room, rows) = try await dot.history()
            // The job may have moved on while we waited (a choice was tapped, the card dismissed).
            guard self.job(noteID)?.requestID == job.requestID else {
                log("stale")
                return .none
            }
            guard room.id == pending.room else { throw DotError.account }
            let notice = rows.lazy.compactMap { DotNotice.match($0, pending) }.first
            let answer = notice.flatMap { found in rows.first { $0.id == found.messageID } }
            // Which buttons belong to this request. dot-helper (Helper.swift, `receive`) takes the
            // newest message with buttons that arrived while it was watching. A fresh process has
            // watched nothing, so "arrived since the request" stands in for that, narrowed down:
            // buttons on a message tied to the request (a direct reply, or its tag) come first;
            // buttons on an untied message count only when it is Dot's newest message, came no
            // earlier than the answer, and does not carry another request's tag.
            let marker = "[\(pending.tag)]"
            let since = rows.filter { !$0.mine && $0.date >= pending.created && !pending.foreign($0.text) }
            let pickers = since.filter { !$0.options.isEmpty }
            let tied = pickers.last { $0.parent == pending.outbound || $0.text.localizedCaseInsensitiveContains(marker) }
            let loose = pickers.last.flatMap { picker in
                picker.id == since.last?.id && picker.date >= (answer?.date ?? pending.created) ? picker : nil
            }
            if var card = DotAnswer.make(notice: notice, answer: answer, chooser: tied ?? loose) {
                card.request = job.requestID
                log("answer input=\(card.input) options=\(card.options.count) picker=\(tied != nil ? "tied" : loose != nil ? "loose" : "none") "
                    + "headlineChars=\(card.text.count) rows=\(rows.count)")
                return .answer(card)
            }
            if pending.movedOn(rows) {
                log("movedOn rows=\(rows.count)")
                return .ended("The conversation went on in ChatGPT.")
            }
            if -pending.created.timeIntervalSinceNow > giveUpSeconds {
                log("gaveUp")
                return .ended("Check Dot for the result.")
            }
            log("none rows=\(rows.count)")
            return .none
        } catch {
            let cause = error as? DotError
            if cause == .interrupted || Task.isCancelled {
                log("interrupted")
                return .none
            }
            let message = DotError.message(error)
            let fatal = cause?.fatal ?? false
            log("FAILED fatal=\(fatal) message=\"\(message)\"")
            return .failed(message, fatal: fatal)
        }
    }

    /// Called BEFORE the answer goes on the card, so a tap on a choice always finds what it
    /// replies to. False = the job is no longer the one that was checked; show nothing.
    static func answered(_ noteID: String, answer: DotAnswer) -> Bool {
        guard var job = job(noteID), job.requestID == answer.request else { return false }
        job.answer = answer.id
        job.options = answer.options
        job.reply = answer.full
        job.linkLabel = answer.link?.label
        job.linkURL = answer.link?.url
        save(job)
        // Kept apart from the job, which the next note removes.
        DotSettings.lastReply = (answer.full, answer.link?.label ?? "", answer.link?.url ?? "")
        DotHistory.shared.update(noteID) {
            $0.headline = answer.text
            $0.more = DotHistory.more(answer.full)
            $0.input = answer.input
            $0.linkLabel = answer.link?.label ?? ""
            $0.linkURL = answer.link?.url ?? ""
            $0.answerID = answer.id
            $0.answered = Date()
            $0.failure = ""
        }
        return true
    }

    /// Turns the answered request into a new one that sends the tapped choice as a reply.
    /// `answerID` and `index` are what the button was drawn with; `label` is what it showed.
    /// Dot gets the choice in full. nil = the tap does not belong to the answer on record.
    static func choose(_ noteID: String, answerID: String?, index: Int?, label: String) -> String? {
        guard let job = job(noteID), let answer = job.answer, let options = job.options else { return nil }
        if let answerID, !answerID.isEmpty, answerID != answer { return nil }
        let limit = DotNoteAttributes.ContentState.optionLimit
        func shows(_ option: String) -> Bool { option == label || DotNoteAttributes.ContentState.clip(option, to: limit) == label }
        let full: String
        if let index, options.indices.contains(index), shows(options[index]) {
            full = options[index]
        } else if let match = options.first(where: shows) {
            full = match
        } else {
            return nil
        }
        save(DotJob(noteID: noteID, text: full, parent: answer, choice: label))
        DotHistory.shared.update(noteID) { $0.choices.append(full) }
        return full
    }
}
