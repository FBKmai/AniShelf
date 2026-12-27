import AVFoundation
import Foundation
import XCTest
@testable import AniShelf

final class NativeHLSEngineTests: XCTestCase {
    private func request() -> DownloadRequest {
        let ref = SourceEpisodeReference(sourceID: "source", sourceAnimeID: "series", routeID: "route",
                                         episodeID: "special", episodeNumber: 2.5, title: "第 2.5 集 · 番外",
                                         rawURL: "https://media.example.org/private.m3u8", isDirectMedia: true)
        return DownloadRequest(jobID: UUID(), canonicalAnimeID: "work", animeTitle: "作品", coverURL: nil,
                               sourceID: ref.sourceID, sourceName: "来源", routeID: ref.routeID, routeName: "线路",
                               episodeRef: ref, createdAt: Date(timeIntervalSince1970: 1_700_000_000))
    }

    private func sandbox() throws -> (HLSAssetValidator, URL) {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let library = root.appending(path: "Library", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        return (HLSAssetValidator(root: root), library.appending(path: "episode.movpkg", directoryHint: .isDirectory))
    }

    private func assertCorrupted(_ url: URL, validator: HLSAssetValidator,
                                 file: StaticString = #filePath, line: UInt = #line) async {
        do {
            _ = try await validator.validate(url, metadata: HLSTaskMetadata(request: request()))
            XCTFail("An invalid package must never become an offline descriptor", file: file, line: line)
        } catch AppError.corruptedAsset { }
          catch { XCTFail("Unexpected error: \(error)", file: file, line: line) }
    }

    func testMissingAndEmptyPackageFailValidation() async throws {
        let (validator, package) = try sandbox()
        await assertCorrupted(package, validator: validator)
        try FileManager.default.createDirectory(at: package, withIntermediateDirectories: false)
        XCTAssertEqual(try validator.allocatedBytes(at: package), 0)
        await assertCorrupted(package, validator: validator)
        try Data().write(to: package.appending(path: "empty"))
        await assertCorrupted(package, validator: validator)
    }

    func testNonemptyUnplayablePackageIsRejectedInPlace() async throws {
        let (validator, package) = try sandbox()
        let folder = package.appending(path: "video", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let segment = folder.appending(path: "part.ts")
        let bytes = Data(repeating: 0x47, count: 8192)
        try bytes.write(to: segment)
        let values = try segment.resourceValues(forKeys: [.totalFileAllocatedSizeKey, .fileAllocatedSizeKey])
        let allocated = Int64(values.totalFileAllocatedSize ?? values.fileAllocatedSize ?? bytes.count)
        XCTAssertGreaterThan(allocated, 0)
        XCTAssertEqual(try validator.allocatedBytes(at: package), allocated)
        XCTAssertEqual(try validator.relativeLocation(of: package), "Library/episode.movpkg")
        await assertCorrupted(package, validator: validator)
        XCTAssertEqual(try Data(contentsOf: segment), bytes)
        XCTAssertThrowsError(try validator.relativeLocation(of: package.deletingLastPathComponent()
            .deletingLastPathComponent().appending(path: "outside.movpkg")))
    }

    func testTaskDescriptionRoundTripDoesNotIncludeMediaURL() throws {
        let request = request()
        var metadata = HLSTaskMetadata(request: request)
        let initial = try metadata.encoded()
        XCTAssertEqual(HLSTaskMetadata.decode(initial), metadata)
        XCTAssertFalse(initial.contains("private.m3u8"))
        metadata.relativeLocation = "Library/Media/episode.movpkg"
        let recovered = try XCTUnwrap(HLSTaskMetadata.decode(try metadata.encoded()))
        XCTAssertEqual(recovered, metadata)
        XCTAssertEqual(recovered.jobID, request.jobID)
        XCTAssertEqual(recovered.episodeTitle, request.episodeRef.title)
        XCTAssertEqual(recovered.handle(taskID: 42), TransferHandle(id: request.jobID, engineKind: .nativeHLS,
                                                                  systemTaskIdentifier: 42, createdAt: request.createdAt))
        XCTAssertNil(HLSTaskMetadata.decode(nil))
        XCTAssertNil(HLSTaskMetadata.decode("{}"))
        XCTAssertNil(HLSTaskMetadata.decode("not JSON"))
    }

    func testProgressClampsAndDoesNotCountOverlapsTwice() {
        func range(_ start: Int64, _ length: Int64) -> CMTimeRange {
            CMTimeRange(start: CMTime(value: start, timescale: 1), duration: CMTime(value: length, timescale: 1))
        }
        let expected = range(10, 100)
        let progress = AssetDownloadSessionDelegate.progress(loaded:expected:)
        XCTAssertEqual(progress([], expected), 0)
        XCTAssertEqual(progress([range(10, 0)], expected), 0)
        XCTAssertEqual(progress([range(10, 50)], expected), 0.5)
        XCTAssertEqual(progress([range(35, 25), range(0, 50)], expected), 0.5)
        XCTAssertEqual(progress([range(10, 120)], expected), 1)
        XCTAssertEqual(progress([range(10, 5)], range(10, 0)), 0)
        XCTAssertEqual(progress([.invalid], expected), 0)
        XCTAssertEqual(progress([expected], .invalid), 0)
    }

    func testNonHLSTicketIsRejectedBeforeOpeningBackgroundSession() async throws {
        let request = request()
        let policy = RequestPolicy(allowedHosts: ["media.example.org"], referer: nil, origin: nil,
                                   userAgent: nil, cookieScope: nil, timeoutSeconds: 20)
        let engine = NativeHLSDownloadEngine()
        let kinds: [MediaKind] = [.mp4, .webOnly, .unsupported]
        for kind in kinds {
            let ticket = MediaTicket(id: UUID(), episodeRef: request.episodeRef, kind: kind,
                                     url: try XCTUnwrap(URL(string: request.episodeRef.rawURL)), expiresAt: nil,
                                     requestPolicy: policy, sessionScope: nil, offlineCapability: .nativeHLS)
            do {
                _ = try await engine.start(request: request, ticket: ticket)
                XCTFail("A non-HLS ticket must not start a transfer")
            } catch AppError.offlineNotSupported { }
        }
    }

    func testHLSProgressUsesSegmentMetricsWhenParentReportsZeroWithoutDoubleCounting() async throws {
        let engine = NativeHLSDownloadEngine()
        let metadata = HLSTaskMetadata(request: request())
        let stream = await engine.events()
        await engine.receive(.segmentBytes(9, metadata, 282_000))
        await engine.receive(.segmentBytes(9, metadata, 279_180))
        await engine.receive(.progress(9, metadata, fraction: 0.09, received: 0, expected: nil))
        await engine.receive(.progress(9, metadata, fraction: 0.10, received: 600_000, expected: nil))
        await engine.receive(.complete(9, metadata, .cancelled))
        await engine.receive(.progress(10, metadata, fraction: 0.01, received: 0, expected: nil))
        var events = stream.makeAsyncIterator()
        guard case .progress(_, 0.09, 561_180, nil)? = await events.next(),
              case .progress(_, 0.10, 600_000, nil)? = await events.next(),
              case .failed(_, .cancelled)? = await events.next(),
              case .progress(_, 0.01, 0, nil)? = await events.next() else {
            return XCTFail("Unexpected byte counts or stale progress on a new task")
        }
    }

    func testFullProgressAndSuccessfulTransportCannotReplacePackageValidation() async {
        let engine = NativeHLSDownloadEngine()
        let metadata = HLSTaskMetadata(request: request())
        let stream = await engine.events()
        var events = stream.makeAsyncIterator()
        await engine.receive(.progress(9, metadata, fraction: 1, received: 512, expected: 512))
        await engine.receive(.complete(9, metadata, nil))
        guard case let .progress(id, fraction, _, _)? = await events.next() else {
            return XCTFail("Expected progress only")
        }
        XCTAssertEqual(id, metadata.jobID)
        XCTAssertEqual(fraction, 1)
        guard case .stateChanged(_, .verifying, _)? = await events.next(),
              case .failed(_, .corruptedAsset)? = await events.next() else {
            return XCTFail("A successful transfer without a package must fail verification")
        }
    }

    @MainActor
    func testEarlyDrainSurvivesUnrelatedSessionAndCompletesOnMainActor() async {
        let engine = NativeHLSDownloadEngine()
        await engine.receive(.drained)
        let bridge: any BackgroundTransferEngine = engine
        @MainActor final class Counter { var calls = 0 }
        let counter = Counter()
        await bridge.handleBackgroundSessionEvents(identifier: "other.session") { counter.calls += 1 }
        XCTAssertEqual(counter.calls, 1)
        await bridge.handleBackgroundSessionEvents(identifier: NativeHLSDownloadEngine.backgroundIdentifier) {
            MainActor.assertIsolated()
            counter.calls += 1
        }
        XCTAssertEqual(counter.calls, 2)
    }

    func testWrappedTransferErrorsPreserveNetworkRecoveryAndRedactPrivateDetails() {
        func classify(_ cause: NSError) -> AppError {
            let inner = NSError(domain: "CoreMediaErrorDomain", code: -12889, userInfo: [NSUnderlyingErrorKey: cause])
            let outer = NSError(domain: AVFoundationErrorDomain, code: -11800, userInfo: [NSUnderlyingErrorKey: inner])
            return AssetDownloadSessionDelegate.transferError(outer, sourceID: "girigirilove")
        }
        XCTAssertEqual(classify(URLError(.timedOut) as NSError), .sourceTimeout(sourceID: "girigirilove"))
        XCTAssertEqual(classify(URLError(.networkConnectionLost) as NSError), .networkUnavailable)
        XCTAssertEqual(classify(URLError(.backgroundSessionWasDisconnected) as NSError), .networkUnavailable)
        let failure = classify(NSError(domain: "CoreMediaErrorDomain", code: -1001,
                                       userInfo: [NSLocalizedDescriptionKey: "https://example.org/private-playlist.m3u8"]))
        XCTAssertEqual(failure, .hlsTransferFailed(code: -11800, underlyingCode: -1001))
        XCTAssertFalse(failure.localizedDescription.contains("private-playlist"))
    }

    func testDelegateDistinguishesCancellationNetworkFailureAndSuccessfulDrain() async throws {
        let delegate = AssetDownloadSessionDelegate(validator: HLSAssetValidator())
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let metadata = HLSTaskMetadata(request: request())
        let task = session.dataTask(with: try XCTUnwrap(URL(string: "https://media.example.org/")))
        task.taskDescription = try metadata.encoded() // Never resume: no network or background entitlement required.
        var events = delegate.events.makeAsyncIterator()
        delegate.urlSession(session, task: task, didCompleteWithError: URLError(.cancelled))
        delegate.urlSession(session, task: task, didCompleteWithError: URLError(.networkConnectionLost))
        delegate.urlSession(session, task: task, didCompleteWithError: nil)
        delegate.urlSessionDidFinishEvents(forBackgroundURLSession: session)
        let outcomes: [AppError?] = [.cancelled, .networkUnavailable, nil]
        for expected in outcomes {
            guard case let .complete(taskID, decoded, error)? = await events.next() else {
                return XCTFail("Expected completion before drain")
            }
            XCTAssertEqual(taskID, task.taskIdentifier)
            XCTAssertEqual(decoded, metadata)
            XCTAssertEqual(error, expected)
        }
        guard case .drained? = await events.next() else { return XCTFail("Missing background drain") }
    }
}
