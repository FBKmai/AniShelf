import SwiftUI

@MainActor
struct AnimePosterCardView: View {
    let work: LibraryWorkDTO
    let covers: CoverCache
    let sizeBytes: Int64
    let status: LibraryWatchStatus?
    let isSelected: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            LibraryCover(work: work, covers: covers)
                .overlay(alignment: .bottomLeading) {
                    Label("已下载 \(work.downloadedEpisodeCount) 集", systemImage: "arrow.down.circle.fill")
                        .font(.caption.weight(.medium))
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                        .padding(.horizontal, 8).padding(.vertical, 5)
                        .foregroundStyle(.white)
                        .background(.black.opacity(0.72), in: Capsule())
                        .padding(6)
                }
                .overlay(alignment: .topTrailing) {
                    if work.hasMissingAssets {
                        Label("缺失", systemImage: "exclamationmark.triangle.fill")
                            .font(.caption.bold())
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                            .padding(.horizontal, 7).padding(.vertical, 4)
                            .foregroundStyle(.black)
                            .background(.yellow, in: Capsule())
                            .padding(6)
                    }
                }
                .overlay {
                    if isSelected {
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .strokeBorder(Color.accentColor, lineWidth: 3)
                    }
                }
            Text(work.title)
                .font(.subheadline.weight(.semibold))
                .lineLimit(2, reservesSpace: true)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 4) {
                    source.lineLimit(1)
                    Spacer(minLength: 4)
                    size.lineLimit(1)
                }
                VStack(alignment: .leading, spacing: 3) {
                    source.lineLimit(1)
                    size.lineLimit(1)
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            ProgressView(value: status?.fraction ?? 0)
                .accessibilityLabel("作品观看进度")
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private var source: some View {
        Label(work.sourceIDs.isEmpty ? "本地" : work.sourceIDs.joined(separator: " · "),
              systemImage: "antenna.radiowaves.left.and.right")
    }

    private var size: some View {
        Text(StorageManager.formattedBytes(sizeBytes)).monospacedDigit()
    }
}

/// The service warms remote covers. This view only reads the persistent cache, even offline.
@MainActor
struct LibraryCover: View {
    let work: LibraryWorkDTO
    let covers: CoverCache
    @State private var image: CGImage?

    var body: some View {
        Rectangle()
            .fill(LinearGradient(colors: [.indigo, .purple, .pink], startPoint: .topLeading, endPoint: .bottomTrailing))
            .aspectRatio(2.0 / 3.0, contentMode: .fit)
            .overlay {
                if let image {
                    Image(decorative: image, scale: 1)
                        .resizable()
                        .scaledToFill()
                } else {
                    ZStack {
                        Image(systemName: "sparkles.rectangle.stack.fill")
                            .resizable().scaledToFit()
                            .foregroundStyle(.white.opacity(0.16))
                            .rotationEffect(.degrees(-15))
                        Text(String(work.title.prefix(1)))
                            .font(.largeTitle.bold().width(.expanded))
                            .foregroundStyle(.white)
                            .shadow(radius: 5)
                    }
                    .padding()
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .accessibilityHidden(true)
            .task(id: work) {
                image = nil
                let cached = try? await covers.image(workID: work.id)
                guard !Task.isCancelled else { return }
                image = cached
            }
    }
}
