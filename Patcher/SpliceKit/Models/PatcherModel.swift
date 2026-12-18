// PatcherModel.swift -- Core model for the SpliceKit GUI patcher.
// Drives the wizard-style UI: welcome -> patching -> complete.
// Handles FCP edition detection, patch orchestration, and launch.

import SwiftUI
import AppKit
import UniformTypeIdentifiers

// MARK: - Types

enum InstallState: Equatable {
    case notInstalled       // No modded FCP found
    case current            // Installed, framework version matches patcher's build
    case updateAvailable    // SpliceKit framework version differs from patcher's build
    case fcpUpdateAvailable // Stock FCP version changed since modded copy was made
    case unknown
}

enum PatchStep: String, CaseIterable {
    case checkPrereqs = "Checking prerequisites"
    case copyApp = "Copying Final Cut Pro"
    case buildDylib = "Building SpliceKit dylib"
    case installFramework = "Installing framework"
    case injectDylib = "Injecting into binary"
    case signApp = "Re-signing application"
    case configureDefaults = "Configuring defaults"
    case setupMCP = "Setting up MCP server"
    case done = "Done"
}

/// The three panels of the wizard-style patcher UI.
enum WizardPanel: Int {
    case welcome
    case patching
    case complete
}

// MARK: - Patcher Log File
//
// Writes to ~/Library/Logs/SpliceKit/patcher.log so we have a persistent record
// of every patch attempt — even if FCP crashes on launch and the dylib never loads.

private let patcherLogURL: URL = {
    let logDir = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/SpliceKit")
    try? FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)
    let logFile = logDir.appendingPathComponent("patcher.log")
    // Rotate: keep one previous log
    let prev = logDir.appendingPathComponent("patcher.previous.log")
    try? FileManager.default.removeItem(at: prev)
    try? FileManager.default.moveItem(at: logFile, to: prev)
    FileManager.default.createFile(atPath: logFile.path, contents: nil)
    return logFile
}()

private func patcherLogWrite(_ text: String) {
    let timestamp = ISO8601DateFormatter().string(from: Date())
    let line = "[\(timestamp)] \(text)\n"
    if let handle = try? FileHandle(forWritingTo: patcherLogURL) {
        handle.seekToEndOfFile()
        handle.write(line.data(using: .utf8) ?? Data())
        handle.closeFile()
    }
}

// MARK: - Model

@MainActor
class PatcherModel: ObservableObject {
    @Published var status: InstallState = .unknown
    @Published var currentStep: PatchStep?
    @Published var completedSteps: Set<PatchStep> = []
    @Published var log: String = ""
    @Published var isPatching = false
    @Published var isPatchComplete = false
    @Published private(set) var toolsIssue: DeveloperToolsIssue?
    @Published private(set) var isRequestingTools = false
    @Published var errorMessage: String?
    @Published var fcpVersion: String = ""
    @Published var stockFcpVersion: String = ""
    @Published var bridgeConnected = false
    @Published var isUpdateMode = false
    @Published var currentPanel: WizardPanel = .welcome
    @Published var isSharingCrashLog = false
    @Published var crashShareMessage: String?
    @Published var mcpSetupMessage: String?
    @Published private(set) var isLaunchInProgress = false
    @Published private(set) var isModdedFCPRunning = false

    private var isLaunchRequestPending = false
    private var launchedFCPRunningApp: NSRunningApplication?
    private var launchedFCPTerminationObserver: NSObjectProtocol?
    private var launchMonitorTask: Task<Void, Never>?

    static let standardApp = "/Applications/Final Cut Pro.app"
    static let creatorStudioApp = "/Applications/Final Cut Pro Creator Studio.app"

    @Published var sourceApp: String   // path to the stock FCP.app
    let destDir: String                // ~/Applications/SpliceKit/
    var moddedApp: String { destDir + "/" + (sourceApp as NSString).lastPathComponent }
    let repoDir: String                // patcher bundle resources

    /// Which FCP editions are installed (standard, Creator Studio, or auto-discovered)
    var availableEditions: [(label: String, path: String)] {
        var editions: [(String, String)] = []
        let knownPaths: Set<String> = [Self.standardApp, Self.creatorStudioApp]
        if FileManager.default.fileExists(atPath: Self.standardApp) {
            editions.append(("Final Cut Pro", Self.standardApp))
        }
        if FileManager.default.fileExists(atPath: Self.creatorStudioApp) {
            editions.append(("Final Cut Pro Creator Studio", Self.creatorStudioApp))
        }
        // Include user-browsed or auto-discovered path if not already listed
        if !knownPaths.contains(sourceApp) && FileManager.default.fileExists(atPath: sourceApp + "/Contents/Info.plist") {
            let name = (sourceApp as NSString).lastPathComponent.replacingOccurrences(of: ".app", with: "")
            editions.append((name, sourceApp))
        }
        return editions
    }

    var hasBothEditions: Bool { availableEditions.count > 1 }

    /// True when sourceApp points to an existing FCP bundle (standard path or user-browsed).
    var fcpFound: Bool { FinalCutBundle.isFinalCut(URL(fileURLWithPath: sourceApp)) }

    var canLaunchFCP: Bool {
        guard status == .current || status == .fcpUpdateAvailable else { return false }
        guard !isPatching else { return false }
        guard !isLaunchInProgress else { return false }
        guard !isModdedFCPRunning else { return false }
        return true
    }

    func switchEdition(to path: String) {
        sourceApp = path
        fcpVersion = ""
        checkStatus()
    }

    func setUpMCPProject() {
        let panel = NSOpenPanel()
        panel.title = "Set Up MCP for a Project"
        panel.message = "Choose the project folder for the .mcp.json configuration."
        panel.prompt = "Choose Folder"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let folder = panel.url else { return }
        let server = URL(fileURLWithPath: repoDir).appendingPathComponent("mcp/splicekit-mcp")
        guard FileManager.default.isExecutableFile(atPath: server.path) else {
            mcpSetupMessage = "The bundled MCP server is missing."
            return
        }
        do {
            try writeMCPConfiguration(in: folder, server: server)
            mcpSetupMessage = "Created .mcp.json in \(folder.path)."
        } catch let error as CocoaError where error.code == .fileWriteFileExists {
            mcpSetupMessage = "This folder already has a .mcp.json. To add SpliceKit, use \(server.path) as its command."
        } catch {
            mcpSetupMessage = error.localizedDescription
        }
    }

    /// Open a file browser so the user can locate Final Cut Pro manually.
    func browseForFCP() {
        let panel = NSOpenPanel()
        panel.title = "Locate Final Cut Pro"
        panel.message = "Select your Final Cut Pro application"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.applicationBundle]
        panel.directoryURL = URL(fileURLWithPath: "/Applications")

        guard panel.runModal() == .OK, let url = panel.url else { return }

        guard FinalCutBundle.isFinalCut(url) else {
            errorMessage = "The selected app does not appear to be Final Cut Pro."
            return
        }

        errorMessage = nil
        sourceApp = url.path
        fcpVersion = ""
        checkStatus()
    }

    private func discoverFinalCut() -> String? {
        let installed = normalizedAppPath(destDir) + "/"
        return FinalCutBundle.identifiers.flatMap {
            NSWorkspace.shared.urlsForApplications(withBundleIdentifier: $0)
        }.first {
            !normalizedAppPath($0.path).hasPrefix(installed) &&
            FinalCutBundle.isFinalCut($0) && FinalCutBundle.linkage(of: $0) == .stock
        }?.path
    }

    init() {
        // Auto-detect FCP edition: prefer standard, fall back to Creator Studio
        let fm = FileManager.default
        if fm.fileExists(atPath: Self.standardApp) {
            sourceApp = Self.standardApp
        } else if fm.fileExists(atPath: Self.creatorStudioApp) {
            sourceApp = Self.creatorStudioApp
        } else {
            sourceApp = Self.standardApp
        }
        destDir = NSHomeDirectory() + "/Applications/SpliceKit"

        // The app ships a pre-built dylib in Resources/. No source compilation needed.
        // repoDir points to the app bundle's Resources, which contains the pre-built
        // dylib and tools that get copied into the modded FCP during patching.
        repoDir = Bundle.main.resourcePath ?? NSHomeDirectory() + "/Library/Caches/SpliceKit"

        DispatchQueue.main.async { [self] in
            if !fcpFound, let found = discoverFinalCut() {
                sourceApp = found
            }
            checkStatus()
            if status != .notInstalled && status != .unknown {
                currentPanel = .complete
            }
        }
    }

    private func normalizedAppPath(_ path: String) -> String {
        URL(fileURLWithPath: path)
            .resolvingSymlinksInPath()
            .standardizedFileURL
            .path
    }

    private func syncModdedFCPRunningState() {
        let trackedAppPath = normalizedAppPath(moddedApp)
        let isRunning = NSWorkspace.shared.runningApplications.contains { app in
            if let bundleURL = app.bundleURL {
                return normalizedAppPath(bundleURL.path) == trackedAppPath
            }
            if let launchedFCPRunningApp {
                return app.processIdentifier == launchedFCPRunningApp.processIdentifier
            }
            return false
        }

        if isModdedFCPRunning != isRunning {
            isModdedFCPRunning = isRunning
        }

        if isRunning {
            isLaunchInProgress = false
        } else if isLaunchRequestPending {
            isLaunchInProgress = true
        } else if launchedFCPRunningApp?.isTerminated ?? true {
            isLaunchInProgress = false
            launchedFCPRunningApp = nil
        }
    }

    /// SpliceKit no longer ships BRAW support (BRAW Toolbox covers it). Older
    /// SpliceKit versions installed their own BRAW decoder, format reader and RAW
    /// processor into the modded app; remove them so they can't compete with
    /// third-party BRAW Media Extensions.
    private nonisolated func removeLegacyBRAWBundles(from moddedApp: String) async {
        let legacyBundles = [
            moddedApp + "/Contents/PlugIns/Codecs/SpliceKitBRAWDecoder.bundle",
            moddedApp + "/Contents/PlugIns/FormatReaders/SpliceKitBRAWImport.bundle",
            moddedApp + "/Contents/Extensions/SpliceKitBRAWRAWProcessor.appex",
        ]
        for path in legacyBundles where FileManager.default.fileExists(atPath: path) {
            shell("rm -rf \(shellQuote(path))")
            await logAsync("Removed legacy \((path as NSString).lastPathComponent)")
        }
    }

    private nonisolated func installCompanionResources(from resources: String) async throws {
        let files = FileManager.default
        let toolsDir = NSHomeDirectory() + "/Applications/SpliceKit/tools"
        try files.createDirectory(atPath: toolsDir, withIntermediateDirectories: true)
        let bundledTools = resources + "/tools"
        for name in try files.contentsOfDirectory(atPath: bundledTools) where name.hasSuffix(".bundle") {
            let copy = shellResult("/usr/bin/rsync -a \(shellQuote(bundledTools + "/" + name)) \(shellQuote(toolsDir + "/"))")
            guard copy.status == 0 else { throw PatchError.msg(copy.output) }
        }
        for name in ["silence-detector", "structure-analyzer", "beat-detector", "SpliceKitMixer",
                     "parakeet-transcriber", "whisper-transcriber"] {
            let source = resources + "/tools/" + name
            var isDirectory: ObjCBool = false
            guard files.fileExists(atPath: source, isDirectory: &isDirectory) else {
                await logAsync("Missing bundled tool: \(name)")
                continue
            }
            if isDirectory.boolValue {
                // A developer build can carry the Swift package for a first-use or manual build.
                let cache = NSHomeDirectory() + "/Library/Caches/SpliceKit/tools/" + name
                try files.createDirectory(atPath: cache, withIntermediateDirectories: true)
                let result = shellResult("/usr/bin/rsync -rt \(shellQuote(source + "/")) \(shellQuote(cache + "/"))")
                guard result.status == 0 else { throw PatchError.msg(result.output) }
                await logAsync("Installed \(name) sources in \(cache)")
            } else {
                let result = shellResult("/bin/cp -f \(shellQuote(source)) \(shellQuote(toolsDir + "/" + name))")
                guard result.status == 0 else { throw PatchError.msg(result.output) }
            }
        }

        let luaDir = NSHomeDirectory() + "/Library/Application Support/SpliceKit/lua"
        try files.createDirectory(atPath: luaDir + "/auto", withIntermediateDirectories: true)
        let scripts = shellResult("/usr/bin/rsync -r --ignore-existing \(shellQuote(resources + "/Scripts/lua/")) \(shellQuote(luaDir + "/"))")
        guard scripts.status == 0 else { throw PatchError.msg(scripts.output) }

        for toolName in ["yt-dlp", "ffmpeg"] {
            if let resolved = resolveExecutable(named: toolName) {
                shell("ln -sf \(shellQuote(resolved)) \(shellQuote(toolsDir + "/\(toolName)"))")
                await logAsync("Linked \(toolName) -> \(resolved)")
            } else {
                await logAsync("WARNING: \(toolName) not found. URL import for hosted video may need it linked manually later.")
            }
        }
    }

    func requestDeveloperTools() {
        guard case .missing = toolsIssue, !isRequestingTools, !isPatching else { return }
        isRequestingTools = true
        Task {
            toolsIssue = await Task.detached { DeveloperToolsIssue.requestInstaller() }.value
            isRequestingTools = false
        }
    }

    /// Evaluate install state: is SpliceKit injected? Is it the current build? Is FCP up to date?
    func checkStatus() {
        defer { syncModdedFCPRunningState() }

        let app = URL(fileURLWithPath: moddedApp)
        let installedFramework = app.appendingPathComponent(FinalCutBundle.framework).path
        stockFcpVersion = readBundleVersion(sourceApp)
        fcpVersion = stockFcpVersion
        guard FinalCutBundle.isFinalCut(app), FinalCutBundle.linkage(of: app) == .installed else {
            status = .notInstalled
            bridgeConnected = false
            if currentPanel == .complete { currentPanel = .welcome }
            return
        }

        // Read modded FCP version
        let moddedVer = readBundleVersion(moddedApp)
        if !moddedVer.isEmpty { fcpVersion = moddedVer }

        // Q2a: Has stock FCP been updated since the modded copy was made?
        if !stockFcpVersion.isEmpty && !moddedVer.isEmpty &&
            (stockFcpVersion != moddedVer ||
             readBundleValue("CFBundleVersion", bundlePath: sourceApp) != readBundleValue("CFBundleVersion", bundlePath: moddedApp)) {
            status = .fcpUpdateAvailable
            return
        }

        // Q2b: Does the installed SpliceKit framework version match this patcher build?
        // Compare metadata instead of the binary bytes: the installed framework is re-signed
        // during patch/update, which changes its on-disk hash even when the code is current.
        let installedFrameworkVersion = readBundleVersion(installedFramework)
        let patcherVersion = currentSpliceKitVersion()
        if !patcherVersion.isEmpty {
            if installedFrameworkVersion.isEmpty || installedFrameworkVersion != patcherVersion ||
                !FileManager.default.fileExists(atPath: installedFramework + "/Versions/A/SpliceKit") {
                status = .updateAvailable
                return
            }
        }

        status = .current
    }

    /// Lightweight poll of the bridge connection state. Runs the `lsof` probe
    /// off the main thread and only updates `bridgeConnected` when it actually
    /// changes, so the StatusPanel's indicator light reflects FCP's live state
    /// without the user having to hit Refresh.
    func pollBridgeStatus() async {
        let connected: Bool = await Task.detached {
            let r = shell("lsof -i :9876 2>/dev/null | grep LISTEN")
            return !r.isEmpty
        }.value

        if connected != bridgeConnected {
            bridgeConnected = connected
        }
        syncModdedFCPRunningState()
    }

    /// Bundle the newest Final Cut Pro crash report together with SpliceKit's
    /// own patcher and runtime logs into a single filebin.net bin, then copy
    /// the shareable bin URL to the clipboard. Used by the "Share Logs" button
    /// on the status panel so users can hand one link to support.
    func shareLatestCrashLog() {
        guard !isSharingCrashLog else { return }
        isSharingCrashLog = true
        crashShareMessage = "Uploading logs..."
        errorMessage = nil

        Task {
            let result = await uploadSupportLogs()
            await MainActor.run {
                self.isSharingCrashLog = false
                switch result {
                case .success(let shareURL):
                    let pb = NSPasteboard.general
                    pb.clearContents()
                    pb.setString(shareURL, forType: .string)
                    self.crashShareMessage = "Copied to clipboard: \(shareURL)"
                case .failure(let error):
                    self.crashShareMessage = nil
                    self.errorMessage = "Log share failed: \(error.localizedDescription)"
                }
            }
        }
    }

    private nonisolated func uploadSupportLogs() async -> Result<String, Error> {
        var files: [(url: URL, name: String)] = []

        if let crashURL = latestFCPCrashReportURL() {
            files.append((crashURL, crashURL.lastPathComponent))
        }

        let logsDir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/SpliceKit")
        let logNames = ["splicekit.log", "splicekit.previous.log",
                        "patcher.log", "patcher.previous.log"]
        for name in logNames {
            let url = logsDir.appendingPathComponent(name)
            if FileManager.default.fileExists(atPath: url.path) {
                files.append((url, name))
            }
        }

        guard !files.isEmpty else {
            return .failure(PatchError.msg("No crash report or SpliceKit logs found to share."))
        }

        let bin = randomBinID()
        var uploadedCount = 0
        var lastError: Error?

        for file in files {
            let data: Data
            do {
                data = try Data(contentsOf: file.url)
            } catch {
                lastError = error
                continue
            }
            let encoded = file.name.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? file.name
            guard let uploadURL = URL(string: "https://filebin.net/\(bin)/\(encoded)") else {
                continue
            }
            var request = URLRequest(url: uploadURL)
            request.httpMethod = "POST"
            request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
            request.setValue(file.name, forHTTPHeaderField: "Filename")
            request.timeoutInterval = 120
            do {
                let (_, response) = try await URLSession.shared.upload(for: request, from: data)
                guard let http = response as? HTTPURLResponse else {
                    lastError = PatchError.msg("Invalid response from filebin.net.")
                    continue
                }
                guard (200...299).contains(http.statusCode) else {
                    lastError = PatchError.msg("filebin.net returned HTTP \(http.statusCode) for \(file.name).")
                    continue
                }
                uploadedCount += 1
            } catch {
                lastError = error
            }
        }

        if uploadedCount == 0 {
            return .failure(lastError ?? PatchError.msg("Upload failed."))
        }
        return .success("https://filebin.net/\(bin)")
    }

    private nonisolated func latestFCPCrashReportURL() -> URL? {
        let fm = FileManager.default
        var newest: (url: URL, modified: Date)?
        for directory in diagnosticReportDirectories() {
            guard let urls = try? fm.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: [.contentModificationDateKey],
                options: [.skipsHiddenFiles]
            ) else { continue }

            for url in urls {
                let filename = url.lastPathComponent
                guard filename.hasPrefix("Final Cut Pro"),
                      ["ips", "crash", "txt"].contains(url.pathExtension.lowercased()),
                      let modified = fileModificationDate(at: url) else {
                    continue
                }
                if newest == nil || modified > newest!.modified {
                    newest = (url, modified)
                }
            }
        }
        return newest?.url
    }

    private nonisolated func diagnosticReportDirectories() -> [URL] {
        let fm = FileManager.default
        let roots = [
            fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/DiagnosticReports"),
            URL(fileURLWithPath: "/Library/Logs/DiagnosticReports")
        ]

        var directories: [URL] = []
        for root in roots {
            directories.append(root)
            directories.append(root.appendingPathComponent("Retired", isDirectory: true))
        }
        return directories.filter { fm.fileExists(atPath: $0.path) }
    }

    private nonisolated func randomBinID() -> String {
        let alphabet = Array("abcdefghijklmnopqrstuvwxyz0123456789")
        var id = "splicekit-"
        for _ in 0..<16 { id.append(alphabet.randomElement()!) }
        return id
    }

    func patch() {
        guard !isPatching else { return }
        isPatching = true
        isUpdateMode = false
        toolsIssue = nil
        isPatchComplete = false
        errorMessage = nil
        log = ""
        completedSteps = []
        currentPanel = .patching

        Task.detached { [self] in
            do {
                try await self.runPatch()
                await MainActor.run {
                    self.isPatchComplete = true
                    self.status = .current
                }
            } catch let issue as DeveloperToolsIssue {
                await MainActor.run {
                    self.toolsIssue = issue
                    self.appendLog(issue.localizedDescription)
                }
            } catch {
                await MainActor.run {
                    self.errorMessage = error.localizedDescription
                    self.appendLog("ERROR: \(error.localizedDescription)")
                }
            }
            await MainActor.run {
                self.isPatching = false
            }
        }
    }

    func launch() {
        guard canLaunchFCP else { return }

        let binary = moddedApp + "/Contents/MacOS/Final Cut Pro"

        // Pre-flight existence check. canLaunchFCP only inspects patcher state
        // (not patching, not launching, not running) — it does not verify the
        // modded bundle is still on disk. If the user deleted it or the patch
        // never completed, NSWorkspace.openApplication surfaces this as a raw
        // NSCocoaErrorDomain Code 4 ("file doesn't exist") with no actionable
        // message. Catch it early with a clear log line instead.
        guard FileManager.default.fileExists(atPath: binary) else {
            appendLog("Cannot launch: modded Final Cut Pro is missing at \(moddedApp). Run the patch again from the Welcome panel.")
            syncModdedFCPRunningState()
            return
        }
        let launchTime = Date()
        let spliceKitLogURL = runtimeLogURL(named: "splicekit.log")
        let spliceKitLogDateBeforeLaunch = fileModificationDate(at: spliceKitLogURL)
        let cloudContentSnapshot = configureCloudContentDefaults(for: moddedApp)

        launchMonitorTask?.cancel()
        launchMonitorTask = nil
        isLaunchRequestPending = true
        isLaunchInProgress = true
        appendLog("Launching modded FCP...")
        appendLog("Launch binary: \(binary)")
        appendLog("CloudContent defaults: \(cloudContentSnapshot)")
        if let previousLogDate = spliceKitLogDateBeforeLaunch {
            appendLog("Existing SpliceKit log mtime before launch: \(iso8601(previousLogDate))")
        } else {
            appendLog("Existing SpliceKit log mtime before launch: none")
        }

        // Launch via LaunchServices (NSWorkspace) rather than Process()/posix_spawn.
        //
        // Why: macOS TCC tracks a "responsible process" for privacy decisions. When a
        // process is spawned via fork+exec, the child inherits its parent's responsible
        // identity. If we launched FCP with Process(), FCP's camera/mic requests would
        // be attributed to the patcher app — and tccd would check the *patcher's*
        // entitlements, not FCP's. That caused silent TCC denials in LiveCam
        // ("Allow Camera…" button did nothing; tccd logged "requires entitlement
        // com.apple.security.device.camera but it is missing for responsible=<patcher>").
        //
        // openApplication(at:) routes through launchd so FCP becomes its own top-level
        // process with no parent responsibility attribution. FCP's own entitlements
        // (added during re-signing) are then what TCC evaluates.
        let appURL = URL(fileURLWithPath: moddedApp)
        let config = NSWorkspace.OpenConfiguration()
        config.createsNewApplicationInstance = true
        config.activates = true

        isModdedFCPRunning = false
        isLaunchInProgress = true

        NSWorkspace.shared.openApplication(at: appURL, configuration: config) { [weak self] runningApp, error in
            Task { @MainActor in
                guard let self else { return }
                if let error = error {
                    self.isLaunchRequestPending = false
                    self.launchedFCPRunningApp = nil
                    self.isLaunchInProgress = false
                    self.syncModdedFCPRunningState()
                    self.appendLog("Failed to launch Final Cut Pro: \(error.localizedDescription)")
                    return
                }
                guard let runningApp else {
                    self.isLaunchRequestPending = false
                    self.isLaunchInProgress = false
                    self.syncModdedFCPRunningState()
                    self.appendLog("Final Cut Pro launched but no NSRunningApplication returned")
                    return
                }
                self.isLaunchRequestPending = false
                self.launchedFCPRunningApp = runningApp
                self.appendLog("Spawned Final Cut Pro pid \(runningApp.processIdentifier)")
                self.observeLaunchedAppTermination(
                    runningApp,
                    launchTime: launchTime,
                    spliceKitLogDateBeforeLaunch: spliceKitLogDateBeforeLaunch
                )
                self.syncModdedFCPRunningState()
            }
        }

        launchMonitorTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(12))
            guard let self, !Task.isCancelled else { return }
            self.checkStatus()
            if self.bridgeConnected {
                self.appendLog("SpliceKit connected on port 9876")
                let diagnostics = self.launchDiagnostics(
                    launchTime: launchTime,
                    spliceKitLogDateBeforeLaunch: spliceKitLogDateBeforeLaunch
                )
                if let first = diagnostics.first {
                    self.appendLog(first)
                }
            } else {
                self.appendLog("Bridge not ready after 12s")
                for line in self.launchDiagnostics(
                    launchTime: launchTime,
                    spliceKitLogDateBeforeLaunch: spliceKitLogDateBeforeLaunch
                ) {
                    self.appendLog(line)
                }
                if self.launchedFCPRunningApp?.isTerminated == false {
                    self.appendLog("Final Cut Pro is still running, but the SpliceKit bridge is not listening yet.")
                }
            }
        }
    }

    func uninstall() {
        appendLog("Removing modded FCP...")
        shell("pkill -f 'Applications/SpliceKit' 2>/dev/null; sleep 1")
        do {
            try FileManager.default.removeItem(atPath: destDir)
            appendLog("Removed \(destDir)")
            status = .notInstalled
            bridgeConnected = false
            isLaunchRequestPending = false
            isLaunchInProgress = false
            isModdedFCPRunning = false
            launchedFCPRunningApp = nil
            if let observer = launchedFCPTerminationObserver {
                NSWorkspace.shared.notificationCenter.removeObserver(observer)
                launchedFCPTerminationObserver = nil
            }
            launchMonitorTask?.cancel()
            launchMonitorTask = nil
            currentPanel = .welcome
        } catch {
            appendLog("Error: \(error.localizedDescription)")
        }
    }

    /// In-place framework update: rebuild dylib + tools, re-sign. No FCP re-copy needed.
    func updateSpliceKit() {
        guard !isPatching else { return }
        isPatching = true
        isUpdateMode = true
        isPatchComplete = false
        errorMessage = nil
        log = ""
        completedSteps = []
        currentPanel = .patching

        Task.detached { [self] in
            do {
                try await self.runUpdate()
                await MainActor.run {
                    self.isPatchComplete = true
                    self.status = .current
                }
            } catch {
                await MainActor.run {
                    self.errorMessage = error.localizedDescription
                    self.appendLog("ERROR: \(error.localizedDescription)")
                }
            }
            await MainActor.run {
                self.isPatching = false
                self.isUpdateMode = false
            }
        }
    }

    /// Delete the modded FCP and re-patch from the current stock FCP.
    func rebuildModdedApp() {
        guard !isPatching else { return }
        appendLog("Removing old modded FCP for rebuild...")
        shell("pkill -f 'Applications/SpliceKit' 2>/dev/null; sleep 1")
        try? FileManager.default.removeItem(atPath: moddedApp)
        bridgeConnected = false
        isLaunchRequestPending = false
        isLaunchInProgress = false
        isModdedFCPRunning = false
        launchedFCPRunningApp = nil
        if let observer = launchedFCPTerminationObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
            launchedFCPTerminationObserver = nil
        }
        launchMonitorTask?.cancel()
        launchMonitorTask = nil
        patch()
    }

    // MARK: - Patch Steps

    private nonisolated func runPatch() async throws {
        // Step 1: Prerequisites
        await setStepAsync(.checkPrereqs)

        let sourceApp = await MainActor.run { self.sourceApp }
        let fcpVersion = await MainActor.run { self.fcpVersion }
        let repoDir = await MainActor.run { self.repoDir }
        let destDir = await MainActor.run { self.destDir }
        let moddedApp = await MainActor.run { self.moddedApp }

        guard FileManager.default.fileExists(atPath: sourceApp) else {
            throw PatchError.msg("Final Cut Pro not found at \(sourceApp)")
        }
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: scratch) }
        let helper = SetupHelper(resources: URL(fileURLWithPath: repoDir))
        let insertDylib = try helper.prepare(in: scratch)
        await logAsync("FCP \(fcpVersion): OK")

        await completeStepAsync(.checkPrereqs)

        // Step 2: Copy FCP bundle, preserve MAS receipt, strip quarantine xattrs
        await setStepAsync(.copyApp)
        if !FileManager.default.fileExists(atPath: moddedApp) {
            let home = FileManager.default.homeDirectoryForCurrentUser
            if let bytes = try? home.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage,
               bytes < 8 * 1024 * 1024 * 1024 {
                await logAsync("Less than 8 GB is available for the Final Cut Pro copy.")
            }
            await logAsync("Copying FCP (~6GB, please wait)...")
            let r = shell("mkdir -p '\(destDir)' && cp -R '\(sourceApp)' '\(moddedApp)' 2>&1")
            if !FileManager.default.fileExists(atPath: moddedApp) {
                throw PatchError.msg("Copy failed: \(r)")
            }
            shell("mkdir -p '\(moddedApp)/Contents/_MASReceipt' && cp '\(sourceApp)/Contents/_MASReceipt/receipt' '\(moddedApp)/Contents/_MASReceipt/' 2>/dev/null")
            shell("xattr -cr '\(moddedApp)' 2>/dev/null")
            await logAsync("Copied to \(destDir)")
        } else {
            await logAsync("Using existing copy")
        }
        await completeStepAsync(.copyApp)

        // Step 3: Build dylib and companion tools (prefers pre-built from app bundle)
        await setStepAsync(.buildDylib)
        let buildDir = NSTemporaryDirectory() + "SpliceKit_build"
        shell("mkdir -p '\(buildDir)'")

        // Use pre-built dylib from app bundle
        let bundledDylib = (Bundle.main.resourcePath ?? "") + "/SpliceKit"
        guard FileManager.default.fileExists(atPath: bundledDylib) else {
            throw PatchError.msg("Pre-built SpliceKit dylib not found in app bundle. Please re-download the patcher app.")
        }
        await logAsync("Using pre-built SpliceKit dylib")
        shell("cp '\(bundledDylib)' '\(buildDir)/SpliceKit'")

        await completeStepAsync(.buildDylib)

        // Step 4: Create macOS framework bundle (Versions/A + symlinks)
        await setStepAsync(.installFramework)
        let fwDir = moddedApp + "/Contents/Frameworks/SpliceKit.framework"
        let resourcesDir = fwDir + "/Versions/A/Resources"
        shell("""
            rm -rf '\(fwDir)'
            mkdir -p '\(resourcesDir)'
            cp '\(buildDir)/SpliceKit' '\(fwDir)/Versions/A/SpliceKit'
            cd '\(fwDir)/Versions' && ln -sfn A Current
            cd '\(fwDir)' && ln -sfn Versions/Current/SpliceKit SpliceKit
            cd '\(fwDir)' && ln -sfn Versions/Current/Resources Resources
            """)
        // Belt-and-suspenders: shell mkdir occasionally fails silently (sandbox,
        // permissions, weird path), and the plist.write below then fails with
        // NSCocoaErrorDomain Code 4 (no such file or directory) — see APPLE-MACOS-18.
        // Re-create with FileManager so we get a clear, throwable error if it
        // genuinely can't be created.
        if !FileManager.default.fileExists(atPath: resourcesDir) {
            try FileManager.default.createDirectory(atPath: resourcesDir,
                                                     withIntermediateDirectories: true)
        }
        let currentVersion = currentSpliceKitVersion()
        let patcherVersion = currentVersion.isEmpty ? "0.0.0" : currentVersion
        let plist = """
            <?xml version="1.0" encoding="UTF-8"?>
            <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "https://www.apple.com/DTDs/PropertyList-1.0.dtd">
            <plist version="1.0"><dict>
            <key>CFBundleIdentifier</key><string>com.splicekit.SpliceKit</string>
            <key>CFBundleName</key><string>SpliceKit</string>
            <key>CFBundleShortVersionString</key><string>\(patcherVersion)</string>
            <key>CFBundleVersion</key><string>\(patcherVersion)</string>
            <key>CFBundlePackageType</key><string>FMWK</string>
            <key>CFBundleExecutable</key><string>SpliceKit</string>
            </dict></plist>
            """
        try plist.write(toFile: resourcesDir + "/Info.plist", atomically: true, encoding: .utf8)

        await removeLegacyBRAWBundles(from: moddedApp)

        try await installCompanionResources(from: repoDir)

        await logAsync("Framework installed")
        await completeStepAsync(.installFramework)

        // Step 5: Patch the Mach-O binary so dyld loads SpliceKit on launch
        await setStepAsync(.injectDylib)
        let binary = moddedApp + "/Contents/MacOS/Final Cut Pro"
        let app = URL(fileURLWithPath: moddedApp)
        if FinalCutBundle.linkage(of: app) != .installed {
            let result = runCommand(insertDylib.path, ["--inplace", "--all-yes", FinalCutBundle.dependency, binary])
            guard result.status == 0, FinalCutBundle.linkage(of: app) == .installed else {
                throw PatchError.msg("Setup helper failed to add SpliceKit to the Final Cut Pro copy.\n\(result.output)")
            }
        }
        await completeStepAsync(.injectDylib)

        // Step 6: Re-sign the wrapper and SpliceKit.framework only.
        // Apple frameworks keep their original signatures to avoid integrity check failures.
        await setStepAsync(.signApp)
        var signIdentity = preferredSigningIdentity() ?? "-"
        if signIdentity == "-" {
            await logAsync("No local codesigning identity found; using ad-hoc signature (higher risk of macOS launch/security blocks)")
        } else {
            await logAsync("Using signing identity: \(signIdentity)")
        }
        let quotedEntitlements = shellQuote(repoDir + "/entitlements.plist")

        shell("/usr/libexec/PlistBuddy -c \"Set :NSSpeechRecognitionUsageDescription 'SpliceKit uses speech recognition for transcript editing and command palette voice dictation inside Final Cut Pro.'\" '\(moddedApp)/Contents/Info.plist' 2>/dev/null || /usr/libexec/PlistBuddy -c \"Add :NSSpeechRecognitionUsageDescription string 'SpliceKit uses speech recognition for transcript editing and command palette voice dictation inside Final Cut Pro.'\" '\(moddedApp)/Contents/Info.plist' 2>/dev/null")
        shell("/usr/libexec/PlistBuddy -c \"Set :NSCameraUsageDescription 'SpliceKit LiveCam uses the camera for native webcam recording inside Final Cut Pro.'\" '\(moddedApp)/Contents/Info.plist' 2>/dev/null || /usr/libexec/PlistBuddy -c \"Add :NSCameraUsageDescription string 'SpliceKit LiveCam uses the camera for native webcam recording inside Final Cut Pro.'\" '\(moddedApp)/Contents/Info.plist' 2>/dev/null")
        shell("/usr/libexec/PlistBuddy -c \"Set :NSMicrophoneUsageDescription 'SpliceKit uses the microphone for LiveCam capture and command palette voice dictation inside Final Cut Pro.'\" '\(moddedApp)/Contents/Info.plist' 2>/dev/null || /usr/libexec/PlistBuddy -c \"Add :NSMicrophoneUsageDescription string 'SpliceKit uses the microphone for LiveCam capture and command palette voice dictation inside Final Cut Pro.'\" '\(moddedApp)/Contents/Info.plist' 2>/dev/null")

        let quotedIdentity = shellQuote(signIdentity)
        // Sign inside-out: any nested SpliceKit plug-in bundles → framework → app.
        let signSpliceKitBundles: (String) -> String = { ident in
            let bundlePaths = [
                moddedApp + "/Contents/PlugIns/Codecs/SpliceKitVP9Decoder.bundle",
                moddedApp + "/Contents/PlugIns/FormatReaders/SpliceKitMKVImport.bundle"
            ]
            let parts = bundlePaths
                .filter { FileManager.default.fileExists(atPath: $0) }
                .map { "codesign --force --options runtime --sign \(ident) '\($0)' 2>&1" }
            return parts.isEmpty ? "true" : parts.joined(separator: " && ")
        }
        // Strip extended attributes immediately before signing. Steps between
        // bundle copy and sign — insert_dylib rewriting the Mach-O, PlistBuddy
        // edits to Info.plist, file copies from quarantined sources — can leave
        // com.apple.FinderInfo or resource forks behind that trigger codesign's
        // "resource fork, Finder information, or similar detritus not allowed"
        // rejection.
        var signResult = shellResult("""
            (xattr -cr '\(moddedApp)' 2>/dev/null || true) && \
            \(signSpliceKitBundles(quotedIdentity)) && \
            codesign --force --options runtime --sign \(quotedIdentity) '\(moddedApp)/Contents/Frameworks/SpliceKit.framework' 2>&1 && \
            codesign --force --options runtime --sign \(quotedIdentity) --entitlements \(quotedEntitlements) '\(moddedApp)' 2>&1
            """)
        if signResult.status != 0 && signIdentity != "-" {
            await logAsync("Developer signing failed; retrying with ad-hoc signature (higher risk of macOS launch/security blocks)")
            if !signResult.output.isEmpty {
                await logAsync(String(signResult.output.suffix(400)))
            }
            signIdentity = "-"
            signResult = shellResult("""
                (xattr -cr '\(moddedApp)' 2>/dev/null || true) && \
                \(signSpliceKitBundles("-")) && \
                codesign --force --options runtime --sign - '\(moddedApp)/Contents/Frameworks/SpliceKit.framework' 2>&1 && \
                codesign --force --options runtime --sign - --entitlements \(quotedEntitlements) '\(moddedApp)' 2>&1
                """)
        }
        guard signResult.status == 0 else {
            throw PatchError.msg("Signing failed:\n\(signResult.output)")
        }
        if signIdentity == "-" {
            await logAsync("Applied ad-hoc signature")
        } else {
            await logAsync("Applied signature: \(signIdentity)")
        }

        let verify = shell("codesign --verify --verbose '\(moddedApp)' 2>&1")
        if verify.contains("valid") || verify.contains("satisfies") {
            await logAsync("Signature verified")
        } else {
            await logAsync("Signature note: \(verify)")
        }
        try await verifySignedEntitlements(of: moddedApp)
        await completeStepAsync(.signApp)

        // Step 7: Skip FCP's first-launch cloud content download dialog
        await setStepAsync(.configureDefaults)
        let cloudContentSnapshot = configureCloudContentDefaults(for: moddedApp)
        await logAsync("CloudContent defaults configured: \(cloudContentSnapshot)")
        await completeStepAsync(.configureDefaults)

        // Step 8: MCP
        await setStepAsync(.setupMCP)
        let mcpServer = repoDir + "/mcp/splicekit-mcp"
        if FileManager.default.fileExists(atPath: mcpServer) {
            await logAsync("MCP server: \(mcpServer)")
        }
        await completeStepAsync(.setupMCP)

        // Post-patch diagnostics — verify everything a user would need for bug reports
        await logAsync("\n--- Post-Patch Diagnostics ---")
        let osv = ProcessInfo.processInfo.operatingSystemVersion
        await logAsync("macOS: \(osv.majorVersion).\(osv.minorVersion).\(osv.patchVersion)")
        let fcpInfo = NSDictionary(contentsOfFile: moddedApp + "/Contents/Info.plist")
        await logAsync("FCP: \(fcpInfo?["CFBundleShortVersionString"] ?? "?") (build \(fcpInfo?["CFBundleVersion"] ?? "?"))")
        await logAsync("SpliceKit patcher: \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] ?? "?")")
        await logAsync("Signing identity used: \(signIdentity)")

        // Verify load command injection
        guard FinalCutBundle.linkage(of: URL(fileURLWithPath: moddedApp)) == .installed else {
            throw PatchError.msg("SpliceKit is missing from the Final Cut Pro copy.")
        }

        // Verify framework binary exists
        let fwBinary = moddedApp + "/Contents/Frameworks/SpliceKit.framework/Versions/A/SpliceKit"
        if FileManager.default.fileExists(atPath: fwBinary) {
            let attrs = try? FileManager.default.attributesOfItem(atPath: fwBinary)
            let size = (attrs?[.size] as? Int) ?? 0
            await logAsync("Framework binary: exists (\(size) bytes)")
        } else {
            await logAsync("WARNING: Framework binary NOT found at \(fwBinary)")
        }

        // Verify framework signature
        let fwVerify = shell("codesign -dvv '\(moddedApp)/Contents/Frameworks/SpliceKit.framework' 2>&1")
        for line in fwVerify.components(separatedBy: "\n") where line.contains("Authority=") || line.contains("TeamIdentifier=") || line.contains("Signature=") {
            await logAsync("Framework signing: \(line.trimmingCharacters(in: .whitespaces))")
        }

        await logAsync("Log saved to: ~/Library/Logs/SpliceKit/patcher.log")
        await logAsync("--- End Diagnostics ---")

        await setStepAsync(.done)
        await logAsync("\nSetup complete! You can now launch the enhanced Final Cut Pro.")
    }

    /// Update path: rebuild framework + tools, re-sign. Skips FCP copy and dylib injection.
    private nonisolated func runUpdate() async throws {
        let repoDir = await MainActor.run { self.repoDir }
        let moddedApp = await MainActor.run { self.moddedApp }

        // Mark skipped steps as complete
        await completeStepAsync(.checkPrereqs)
        await completeStepAsync(.copyApp)

        // Build dylib
        await setStepAsync(.buildDylib)
        let buildDir = NSTemporaryDirectory() + "SpliceKit_build"
        shell("mkdir -p '\(buildDir)'")

        // Use pre-built dylib from app bundle
        let bundledDylib = (Bundle.main.resourcePath ?? "") + "/SpliceKit"
        guard FileManager.default.fileExists(atPath: bundledDylib) else {
            throw PatchError.msg("Pre-built SpliceKit dylib not found in app bundle. Please re-download the patcher app.")
        }
        await logAsync("Using pre-built SpliceKit dylib")
        shell("cp '\(bundledDylib)' '\(buildDir)/SpliceKit'")

        await completeStepAsync(.buildDylib)

        // Install framework (overwrite existing binary)
        await setStepAsync(.installFramework)
        let fwDir = moddedApp + "/Contents/Frameworks/SpliceKit.framework"
        let resourcesDir = fwDir + "/Versions/A/Resources"
        shell("""
            rm -rf '\(fwDir)'
            mkdir -p '\(resourcesDir)'
            cp '\(buildDir)/SpliceKit' '\(fwDir)/Versions/A/SpliceKit'
            cd '\(fwDir)/Versions' && ln -sfn A Current
            cd '\(fwDir)' && ln -sfn Versions/Current/SpliceKit SpliceKit
            cd '\(fwDir)' && ln -sfn Versions/Current/Resources Resources
            """)
        if !FileManager.default.fileExists(atPath: resourcesDir) {
            try FileManager.default.createDirectory(atPath: resourcesDir,
                                                     withIntermediateDirectories: true)
        }

        let currentVersion = currentSpliceKitVersion()
        let patcherVersion = currentVersion.isEmpty ? "0.0.0" : currentVersion
        let plist = """
            <?xml version="1.0" encoding="UTF-8"?>
            <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "https://www.apple.com/DTDs/PropertyList-1.0.dtd">
            <plist version="1.0"><dict>
            <key>CFBundleIdentifier</key><string>com.splicekit.SpliceKit</string>
            <key>CFBundleName</key><string>SpliceKit</string>
            <key>CFBundleShortVersionString</key><string>\(patcherVersion)</string>
            <key>CFBundleVersion</key><string>\(patcherVersion)</string>
            <key>CFBundlePackageType</key><string>FMWK</string>
            <key>CFBundleExecutable</key><string>SpliceKit</string>
            </dict></plist>
            """
        try plist.write(toFile: resourcesDir + "/Info.plist", atomically: true, encoding: .utf8)

        await removeLegacyBRAWBundles(from: moddedApp)

        try await installCompanionResources(from: repoDir)

        await logAsync("Framework updated")
        await completeStepAsync(.installFramework)

        // Skip inject (load command already present)
        await completeStepAsync(.injectDylib)

        // Re-sign
        await setStepAsync(.signApp)
        var signIdentity = preferredSigningIdentity() ?? "-"
        if signIdentity == "-" {
            await logAsync("No local codesigning identity found; using ad-hoc signature (higher risk of macOS launch/security blocks)")
        } else {
            await logAsync("Using signing identity: \(signIdentity)")
        }
        let quotedEntitlements = shellQuote(repoDir + "/entitlements.plist")

        let quotedIdentity = shellQuote(signIdentity)
        // Sign inside-out: any nested SpliceKit plug-in bundles → framework → app.
        let signSpliceKitBundles: (String) -> String = { ident in
            let bundlePaths = [
                moddedApp + "/Contents/PlugIns/Codecs/SpliceKitVP9Decoder.bundle",
                moddedApp + "/Contents/PlugIns/FormatReaders/SpliceKitMKVImport.bundle"
            ]
            let parts = bundlePaths
                .filter { FileManager.default.fileExists(atPath: $0) }
                .map { "codesign --force --options runtime --sign \(ident) '\($0)' 2>&1" }
            return parts.isEmpty ? "true" : parts.joined(separator: " && ")
        }
        // Strip extended attributes immediately before signing. Steps between
        // bundle copy and sign — insert_dylib rewriting the Mach-O, PlistBuddy
        // edits to Info.plist, file copies from quarantined sources — can leave
        // com.apple.FinderInfo or resource forks behind that trigger codesign's
        // "resource fork, Finder information, or similar detritus not allowed"
        // rejection.
        var signResult = shellResult("""
            (xattr -cr '\(moddedApp)' 2>/dev/null || true) && \
            \(signSpliceKitBundles(quotedIdentity)) && \
            codesign --force --options runtime --sign \(quotedIdentity) '\(moddedApp)/Contents/Frameworks/SpliceKit.framework' 2>&1 && \
            codesign --force --options runtime --sign \(quotedIdentity) --entitlements \(quotedEntitlements) '\(moddedApp)' 2>&1
            """)
        if signResult.status != 0 && signIdentity != "-" {
            await logAsync("Developer signing failed; retrying with ad-hoc signature (higher risk of macOS launch/security blocks)")
            if !signResult.output.isEmpty {
                await logAsync(String(signResult.output.suffix(400)))
            }
            signIdentity = "-"
            signResult = shellResult("""
                (xattr -cr '\(moddedApp)' 2>/dev/null || true) && \
                \(signSpliceKitBundles("-")) && \
                codesign --force --options runtime --sign - '\(moddedApp)/Contents/Frameworks/SpliceKit.framework' 2>&1 && \
                codesign --force --options runtime --sign - --entitlements \(quotedEntitlements) '\(moddedApp)' 2>&1
                """)
        }
        guard signResult.status == 0 else {
            throw PatchError.msg("Signing failed:\n\(signResult.output)")
        }
        if signIdentity == "-" {
            await logAsync("Applied ad-hoc signature")
        } else {
            await logAsync("Applied signature: \(signIdentity)")
        }

        let verify = shell("codesign --verify --verbose '\(moddedApp)' 2>&1")
        if verify.contains("valid") || verify.contains("satisfies") {
            await logAsync("Signature verified")
        } else {
            await logAsync("Signature note: \(verify)")
        }
        try await verifySignedEntitlements(of: moddedApp)
        await completeStepAsync(.signApp)

        await setStepAsync(.configureDefaults)
        let cloudContentSnapshot = configureCloudContentDefaults(for: moddedApp)
        await logAsync("CloudContent defaults configured: \(cloudContentSnapshot)")
        await completeStepAsync(.configureDefaults)
        await completeStepAsync(.setupMCP)

        // Post-update diagnostics
        await logAsync("\n--- Post-Update Diagnostics ---")
        let osv = ProcessInfo.processInfo.operatingSystemVersion
        await logAsync("macOS: \(osv.majorVersion).\(osv.minorVersion).\(osv.patchVersion)")
        let fcpInfo = NSDictionary(contentsOfFile: moddedApp + "/Contents/Info.plist")
        await logAsync("FCP: \(fcpInfo?["CFBundleShortVersionString"] ?? "?") (build \(fcpInfo?["CFBundleVersion"] ?? "?"))")
        await logAsync("SpliceKit patcher: \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] ?? "?")")
        await logAsync("Signing identity used: \(signIdentity)")

        guard FinalCutBundle.linkage(of: URL(fileURLWithPath: moddedApp)) == .installed else {
            throw PatchError.msg("SpliceKit is missing from the Final Cut Pro copy.")
        }

        let fwBinary = moddedApp + "/Contents/Frameworks/SpliceKit.framework/Versions/A/SpliceKit"
        if FileManager.default.fileExists(atPath: fwBinary) {
            let attrs = try? FileManager.default.attributesOfItem(atPath: fwBinary)
            let size = (attrs?[.size] as? Int) ?? 0
            await logAsync("Framework binary: exists (\(size) bytes)")
        } else {
            await logAsync("WARNING: Framework binary NOT found")
        }

        await logAsync("Log saved to: ~/Library/Logs/SpliceKit/patcher.log")
        await logAsync("--- End Diagnostics ---")

        await setStepAsync(.done)
        await logAsync("\nSpliceKit updated! You can now launch Final Cut Pro.")
    }

    // MARK: - Helpers

    private nonisolated func verifySignedEntitlements(of appPath: String) async throws {
        guard let entitlements = PatcherEntitlements.read(from: URL(fileURLWithPath: appPath)) else {
            throw PatchError.msg("Unable to read the signed application entitlements.")
        }
        for line in entitlements.diagnosticLines { await logAsync(line) }
        if let key = entitlements.missingRequiredKey {
            throw PatchError.msg("Required entitlement missing or disabled: \(key)")
        }
    }

    // Shell helpers, bundle reading, and signing identity are in ShellHelpers.swift

    private nonisolated func cloudContentDefaultsDomain(for bundlePath: String) -> String {
        let bundleID = readBundleIdentifier(bundlePath)
        return bundleID.isEmpty ? "com.apple.FinalCut" : bundleID
    }

    private nonisolated func configureCloudContentDefaults(for bundlePath: String) -> String {
        let domain = cloudContentDefaultsDomain(for: bundlePath)
        CFPreferencesSetAppValue("CloudContentFirstLaunchCompleted" as CFString,
                                 kCFBooleanTrue,
                                 domain as CFString)
        CFPreferencesSetAppValue("FFCloudContentDisabled" as CFString,
                                 kCFBooleanTrue,
                                 domain as CFString)
        CFPreferencesAppSynchronize(domain as CFString)
        return cloudContentDefaultsSnapshot(for: domain)
    }

    private nonisolated func cloudContentDefaultsSnapshot(for domain: String) -> String {
        let firstLaunch = preferenceValueString(forKey: "CloudContentFirstLaunchCompleted", domain: domain)
        let disabled = preferenceValueString(forKey: "FFCloudContentDisabled", domain: domain)
        return "\(domain): CloudContentFirstLaunchCompleted=\(firstLaunch) FFCloudContentDisabled=\(disabled)"
    }

    private nonisolated func preferenceValueString(forKey key: String, domain: String) -> String {
        let value = CFPreferencesCopyAppValue(key as CFString, domain as CFString)
        if let bool = value as? Bool {
            return bool ? "true" : "false"
        }
        if let value {
            return String(describing: value)
        }
        return "unset"
    }

    private nonisolated func runtimeLogURL(named name: String) -> URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/SpliceKit")
            .appendingPathComponent(name)
    }

    private nonisolated func fileModificationDate(at url: URL) -> Date? {
        guard let values = try? url.resourceValues(forKeys: [.contentModificationDateKey]) else {
            return nil
        }
        return values.contentModificationDate
    }

    private nonisolated func iso8601(_ date: Date) -> String {
        ISO8601DateFormatter().string(from: date)
    }

    private nonisolated func tailOfTextFile(_ url: URL, maxCharacters: Int = 1200) -> String? {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else {
            return nil
        }
        if text.count <= maxCharacters {
            return text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let start = text.index(text.endIndex, offsetBy: -maxCharacters)
        return String(text[start...]).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private nonisolated func latestCrashReportURL(after launchTime: Date) -> URL? {
        let fm = FileManager.default
        var newestReport: (url: URL, modified: Date)?
        for directory in diagnosticReportDirectories() {
            guard let urls = try? fm.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: [.contentModificationDateKey],
                options: [.skipsHiddenFiles]
            ) else { continue }

            for url in urls {
                let filename = url.lastPathComponent
                guard filename.hasPrefix("Final Cut Pro"),
                      ["ips", "crash", "txt"].contains(url.pathExtension.lowercased()),
                      let modified = fileModificationDate(at: url),
                      modified >= launchTime.addingTimeInterval(-5) else {
                    continue
                }
                if newestReport == nil || modified > newestReport!.modified {
                    newestReport = (url, modified)
                }
            }
        }
        return newestReport?.url
    }

    private nonisolated func summarizeCrashReport(at url: URL) -> String {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else {
            return "Unable to read crash report."
        }

        let interestingPrefixes = [
            "Process:",
            "Path:",
            "Identifier:",
            "Version:",
            "Date/Time:",
            "Launch Time:",
            "Exception Type:",
            "Termination Reason:",
            "Triggered by Thread:",
            "Thread ",
            "Binary Images:"
        ]
        let keywords = ["CloudContent", "CloudKit", "ImagePlayground", "SIGTRAP", "SpliceKit"]
        var matches: [String] = []

        for rawLine in text.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { continue }
            if interestingPrefixes.contains(where: { line.hasPrefix($0) }) ||
                keywords.contains(where: { line.localizedCaseInsensitiveContains($0) }) {
                matches.append(line)
            }
            if matches.count >= 20 {
                break
            }
        }

        if matches.isEmpty {
            return String(text.prefix(1200)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return matches.joined(separator: "\n")
    }

    private func launchDiagnostics(launchTime: Date,
                                   spliceKitLogDateBeforeLaunch: Date?) -> [String] {
        var lines: [String] = []
        let logURL = runtimeLogURL(named: "splicekit.log")
        if let modified = fileModificationDate(at: logURL) {
            lines.append("SpliceKit log mtime after launch check: \(iso8601(modified))")
            let freshnessBaseline = spliceKitLogDateBeforeLaunch ?? launchTime
            if modified <= freshnessBaseline {
                lines.append("SpliceKit log did not change after launch. The injected dylib likely never initialized on this run.")
            } else {
                lines.append("SpliceKit log changed after launch. The injected dylib initialized on this run.")
            }
            if let tail = tailOfTextFile(logURL), !tail.isEmpty {
                lines.append("SpliceKit log tail:\n\(tail)")
            }
        } else {
            lines.append("SpliceKit log not found at \(logURL.path)")
        }

        if let crashURL = latestCrashReportURL(after: launchTime) {
            lines.append("Latest Final Cut Pro crash report: \(crashURL.path)")
            lines.append("Crash summary:\n\(summarizeCrashReport(at: crashURL))")
        } else {
            lines.append("No Final Cut Pro crash report newer than the launch time was found.")
        }

        return lines
    }

    /// Observe termination of an FCP instance launched via NSWorkspace.
    ///
    /// Unlike `Process()`, `NSWorkspace.openApplication` does not expose termination
    /// reason or exit status — we can only tell that the app terminated. We log
    /// runtime and re-run launchDiagnostics() so the splicekit.log tail and system
    /// log slice (which *do* capture crash signals) are still surfaced on early exit.
    private func observeLaunchedAppTermination(_ app: NSRunningApplication,
                                                launchTime: Date,
                                                spliceKitLogDateBeforeLaunch: Date?) {
        if let previous = launchedFCPTerminationObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(previous)
            launchedFCPTerminationObserver = nil
        }
        let targetPID = app.processIdentifier
        let observer = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let self,
                  let terminated = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  terminated.processIdentifier == targetPID else { return }
            Task { @MainActor in
                self.handleRunningAppTermination(
                    app: terminated,
                    launchTime: launchTime,
                    spliceKitLogDateBeforeLaunch: spliceKitLogDateBeforeLaunch
                )
            }
        }
        launchedFCPTerminationObserver = observer
    }

    private func handleRunningAppTermination(app: NSRunningApplication,
                                              launchTime: Date,
                                              spliceKitLogDateBeforeLaunch: Date?) {
        let runtime = Date().timeIntervalSince(launchTime)
        appendLog(String(format: "Final Cut Pro process %d terminated after %.1fs",
                         app.processIdentifier, runtime))
        if runtime < 90 {
            let diagnostics = launchDiagnostics(
                launchTime: launchTime,
                spliceKitLogDateBeforeLaunch: spliceKitLogDateBeforeLaunch
            )
            for line in diagnostics {
                appendLog(line)
            }
        }
        // Log a crash report for any termination, not just early exits, so a
        // mid-session crash still leaves a pointer in the patcher log.
        if let crashReport = latestCrashReportURL(after: launchTime) {
            appendLog("Final Cut Pro crash report: \(crashReport.path)")
        }
        if launchedFCPRunningApp?.processIdentifier == app.processIdentifier {
            launchedFCPRunningApp = nil
            launchMonitorTask?.cancel()
            launchMonitorTask = nil
        }
        isLaunchRequestPending = false
        if let observer = launchedFCPTerminationObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
            launchedFCPTerminationObserver = nil
        }
        syncModdedFCPRunningState()
    }

    private nonisolated func currentSpliceKitVersion() -> String {
        if let shortVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
           !shortVersion.isEmpty {
            return shortVersion
        }
        if let buildVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String,
           !buildVersion.isEmpty {
            return buildVersion
        }
        return ""
    }


    func appendLog(_ text: String) {
        log += text + "\n"
        patcherLogWrite(text)
    }

    private nonisolated func logAsync(_ text: String) async {
        patcherLogWrite(text)
        await MainActor.run { self.log += text + "\n" }
    }

    private nonisolated func setStepAsync(_ step: PatchStep) async {
        await MainActor.run { self.currentStep = step }
    }

    private nonisolated func completeStepAsync(_ step: PatchStep) async {
        await MainActor.run { _ = self.completedSteps.insert(step) }
    }
}
