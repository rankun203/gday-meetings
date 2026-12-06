// Ablation: which Core ML execution strategies speed up passage embedding with the shipped model?
// Usage: explore MODEL.mlmodelc CORPUS.json PADDING_TOKEN [strategies|sweep] [all|gpu|ane|cpu]
// CORPUS.json comes from corpus.py. Each configuration runs once to warm up, then three timed rounds.
import CoreML
import Foundation

struct Item: Decodable { let text: String; let ids: [Int] }
let args = CommandLine.arguments
let modelURL = URL(fileURLWithPath: args[1])
let items = try JSONDecoder().decode([Item].self, from: Data(contentsOf: URL(fileURLWithPath: args[2])))
let pad = Int32(args[3])!
let mode = args.count > 4 ? args[4] : "strategies"
let units: MLComputeUnits = args.count > 5 ? ["all": .all, "gpu": .cpuAndGPU, "ane": .cpuAndNeuralEngine, "cpu": .cpuOnly][args[5]]! : .all

func load(_ function: String) throws -> MLModel {
    let c = MLModelConfiguration(); c.computeUnits = units; c.functionName = function
    return try MLModel(contentsOf: modelURL, configuration: c)
}
let m512 = try load("passage512"), m128 = try load("query128")

func features(_ ids: [Int], _ n: Int) throws -> MLDictionaryFeatureProvider {
    let a = try MLMultiArray(shape: [1, NSNumber(value: n)], dataType: .int32)
    let m = try MLMultiArray(shape: [1, NSNumber(value: n)], dataType: .int32)
    let ap = a.dataPointer.bindMemory(to: Int32.self, capacity: n)
    let mp = m.dataPointer.bindMemory(to: Int32.self, capacity: n)
    for i in 0..<n { ap[i] = i < ids.count ? Int32(ids[i]) : pad; mp[i] = i < ids.count ? 1 : 0 }
    return try MLDictionaryFeatureProvider(dictionary: ["input_ids": a, "attention_mask": m])
}
func vector(_ p: MLFeatureProvider) -> [Float] {
    let o = p.featureValue(for: "embedding")!.multiArrayValue!
    let v = (0..<o.count).map { o[$0].floatValue }
    let n = sqrt(v.reduce(0) { $0 + $1 * $1 }); return v.map { $0 / n }
}
func size(_ ids: [Int], bucket: Bool) -> Int { bucket && ids.count <= 128 ? 128 : 512 }
func model(_ n: Int) -> MLModel { n == 128 ? m128 : m512 }

func single(_ idx: [Int], bucket: Bool) throws -> [Int: [Float]] {
    var r: [Int: [Float]] = [:]
    for i in idx { let n = size(items[i].ids, bucket: bucket); r[i] = vector(try model(n).prediction(from: features(items[i].ids, n))) }
    return r
}
func batched(_ idx: [Int], bucket: Bool, batch: Int) throws -> [Int: [Float]] {
    var r: [Int: [Float]] = [:]
    let sorted = idx.sorted { items[$0].ids.count < items[$1].ids.count }
    var groups: [[Int]] = []
    for i in sorted {
        let n = size(items[i].ids, bucket: bucket)
        if let last = groups.last, last.count < batch, size(items[last[0]].ids, bucket: bucket) == n { groups[groups.count - 1].append(i) } else { groups.append([i]) }
    }
    for g in groups {
        let n = size(items[g[0]].ids, bucket: bucket)
        let out = try model(n).predictions(fromBatch: MLArrayBatchProvider(array: g.map { try features(items[$0].ids, n) }))
        for (k, i) in g.enumerated() { r[i] = vector(out.features(at: k)) }
    }
    return r
}
func concurrent(_ workers: Int, _ body: @escaping @Sendable ([Int]) throws -> [Int: [Float]]) throws -> [Int: [Float]] {
    let chunks = (0..<workers).map { w in Array(stride(from: w, to: items.count, by: workers)) }
    nonisolated(unsafe) var results = [[Int: [Float]]](repeating: [:], count: workers)
    DispatchQueue.concurrentPerform(iterations: workers) { w in results[w] = try! body(chunks[w]) }
    return results.reduce(into: [:]) { $0.merge($1) { a, _ in a } }
}

let all = Array(items.indices)
let reference = try single(all, bucket: false)
func cosine(_ a: [Float], _ b: [Float]) -> Float { zip(a, b).reduce(0) { $0 + $1.0 * $1.1 } }
if mode == "sweep" {
    let short = all.filter { items[$0].ids.count <= 128 }, long = all.filter { items[$0].ids.count > 128 }
    func timed(_ name: String, _ count: Int, _ run: () throws -> Void) throws {
        try run(); var t: [Double] = []
        for _ in 0..<3 { let s = Date(); try run(); t.append(Date().timeIntervalSince(s)) }
        t.sort(); print(String(format: "%-16@ %.3fs  %.2f ms/passage", name as NSString, t[1], t[1] * 1000 / Double(count)))
    }
    for b in [1, 4, 8, 16, 32] { try timed("128 batch\(b)", short.count) { _ = b == 1 ? try single(short, bucket: true) : try batched(short, bucket: true, batch: b) } }
    for b in [1, 2, 4, 8] { try timed("512 batch\(b)", long.count) { _ = b == 1 ? try single(long, bucket: true) : try batched(long, bucket: true, batch: b) } }
    exit(0)
}
let strategies: [(String, () throws -> [Int: [Float]])] = [
    ("single-512", { try single(all, bucket: false) }),
    ("single-128/512", { try single(all, bucket: true) }),
    ("batch4-512", { try batched(all, bucket: false, batch: 4) }),
    ("batch8-512", { try batched(all, bucket: false, batch: 8) }),
    ("batch8-128/512", { try batched(all, bucket: true, batch: 8) }),
    ("batch16-128/512", { try batched(all, bucket: true, batch: 16) }),
    ("2x single-512", { try concurrent(2) { try single($0, bucket: false) } }),
    ("2x single-128/512", { try concurrent(2) { try single($0, bucket: true) } }),
    ("2x batch8-128/512", { try concurrent(2) { try batched($0, bucket: true, batch: 8) } }),
    ("3x single-128/512", { try concurrent(3) { try single($0, bucket: true) } }),
]
for (name, run) in strategies {
    _ = try run()
    var times: [Double] = []
    var worst: Float = 1
    for _ in 0..<3 {
        let t = Date(); let r = try run(); times.append(Date().timeIntervalSince(t))
        worst = min(worst, all.map { cosine(r[$0]!, reference[$0]!) }.min()!)
    }
    times.sort()
    print(String(format: "%-20@ median %.3fs  %.1f passages/s  min-cos %.6f", name as NSString, times[1], Double(items.count) / times[1], worst))
}
