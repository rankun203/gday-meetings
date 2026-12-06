import os

/// Fixed phase names for opening a meeting. Intervals carry no meeting content or identifiers,
/// so Instruments Points of Interest show where selection latency goes.
enum MeetingLoadSignposts {
    static let signposter = OSSignposter(subsystem: "com.gdaymeetings.macos", category: .pointsOfInterest)

    @MainActor static func measure<T>(_ name: StaticString, _ body: () async throws -> T) async rethrows -> T {
        let state = signposter.beginInterval(name)
        defer { signposter.endInterval(name, state) }
        return try await body()
    }
}
