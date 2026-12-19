import Foundation
import XCTest
@testable import AniShelf

final class RuleEngineTests: XCTestCase {
    private let importer = KazumiAPIRuleImporter()

    private func fixture(base: String = "https://anime.example.org", mode: String = "api",
                         method: String = "GET", url: String = "/suggest?wd=@keyword&mid=1",
                         template: String = "/anime/@source.html", list: String = "$.info.rows[*]",
                         headers: [String: String] = [:], extras: [String: Any] = [:]) throws -> Data {
        var root: [String: Any] = [
            "name": "GiriGiriLove", "baseURL": base, "searchMode": mode,
            "searchApiConfig": [
                "request": ["method": method, "url": url, "headers": headers] as [String: Any],
                "response": ["listPath": list, "namePath": "$.name", "sourcePath": "$.id",
                             "sourceTemplate": template, "coverPath": "$.pic"]
            ] as [String: Any]
        ]
        root.merge(extras) { _, new in new }
        return try JSONSerialization.data(withJSONObject: root)
    }

    func testAPIConversionNormalizesQueryAndLimitsCapabilities() throws {
        let preview = importer.preview(data: try fixture(mode: "API", method: "get"))
        XCTAssertTrue(preview.isSafe, preview.rejectionReason ?? "")
        XCTAssertNil(preview.rejectionReason)
        XCTAssertEqual(preview.supportedCapabilities, .search)
        XCTAssertTrue(preview.unsupportedNotes.contains { $0.contains("仅支持搜索") && $0.contains("离线下载") })
        XCTAssertFalse(preview.rule.enabled)
        XCTAssertEqual(preview.rule.adapterType, .kazumiAPISubset)
        XCTAssertEqual(preview.rule.allowedHosts, ["anime.example.org"])
        XCTAssertEqual(preview.rule.capabilities, ["search"])
        XCTAssertNil(preview.rule.detailEndpoint)
        let search = try XCTUnwrap(preview.rule.searchEndpoint)
        XCTAssertEqual(search.method, "GET")
        XCTAssertEqual(search.pathOrURL, "/suggest")
        XCTAssertEqual(search.queryTemplate, ["wd": "{query}", "mid": "1"])
        XCTAssertEqual(search.listPath, "$.info.rows[*]")
        XCTAssertEqual(search.sourceTemplate, "/anime/{id}.html")
        let template = try XCTUnwrap(search.sourceTemplate)
        let url = try RuleValidator.sourceURL(template: template, id: "42", baseURL: preview.rule.baseURL)
        XCTAssertEqual(url.absoluteString, "https://anime.example.org/anime/42.html")
        XCTAssertThrowsError(try RuleValidator.sourceURL(template: template, id: "//evil.org", baseURL: preview.rule.baseURL))
    }

    func testMacCMSAPIConversion() throws {
        let data = Data(#"""
        {"name":"lzizy","baseURL":"https://cj.lziapi.com","searchMode":"api",
         "searchApiConfig":{"request":{"method":"GET","url":"https://cj.lziapi.com/api.php/provide/vod/",
                                        "params":{"ac":"detail","wd":"@keyword"}},
                            "response":{"listPath":"$.list[*]","namePath":"$.vod_name","sourcePath":"$.vod_id",
                                         "sourceTemplate":"https://cj.lziapi.com/detail/@source"}}}
        """#.utf8)
        let preview = importer.preview(data: data)
        XCTAssertTrue(preview.isSafe, preview.rejectionReason ?? "")
        XCTAssertEqual(preview.supportedCapabilities, .search)
        XCTAssertEqual(preview.rule.searchEndpoint?.namePath, "$.vod_name")
        XCTAssertEqual(preview.rule.searchEndpoint?.sourcePath, "$.vod_id")
        XCTAssertEqual(preview.rule.searchEndpoint?.sourceTemplate, "/detail/{id}")
        XCTAssertEqual(preview.rule.searchEndpoint?.queryTemplate["wd"], "{query}")
    }

    func testRejectsNonPublicSchemesHostsAndCredentials() throws {
        for address in ["http://example.org", "http://127.0.0.1", "http://192.168.1.1", "file:///tmp/foo",
                        "javascript:alert(1)", "https://user@anime.example.org", "https://localhost",
                        "https://dev.localhost", "https://127.0.0.1", "https://127.1", "https://0177.0.0.1",
                        "https://0x7f000001", "https://10.0.0.1", "https://192.168.1.1", "https://172.16.1.1",
                        "https://169.254.169.254", "https://[::1]", "https://[fe80::1]", "https://[fd00::1]",
                        "https://[::ffff:127.0.0.1]", "https://%31%32%37.0.0.1", "https://example.org:0"] {
            let preview = importer.preview(data: try fixture(base: address))
            XCTAssertFalse(preview.isSafe, address)
            XCTAssertEqual(preview.supportedCapabilities, [])
            XCTAssertNotNil(preview.rejectionReason)
            XCTAssertThrowsError(try RuleValidator.validate(preview.rule))
        }
    }

    func testRejectsUnsafeInstructionsAndTargets() throws {
        let headerValue = "ignored"
        let unsafe = try [
            fixture(method: "POST"), fixture(mode: "xpath"), fixture(list: "//a/@href"),
            fixture(extras: ["chapterResult": "//a"]), fixture(extras: ["js": "alert(1)"]),
            fixture(headers: ["aUtHoRiZaTiOn": headerValue]), fixture(headers: ["Cookie": headerValue]),
            fixture(url: "/q?wd=@keyword&x=Keychain"), fixture(url: "/q?wd=@keyword&x=%0d%0aCookie"),
            fixture(url: "https://other.example.org/q?wd=@keyword"), fixture(url: "https://127.0.0.1/q?wd=@keyword"),
            fixture(url: "https://anime.example.org:8443/q?wd=@keyword"), fixture(url: "//evil.org/q?wd=@keyword"),
            fixture(url: "/%2fevil.org/q?wd=@keyword"), fixture(url: "/q?wd=missing"),
            fixture(template: "javascript:@source"), fixture(template: "//evil.org/@source"),
            fixture(template: "https://other.example.org/@source"), fixture(template: "https://@source.example.org/"),
            fixture(template: "/play/@source?next=https://evil.org"), Data("invalid".utf8)
        ]
        for (index, data) in unsafe.enumerated() {
            let preview = importer.preview(data: data)
            XCTAssertFalse(preview.isSafe, "case \(index)")
            XCTAssertFalse(preview.rejectionReason?.isEmpty ?? true)
            XCTAssertEqual(preview.supportedCapabilities, [])
        }
    }

    func testDirectValidationCannotGrantCrossOriginAccess() throws {
        var rule = importer.preview(data: try fixture()).rule
        rule.allowedHosts.append("other.example.org")
        XCTAssertThrowsError(try RuleValidator.validate(rule))
        rule.apiBaseURL = "https://other.example.org"
        XCTAssertThrowsError(try RuleValidator.validate(rule))
        rule.apiBaseURL = nil
        rule.imageBaseURL = "https://other.example.org"
        XCTAssertThrowsError(try RuleValidator.validate(rule))
        rule.imageBaseURL = "https://192.168.1.1"
        rule.allowedHosts = ["anime.example.org", "192.168.1.1"]
        XCTAssertThrowsError(try RuleValidator.validate(rule))
    }

    func testJSONProjectionAndUnsupportedGrammar() throws {
        let data = Data(#"{"info":{"rows":[{"name":"a"},{"name":"b"}]},"list":[{"vod_name":"c"}]}"#.utf8)
        let rows = try SafeJSONPathEvaluator.evaluate("$.info.rows[*]", in: data)
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(try SafeJSONPathEvaluator.evaluate("$.info.rows[*].name", in: data) as? [String], ["a", "b"])
        let list = try SafeJSONPathEvaluator.evaluate("$.list[*]", in: data)
        XCTAssertEqual(list.count, 1)
        let row = try XCTUnwrap(list.first)
        XCTAssertEqual(try SafeJSONPathEvaluator.evaluate("$.vod_name", in: row) as? [String], ["c"])
        XCTAssertEqual(try SafeJSONPathEvaluator.evaluate("vod_name", in: row) as? [String], ["c"])
        XCTAssertTrue(try SafeJSONPathEvaluator.evaluate("$.missing[*]", in: data).isEmpty)
        for path in ["$..list", "$.list[0]", "$.list[?(@.x)]", "$.list[*].", "$.list.*", "$.", "", String(repeating: "x", count: 257)] {
            XCTAssertThrowsError(try SafeJSONPathEvaluator.evaluate(path, in: data), path)
        }
    }

    func testStaticHTMLOnlyExtractsSameOriginLinks() throws {
        func endpoint(_ selector: String) -> RuleEndpointConfig {
            RuleEndpointConfig(method: "GET", pathOrURL: "/search", queryTemplate: ["q": "{query}"],
                               listPath: selector, namePath: "title", sourcePath: "href", sourceTemplate: nil, coverPath: "data-src")
        }
        let html = Data(#"""
        <base href="https://evil.org/"><div class="result">
        <a title="A" href="/a"><img data-src="/poster.jpg"></a>
        <a href="/b">B<img data-src="//evil.org/x"></a>
        <a href="javascript:alert(1)">C</a><a href="https://evil.org/">D</a></div>
        """#.utf8)
        let base = "https://anime.example.org"
        let config = endpoint(".result a")
        let rows = try HTMLSelectorEvaluator.evaluate(html, endpoint: config, baseURL: base)
        XCTAssertEqual(rows.map(\.title), ["A", "B"])
        XCTAssertEqual(rows.first?.link.absoluteString, base + "/a")
        XCTAssertEqual(rows.first?.image?.absoluteString, base + "/poster.jpg")
        XCTAssertNil(rows.last?.image)
        XCTAssertThrowsError(try HTMLSelectorEvaluator.validate(endpoint("a:matches(.*)")))
        let huge = Data(count: HTMLSelectorEvaluator.maximumDocumentBytes + 1)
        XCTAssertThrowsError(try HTMLSelectorEvaluator.evaluate(huge, endpoint: config, baseURL: base))
    }

    @MainActor
    func testCatalogOverridesAreDurableAndGateCredentialsOnBothChanges() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let catalog = RuleCatalog(directory: directory)
        let original = try await catalog.rules()
        XCTAssertEqual(original.map(\.sourceID), ["girigirilove", "lzizy", "cyfz", "age", "yinghua_template"])
        let id = "age"
        try await catalog.setPriority(1, sourceID: id)
        let change = try await catalog.setBaseURL("https://new.example.org", sourceID: id)
        XCTAssertTrue(change.requiresCredentialReset)
        let reopened = RuleCatalog(directory: directory)
        let modified = try await reopened.rules()
        XCTAssertEqual(modified.first?.sourceID, id)
        XCTAssertEqual(modified.first?.allowedHosts, ["new.example.org"])
        XCTAssertEqual(modified.first?.enabled, false)
        do {
            try await reopened.setEnabled(true, sourceID: id)
            XCTFail("Cannot activate before clearing old credentials")
        } catch AppError.ruleRejected { }
        try await reopened.confirmCredentialReset(sourceID: id, baseURL: "https://new.example.org")
        try await reopened.setEnabled(true, sourceID: id)
        let same = try await reopened.setBaseURL("https://new.example.org:443/", sourceID: id)
        XCTAssertFalse(same.requiresCredentialReset)
        let enabled = try await reopened.rules()
        XCTAssertEqual(enabled.first?.enabled, true)
        let restored = try await reopened.restoreBuiltIn(sourceID: id)
        XCTAssertTrue(restored.requiresCredentialReset)
        let result = try await RuleCatalog(directory: directory).rules()
        XCTAssertEqual(result, original)
    }

    @MainActor
    func testImportRevalidationPersistenceAndRemoval() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let catalog = RuleCatalog(directory: directory)
        let data = try fixture()
        let preview = try await catalog.preview(data: data)
        XCTAssertTrue(preview.isSafe)
        var changed = preview.rule
        changed.baseURL = "https://localhost"
        do {
            try await catalog.importRule(changed)
            XCTFail("Must revalidate at write time")
        } catch AppError.ruleRejected { }
        try await catalog.importRule(preview.rule)
        let duplicate = try await catalog.preview(data: data)
        XCTAssertFalse(duplicate.isSafe)
        let reopened = RuleCatalog(directory: directory)
        try await reopened.setPriority(0, sourceID: "lzizy")
        let resets = try await reopened.restoreBuiltIns()
        XCTAssertTrue(resets.isEmpty)
        let merged = try await reopened.rules()
        XCTAssertEqual(merged.last, preview.rule)
        XCTAssertEqual(merged.first?.sourceID, "girigirilove")
        try await reopened.remove(sourceID: preview.rule.sourceID)
        let final = try await RuleCatalog(directory: directory).rules()
        XCTAssertEqual(final.count, 5)
    }
}
