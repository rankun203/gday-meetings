import Foundation
import Testing

@testable import GdayMeetings

/// The exhaustive scans the projection used before it had an index.
private struct ExhaustiveTurns: DiarizedTurnLookup {
    let turns: [AcousticSpeakerTurn]

    func overlapping(track: String, start: Double, end: Double) -> [Int] {
        turns.indices.filter { turns[$0].trackID == track && turns[$0].start < end && turns[$0].end > start }
    }
    func countEnding(track: String, atOrBefore time: Double) -> Int {
        turns.filter { $0.trackID == track && $0.end <= time }.count
    }
    func latestEnding(track: String, atOrBefore time: Double) -> Int? {
        turns.indices.filter { turns[$0].trackID == track && turns[$0].end <= time }
            .max { turns[$0].end < turns[$1].end }
    }
    func earliestStarting(track: String, atOrAfter time: Double) -> Int? {
        turns.indices.filter { turns[$0].trackID == track && turns[$0].start >= time }
            .min { turns[$0].start < turns[$1].start }
    }
    func hasBoundary(track: String, from lower: Double, through upper: Double) -> Bool {
        turns.contains { turn in
            turn.trackID == track
                && ((turn.start >= lower && turn.start <= upper) || (turn.end >= lower && turn.end <= upper))
        }
    }
}

/// Deterministic generator so a failing seed reproduces exactly.
private struct SplitMix64: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var value = state
        value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
        value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
        return value ^ (value >> 31)
    }
}

struct DiarizedProjectionEquivalenceTests {
    private let words = ["alpha", "beta", "gamma", "delta", "word", "test", "note", "item", "plan", "call"]

    /// Times on a coarse grid create ties, touching boundaries, and zero gaps.
    private func time(_ generator: inout SplitMix64, upTo limit: Double) -> Double {
        Double(Int.random(in: 0...Int(limit * 20), using: &generator)) / 20
    }

    private func result(_ generator: inout SplitMix64, duration: Double, turns: Int) -> LocalDiarizationResult {
        var ranges: [LocalSpeakerRange] = []
        for _ in 0..<turns {
            let start = time(&generator, upTo: duration)
            let length = Double(Int.random(in: 0...80, using: &generator)) / 20
            ranges.append(
                .init(
                    track: Bool.random(using: &generator) ? "track0" : "track1",
                    label: ["A", "B", "C"].randomElement(using: &generator)!, start: start, end: start + length,
                    associationUncertain: Int.random(in: 0..<6, using: &generator) == 0 ? true : nil))
        }
        var speakers: [MeetingSpeaker] = []
        for track in ["track0", "track1"] {
            for label in ["A", "B", "C"] {
                speakers.append(MeetingSpeaker(label: label, track: track, providerName: "Synthetic"))
            }
        }
        return LocalDiarizationResult(
            modelRevision: "synthetic", ranges: ranges, speakers: speakers,
            trackSources: ["track0": "system", "track1": "microphone"])
    }

    private func meeting(_ generator: inout SplitMix64, duration: Double, rows: Int) -> Meeting {
        var meeting = Meeting()
        var cursor = 0.0
        for _ in 0..<rows {
            let count = Int.random(in: 1...12, using: &generator)
            var timed: [LiveTranscriptWord] = []
            var text = ""
            var start = cursor
            for index in 0..<count {
                let word = words.randomElement(using: &generator)!
                text += (index == 0 ? "" : (Bool.random(using: &generator) ? " " : ", ")) + word
                let length = Double(Int.random(in: 1...30, using: &generator)) / 20
                timed.append(.init(text: word, start: start, end: start + length))
                start += length + Double(Int.random(in: 0...6, using: &generator)) / 20
            }
            if Bool.random(using: &generator) { text += "." }
            var row = TranscriptSegment(
                start: timed.first!.start, end: timed.last!.end, text: text,
                source: Bool.random(using: &generator) ? .system : .microphone)
            switch Int.random(in: 0..<10, using: &generator) {
            case 0:
                break  // Untimed rows take the whole-passage path.
            case 1:
                row.timing = .fromWords(text: text, words: timed, granularity: .run)
            default:
                row.timing = .fromWords(text: text, words: timed, granularity: .word)
            }
            meeting.transcript.append(row)
            cursor = Bool.random(using: &generator) ? start : max(0, start - 2)
            if cursor > duration { cursor = time(&generator, upTo: duration) }
        }
        return meeting
    }

    @Test func indexedLookupsMatchExhaustiveScans() {
        var generator = SplitMix64(state: 7)
        for _ in 0..<40 {
            let analysis = result(&generator, duration: 60, turns: Int.random(in: 0...60, using: &generator))
            let turns = analysis.acousticAnalysis.turns.sorted {
                ($0.trackID, $0.start, $0.end, $0.speakerID) < ($1.trackID, $1.start, $1.end, $1.speakerID)
            }
            let indexed = DiarizedTurnIndex(turns)
            let exhaustive = ExhaustiveTurns(turns: turns)
            let ranges = DiarizationRangeIndex(analysis.ranges)
            for _ in 0..<200 {
                let track = ["track0", "track1", "track2"].randomElement(using: &generator)!
                let a = time(&generator, upTo: 64)
                let b = time(&generator, upTo: 64)
                let (start, end) = (min(a, b), max(a, b))
                #expect(
                    indexed.overlapping(track: track, start: start, end: end)
                        == exhaustive.overlapping(track: track, start: start, end: end))
                #expect(
                    indexed.countEnding(track: track, atOrBefore: a)
                        == exhaustive.countEnding(track: track, atOrBefore: a))
                #expect(
                    indexed.latestEnding(track: track, atOrBefore: a)
                        == exhaustive.latestEnding(track: track, atOrBefore: a))
                #expect(
                    indexed.earliestStarting(track: track, atOrAfter: a)
                        == exhaustive.earliestStarting(track: track, atOrAfter: a))
                #expect(
                    indexed.hasBoundary(track: track, from: a, through: b)
                        == exhaustive.hasBoundary(track: track, from: a, through: b))
                #expect(
                    ranges.overlapping(track: track, start: start, end: end)
                        == analysis.ranges.indices.filter {
                            analysis.ranges[$0].track == track && analysis.ranges[$0].start < end
                                && start < analysis.ranges[$0].end
                        })
            }
        }
    }

    @Test func randomizedProjectionsMatchExhaustiveAlgorithm() {
        var generator = SplitMix64(state: 2026)
        for _ in 0..<60 {
            let duration = 90.0
            let analysis = result(&generator, duration: duration, turns: Int.random(in: 0...80, using: &generator))
            let input = meeting(&generator, duration: duration, rows: Int.random(in: 1...40, using: &generator))
            let fileCount = Bool.random(using: &generator) ? 1 : 2
            let indexed = DiarizedTranscriptProjection.applying(analysis, to: input, fileCount: fileCount)
            let exhaustive = DiarizedTranscriptProjection.applying(
                analysis, to: input, fileCount: fileCount, lookup: ExhaustiveTurns.init)
            #expect(indexed == exhaustive)
            // A second projection reuses source anchors and must agree as well.
            #expect(
                DiarizedTranscriptProjection.applying(analysis, to: indexed, fileCount: fileCount)
                    == DiarizedTranscriptProjection.applying(
                        analysis, to: exhaustive, fileCount: fileCount, lookup: ExhaustiveTurns.init))
        }
    }

    /// The whole-passage policy as it was written before range indexing.
    private func legacyWholePassage(
        _ row: TranscriptSegment, result: LocalDiarizationResult, track: String
    ) -> (speakerID: UUID?, uncertain: Bool?)? {
        guard row.end > row.start else { return nil }
        var overlaps: [String: Double] = [:]
        for interval in result.ranges where interval.track == track {
            overlaps[interval.label, default: 0] += max(0, min(row.end, interval.end) - max(row.start, interval.start))
        }
        let ranked = overlaps.sorted { $0.value > $1.value }
        guard let best = ranked.first, best.value / (row.end - row.start) >= 0.6,
            ranked.dropFirst().allSatisfy({ $0.value < best.value * 0.25 }),
            let speaker = result.speakers.first(where: { $0.track == track && $0.label == best.key })
        else { return nil }
        let uncertain =
            result.ranges.contains {
                $0.track == track && $0.label == best.key && $0.associationUncertain == true
                    && $0.start < row.end && row.start < $0.end
            } ? true : nil
        return (speaker.id, uncertain)
    }

    @Test func wholePassageAssignmentMatchesLegacyScan() {
        var generator = SplitMix64(state: 41)
        for _ in 0..<40 {
            let analysis = result(&generator, duration: 60, turns: Int.random(in: 0...40, using: &generator))
            let index = DiarizationRangeIndex(analysis.ranges)
            for _ in 0..<100 {
                let a = time(&generator, upTo: 62)
                let b = time(&generator, upTo: 62)
                let row = TranscriptSegment(start: min(a, b), end: max(a, b), text: "Untimed", source: .system)
                let assigned = LocalDiarizationAssignment.assigningWholePassage(
                    row, oldSpeaker: nil, result: analysis, fileCount: 1, ranges: index)
                if let legacy = legacyWholePassage(row, result: analysis, track: "track0") {
                    #expect(assigned.speakerID == legacy.speakerID)
                    #expect(assigned.associationUncertain == legacy.uncertain)
                }
                else {
                    #expect(assigned == row)
                }
            }
        }
    }

    /// Large-transcript comparison: one hour, about 9,000 words and 1,200 turns.
    @Test func largeTranscriptProjectionWork() {
        var generator = SplitMix64(state: 99)
        let duration = 3_600.0
        let analysis = result(&generator, duration: duration, turns: 1_200)
        var input = Meeting()
        var cursor = 0.0
        while cursor < duration {
            var timed: [LiveTranscriptWord] = []
            var text = ""
            for index in 0..<12 {
                let word = words[index % words.count]
                text += (index == 0 ? "" : " ") + word
                timed.append(.init(text: word, start: cursor, end: cursor + 0.3))
                cursor += 0.4
            }
            input.transcript.append(
                TranscriptSegment(
                    start: timed.first!.start, end: timed.last!.end, text: text, source: .system,
                    timing: .fromWords(text: text, words: timed, granularity: .word)))
        }
        let clock = ContinuousClock()
        var indexed = Meeting()
        let indexedTime = clock.measure {
            indexed = DiarizedTranscriptProjection.applying(analysis, to: input, fileCount: 1)
        }
        var exhaustive = Meeting()
        let exhaustiveTime = clock.measure {
            exhaustive = DiarizedTranscriptProjection.applying(
                analysis, to: input, fileCount: 1, lookup: ExhaustiveTurns.init)
        }
        #expect(indexed == exhaustive)
        let spans = input.transcript.reduce(0) { $0 + ($1.timing?.spans.count ?? 0) }
        print(
            "DIARIZED_PROJECTION_WORK spans=\(spans) turns=\(analysis.ranges.count) "
                + "exhaustiveOverlapPredicates=\(spans * analysis.ranges.count) "
                + "indexedSeconds=\(indexedTime) exhaustiveSeconds=\(exhaustiveTime)")
    }
}
