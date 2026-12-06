import CoreML
import Foundation
import Tokenizers

enum SemanticModelID: String, Codable, CaseIterable, Sendable, Identifiable {
    case granite97M, granite311M
    var id: String { rawValue }
    var localID: LocalModelID { self == .granite97M ? .granite97M : .granite311M }
    var title: String { LocalModelRegistry.descriptor(localID).title }
    var dimensions: Int { self == .granite97M ? 384 : 768 }
    var maximumTokens: Int { 512 }
    var queryTokens: Int { 128 }
    var paddingToken: Int { self == .granite97M ? 179935 : 0 }
    var space: String { rawValue + ":mixed-fp16-v1:cls:128-512:l2:windows-v1" }
    func inputTokens(isQuery: Bool, tokenCount: Int) -> Int {
        isQuery && tokenCount <= queryTokens ? queryTokens : maximumTokens
    }
    /// Fixed input lengths of the packaged Core ML functions, shortest first. Passages use
    /// either; both reproduce the 512-token passage vectors (cosine >= 0.9999).
    var passageShapes: [Int] { [queryTokens, maximumTokens] }
    func functionName(tokens: Int) -> String { tokens == queryTokens ? "query128" : "passage512" }
    /// Measured on an M1 Max (experiments/embedding-throughput): batching helps every 128-token
    /// shape and the 97M 512-token shape, but slows the 311M 512-token shape.
    func maximumPassageBatch(tokens: Int) -> Int {
        tokens <= queryTokens ? 16 : self == .granite97M ? 8 : 1
    }
    func formatQuery(_ query: String) -> String { query }
    func formatPassage(_ passage: String) -> String { passage }
}

struct SemanticEmbeddingMeasurement: Sendable {
    var vector: [Double]
    var processingSeconds: Double?
}

/// Passages embedded together. Positions index the list given to `passageBatches`.
struct SemanticPassageBatch: Sendable {
    var positions: [Int]
    var texts: [String]
    /// Padded input length, when the encoder pads every member to one shape.
    var inputTokens: Int?
    var tokenIDs: [[Int]] = []
}

struct SemanticPassageBatchResult: Sendable {
    var vectors: [[Double]]
    var processingSeconds: Double?
}

/// Sorts passages by token count and splits them into batches. Each batch uses the shortest
/// shape that fits its longest member, so short passages never pay for the longest shape.
enum SemanticPassagePlan {
    static func batches(tokenCounts: [Int], shapes: [Int], maximumBatch: (Int) -> Int)
        -> [(shape: Int, positions: [Int])]
    {
        let shapes = shapes.sorted()
        var result: [(shape: Int, positions: [Int])] = []
        for position in tokenCounts.indices.sorted(by: { (tokenCounts[$0], $0) < (tokenCounts[$1], $1) }) {
            // Callers reject passages longer than the largest shape before planning.
            guard let shape = shapes.first(where: { $0 >= tokenCounts[position] }) ?? shapes.last else { continue }
            if let last = result.last, last.shape == shape, last.positions.count < maximumBatch(shape) {
                result[result.count - 1].positions.append(position)
            }
            else {
                result.append((shape, [position]))
            }
        }
        return result
    }
}

protocol SemanticEmbedding: Sendable {
    var modelID: SemanticModelID { get }
    func prepare() async throws
    func embed(_ text: String, isQuery: Bool) async throws -> [Double]
    func embedMeasured(_ text: String, isQuery: Bool) async throws -> SemanticEmbeddingMeasurement
    func passageParts(_ text: String) async throws -> [String]
    /// Groups passages for indexing. Every position appears in exactly one batch.
    func passageBatches(_ texts: [String]) async throws -> [SemanticPassageBatch]
    /// Vectors in the batch's position order.
    func embedPassageBatch(_ batch: SemanticPassageBatch) async throws -> SemanticPassageBatchResult
    /// Vectors for several queries, in order, embedded together where the encoder can batch.
    func embedQueries(_ queries: [String]) async throws -> [[Double]]
    func unload() async
}

extension SemanticEmbedding {
    func embedMeasured(_ text: String, isQuery: Bool) async throws -> SemanticEmbeddingMeasurement {
        .init(vector: try await embed(text, isQuery: isQuery), processingSeconds: nil)
    }

    func passageBatches(_ texts: [String]) async throws -> [SemanticPassageBatch] {
        texts.enumerated().map { .init(positions: [$0.offset], texts: [$0.element]) }
    }

    func embedPassageBatch(_ batch: SemanticPassageBatch) async throws -> SemanticPassageBatchResult {
        var vectors: [[Double]] = []
        var seconds: Double? = 0
        for text in batch.texts {
            let measurement = try await embedMeasured(text, isQuery: false)
            vectors.append(measurement.vector)
            seconds = seconds.flatMap { total in measurement.processingSeconds.map { total + $0 } }
        }
        return .init(vectors: vectors, processingSeconds: seconds)
    }

    /// Queries and passages share tokenization and the 128- and 512-token shapes, so while
    /// their formats match, the passage batcher embeds several queries in one prediction and
    /// returns the vectors one-by-one query embedding would.
    func embedQueries(_ queries: [String]) async throws -> [[Double]] {
        let batchable = queries.count > 1 && queries.allSatisfy { modelID.formatQuery($0) == modelID.formatPassage($0) }
        guard batchable else {
            var vectors: [[Double]] = []
            for query in queries { vectors.append(try await embed(query, isQuery: true)) }
            return vectors
        }
        return try await embedPassagesInOrder(queries) { _, _ in }
    }

    /// Embeds passages batch by batch and returns vectors in the given order. Cancellation
    /// takes effect between batches; `batchCompleted` receives each batch's positions.
    func embedPassagesInOrder(
        _ texts: [String], batchCompleted: (_ positions: [Int], _ processingSeconds: Double?) -> Void
    ) async throws -> [[Double]] {
        guard !texts.isEmpty else { return [] }
        var vectors: [[Double]?] = Array(repeating: nil, count: texts.count)
        for batch in try await passageBatches(texts) {
            try Task.checkCancellation()
            let result = try await embedPassageBatch(batch)
            guard result.vectors.count == batch.positions.count else { throw SearchProviderError.invalidResponse }
            for (position, vector) in zip(batch.positions, result.vectors) {
                guard vectors.indices.contains(position), vectors[position] == nil else {
                    throw SearchProviderError.invalidResponse
                }
                vectors[position] = vector
            }
            batchCompleted(batch.positions, result.processingSeconds)
            await Task.yield()
        }
        try Task.checkCancellation()
        // Every position must appear in exactly one batch.
        return try vectors.map {
            guard let vector = $0 else { throw SearchProviderError.invalidResponse }
            return vector
        }
    }
}

/// Core ML and tokenization run on this actor, never on the main actor.
actor CoreMLSemanticEmbedding: SemanticEmbedding {
    nonisolated let modelID: SemanticModelID
    enum Usage: Sendable { case query, indexing }
    private let usage: Usage
    private let manager: LocalModelManager
    private var lease: LocalModelLease?
    private var tokenizer: (any Tokenizer)?
    private var generation = UUID()
    private var preparation: Task<(LocalModelLease, any Tokenizer), Error>?
    /// The function whose shape the lease did not load: 512 tokens for queries, 128 for indexing.
    private var secondaryModel: MLModel?
    private var secondaryPreparation: Task<MLModel, Error>?
    /// Token IDs computed by `passageParts`, keyed by passage text, for the next `passageBatches`.
    private var passageTokens: [String: [Int]] = [:]
    /// Batch predictions are synchronous; keep them off the cooperative thread pool.
    private let batchQueue: DispatchQueue

    init(modelID: SemanticModelID, manager: LocalModelManager, usage: Usage = .query) {
        self.usage = usage
        batchQueue = DispatchQueue(
            label: "SemanticEmbedding.batch", qos: usage == .indexing ? .utility : .userInitiated)
        self.modelID = modelID
        self.manager = manager
    }

    func prepare() async throws {
        try Task.checkCancellation()
        if lease != nil { return }
        if preparation == nil {
            preparation = Task { [manager, modelID, usage] in
                let acquired = try await manager.acquireInstalled(
                    id: modelID.localID,
                    semanticFunction: usage == .indexing ? modelID.functionName(tokens: modelID.maximumTokens) : nil,
                    priority: usage == .indexing ? .maintenance : .interactive)
                do {
                    let tokenizer = try await AutoTokenizer.from(modelFolder: acquired.directory)
                    guard let model = acquired.models["SemanticEncoder"] else { throw LocalModelError.unavailable }
                    // Prepare the first execution plan while search reports its loading state.
                    try await ProcessingCoordinator.shared.withPermit(
                        for: .inference,
                        priority: usage == .indexing ? .maintenance : .interactive
                    ) {
                        _ = try await model.prediction(
                            from: Self.features(
                                ids: tokenizer.encode(text: "Search"),
                                tokens: usage == .indexing ? modelID.maximumTokens : modelID.queryTokens,
                                paddingToken: modelID.paddingToken))
                    }
                    try Task.checkCancellation()
                    return (acquired, tokenizer)
                }
                catch {
                    await manager.release(acquired)
                    throw error
                }
            }
        }
        let request = generation
        let pending = preparation!
        do {
            let resources = try await withTaskCancellationHandler {
                try await pending.value
            } onCancel: {
                pending.cancel()
            }
            guard generation == request else { throw CancellationError() }
            lease = resources.0
            tokenizer = resources.1
            preparation = nil
            try Task.checkCancellation()
        }
        catch {
            if generation == request { preparation = nil }
            throw error
        }
    }

    func unload() async {
        generation = UUID()
        let pending = preparation
        let held = lease
        preparation = nil
        lease = nil
        tokenizer = nil
        passageTokens.removeAll()
        secondaryModel = nil
        let pendingSecondary = secondaryPreparation
        pendingSecondary?.cancel()
        secondaryPreparation = nil
        _ = try? await pendingSecondary?.value
        pending?.cancel()
        if let pending, let resources = try? await pending.value { await manager.release(resources.0) }
        if let held { await manager.release(held) }
    }

    deinit {
        let pendingSecondary = secondaryPreparation
        pendingSecondary?.cancel()
        let held = lease
        let pending = preparation
        pending?.cancel()
        let manager = manager
        Task {
            _ = try? await pendingSecondary?.value
            if let pending, let resources = try? await pending.value { await manager.release(resources.0) }
            if let held { await manager.release(held) }
        }
    }

    func passageParts(_ text: String) async throws -> [String] {
        try await prepare()
        guard let tokenizer else { throw LocalModelError.unavailable }
        let ids = tokenizer.encode(text: modelID.formatPassage(text))
        if ids.count <= modelID.maximumTokens {
            // Indexing plans batches from these passages next; keep their tokens so each is encoded once.
            if passageTokens.count >= 20_000 { passageTokens.removeAll() }
            passageTokens[text] = ids
            return [text]
        }
        // Split the original text, not decoded token pieces, preserving all words.
        let characters = Array(text)
        guard characters.count > 1 else { throw SearchProviderError.invalidResponse }
        let midpoint = characters.count / 2
        let left = try await passageParts(String(characters[..<midpoint]))
        let right = try await passageParts(String(characters[midpoint...]))
        return left + right
    }

    func embed(_ text: String, isQuery: Bool) async throws -> [Double] {
        try await embedMeasured(text, isQuery: isQuery).vector
    }

    func embedMeasured(_ text: String, isQuery: Bool) async throws -> SemanticEmbeddingMeasurement {
        try await prepare()
        guard let tokenizer else { throw LocalModelError.unavailable }
        let formatted = isQuery ? modelID.formatQuery(text) : modelID.formatPassage(text)
        let ids = tokenizer.encode(text: formatted)
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ServiceError("Enter text to search.")
        }
        guard ids.count <= modelID.maximumTokens else {
            throw ServiceError("This query is too long for the selected model. Shorten it and try again.")
        }
        let tokens = modelID.inputTokens(isQuery: isQuery, tokenCount: ids.count)
        let model = try await encoder(tokens: tokens)
        try Task.checkCancellation()
        let modelID = modelID
        let measurement: SemanticEmbeddingMeasurement = try await ProcessingCoordinator.shared.withPermit(
            for: .inference, priority: priority
        ) {
            let started = SuspendingClock.now
            let result = try await model.prediction(
                from: Self.features(
                    ids: ids, tokens: tokens, paddingToken: modelID.paddingToken))
            return .init(
                vector: try Self.normalizedVector(result, dimensions: modelID.dimensions),
                processingSeconds: Self.seconds(since: started))
        }

        try Task.checkCancellation()
        return measurement
    }

    /// Tokenizes once, then sorts by token count so each batch pads only to its longest member's shape.
    func passageBatches(_ texts: [String]) async throws -> [SemanticPassageBatch] {
        try await prepare()
        guard let tokenizer else { throw LocalModelError.unavailable }
        var ids: [[Int]] = []
        ids.reserveCapacity(texts.count)
        for text in texts {
            try Task.checkCancellation()
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw ServiceError("Enter text to search.")
            }
            let encoded = passageTokens.removeValue(forKey: text) ?? tokenizer.encode(text: modelID.formatPassage(text))
            // passageParts already divides long windows; a longer passage is a caller error.
            guard encoded.count <= modelID.maximumTokens else { throw SearchProviderError.invalidResponse }
            ids.append(encoded)
        }
        // Entries for reused windows are never consumed; drop them with this meeting.
        passageTokens.removeAll()
        let modelID = modelID
        return SemanticPassagePlan.batches(
            tokenCounts: ids.map(\.count), shapes: modelID.passageShapes,
            maximumBatch: modelID.maximumPassageBatch(tokens:)
        ).map { plan in
            .init(
                positions: plan.positions, texts: plan.positions.map { texts[$0] }, inputTokens: plan.shape,
                tokenIDs: plan.positions.map { ids[$0] })
        }
    }

    func embedPassageBatch(_ batch: SemanticPassageBatch) async throws -> SemanticPassageBatchResult {
        try await prepare()
        guard let tokens = batch.inputTokens, modelID.passageShapes.contains(tokens),
            batch.tokenIDs.count == batch.positions.count, !batch.tokenIDs.isEmpty,
            batch.tokenIDs.allSatisfy({ $0.count <= tokens })
        else { throw SearchProviderError.invalidResponse }
        let model = try await encoder(tokens: tokens)
        try Task.checkCancellation()
        let modelID = modelID
        let queue = batchQueue
        let ids = batch.tokenIDs
        // Core ML documents MLModel prediction as thread-safe, and this reference is used only for prediction.
        nonisolated(unsafe) let predictor = model
        let result: SemanticPassageBatchResult = try await ProcessingCoordinator.shared.withPermit(
            for: .inference, priority: priority
        ) {
            // Batch prediction lets Core ML pipeline the members. It is synchronous and not interruptible,
            // so it runs on this worker's queue and cancellation takes effect at the next batch boundary.
            try await withCheckedThrowingContinuation { continuation in
                queue.async {
                    continuation.resume(
                        with: Result {
                            let inputs = try MLArrayBatchProvider(
                                array: ids.map {
                                    try Self.features(ids: $0, tokens: tokens, paddingToken: modelID.paddingToken)
                                })
                            let started = SuspendingClock.now
                            let outputs = try predictor.predictions(fromBatch: inputs)
                            guard outputs.count == ids.count else { throw SearchProviderError.invalidResponse }
                            return SemanticPassageBatchResult(
                                vectors: try (0..<outputs.count).map {
                                    try Self.normalizedVector(outputs.features(at: $0), dimensions: modelID.dimensions)
                                },
                                processingSeconds: Self.seconds(since: started))
                        })
                }
            }
        }
        try Task.checkCancellation()
        return result
    }

    private var priority: ProcessingCoordinator.Priority { usage == .indexing ? .maintenance : .interactive }

    nonisolated private static func seconds(since started: SuspendingClock.Instant) -> Double {
        let duration = started.duration(to: .now).components
        return Double(duration.seconds) + Double(duration.attoseconds) / 1e18
    }

    nonisolated private static func normalizedVector(_ result: any MLFeatureProvider, dimensions: Int) throws
        -> [Double]
    {
        guard let output = result.featureValue(for: "embedding")?.multiArrayValue, output.count == dimensions
        else { throw SearchProviderError.invalidResponse }
        let vector = (0..<output.count).map { output[$0].doubleValue }
        let norm = sqrt(vector.reduce(0) { $0 + $1 * $1 })
        guard vector.allSatisfy(\.isFinite), norm.isFinite, norm > 0 else {
            throw SearchProviderError.invalidResponse
        }
        return vector.map { $0 / norm }
    }

    nonisolated private static func features(ids: [Int], tokens: Int, paddingToken: Int) throws
        -> MLDictionaryFeatureProvider
    {
        let input = try MLMultiArray(shape: [1, NSNumber(value: tokens)], dataType: .int32)
        let mask = try MLMultiArray(shape: input.shape, dataType: .int32)
        input.withUnsafeMutableBufferPointer(ofType: Int32.self) { values, _ in
            for index in 0..<tokens { values[index] = Int32(index < ids.count ? ids[index] : paddingToken) }
        }
        mask.withUnsafeMutableBufferPointer(ofType: Int32.self) { values, _ in
            for index in 0..<tokens { values[index] = index < ids.count ? 1 : 0 }
        }
        return try MLDictionaryFeatureProvider(dictionary: [
            "input_ids": MLFeatureValue(multiArray: input), "attention_mask": MLFeatureValue(multiArray: mask),
        ])
    }

    /// The lease holds the function for this worker's usual shape; the other loads on first use.
    private func encoder(tokens: Int) async throws -> MLModel {
        guard let lease else { throw LocalModelError.unavailable }
        let leaseTokens = usage == .indexing ? modelID.maximumTokens : modelID.queryTokens
        if tokens == leaseTokens {
            guard let model = lease.models["SemanticEncoder"] else { throw LocalModelError.unavailable }
            return model
        }
        if let secondaryModel { return secondaryModel }
        if secondaryPreparation == nil {
            secondaryPreparation = Task { [manager, priority, function = modelID.functionName(tokens: tokens)] in
                // The additional plan belongs to this worker and shares its lease.
                try await manager.prepareSemanticFunction(function, for: lease, priority: priority)
            }
        }
        let request = generation
        do {
            let model = try await secondaryPreparation!.value
            guard generation == request else { throw CancellationError() }
            secondaryModel = model
            secondaryPreparation = nil
            try Task.checkCancellation()
            return model
        }
        catch {
            if generation == request { secondaryPreparation = nil }
            throw error
        }
    }
}

struct SpeakerMatchScore: Equatable, Codable, Sendable {
    let similarity: Double
    let matchedPeople: Int
    let identifiedPeople: Int
    let bonus: Double
    var total: Double { similarity + bonus }
    init(similarity: Double, identified: Set<UUID>, speakers: Set<UUID>, boost: Double) {
        self.similarity = similarity
        identifiedPeople = identified.count
        matchedPeople = identified.intersection(speakers).count
        let bounded = boost.isFinite ? min(0.2, max(0, boost)) : 0.1
        bonus = identified.isEmpty ? 0 : bounded * Double(matchedPeople) / Double(identified.count)
    }
    var description: String {
        String(
            format: "Content %.4f · Speakers %d/%d · Bonus %.4f · Score %.4f", similarity, matchedPeople,
            identifiedPeople, bonus, total)
    }
}
