// Vendored, unchanged below this header, from git revision e11ae9c:
// apps/client-macos-swift/Sources/GdayMeetings/Core/SearchTermTokenizer.swift (tokenizer version 4).
// The app no longer contains keyword search; this copy keeps the experiment reproducible.

import Foundation
import NaturalLanguage

/// Turns passages and queries into the same normalized terms for the lexical (BM25) index.
/// The FTS5 table only splits on whitespace and punctuation, so all language-aware
/// segmentation happens here. Changing the output requires a new `version`.
final class SearchTermTokenizer {
    /// Stored with the term table; a change drops the table and backfills it.
    static let version = 4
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
    /// pairs still match. Duplicates are kept (term frequency).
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
        // Protected terms come first so a long passage reaching the cap keeps its identifiers.
        var terms = Array(identifiers.map(\.form).prefix(limit))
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
        terms.append(contentsOf: pairs.prefix(max(0, limit - terms.count)))
        return terms
    }

    /// Distinct query terms in first-seen order, capped so a pasted paragraph stays cheap.
    func queryTerms(_ text: String) -> [String] {
        var seen = Set<String>()
        return terms(text, limit: Self.passageLimit, isQuery: true).filter { seen.insert($0).inserted }
            .prefix(Self.queryLimit).map { $0 }
    }

    /// Each mark maps to its own private-use character. unicode61 keeps private-use characters
    /// inside a token, input text never contains them (`normalize` removes them), and the map is
    /// one-to-one, so a protected term equals no ordinary word and no other identifier.
    /// Hyphens and underscores are protected only inside email addresses.
    private static let identifierMarks: [Character: Character] = [
        "+": "\u{E001}", "#": "\u{E002}", ".": "\u{E003}", "@": "\u{E004}", "-": "\u{E005}", "_": "\u{E006}",
    ]

    /// Code names, versions and addresses (C++, C#, .NET, 2.26.4, name@example.com) lose their
    /// identity when FTS5 splits punctuation. Each gets one protected term that the whitespace
    /// tokenizer keeps whole. A run of ASCII letters, digits and the marks above that contains
    /// "@" is one address ("alice-smith@example.com"); otherwise hyphens and underscores end an
    /// identifier, so ".NET-based" yields ".NET".
    static func identifiers(_ text: String) -> [(range: Range<String.Index>, form: String)] {
        func isPart(_ character: Character) -> Bool {
            (character.isASCII && (character.isLetter || character.isNumber)) || identifierMarks[character] != nil
        }
        var found: [(range: Range<String.Index>, form: String)] = []
        func add(_ lower: String.Index, _ upper: String.Index) {
            var lower = lower
            var upper = upper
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
                found.append((lower..<upper, String(candidate.map { identifierMarks[$0] ?? $0 })))
            }
        }
        var index = text.startIndex
        while index < text.endIndex {
            guard isPart(text[index]) else {
                index = text.index(after: index)
                continue
            }
            var end = index
            while end < text.endIndex, isPart(text[end]) { end = text.index(after: end) }
            if text[index..<end].contains("@") {
                add(index, end)
            }
            else {
                var start = index
                for position in text[index..<end].indices where text[position] == "-" || text[position] == "_" {
                    add(start, position)
                    start = text.index(after: position)
                }
                add(start, end)
            }
            index = end
        }
        return found
    }

    /// True when FTS5 stores the term as one token, so its vocabulary row gives its frequency.
    static func isSingleToken(_ term: String) -> Bool {
        term.unicodeScalars.allSatisfy {
            CharacterSet.alphanumerics.contains($0) || $0.properties.generalCategory == .privateUse
        }
    }

    /// FTS5 MATCH expression: any term may match; quoting keeps terms literal.
    static func matchExpression(_ terms: [String]) -> String? {
        guard !terms.isEmpty else { return nil }
        return terms.map { "\"" + $0.replacingOccurrences(of: "\"", with: "\"\"") + "\"" }.joined(separator: " OR ")
    }

    /// NFKC folds compatibility forms (full-width letters, ligatures); the folding options
    /// remove case, diacritics and remaining width differences.
    /// Private-use characters are removed: protected identifier terms use them.
    static func normalize(_ text: String) -> String {
        var scalars = String.UnicodeScalarView()
        scalars.append(
            contentsOf: text.precomposedStringWithCompatibilityMapping.unicodeScalars.filter {
                $0.properties.generalCategory != .privateUse
            })
        return String(scalars).folding(
            options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
    }

    static func isHan(_ character: Character) -> Bool {
        character.unicodeScalars.count == 1 && character.unicodeScalars.first?.properties.isIdeographic == true
    }
}
