import AppKit
import PhotonCore
import SwiftUI

enum SettingsPane: Hashable {
    case general, storage
    /// Which pane opens first. Only `PHOTON_OPEN_WINDOW` changes it.
    @MainActor static var initial = SettingsPane.general
}

/// Photon → Settings, Command-Comma. Two panes, as small as the choices are.
public struct PhotonSettingsView: View {
    @State private var pane = SettingsPane.initial
    private let updater: (any AppUpdater)?

    /// - Parameter updater: Nil in a build that can't update, which leaves its settings out.
    public init(updater: (any AppUpdater)? = nil) {
        self.updater = updater
    }

    public var body: some View {
        TabView(selection: $pane) {
            Tab("General", systemImage: "gearshape", value: .general) {
                GeneralSettings(settings: .shared, updater: updater)
            }
            Tab("Storage", systemImage: "internaldrive", value: .storage) {
                // The drives load after the window has its size, and open into many rows, so it scrolls.
                StorageSettings(settings: .shared).frame(height: 600)
            }
        }
        .frame(width: 500)
        .scenePadding()
    }
}

struct GeneralSettings: View {
    @Bindable var settings: AppSettings
    var updater: (any AppUpdater)?
    @Environment(\.accessibilityReduceMotion) private var reducesMotion

    var body: some View {
        Form {
            Section("Browsing") {
                Picker("Show new folders as", selection: $settings.newSourceViewMode) {
                    Text("Tiles").tag(BrowserViewMode.tiles)
                    Text("List").tag(BrowserViewMode.list)
                }
                .help("How a folder, album or tag opens the first time. After that it keeps its own view.")
                Toggle(
                    "Keep aspect ratio in tiles",
                    isOn: Binding(
                        get: { settings.keepsAspectRatio },
                        set: { keeps in
                            settings.keepsAspectRatio = keeps
                            settings.browser?.setLayoutMode(keeps ? .aspect : .square)
                        }))
                Toggle("Reopen the viewer at launch if it was open", isOn: $settings.reopensViewer)
                Toggle(
                    "Stack similar photos",
                    isOn: Binding(
                        get: { settings.stacksSimilarPhotos },
                        set: { stacks in
                            settings.stacksSimilarPhotos = stacks
                            settings.browser?.setStacksSimilarPhotos(stacks)
                        }))
                    .help("Bursts, retakes and resized copies show as one tile, with the best shot on top.")
                    .accessibilityIdentifier("photon.settings.similarPhotos")
            }
            Section {
                Toggle("Play videos when the pointer rests on them", isOn: $settings.playsVideoPreviews)
                    .accessibilityIdentifier("photon.settings.previews")
            } header: {
                Text("Videos")
            } footer: {
                if reducesMotion {
                    Text("Reduce Motion is on in Accessibility settings, so previews don't play.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            if let updater { UpdateSettings(updater: updater) }
        }
        .formStyle(.grouped)
    }
}
