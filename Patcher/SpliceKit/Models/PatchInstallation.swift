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

/// Dangling links and inaccessible recovery state must never count as absent.
func hasInstallationEntry(_ url: URL) throws -> Bool {
    var info = stat()
    if lstat(url.path, &info) == 0 { return true }
    if errno == ENOENT { return false }
    throw PatchError.msg("Can’t check \(url.path). Check your access to this folder and retry.")
}

struct InstallationFile: Equatable, Sendable {
    private let device: dev_t
    private let inode: ino_t
    let size: off_t

    init(_ descriptor: Int32, at url: URL) throws {
        var opened = stat()
        var named = stat()
        guard fstat(descriptor, &opened) == 0, lstat(url.path, &named) == 0,
              opened.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
              opened.st_nlink == 1, named.st_nlink == 1,
              opened.st_dev == named.st_dev, opened.st_ino == named.st_ino else {
            throw PatchError.msg("Can’t verify \(url.path). Keep the files in place and check the installation.")
        }
        device = opened.st_dev
        inode = opened.st_ino
        size = opened.st_size
    }
}

/// Shared with Scripts/deploy.py across both editions and their companion tools.
/// Keep this inode in place even after successful publication or removal.
final class InstallationLock: Sendable {
    let parent: URL
    private let descriptor: Int32
    private let path: URL

    init(in parent: URL) throws {
        guard fileType(parent) == .typeDirectory else {
            throw PatchError.msg("Please check the SpliceKit folder at \(parent.path).")
        }
        let path = parent.appendingPathComponent(".splicekit-install.lock")
        let fd = open(path.path, O_RDWR | O_CREAT | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o600)
        guard fd >= 0 else {
            throw PatchError.msg("Can’t open \(path.path). Check your access to the installation folder and retry.")
        }
        do {
            _ = try InstallationFile(fd, at: path)
            guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
                let failure = errno
                if failure != EWOULDBLOCK {
                    throw PatchError.msg("Can’t lock \(path.path). Check the volume and retry.\n\(String(cString: strerror(failure)))")
                }
                throw PatchError.msg("Can’t lock the SpliceKit installation. Wait for any other setup, deployment or launch to finish, then retry.")
            }
            _ = try InstallationFile(fd, at: path)
            try Self.checkForDeployment(in: parent)
        } catch {
            close(fd)
            throw error
        }
        self.parent = parent
        self.path = path
        descriptor = fd
    }

    deinit { close(descriptor) }

    static func checkForDeployment(in parent: URL) throws {
        let pending = parent.appendingPathComponent(".SpliceKit-deploy-pending")
        if try hasInstallationEntry(pending) {
            throw PatchError.msg("A developer deployment is unfinished. Keep \(pending.path) and the recovery files. Finish recovery with the developer who deployed SpliceKit, then reopen SpliceKit.")
        }
    }

    func verify() throws {
        _ = try InstallationFile(descriptor, at: path)
        try Self.checkForDeployment(in: parent)
    }

    /// Launch and Trash cannot repair or retire any pending installation.
    func checkAccess(to app: URL, source: URL, confirmed: ManagedCopy,
                     executables: PatchConsumers.Paths = PatchConsumers.executablePaths) throws {
        try verify()
        guard app.deletingLastPathComponent().path == parent.path,
              try PatchTransaction.pending(in: parent) == nil,
              try PatchRecovery.read(for: app) == nil else {
            throw PatchError.msg("Finish repairing this copy in SpliceKit before launching it or moving it to the Trash.")
        }
        _ = try ManagedCopy.selected(at: app, source: source, edition: confirmed.edition, matching: confirmed)
        try PatchConsumers.requireIdle(in: parent.deletingLastPathComponent().deletingLastPathComponent(),
                                       paths: executables())
    }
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
    private let lock: InstallationLock
    private let selectedPending: InstallationFile?
    let directory: URL
    typealias Move = @Sendable (URL, URL, UInt32) -> Int32
    typealias Volume = @Sendable (URL) throws -> dev_t
    private let volume: Volume
    private var staging: [dev_t: URL]
    private var folders = [String: PatchContents.Identity]()
    private var privateItems = [URL: PatchContents]()
    private var payloadCopies = [URL: URL]()
    private var scriptArchives = [URL: URL]()
    private var retainedScripts = [URL: PatchContents.Identity]()
    private var preparingApp: (url: URL, identity: PatchContents.Identity)?
    var recoveryPaths: String {
        (staging.values.map(\.path) + retainedScripts.keys.map(\.path)).sorted().joined(separator: "\n")
    }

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

    private static func readMarker(_ url: URL, locking: Bool) throws -> (FileHandle, InstallationFile) {
        let problem = PatchError.msg("Can’t verify \(url.path). Keep the file and contact support before retrying.")
        guard fileType(url) == .typeRegular else { throw problem }
        // Older Patchers lock this transient file only while publishing.
        let flags = O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC | (locking ? O_EXLOCK : 0)
        let fd = open(url.path, flags)
        guard fd >= 0 else {
            throw PatchError.msg("Can’t open \(url.path). Close any other patchers and retry.")
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        let identity = try InstallationFile(fd, at: url)
        guard identity.size == markerData.count,
              try handle.read(upToCount: markerData.count) == markerData else { throw problem }
        return (handle, identity)
    }

    static func pending(in parent: URL) throws -> InstallationFile? {
        let url = parent.appendingPathComponent(marker)
        guard try hasInstallationEntry(url) else { return nil }
        let (handle, identity) = try readMarker(url, locking: false)
        try handle.close()
        return identity
    }

    static func checkPending(in parent: URL, matching selection: InstallationFile?) throws {
        guard try pending(in: parent) == selection else {
            throw PatchError.msg("The pending installation changed. Go back and check the installation before retrying.")
        }
    }

    /// A writer can replace a record after the last check. Claim the name
    /// exclusively and check the captured file before unlinking it.
    static func retireRecord(_ url: URL, using move: Move, verify: (URL) throws -> Void) throws {
        let captured = url.deletingLastPathComponent().appendingPathComponent(".SpliceKit-retiring-\(UUID().uuidString)")
        try verify(url)
        guard move(url, captured, UInt32(RENAME_EXCL)) == 0 else { throw PatchContents.changed(url) }
        do {
            try verify(captured)
            guard unlink(captured.path) == 0 else { throw PatchContents.changed(url) }
        } catch {
            let saved = Self.move(captured, url, UInt32(RENAME_EXCL)) == 0 ? url : captured
            throw PatchError.msg("Couldn’t safely clear \(url.path). Keep \(saved.path) and check the installation.")
        }
    }

    private var changes: [PatchChange] = []
    private(set) var needsRecovery = false
    private(set) var keptBackups = false

    init(lock: InstallationLock, pending: InstallationFile? = nil,
         volume: @escaping Volume = PatchTransaction.device) throws {
        self.lock = lock
        selectedPending = pending
        let parent = lock.parent
        self.volume = volume
        directory = parent.appendingPathComponent(".SpliceKit-\(identifier.uuidString)")
        staging = [try volume(parent): directory]
        try Self.createStaging(directory)
        folders[directory.path] = try PatchContents.Identity.directory(directory)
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
        folders[local.path] = try PatchContents.Identity.directory(local)
        staging[device] = local
        return local
    }

    mutating func registerPrivateItem(_ item: URL) throws {
        privateItems[item] = try PatchContents(item)
    }

    mutating func copyApp(from input: URL, as name: String) throws -> URL {
        let app = directory.appendingPathComponent(name)
        guard try !hasInstallationEntry(app) else { throw PatchContents.changed(app) }
        try FileManager.default.copyItem(at: input, to: app)
        // The files inside are about to change. Until the prepared copy is
        // registered, cancellation may only claim this exact scratch directory.
        preparingApp = (app, try PatchContents.Identity.directory(app))
        return app
    }

    mutating func add(_ source: URL, to target: URL, previous: PatchContents?, keepPayload: Bool = false,
                      scriptSupport: URL? = nil) throws {
        // A new script may be edited in place immediately after the move.
        // An independent copy survives even when the original inode changes.
        if keepPayload {
            let backup = source.deletingLastPathComponent().appendingPathComponent("Incoming-\(UUID().uuidString)")
            try Self.createStaging(backup)
            // A split-volume recovery folder can be inside a watched Lua tree.
            let saved = backup.appendingPathComponent(target.lastPathComponent + ".saved")
            try FileManager.default.copyItem(at: source, to: saved)
            try registerPrivateItem(backup)
            payloadCopies[source] = backup
        }
        let change = try PatchChange(source, to: target, previous: previous)
        if let scriptSupport {
            // The archive must stay on the script's volume and outside the
            // watched lua tree. Applications can be on a separate volume.
            let local = try volume(scriptSupport) == volume(target.deletingLastPathComponent())
            let parent = local ? scriptSupport : lock.parent
            scriptArchives[source] = parent.appendingPathComponent("Recovered Scripts \(identifier.uuidString)")
        }
        if let preparingApp, preparingApp.url.path == source.path {
            guard change.incoming.identity == preparingApp.identity else { throw PatchContents.changed(source) }
            self.preparingApp = nil
        }
        changes.append(change)
    }

    private mutating func checkOwnership(_ check: () throws -> Void) throws {
        do { try check() } catch {
            needsRecovery = true
            throw error
        }
    }

    /// Preserve the original errno if replacement fails. HFS+ supports exclusive
    /// renames but not RENAME_SWAP. The pending marker covers the short gap
    /// between moves on such volumes, including an interruption during rollback.
    private mutating func transfer(_ change: PatchChange, reversing: Bool = false, using move: Move,
                                   beforeMove: () throws -> Void,
                                   beforeRestoring: () throws -> Void,
                                   prepareFallback: () throws -> URL? = { nil }) throws {
        let source = reversing ? change.target : change.source
        let target = reversing ? change.source : change.target
        let exclusive = UInt32(RENAME_EXCL)
        let flags = change.previous != nil ? UInt32(RENAME_SWAP) : exclusive
        try checkOwnership { try change.verify(published: reversing) }
        try beforeMove()
        if move(source, target, flags) == 0 {
            // Even a successful swap can pick up a different file between
            // the last inspection and rename. Validate both sides.
            try checkOwnership { try change.verify(published: !reversing, fullTree: false) }
            return
        }
        let failure = errno
        try checkOwnership { try change.verify(published: reversing, fullTree: false) }
        guard let previous = change.previous, failure == ENOTSUP || failure == EOPNOTSUPP else {
            throw PatchError.msg(String(cString: strerror(failure)))
        }

        // Leave the old item at the staged path, just as a successful swap
        // would. Never overwrite another file that appeared between moves.
        let temporary = try prepareFallback() ?? change.source.deletingLastPathComponent()
            .appendingPathComponent(UUID().uuidString)
        try beforeMove()
        guard move(source, temporary, exclusive) == 0 else {
            throw PatchError.msg(String(cString: strerror(errno)))
        }
        try checkOwnership {
            try PatchContents.require(change.incoming, at: temporary, fullTree: false)
            try PatchContents.require(previous, at: target, fullTree: false)
            try beforeMove()
        }
        guard move(target, source, exclusive) == 0 else {
            let reason = errno
            try checkOwnership {
                try PatchContents.require(change.incoming, at: temporary)
                try beforeMove()
            }
            if move(temporary, source, exclusive) != 0 { needsRecovery = true }
            throw PatchError.msg(String(cString: strerror(reason)))
        }
        try checkOwnership {
            try PatchContents.require(previous, at: source, fullTree: false)
            try PatchContents.require(change.incoming, at: temporary, fullTree: false)
        }
        do {
            try beforeMove()
            guard move(temporary, target, exclusive) == 0 else {
                throw PatchError.msg(String(cString: strerror(errno)))
            }
        } catch {
            try checkOwnership {
                try PatchContents.require(previous, at: source)
                try PatchContents.require(change.incoming, at: temporary)
                try beforeRestoring()
            }
            if move(source, target, exclusive) != 0 {
                needsRecovery = true
            } else {
                try checkOwnership {
                    try PatchContents.require(previous, at: target, fullTree: false)
                    try beforeMove()
                }
                if move(temporary, source, exclusive) != 0 { needsRecovery = true }
            }
            throw error
        }
        try checkOwnership { try change.verify(published: !reversing, fullTree: false) }
    }

    mutating func publish(using move: Move = PatchTransaction.move, app: ManagedCopy? = nil,
                          prior: PatchRecovery? = nil, beforeLast: () throws -> Void = {},
                          checkConsumers: () throws -> Void = {},
                          checkVacantEditor: () throws -> Void = {
                              throw PatchError.msg("Couldn’t confirm that the editor is idle.")
                          }) throws {
        try lock.verify()
        let parent = lock.parent
        try Self.checkPending(in: parent, matching: selectedPending)
        try checkConsumers()
        let pending = parent.appendingPathComponent(Self.marker)
        let repairing = selectedPending != nil
        let markerSource = repairing ? pending : directory.appendingPathComponent(Self.marker)
        if !repairing {
            try Self.markerData.write(to: markerSource, options: .withoutOverwriting)
        }
        let (handle, original) = try Self.readMarker(markerSource, locking: true)
        defer { try? handle.close() }
        if !repairing, Self.move(markerSource, pending, UInt32(RENAME_EXCL)) != 0 {
            throw PatchError.msg("Couldn’t start saving the installation. Check \(parent.path) and retry.")
        }
        guard selectedPending == nil || selectedPending == original,
              try InstallationFile(handle.fileDescriptor, at: pending) == original else {
            throw PatchError.msg("The pending installation changed. Go back and check the installation.")
        }
        let publicationLock = lock
        func verifyMarkerFile(_ file: URL) throws {
            try publicationLock.verify()
            try handle.seek(toOffset: 0)
            guard try InstallationFile(handle.fileDescriptor, at: file) == original,
                  try handle.read(upToCount: Self.markerData.count) == Self.markerData else {
                throw PatchContents.changed(pending)
            }
        }
        // Remember a busy or unavailable process check. A subsequent empty
        // snapshot must never resume part of this transaction on its own.
        var deferred: Error?
        func verifyIdle() throws {
            if let deferred { throw deferred }
            do { try checkConsumers() } catch {
                deferred = error
                throw error
            }
        }
        func verifyAccess() throws {
            try verifyMarkerFile(pending)
            try verifyIdle()
        }
        func clearMarker() throws {
            try Self.retireRecord(pending, using: move) { url in
                try verifyMarkerFile(url)
                try verifyIdle()
            }
        }
        let advice = "Keep the recovery folders. Let all tools finish and close the enhanced editors. Click Back or reopen SpliceKit, then choose Repair, Restore or Continue as offered."

        let transaction = identifier
        let priorBackup = directory.appendingPathComponent("PreviousRecovery.json")
        var superseded: PatchRecovery?
        var created: PatchRecovery?
        for (index, change) in changes.enumerated() {
            let last = index == changes.count - 1
            do {
                if last { try beforeLast() }
                try transfer(change, using: move, beforeMove: verifyAccess, beforeRestoring: {
                    do { try verifyAccess() } catch {
                        // Only refill an empty editor name. Never move the
                        // companion a running helper could still be reading.
                        guard last, app != nil, deferred != nil else { throw error }
                        try verifyMarkerFile(pending)
                        try checkVacantEditor()
                    }
                }) {
                    // The app is always last. The old copy is still live here.
                    // Only the non-atomic fallback needs a recovery record.
                    guard last, let app else { return nil }
                    try verifyAccess()
                    var record = PatchRecovery(name: change.target.lastPathComponent, edition: app.edition,
                                               transaction: transaction, incomingInode: app.inode,
                                               incomingDigest: change.incoming.digest)
                    if let prior {
                        try prior.relocate(in: parent, backup: priorBackup, restoring: false)
                        superseded = prior
                    }
                    try record.save(in: parent)
                    created = record
                    return record.incoming(in: parent)
                }
            } catch {
                var reason = error.localizedDescription
                for previous in changes.prefix(index).reversed() {
                    if deferred != nil { break }
                    do {
                        if let archive = scriptArchives[previous.source],
                           try volume(archive.deletingLastPathComponent()) != volume(previous.target.deletingLastPathComponent()) {
                            throw PatchError.msg("No safe archive on the script volume. Keep the script at \(previous.target.path).")
                        }
                        try transfer(previous, reversing: true, using: move,
                                     beforeMove: verifyAccess, beforeRestoring: verifyAccess)
                    } catch {
                        needsRecovery = true
                        reason += "\n\(previous.target.path)\n\(error.localizedDescription)"
                    }
                }
                if !needsRecovery && deferred == nil {
                    do {
                        if let superseded {
                            try verifyAccess()
                            try created?.clear(in: parent, using: move)
                            created = nil
                            try superseded.relocate(in: parent, backup: priorBackup, restoring: true)
                        }
                        try finish(published: false, keepDisplaced: false, record: created, rolledBack: index,
                                   using: move, verifyAccess: verifyAccess)
                        if !repairing { try clearMarker() }
                    } catch {
                        needsRecovery = true
                        reason += "\n\(error.localizedDescription)"
                    }
                }
                if let deferred {
                    needsRecovery = true
                    throw PatchError.msg("\(deferred.localizedDescription)\n\(advice)\n\(recoveryPaths)")
                } else if needsRecovery {
                    throw PatchError.msg("Couldn’t safely restore every file. Check \(change.target.path). Keep each recovery folder below and contact support.\n\(recoveryPaths)\n\(reason)")
                }
                if !retainedScripts.isEmpty {
                    reason += "\nCheck the scripts saved in the following folders before retrying.\n\(recoveryPaths)"
                }
                throw PatchError.msg("Couldn’t save \(change.target.path). The previous files were preserved.\n\(reason)")
            }
        }
        do {
            if let superseded { privateItems[priorBackup] = superseded.recordContents }
            try finish(published: true, keepDisplaced: repairing || prior != nil, record: created ?? prior,
                       using: move, verifyAccess: verifyAccess)
            try clearMarker()
        } catch {
            needsRecovery = true
            if let deferred {
                throw PatchError.msg("\(deferred.localizedDescription)\n\(advice)\n\(recoveryPaths)")
            }
            if staging.isEmpty { throw error }
            throw PatchError.msg("\(error.localizedDescription)\nKeep the recovery files at \(recoveryPaths).")
        }
    }

    /// Check the live names again after the last move. Only retire known
    /// objects. A changed backup or an unexpected entry belongs to the user.
    private mutating func finish(published: Bool, keepDisplaced: Bool, record: PatchRecovery?, rolledBack: Int = 0,
                                 using move: Move, verifyAccess: () throws -> Void) throws {
        var disposable = privateItems
        for change in changes.reversed() {
            try change.verify(published: published)
            disposable[change.source] = published ? change.previous : change.incoming
        }
        for (item, contents) in privateItems { try PatchContents.require(contents, at: item) }
        try verifyInventory(disposable)
        try verifyAccess()
        try record?.verify(in: lock.parent)
        // A previous interruption may have left edited files at managed
        // paths. We no longer know their contents at the time of the move.
        if keepDisplaced && changes.contains(where: { $0.previous != nil }) {
            keptBackups = true
            try record?.clear(in: lock.parent, using: move)
            return
        }
        for (index, change) in changes.enumerated() {
            try change.verify(published: published, fullTree: false)
            try verifyAccess()
            if index < rolledBack, let archive = scriptArchives[change.source] {
                // A writer may still hold the descriptor even though the bytes
                // match. Keep this very inode, never just the original payload.
                try retainScript(change, index: index, in: archive)
                disposable.removeValue(forKey: change.source)
            }
            if let copy = payloadCopies[change.source], let contents = disposable.removeValue(forKey: copy) {
                try discard(copy, matching: contents)
            }
            if let contents = disposable.removeValue(forKey: change.source) {
                try discard(change.source, matching: contents, beforeRemoval: verifyAccess)
            }
        }
        for (item, contents) in disposable { try discard(item, matching: contents) }
        try verifyAccess()
        try record?.clear(in: lock.parent, using: move)
        try removeEmptyFolders()
        staging.removeAll()
    }

    private mutating func retainScript(_ change: PatchChange, index: Int, in archive: URL) throws {
        if retainedScripts[archive] == nil {
            try Self.createStaging(archive)
            retainedScripts[archive] = try PatchContents.Identity.directory(archive)
        }
        let saved = archive.appendingPathComponent("\(index)-\(change.target.lastPathComponent).saved")
        guard try PatchContents.Identity.directory(archive) == retainedScripts[archive],
              try volume(archive) == volume(change.source.deletingLastPathComponent()),
              Self.move(change.source, saved, UInt32(RENAME_EXCL)) == 0 else {
            throw PatchError.msg("Couldn’t retain the withdrawn script. Keep \(change.source.path) and \(archive.path).")
        }
        try PatchContents.require(change.incoming, at: saved)
    }

    /// Move an exact backup out of its known name before retiring it. If a
    /// writer beats that rename, retain the newly claimed item for inspection.
    private func discard(_ item: URL, matching contents: PatchContents,
                         beforeRemoval: () throws -> Void = {}) throws {
        let folder = item.deletingLastPathComponent()
        try verifyFolder(folder)
        let retiring = folder.appendingPathComponent(UUID().uuidString)
        guard Self.move(item, retiring, UInt32(RENAME_EXCL)) == 0 else { throw PatchContents.changed(item) }
        try PatchContents.require(contents, at: retiring)
        try beforeRemoval()
        try FileManager.default.removeItem(at: retiring)
    }

    private func verifyFolder(_ folder: URL) throws {
        guard try PatchContents.Identity.directory(folder) == folders[folder.path] else {
            throw PatchContents.changed(folder)
        }
    }

    private func verifyInventory(_ contents: [URL: PatchContents]) throws {
        for folder in staging.values {
            try verifyFolder(folder)
            let expected = contents.keys.filter { $0.deletingLastPathComponent().path == folder.path }
            let entries = try FileManager.default.contentsOfDirectory(atPath: folder.path)
            guard Set(entries) == Set(expected.map(\.lastPathComponent)) else { throw PatchContents.changed(folder) }
        }
    }

    private func removeEmptyFolders() throws {
        for folder in staging.values {
            try verifyFolder(folder)
            guard rmdir(folder.path) == 0 else { throw PatchContents.changed(folder) }
        }
    }

    /// Only pre-publication errors reach here with disposable scratch data.
    func cleanUp() throws {
        guard !staging.isEmpty, !needsRecovery, !keptBackups else { return }
        var disposable = privateItems
        for change in changes { disposable[change.source] = change.incoming }
        // Never infer ownership from predictable filenames. An interrupted
        // copy or helper download may have left unverified files in staging.
        if let preparingApp {
            try verifyFolder(directory)
            let app = try PatchContents(preparingApp.url)
            guard app.identity == preparingApp.identity else { throw PatchContents.changed(preparingApp.url) }
            disposable[preparingApp.url] = app
        }
        try verifyInventory(disposable)
        for (item, contents) in disposable { try PatchContents.require(contents, at: item) }
        for (item, contents) in disposable { try discard(item, matching: contents) }
        try removeEmptyFolders()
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
    var selectedPending: InstallationFile?
    var run: CommandRunner = runCommand
    var signingIdentity: @Sendable () -> String? = preferredSigningIdentity
    var locateTool: @Sendable (String) -> String? = resolveExecutable(named:)
    var move: PatchTransaction.Move = PatchTransaction.move
    var volume: PatchTransaction.Volume = PatchTransaction.device
    var executables: PatchConsumers.Paths = PatchConsumers.executablePaths

    static func folder(in home: URL) -> URL { home.appendingPathComponent("Applications/SpliceKit") }
    private var folder: URL { Self.folder(in: home) }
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
        try Task.checkCancellation()
        if try !hasInstallationEntry(folder) {
            try files.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        let lock = try InstallationLock(in: folder)
        defer { withExtendedLifetime(lock) {} }
        func checkConsumers() throws {
            try PatchConsumers.requireIdle(in: home, paths: executables())
        }
        try await checkRunning()
        try checkConsumers()
        try PatchTransaction.checkPending(in: folder, matching: selectedPending)
        let selection = try validate()
        let input = selection.input
        let previousApp = try selection.copy.map { _ in try PatchContents(destination) }
        var transaction = try PatchTransaction(lock: lock, pending: selectedPending, volume: volume)
        defer {
            let path = transaction.recoveryPaths
            do { try transaction.cleanUp() } catch {
                Task { @MainActor in log("Couldn’t remove temporary files at \(path).") }
            }
        }
        try Task.checkCancellation()
        let helper = operation.needsHelper ?
            try SetupHelper(resources: resources, run: run).prepare(in: transaction.directory) : nil
        if let helper, helper.deletingLastPathComponent().path == transaction.directory.path {
            try transaction.registerPrivateItem(helper)
            try transaction.registerPrivateItem(transaction.directory.appendingPathComponent("main.c"))
        }
        try Task.checkCancellation()
        await step(.copyApp)
        await log("Preparing \(input.path) for \(destination.path)")
        let app = try transaction.copyApp(from: input, as: destination.lastPathComponent)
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
        try transaction.add(app, to: destination, previous: previousApp)
        try Task.checkCancellation()
        await step(.publish)
        try await checkRunning()
        try Task.checkCancellation()
        func checkSelection() throws {
            try lock.verify()
            _ = try checkDestination(matching: selection.copy)
            guard try PatchRecovery.read(for: destination) == selection.recovery else {
                throw PatchError.msg("Recovery information changed. Go back and check the installation.")
            }
            try selection.recovery?.requireEdition(FinalCutBundle.identifier(of: source))
        }
        try checkSelection()
        try transaction.publish(using: move, app: prepared, prior: selection.recovery,
                                beforeLast: checkSelection, checkConsumers: checkConsumers,
                                checkVacantEditor: {
            try PatchConsumers.requireIdle(in: home, paths: executables(), restoringVacantEditor: true)
        })
        if transaction.keptBackups {
            await log("Repair kept the files it replaced. Check these recovery folders before removing anything.\n\(transaction.recoveryPaths)")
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
        for name in ["Lua-LICENSE.txt", "RolesBasedMixer"] {
            try files.copyItem(at: resources.appendingPathComponent(name), to: info.appendingPathComponent(name))
        }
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
            let existing = fileType(target)
            if let existing, existing != fileType(item) {
                throw PatchError.msg("An unexpected item exists at \(target.path). Move it aside and click Retry.")
            }
            let previous = try existing.map { _ in try PatchContents(target) }
            try files.copyItem(at: item, to: staged)
            try transaction.add(staged, to: target, previous: previous, keepPayload: previous == nil)
        }
        for name in ["yt-dlp", "ffmpeg"] {
            let target = tools.appendingPathComponent(name)
            guard fileType(target) == nil, let resolved = locateTool(name), resolved != target.path else { continue }
            let staged = toolStaging.appendingPathComponent(name)
            try files.createSymbolicLink(atPath: staged.path, withDestinationPath: resolved)
            try transaction.add(staged, to: target, previous: nil)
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
            } else {
                let exists = try hasInstallationEntry(target)
                guard !exists || (replace && fileType(target) == .typeRegular) else { continue }
                let previous = exists ? (try PatchContents(target)) : nil
                let support = home.appendingPathComponent("Library/Application Support/SpliceKit")
                // Keep even an interrupted withdrawal outside automatic Lua
                // loading when the support directory is on the same volume.
                let useSupport = try !replace && volume(folder) == volume(support)
                let local = try transaction.stagingDirectory(for: useSupport ? support : folder)
                let staged = local.appendingPathComponent(UUID().uuidString)
                try files.copyItem(at: item, to: staged)
                try transaction.add(staged, to: target, previous: previous, keepPayload: true,
                                    scriptSupport: replace ? nil : support)
            }
        }
    }
}
