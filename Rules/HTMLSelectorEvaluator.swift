import Foundation
import SwiftSoup

struct HTMLSelectorEvaluator: Sendable {
    struct Result: Sendable, Equatable {
        let title: String
        let link: URL
        let image: URL?
    }

    static let maximumDocumentBytes = 512 * 1024

    /// A short chain of descendant selectors, e.g. `.search-result a` or `div#results a.item`.
    /// No pseudo-selectors, regex attributes, escapes, or arbitrary attribute reads.
    static func validate(_ endpoint: RuleEndpointConfig) throws {
        let invalid = AppError.ruleRejected(reason: "仅支持简单静态 CSS 和标题、链接、图片属性。")
        guard let selector = endpoint.listPath, selector.utf8.count <= 128,
              endpoint.namePath == "title" || endpoint.namePath == "text",
              endpoint.sourcePath == "href", endpoint.sourceTemplate == nil,
              [nil, "src", "data-src", "data-original"].contains(endpoint.coverPath) else { throw invalid }
        let tokens = selector.split(separator: " ")
        guard (1...4).contains(tokens.count) else { throw invalid }
        for token in tokens {
            var needsName = true
            for (index, character) in token.enumerated() {
                if character == "#" || character == "." {
                    guard index == 0 || !needsName else { throw invalid }
                    needsName = true
                } else {
                    guard character.isASCII, character.isLetter || character == "_" || character == "-" ||
                            (!needsName && character.isNumber) else { throw invalid }
                    needsName = false
                }
            }
            guard !needsName else { throw invalid }
        }
    }

    static func evaluate(_ data: Data, endpoint: RuleEndpointConfig, baseURL: String) throws -> [Result] {
        try validate(endpoint)
        let origin = try RuleOrigin(baseURL)
        guard data.count <= maximumDocumentBytes, let html = String(data: data, encoding: .utf8),
              let selector = endpoint.listPath else {
            throw AppError.ruleRejected(reason: "HTML 超过大小限制或不是 UTF-8。")
        }
        // Ignore the document's <base> and never let it dictate the origin of extracted links.
        let document = try SwiftSoup.parse(html)
        var results: [Result] = []
        for row in try document.select(selector).prefix(500) {
            let href = try row.attr("href")
            guard let link = try? origin.resolve(href).url else { continue }
            var title = endpoint.namePath == "title" ? try row.attr("title") : ""
            if title.isEmpty { title = try row.text() }
            title = title.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty else { continue }
            var image: URL?
            if let key = endpoint.coverPath, let element = try row.select("img").first() {
                image = try? origin.resolve(element.attr(key)).url
            }
            results.append(Result(title: String(title.prefix(512)), link: link, image: image))
        }
        return results
    }
}
