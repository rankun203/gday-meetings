import Foundation

/// The editable transcript and the streaming recording share one segment file.
enum TranscriptStorage {
    static let filename = MeetingFile.transcript.relativePath
    private static let lock = NSRecursiveLock()

    static func coordinated<T>(at directory: URL, _ operation: () throws -> T) throws -> T {
        lock.lock()
        defer { lock.unlock() }
        try LibraryFileTransaction.recover(root: directory)
        return try operation()
    }

    static func read(at directory: URL) throws -> [TranscriptSegment] {
        // The lock covers only the consistent byte snapshot. Decoding runs outside it, so one
        // large transcript does not hold back every other transcript read and write.
        let snapshot = try coordinated(at: directory) { () -> (Data, LiveTranscriptProjection.TranscriptCommit?)? in
            let url = MeetingPaths(directory).transcript
            guard FileManager.default.fileExists(atPath: url.path) else {
                guard !FileManager.default.fileExists(atPath: MeetingPaths(directory).transcriptCheckpoint.path) else {
                    throw MeetingError.message("The saved transcript is missing. Its checkpoint was kept.")
                }
                return nil
            }
            if let checkpoint = try LiveTranscriptProjection.transcriptCommit(at: directory), !checkpoint.finished {
                return (try readBytes(url, limit: checkpoint.bytes), checkpoint)
            }
            return (try readBytes(url, limit: nil), nil)
        }
        guard let (data, checkpoint) = snapshot else { return [] }
        guard let checkpoint else { return try decodeRows(data, bounded: false, count: nil) }
        return try decodeRows(data, bounded: true, count: checkpoint.rows) + checkpoint.segments
    }

    static func readRows(_ url: URL, bytes: UInt64? = nil, count: Int? = nil) throws -> [TranscriptSegment] {
        try decodeRows(readBytes(url, limit: bytes), bounded: bytes != nil, count: count)
    }

    /// `limit` is the committed length of an interrupted recording; the file must hold at least that much.
    private static func readBytes(_ url: URL, limit: UInt64?) throws -> Data {
        guard let limit else { return try Data(contentsOf: url) }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: Int(limit)) ?? Data()
        guard data.count == Int(limit) else {
            throw MeetingError.message("The transcript contains an incomplete segment.")
        }
        return data
    }

    /// Rows are independent JSON lines, and decoding them dominates opening a meeting, so
    /// large transcripts decode in parallel. A bounded read must end on a row boundary.
    static func decodeRows(_ data: Data, bounded: Bool, count: Int?) throws -> [TranscriptSegment] {
        // memchr finds row boundaries without per-byte Data indexing, which dominated debug builds.
        var lines: [Range<Int>] = []
        let lineEnd = data.withUnsafeBytes { buffer -> Int in
            guard let base = buffer.baseAddress else { return 0 }
            var start = 0
            while start < buffer.count, let newline = memchr(base + start, 10, buffer.count - start) {
                let end = base.distance(to: UnsafeRawPointer(newline))
                lines.append(data.startIndex + start..<data.startIndex + end)
                start = end + 1
            }
            return start
        }
        if lineEnd < data.count {
            guard !bounded else { throw MeetingError.message("The transcript contains an incomplete segment.") }
            lines.append(data.startIndex + lineEnd..<data.endIndex)
        }
        let chunkCount = min(max(1, lines.count / 128), ProcessInfo.processInfo.activeProcessorCount)
        let chunkSize = (lines.count + chunkCount - 1) / max(chunkCount, 1)
        var chunks = [Result<[TranscriptSegment], Error>](repeating: .success([]), count: chunkCount)
        chunks.withUnsafeMutableBufferPointer { results in
            DispatchQueue.concurrentPerform(iterations: chunkCount) { chunk in
                let decoder = JSONDecoder()
                let range = min(chunk * chunkSize, lines.count)..<min((chunk + 1) * chunkSize, lines.count)
                results[chunk] = Result {
                    try lines[range].map { line in
                        let row = try decoder.decode(TranscriptSegment.self, from: data[line])
                        guard row.start.isFinite, row.end.isFinite, row.start >= 0, row.end >= row.start else {
                            throw MeetingError.message("The transcript contains an invalid time range.")
                        }
                        return row
                    }
                }
            }
        }
        var rows: [TranscriptSegment] = []
        rows.reserveCapacity(lines.count)
        for chunk in chunks { rows += try chunk.get() }
        guard count == nil || rows.count == count else {
            throw MeetingError.message("The transcript contains an incomplete segment.")
        }
        return rows
    }

    static func encoded(_ rows: [TranscriptSegment]) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        var data = Data()
        for row in rows {
            data.append(try encoder.encode(row))
            data.append(10)
        }
        return data
    }

    static func write(_ rows: [TranscriptSegment], at directory: URL) throws {
        try coordinated(at: directory) {
            var transaction = LibraryFileTransaction(root: directory)
            do {
                try transaction.remember(directory.appendingPathComponent(filename))
                try transaction.remember(directory.appendingPathComponent(LiveTranscriptProjection.checkpointName))
                try PrivateTranscriptFile.write(try encoded(rows), path: filename, at: directory)
                // Replacements and edits own the complete document. A recording's
                // old checkpoint must never resurrect deleted or replaced rows.
                let checkpoint = directory.appendingPathComponent(LiveTranscriptProjection.checkpointName)
                if FileManager.default.fileExists(atPath: checkpoint.path) {
                    try FileManager.default.removeItem(at: checkpoint)
                }
                try transaction.commit()
            }
            catch {
                try transaction.restore()
                throw error
            }
        }
    }
}

extension TranscriptSegment {
    init(live phrase: LiveTranscriptPhrase) {
        self.init(
            id: phrase.id, start: phrase.start, end: phrase.end, speaker: phrase.speakerLabel,
            text: phrase.text, speakerID: phrase.speakerIdentity ?? phrase.id,
            source: phrase.source, session: phrase.session,
            sourcePlaceholder: !phrase.hasSpeakerIdentity, personID: phrase.personID,
            associationUncertain: phrase.associationUncertain,
            timing: phrase.validTextTiming)
    }

    func livePhrase(meetingID: UUID) -> LiveTranscriptPhrase {
        let words: [LiveTranscriptWord]
        if let timing, timing.isValid, timing.text == text {
            words = timing.spans.map {
                .init(
                    text: (text as NSString).substring(
                        with: NSRange(location: $0.range.location, length: $0.range.length)),
                    start: $0.start, end: $0.end)
            }
        }
        else {
            words = []
        }
        return LiveTranscriptPhrase(
            id: id, session: session ?? meetingID, source: source ?? .system,
            start: start, end: end, text: text, words: words, textTiming: timing, personID: personID,
            speakerIdentity: sourcePlaceholder == true ? nil : speakerID,
            diarizationLabel: speaker, associationUncertain: associationUncertain)
    }
}
