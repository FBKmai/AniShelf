import XCTest
@testable import AniShelf

final class DomainSmokeTests: XCTestCase {
    func testBundledRulesDecodeAndHaveDistinctIdentifiers() throws {
        let bundle = Bundle(for: AppDelegate.self)
        let names = ["girigirilove", "lzizy", "cyfz", "age", "yinghua_template"]
        for name in names {
            let url = try XCTUnwrap(bundle.url(forResource: name, withExtension: "json"))
            let rule = try JSONDecoder().decode(DeclarativeRule.self, from: Data(contentsOf: url))
            XCTAssertEqual(rule.id, name)
            XCTAssertEqual(rule.enabled, ["girigirilove", "lzizy"].contains(name))
        }
    }

    func testReferenceIdentityIsIndependentOfURLAndScopedToSource() {
        let first = SourceAnimeReference(sourceID: "a", sourceAnimeID: "1", detailURL: nil)
        let updated = SourceAnimeReference(sourceID: "a", sourceAnimeID: "1",
                                           detailURL: URL(string: "https://example.org/1"))
        let other = SourceAnimeReference(sourceID: "b", sourceAnimeID: "1", detailURL: nil)
        XCTAssertEqual(first.id, updated.id)
        XCTAssertNotEqual(first.id, other.id)
    }
}
