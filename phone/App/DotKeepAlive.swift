import AVFAudio
import CoreLocation
import Foundation

/// Experiment modes d and e: two ways to keep the process running after the microphone has
/// been released, neither of which shows the orange microphone dot. Both are started on the
/// stop press, while the intent is still running, and stopped when the fake answer has been
/// sent, when the note is cancelled, or by the recorder's hard cap.
///
/// Whether iOS lets either one start from the background, and whether Live Activity updates
/// keep landing under it, is exactly what these modes are here to find out. Nothing is assumed.
@MainActor
final class DotKeepAlive: NSObject {
    static let shared = DotKeepAlive()

    private(set) var active: DotSettings.AfterStop?
    private var manager: CLLocationManager?
    private var player: AVAudioPlayer?
    private var fixes = 0
    private var startedMs = 0.0

    /// One phrase for the wait ticks.
    var status: String {
        switch active {
        case .location: "keepAlive=location fixes=\(fixes)"
        case .silentPlayback: "keepAlive=silentPlayback playing=\(player?.isPlaying ?? false)"
        default: "keepAlive=none"
        }
    }

    // MARK: Location permission (one-time setup, from inside the app)

    private func locationManager() -> CLLocationManager {
        if let manager { return manager }
        let created = CLLocationManager()
        created.delegate = self
        manager = created
        return created
    }

    var authorizationText: String { Self.text(locationManager().authorizationStatus) }

    /// iOS offers "While Using" first and "Always" on a later request, so the setup button may
    /// need a second tap (or Settings → Apps → Dot Phone → Location → Always).
    func requestAlwaysAuthorization() {
        let manager = locationManager()
        DotLog.line("setup.location.request", "current=\"\(Self.text(manager.authorizationStatus))\"")
        manager.requestAlwaysAuthorization()
    }

    private static func text(_ status: CLAuthorizationStatus) -> String {
        switch status {
        case .notDetermined: "not asked yet"
        case .restricted: "restricted"
        case .denied: "denied"
        case .authorizedAlways: "always"
        case .authorizedWhenInUse: "while using (mode d needs Always)"
        @unknown default: "unknown"
        }
    }

    // MARK: Start and stop

    /// Returns false when the switch visibly failed. True only means the calls were accepted.
    @discardableResult
    func start(_ mode: DotSettings.AfterStop, noteID: String) -> Bool {
        stop(why: "restart")
        startedMs = DotLog.nowMs()
        switch mode {
        case .location: return startLocation(noteID: noteID)
        case .silentPlayback: return startSilentPlayback(noteID: noteID)
        case .quick, .backgroundTask, .keepSession, .notificationWake: return true
        }
    }

    func stop(why: String) {
        guard let mode = active else { return }
        active = nil
        let heldSeconds = String(format: "%.1f", (DotLog.nowMs() - startedMs) / 1000)
        switch mode {
        case .location:
            manager?.stopUpdatingLocation()
            manager?.allowsBackgroundLocationUpdates = false
            DotLog.line("keepalive.location.stopped", "why=\(why) heldSeconds=\(heldSeconds) fixes=\(fixes)")
        case .silentPlayback:
            player?.stop()
            player = nil
            do {
                try AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
                DotLog.line("keepalive.silent.stopped", "why=\(why) heldSeconds=\(heldSeconds) setInactive=ok")
            } catch {
                DotLog.line("keepalive.silent.stopped", "why=\(why) heldSeconds=\(heldSeconds) "
                    + "setInactive=FAILED \(DotLog.describe(error))")
            }
        case .quick, .backgroundTask, .keepSession, .notificationWake:
            break
        }
    }

    // MARK: d) coarse background location

    private func startLocation(noteID: String) -> Bool {
        let manager = locationManager()
        let status = manager.authorizationStatus
        let allowed = status == .authorizedAlways || status == .authorizedWhenInUse
        fixes = 0
        // Needs "location" in UIBackgroundModes, which project.yml declares.
        manager.desiredAccuracy = kCLLocationAccuracyThreeKilometers
        manager.distanceFilter = kCLDistanceFilterNone
        manager.pausesLocationUpdatesAutomatically = false
        manager.allowsBackgroundLocationUpdates = true
        manager.showsBackgroundLocationIndicator = false
        manager.startUpdatingLocation()
        active = .location
        DotLog.milestone("keepalive.location.start", "note=\(noteID) authorization=\"\(Self.text(status))\" "
            + "request=\(allowed ? "accepted" : "NOT_AUTHORIZED") accuracy=3km indicator=off "
            + "\(DotRecorder.appContext()) (only keepalive.location.fix lines prove it is running)")
        return allowed
    }

    // MARK: e) silent playback

    private func startSilentPlayback(noteID: String) -> Bool {
        let session = AVAudioSession.sharedInstance()
        var failedStep: String?
        func attempt(_ name: String, _ body: () throws -> Void) {
            guard failedStep == nil else { return }
            do {
                try body()
                DotLog.line("keepalive.silent.\(name)", "ok \(DotRecorder.appContext())")
            } catch {
                failedStep = name
                DotLog.line("keepalive.silent.\(name)", "FAILED \(DotRecorder.appContext()) \(DotLog.describe(error))")
            }
        }
        // Mixable playback and no Now Playing info: no Lock Screen player, nothing gets paused.
        attempt("setCategory") { try session.setCategory(.playback, mode: .default, options: [.mixWithOthers]) }
        attempt("setActive") { try session.setActive(true) }
        attempt("player") {
            guard let url = Bundle.main.url(forResource: "dot-silent", withExtension: "caf") else {
                throw CocoaError(.fileNoSuchFile)
            }
            let player = try AVAudioPlayer(contentsOf: url)
            player.numberOfLoops = -1
            player.volume = 0
            player.prepareToPlay()
            self.player = player
        }
        var playing = false
        if failedStep == nil, let player {
            playing = player.play()
            if !playing { failedStep = "play" }
        }
        active = .silentPlayback
        DotLog.milestone("keepalive.silent.start", "note=\(noteID) playing=\(playing) "
            + "failedStep=\(failedStep ?? "none") \(DotRecorder.appContext())")
        if failedStep != nil { stop(why: "startFailed") }
        return failedStep == nil
    }
}

extension DotKeepAlive: CLLocationManagerDelegate {
    // Coordinates are never logged: only how many fixes arrived, how coarse and how old.
    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        let count = locations.count
        let accuracy = locations.last.map { Int($0.horizontalAccuracy) } ?? -1
        let age = locations.last.map { Int(-$0.timestamp.timeIntervalSinceNow) } ?? -1
        Task { @MainActor in
            self.fixes += count
            DotLog.line("keepalive.location.fix", "count=\(count) total=\(self.fixes) accuracyMetres=\(accuracy) "
                + "ageSeconds=\(age) \(DotRecorder.appContext())")
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        DotLog.line("keepalive.location.error", DotLog.describe(error))
    }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let status = manager.authorizationStatus
        DotLog.line("location.authorization", "status=\(status.rawValue) (0 not asked, 2 denied, 3 always, 4 while using)")
    }

    nonisolated func locationManagerDidPauseLocationUpdates(_ manager: CLLocationManager) {
        DotLog.line("keepalive.location.paused", "the system paused location updates")
    }
}
