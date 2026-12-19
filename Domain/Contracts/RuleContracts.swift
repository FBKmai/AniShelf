import Foundation

protocol RuleCatalogProtocol: Sendable {
    func rules() async throws -> [DeclarativeRule]
    func preview(data: Data) async throws -> RuleImportPreview
    /// Validate again at the write boundary; a preview is not an authorization token.
    func importRule(_ rule: DeclarativeRule) async throws
    func setEnabled(_ enabled: Bool, sourceID: String) async throws
    func remove(sourceID: String) async throws
}
