import PhotonUI
import SwiftUI

@main
struct PhotonApp: App {
    @State private var updater = SparkleUpdater()

    var body: some Scene {
        WindowGroup {
            PhotonRootView()
        }
        .defaultSize(width: 1280, height: 800)
        .commands { PhotonCommands(updater: updater) }

        Settings {
            PhotonSettingsView(updater: updater)
        }

        Window("Keyboard Shortcuts", id: PhotonWindowID.keyboardShortcuts) {
            KeyboardShortcutsView()
        }
        .windowResizability(.contentMinSize)
        .defaultPosition(.center)

        Window("Acknowledgements", id: PhotonWindowID.acknowledgements) {
            AcknowledgementsView()
        }
        .defaultPosition(.center)
    }
}
