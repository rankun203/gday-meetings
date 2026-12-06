import Foundation
import Testing

@testable import GdayMeetings

private actor BatchGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private var opened = false
    var isWaiting: Bool { continuation != nil }
    func wait() async {
        if opened { return }
        await withCheckedContinuation { continuation = $0 }
    }
    func open() {
        opened = true
        continuation?.resume()
        continuation = nil
    }
}

/// Returns batches of two in reverse order, like a length sort, and encodes each text's length.
private actor ReorderingEncoder: SemanticEmbedding {
    nonisolated let modelID: SemanticModelID = .granite97M
    let gate: BatchGate?
    var duplicate = false
    private(set) var batchesStarted = 0
    init(gate: BatchGate? = nil) { self.gate = gate }
    func setDuplicate() { duplicate = true }
    func prepare() {}
    func unload() {}
    func passageParts(_ text: String) -> [String] { [text] }
    func embed(_ text: String, isQuery: Bool) -> [Double] { [Double(text.count)] }
    func passageBatches(_ texts: [String]) -> [SemanticPassageBatch] {
        let positions = Array(texts.indices.reversed())
        var batches = stride(from: 0, to: positions.count, by: 2).map {
            let members = Array(positions[$0..<min($0 + 2, positions.count)])
            return SemanticPassageBatch(positions: members, texts: members.map { texts[$0] })
        }
        if duplicate, batches.count > 1 { batches[1] = batches[0] }
        return batches
    }
    func embedPassageBatch(_ batch: SemanticPassageBatch) async throws -> SemanticPassageBatchResult {
        batchesStarted += 1
        // Like a running Core ML batch, the gate ignores cancellation.
        await gate?.wait()
        return .init(vectors: batch.texts.map { [Double($0.count)] }, processingSeconds: 0.5)
    }
}

struct SemanticPassageBatchingTests {
    @Test func planSortsByLengthAndSizesEachBatchByItsLongestMember() {
        let counts = [400, 12, 129, 128, 90, 512, 1, 64]
        let plan = SemanticPassagePlan.batches(tokenCounts: counts, shapes: [512, 128]) { $0 == 128 ? 3 : 2 }
        #expect(plan.map(\.shape) == [128, 128, 512, 512])
        #expect(plan.map(\.positions) == [[6, 1, 7], [4, 3], [2, 0], [5]])
        for batch in plan {
            #expect(batch.positions.allSatisfy { counts[$0] <= batch.shape })
        }
        #expect(plan.flatMap(\.positions).sorted() == Array(counts.indices))
    }

    @Test func modelShapesKeepShortPassagesOffTheLongestShape() {
        let model = SemanticModelID.granite97M
        #expect(model.passageShapes == [128, 512])
        #expect(model.functionName(tokens: 128) == "query128")
        #expect(model.functionName(tokens: 512) == "passage512")
        let plan = SemanticPassagePlan.batches(
            tokenCounts: Array(repeating: 100, count: 20) + [300], shapes: model.passageShapes,
            maximumBatch: model.maximumPassageBatch(tokens:))
        #expect(plan.map(\.positions.count) == [16, 4, 1])
        #expect(plan.map(\.shape) == [128, 128, 512])
    }

    @Test func vectorsReturnInTheOriginalOrderWithProgressPerBatch() async throws {
        let texts = ["a", "bbb", "cc", "dddddd", "eeeee"]
        var completed: [[Int]] = []
        var seconds = 0.0
        let vectors = try await ReorderingEncoder().embedPassagesInOrder(texts) { positions, processing in
            completed.append(positions)
            seconds += processing ?? 0
        }
        #expect(vectors == texts.map { [Double($0.count)] })
        #expect(completed == [[4, 3], [2, 1], [0]])
        #expect(seconds == 1.5)
    }

    @Test func theDefaultEncoderEmbedsOnePassagePerBatch() async throws {
        actor Plain: SemanticEmbedding {
            nonisolated let modelID: SemanticModelID = .granite97M
            func prepare() {}
            func unload() {}
            func passageParts(_ text: String) -> [String] { [text] }
            func embed(_ text: String, isQuery: Bool) -> [Double] { [Double(text.count)] }
        }
        var completed: [[Int]] = []
        let vectors = try await Plain().embedPassagesInOrder(["xx", "y"]) { positions, _ in completed.append(positions)
        }
        #expect(vectors == [[2], [1]])
        #expect(completed == [[0], [1]])
    }

    @Test func aRepeatedPositionIsRejected() async throws {
        let encoder = ReorderingEncoder()
        await encoder.setDuplicate()
        await #expect(throws: SearchProviderError.self) {
            _ = try await encoder.embedPassagesInOrder(["a", "b", "c", "d"]) { _, _ in }
        }
    }

    @Test func cancellationStopsAfterTheRunningBatch() async throws {
        let gate = BatchGate()
        let encoder = ReorderingEncoder(gate: gate)
        let task = Task { try await encoder.embedPassagesInOrder(["a", "b", "c", "d", "e"]) { _, _ in } }
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while await !gate.isWaiting, ContinuousClock.now < deadline { await Task.yield() }
        task.cancel()
        await gate.open()
        await #expect(throws: CancellationError.self) { _ = try await task.value }
        #expect(await encoder.batchesStarted == 1)
    }
}
