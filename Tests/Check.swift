import Foundation
@main struct Check {
    static func main() async {
        signal(SIGPIPE, SIG_IGN)
        do {
            let (room, messages) = try await DotService().history()
            guard !room.dot.isEmpty else { throw DotError.account }
            print("Private primary Dot verified. History readable. Participant messages present:", !messages.isEmpty)
        } catch { print(error.localizedDescription); exit(1) }
    }
}
