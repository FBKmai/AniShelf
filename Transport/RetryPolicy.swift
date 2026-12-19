import Foundation

struct RetryPolicy: Sendable {
    private let maximumRetries = 1
    // Do not shorten a server's requested delay. Return long waits to the caller as 429.
    private let maximumInlineWait: TimeInterval = 60

    func delay(for request: URLRequest, retries: Int, response: HTTPURLResponse) -> TimeInterval? {
        guard canRetry(request, retries: retries) else { return nil }
        switch response.statusCode {
        case 500...599:
            return backoff(retries)
        case 429:
            guard let header = response.value(forHTTPHeaderField: "Retry-After"),
                  let seconds = Self.retryAfter(header), seconds <= maximumInlineWait else { return nil }
            return seconds
        default:
            return nil
        }
    }

    func delay(for request: URLRequest, retries: Int, error: URLError) -> TimeInterval? {
        guard canRetry(request, retries: retries) else { return nil }
        switch error.code {
        case .timedOut, .networkConnectionLost, .cannotConnectToHost, .dnsLookupFailed, .cannotFindHost:
            return backoff(retries)
        default:
            return nil
        }
    }

    private func canRetry(_ request: URLRequest, retries: Int) -> Bool {
        let method = request.httpMethod ?? "GET"
        return retries < maximumRetries && (method == "GET" || method == "HEAD") &&
            request.httpBodyStream == nil
    }

    private func backoff(_ retries: Int) -> TimeInterval {
        0.5 * pow(2.0, Double(retries))
    }

    static func retryAfter(_ value: String, now: Date = Date()) -> TimeInterval? {
        let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if text.utf8.allSatisfy({ (48...57).contains($0) }) {
            return UInt64(text).map { TimeInterval($0) }
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.isLenient = false
        for format in ["EEE, dd MMM yyyy HH:mm:ss 'GMT'", "EEEE, dd-MMM-yy HH:mm:ss 'GMT'",
                       "EEE MMM d HH:mm:ss yyyy"] {
            formatter.dateFormat = format
            if let date = formatter.date(from: text) {
                return max(0, date.timeIntervalSince(now))
            }
        }
        return nil
    }
}
