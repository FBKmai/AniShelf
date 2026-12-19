import Foundation
import XCTest
@testable import AniShelf

final class RuleSecurityIntegrationTests: XCTestCase {
    func testKazumiImportRequiresExplicitEnableAndSearchesThroughPersistedRule() async throws {
        let directory = temporaryRuleDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let catalog = RuleCatalog(directory: directory)
        let data = kazumiRule()
        let preview = try await catalog.preview(data: data)
        XCTAssertEqual(preview, KazumiAPIRuleImporter().preview(data: data))
        XCTAssertTrue(preview.isSafe, preview.rejectionReason ?? "Rejected Kazumi API rule")
        XCTAssertEqual(preview.supportedCapabilities, .search)
        XCTAssertEqual(preview.rule.adapterType, .kazumiAPISubset)
        XCTAssertFalse(try RuleValidator.validate(preview.rule).requiresCredentialReset)
        let id = preview.rule.sourceID
        try await catalog.importRule(preview.rule)
        let imported = try await catalog.rules()
        XCTAssertEqual(imported.first { $0.sourceID == id }?.enabled, false)
        try await catalog.setEnabled(true, sourceID: id)
        let reloaded = try await RuleCatalog(directory: directory).rules()
        let rule = try XCTUnwrap(reloaded.first { $0.sourceID == id })
        let query = "脑洞学生会+OVA&pg=9"
        let client = IntegrationHTTP { request, policy in
            let url = try XCTUnwrap(request.url)
            let components = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
            XCTAssertEqual(request.httpMethod, "GET")
            XCTAssertNil(request.httpBody)
            XCTAssertFalse(request.httpShouldHandleCookies)
            XCTAssertNil(policy.cookieScope)
            XCTAssertEqual(policy.allowedHosts, ["catalog.example.org"])
            XCTAssertEqual(url.host, "catalog.example.org")
            XCTAssertEqual(url.path, "/api/search")
            XCTAssertEqual(components.queryItems?.count, 2)
            XCTAssertTrue(components.queryItems?.contains(URLQueryItem(name: "wd", value: query)) == true)
            XCTAssertTrue(components.queryItems?.contains(URLQueryItem(name: "pg", value: "1")) == true)
            XCTAssertTrue(components.percentEncodedQuery?.contains("%2B") == true)
            let body = #"""
            {"data":{"items":[{"id":27203,"title":"学生会也有洞！","image":"/images/27203.jpg"},
                            {"id":"https://other.example.org/1","title":"跨域结果"}]}}
            """#
            return HTTPResponseDTO(statusCode: 200, url: url, headers: [:], data: Data(body.utf8))
        }
        let source = try DeclarativeAPISource(rule: rule, client: client)
        XCTAssertEqual(source.descriptor.capabilities, .search)
        let result = try await source.search(query: query, cursor: nil)
        XCTAssertEqual(result.items.map(\.title), ["学生会也有洞！"])
        let hit = try XCTUnwrap(result.items.first)
        XCTAssertEqual(hit.id, [id, "27203"])
        XCTAssertEqual(hit.reference.detailURL?.absoluteString, "https://catalog.example.org/vod/27203")
        XCTAssertEqual(hit.coverURL?.absoluteString, "https://catalog.example.org/images/27203.jpg")
    }

    func testPrivateOriginsPostXPathAndJavaScriptNeverBecomeImportable() async throws {
        let directory = temporaryRuleDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let catalog = RuleCatalog(directory: directory)
        let before = try await catalog.rules()
        let valid = try await catalog.preview(data: kazumiRule())
        XCTAssertTrue(valid.isSafe)
        let cases: [(String, Data)] = [
            ("loopback", kazumiRule(host: "127.0.0.1")),
            ("private LAN", kazumiRule(host: "192.168.1.10")),
            ("link-local", kazumiRule(host: "169.254.169.254")),
            ("private endpoint", kazumiRule(path: "https://10.0.0.1/search")),
            ("POST", kazumiRule(method: "POST")),
            ("XPath mode", kazumiRule(mode: "xpath")),
            ("embedded XPath", kazumiRule(searchList: "//div/a")),
            ("JavaScript", kazumiRule(template: "javascript:alert(@source)")),
            ("script expression", kazumiRule(namePath: "eval(title)"))
        ]
        for (name, data) in cases {
            let preview = try await catalog.preview(data: data)
            XCTAssertFalse(preview.isSafe, name)
            XCTAssertNotNil(preview.rejectionReason, name)
            XCTAssertTrue(preview.supportedCapabilities.isEmpty, name)
            do {
                try await catalog.importRule(preview.rule)
                XCTFail("Rejected preview was importable: \(name)")
            } catch AppError.ruleRejected {}
        }

        // A caller could skip preview entirely or mutate the converted rule before import.
        var tampered = valid.rule
        tampered.baseURL = "https://192.168.1.10"
        tampered.allowedHosts = ["192.168.1.10"]
        XCTAssertThrowsError(try RuleValidator.validate(tampered))
        do {
            try await catalog.importRule(tampered)
            XCTFail("Catalog accepted a private origin without preview")
        } catch AppError.ruleRejected {}
        let offline = IntegrationHTTP { _, _ in throw URLError(.notConnectedToInternet) }
        XCTAssertThrowsError(try DeclarativeAPISource(rule: tampered, client: offline))
        let after = try await RuleCatalog(directory: directory).rules()
        XCTAssertEqual(after, before)
    }

    func testDomainChangePersistsCredentialResetGateUntilCurrentOriginIsAcknowledged() async throws {
        let directory = temporaryRuleDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let catalog = RuleCatalog(directory: directory)
        let preview = try await catalog.preview(data: kazumiRule())
        let id = preview.rule.sourceID
        try await catalog.importRule(preview.rule)
        try await catalog.setEnabled(true, sourceID: id)
        let unchanged = try await catalog.setBaseURL(preview.rule.baseURL, sourceID: id)
        XCTAssertFalse(unchanged.requiresCredentialReset)
        let newBase = "https://new.example.org"
        let changed = try await catalog.setBaseURL(newBase, sourceID: id)
        XCTAssertTrue(changed.requiresCredentialReset)

        let reopened = RuleCatalog(directory: directory)
        let pending = try await reopened.requiresCredentialReset(sourceID: id)
        XCTAssertTrue(pending)
        let rules = try await reopened.rules()
        let disabled = try XCTUnwrap(rules.first { $0.sourceID == id })
        XCTAssertFalse(disabled.enabled)
        XCTAssertEqual(disabled.allowedHosts, ["new.example.org"])
        XCTAssertTrue(try RuleValidator.validate(disabled, previous: preview.rule).requiresCredentialReset)
        do {
            try await reopened.confirmCredentialReset(sourceID: id, baseURL: preview.rule.baseURL)
            XCTFail("A stale acknowledgement must not release the gate")
        } catch AppError.ruleRejected {}
        do {
            try await reopened.setEnabled(true, sourceID: id)
            XCTFail("The changed origin was enabled before credential reset")
        } catch AppError.ruleRejected {}
        try await reopened.confirmCredentialReset(sourceID: id, baseURL: newBase)
        try await reopened.setEnabled(true, sourceID: id)
        let cleared = try await reopened.requiresCredentialReset(sourceID: id)
        let enabled = try await reopened.rules()
        XCTAssertFalse(cleared)
        XCTAssertEqual(enabled.first { $0.sourceID == id }?.enabled, true)
    }
}

private func temporaryRuleDirectory() -> URL {
    FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
}

private func kazumiRule(host: String = "catalog.example.org", path: String = "/api/search",
                        method: String = "GET", mode: String = "api", searchList: String = "",
                        template: String = "/vod/@source", namePath: String = "title") -> Data {
    let json = #"""
    {"name":"离线目录","baseURL":"https://\#(host)","searchMode":"\#(mode)","searchList":"\#(searchList)",
     "searchApiConfig":{
       "request":{"method":"\#(method)","url":"\#(path)","params":{"wd":"@keyword","pg":"@page"}},
       "response":{"type":"json","listPath":"$.data.items[*]","namePath":"\#(namePath)",
                   "sourcePath":"id","sourceTemplate":"\#(template)","coverPath":"image"}}}
    """#
    return Data(json.utf8)
}
