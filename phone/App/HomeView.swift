import ActivityKit
import AVFAudio
import SwiftUI

/// What the app opens on: the last note and Dot's answer in full, then the notes before it.
/// Everything to set up or try is behind the gear. The feature itself never shows this.
struct ContentView: View {
    @Environment(\.scenePhase) private var scenePhase
    @State private var history = DotHistory.shared
    @State private var problems = [String]()
    @State private var settings = false
    @State private var expanded: String?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 28) {
                    if !problems.isEmpty { problemRow }
                    if let last = history.notes.first {
                        DotNoteView(note: last, large: true)
                        if history.notes.count > 1 { recent }
                    } else {
                        Text("No notes yet. Press the Action Button and speak.")
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(20)
            }
            .navigationTitle("Dot")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { settings = true } label: { Image(systemName: "gearshape") }
                        .accessibilityLabel("Settings")
                }
            }
        }
        .sheet(isPresented: $settings, onDismiss: check) { DotSettingsView() }
        .onAppear(perform: check)
        .onChange(of: scenePhase) { _, _ in check() }
    }

    /// One row, only when a note could not work as things are.
    private var problemRow: some View {
        Button { settings = true } label: {
            HStack(spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill")
                Text(problems.joined(separator: " · "))
                    .multilineTextAlignment(.leading)
                Spacer(minLength: 0)
                Image(systemName: "chevron.right").font(.footnote.weight(.semibold))
            }
            .font(.subheadline.weight(.medium))
            .foregroundStyle(.primary)
            .padding(12)
            .background(Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    private var recent: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Recent")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.secondary)
                .padding(.bottom, 6)
            ForEach(history.notes.dropFirst()) { note in
                Divider()
                if expanded == note.id {
                    DotNoteView(note: note, large: false)
                        .padding(.vertical, 12)
                        .contentShape(Rectangle())
                        .onTapGesture { expanded = nil }
                } else {
                    Button { expanded = note.id } label: {
                        HStack(alignment: .firstTextBaseline, spacing: 10) {
                            if !note.failure.isEmpty {
                                Image(systemName: "exclamationmark.triangle").font(.footnote)
                            }
                            Text(note.title)
                                .lineLimit(1)
                            Spacer(minLength: 0)
                            Text(note.date, format: .relative(presentation: .named))
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 12)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private func check() { problems = DotSetup.problems() }
}

/// One note: what I said, Dot's answer, the rest of the reply, and where to go from it.
struct DotNoteView: View {
    let note: DotHistory.Note
    let large: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text(note.date, format: .dateTime.weekday(.abbreviated).hour().minute())
                    .font(.footnote)
                    .foregroundStyle(.tertiary)
                if !note.transcript.isEmpty {
                    Text("“\(note.transcript)”")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
                ForEach(Array(note.choices.enumerated()), id: \.offset) { _, choice in
                    Label(choice, systemImage: "arrow.turn.down.right")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
            if !note.failure.isEmpty {
                Label(note.failure, systemImage: "exclamationmark.triangle").font(.headline)
            } else if note.answered == nil {
                Text("No answer yet").font(.headline).foregroundStyle(.secondary)
            } else if !note.headline.isEmpty {
                Text(note.headline)
                    .font(large ? .title2.weight(.semibold) : .headline)
                    .textSelection(.enabled)
            }
            if !note.more.isEmpty {
                Text(Self.markdown(note.more))
                    .font(.body)
                    .textSelection(.enabled)
            }
            HStack(spacing: 10) {
                if let link = DotLink.safe(note.linkURL) {
                    Button {
                        DotLinks.open(link, note: note.id, from: "app")
                    } label: {
                        Label(note.linkLabel.isEmpty ? link.host ?? "Open link" : note.linkLabel, systemImage: "arrow.up.right")
                            .lineLimit(1)
                    }
                }
                if note.answered != nil {
                    Button {
                        DotLinks.openDot(noteID: note.id, from: "app", message: note.answerID.isEmpty ? nil : note.answerID)
                    } label: {
                        Label("Open Dot", systemImage: "bubble.left.and.text.bubble.right")
                    }
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .tint(.primary)
            if !note.timing.isEmpty {
                Text(note.timing).font(.caption).foregroundStyle(.tertiary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Dot's reply with its inline Markdown (bold, links, code) rendered and its line breaks kept.
    static func markdown(_ text: String) -> AttributedString {
        let options = AttributedString.MarkdownParsingOptions(
            interpretedSyntax: .inlineOnlyPreservingWhitespace, failurePolicy: .returnPartiallyParsedIfPossible)
        return (try? AttributedString(markdown: text, options: options)) ?? AttributedString(text)
    }
}

extension DotHistory.Note {
    /// The one line a collapsed row shows.
    var title: String {
        if !failure.isEmpty { return failure }
        if !headline.isEmpty { return headline }
        return transcript.isEmpty ? "No answer yet" : transcript
    }
}

/// What must be in place for a note to reach Dot.
@MainActor
enum DotSetup {
    static func problems() -> [String] {
        var found = [String]()
        if !ActivityAuthorizationInfo().areActivitiesEnabled { found.append("Live Activities are off") }
        if AVAudioApplication.shared.recordPermission != .granted { found.append("Microphone not allowed") }
        if DotSettings.realDot {
            if !DotAuth.signedIn { found.append("Not signed in to ChatGPT") }
            if !OpenAITranscriber.hasKey { found.append("No OpenAI key") }
        }
        return found
    }
}
