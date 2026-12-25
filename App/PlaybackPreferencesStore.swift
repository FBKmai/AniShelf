import Foundation
import Observation

/// Shared playback preferences persisted in UserDefaults (`playbackPreferences.v1`).
/// Pass `defaults: nil` in isolated / UI-testing runs to remain strictly in-memory.
@MainActor
@Observable
final class PlaybackPreferencesStore {
    private let defaults: UserDefaults?
    private static let storageKey = "playbackPreferences.v1"

    var preferences: PlaybackPreferences {
        didSet {
            let clean = preferences.sanitized()
            if clean != preferences {
                preferences = clean
                return
            }
            persist()
        }
    }

    init(defaults: UserDefaults? = nil) {
        self.defaults = defaults
        if let data = defaults?.data(forKey: Self.storageKey),
           let decoded = try? JSONDecoder().decode(PlaybackPreferences.self, from: data) {
            preferences = decoded.sanitized()
        } else {
            preferences = PlaybackPreferences()
        }
    }

    func resetToDefaults() {
        preferences = PlaybackPreferences()
    }

    private func persist() {
        guard let defaults, let data = try? JSONEncoder().encode(preferences) else { return }
        defaults.set(data, forKey: Self.storageKey)
    }
}
