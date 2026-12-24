import SwiftUI
import AppKit

struct StatusPanel: View {
    @ObservedObject var model: PatcherModel
    @State private var confirmUninstall = false
    @State private var copyForRemoval: ManagedCopy?
    @State private var confirmShare = false
    @State private var luaReview: LuaLaunchReview?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            // Header
            HStack(spacing: 10) {
                Image(systemName: headerIcon)
                    .font(.title)
                    .foregroundStyle(headerColor)
                VStack(alignment: .leading, spacing: 2) {
                    Text(headerTitle)
                        .font(.title.bold())
                    Text(headerSubtitle)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }

            Divider()

            // Status details
            VStack(alignment: .leading, spacing: 10) {
                if !model.fcpVersion.isEmpty {
                    Label {
                        if model.inspection.stockChanged {
                            Text("Enhanced copy v\(model.fcpVersion) • Original v\(model.stockFcpVersion)")
                        } else {
                            Text("\((model.sourceApp as NSString).lastPathComponent.replacingOccurrences(of: ".app", with: "")) v\(model.fcpVersion)")
                        }
                    } icon: {
                        Image(systemName: "film.stack")
                    }
                    .font(.subheadline)
                }

                if model.inspection.stockChanged && model.status == .updateAvailable {
                    HStack {
                        Text("To use the changed original instead, rebuild the copy.")
                        Button("Rebuild") { model.start(.rebuild) }
                    }
                    .font(.subheadline)
                }

                Label {
                    HStack(spacing: 6) {
                        Text(model.bridgeConnected ? "Connected" : (model.isModdedFCPRunning ? "Waiting for bridge" : "Not Running"))
                        Circle()
                            .fill(model.bridgeConnected ? .green : .orange)
                            .frame(width: 8, height: 8)
                    }
                } icon: {
                    Image(systemName: "network")
                }
                .font(.subheadline)

                HStack {
                    Button("Set Up MCP for a Project…", action: model.setUpMCPProject)
                    Button("Choose Another Copy…", action: model.browseForFCP)
                        .disabled(model.isLaunchInProgress || model.isModdedFCPRunning)
                    if model.inspection.recovery != nil {
                        Button("Show Recovery Folder", action: model.showRecoveryFolder)
                    }
                }
                if let message = model.mcpSetupMessage {
                    Text(message)
                        .font(.caption)
                        .textSelection(.enabled)
                }
            }

            Toggle("Open Final Cut Pro when I open SpliceKit", isOn: $model.opensFinalCutDirectly)
                .help("Hold Option while opening SpliceKit, or choose Splices → SpliceKit Settings in Final Cut Pro, to see this window.")

            // Error display
            if let err = model.errorMessage {
                Label(err, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.red)
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.red.opacity(0.1))
                    .cornerRadius(6)
            }

            // Crash-log share status
            if let msg = model.crashShareMessage {
                let accent: Color = model.isSharingCrashLog ? .secondary : .green
                Label(msg, systemImage: model.isSharingCrashLog ? "arrow.up.circle" : "checkmark.circle.fill")
                    .font(.caption)
                    .foregroundStyle(accent)
                    .textSelection(.enabled)
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(accent.opacity(0.1))
                    .cornerRadius(6)
            }

            Spacer()

            if model.canLaunchFCP {
                HStack {
                    Label("Running the 4.0.1 audio ducking script can mute a whole clip.",
                          systemImage: "exclamationmark.triangle")
                        .font(.subheadline)
                    Button("Migration Guide…") {
                        luaReview = LuaLaunchReview(reason: .guide, copy: nil)
                    }
                }
            }

            // Action buttons
            HStack(spacing: 12) {
                Button(role: .destructive) {
                    copyForRemoval = model.installedCopy
                    confirmUninstall = true
                } label: {
                    Label("Uninstall", systemImage: "trash")
                }
                .disabled(model.inspection.pending != nil || model.inspection.recovery != nil || model.isLaunchInProgress)
                .alert("Move this copy to the Trash?", isPresented: $confirmUninstall) {
                    Button("Move to Trash", role: .destructive) {
                        if let copyForRemoval { model.uninstall(copyForRemoval) }
                    }
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text("Only \(model.moddedApp) will be removed. Your original Final Cut Pro, other copies, shared tools, scripts and libraries will stay in place.")
                }

                Button {
                    confirmShare = true
                } label: {
                    if model.isSharingCrashLog {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.small)
                            Text("Sharing...")
                        }
                    } else {
                        Label("Share Logs", systemImage: "square.and.arrow.up")
                    }
                }
                .disabled(model.isSharingCrashLog)
                .alert("Upload logs to filebin.net?", isPresented: $confirmShare) {
                    Button("Upload", action: model.shareLatestCrashLog)
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text("The latest Final Cut Pro crash report and SpliceKit logs may contain file paths and project details. Anyone with the link can read them.")
                }
                .help("Upload the latest Final Cut Pro crash log and SpliceKit logs to filebin.net and copy the link to your clipboard.")

                Spacer()

                Button {
                    model.checkStatus()
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }

                if model.status == .updateAvailable {
                    launchButton

                    Button {
                        model.start(.update)
                    } label: {
                        Label(model.needsRepair ? "Repair SpliceKit" : "Update SpliceKit", systemImage: "arrow.up.circle.fill")
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                } else if model.status == .fcpUpdateAvailable {
                    launchButton

                    Button {
                        model.start(.rebuild)
                    } label: {
                        Label("Rebuild", systemImage: "arrow.triangle.2.circlepath")
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                } else {
                    launchButton
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                }
            }
        }
        .padding(24)
        .sheet(item: $luaReview) { review in
            DuckingMigrationSheet(review: review, model: model) {
                luaReview = nil
                model.launch(reviewed: review) { luaReview = $0 }
            }
        }
        .task {
            // Keep the connection indicator in sync with FCP's live state.
            // Runs only while the panel is mounted; cancelled automatically
            // on panel/view dismissal.
            while !Task.isCancelled {
                await model.pollBridgeStatus()
                try? await Task.sleep(for: .seconds(1.5))
            }
        }
    }

    private var launchButton: some View {
        Button {
            model.launch { luaReview = $0 }
        } label: {
            Label("Launch FCP", systemImage: "play.fill")
        }
        .disabled(!model.canLaunchFCP)
    }

    private var headerIcon: String {
        switch model.status {
        case .updateAvailable: return "arrow.up.circle.fill"
        case .fcpUpdateAvailable: return "exclamationmark.triangle.fill"
        default: return "checkmark.seal.fill"
        }
    }

    private var headerColor: Color {
        switch model.status {
        case .updateAvailable: return .blue
        case .fcpUpdateAvailable: return .orange
        default: return .green
        }
    }

    private var headerTitle: String {
        switch model.status {
        case .updateAvailable: return model.needsRepair ? "SpliceKit Repair Needed" : "SpliceKit Update Available"
        case .fcpUpdateAvailable: return "Final Cut Pro Updated"
        default: return "SpliceKit Installed"
        }
    }

    private var headerSubtitle: String {
        switch model.status {
        case .updateAvailable:
            if model.needsRepair {
                return "Choose Repair SpliceKit to restore the framework and shared tools in your existing copy before launching."
            }
            return "Install this patcher’s version of SpliceKit in your Final Cut Pro copy."
        case .fcpUpdateAvailable:
            return "The original has changed. Rebuild to use it or launch your current copy."
        default:
            return "Final Cut Pro is ready to launch with enhanced features."
        }
    }
}

private struct DuckingMigrationSheet: View {
    let review: LuaLaunchReview
    @ObservedObject var model: PatcherModel
    let launch: @MainActor () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("Check audio ducking before launch", systemImage: "exclamationmark.triangle.fill")
                .font(.title2.bold())
            switch review.reason {
            case .automatic:
                Text("Your auto folder contains Lua scripts that can run when Final Cut Pro opens.")
            case .unavailable:
                Text("SpliceKit couldn’t check your auto folder. Review any startup scripts before launching.")
            case .guide:
                Text("Lua scripts in auto can run at startup or when saved while the editor is open.")
            }
            Text("The 4.0.1 audio_ducking.lua example can mute a whole clip at 0 dB. Updates keep existing scripts, including custom and older versions.")
            Text("1. Quit all copies of Final Cut Pro. Back up the entire Lua folder outside all watched folders.")
            Text(verbatim: "~/Library/Application Support/SpliceKit/lua/")
                .font(.system(.body, design: .monospaced))
                .textSelection(.enabled)
            Text("2. Move old ducking scripts out of auto. Check renamed copies, menus, plug-ins, loaders and MCP commands that might run them.")
            Text("3. Compare your files with the two in Show Bundled Scripts. Use the matching pair below. Keep custom files intact, merge lane, dB and fade settings into a new copy and update callers.")
            Text(verbatim: "examples/audio_ducking_4_1.lua\nlib/skducking_4_1.lua")
                .font(.system(.body, design: .monospaced))
                .textSelection(.enabled)
            Text("Test in a disposable project. Verify the gain at each keyframe and check existing points before retrying.")
            HStack {
                Button("Show My Lua Folder") {
                    let home = FileManager.default.homeDirectoryForCurrentUser
                    NSWorkspace.shared.activateFileViewerSelecting([LuaLaunchReview.folder(in: home)])
                }
                Button("Show Bundled Scripts") {
                    let folder = URL(fileURLWithPath: model.repoDir).appendingPathComponent("Scripts/lua")
                    NSWorkspace.shared.activateFileViewerSelecting([folder])
                }
                Spacer()
                Button(review.copy == nil ? "Done" : "Cancel", role: .cancel) { dismiss() }
                if let copy = review.copy {
                    Button("Launch FCP", action: launch)
                        .disabled(!model.canLaunchFCP || model.installedCopy != copy)
                }
            }
        }
        .padding(24)
        .frame(width: 580)
    }
}
