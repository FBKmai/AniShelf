import Foundation
import Observation

enum ShellRoute: Hashable, Sendable {
    case work(UUID)
    case aggregatedGroup(String)
    case sourceDetail(SourceAnimeReference, canonicalID: String, title: String)
}

/// Owned once per window by the scene, never by a tab or a layout branch.
@MainActor
@Observable
final class SceneRouter {
    var selectedTab: AppTab = .library {
        didSet { updateSelection(from: navigationPath.last) }
    }
    var selectedWorkID: UUID?
    var selectedAggregatedGroupID: String?
    var selectedEpisodeID: String?
    var selectedSourceID: String?
    var selectedRouteID: String?
    var searchQuery = ""
    var searchResults: [AggregatedAnimeGroup] = []
    var selectedDownloadEpisodeIDs: Set<String> = []
    var isPlayerPresented = false
    var isMiniPlayerVisible = false
    var activeChallenge: ChallengeRequest?
    var scrollAnchorID: String?
    var showInspector = false
    private(set) var layoutMode: DuoLayoutMode = .compactSingleColumn

    // TabView can keep inactive stacks alive. Each stack must read and write its own path.
    private var paths: [AppTab: [ShellRoute]] = [:]
    var navigationPath: [ShellRoute] {
        get { path(for: selectedTab) }
        set { setPath(newValue, for: selectedTab) }
    }

    func path(for tab: AppTab) -> [ShellRoute] {
        paths[tab] ?? []
    }

    func setPath(_ path: [ShellRoute], for tab: AppTab) {
        paths[tab] = path
        guard tab == selectedTab else { return }
        updateSelection(from: path.last)
    }

    func setStackPath(_ path: [ShellRoute], for tab: AppTab, split: Bool) {
        // SwiftUI can echo the empty master path when a detail moves to the second pane.
        if split {
            if let route = path.last { setPath([route], for: tab) }
        } else {
            setPath(path, for: tab)
        }
    }

    private func updateSelection(from route: ShellRoute?) {
        switch route {
        case .work(let id): selectedWorkID = id
        case .aggregatedGroup(let id): selectedAggregatedGroupID = id
        case .sourceDetail(let reference, let canonicalID, _):
            selectedSourceID = reference.sourceID
            selectedAggregatedGroupID = canonicalID
        case nil: break
        }
    }

    func selectTab(_ tab: AppTab) {
        selectedTab = tab
    }

    func openDetail(_ route: ShellRoute) {
        guard navigationPath.last != route else { return }
        // A new master selection replaces the detail; folding alone never edits history.
        if layoutMode == .compactSingleColumn {
            navigationPath.append(route)
        } else {
            navigationPath = [route]
        }
    }

    func openPlayer(episodeID: String, sourceID: String, routeID: String) {
        selectedEpisodeID = episodeID
        selectedSourceID = sourceID
        selectedRouteID = routeID
        isMiniPlayerVisible = false
        isPlayerPresented = true
    }

    func minimizePlayer() {
        isPlayerPresented = false
        isMiniPlayerVisible = true
    }

    func expandPlayer() {
        isMiniPlayerVisible = false
        isPlayerPresented = true
    }

    func dismissPlayer() {
        isPlayerPresented = false
        isMiniPlayerVisible = false
    }

    func toggleDownloadEpisode(_ episodeID: String) {
        if !selectedDownloadEpisodeIDs.insert(episodeID).inserted {
            selectedDownloadEpisodeIDs.remove(episodeID)
        }
    }

    func handleLayoutChange(_ mode: DuoLayoutMode) {
        layoutMode = mode
    }
}
