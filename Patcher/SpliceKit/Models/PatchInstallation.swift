import Darwin
import Foundation

enum PatchOperation { case install, update, rebuild }

enum PatchStep: String, CaseIterable {
    case checkPrereqs = "Checking prerequisites"
    case copyApp = "Preparing a separate Final Cut Pro copy"
    case installFramework = "Installing the SpliceKit framework"
    case verifyApp = "Checking the Final Cut Pro executable"
    case signApp = "Signing and verifying the copy"
    case installTools = "Preparing companion tools and scripts"
    case publish = "Saving the verified installation"
    case done = "Done"
}

private func fileType(_ url: URL) -> FileAttributeType? {
    (try? FileManager.default.attributesOfItem(atPath: url.path)[.type]) as? FileAttributeType
}

/// Keep old files intact until all copies and signature checks have succeeded.
/// Atomic swaps leave the originals in staging until the last swap succeeds.
struct PatchTransaction {
    let directory: URL
    private var changes: [(source: URL, target: URL, replacing: Bool)] = []
    private(set) var needsRecovery = false

    init(in parent: URL) throws {
        directory = parent.appendingPathComponent(".SpliceKit-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
    }

    mutating func add(_ source: URL, to target: URL, replacing: Bool) {
        changes.append((source, target, replacing))
    }

    mutating func publish() throws {
        for (index, change) in changes.enumerated() {
            let flags = change.replacing ? RENAME_SWAP : RENAME_EXCL
            guard renamex_np(change.source.path, change.target.path, UInt32(flags)) == 0 else {
                let reason = String(cString: strerror(errno))
                for previous in changes.prefix(index).reversed() {
                    let flags = previous.replacing ? RENAME_SWAP : RENAME_EXCL
                    if renamex_np(previous.target.path, previous.source.path, UInt32(flags)) != 0 {
                        needsRecovery = true
                    }
                }
                if needsRecovery {
                    throw PatchError.msg("Couldn’t restore every file. Keep the recovery folder at \(directory.path) and contact support.\n\(reason)")
                }
                throw PatchError.msg("Couldn’t save \(change.target.path). The previous installation was preserved.\n\(reason)")
            }
        }
    }

    func cleanUp() throws {
        if !needsRecovery { try FileManager.default.removeItem(at: directory) }
    }
}

struct PatchInstallation: Sendable {
    let operation: PatchOperation
    let source: URL
    let home: URL
    let resources: URL
    let version: String
    let build: String
    var run: CommandRunner = runCommand
    var signingIdentity: @Sendable () -> String? = preferredSigningIdentity
    var locateTool: @Sendable (String) -> String? = resolveExecutable(named:)

    private var folder: URL { home.appendingPathComponent("Applications/SpliceKit") }
    var destination: URL { folder.appendingPathComponent(source.lastPathComponent) }
    private var input: URL { operation == .update ? destination : source }

    static func isManagedCopy(_ app: URL) -> Bool {
        fileType(app) == .typeDirectory &&
            fileType(app.deletingLastPathComponent()) == .typeDirectory &&
            FinalCutBundle.isFinalCut(app) && FinalCutBundle.linkage(of: app) == .installed
    }

    private func checkDestination() throws {
        if operation == .install {
            guard fileType(destination) == nil else {
                throw PatchError.msg("Something already exists at \(destination.path). Move it aside in Finder and click Retry. SpliceKit won’t overwrite it.")
            }
        } else if !Self.isManagedCopy(destination) {
            throw PatchError.msg("The installed copy changed or is incomplete. Check \(destination.path) in Finder before trying again.")
        }
    }

    private func validate() throws {
        guard !version.isEmpty, !build.isEmpty,
              fileType(resources.appendingPathComponent("SpliceKit")) == .typeRegular,
              macho_best_slice(resources.appendingPathComponent("SpliceKit").path, nil) == 0,
              fileType(resources.appendingPathComponent("entitlements.plist")) == .typeRegular else {
            throw PatchError.msg("The patcher is incomplete. Download SpliceKit again.")
        }
        if let type = fileType(folder), type != .typeDirectory {
            throw PatchError.msg("Please check the SpliceKit folder at \(folder.path).")
        }
        try checkDestination()
        guard FinalCutBundle.isFinalCut(input), input.pathExtension.caseInsensitiveCompare("app") == .orderedSame,
              macho_best_slice(input.appendingPathComponent(FinalCutBundle.executable).path, nil) == 0 else {
            throw PatchError.msg("Choose a Final Cut Pro application compatible with this Mac.")
        }
        let minimum = readBundleValue("LSMinimumSystemVersion", bundlePath: input.path)
        let os = ProcessInfo.processInfo.operatingSystemVersion
        let current = "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)"
        if !minimum.isEmpty && minimum.compare(current, options: .numeric) == .orderedDescending {
            throw PatchError.msg("This version of Final Cut Pro requires macOS \(minimum) or later.")
        }
        if operation != .update {
            let original = source.resolvingSymlinksInPath().standardizedFileURL.path + "/"
            let root = folder.resolvingSymlinksInPath().standardizedFileURL.path + "/"
            guard !original.hasPrefix(root), !root.hasPrefix(original),
                  FinalCutBundle.linkage(of: source) == .stock else {
                throw PatchError.msg("Choose the original Final Cut Pro app outside ~/Applications/SpliceKit.")
            }
        }
    }

    func install(step: @MainActor (PatchStep) -> Void,
                 log: @escaping @MainActor (String) -> Void,
                 checkRunning: @MainActor () throws -> Void) async throws {
        let files = FileManager.default
        await step(.checkPrereqs)
        try await checkRunning()
        try validate()
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        var transaction = try PatchTransaction(in: folder)
        defer {
            let path = transaction.directory.path
            do { try transaction.cleanUp() } catch {
                Task { @MainActor in log("Couldn’t remove temporary files at \(path).") }
            }
        }
        try Task.checkCancellation()
        let helper = operation == .update ? nil :
            try SetupHelper(resources: resources, run: run).prepare(in: transaction.directory)
        try Task.checkCancellation()
        await step(.copyApp)
        let app = transaction.directory.appendingPathComponent(destination.lastPathComponent)
        await log("Preparing \(input.path) for \(destination.path)")
        try files.copyItem(at: input, to: app)
        try Task.checkCancellation()
        // Only mutate ordinary files and directories in the disposable copy.
        for path in ["", "Contents", "Contents/MacOS", "Contents/Frameworks"] {
            guard fileType(app.appendingPathComponent(path)) == .typeDirectory else {
                throw PatchError.msg("Unexpected folder in the Final Cut Pro copy: \(path)")
            }
        }
        for path in ["Contents/Info.plist", FinalCutBundle.executable] {
            guard fileType(app.appendingPathComponent(path)) == .typeRegular else {
                throw PatchError.msg("Unexpected file in the Final Cut Pro copy: \(path)")
            }
        }

        await step(.installFramework)
        try installFramework(in: app)
        try updateUsageDescriptions(in: app)
        try Task.checkCancellation()
        await step(.verifyApp)
        if let helper {
            let binary = app.appendingPathComponent(FinalCutBundle.executable)
            let result = run(helper.path, ["--inplace", "--all-yes", FinalCutBundle.dependency, binary.path])
            guard result.status == 0 else { throw PatchError.msg("Setup helper failed.\n\(result.output)") }
        }
        guard FinalCutBundle.linkage(of: app) == .installed else {
            throw PatchError.msg("SpliceKit is missing from one or more architectures of the Final Cut Pro copy.")
        }
        try Task.checkCancellation()
        await step(.signApp)
        let identity = signingIdentity() ?? "-"
        await log(identity == "-" ? "Using an ad-hoc signature." : "Using a local signing identity.")
        let entitlements = try signAndVerify(app, identity: identity)
        for line in entitlements.diagnosticLines { await log(line) }

        try Task.checkCancellation()
        await step(.installTools)
        try stageCompanions(in: &transaction)
        try await checkRunning()
        try checkDestination()
        try Task.checkCancellation()
        await step(.publish)
        try Task.checkCancellation()
        transaction.add(app, to: destination, replacing: operation != .install)
        try transaction.publish()
        await log("Installed SpliceKit \(version) (build \(build)) for Final Cut Pro \(readBundleVersion(destination.path)).")
        await step(.done)
    }

    private func installFramework(in app: URL) throws {
        let files = FileManager.default
        let root = app.appendingPathComponent(FinalCutBundle.framework)
        if fileType(root) != nil { try files.removeItem(at: root) }
        let versionFolder = root.appendingPathComponent("Versions/A")
        let info = versionFolder.appendingPathComponent("Resources")
        try files.createDirectory(at: info, withIntermediateDirectories: true)
        try files.copyItem(at: resources.appendingPathComponent("SpliceKit"), to: versionFolder.appendingPathComponent("SpliceKit"))
        try files.copyItem(at: resources.appendingPathComponent("Lua-LICENSE.txt"), to: info.appendingPathComponent("Lua-LICENSE.txt"))
        for (name, target) in [("Versions/Current", "A"), ("SpliceKit", "Versions/Current/SpliceKit"),
                               ("Resources", "Versions/Current/Resources")] {
            try files.createSymbolicLink(atPath: root.appendingPathComponent(name).path, withDestinationPath: target)
        }
        let metadata = ["CFBundleIdentifier": "com.splicekit.SpliceKit", "CFBundleName": "SpliceKit",
                        "CFBundleShortVersionString": version, "CFBundleVersion": build,
                        "CFBundlePackageType": "FMWK", "CFBundleExecutable": "SpliceKit"]
        try PropertyListSerialization.data(fromPropertyList: metadata, format: .xml, options: 0)
            .write(to: info.appendingPathComponent("Info.plist"), options: .atomic)
        // Remove only the obsolete SpliceKit BRAW components of older copies.
        for path in ["Contents/PlugIns/Codecs/SpliceKitBRAWDecoder.bundle",
                     "Contents/PlugIns/FormatReaders/SpliceKitBRAWImport.bundle",
                     "Contents/Extensions/SpliceKitBRAWRAWProcessor.appex"] {
            let url = app.appendingPathComponent(path)
            if fileType(url) != nil {
                try requireLocal(url, in: app)
                try files.removeItem(at: url)
            }
        }
    }

    private func requireLocal(_ url: URL, in app: URL) throws {
        guard url.resolvingSymlinksInPath().path.hasPrefix(app.resolvingSymlinksInPath().path + "/") else {
            throw PatchError.msg("Unexpected link outside the Final Cut Pro copy: \(url.path)")
        }
    }

    private func updateUsageDescriptions(in app: URL) throws {
        let url = app.appendingPathComponent("Contents/Info.plist")
        var format = PropertyListSerialization.PropertyListFormat.xml
        guard var info = try PropertyListSerialization.propertyList(from: Data(contentsOf: url), format: &format) as? [String: Any] else {
            throw PatchError.msg("Couldn’t read Final Cut Pro’s Info.plist.")
        }
        info["NSSpeechRecognitionUsageDescription"] = "SpliceKit uses speech recognition for transcript editing and command palette voice dictation inside Final Cut Pro."
        info["NSCameraUsageDescription"] = "SpliceKit LiveCam uses the camera for native webcam recording inside Final Cut Pro."
        info["NSMicrophoneUsageDescription"] = "SpliceKit uses the microphone for LiveCam capture and command palette voice dictation inside Final Cut Pro."
        try PropertyListSerialization.data(fromPropertyList: info, format: format, options: 0).write(to: url, options: .atomic)
    }

    private func signAndVerify(_ app: URL, identity: String) throws -> PatcherEntitlements {
        func codesign(_ args: [String]) throws {
            let result = run("/usr/bin/codesign", args)
            guard result.status == 0 else { throw PatchError.msg("Signing or verification failed.\n\(result.output)") }
        }
        // Remove only signing detritus from the staged copy. Keep quarantine.
        for attribute in ["com.apple.FinderInfo", "com.apple.ResourceFork"] {
            _ = run("/usr/bin/xattr", ["-drs", attribute, app.path])
        }
        let sign = ["--force", "--options", "runtime", "--sign", identity]
        let framework = app.appendingPathComponent(FinalCutBundle.framework)
        for path in ["Contents/PlugIns/Codecs/SpliceKitVP9Decoder.bundle",
                     "Contents/PlugIns/FormatReaders/SpliceKitMKVImport.bundle"] {
            let url = app.appendingPathComponent(path)
            if fileType(url) != nil {
                try requireLocal(url, in: app)
                try codesign(sign + [url.path])
            }
        }
        try codesign(sign + [framework.path])
        try codesign(sign + ["--entitlements", resources.appendingPathComponent("entitlements.plist").path, app.path])
        try codesign(["--verify", "--verbose", framework.path])
        try codesign(["--verify", "--verbose", app.path])
        guard let entitlements = PatcherEntitlements.read(from: app) else {
            throw PatchError.msg("Unable to read the signed application entitlements.")
        }
        if let key = entitlements.missingRequiredKey {
            throw PatchError.msg("Required entitlement missing or disabled: \(key)")
        }
        return entitlements
    }

    private func stageCompanions(in transaction: inout PatchTransaction) throws {
        let files = FileManager.default
        let tools = folder.appendingPathComponent("tools")
        let bundled = resources.appendingPathComponent("tools")
        try requireDirectory(tools)
        let packages = ["parakeet-transcriber", "whisper-transcriber"]
        let names = ["silence-detector", "structure-analyzer", "beat-detector", "SpliceKitMixer"] + packages
        let bundles = try files.contentsOfDirectory(atPath: bundled.path).filter { $0.hasSuffix(".bundle") }
        for name in names + bundles {
            let item = bundled.appendingPathComponent(name)
            let staged = transaction.directory.appendingPathComponent(name)
            let target = tools.appendingPathComponent(name)
            if packages.contains(name), fileType(item) == .typeDirectory {
                // Only update the supplied sources. Leave other cache files intact.
                let cache = home.appendingPathComponent("Library/Caches/SpliceKit/tools").appendingPathComponent(name)
                try requireDirectory(cache)
                try stageFiles(from: item, to: cache, replace: true, in: &transaction)
                continue
            }
            if !bundles.contains(name) && (fileType(item) != .typeRegular || !files.isExecutableFile(atPath: item.path)) {
                throw PatchError.msg("The bundled \(name) tool is missing or unusable. Download SpliceKit again.")
            }
            if let existing = fileType(target), existing != fileType(item) {
                throw PatchError.msg("An unexpected item exists at \(target.path). Move it aside and click Retry.")
            }
            try files.copyItem(at: item, to: staged)
            transaction.add(staged, to: target, replacing: fileType(target) != nil)
        }
        for name in ["yt-dlp", "ffmpeg"] {
            let target = tools.appendingPathComponent(name)
            guard fileType(target) == nil, let resolved = locateTool(name), resolved != target.path else { continue }
            let staged = transaction.directory.appendingPathComponent(name)
            try files.createSymbolicLink(atPath: staged.path, withDestinationPath: resolved)
            transaction.add(staged, to: target, replacing: false)
        }

        let lua = home.appendingPathComponent("Library/Application Support/SpliceKit/lua")
        try requireDirectory(lua)
        try requireDirectory(lua.appendingPathComponent("auto"))
        try stageFiles(from: resources.appendingPathComponent("Scripts/lua"), to: lua, replace: false, in: &transaction)
    }

    private func requireDirectory(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        if fileType(url) != .typeDirectory {
            throw PatchError.msg("Expected a folder at \(url.path).")
        }
    }

    private func stageFiles(from source: URL, to folder: URL, replace: Bool, in transaction: inout PatchTransaction) throws {
        let files = FileManager.default
        for item in try files.contentsOfDirectory(at: source, includingPropertiesForKeys: nil, options: .skipsHiddenFiles) {
            let target = folder.appendingPathComponent(item.lastPathComponent)
            if fileType(item) == .typeDirectory {
                try requireDirectory(target)
                try stageFiles(from: item, to: target, replace: replace, in: &transaction)
            } else if fileType(target) == nil || (replace && fileType(target) == .typeRegular) {
                let staged = transaction.directory.appendingPathComponent(UUID().uuidString)
                try files.copyItem(at: item, to: staged)
                transaction.add(staged, to: target, replacing: replace && fileType(target) != nil)
            }
        }
    }
}
