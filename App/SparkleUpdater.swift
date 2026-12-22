import Combine
import Observation
import PhotonUI
import Sparkle

/// `AppUpdater` on Sparkle. Its settings are in `Config/Info.plist`. Sparkle asks the user at the first
/// launch whether to check automatically, and keeps the answer itself.
@MainActor
@Observable
final class SparkleUpdater: AppUpdater {
    private(set) var canCheckForUpdates = false
    private(set) var checksAutomatically = false

    @ObservationIgnored private let controller: SPUStandardUpdaterController
    @ObservationIgnored private var observers: Set<AnyCancellable> = []

    /// Nil where this launch mustn't update itself. See `UpdatePolicy`.
    init?() {
        guard UpdatePolicy.allowsUpdates() else { return nil }
        controller = SPUStandardUpdaterController(
            startingUpdater: true, updaterDelegate: nil, userDriverDelegate: nil)
        controller.updater.publisher(for: \.canCheckForUpdates)
            .sink { [weak self] in self?.canCheckForUpdates = $0 }
            .store(in: &observers)
        // Sparkle changes this too, when the user answers its question.
        controller.updater.publisher(for: \.automaticallyChecksForUpdates)
            .sink { [weak self] in self?.checksAutomatically = $0 }
            .store(in: &observers)
    }

    func setChecksAutomatically(_ checks: Bool) {
        controller.updater.automaticallyChecksForUpdates = checks
    }

    func checkForUpdates() {
        controller.updater.checkForUpdates()
    }
}
