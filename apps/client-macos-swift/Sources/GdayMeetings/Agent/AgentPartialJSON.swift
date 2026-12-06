import Foundation

/// Reads JSON that is still streaming, such as tool-call arguments the model is writing.
/// Complete values are kept; an unfinished string value is kept with `cut` at its end, so a
/// caller can show partial text but ignore partial identifiers such as citation labels.
enum AgentPartialJSON {
    /// Ends a string the stream hasn't finished. A private-use character never sent by models.
    static let cut = "\u{E000}"

    static func parse(_ text: String) -> AgentJSON? {
        if let complete = AgentJSON.parse(text) { return complete }
        return close(text).flatMap(AgentJSON.parse)
    }

    /// Whether a parsed string is complete, and its text without the mark.
    static func text(_ value: AgentJSON?) -> (text: String, complete: Bool)? {
        guard let string = value?.stringValue else { return nil }
        return string.hasSuffix(cut) ? (String(string.dropLast(cut.count)), false) : (string, true)
    }

    private enum Frame {
        case object(expectsKey: Bool)
        case array
    }

    /// The longest prefix that is valid once its open containers are closed.
    static func close(_ text: String) -> String? {
        let scalars = Array(text.unicodeScalars)
        var stack: [Frame] = []
        // The end of the last complete value, with the containers open at that point.
        var safe: (end: Int, stack: [Frame])?
        var inString = false
        var stringIsKey = false
        // -1: after a backslash; 1...4: hex digits of \u still to come.
        var escape = 0
        var escapeStart = 0
        var token: Int?

        func valueEnded(_ end: Int) { safe = (end, stack) }
        func endToken(_ end: Int) {
            guard token != nil else { return }
            token = nil
            valueEnded(end)
        }

        for (index, scalar) in scalars.enumerated() {
            if inString {
                if escape == -1 {
                    escape = scalar == "u" ? 4 : 0
                }
                else if escape > 0 {
                    escape -= 1
                }
                else if scalar == "\\" {
                    escape = -1
                    escapeStart = index
                }
                else if scalar == "\"" {
                    inString = false
                    if !stringIsKey { valueEnded(index + 1) }
                }
                continue
            }
            switch scalar {
            case "{":
                stack.append(.object(expectsKey: true))
                valueEnded(index + 1)
            case "[":
                stack.append(.array)
                valueEnded(index + 1)
            case "}", "]":
                endToken(index)
                guard !stack.isEmpty else { return nil }
                stack.removeLast()
                valueEnded(index + 1)
            case "\"":
                endToken(index)
                inString = true
                if case .object(true)? = stack.last {
                    stringIsKey = true
                }
                else {
                    stringIsKey = false
                }
            case ":":
                endToken(index)
                if case .object? = stack.last { stack[stack.count - 1] = .object(expectsKey: false) }
            case ",":
                endToken(index)
                if case .object? = stack.last { stack[stack.count - 1] = .object(expectsKey: true) }
            case " ", "\n", "\r", "\t":
                endToken(index)
            default:
                if token == nil { token = index }
            }
        }

        func closers(_ frames: [Frame]) -> String {
            frames.reversed().map {
                if case .array = $0 {
                    "]"
                }
                else {
                    "}"
                }
            }.joined()
        }
        var prefix = String.UnicodeScalarView()
        if inString, !stringIsKey {
            // Keep the partial text, without an unfinished escape.
            prefix.append(contentsOf: scalars[..<(escape == 0 ? scalars.count : escapeStart)])
            return String(prefix) + cut + "\"" + closers(stack)
        }
        guard let safe else { return nil }
        prefix.append(contentsOf: scalars[..<safe.end])
        return String(prefix) + closers(safe.stack)
    }
}
