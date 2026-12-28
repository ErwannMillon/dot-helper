import ActivityKit
import AVFAudio
import SwiftUI
import UIKit

/// Behind the gear on the home screen: one-time setup, the settings to try, and the log.
struct DotSettingsView: View {
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dismiss) private var dismiss
    @AppStorage(DotSettings.Key.screenshotMode) private var screenshotMode = DotSettings.ScreenshotMode.every.rawValue
    @AppStorage(DotSettings.Key.tiltFlatScreenshot) private var tiltFlatScreenshot = false
    @AppStorage(DotSettings.Key.liveTranscription) private var liveTranscription = false
    @AppStorage(DotSettings.Key.terms) private var terms = ""
    @AppStorage(DotSettings.Key.afterStop) private var afterStop = DotSettings.AfterStop.quick.rawValue
    @AppStorage(DotSettings.Key.wakeChain) private var wakeChain = false
    @AppStorage(DotSettings.Key.alertOnAnswer) private var alertOnAnswer = true
    @AppStorage(DotSettings.Key.debugCard) private var debugCard = false
    @AppStorage(DotSettings.Key.islandOpensDot) private var islandOpensDot = true
    @AppStorage(DotSettings.Key.plainCompact) private var plainCompact = false
    @AppStorage(DotSettings.Key.clearDoneAfter) private var clearDoneAfter = 120
    @AppStorage(DotSettings.Key.realDot) private var realDot = true
    @AppStorage(DotSettings.Key.answerDelay) private var answerDelay = 90.0
    @AppStorage(DotSettings.Key.heartbeatSeconds) private var heartbeatSeconds = 30
    @AppStorage(DotSettings.Key.optionCount) private var optionCount = 2
    @AppStorage(DotSettings.Key.longHeadline) private var longHeadline = false
    @AppStorage(DotSettings.Key.exitAfterAnswer) private var exitAfterAnswer = false
    @AppStorage(DotSettings.Key.defaultToSpeaker) private var defaultToSpeaker = true
    @AppStorage(DotSettings.Key.startHaptic) private var startHaptic = true
    @AppStorage(DotSettings.Key.actionButtonStop) private var actionButtonStop = false
    @AppStorage(DotSettings.Key.volumeStop) private var volumeStop = false

    @State private var signedIn = DotAuth.signedIn
    @State private var hasKey = OpenAITranscriber.hasKey
    @State private var micStatus = ""
    @State private var activitiesOn = true
    @State private var locationStatus = ""
    @State private var notificationStatus = ""
    @State private var log = ""
    @State private var testMessage = ""
    @State private var experiments = false

    var body: some View {
        NavigationStack {
            Form {
                status
                note
                waiting
                Section {
                    Toggle("Expand the island when Dot answers", isOn: $alertOnAnswer)
                    Toggle("Tapping the island opens Dot", isOn: $islandOpensDot)
                    Picker("Clear finished answers after", selection: $clearDoneAfter) {
                        Text("Off").tag(0)
                        Text("30 s").tag(30)
                        Text("2 min").tag(120)
                    }
                    Toggle("Debug line on the card", isOn: $debugCard)
                } header: {
                    Text("Card")
                } footer: {
                    Text("Once Dot has answered, a tap on the small island goes straight to your Dot in the ChatGPT app to follow up. Off: it opens Dot Phone. Clearing only removes a plain finished answer (never a question, choices or a failure), and only while the app is still running. The debug line shows how the app is staying awake and a counter of card updates.")
                }
                DotAccountSection { refresh() }
                Section("Experiments") {
                    DisclosureGroup("Fake answers and old tests", isExpanded: $experiments) { experimentRows }
                }
                logSection
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
        .onAppear { refresh() }
        .onChange(of: scenePhase) { _, _ in refresh() }
        .onChange(of: settingsFingerprint) { _, _ in DotLog.line("settings.changed", DotSettings.summary) }
    }

    // MARK: 1. Status

    private var status: some View {
        Section {
            row("ChatGPT sign-in", signedIn ? "Signed in" : "Signed out", ok: signedIn)
            row("OpenAI key", hasKey ? "Stored" : "Missing", ok: hasKey)
            row("Microphone", micStatus, ok: micStatus == "Allowed")
            if micStatus != "Allowed" {
                Button("Allow the microphone") {
                    Task {
                        let granted = await AVAudioApplication.requestRecordPermission()
                        DotLog.line("setup.micPermission", "granted=\(granted)")
                        refresh()
                    }
                }
            }
            row("Live Activities", activitiesOn ? "On" : "Off", ok: activitiesOn)
            LabeledContent("Notifications", value: notificationStatus)
            LabeledContent("Notes go to", value: sendsTo)
            if !DotHistory.shared.notes.isEmpty {
                Button("Clear the note history", role: .destructive) { DotHistory.shared.clear() }
            }
        } header: {
            Text("Status")
        } footer: {
            if !activitiesOn {
                Text("Turn Live Activities on in Settings → Apps → Dot Phone. Without them no note can start.")
            }
        }
    }

    private var sendsTo: String {
        if !realDot { return "Fake Dot (switched off)" }
        if let why = DotReal.unavailable { return "Fake Dot (\(why))" }
        return "Your Dot"
    }

    private func row(_ title: String, _ value: String, ok: Bool) -> some View {
        LabeledContent(title) {
            if ok {
                Text(value).foregroundStyle(.secondary)
            } else {
                Label(value, systemImage: "exclamationmark.triangle").foregroundStyle(.primary)
            }
        }
    }

    // MARK: 2. Note

    private var note: some View {
        Section {
            Picker("Screenshot", selection: $screenshotMode) {
                ForEach(DotSettings.ScreenshotMode.allCases) { Text($0.label).tag($0.rawValue) }
            }
            Text((DotSettings.ScreenshotMode(rawValue: screenshotMode) ?? .every).plain)
                .font(.footnote).foregroundStyle(.secondary)
            if screenshotMode == DotSettings.ScreenshotMode.tilt.rawValue {
                Picker("Phone held flat means", selection: $tiltFlatScreenshot) {
                    Text("Voice only").tag(false)
                    Text("With screenshot").tag(true)
                }
                Text(tiltFlatScreenshot
                     ? "Flat (like a walkie-talkie): with a screenshot. Upright (reading the screen): voice only."
                     : "Flat (like a walkie-talkie): voice only. Upright (reading the screen): with a screenshot.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Toggle("Live transcription", isOn: $liveTranscription)
            Text("Sends the audio for transcription while you speak, so the text is ready sooner after the stop press. Falls back to the normal upload when unsure.")
                .font(.footnote).foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 4) {
                Text("Names and terms")
                TextEditor(text: $terms)
                    .font(.footnote)
                    .frame(minHeight: 70)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Text("Names, apps and words the transcription should spell right. One per line, or separated by commas. \(DotSettings.keywords.count) in use.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        } header: {
            Text("Note")
        } footer: {
            Text("Action Button: the control “Dot Note” (Settings → Action Button → Controls), or the Shortcut “Dot Note + Screenshot”. Only the Shortcut can take a screenshot at the start. Double Back Tap (Settings → Accessibility → Touch → Back Tap): the Shortcut “Dot Screenshot”. Changing the Screenshot setting here needs no change in Shortcuts.")
        }
    }

    // MARK: 3. Waiting for Dot

    private var waiting: some View {
        Section {
            Picker("While waiting", selection: $afterStop) {
                ForEach(DotSettings.AfterStop.allCases) { mode in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(mode.short)
                        Text(mode.plain).font(.footnote).foregroundStyle(.secondary)
                    }
                    .tag(mode.rawValue)
                }
            }
            .pickerStyle(.inline)
            .labelsHidden()
            Toggle("Wake again every 25 s for the first 5 minutes (f only)", isOn: $wakeChain)
        } header: {
            Text("Waiting for Dot")
        } footer: {
            Text("How the app stays awake after the stop press until Dot answers. The permissions for d and f are under Experiments.")
        }
    }

    // MARK: 6. Experiments

    @ViewBuilder private var experimentRows: some View {
        Toggle("Send notes to the real Dot", isOn: $realDot)
        Text("Off: every note gets a fake answer after the delay below, and nothing is sent.")
            .font(.footnote).foregroundStyle(.secondary)
        Stepper("Fake answer delay (b to f): \(Int(answerDelay)) s", value: $answerDelay, in: 10...600, step: 10)
        Picker("Fake choices", selection: $optionCount) {
            ForEach(2...5, id: \.self) { Text("\($0)").tag($0) }
        }
        Toggle("Long fake headline", isOn: $longHeadline)
        Picker("Fake card update", selection: $heartbeatSeconds) {
            Text("5 s").tag(5)
            Text("30 s").tag(30)
            Text("Answer only").tag(0)
        }
        Toggle("Compact recording without timer", isOn: $plainCompact)
        Text("The small island shows only the microphone while recording, no running clock. For comparing how the island behaves at the start of a note.")
            .font(.footnote).foregroundStyle(.secondary)
        Toggle("Quit the app after each answer", isOn: $exitAfterAnswer)
        Toggle("Light haptic when the microphone starts", isOn: $startHaptic)
        Toggle("Keep other apps’ sound on the loudspeaker", isOn: $defaultToSpeaker)
        Toggle("Ask iOS to send the next Action Button press to Stop", isOn: $actionButtonStop)
        Toggle("Two quick volume presses stop the note", isOn: $volumeStop)
        LabeledContent("Location (d)", value: locationStatus)
        Button("Ask for location permission (d)") {
            DotKeepAlive.shared.requestAlwaysAuthorization()
            refresh()
        }
        Button("Ask for notification permission (f)") {
            Task {
                await DotWake.requestPermission()
                refresh()
            }
        }
        Text("For f: in Settings → Apps → Dot Phone → Notifications leave only Notification Center on, sounds off.")
            .font(.footnote).foregroundStyle(.secondary)
        Button("Start or stop a note from here") {
            Task {
                let invocation = DotLog.newInvocation()
                DotLog.line("baseline.toggle", "inv=\(invocation) (pressed inside the app)")
                let outcome = await DotRecorder.shared.toggle(invocation: invocation, enterMs: DotLog.nowMs(), source: "app")
                DotLog.flush()
                testMessage = outcome.text
                refresh()
            }
        }
        if !testMessage.isEmpty { Text(testMessage).font(.footnote) }
    }

    // MARK: 7. Log

    private var logSection: some View {
        Section {
            HStack {
                Button("Refresh") { refresh() }
                Spacer()
                Button("Copy log") { UIPasteboard.general.string = DotLog.read() }
                Spacer()
                ShareLink("Share", item: DotLog.url)
                Spacer()
                Button("Clear", role: .destructive) {
                    DotLog.clear()
                    refresh()
                }
            }
            .buttonStyle(.borderless)
            ScrollView(.horizontal) {
                Text(log.isEmpty ? "(empty)" : log)
                    .font(.system(size: 10, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        } header: {
            Text("Log")
        } footer: {
            Text("The last 30 lines. Copy and Share give the whole log.")
        }
    }

    private var settingsFingerprint: String {
        "\(afterStop)|\(answerDelay)|\(heartbeatSeconds)|\(alertOnAnswer)|\(optionCount)|\(longHeadline)|"
            + "\(exitAfterAnswer)|\(defaultToSpeaker)|\(startHaptic)|\(actionButtonStop)|\(volumeStop)|\(wakeChain)|"
            + "\(screenshotMode)|\(tiltFlatScreenshot)|\(liveTranscription)|\(realDot)|\(debugCard)|\(islandOpensDot)|\(plainCompact)|\(clearDoneAfter)|\(DotSettings.keywords.count)"
    }

    private func refresh() {
        signedIn = DotAuth.signedIn
        hasKey = OpenAITranscriber.hasKey
        micStatus = switch AVAudioApplication.shared.recordPermission {
        case .granted: "Allowed"
        case .denied: "Denied"
        case .undetermined: "Not asked yet"
        @unknown default: "Unknown"
        }
        activitiesOn = ActivityAuthorizationInfo().areActivitiesEnabled
        locationStatus = DotKeepAlive.shared.authorizationText
        Task { notificationStatus = await DotWake.settingsText() }
        log = DotLog.read().split(separator: "\n", omittingEmptySubsequences: true).suffix(30).joined(separator: "\n")
    }
}
