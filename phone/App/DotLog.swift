import Foundation
import os

/// Append-only text log in Documents (retrievable with `devicectl device copy from`).
/// Never pass audio or screenshot content here: only event names, sizes, codes and timings.
///
/// The file uses "until first unlock" protection, so nothing can be written between a reboot
/// and the first unlock. That one test needs Console on the Mac; every line is mirrored there.
enum DotLog {
    static let fileName = "dot-phone.log"
    static let url = documents.appendingPathComponent(fileName)
    static var documents: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }

    private static let queue = DispatchQueue(label: "dotphone.log")
    private static let system = Logger(subsystem: Bundle.main.bundleIdentifier ?? "DotPhone", category: "app")
    private static let pid = ProcessInfo.processInfo.processIdentifier
    private static let clock = ContinuousClock()
    private static let origin = ContinuousClock().now

    // Only touched on `queue`.
    nonisolated(unsafe) private static var handle: FileHandle?
    nonisolated(unsafe) private static var failures = 0
    private static let invocations = OSAllocatedUnfairLock(initialState: 0)

    /// Milliseconds on the continuous clock (it keeps counting while the phone sleeps, like
    /// `Task.sleep(for:)` does), for intervals and deadlines. Only differences are meaningful.
    static func nowMs() -> Double {
        let (seconds, attoseconds) = (clock.now - origin).components
        return Double(seconds) * 1000 + Double(attoseconds) / 1e15
    }

    /// Synchronous: the line has been handed to the kernel before the caller continues, so it
    /// survives the process being killed on the very next statement.
    static func line(_ event: String, _ detail: String = "") {
        let text = format(event, detail)
        queue.sync { write(text, sync: false) }
    }

    /// Like `line`, and also forces the file to storage. For the few lines a verdict hangs on.
    static func milestone(_ event: String, _ detail: String = "") {
        let text = format(event, detail)
        queue.sync { write(text, sync: true) }
    }

    /// For lines that carry what the owner said or chose. `content` goes to the log file in
    /// Documents only; the unified log (Console, sysdiagnose) gets the line without it.
    static func sensitive(_ event: String, _ detail: String, content: String) {
        let head = String(format(event, detail).dropLast())
        system.log("\(head, privacy: .public) <content kept out of the unified log>")
        let text = head + " " + content + "\n"
        queue.sync { write(text, sync: false, mirror: false) }
    }

    /// For the realtime audio thread: never blocks on file I/O.
    static func lineAsync(_ event: String, _ detail: String = "") {
        let text = format(event, detail)
        queue.async { write(text, sync: false) }
    }

    /// For the path between the Action Button press and the microphone starting: the line goes
    /// to the unified log at once, and to the file without making the caller wait for file I/O.
    /// Call `flush()` when the hurry is over (the intent returning, or a failure).
    static func quick(_ event: String, _ detail: String = "") {
        let text = format(event, detail)
        system.log("\(text, privacy: .public)")
        queue.async { write(text, sync: false, mirror: false) }
    }

    /// Waits for every queued line to be written, and forces the file to storage.
    static func flush() {
        queue.sync {
            guard let handle = openHandle() else { return }
            do { try handle.synchronize() } catch { report("synchronize", error) }
        }
    }

    /// A short id unique to one intent run, e.g. "4821-3" (process id, then a counter).
    static func newInvocation() -> String {
        let number = invocations.withLock { count -> Int in
            count += 1
            return count
        }
        return "\(pid)-\(number)"
    }

    /// When the kernel started this process (falls back to "now" if it will not say).
    private static let processStart: Date = {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var name = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        guard sysctl(&name, 4, &info, &size, nil, 0) == 0, info.kp_proc.p_starttime.tv_sec > 0 else { return Date() }
        let started = info.kp_proc.p_starttime
        return Date(timeIntervalSince1970: Double(started.tv_sec) + Double(started.tv_usec) / 1_000_000)
    }()

    /// Milliseconds since the process was started. Small on an intent's first line = the
    /// process was launched for that intent (a cold start).
    static var processAgeMs: Int { Int(Date().timeIntervalSince(processStart) * 1000) }
    static var intentsSoFar: Int { invocations.withLock { $0 } }

    static func read() -> String {
        queue.sync { (try? String(contentsOf: url, encoding: .utf8)) ?? "" }
    }

    static func clear() {
        queue.sync {
            guard let handle = openHandle() else { return }
            do {
                try handle.truncate(atOffset: 0)
            } catch {
                report("truncate", error)
            }
        }
        line("log.cleared")
    }

    private static func format(_ event: String, _ detail: String) -> String {
        let stamp = Date().formatted(.iso8601.year().month().day()
            .timeZone(separator: .omitted).time(includingFractionalSeconds: true))
        return "\(stamp) pid=\(pid) \(event)\(detail.isEmpty ? "" : " " + detail)\n"
    }

    private static func write(_ text: String, sync: Bool, mirror: Bool = true) {
        if mirror { system.log("\(text, privacy: .public)") }
        guard let handle = openHandle() else { return }
        do {
            try handle.seekToEnd()
            try handle.write(contentsOf: Data(text.utf8))
            if sync { try handle.synchronize() }
        } catch {
            report("write", error)
            // The descriptor may have gone bad; open a fresh one for the next line.
            try? handle.close()
            self.handle = nil
        }
    }

    /// Creates the file only when it does not exist. An existing file that cannot be opened is
    /// reported and left alone: it is never replaced, so earlier evidence cannot be lost here.
    private static func openHandle() -> FileHandle? {
        if let handle { return handle }
        let path = url.path
        if !FileManager.default.fileExists(atPath: path) {
            // Readable and writable while locked, once the phone has been unlocked after boot.
            let created = FileManager.default.createFile(
                atPath: path, contents: nil,
                attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
            if !created {
                report("create", CocoaError(.fileWriteUnknown))
                return nil
            }
        }
        do {
            handle = try FileHandle(forWritingTo: url)
        } catch {
            report("open", error)
        }
        return handle
    }

    private static func report(_ step: String, _ error: Error) {
        failures += 1
        let count = failures
        let text = describe(error)
        system.error("LOG FILE FAILURE step=\(step, privacy: .public) count=\(count) \(text, privacy: .public)")
    }

    /// "domain=... code=... fourcc='!int'" for audio errors, so failures are diagnosable.
    static func describe(_ error: Error) -> String {
        let ns = error as NSError
        var text = "domain=\(ns.domain) code=\(ns.code)"
        let code = UInt32(truncatingIfNeeded: ns.code)
        let bytes = [24, 16, 8, 0].map { UInt8((code >> UInt32($0)) & 0xFF) }
        if bytes.allSatisfy({ $0 >= 0x20 && $0 < 0x7F }) {
            text += " fourcc='\(String(decoding: bytes, as: UTF8.self))'"
        }
        text += " desc=\"\(ns.localizedDescription)\""
        return text
    }
}
