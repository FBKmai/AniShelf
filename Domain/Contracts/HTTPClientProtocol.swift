import Foundation

struct HTTPResponseDTO: Sendable, Hashable, Codable, Identifiable {
    let statusCode: Int
    let url: URL
    let headers: [String: String]
    let data: Data
    var id: Self { self }
}

protocol SiteHTTPClientProtocol: Sendable {
    /// Enforce policy on the original URL and every redirect, before attaching credentials.
    func send(_ request: URLRequest, policy: RequestPolicy) async throws -> HTTPResponseDTO
}
