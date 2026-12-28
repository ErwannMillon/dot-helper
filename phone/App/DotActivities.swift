import ActivityKit
import Foundation

/// All contact with ActivityKit's `Activity` objects. `Activity` is not Sendable, so no handle
/// ever crosses an isolation boundary: callers pass an activity id and Sendable content, and each
/// helper looks the handle up again on its own (non-main) executor. A missing target is reported.
enum DotActivities {
    typealias State = DotNoteAttributes.ContentState

    /// What the system holds for one of our cards, copied into plain values.
    struct Card: Sendable {
        let id: String
        let noteID: String
        let activityState: ActivityState
        let state: State
        let staleDate: Date?
    }

    struct UpdateResult: Sendable {
        /// nil when no activity with that id exists any more.
        let card: Card?
    }

    private static func find(_ id: String) -> Activity<DotNoteAttributes>? {
        Activity<DotNoteAttributes>.activities.first { $0.id == id }
    }

    private static func card(_ activity: Activity<DotNoteAttributes>) -> Card {
        Card(id: activity.id, noteID: noteID(activity), activityState: activity.activityState,
             state: activity.content.state, staleDate: activity.content.staleDate)
    }

    /// The note a card shows now: a card can be taken over by a later note (see ContentState).
    private static func noteID(_ activity: Activity<DotNoteAttributes>) -> String {
        let current = activity.content.state.noteID
        return current.isEmpty ? activity.attributes.noteID : current
    }

    /// High, so our card keeps its place in the island when another app's activity is there.
    static let relevance = 100.0

    static func cards() -> [Card] {
        Activity<DotNoteAttributes>.activities.map(card)
    }

    /// `update` returns nothing and never throws, so this can only report that the call returned
    /// and what the local handle holds afterwards. It is not proof the card changed on screen.
    @concurrent
    static func update(id: String, content: ActivityContent<State>, alert: AlertConfiguration?,
                       timestamp: Date) async -> UpdateResult {
        guard let activity = find(id) else { return UpdateResult(card: nil) }
        await activity.update(content, alertConfiguration: alert, timestamp: timestamp)
        return UpdateResult(card: card(activity))
    }

    /// Returns false when there was nothing to end.
    @concurrent
    static func end(id: String) async -> Bool {
        guard let activity = find(id) else { return false }
        await activity.end(nil, dismissalPolicy: .immediate)
        return true
    }

    /// Reports every lifecycle change of one activity to the recorder until it is gone.
    @concurrent
    static func watchStates(id: String) async {
        guard let activity = find(id) else {
            DotLog.line("activity.watch.missing", "kind=state activity=\(id)")
            return
        }
        let noteID = noteID(activity)
        for await state in activity.activityStateUpdates {
            await DotRecorder.shared.activityStateChanged(id: id, noteID: noteID, state: state)
        }
    }

    /// Logs the content the system reports back for one activity. This is the closest thing to
    /// an acknowledgement ActivityKit offers; compare `seq` with the `activity.update.try` lines.
    @concurrent
    static func watchContent(id: String) async {
        guard let activity = find(id) else {
            DotLog.line("activity.watch.missing", "kind=content activity=\(id)")
            return
        }
        for await content in activity.contentUpdates {
            let noteID = content.state.noteID.isEmpty ? activity.attributes.noteID : content.state.noteID
            DotLog.line("activity.content.observed", "activity=\(id) note=\(noteID) seq=\(content.state.seq) "
                + "phase=\(content.state.phase.rawValue) beat=\(content.state.beat) "
                + "stale=\(staleText(content.staleDate)) activityState=\(activity.activityState)")
        }
    }

    static func staleText(_ date: Date?) -> String {
        guard let date else { return "none" }
        return date.formatted(.iso8601.time(includingFractionalSeconds: false).timeZone(separator: .omitted))
    }
}
