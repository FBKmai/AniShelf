import Foundation
import XCTest
@testable import AniShelf

final class DirectFileEngineTests: XCTestCase {
    private let mp4 = Data("\0\0\0\u{14}ftypisom\0\0\0\u{1}mp42".utf8)

    private func sandbox() throws -> URL {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        return root
    }

    private func response(_ status: Int = 200, _ headers: [String: String] = [:]) throws -> HTTPURLResponse {
        try XCTUnwrap(HTTPURLResponse(url: URL(string: "https://cdn.example.org/file.mp4")!,
                                     statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers))
    }

    func testValidMP4IsMovedAndExcludedFromBackup() throws {
        let root = try sandbox()
        let file = root.appending(path: "input.part")
        try mp4.write(to: file)
        let result = try DirectFileValidator(root: root).validateAndMove(
            file, response: response(200, ["Content-Type": "video/mp4", "Content-Length": "20"]),
            canonicalAnimeID: "work", episodeID: ["ep"], assetID: UUID())
        let destination = root.appending(path: result.relativeLocation)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertEqual(result.sizeBytes, Int64(mp4.count))
        XCTAssertEqual(try Data(contentsOf: destination), mp4)
        XCTAssertEqual(try destination.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
    }

    func testUnsafeNamesNeverBecomePathComponentsAndCollisionCannotReplaceAsset() throws {
        let root = try sandbox()
        let file = root.appending(path: "input.part")
        let id = UUID()
        func move() throws -> String {
            try DirectFileValidator(root: root).validateAndMove(
                file, response: response(), canonicalAnimeID: "../a:b?x=1#片名",
                episodeID: ["/source", "a\\b", "..", "第/1集:*?"], assetID: id).relativeLocation
        }
        try mp4.write(to: file)
        let path = try move()
        let parts = path.components(separatedBy: "/")
        XCTAssertEqual(parts.count, 4)
        XCTAssertEqual(parts.first, "OfflineMedia")
        XCTAssertEqual(parts.last, "\(id.uuidString).mp4")
        for part in parts.dropFirst().dropLast() {
            XCTAssertEqual(part.count, 64)
            XCTAssertTrue(part.allSatisfy(\.isHexDigit))
        }
        try (mp4 + Data([1])).write(to: file)
        XCTAssertThrowsError(try move())
        XCTAssertEqual(try Data(contentsOf: root.appending(path: path)), mp4)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
    }

    func testHTMLDisguisedAsMP4AndInvalidResponsesAreCorrupted() throws {
        let root = try sandbox()
        let file = root.appending(path: "episode.mp4")
        let validator = DirectFileValidator(root: root)
        let cases: [(Data, HTTPURLResponse)] = [
            (Data("<!DOCTYPE html><html>verify</html>".utf8), try response(200, ["Content-Type": "video/mp4"])),
            (mp4, try response(200, ["Content-Type": "TEXT/HTML; charset=utf-8"])),
            (Data(), try response()), (mp4, try response(403)),
            (mp4, try response(200, ["Content-Length": "21"])),
            (mp4, try response(206)),
            (mp4, try response(206, ["Content-Range": "bytes 10-19/21"])),
            (mp4, try response(206, ["Content-Range": "bytes 10-19/20", "Content-Length": "20"]))
        ]
        for (data, response) in cases {
            try data.write(to: file)
            XCTAssertThrowsError(try validator.validateAndMove(file, response: response, canonicalAnimeID: "a",
                                                              episodeID: ["1"], assetID: UUID())) { error in
                guard case AppError.corruptedAsset = error else { return XCTFail("Unexpected error: \(error)") }
            }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appending(path: "OfflineMedia").path))
    }

    func testRangeUsesAssembledSizeAndRequiresMatchingETag() throws {
        let root = try sandbox()
        let file = root.appending(path: "range.part")
        try mp4.write(to: file)
        let http = try response(206, ["Content-Range": "bytes 8-19/20", "Content-Length": "12", "ETag": "\"v2\""])
        let validator = DirectFileValidator(root: root)
        XCTAssertThrowsError(try validator.validateAndMove(file, response: http, expectedETag: "\"v1\"",
                                                          canonicalAnimeID: "a", episodeID: ["1"], assetID: UUID()))
        let result = try validator.validateAndMove(file, response: http, expectedETag: "\"v2\"",
                                                   canonicalAnimeID: "a", episodeID: ["1"], assetID: UUID())
        XCTAssertEqual(result.sizeBytes, 20)
    }

    func testResumeDataIsProtectedAndRemovalIsIdempotent() throws {
        let root = try sandbox()
        let store = ResumeDataStore(root: root)
        let id = UUID()
        let file = root.appending(path: "ResumeData/\(id.uuidString).resume")
        let data = Data([0, 1, 2, 255])
        XCTAssertNil(try store.load(for: id))
        try store.save(data, for: id)
        XCTAssertEqual(try ResumeDataStore(root: root).load(for: id), data)
        XCTAssertEqual(try file.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
        #if !targetEnvironment(simulator)
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        XCTAssertEqual(attributes[.protectionKey] as? FileProtectionType, .completeUntilFirstUserAuthentication)
        #endif
        try store.remove(for: id)
        try store.remove(for: id)
        XCTAssertNil(try store.load(for: id))
    }

    func testRestoreAndCancelPausedJobWithoutNetwork() async throws {
        let root = try sandbox()
        let store = ResumeDataStore(root: root)
        let episode = SourceEpisodeReference(sourceID: "example", sourceAnimeID: "42", routeID: "a",
                                             episodeID: "1", episodeNumber: 1, title: "第一集",
                                             rawURL: "", isDirectMedia: true)
        let request = DownloadRequest(jobID: UUID(), canonicalAnimeID: "work", animeTitle: "示例", coverURL: nil,
                                      sourceID: "example", sourceName: "示例", routeID: "a", routeName: "a",
                                      episodeRef: episode, createdAt: Date())
        let policy = RequestPolicy(allowedHosts: ["cdn.example.org"], referer: nil, origin: nil,
                                   userAgent: nil, cookieScope: nil, timeoutSeconds: 30)
        let ticket = MediaTicket(id: UUID(), episodeRef: episode, kind: .mp4,
                                 url: URL(string: "https://cdn.example.org/file.mp4")!, expiresAt: nil,
                                 requestPolicy: policy, sessionScope: nil, offlineCapability: .directFile)
        let job = try DirectFileJob(request: request, ticket: ticket)
        try store.saveJob(job)
        try store.save(Data([1, 2, 3]), for: job.id)
        // An unrelated malformed checkpoint must not abort restoration of all engines.
        let invalid = root.appending(path: "ResumeData/\(UUID().uuidString).job")
        try Data("{".utf8).write(to: invalid)
        let engine = DirectFileDownloadEngine(configuration: .ephemeral, root: root)
        let handles = try await engine.restoreTransfers()
        let handle = try XCTUnwrap(handles[job.id])
        XCTAssertEqual(handle.id, job.id)
        let checkpoint = await engine.currentHandle(for: job.id)
        XCTAssertEqual(checkpoint, handle)
        XCTAssertNil(handle.systemTaskIdentifier)
        try await engine.cancel(handle)
        XCTAssertNil(try store.load(for: job.id))
        XCTAssertTrue(try store.loadJobs().isEmpty)
        let remaining = try await engine.reconcile()
        XCTAssertTrue(remaining.isEmpty)
    }

    func testDelegateTakesOwnershipBeforeReturningAndOrdersBackgroundDrain() async throws {
        let root = try sandbox()
        let delegate = FileDownloadSessionDelegate(root: root)
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let task = session.downloadTask(with: URL(string: "https://cdn.example.org/file.mp4")!)
        let id = UUID()
        task.taskDescription = id.uuidString
        let file = root.appending(path: "temporary")
        try mp4.write(to: file)
        delegate.urlSession(session, downloadTask: task, didFinishDownloadingTo: file)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        let data = Data([7, 8])
        let error = NSError(domain: NSURLErrorDomain, code: NSURLErrorNetworkConnectionLost,
                            userInfo: [NSURLSessionDownloadTaskResumeData: data])
        delegate.urlSession(session, task: task, didCompleteWithError: error)
        delegate.urlSessionDidFinishEvents(forBackgroundURLSession: session)
        var iterator = delegate.events.makeAsyncIterator()
        guard case let .staged(key, .success(url))? = await iterator.next() else { return XCTFail("Missing staged file") }
        XCTAssertEqual(key.jobID, id)
        XCTAssertEqual(url.deletingLastPathComponent().lastPathComponent, "DownloadStaging")
        XCTAssertEqual(try Data(contentsOf: url), mp4)
        guard case let .complete(_, _, _, checkpoint)? = await iterator.next() else { return XCTFail("Missing completion") }
        XCTAssertEqual(checkpoint, data)
        guard case .drained? = await iterator.next() else { return XCTFail("Missing drain") }
    }
}
