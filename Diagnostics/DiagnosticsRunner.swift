#if DEBUG
struct DiagnosticsRunner: Sendable {
    func run(hlsSource: NativeHLSDownloadProbe.Source) async -> [ProbeReport] {
        async let hls = NativeHLSDownloadProbe().run(source: hlsSource)
        async let swiftData = SwiftDataConcurrencyProbe().run()
        return await [hls, swiftData]
    }
}
#endif
