import Foundation
import Testing

@testable import GdayMeetings

/// Counts the durable work behind voice decisions and preparation, so changes
/// to batching and ownership are measured without wall-clock noise.
final class VoiceWriteWorkCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var writes = 0
    private var transactions = 0
    private var mainThreadWrites = 0
    private var categories: [String: Int] = [:]

    func record(_ url: URL) {
        lock.lock()
        defer { lock.unlock() }
        writes += 1
        if Thread.isMainThread { mainThreadWrites += 1 }
        if url.lastPathComponent == "transaction.json" { transactions += 1 }
        categories[url.deletingLastPathComponent().lastPathComponent, default: 0] += 1
    }

    func reset() {
        lock.lock()
        defer { lock.unlock() }
        writes = 0
        transactions = 0
        mainThreadWrites = 0
        categories = [:]
    }

    var summary: (writes: Int, transactions: Int, mainThread: Int, categories: [String: Int]) {
        lock.lock()
        defer { lock.unlock() }
        return (writes, transactions, mainThreadWrites, categories)
    }
}

private actor CountingVoiceExtractor: VoiceExampleEmbeddingExtracting {
    let result: TypedVoiceEmbedding
    init(result: TypedVoiceEmbedding) { self.result = result }
    func extract(example: VoiceExample, directory: URL, type: EmbeddingType) async throws -> TypedVoiceEmbedding {
        result
    }
}

@MainActor
struct VoiceWriteWorkTests {
    private func directory() throws -> URL {
        let value = FileManager.default.temporaryDirectory.appendingPathComponent("voice-write-work-\(UUID())")
        try FileManager.default.createDirectory(at: value, withIntermediateDirectories: true)
        return value
    }

    private func files(_ root: URL) -> Set<String> {
        let folder = root.appendingPathComponent("voice-library")
        let enumerator = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil)
        var result = Set<String>()
        while let url = enumerator?.nextObject() as? URL {
            guard url.pathExtension == "json" else { continue }
            result.insert(url.path.replacingOccurrences(of: folder.path + "/", with: ""))
        }
        return result
    }

    private func library(_ root: URL, counter: VoiceWriteWorkCounter) -> VoiceLibraryStore {
        VoiceLibraryStore(
            loading: .immediate, directory: root,
            write: { data, url in
                counter.record(url)
                try data.write(to: url, options: .atomic)
            })
    }

    private func audioExample(in root: URL, embeddings: [TypedVoiceEmbedding] = []) throws -> VoiceExample {
        let meetingID = UUID()
        let folder = try MeetingFolderLocation.newFolder(id: meetingID, date: Date(), directory: root)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let audio = folder.appendingPathComponent("system.wav")
        try Data("Synthetic audio fixture.".utf8).write(to: audio)
        return .init(
            meetingID: meetingID, speakerID: UUID(), source: "system", audioFile: "system.wav",
            audioRevision: VoiceLibraryStore.revision(url: audio), start: 0, end: 3,
            review: .unassigned, embeddings: embeddings)
    }

    /// A confirm after the Undo history is full, in a 2,000-example library.
    @Test func decisionWork() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let counter = VoiceWriteWorkCounter()
        let store = library(root, counter: counter)
        let type = EmbeddingType.community1
        let vector = TypedVoiceEmbedding(type: type, values: [1] + Array(repeating: 0, count: type.dimension - 1))
        let examples = (0..<2_000).map { index in
            VoiceExample(
                meetingID: UUID(), speakerID: UUID(), source: "system", audioFile: "system.wav",
                audioRevision: "synthetic", start: Double(index), end: Double(index) + 3, embeddings: [vector])
        }
        #expect(store.upsert(examples))
        let person = UUID()
        for example in examples.prefix(20) { #expect(store.confirm(ids: [example.id], personID: person)) }
        let before = files(root)
        counter.reset()
        #expect(store.confirm(ids: [examples[20].id], personID: person))
        let work = counter.summary
        let after = files(root)
        let removed = before.subtracting(after).count
        // Each atomic write syncs the file and its folder; each removal and each
        // applied transaction syncs a folder once more.
        let fsyncs = work.writes * 2 + removed + work.transactions
        print(
            "VOICE_DECISION_WORK examples=2000 writes=\(work.writes) transactions=\(work.transactions) "
                + "removed=\(removed) fsyncs=\(fsyncs) mainThreadWrites=\(work.mainThread) "
                + "categories=\(work.categories.sorted { $0.key < $1.key })")
    }

    /// Preparing 64 examples that need extraction, then 64 exact-audio aliases.
    @Test func preparationWork() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let counter = VoiceWriteWorkCounter()
        let store = library(root, counter: counter)
        let type = EmbeddingType.community1
        let vector = TypedVoiceEmbedding(type: type, values: [1] + Array(repeating: 0, count: type.dimension - 1))
        let fresh = try (0..<64).map { _ in try audioExample(in: root) }
        #expect(store.upsert(fresh))
        let preparation = VoiceLibraryPreparation(library: store, extractor: CountingVoiceExtractor(result: vector))
        let job = VoicePreparationJob(
            providerID: UUID(), providerName: "Synthetic Provider", type: type, discover: false,
            exampleIDs: fresh.map(\.id), state: .running)
        #expect(store.setJobs([job]))
        counter.reset()
        await preparation.run(jobID: job.id, directory: { _ in root })
        let extracted = counter.summary
        #expect(store.jobs.first?.state == .completed)

        var aliases: [VoiceExample] = []
        for source in fresh {
            var alias = source
            alias.id = UUID()
            alias.embeddings = []
            aliases.append(alias)
        }
        #expect(store.upsert(aliases))
        let aliasJob = VoicePreparationJob(
            providerID: UUID(), providerName: "Synthetic Provider", type: type, discover: false,
            exampleIDs: aliases.map(\.id), state: .running)
        #expect(store.setJobs(store.jobs + [aliasJob]))
        counter.reset()
        await preparation.run(jobID: aliasJob.id, directory: { _ in root })
        let reused = counter.summary
        #expect(store.jobs.first { $0.id == aliasJob.id }?.state == .completed)
        print(
            "VOICE_PREPARATION_WORK extracted=64 writes=\(extracted.writes) transactions=\(extracted.transactions) "
                + "mainThreadWrites=\(extracted.mainThread) categories=\(extracted.categories.sorted { $0.key < $1.key })"
        )
        print(
            "VOICE_PREPARATION_WORK aliases=64 writes=\(reused.writes) transactions=\(reused.transactions) "
                + "mainThreadWrites=\(reused.mainThread) categories=\(reused.categories.sorted { $0.key < $1.key })")
    }
}
