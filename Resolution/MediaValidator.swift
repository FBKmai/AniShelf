import Foundation

struct MediaValidator: Sendable {
    let client: any SiteHTTPClientProtocol

    func validate(_ ticket: MediaTicket) async throws -> MediaTicket {
        try Task.checkCancellation()
        if let expiry = ticket.expiresAt, expiry <= Date() { throw AppError.mediaURLExpired }
        let sourceID = ticket.episodeRef.sourceID
        if let scope = ticket.requestPolicy.cookieScope {
            guard scope.sourceID == sourceID, ticket.sessionScope == nil || ticket.sessionScope == scope else {
                throw AppError.permissionDenied(sourceID: sourceID)
            }
        }
        let hosts = HostValidator(allowedHosts: ticket.requestPolicy.allowedHosts)
        try hosts.validate(ticket.url)
        if ticket.offlineCapability == .requiresVerification {
            throw AppError.verificationRequired(sourceID: sourceID, url: ticket.url)
        }

        let capability: OfflineCapability
        var manifests: [DirectManifest] = []
        switch ticket.kind {
        case .webOnly, .unsupported:
            // A known player page is not a failed native-media probe.
            capability = OfflineCapabilityEvaluator.evaluate(ticket)
        case .mp4:
            let response = try await probe(ticket.url, ticket: ticket, range: true)
            guard Self.isMP4(response.data) else { throw AppError.unsupportedMedia(reason: "Missing MP4 ftyp") }
            capability = OfflineCapabilityEvaluator.evaluate(ticket, response: response)
        case .hls:
            capability = try await validateHLS(ticket, manifests: &manifests)
        }
        return MediaTicket(id: ticket.id, episodeRef: ticket.episodeRef, kind: ticket.kind, url: ticket.url,
                           expiresAt: ticket.expiresAt, requestPolicy: ticket.requestPolicy,
                           sessionScope: ticket.sessionScope, offlineCapability: capability,
                           directManifests: manifests.isEmpty ? nil : manifests)
    }

    private func validateHLS(_ ticket: MediaTicket, manifests: inout [DirectManifest]) async throws -> OfflineCapability {
        var response = try await probe(ticket.url, ticket: ticket)
        let root = response
        var mediaURL = ticket.url
        var inspection = try inspect(response)
        if let variant = inspection.preferredVariantURL {
            // A session key on the master applies even when the child contains no key tag.
            if inspection.encryption != .none { return .unsupported }
            mediaURL = variant
            response = try await probe(variant, ticket: ticket)
            inspection = try inspect(response)
        }
        guard let segment = inspection.firstSegmentURL else {
            throw AppError.unsupportedMedia(reason: "Expected a media playlist after one variant")
        }
        // Do not fetch keys, or mistake encrypted payloads for corrupt plaintext.
        guard inspection.encryption == .none, !inspection.isLive else { return .unsupported }
        if ticket.requestPolicy.prefersDirect {
            if mediaURL != ticket.url {
                manifests.append(DirectManifest(requestURL: ticket.url, responseURL: root.url, data: root.data))
            }
            manifests.append(DirectManifest(requestURL: mediaURL, responseURL: response.url, data: response.data))
        }
        let sample = try await probe(segment, ticket: ticket, range: true)
        let box = Self.boxType(sample.data)
        let isFragment = Self.isMP4(sample.data) || box == "styp" || box == "moof"
        let isTS = sample.data.first == 0x47 && !sample.data.starts(with: "GIF8".utf8)
        let valid: Bool
        switch segment.pathExtension.lowercased() {
        case "ts": valid = isTS
        case "mp4", "m4s": valid = isFragment
        default: valid = isTS || isFragment
        }
        guard valid else { throw AppError.unsupportedMedia(reason: "Invalid first HLS segment") }
        return OfflineCapabilityEvaluator.evaluate(ticket, response: response, inspection: inspection)
    }

    private func inspect(_ response: HTTPResponseDTO) throws -> HLSInspectionResult {
        guard let text = String(data: response.data, encoding: .utf8) else {
            throw AppError.unsupportedMedia(reason: "Non-UTF-8 playlist")
        }
        let result = HLSPlaylistInspector.inspect(text, baseURL: response.url)
        guard !result.isHTMLOrInvalid else { throw AppError.unsupportedMedia(reason: "Invalid M3U8") }
        return result
    }

    private func probe(_ url: URL, ticket: MediaTicket, range: Bool = false) async throws -> HTTPResponseDTO {
        try Task.checkCancellation()
        var policy = ticket.requestPolicy
        policy.maximumResponseBytes = range ? 32 : 2_097_152
        let hosts = HostValidator(allowedHosts: policy.allowedHosts)
        try hosts.validate(url)
        if policy.prefersDirect, !HostValidator.sameOrigin(url, ticket.url) {
            throw AppError.ruleRejected(reason: "直连资源不可跨域")
        }
        var request = URLRequest(url: url, timeoutInterval: policy.timeoutSeconds)
        request.httpMethod = "GET"
        if range { request.setValue("bytes=0-31", forHTTPHeaderField: "Range") }
        let response = try await client.send(request, policy: policy)
        try Task.checkCancellation()
        try hosts.validate(response.url)
        let sourceID = ticket.episodeRef.sourceID
        if sourceID == LziSource.defaultDescriptor.id { try LziSource.checkAvailability(response) }
        if response.statusCode == 401 { throw AppError.sessionExpired(sourceID: sourceID) }
        if response.requiresMediaVerification {
            throw AppError.verificationRequired(sourceID: sourceID, url: response.url)
        }
        guard (200..<300).contains(response.statusCode) else {
            throw AppError.sourceUnavailable(sourceID: sourceID, reason: "Media HTTP \(response.statusCode)")
        }
        guard !response.mediaContentType.hasPrefix("image/"), !response.data.isEmpty else {
            throw AppError.unsupportedMedia(reason: "Image or empty media response")
        }
        return response
    }

    private static func boxType(_ data: Data) -> String {
        String(decoding: data.dropFirst(4).prefix(4), as: UTF8.self)
    }

    private static func isMP4(_ data: Data) -> Bool {
        guard boxType(data) == "ftyp" else { return false }
        // HEIF and AVIF images use the same ISO base media box header.
        let brand = String(decoding: data.dropFirst(8).prefix(4), as: UTF8.self)
        return !["avif", "avis", "heic", "heix", "hevc", "hevx", "mif1", "msf1"].contains(brand)
    }
}
