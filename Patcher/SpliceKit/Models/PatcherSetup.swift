import CryptoKit
import Darwin
import Foundation
import MachO

enum PatchError: LocalizedError {
    case msg(String)

    var errorDescription: String? {
        switch self { case .msg(let message): return message }
    }
}

enum DeveloperToolsIssue: LocalizedError {
    case missing
    case missingXcode(String)
    case repair(String)
    case requested
    case requestFailed(String)

    var canRequestInstaller: Bool {
        if case .missing = self { return true }
        return false
    }

    var errorDescription: String? {
        switch self {
        case .missing:
            return "Apple’s free Command Line Tools are missing or incomplete. SpliceKit needs them to build a small helper for this copy of Final Cut Pro."
        case .missingXcode(let path):
            return "The selected Xcode is missing or has moved.\n\(path)\n\nOpen your current Xcode and check Settings → Locations → Command Line Tools. If you removed Xcode, ask your Mac administrator to reset the system-wide developer selection to its default (xcode-select --reset)."
        case .repair(let detail):
            return "The selected tools couldn’t build the helper. Check System Settings → General → Software Update for Command Line Tools and SDK updates. If you use Xcode, open it to finish setup and check Settings → Locations → Command Line Tools.\n\n\(detail)"
        case .requested:
            return "Installation requested. In Apple’s window click Install, review the license and click Done when installation finishes. Then click Retry. If you cancel, you can return later."
        case .requestFailed(let detail):
            return "macOS couldn’t start installation. If the installer is already open, finish it and click Retry. Otherwise check Software Update or follow Apple’s instructions.\n\n\(detail)"
        }
    }

    static func requestInstaller(run: CommandRunner = runCommand) -> Self {
        let result = run("/usr/bin/xcode-select", ["--install"])
        return result.status == 0 ? .requested : .requestFailed(result.output)
    }
}

struct SetupHelper {
    let resources: URL
    var run: CommandRunner = runCommand

    // Only a new copy needs this helper. Never execute an old shared /tmp file.
    func prepare(in directory: URL) throws -> URL {
        let bundled = resources.appendingPathComponent("tools/insert_dylib")
        if FileManager.default.isExecutableFile(atPath: bundled.path),
           macho_best_slice(bundled.path, nil) == 0 {
            return bundled
        }
        let check = resources.appendingPathComponent("developer-tools.sh")
        let probe = run("/bin/bash", [check.path, "patcher"])
        // Only missing or incomplete standalone tools offer Apple's installer.
        // A shell failure (often 1) or a full temporary volume needs a different remedy.
        switch probe.status {
        case 0: break
        case 10: throw DeveloperToolsIssue.missing
        case 4: throw DeveloperToolsIssue.missingXcode(probe.output.trimmingCharacters(in: .whitespacesAndNewlines))
        case 2: throw DeveloperToolsIssue.repair(probe.output)
        case 3: throw PatchError.msg("Check free space and write access to the temporary folder, then click Retry.\n\n\(probe.output)")
        default: throw PatchError.msg("The developer tools check couldn’t run. Check the error below and click Retry.\n\n\(probe.output)")
        }
        try Task.checkCancellation()

        // Pin both the upstream revision and the individual source file.
        let revision = "ce8b08ccc71bf3dd832b5b0c3296284dd2940f86"
        let digest = "bdd1b4342fbe5e8b79052dc1f979d7cb7fa5494d49fc62217e3b846601065f00"
        let source = directory.appendingPathComponent("main.c")
        let helper = directory.appendingPathComponent("insert_dylib")
        let download = run("/usr/bin/curl", ["-q", "-fsS", "--max-time", "60", "-o", source.path,
            "https://raw.githubusercontent.com/tyilo/insert_dylib/\(revision)/insert_dylib/main.c"])
        guard download.status == 0 else {
            throw PatchError.msg("Couldn’t download the setup helper. Check your internet connection and click Retry.\n\(download.output)")
        }
        let hash = SHA256.hash(data: try Data(contentsOf: source)).map { String(format: "%02x", $0) }.joined()
        guard hash == digest else {
            throw PatchError.msg("The setup helper download didn’t match the expected file. Please retry or download the latest SpliceKit release.")
        }
        try Task.checkCancellation()
        let result = run("/usr/bin/xcrun", ["--sdk", "macosx", "clang", "-o", helper.path, source.path, "-framework", "Foundation"])
        guard result.status == 0, FileManager.default.isExecutableFile(atPath: helper.path) else {
            throw PatchError.msg("Couldn’t build the setup helper.\n\(result.output)")
        }
        return helper
    }
}

enum FinalCutBundle {
    static let identifiers = ["com.apple.FinalCut", "com.apple.FinalCutApp"]
    static let executable = "Contents/MacOS/Final Cut Pro"
    static let framework = "Contents/Frameworks/SpliceKit.framework"
    static let dependency = "@rpath/SpliceKit.framework/Versions/A/SpliceKit"

    static func identifier(of app: URL) -> String? {
        let id = readBundleIdentifier(app.path)
        guard identifiers.contains(id),
              readBundleValue("CFBundleExecutable", bundlePath: app.path) == "Final Cut Pro",
              FileManager.default.isExecutableFile(atPath: app.appendingPathComponent(executable).path) else {
            return nil
        }
        return id
    }

    static func isFinalCut(_ app: URL) -> Bool {
        identifier(of: app) != nil
    }

    /// A load command can outlive the library it names. Check the actual
    /// dependency for this Mac and for each architecture the editor ships.
    static func hasCompatibleFramework(in app: URL) -> Bool {
        let editor = app.appendingPathComponent(executable)
        let library = app.appendingPathComponent(framework + "/Versions/A/SpliceKit")
        guard fileType(library) == .typeRegular, macho_best_slice(editor.path, nil) == 0,
              macho_best_slice(library.path, nil) == 0 else { return false }
        func architectures(_ file: URL, type: UInt32) -> Set<Int32>? {
            var cpus = Set<Int32>()
            var invalid = false
            let result = macho_for_each_slice(file.path) { header, _, size, stop in
                let bytes = UnsafeRawBufferPointer(start: header, count: size)
                guard bytes.count >= MemoryLayout<mach_header_64>.size else {
                    invalid = true
                    stop.pointee = true
                    return
                }
                let info = bytes.loadUnaligned(as: mach_header_64.self)
                guard info.magic == MH_MAGIC_64, info.filetype == type else {
                    invalid = true
                    stop.pointee = true
                    return
                }
                cpus.insert(info.cputype)
            }
            return result == 0 && !invalid && !cpus.isEmpty ? cpus : nil
        }
        guard let required = architectures(editor, type: UInt32(MH_EXECUTE)),
              let available = architectures(library, type: UInt32(MH_DYLIB)) else { return false }
        return required.isSubset(of: available)
    }

    // Do not run the /usr/bin/otool launcher on startup, during an update, or
    // when a helper already ships with the patcher. Check every architecture.
    enum Linkage { case stock, installed, invalid }

    static func linkage(of app: URL) -> Linkage {
        let path = app.appendingPathComponent(executable).path
        var linkage: Linkage?
        let status = macho_for_each_slice(path) { header, _, size, stop in
            let bytes = UnsafeRawBufferPointer(start: header, count: size)
            let slice = linkageOfSlice(bytes)
            if slice == .invalid || (linkage != nil && linkage != slice) {
                linkage = .invalid
                stop.pointee = true
            } else {
                linkage = slice
            }
        }
        return status == 0 ? (linkage ?? .invalid) : .invalid
    }

    private static func linkageOfSlice(_ bytes: UnsafeRawBufferPointer) -> Linkage {
        var offset = MemoryLayout<mach_header_64>.size
        guard bytes.count >= offset else { return .invalid }
        let header = bytes.loadUnaligned(as: mach_header_64.self)
        guard header.magic == MH_MAGIC_64, header.filetype == MH_EXECUTE,
              Int(header.sizeofcmds) <= bytes.count - offset else { return .invalid }
        let end = offset + Int(header.sizeofcmds)
        var result = Linkage.stock
        for _ in 0..<header.ncmds {
            guard end - offset >= MemoryLayout<load_command>.size else { return .invalid }
            let command = bytes.loadUnaligned(fromByteOffset: offset, as: load_command.self)
            let next = offset + Int(command.cmdsize)
            guard command.cmdsize >= MemoryLayout<load_command>.size, next <= end else { return .invalid }
            if command.cmd == LC_LOAD_DYLIB {
                guard command.cmdsize >= MemoryLayout<dylib_command>.size else { return .invalid }
                let library = bytes.loadUnaligned(fromByteOffset: offset, as: dylib_command.self)
                let start = offset + Int(library.dylib.name.offset)
                guard start >= offset + MemoryLayout<dylib_command>.size, start < next,
                      let terminator = bytes[start..<next].firstIndex(of: 0) else { return .invalid }
                if bytes[start..<terminator].elementsEqual(dependency.utf8) {
                    result = .installed
                }
            }
            offset = next
        }
        return offset == end ? result : .invalid
    }
}

/// A workspace notification alone misses unbundled helpers and an enhanced
/// editor started directly from a renamed or relocated copy. Query executable
/// paths without launching a shell, reading command arguments or invoking CLT.
enum PatchConsumers {
    typealias Paths = @Sendable () throws -> [String]

    static func executablePaths() throws -> [String] {
        let unavailable = PatchError.msg("Can’t check running SpliceKit tools. Close the enhanced editor and its tools, then retry.")
        for _ in 0..<3 {
            let estimate = proc_listallpids(nil, 0)
            guard estimate > 0 else { throw unavailable }
            var pids = [pid_t](repeating: 0, count: Int(estimate) + 64)
            let count = pids.withUnsafeMutableBytes { proc_listallpids($0.baseAddress, Int32($0.count)) }
            guard count > 0 else { throw unavailable }
            if Int(count) >= pids.count { continue }

            var paths = [String]()
            // PROC_PIDPATHINFO_MAXSIZE is 4 * MAXPATHLEN. Swift cannot import
            // that expression from the macOS 27.3 SDK.
            var buffer = [CChar](repeating: 0, count: 4 * Int(PATH_MAX))
            var sawSelf = false
            for pid in pids.prefix(Int(count)) where pid > 0 {
                let length = buffer.withUnsafeMutableBytes { proc_pidpath(pid, $0.baseAddress, UInt32($0.count)) }
                // A process can exit mid-scan. macOS also hides some system executables.
                guard length > 0 else { continue }
                if pid == getpid() { sawSelf = true }
                paths.append(buffer.withUnsafeBufferPointer { String(cString: $0.baseAddress!) })
            }
            guard sawSelf else { throw unavailable }
            return paths
        }
        throw unavailable
    }

    static func requireIdle(in home: URL, paths: [String], restoringVacantEditor: Bool = false) throws {
        let parent = PatchInstallation.folder(in: home)
        func roots(_ folder: URL) -> [String] {
            // The kernel reports /private/var where Foundation shortens it to /var.
            let kernelPath = realpath(folder.path, nil).map { path in
                defer { free(path) }
                return String(cString: path)
            }
            return [folder.standardizedFileURL.path, folder.resolvingSymlinksInPath().path, kernelPath]
                .compactMap { $0 }.map { $0 + "/" }
        }
        let directories = roots(parent)
        let tools = roots(parent.appendingPathComponent("tools"))
            + roots(home.appendingPathComponent("Library/Caches/SpliceKit/tools"))
            + roots(home.appendingPathComponent("Library/Application Support/SpliceKit/tools"))
        let suffix = "/" + FinalCutBundle.executable
        for path in paths {
            if tools.contains(where: { path.hasPrefix($0) }) {
                if restoringVacantEditor { continue }
                throw PatchError.msg("A shared SpliceKit tool is running at \(path). Let it finish, then retry.")
            }
            let directory = directories.first(where: { path.hasPrefix($0) })
            if path.hasSuffix(suffix) {
                let app = URL(fileURLWithPath: String(path.dropLast(suffix.count)), isDirectory: true)
                if directory != nil || ManagedCopy(app) != nil {
                    throw PatchError.msg("Quit the enhanced Final Cut Pro copy at \(app.path), then retry.")
                }
            } else if let directory, let name = path.dropFirst(directory.count).split(separator: "/").first {
                // Helpers can outlive Final Cut and have no NSRunningApplication.
                // Include the displaced tree if its process path followed a rename.
                let app = URL(fileURLWithPath: directory + String(name), isDirectory: true)
                if name.hasPrefix(".SpliceKit-") || (name.lowercased().hasSuffix(".app") &&
                    (path.hasPrefix(app.path + "/" + FinalCutBundle.framework + "/") || ManagedCopy(app) != nil)) {
                    throw PatchError.msg("An embedded SpliceKit tool is running at \(path). Let it finish, then retry.")
                }
            }
        }
    }
}

/// The editor loads auto/*.lua at startup. Even a renamed file or a loader
/// can invoke the legacy example. Inspect directory entries only, never Lua.
struct LuaLaunchReview: Identifiable {
    enum Reason: String { case guide, automatic, unavailable }

    let id = UUID()
    let reason: Reason
    let copy: ManagedCopy?

    static func folder(in home: URL) -> URL {
        home.appendingPathComponent("Library/Application Support/SpliceKit/lua")
    }

    static func required(in home: URL, for copy: ManagedCopy) -> Self? {
        let lua = folder(in: home)
        let auto = lua.appendingPathComponent("auto")
        do {
            for directory in [lua, auto] {
                guard try hasInstallationEntry(directory) else { return nil }
                guard fileType(directory) == .typeDirectory else {
                    return Self(reason: .unavailable, copy: copy)
                }
            }
            let files = try FileManager.default.contentsOfDirectory(atPath: auto.path)
            guard files.contains(where: { $0.lowercased().hasSuffix(".lua") }) else { return nil }
            return Self(reason: .automatic, copy: copy)
        } catch {
            return Self(reason: .unavailable, copy: copy)
        }
    }
}

enum InstallState: Equatable {
    case unknown, notInstalled, current, updateAvailable, fcpUpdateAvailable
}

/// What opening SpliceKit does. A ready copy opens straight away, so SpliceKit
/// behaves like Final Cut Pro's own icon. Anything that needs a decision shows
/// the window, including a new Final Cut Pro version that SpliceKit may not support.
enum StartupAction: String {
    case showWindow, launch, updateThenLaunch, activate

    static func decide(_ status: PatchStatus, running: Bool, enabled: Bool, settingsRequested: Bool) -> Self {
        guard enabled, !settingsRequested, status.copy != nil, status.selectionIssue == nil,
              !status.needsRepair, status.recovery == nil, status.pending == nil else { return .showWindow }
        if running { return .activate }
        switch status.state {
        case .current: return .launch
        case .updateAvailable: return status.stockChanged ? .showWindow : .updateThenLaunch
        case .unknown, .notInstalled, .fcpUpdateAvailable: return .showWindow
        }
    }
}

/// Shared by discovery and the final launch check. Updating SpliceKit in the
/// installed editor and rebuilding from a changed original are independent.
struct PatchStatus {
    var state: InstallState = .unknown
    var copy: ManagedCopy?
    var recovery: PatchRecovery?
    var pending: InstallationFile?
    var canRestore: Bool { recovery != nil && copy == nil && selectionIssue == nil }
    var selectionIssue: String?
    var needsRepair = false
    var stockChanged = false
    var fcpVersion = ""
    var stockVersion = ""
    var canLaunch: Bool { state == .current || state == .fcpUpdateAvailable }

    static func inspect(source: URL, app: URL, edition: String?, version: String, build: String) -> Self {
        var result = Self()
        result.state = .notInstalled
        result.stockVersion = readBundleVersion(source.path)
        result.fcpVersion = result.stockVersion
        do {
            let parent = app.deletingLastPathComponent()
            try InstallationLock.checkForDeployment(in: parent)
            result.pending = try PatchTransaction.pending(in: parent)
            result.needsRepair = result.pending != nil
            result.recovery = try PatchRecovery.read(for: app)
            if let recovery = result.recovery {
                result.needsRepair = true
                try recovery.requireEdition(edition)
                try recovery.requireEdition(FinalCutBundle.identifier(of: source))
            }
            guard fileType(app) != nil else { return result }
            result.copy = try ManagedCopy.selected(at: app, source: source, edition: edition)
            try result.recovery?.requireEdition(result.copy?.edition)
        } catch {
            result.copy = nil
            result.selectionIssue = error.localizedDescription
            return result
        }

        result.fcpVersion = readBundleVersion(app.path)
        result.stockChanged = !result.stockVersion.isEmpty && !result.fcpVersion.isEmpty &&
            (result.stockVersion != result.fcpVersion ||
             readBundleValue("CFBundleVersion", bundlePath: source.path) != readBundleValue("CFBundleVersion", bundlePath: app.path)) &&
            FinalCutBundle.linkage(of: source) == .stock
        let framework = app.appendingPathComponent(FinalCutBundle.framework).path
        result.needsRepair = result.needsRepair || !FinalCutBundle.hasCompatibleFramework(in: app)
        if result.needsRepair || version.isEmpty || build.isEmpty ||
            readBundleVersion(framework) != version || readBundleValue("CFBundleVersion", bundlePath: framework) != build {
            result.state = .updateAvailable
        } else {
            result.state = result.stockChanged ? .fcpUpdateAvailable : .current
        }
        return result
    }
}
