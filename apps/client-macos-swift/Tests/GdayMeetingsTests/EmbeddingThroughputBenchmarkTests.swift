import Foundation
import Testing

@testable import GdayMeetings

/// Opt-in passage-embedding benchmark with installed Granite assets and synthetic meetings.
/// It never opens a library. See experiments/embedding-throughput/README.md.
///
/// GDAY_EMBEDDING_BENCHMARK_MODELS: a LocalModels folder (`<model>/<revision>/...`).
/// GDAY_EMBEDDING_BENCHMARK_MODEL: comma-separated model IDs (default granite97M).
/// GDAY_EMBEDDING_BENCHMARK_REPEATS: timed rounds per path (default 3).
/// GDAY_EMBEDDING_BENCHMARK_OUTPUT: optional JSON output file.
@MainActor struct EmbeddingThroughputBenchmarkTests {
    private static let environment = ProcessInfo.processInfo.environment

    @Test(.enabled(if: environment["GDAY_EMBEDDING_BENCHMARK_MODELS"] != nil), .timeLimit(.minutes(30)))
    func batchedPassagesMatchSinglePaddedVectorsAndReportThroughput() async throws {
        let source = URL(fileURLWithPath: try #require(Self.environment["GDAY_EMBEDDING_BENCHMARK_MODELS"]))
        let models = (Self.environment["GDAY_EMBEDDING_BENCHMARK_MODEL"] ?? "granite97M")
            .split(separator: ",").compactMap { SemanticModelID(rawValue: String($0)) }
        let repeats = max(1, Int(Self.environment["GDAY_EMBEDDING_BENCHMARK_REPEATS"] ?? "") ?? 3)
        #expect(!models.isEmpty)
        var reports: [[String: Any]] = []
        for model in models {
            reports.append(try await measure(model, source: source, repeats: repeats))
        }
        let data = try JSONSerialization.data(withJSONObject: reports, options: [.sortedKeys, .prettyPrinted])
        print("EMBEDDING_THROUGHPUT " + String(decoding: data, as: UTF8.self))
        if let output = Self.environment["GDAY_EMBEDDING_BENCHMARK_OUTPUT"] {
            try data.write(to: URL(fileURLWithPath: output))
        }
    }

    private func measure(_ model: SemanticModelID, source: URL, repeats: Int) async throws -> [String: Any] {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("embedding-benchmark-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let manager = LocalModelManager(root: root)
        let revision = LocalModelRegistry.descriptor(model.localID).revision
        let destination = manager.modelDirectory(for: model.localID)
        try FileManager.default.createDirectory(
            at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        // APFS clones the copy, so the benchmark adds no model-sized disk usage.
        try FileManager.default.copyItem(
            at: source.appendingPathComponent(model.localID.rawValue).appendingPathComponent(revision),
            to: destination)
        let receipt = destination.appendingPathComponent(".gday-validation.json")
        if FileManager.default.fileExists(atPath: receipt.path) { try FileManager.default.removeItem(at: receipt) }

        let encoder = CoreMLSemanticEmbedding(modelID: model, manager: manager, usage: .indexing)
        defer { Task { await encoder.unload() } }
        try await encoder.prepare()
        var generator = SyntheticMeetingGenerator(seed: 7)
        let windows = [generator.meeting(chinese: false), generator.meeting(chinese: true)]
            .flatMap(SemanticSource.windows)
        // Like indexing, each timed path starts by dividing windows into passages, which tokenizes them.
        func passages() async throws -> (texts: [String], seconds: Double) {
            let started = ContinuousClock.now
            var texts: [String] = []
            for window in windows { texts += try await encoder.passageParts(window.text) }
            return (texts, Self.seconds(started.duration(to: .now)))
        }
        let texts = try await passages().texts
        let plan = try await encoder.passageBatches(texts)
        var tokens = [Int](repeating: 0, count: texts.count)
        var shapes = [Int](repeating: 0, count: texts.count)
        for batch in plan {
            for (position, ids) in zip(batch.positions, batch.tokenIDs) {
                tokens[position] = ids.count
                shapes[position] = batch.inputTokens ?? 0
            }
        }

        // Warm both paths, which also loads the 128-token function.
        _ = try await encoder.embedMeasured(texts[0], isQuery: false)
        _ = try await encoder.embedPassagesInOrder(texts) { _, _ in }

        var singleTotals: [Double] = []
        var batchedTotals: [Double] = []
        var partsTotals: [Double] = []
        var singleByShape: [Int: Double] = [:]
        var batchedByShape: [Int: Double] = [:]
        var minimumCosine = 1.0
        for _ in 0..<repeats {
            // Reference: the previous indexing path, one 512-token prediction per passage.
            var reference: [[Double]] = []
            let singleStarted = ContinuousClock.now
            let singleParts = try await passages()
            partsTotals.append(singleParts.seconds)
            for (position, text) in singleParts.texts.enumerated() {
                let started = ContinuousClock.now
                reference.append(try await encoder.embedMeasured(text, isQuery: false).vector)
                singleByShape[shapes[position], default: 0] += Self.seconds(started.duration(to: .now))
            }
            singleTotals.append(Self.seconds(singleStarted.duration(to: .now)))

            let batchedStarted = ContinuousClock.now
            let batchedParts = try await passages()
            partsTotals.append(batchedParts.seconds)
            var batchStarted = ContinuousClock.now
            let vectors = try await encoder.embedPassagesInOrder(batchedParts.texts) { positions, _ in
                batchedByShape[shapes[positions[0]], default: 0] += Self.seconds(batchStarted.duration(to: .now))
                batchStarted = .now
            }
            batchedTotals.append(Self.seconds(batchedStarted.duration(to: .now)))
            #expect(vectors.count == reference.count)
            for (left, right) in zip(reference, vectors) {
                minimumCosine = min(minimumCosine, zip(left, right).reduce(0) { $0 + $1.0 * $1.1 })
            }
        }
        #expect(minimumCosine >= 0.9999, "\(model.rawValue) minimum cosine \(minimumCosine)")

        let single = Self.median(singleTotals)
        let batched = Self.median(batchedTotals)
        let buckets = [32, 64, 96, 128, 256, 512]
        let histogram = buckets.enumerated().map { index, upper in
            let lower = index == 0 ? 0 : buckets[index - 1]
            return ["tokens": "\(lower + 1)-\(upper)", "passages": tokens.filter { $0 > lower && $0 <= upper }.count]
        }
        let byShape = Set(shapes).sorted().map { shape -> [String: Any] in
            let count = shapes.filter { $0 == shape }.count
            return [
                "shape": shape, "passages": count,
                "single_ms_per_passage": singleByShape[shape, default: 0] * 1000 / Double(count * repeats),
                "batched_ms_per_passage": batchedByShape[shape, default: 0] * 1000 / Double(count * repeats),
            ]
        }
        return [
            "model": model.rawValue, "passages": texts.count, "repeats": repeats,
            "characters": texts.reduce(0) { $0 + $1.count }, "token_histogram": histogram, "by_shape": byShape,
            "single_seconds": singleTotals, "batched_seconds": batchedTotals,
            "single_passages_per_second": Double(texts.count) / single,
            "batched_passages_per_second": Double(texts.count) / batched, "speedup": single / batched,
            "passage_parts_seconds": Self.median(partsTotals), "minimum_cosine": minimumCosine,
        ]
    }

    private static func seconds(_ duration: Duration) -> Double {
        Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
    }

    private static func median(_ values: [Double]) -> Double { values.sorted()[values.count / 2] }
}

/// Deterministic synthetic meetings: one hour of turns plus long notes and a summary.
/// Speech rates (2.6 English words/s, 4.5 Chinese characters/s), turn lengths and gaps
/// approximate meeting transcripts; windowing itself is the app's.
private struct SyntheticMeetingGenerator {
    private var state: UInt64
    private let english = """
        team project schedule review budget design customer release plan update risk timeline feature \
        test data report question decision action meeting next week estimate migration server client \
        feedback priority owner draft document
        """.split(separator: " ").map(String.init)
    private let chinese = Array("我们今天讨论项目进度预算设计客户发布计划更新风险时间功能测试数据报告问题决定行动会议下周估计迁移服务器反馈优先负责草稿文档需要确认安排")

    init(seed: UInt64) { state = seed }

    /// SplitMix64, so runs are reproducible across processes.
    private mutating func next() -> Double {
        state &+= 0x9E37_79B9_7F4A_7C15
        var value = state
        value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
        value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
        return Double((value ^ (value >> 31)) >> 11) / Double(1 << 53)
    }

    private mutating func uniform(_ lower: Double, _ upper: Double) -> Double { lower + (upper - lower) * next() }

    private mutating func sentence(_ length: Int, chinese isChinese: Bool) -> String {
        if isChinese {
            return String((0..<max(1, length)).map { _ in chinese[Int(next() * Double(chinese.count))] }) + "。"
        }
        let words = (0..<max(1, length)).map { _ in english[Int(next() * Double(english.count))] }
            .joined(separator: " ")
        return words.prefix(1).uppercased() + words.dropFirst() + "."
    }

    mutating func meeting(chinese isChinese: Bool) -> Meeting {
        var meeting = Meeting(title: sentence(isChinese ? 8 : 5, chinese: isChinese))
        var time = 0.0
        while time < 3600 {
            let duration = uniform(1.5, 12)
            let text = sentence(Int((duration * (isChinese ? 4.5 : 2.6)).rounded()), chinese: isChinese)
            meeting.transcript.append(.init(start: time, end: time + duration, text: text))
            let gap = next()
            time += duration + (gap < 0.85 ? uniform(0.1, 1.5) : gap < 0.95 ? uniform(1.5, 5) : uniform(5, 20))
        }
        meeting.notes = (0..<40).map { _ in sentence(isChinese ? 30 : 14, chinese: isChinese) }.joined(separator: " ")
        meeting.summary = (0..<80).map { _ in sentence(isChinese ? 30 : 14, chinese: isChinese) }.joined(
            separator: " ")
        return meeting
    }
}
