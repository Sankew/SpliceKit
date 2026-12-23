import SwiftUI
import AppKit

// MARK: - App Entry Point

@main
struct SpliceKitApp: App {
    private static let helpURL = URL(string: "https://splicekit.fcp.cafe/installation/")!
    private static let releasesURL = URL(string: "https://github.com/Sankew/SpliceKit/releases")!
    @StateObject private var model = PatcherModel()

    var body: some Scene {
        WindowGroup {
            WizardView {
                PatcherPanels(model: model)
            }
        }
        .windowStyle(.titleBar)
        .windowResizability(.contentSize)
        .commands {
            CommandGroup(after: .appInfo) {
                Button("View Releases on GitHub") {
                    NSWorkspace.shared.open(Self.releasesURL)
                }
            }

            CommandGroup(replacing: .help) {
                Button("SpliceKit Help") {
                    NSWorkspace.shared.open(Self.helpURL)
                }
            }
        }

        Window("Logs", id: "log-panel") {
            LogPanelView(model: model)
        }
        .defaultSize(width: 600, height: 400)
    }
}
