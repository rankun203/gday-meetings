import Foundation

/// Which failed model requests the agent loop sends again, and how long it waits first.
/// A transient failure reports a passing condition at the provider or on the network; sending
/// the same request again usually succeeds. Rejections, cancellation and the time limit never retry.
enum AgentRetry {
    /// Timeout, conflict, rate limit and server statuses.
    static let transientStatuses: Set<Int> = [408, 409, 429, 500, 502, 503, 504]
    /// Stream error codes for a passing provider condition, as the Responses API reports them.
    static let transientCodes: Set<String> = ["server_error", "rate_limit_exceeded"]
    /// A dropped or timed-out connection. Offline and unknown hosts need the person's attention.
    static let transientNetworkErrors: Set<URLError.Code> = [.networkConnectionLost, .timedOut, .cannotConnectToHost]

    static func isTransient(_ error: Error) -> Bool {
        switch error {
        case AgentModelError.httpStatus(let code, _, _): transientStatuses.contains(code)
        case AgentModelError.providerFailed(let code, _): code.map(transientCodes.contains) ?? false
        case AgentModelError.streamEnded: true
        case let error as URLError: transientNetworkErrors.contains(error.code)
        default: false
        }
    }

    /// The wait before retry `retry` (1-based): the provider's `Retry-After`, else `base`
    /// doubling per retry.
    static func delay(after error: Error, retry: Int, base: Duration) -> Duration {
        if case AgentModelError.httpStatus(_, _, let requested?) = error { return requested }
        return base * (1 << max(0, retry - 1))
    }

    /// An error response may have been billed only when the provider started a reply; a status
    /// error such as 429 or 503 has no reply to bill.
    static func mayHaveBilled(_ error: Error) -> Bool {
        if case AgentModelError.httpStatus = error { return false }
        return true
    }

    /// `retry-after-ms` (milliseconds), else `Retry-After` in seconds or as an HTTP date.
    static func retryAfter(seconds: String?, milliseconds: String?, now: Date = .now) -> Duration? {
        if let value = milliseconds.flatMap({ Double($0.trimmingCharacters(in: .whitespaces)) }), value >= 0 {
            return .milliseconds(value)
        }
        guard let text = seconds?.trimmingCharacters(in: .whitespaces), !text.isEmpty else { return nil }
        if let value = Double(text) { return value >= 0 ? .milliseconds(value * 1000) : nil }
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.timeZone = TimeZone(identifier: "GMT")
        format.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        guard let date = format.date(from: text) else { return nil }
        return .milliseconds(max(0, date.timeIntervalSince(now)) * 1000)
    }

    /// A short, content-free name for a failure, for logs and the trace, such as `HTTP 503`.
    static func kind(_ error: Error) -> String {
        switch error {
        case AgentModelError.httpStatus(let code, _, _): "HTTP \(code)"
        case AgentModelError.providerFailed(let code, _): "provider error \(code ?? "unknown")"
        case AgentModelError.streamEnded: "stream ended early"
        case AgentModelError.toolsRejected(let code, _): "tools rejected (HTTP \(code))"
        case let error as URLError: "URLError \(error.code.rawValue)"
        default: String(describing: type(of: error))
        }
    }
}
