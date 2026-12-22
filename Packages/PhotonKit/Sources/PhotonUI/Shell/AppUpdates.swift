import Foundation
import SwiftUI

/// Updating Photon itself. The app target implements it with Sparkle, so the package doesn't depend on
/// Sparkle. An implementation is observable, so that the menu and Settings follow it.
@MainActor
public protocol AppUpdater: AnyObject {
    /// False while a check or an update is already running.
    var canCheckForUpdates: Bool { get }
    var checksAutomatically: Bool { get }
    func setChecksAutomatically(_ checks: Bool)
    func checkForUpdates()
}

/// Which launches may update the app.
public enum UpdatePolicy {
    /// Only a release build in ordinary use. A test or a measurement mustn't meet a dialog or replace the
    /// app, and a build made outside `build-dmg.sh` has build number 1, so every release would look newer.
    public static func allowsUpdates(
        info: [String: Any] = Bundle.main.infoDictionary ?? [:],
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        guard !AppSettings.isDevelopmentLaunch(environment: environment),
            let key = info["SUPublicEDKey"] as? String, !key.isEmpty,
            let build = (info["CFBundleVersion"] as? String).flatMap(Int.init)
        else { return false }
        return build > 1
    }
}

/// Photon → Check for Updates…, which isn't there in a build that can't update.
struct CheckForUpdatesButton: View {
    let updater: (any AppUpdater)?

    var body: some View {
        if let updater {
            Button("Check for Updates…") { updater.checkForUpdates() }
                .disabled(!updater.canCheckForUpdates)
        }
    }
}

/// The Updates section in Settings → General.
struct UpdateSettings: View {
    let updater: any AppUpdater

    var body: some View {
        Section {
            Toggle(
                "Check for updates automatically",
                isOn: Binding(
                    get: { updater.checksAutomatically },
                    set: { updater.setChecksAutomatically($0) }))
                .accessibilityIdentifier("photon.settings.updates")
        } header: {
            Text("Updates")
        } footer: {
            Text("Photon asks GitHub for the latest version. Nothing about you or your library is sent.")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }
}
