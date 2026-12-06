// Runs the app's SearchTermTokenizer unchanged over JSON lines from standard input.
// Input lines: {"text": "...", "query": true|false}. Output lines: JSON arrays of terms,
// exactly as SemanticTermIndex stores passage terms or looks up query terms.
import Foundation

let tokenizer = SearchTermTokenizer()
struct Line: Decodable { let text: String; let query: Bool }
let decoder = JSONDecoder()
var output = FileHandle.standardOutput
while let raw = readLine(strippingNewline: true) {
    guard let line = try? decoder.decode(Line.self, from: Data(raw.utf8)) else {
        FileHandle.standardError.write("invalid line\n".data(using: .utf8)!)
        exit(1)
    }
    let terms = line.query ? tokenizer.queryTerms(line.text) : tokenizer.terms(line.text)
    let data = try JSONSerialization.data(withJSONObject: terms)
    output.write(data)
    output.write("\n".data(using: .utf8)!)
}
