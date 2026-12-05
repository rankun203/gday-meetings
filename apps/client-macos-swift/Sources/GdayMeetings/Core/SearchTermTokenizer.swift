import Foundation
import NaturalLanguage

/// Turns passages and queries into the same normalized terms for the lexical (BM25) index.
/// The FTS5 table only splits on whitespace and punctuation, so all language-aware
/// segmentation happens here. Changing the output requires a new `version`.
final class SearchTermTokenizer {
    /// Stored with the term table; a change drops the table and backfills it.
    static let version = 2
    static let passageLimit = 4096
    static let queryLimit = 64

    private let words = NLTokenizer(unit: .word)
    private let hanWords: NLTokenizer = {
        let tokenizer = NLTokenizer(unit: .word)
        tokenizer.setLanguage(.simplifiedChinese)
        return tokenizer
    }()

    /// Word tokens plus overlapping two-character pairs for each Han run. The word
    /// tokenizer can split a Chinese name differently in a passage and a query; the
    /// pairs still match. Order follows the text, duplicates are kept (term frequency).
    func terms(_ text: String, limit: Int = SearchTermTokenizer.passageLimit) -> [String] {
        terms(text, limit: limit, isQuery: false)
    }

    /// Passages index an identifier both as its split words and its protected form, so a
    /// query for "c" still finds "C++". A query uses only the protected form, so "C++"
    /// matches exactly and not every "c".
    private func terms(_ text: String, limit: Int, isQuery: Bool) -> [String] {
        var normalized = Self.normalize(text)
        guard !normalized.isEmpty, limit > 0 else { return [] }
        let identifiers = Self.identifiers(normalized)
        if isQuery {
            for identifier in identifiers.reversed() {
                normalized.replaceSubrange(identifier.range, with: " ")
            }
        }
        var terms: [String] = []
        // Han text is segmented apart from Latin text: inside mixed-language text the word
        // tokenizer can skip a Han run entirely. Punctuation and spaces stay with the current
        // segment, so a Chinese sentence is one tokenizer call.
        var segment = ""
        var segmentIsHan = false
        func flush() {
            defer { segment = "" }
            guard !segment.isEmpty, terms.count < limit else { return }
            let tokenizer = segmentIsHan ? hanWords : words
            tokenizer.string = segment
            tokenizer.enumerateTokens(in: segment.startIndex..<segment.endIndex) { range, _ in
                let word = segment[range]
                // Tokens without letters or digits (stray symbols) carry no lexical evidence.
                if word.unicodeScalars.contains(where: { CharacterSet.alphanumerics.contains($0) }) {
                    terms.append(String(word))
                }
                return terms.count < limit
            }
        }
        var run: [Character] = []
        var pairs: [String] = []
        func endRun() {
            for start in 0..<max(0, run.count - 1) { pairs.append(String(run[start...start + 1])) }
            run.removeAll(keepingCapacity: true)
        }
        for character in normalized {
            let isHan = Self.isHan(character)
            if isHan {
                run.append(character)
            }
            else {
                endRun()
            }
            if isHan != segmentIsHan, isHan || character.isLetter || character.isNumber {
                flush()
                segmentIsHan = isHan
            }
            segment.append(character)
        }
        flush()
        endRun()
        terms.append(contentsOf: identifiers.map(\.form).prefix(max(0, limit - terms.count)))
        terms.append(contentsOf: pairs.prefix(max(0, limit - terms.count)))
        return terms
    }

    /// Distinct query terms in first-seen order, capped so a pasted paragraph stays cheap.
    func queryTerms(_ text: String) -> [String] {
        var seen = Set<String>()
        return terms(text, limit: Self.passageLimit, isQuery: true).filter { seen.insert($0).inserted }
            .prefix(Self.queryLimit).map { $0 }
    }

    private static let identifierMarks: [Character: String] = [
        "+": "plus", "#": "sharp", ".": "dot", "@": "at", "-": "dash", "_": "underscore",
    ]

    /// Code names, versions and addresses (C++, C#, .NET, 2.26.4, name@example.com) lose their
    /// identity when FTS5 splits punctuation. Each gets one protected term with the marks
    /// spelled out ("cplusplus", "2dot26dot4"), which the whitespace tokenizer keeps whole.
    static func identifiers(_ text: String) -> [(range: Range<String.Index>, form: String)] {
        func isPart(_ character: Character) -> Bool {
            (character.isASCII && (character.isLetter || character.isNumber)) || identifierMarks[character] != nil
        }
        var found: [(range: Range<String.Index>, form: String)] = []
        var index = text.startIndex
        while index < text.endIndex {
            guard isPart(text[index]) else {
                index = text.index(after: index)
                continue
            }
            var end = index
            while end < text.endIndex, isPart(text[end]) { end = text.index(after: end) }
            var lower = index
            var upper = end
            // Sentence punctuation around a word is not part of it; a leading dot before a
            // letter is (".net"), and trailing "+" or "#" is ("c++", "c#").
            while lower < upper, identifierMarks[text[lower]] != nil {
                let next = text.index(after: lower)
                if text[lower] == ".", next < upper, text[next].isLetter { break }
                lower = next
            }
            while lower < upper {
                let last = text[text.index(before: upper)]
                guard identifierMarks[last] != nil, last != "+", last != "#" else { break }
                upper = text.index(before: upper)
            }
            let candidate = text[lower..<upper]
            if candidate.contains(where: { $0.isLetter || $0.isNumber }),
                candidate.contains(where: { "+#.@".contains($0) })
            {
                let form = candidate.map { identifierMarks[$0] ?? String($0) }.joined()
                found.append((lower..<upper, form))
            }
            index = end
        }
        return found
    }

    /// FTS5 MATCH expression: any term may match; quoting keeps terms literal.
    static func matchExpression(_ terms: [String]) -> String? {
        guard !terms.isEmpty else { return nil }
        return terms.map { "\"" + $0.replacingOccurrences(of: "\"", with: "\"\"") + "\"" }.joined(separator: " OR ")
    }

    /// NFKC folds compatibility forms (full-width letters, ligatures); the folding options
    /// remove case, diacritics and remaining width differences.
    static func normalize(_ text: String) -> String {
        text.precomposedStringWithCompatibilityMapping.folding(
            options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
    }

    static func isHan(_ character: Character) -> Bool {
        character.unicodeScalars.count == 1 && character.unicodeScalars.first?.properties.isIdeographic == true
    }
}
