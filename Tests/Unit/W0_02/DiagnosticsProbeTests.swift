#if DEBUG
import Foundation
import SwiftData
import XCTest
@testable import AniShelf

final class DiagnosticsProbeTests: XCTestCase {
    func testTwentyConcurrentWritesReadBackFromFreshModelActor() async throws {
        let configuration = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: ProbeWorkRecord.self, configurations: configuration)
        let store = ProbeModelStore(modelContainer: container)
        let expected = (0..<20).map { ProbeWorkDTO(sequence: $0, title: "作品 \($0)") }

        try await withThrowingTaskGroup(of: Void.self) { group in
            for work in expected {
                group.addTask { try await store.write(work) }
            }
            try await group.waitForAll()
        }

        let reader = ProbeModelStore(modelContainer: container)
        let actual = try await reader.readAll()
        XCTAssertEqual(actual.count, 20)
        XCTAssertEqual(actual, expected)
    }

    func testSwiftDataProbeRestoresTwentyDTOsInNewContainer() async {
        let report = await SwiftDataConcurrencyProbe().run(writeCount: 20)
        XCTAssertEqual(report.probeName, "SwiftDataConcurrencyProbe")
        XCTAssertTrue(report.passed, report.detail)
        XCTAssertTrue(report.detail.contains("20"))
        XCTAssertGreaterThanOrEqual(report.measuredDurationMs, 0)
    }

    func testHLSReportRoundTripsAllFieldsWithoutNetwork() async throws {
        let start = Date()
        let report = await NativeHLSDownloadProbe().run(source: .simulated(.init(
            isReachable: true, hasAssetCache: true, isPlayableOffline: true
        )))
        XCTAssertEqual(report.probeName, "NativeHLSDownloadProbe")
        XCTAssertTrue(report.passed, report.detail)
        XCTAssertTrue(report.detail.contains("AVAssetCache=true"))
        XCTAssertTrue(report.detail.contains("isPlayableOffline=true"))
        XCTAssertGreaterThanOrEqual(report.measuredDurationMs, 0)
        XCTAssertGreaterThanOrEqual(report.timestamp, start)
        XCTAssertLessThanOrEqual(report.timestamp, Date())

        let data = try JSONEncoder().encode(report)
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(Set(fields.keys), ["probeName", "passed", "detail", "measuredDurationMs", "timestamp"])
        XCTAssertEqual(try JSONDecoder().decode(ProbeReport.self, from: data), report)
    }

    func testHLSRejectsUnreachablePlaylistAndInvalidOfflineState() async {
        let probe = NativeHLSDownloadProbe()
        let failures: [NativeHLSDownloadProbe.ManifestMetadata] = [
            .init(isReachable: false, hasAssetCache: true, isPlayableOffline: true),
            .init(isReachable: true, hasAssetCache: true, isPlayableOffline: false),
            .init(isReachable: true, hasAssetCache: false, isPlayableOffline: true)
        ]
        for fixture in failures {
            let report = await probe.run(source: .simulated(fixture))
            XCTAssertFalse(report.passed, report.detail)
        }
        let missing = await probe.run(source: .simulated(
            .init(isReachable: true, hasAssetCache: false, isPlayableOffline: false), requiresCache: true
        ))
        XCTAssertFalse(missing.passed, missing.detail)
    }

    func testRunnerReturnsBothReportsForUncachedRemoteManifest() async {
        let reports = await DiagnosticsRunner().run(hlsSource: .simulated(.init(
            isReachable: true, hasAssetCache: false, isPlayableOffline: false
        )))
        XCTAssertEqual(reports.map(\.probeName), ["NativeHLSDownloadProbe", "SwiftDataConcurrencyProbe"])
        for report in reports { XCTAssertTrue(report.passed, report.detail) }
    }
}
#endif
