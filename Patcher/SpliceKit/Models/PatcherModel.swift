// PatcherModel.swift -- Core model for the SpliceKit GUI patcher.
// Drives the wizard-style UI: welcome -> patching -> complete.
// Handles FCP edition detection, patch orchestration, and launch.

import SwiftUI
import AppKit
import UniformTypeIdentifiers

// MARK: - Types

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
        defer { try? handle.close() }
        do {
            try handle.seekToEnd()
            try handle.write(contentsOf: Data(line.utf8))
        } catch {
            // Keep the in-window log usable when the log volume is full.
        }
    }
}

// MARK: - Model

@MainActor
class PatcherModel: ObservableObject {
    @Published private(set) var inspection = PatchStatus()
    var status: InstallState { inspection.state }
    var needsRepair: Bool { inspection.needsRepair }
    var selectionIssue: String? { inspection.selectionIssue }
    var installedCopy: ManagedCopy? { inspection.copy }
    private var selectedEdition: String?
    @Published var currentStep: PatchStep?
    @Published var completedSteps: Set<PatchStep> = []
    @Published var log: String = ""
    @Published var isPatching = false
    @Published private(set) var isCancelling = false
    private var patchTask: Task<Void, Never>?
    @Published private(set) var toolsIssue: DeveloperToolsIssue?
    @Published private(set) var isRequestingTools = false
    @Published var errorMessage: String?
    var fcpVersion: String { inspection.fcpVersion }
    var stockFcpVersion: String { inspection.stockVersion }
    @Published var bridgeConnected = false
    @Published private(set) var operation: PatchOperation = .install
    var isUpdateMode: Bool { !operation.needsHelper }
    @Published var currentPanel: WizardPanel = .welcome
    @Published var isSharingCrashLog = false
    @Published var crashShareMessage: String?
    @Published var mcpSetupMessage: String?
    @Published private(set) var isLaunchInProgress = false
    @Published private(set) var isModdedFCPRunning = false

    /// True while SpliceKit is only passing through to Final Cut Pro.
    @Published private(set) var isOpeningDirectly = false
    @Published var opensFinalCutDirectly = UserDefaults.standard.object(forKey: "OpensFinalCutDirectly") as? Bool ?? true {
        didSet { UserDefaults.standard.set(opensFinalCutDirectly, forKey: "OpensFinalCutDirectly") }
    }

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
        guard inspection.canLaunch else { return false }
        guard !isPatching else { return false }
        guard !isLaunchInProgress else { return false }
        guard !isModdedFCPRunning else { return false }
        return true
    }

    func switchEdition(to path: String) {
        guard !isPatching, !isLaunchInProgress else { return }
        sourceApp = path
        selectedEdition = FinalCutBundle.identifier(of: URL(fileURLWithPath: path))
        UserDefaults.standard.set(path, forKey: "FinalCutPath")
        bridgeConnected = false
        errorMessage = nil
        checkStatus()
        currentPanel = status == .notInstalled ? .welcome : .complete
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
        guard FileManager.default.isExecutableFile(atPath: server.path), macho_best_slice(server.path, nil) == 0 else {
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

        switchEdition(to: url.path)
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
        // The edition chosen last time, then standard, then Creator Studio.
        let fm = FileManager.default
        if let chosen = UserDefaults.standard.string(forKey: "FinalCutPath"),
           FinalCutBundle.isFinalCut(URL(fileURLWithPath: chosen)) {
            sourceApp = chosen
        } else if fm.fileExists(atPath: Self.standardApp) {
            sourceApp = Self.standardApp
        } else if fm.fileExists(atPath: Self.creatorStudioApp) {
            sourceApp = Self.creatorStudioApp
        } else {
            sourceApp = Self.standardApp
        }
        destDir = PatchInstallation.folder(in: fm.homeDirectoryForCurrentUser).path

        // Use only this patcher's bundled resources, including its setup script.
        repoDir = Bundle.main.resourcePath ?? Bundle.main.bundlePath + "/Contents/Resources"

        DispatchQueue.main.async { [self] in
            if !fcpFound, let found = discoverFinalCut() {
                sourceApp = found
            }
            // Prioritize an interrupted replacement even if this Mac now
            // has only the other edition available in /Applications.
            let folder = URL(fileURLWithPath: destDir)
            if let recovery = PatchRecovery.pending(in: folder) {
                let source = URL(fileURLWithPath: sourceApp)
                selectedEdition = recovery.edition
                if source.lastPathComponent != recovery.name ||
                    FinalCutBundle.identifier(of: source) != recovery.edition {
                    sourceApp = folder.appendingPathComponent(recovery.name).path
                }
            }
            checkStatus()
            if status != .notInstalled && status != .unknown {
                currentPanel = .complete
            }
            openDirectlyIfReady()
        }
    }

    private func openDirectlyIfReady() {
        // Hold Option, or choose SpliceKit Settings in Final Cut Pro, to see the window.
        let settings = NSEvent.modifierFlags.contains(.option) || CommandLine.arguments.contains("--settings")
        switch StartupAction.decide(inspection, running: isModdedFCPRunning,
                                    enabled: opensFinalCutDirectly, settingsRequested: settings) {
        case .showWindow:
            return
        case .activate:
            let path = normalizedAppPath(moddedApp)
            NSWorkspace.shared.runningApplications.first {
                $0.bundleURL.map { normalizedAppPath($0.path) } == path
            }?.activate()
            NSApp.terminate(nil)
        case .launch:
            isOpeningDirectly = true
            Task { await openDirectly() }
        case .updateThenLaunch:
            start(.update)
            let update = patchTask
            Task {
                await update?.value
                guard status == .current, errorMessage == nil, toolsIssue == nil else { return }
                isOpeningDirectly = true
                await openDirectly()
            }
        }
    }

    /// Stay until the editor is up, so a failed launch still has somewhere to report.
    private func openDirectly() async {
        launch { [self] _ in
            isOpeningDirectly = false
            errorMessage = "Your Lua auto folder has scripts that run at startup. Choose Launch FCP to review them."
        }
        for _ in 0..<60 where isOpeningDirectly {
            try? await Task.sleep(for: .seconds(1))
            await pollBridgeStatus()
            if bridgeConnected && isOpeningDirectly {
                NSApp.terminate(nil)
                return
            }
            if errorMessage != nil { break }
            if !isLaunchInProgress && !isModdedFCPRunning {
                errorMessage = "Final Cut Pro closed while it was starting. Choose Window → Logs for details."
                break
            }
        }
        isOpeningDirectly = false
    }

    func stayOpen() {
        isOpeningDirectly = false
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

    func requestDeveloperTools() {
        guard toolsIssue?.canRequestInstaller == true, !isRequestingTools, !isPatching else { return }
        isRequestingTools = true
        Task {
            toolsIssue = await Task.detached { DeveloperToolsIssue.requestInstaller() }.value
            isRequestingTools = false
        }
    }

    func showRecoveryFolder() {
        let app = URL(fileURLWithPath: moddedApp)
        guard let saved = inspection.recovery, (try? PatchRecovery.read(for: app)) == saved else {
            errorMessage = "Recovery information changed. Reopen SpliceKit to check the installation."
            return
        }
        let parent = app.deletingLastPathComponent()
        let folder = saved.folder(in: parent)
        guard fileType(parent) == .typeDirectory, fileType(folder) == .typeDirectory else {
            errorMessage = "The recovery folder is unavailable. Keep the files in \(parent.path) and contact support."
            return
        }
        NSWorkspace.shared.activateFileViewerSelecting([folder])
    }

    /// Evaluate install state: is SpliceKit injected? Is it the current build? Is FCP up to date?
    func checkStatus() {
        defer { syncModdedFCPRunningState() }

        let app = URL(fileURLWithPath: moddedApp)
        let source = URL(fileURLWithPath: sourceApp)
        if selectedEdition == nil { selectedEdition = FinalCutBundle.identifier(of: source) }
        inspection = PatchStatus.inspect(source: source, app: app, edition: selectedEdition,
                                         version: currentSpliceKitVersion(), build: currentBuild)
        if let installedCopy {
            selectedEdition = installedCopy.edition
        } else {
            bridgeConnected = false
            if currentPanel == .complete { currentPanel = .welcome }
        }
    }

    /// Lightweight poll of the bridge connection state. Runs the `lsof` probe
    /// off the main thread and only updates `bridgeConnected` when it actually
    /// changes, so the StatusPanel's indicator light reflects FCP's live state
    /// without the user having to hit Refresh.
    func pollBridgeStatus() async {
        syncModdedFCPRunningState()
        let path = normalizedAppPath(moddedApp)
        guard let pid = NSWorkspace.shared.runningApplications.first(where: {
            guard let url = $0.bundleURL else { return false }
            return normalizedAppPath(url.path) == path
        })?.processIdentifier else {
            if bridgeConnected { bridgeConnected = false }
            return
        }
        let connected = await Task.detached {
            runCommand("/usr/sbin/lsof", ["-nP", "-a", "-p", String(pid), "-iTCP:9876", "-sTCP:LISTEN"]).status == 0
        }.value
        if !Task.isCancelled, normalizedAppPath(moddedApp) == path, connected != bridgeConnected {
            bridgeConnected = connected
        }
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
                case .success(let upload):
                    let pb = NSPasteboard.general
                    pb.clearContents()
                    let copied = pb.setString(upload.url, forType: .string)
                    self.crashShareMessage = (copied ? "Copied to clipboard: " : "Log link: ") + upload.url
                    if upload.skipped > 0 {
                        self.errorMessage = "Some logs couldn’t be shared. \(upload.skipped) file(s) were skipped."
                    }
                case .failure(let error):
                    self.crashShareMessage = nil
                    self.errorMessage = "Log share failed: \(error.localizedDescription)"
                }
            }
        }
    }

    private nonisolated func uploadSupportLogs() async -> Result<(url: String, skipped: Int), Error> {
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
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: file.url.path),
                  attributes[.type] as? FileAttributeType == .typeRegular else {
                lastError = PatchError.msg("A selected log is missing or isn’t a regular file.")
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
                let (_, response) = try await URLSession.shared.upload(for: request, fromFile: file.url)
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
        return .success(("https://filebin.net/\(bin)", files.count - uploadedCount))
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

    private var currentBuild: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? currentSpliceKitVersion()
    }

    private func requireClosedCopies() throws {
        let directory = normalizedAppPath(destDir) + "/"
        let running = NSWorkspace.shared.runningApplications.contains { app in
            guard let path = app.bundleURL?.path else { return false }
            return normalizedAppPath(path).hasPrefix(directory)
        }
        if isLaunchInProgress || running {
            throw PatchError.msg("Quit the SpliceKit copy of Final Cut Pro, then try again.")
        }
    }

    func start(_ operation: PatchOperation) {
        guard !isPatching, !isRequestingTools else { return }
        guard selectionIssue == nil, !operation.replacesCopy || installedCopy != nil,
              operation != .restore || inspection.canRestore else { return }
        self.operation = operation
        isPatching = true
        toolsIssue = nil
        errorMessage = nil
        log = ""
        currentStep = nil
        completedSteps = []
        currentPanel = .patching
        let installation = PatchInstallation(
            operation: operation, source: URL(fileURLWithPath: sourceApp),
            home: FileManager.default.homeDirectoryForCurrentUser,
            resources: URL(fileURLWithPath: repoDir),
            version: currentSpliceKitVersion(), build: currentBuild,
            selectedEdition: selectedEdition, selectedCopy: installedCopy,
            selectedRecovery: inspection.recovery, selectedPending: inspection.pending
        )
        patchTask = Task {
            defer {
                isPatching = false
                isCancelling = false
                patchTask = nil
            }
            do {
                try await installation.install(step: { [self] step in
                    if let currentStep { completedSteps.insert(currentStep) }
                    currentStep = step
                }, log: appendLog, checkRunning: requireClosedCopies)
                checkStatus()
                currentPanel = status == .notInstalled ? .welcome : .complete
            } catch let issue as DeveloperToolsIssue {
                toolsIssue = issue
                appendLog(issue.localizedDescription)
            } catch is CancellationError {
                errorMessage = "Setup cancelled. You can retry when you’re ready."
            } catch {
                errorMessage = error.localizedDescription
                appendLog("ERROR: \(error.localizedDescription)")
            }
        }
    }

    func cancel() {
        guard isPatching, currentStep != .publish, currentStep != .done else { return }
        isCancelling = true
        patchTask?.cancel()
    }

    func goBack() {
        toolsIssue = nil
        errorMessage = nil
        checkStatus()
        currentPanel = status == .notInstalled ? .welcome : .complete
    }

    func launch(reviewed: LuaLaunchReview? = nil, requestReview: (LuaLaunchReview) -> Void) {
        guard canLaunchFCP, let selected = installedCopy else { return }
        if let reviewed, reviewed.copy != selected {
            errorMessage = "The selected copy changed. Check your installation before launching."
            return
        }
        let appURL = URL(fileURLWithPath: moddedApp)
        let lock: InstallationLock
        do {
            lock = try InstallationLock(in: appURL.deletingLastPathComponent())
            checkStatus()
            guard canLaunchFCP, installedCopy == selected else {
                throw PatchError.msg(selectionIssue ?? "The Final Cut Pro copy changed. Check your installation before launching.")
            }
            try requireClosedCopies()
        } catch {
            errorMessage = error.localizedDescription
            return
        }
        let binary = moddedApp + "/Contents/MacOS/Final Cut Pro"
        let launchTime = Date()
        let spliceKitLogURL = runtimeLogURL(named: "splicekit.log")
        let spliceKitLogDateBeforeLaunch = fileModificationDate(at: spliceKitLogURL)

        appendLog("Launch binary: \(binary)")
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
        let config = NSWorkspace.OpenConfiguration()
        config.createsNewApplicationInstance = true
        config.activates = true

        do {
            try requireClosedCopies()
            try lock.checkAccess(to: appURL, source: URL(fileURLWithPath: sourceApp), confirmed: selected)
        } catch {
            errorMessage = error.localizedDescription
            return
        }
        // Release the lock while the user reads the guide or checks files.
        // An explicit launch from the sheet repeats all selection and access checks.
        if reviewed == nil,
           let review = LuaLaunchReview.required(in: FileManager.default.homeDirectoryForCurrentUser, for: selected) {
            requestReview(review)
            return
        }
        launchMonitorTask?.cancel()
        launchMonitorTask = nil
        errorMessage = nil
        isLaunchRequestPending = true
        isModdedFCPRunning = false
        isLaunchInProgress = true
        appendLog("Launching modded FCP...")

        NSWorkspace.shared.openApplication(at: appURL, configuration: config) { [weak self] runningApp, error in
            Task { @MainActor in
                // Hold the shared lock until LaunchServices completes the handoff,
                // even if the window closes or the request fails.
                defer { withExtendedLifetime(lock) {} }
                guard let self else { return }
                if let error = error {
                    self.isLaunchRequestPending = false
                    self.launchedFCPRunningApp = nil
                    self.isLaunchInProgress = false
                    self.syncModdedFCPRunningState()
                    self.errorMessage = error.localizedDescription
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

    func uninstall(_ confirmed: ManagedCopy) {
        guard !isPatching else { return }
        do {
            let selected = URL(fileURLWithPath: moddedApp)
            let lock = try InstallationLock(in: selected.deletingLastPathComponent())
            defer { withExtendedLifetime(lock) {} }
            try requireClosedCopies()
            guard installedCopy == confirmed else {
                throw PatchError.msg("The selected Final Cut Pro copy changed. Refresh and check the installation.")
            }
            try lock.checkAccess(to: selected, source: URL(fileURLWithPath: sourceApp), confirmed: confirmed)
            try FileManager.default.trashItem(at: selected, resultingItemURL: nil)
            appendLog("Moved \(selected.path) to the Trash.")
            errorMessage = nil
            checkStatus()
        } catch {
            errorMessage = error.localizedDescription
            appendLog("Error: \(error.localizedDescription)")
        }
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
}
