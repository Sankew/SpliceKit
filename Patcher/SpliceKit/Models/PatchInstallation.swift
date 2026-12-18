import Darwin
import Foundation

enum PatchOperation {
    case install, update, rebuild, restore

    var needsHelper: Bool { self == .install || self == .rebuild }
    var replacesCopy: Bool { self == .rebuild || self == .update }
}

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

func fileType(_ url: URL) -> FileAttributeType? {
    (try? FileManager.default.attributesOfItem(atPath: url.path)[.type]) as? FileAttributeType
}

/// Bind a choice to the actual edition and directory, even when a second
/// original or a different enhanced copy has the same filename.
struct ManagedCopy: Equatable, Sendable {
    let edition: String
    let device: dev_t
    let inode: ino_t

    init?(_ app: URL) {
        var info = stat()
        guard lstat(app.path, &info) == 0,
              fileType(app) == .typeDirectory, fileType(app.deletingLastPathComponent()) == .typeDirectory,
              let edition = FinalCutBundle.identifier(of: app),
              FinalCutBundle.linkage(of: app) == .installed else { return nil }
        self.edition = edition
        device = info.st_dev
        inode = info.st_ino
    }

    static func selected(at app: URL, source: URL, edition: String?, matching prior: Self? = nil) throws -> Self {
        guard let copy = Self(app) else {
            throw PatchError.msg("The installed copy changed or is incomplete. Check \(app.path) in Finder before trying again.")
        }
        // A disconnected original is fine. If present, it must be the same edition.
        guard edition == nil || edition == copy.edition,
              fileType(source) == nil || FinalCutBundle.identifier(of: source) == copy.edition else {
            throw PatchError.msg("A different Final Cut Pro edition already uses \(app.path). Choose the matching app or an original with a different filename.")
        }
        guard prior == nil || prior == copy else {
            throw PatchError.msg("The selected Final Cut Pro copy changed. Refresh and check the installation.")
        }
        return copy
    }
}

/// Keep old files intact until all copies and signature checks have succeeded.
/// Keep the originals in staging until every replacement succeeds.
struct PatchTransaction {
    private let identifier = UUID()
    let directory: URL
    typealias Move = @Sendable (URL, URL, UInt32) -> Int32
    typealias Volume = @Sendable (URL) throws -> dev_t
    private let volume: Volume
    private var staging: [dev_t: URL]
    var recoveryPaths: String { staging.values.map(\.path).sorted().joined(separator: "\n") }

    static func move(_ source: URL, _ target: URL, _ flags: UInt32) -> Int32 {
        renamex_np(source.path, target.path, flags)
    }

    static func device(_ folder: URL) throws -> dev_t {
        var info = stat()
        guard lstat(folder.path, &info) == 0 else {
            throw PatchError.msg("Can’t check the volume containing \(folder.path).")
        }
        return info.st_dev
    }

    // All editions share the tools directory. A single marker gates launch
    // across editions without replaying old paths or deleting recovery folders.
    private static let marker = ".SpliceKit-install-pending"
    private static let markerData = Data("SpliceKit installation pending v1\n".utf8)

    static func needsRepair(in parent: URL) -> Bool {
        fileType(parent.appendingPathComponent(marker)) != nil
    }

    private var changes: [(source: URL, target: URL, replacing: Bool)] = []
    private(set) var needsRecovery = false

    init(in parent: URL, volume: @escaping Volume = PatchTransaction.device) throws {
        self.volume = volume
        directory = parent.appendingPathComponent(".SpliceKit-\(identifier.uuidString)")
        staging = [try volume(parent): directory]
        try Self.createStaging(directory)
    }

    private static func createStaging(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
    }

    // Applications, Library and even individual cache folders can be on
    // separate volumes. Every forward and reverse rename must stay local.
    mutating func stagingDirectory(for folder: URL) throws -> URL {
        let device = try volume(folder)
        if let existing = staging[device] { return existing }
        let local = folder.appendingPathComponent(directory.lastPathComponent)
        try Self.createStaging(local)
        staging[device] = local
        return local
    }

    mutating func add(_ source: URL, to target: URL, replacing: Bool) {
        changes.append((source, target, replacing))
    }

    /// Preserve the original errno if replacement fails. HFS+ supports exclusive
    /// renames but not RENAME_SWAP. The pending marker covers the short gap
    /// between moves on such volumes, including an interruption during rollback.
    private mutating func transfer(_ source: URL, to target: URL, replacing: Bool,
                                   stagingDirectory: URL, using move: Move,
                                   prepareFallback: () throws -> URL? = { nil }) throws {
        let exclusive = UInt32(RENAME_EXCL)
        let flags = replacing ? UInt32(RENAME_SWAP) : exclusive
        if move(source, target, flags) == 0 { return }
        let failure = errno
        guard replacing, failure == ENOTSUP || failure == EOPNOTSUPP else {
            throw PatchError.msg(String(cString: strerror(failure)))
        }

        // Leave the old item at the staged path, just as a successful swap
        // would. Never overwrite another file that appeared between moves.
        let temporary = try prepareFallback() ?? stagingDirectory.appendingPathComponent(UUID().uuidString)
        guard move(source, temporary, exclusive) == 0 else {
            throw PatchError.msg(String(cString: strerror(errno)))
        }
        guard move(target, source, exclusive) == 0 else {
            let reason = errno
            if move(temporary, source, exclusive) != 0 { needsRecovery = true }
            throw PatchError.msg(String(cString: strerror(reason)))
        }
        guard move(temporary, target, exclusive) == 0 else {
            let reason = errno
            if move(source, target, exclusive) != 0 || move(temporary, source, exclusive) != 0 {
                needsRecovery = true
            }
            throw PatchError.msg(String(cString: strerror(reason)))
        }
    }

    mutating func publish(using move: Move = PatchTransaction.move, app: ManagedCopy? = nil,
                          prior: PatchRecovery? = nil, beforeLast: () throws -> Void = {}) throws {
        let parent = directory.deletingLastPathComponent()
        let pending = parent.appendingPathComponent(Self.marker)
        let repairing = Self.needsRepair(in: parent)
        if !repairing {
            let staged = directory.appendingPathComponent(Self.marker)
            try Self.markerData.write(to: staged)
            guard Self.move(staged, pending, UInt32(RENAME_EXCL)) == 0 else {
                throw PatchError.msg("Couldn’t start saving the installation. Check \(parent.path) and retry.")
            }
        }
        // Lock only for the short publication phase. A crash releases the lock
        // but leaves the marker, including during a failed repair attempt.
        guard fileType(pending) == .typeRegular else {
            throw PatchError.msg("Unexpected item at \(pending.path). Move it aside in Finder and retry.")
        }
        let lock = open(pending.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_EXLOCK | O_CLOEXEC)
        guard lock >= 0 else {
            throw PatchError.msg("Can’t lock \(pending.path). Close any other patchers and retry.")
        }
        defer { close(lock) }
        var original = stat()
        let handle = FileHandle(fileDescriptor: lock, closeOnDealloc: false)
        guard fstat(lock, &original) == 0, original.st_size == Self.markerData.count,
              try handle.read(upToCount: Self.markerData.count) == Self.markerData else {
            throw PatchError.msg("Unexpected item at \(pending.path). Move it aside in Finder and retry.")
        }
        func clearMarker() throws {
            var current = stat()
            guard lstat(pending.path, &current) == 0, current.st_ino == original.st_ino,
                  current.st_dev == original.st_dev, unlink(pending.path) == 0 else {
                throw PatchError.msg("Couldn’t clear \(pending.path). Go back and repair the installation.")
            }
        }

        let transaction = identifier
        var created: PatchRecovery?
        for (index, change) in changes.enumerated() {
            let last = index == changes.count - 1
            do {
                if last { try beforeLast() }
                try transfer(change.source, to: change.target, replacing: change.replacing,
                             stagingDirectory: change.source.deletingLastPathComponent(), using: move) {
                    // The app is always last. The old copy is still live here.
                    // Only the non-atomic fallback needs a recovery record.
                    guard last, let app else { return nil }
                    let record = PatchRecovery(name: change.target.lastPathComponent, edition: app.edition,
                                               transaction: transaction, incomingInode: app.inode)
                    try prior?.clear(in: parent)
                    try record.save(in: parent)
                    created = record
                    return record.incoming(in: parent)
                }
            } catch {
                let reason = error.localizedDescription
                for previous in changes.prefix(index).reversed() {
                    do {
                        try transfer(previous.target, to: previous.source, replacing: previous.replacing,
                                     stagingDirectory: previous.source.deletingLastPathComponent(), using: move)
                    } catch {
                        needsRecovery = true
                    }
                }
                if needsRecovery {
                    throw PatchError.msg("Couldn’t restore every file. Keep each recovery folder below and contact support.\n\(recoveryPaths)\n\(reason)")
                }
                try created?.clear(in: parent)
                if !repairing { try clearMarker() }
                throw PatchError.msg("Couldn’t save \(change.target.path). The previous files were preserved.\n\(reason)")
            }
        }
        do {
            try (created ?? prior)?.clear(in: parent)
            try clearMarker()
        } catch {
            needsRecovery = true
            throw PatchError.msg("\(error.localizedDescription)\nKeep the recovery files at \(recoveryPaths).")
        }
    }

    func cleanUp() throws {
        guard !needsRecovery else { return }
        var failure: Error?
        for folder in staging.values {
            do { try FileManager.default.removeItem(at: folder) }
            catch { failure = error }
        }
        if let failure { throw failure }
    }
}

struct PatchInstallation: Sendable {
    let operation: PatchOperation
    let source: URL
    let home: URL
    let resources: URL
    let version: String
    let build: String
    var selectedEdition: String?
    var selectedCopy: ManagedCopy?
    var selectedRecovery: PatchRecovery?
    var run: CommandRunner = runCommand
    var signingIdentity: @Sendable () -> String? = preferredSigningIdentity
    var locateTool: @Sendable (String) -> String? = resolveExecutable(named:)
    var move: PatchTransaction.Move = PatchTransaction.move
    var volume: PatchTransaction.Volume = PatchTransaction.device

    private var folder: URL { home.appendingPathComponent("Applications/SpliceKit") }
    var destination: URL { folder.appendingPathComponent(source.lastPathComponent) }

    private func checkDestination(matching expected: ManagedCopy?) throws -> ManagedCopy? {
        if !operation.replacesCopy {
            guard fileType(destination) == nil else {
                throw PatchError.msg("Something already exists at \(destination.path). Choose a different filename. SpliceKit won’t overwrite it.")
            }
            return nil
        }
        return try ManagedCopy.selected(at: destination, source: source, edition: selectedEdition, matching: expected)
    }

    private func validate() throws -> (copy: ManagedCopy?, edition: String, input: URL, recovery: PatchRecovery?) {
        guard !version.isEmpty, !build.isEmpty,
              fileType(resources.appendingPathComponent("SpliceKit")) == .typeRegular,
              macho_best_slice(resources.appendingPathComponent("SpliceKit").path, nil) == 0,
              fileType(resources.appendingPathComponent("entitlements.plist")) == .typeRegular else {
            throw PatchError.msg("The patcher is incomplete. Download SpliceKit again.")
        }
        if let type = fileType(folder), type != .typeDirectory {
            throw PatchError.msg("Please check the SpliceKit folder at \(folder.path).")
        }
        let copy = try checkDestination(matching: selectedCopy)
        let recovery = try PatchRecovery.read(for: destination)
        guard recovery == selectedRecovery else {
            throw PatchError.msg("Recovery information changed. Go back and check the installation before retrying.")
        }
        try recovery?.requireEdition(selectedEdition)
        try recovery?.requireEdition(FinalCutBundle.identifier(of: source))
        let input: URL
        switch operation {
        case .install, .rebuild:
            input = source
        case .update:
            input = destination
        case .restore:
            guard let recovery else {
                throw PatchError.msg("No recovery record found for this app. Choose the original to install again.")
            }
            input = try recovery.verifiedInput(in: folder, run: run)
        }
        guard let edition = FinalCutBundle.identifier(of: input),
              selectedEdition == nil || selectedEdition == edition,
              copy == nil || copy?.edition == edition,
              input.pathExtension.caseInsensitiveCompare("app") == .orderedSame,
              macho_best_slice(input.appendingPathComponent(FinalCutBundle.executable).path, nil) == 0 else {
            throw PatchError.msg("Choose a Final Cut Pro application compatible with this Mac.")
        }
        let minimum = readBundleValue("LSMinimumSystemVersion", bundlePath: input.path)
        let os = ProcessInfo.processInfo.operatingSystemVersion
        let current = "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)"
        if !minimum.isEmpty && minimum.compare(current, options: .numeric) == .orderedDescending {
            throw PatchError.msg("This version of Final Cut Pro requires macOS \(minimum) or later.")
        }
        try recovery?.requireEdition(edition)
        if operation.needsHelper {
            let original = source.resolvingSymlinksInPath().standardizedFileURL.path + "/"
            let root = folder.resolvingSymlinksInPath().standardizedFileURL.path + "/"
            guard !original.hasPrefix(root), !root.hasPrefix(original),
                  FinalCutBundle.linkage(of: source) == .stock else {
                throw PatchError.msg("Choose the original Final Cut Pro app outside ~/Applications/SpliceKit.")
            }
        }
        return (copy, edition, input, recovery)
    }

    func install(step: @MainActor (PatchStep) -> Void,
                 log: @escaping @MainActor (String) -> Void,
                 checkRunning: @MainActor () throws -> Void) async throws {
        let files = FileManager.default
        await step(.checkPrereqs)
        try await checkRunning()
        let selection = try validate()
        let input = selection.input
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        var transaction = try PatchTransaction(in: folder, volume: volume)
        defer {
            let path = transaction.recoveryPaths
            do { try transaction.cleanUp() } catch {
                Task { @MainActor in log("Couldn’t remove temporary files at \(path).") }
            }
        }
        try Task.checkCancellation()
        let helper = operation.needsHelper ?
            try SetupHelper(resources: resources, run: run).prepare(in: transaction.directory) : nil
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
        guard let prepared = ManagedCopy(app), prepared.edition == selection.edition,
              FinalCutBundle.hasCompatibleFramework(in: app) else {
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
        _ = try checkDestination(matching: selection.copy)
        try Task.checkCancellation()
        await step(.publish)
        try Task.checkCancellation()
        transaction.add(app, to: destination, replacing: operation.replacesCopy)
        try transaction.publish(using: move, app: prepared, prior: selection.recovery) {
            _ = try checkDestination(matching: selection.copy)
            guard try PatchRecovery.read(for: destination) == selection.recovery else {
                throw PatchError.msg("Recovery information changed. Go back and check the installation.")
            }
            try selection.recovery?.requireEdition(FinalCutBundle.identifier(of: source))
        }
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
        let toolStaging = try transaction.stagingDirectory(for: tools)
        let packages = ["parakeet-transcriber", "whisper-transcriber"]
        let names = ["silence-detector", "structure-analyzer", "beat-detector", "SpliceKitMixer"] + packages
        let bundles = try files.contentsOfDirectory(atPath: bundled.path).filter { $0.hasSuffix(".bundle") }
        for name in names + bundles {
            let item = bundled.appendingPathComponent(name)
            let staged = toolStaging.appendingPathComponent(name)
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
            let staged = toolStaging.appendingPathComponent(name)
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
                let staged = try transaction.stagingDirectory(for: folder).appendingPathComponent(UUID().uuidString)
                try files.copyItem(at: item, to: staged)
                transaction.add(staged, to: target, replacing: replace && fileType(target) != nil)
            }
        }
    }
}
