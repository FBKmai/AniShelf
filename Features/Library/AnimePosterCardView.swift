import SwiftUI

/// Size from the local grid proposal, not the window (or the other half of a fold).
@MainActor
struct PosterGrid<Content: View>: View {
    @ScaledMetric(relativeTo: .subheadline) private var minimumWidth: CGFloat = 120
    private let content: Content

    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    var body: some View {
        let column = GridItem(.adaptive(minimum: min(196, max(120, minimumWidth)), maximum: 200),
                              spacing: 12, alignment: .top)
        LazyVGrid(columns: [column], spacing: 18) { content }
    }
}

@MainActor
struct AnimePosterCardView: View {
    let work: LibraryWorkDTO
    let covers: CoverCache
    let sizeBytes: Int64
    let status: LibraryWatchStatus?
    let isSelected: Bool
    let open: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            AnimePoster(url: work.coverRemoteURL, title: work.title, work: work, covers: covers, open: open)
                .posterSelection(isSelected)
            Button(action: open) {
                VStack(alignment: .leading, spacing: 5) {
                    Text(work.title).font(.subheadline.weight(.semibold))
                    FlowLayout(spacing: 4) {
                        if work.hasMissingAssets {
                            Label("缺失", systemImage: "exclamationmark.triangle.fill")
                                .fontWeight(.semibold).foregroundStyle(.orange)
                        }
                        Label("已下载 \(work.downloadedEpisodeCount) 集", systemImage: "arrow.down.circle.fill")
                        Text(StorageManager.formattedBytes(sizeBytes)).monospacedDigit()
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    Text(work.sourceIDs.isEmpty ? "本地" : work.sourceIDs.joined(separator: " · "))
                        .font(.caption).foregroundStyle(.secondary)
                    ProgressView(value: status?.fraction ?? 0)
                        .accessibilityLabel("作品观看进度")
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(isSelected ? .isSelected : [])
        }
        .frame(maxWidth: 200, alignment: .topLeading)
    }
}

extension View {
    func posterSelection(_ selected: Bool) -> some View {
        overlay {
            if selected {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color.accentColor, lineWidth: 3)
                    .allowsHitTesting(false)
            }
        }
    }
}

extension EnvironmentValues {
    @Entry var posterCache: CoverCache? = nil
}

/// Scope both the image and the retry state to the current selection, including a
/// replacement cover for the same work. A URL change must not reuse a manual retry.
@MainActor
struct AnimePoster: View {
    let url: URL?
    let title: String
    var work: LibraryWorkDTO? = nil
    var covers: CoverCache? = nil
    var open: (() -> Void)? = nil
    @Environment(\.posterCache) private var sharedCache

    private struct Source: Hashable {
        let url: URL?
        let workID: UUID?
        let localPath: String?
    }

    var body: some View {
        PosterSurface(url: url, title: title, workID: work?.id, cache: covers ?? sharedCache, open: open)
            .id(Source(url: url, workID: work?.id, localPath: work?.coverLocalPath))
    }
}

@MainActor
private struct PosterSurface: View {
    let url: URL?
    let title: String
    let workID: UUID?
    let cache: CoverCache?
    let open: (() -> Void)?
    @State private var attempt = 0
    @State private var phase: Phase = .loading

    private enum Phase {
        case loading, retryRequested, missing, failed, ready(CGImage)
    }

    var body: some View {
        // The rectangle alone participates in layout. Neither image dimensions nor
        // an error label can widen the grid cell or change its height after loading.
        Rectangle()
            .fill(Color.secondary.opacity(0.09))
            .aspectRatio(2.0 / 3.0, contentMode: .fit)
            .overlay {
                switch phase {
                case .failed:
                    retryButton
                default:
                    if let open {
                        Button(action: open) {
                            artwork.frame(maxWidth: .infinity, maxHeight: .infinity).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityHidden(true) // Adjacent title button exposes this action.
                    } else {
                        artwork.accessibilityHidden(true)
                    }
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .task(id: attempt) { await load() }
    }

    @ViewBuilder private var artwork: some View {
        switch phase {
        case .ready(let image):
            Image(decorative: image, scale: 1).resizable().scaledToFit()
        case .loading, .retryRequested:
            ProgressView().controlSize(.small)
        case .missing, .failed:
            ZStack {
                LinearGradient(colors: [.indigo.opacity(0.17), .purple.opacity(0.06)],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
                Text(title.isEmpty ? "番" : String(title.prefix(1)))
                    .font(.title.bold()).minimumScaleFactor(0.5).foregroundStyle(.secondary)
            }
        }
    }

    private var retryButton: some View {
        Button {
            phase = .retryRequested
            attempt += 1
        } label: {
            ViewThatFits {
                VStack(spacing: 6) {
                    Image(systemName: "photo").font(.title2).foregroundStyle(.secondary)
                    Label("重试封面", systemImage: "arrow.clockwise")
                }
                VStack(spacing: 4) {
                    Image(systemName: "arrow.clockwise")
                    Text("重试")
                }
                Image(systemName: "arrow.clockwise")
            }
            .font(.caption.bold())
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .accessibilityLabel("\(title)封面加载失败，重试")
    }

    private func load() async {
        guard let cache, workID != nil || url != nil else {
            phase = .missing
            return
        }
        if case .ready = phase { return }
        let manual: Bool
        if case .retryRequested = phase { manual = true } else { manual = false }
        phase = .loading
        do {
            let image: CGImage
            if let workID, !manual {
                // LibraryService warms the disk cache asynchronously. Recheck once,
                // without initiating a remote request on a cold offline read.
                do {
                    image = try await cache.image(workID: workID)
                } catch {
                    guard url != nil else { throw error }
                    try await Task.sleep(for: .seconds(1))
                    image = try await cache.image(workID: workID)
                }
            } else {
                image = try await cache.image(workID: workID, remoteURL: url)
            }
            guard !Task.isCancelled else { return }
            phase = .ready(image)
        } catch {
            guard !Task.isCancelled else { return }
            phase = url == nil ? .missing : .failed
        }
    }
}
