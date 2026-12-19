import CryptoKit
import Darwin
import Foundation

/// A fallback replacement can briefly leave the live app name vacant.
/// Record the verified incoming app before moving anything. This record
/// belongs to one app, independently of the shared tools marker.
struct PatchRecovery: Codable, Equatable, Sendable {
    private static let prefix = ".SpliceKit-recovery-"
    let name: String
    let edition: String
    let transaction: UUID
    let incomingInode: ino_t
    // Earlier records predate the content digest. They still require the
    // original inode, matching edition, framework and signature below.
    let incomingDigest: Data?
    private(set) var recordContents: PatchContents? = nil

    private enum CodingKeys: String, CodingKey {
        case name, edition, transaction, incomingInode, incomingDigest
    }

    init(name: String, edition: String, transaction: UUID, incomingInode: ino_t, incomingDigest: Data) {
        self.name = name
        self.edition = edition
        self.transaction = transaction
        self.incomingInode = incomingInode
        self.incomingDigest = incomingDigest
    }

    static func record(for app: URL) -> URL {
        // A case-only difference must not allow another edition to claim a
        // temporarily missing name on a case-insensitive volume.
        let bytes = app.lastPathComponent.precomposedStringWithCanonicalMapping.lowercased().utf8
        let key = SHA256.hash(data: Data(bytes)).map { String(format: "%02x", $0) }.joined()
        return app.deletingLastPathComponent().appendingPathComponent(prefix + key)
    }

    func folder(in parent: URL) -> URL {
        parent.appendingPathComponent(".SpliceKit-\(transaction.uuidString)")
    }

    func incoming(in parent: URL) -> URL {
        folder(in: parent).appendingPathComponent("Replacement-\(transaction.uuidString).app")
    }

    mutating func save(in parent: URL) throws {
        let target = Self.record(for: parent.appendingPathComponent(name))
        let staged = folder(in: parent).appendingPathComponent(target.lastPathComponent)
        try JSONEncoder().encode(self).write(to: staged, options: .withoutOverwriting)
        recordContents = try PatchContents(staged)
        guard PatchTransaction.move(staged, target, UInt32(RENAME_EXCL)) == 0 else {
            throw PatchError.msg("Couldn’t save the recovery record at \(target.path). Check the folder and retry.")
        }
    }

    // Only accept a basename and a UUID. Never follow a path from a record.
    private static func decode(_ file: URL) throws -> Self {
        let problem = PatchError.msg("Keep the recovery record at \(file.path) and contact support. SpliceKit couldn’t verify it.")
        let descriptor = open(file.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { throw problem }
        defer { close(descriptor) }
        let identity = try InstallationFile(descriptor, at: file)
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: false)
        guard identity.size > 0, identity.size <= 4096 else { throw problem }
        let contents = try PatchContents(file)
        guard let data = try handle.read(upToCount: Int(identity.size)), data.count == identity.size,
              var value = try? JSONDecoder().decode(Self.self, from: data),
              value.incomingDigest == nil || value.incomingDigest?.count == SHA256.Digest.byteCount,
              FinalCutBundle.identifiers.contains(value.edition),
              !value.name.contains("/"), !value.name.contains("\0"),
              value.name.lowercased().hasSuffix(".app"),
              record(for: file.deletingLastPathComponent().appendingPathComponent(value.name)).path == file.path else {
            throw problem
        }
        guard try InstallationFile(descriptor, at: file) == identity else { throw problem }
        try PatchContents.require(contents, at: file)
        value.recordContents = contents
        return value
    }

    static func read(for app: URL) throws -> Self? {
        let url = record(for: app)
        guard try hasInstallationEntry(url) else { return nil }
        let value = try decode(url)
        guard value.name == app.lastPathComponent else {
            throw PatchError.msg("The recovery record at \(url.path) belongs to a different copy. Keep it and contact support.")
        }
        return value
    }

    /// Check only immediate records. Old transaction directories can be
    /// large, may contain unrelated data and are never searched or replayed.
    static func pending(in parent: URL) -> Self? {
        guard fileType(parent) == .typeDirectory,
              let files = try? FileManager.default.contentsOfDirectory(atPath: parent.path) else { return nil }
        var existing: Self?
        for filename in files.sorted() where filename.hasPrefix(prefix) {
            guard let recovery = try? decode(parent.appendingPathComponent(filename)) else { continue }
            let destination = parent.appendingPathComponent(recovery.name)
            if fileType(destination) == nil { return recovery }
            if existing == nil, ManagedCopy(destination)?.edition == recovery.edition {
                existing = recovery
            }
        }
        return existing
    }

    func requireEdition(_ selected: String?) throws {
        guard selected == nil || selected == edition else {
            throw PatchError.msg("A different Final Cut Pro edition is awaiting recovery. Reopen SpliceKit to restore it first.")
        }
    }

    func verifiedInput(in parent: URL, run: CommandRunner) throws -> URL {
        let app = incoming(in: parent)
        guard fileType(parent) == .typeDirectory,
              let copy = ManagedCopy(app), copy.edition == edition, copy.inode == incomingInode,
              FinalCutBundle.hasCompatibleFramework(in: app),
              incomingDigest == nil || (try? PatchContents(app).digest) == incomingDigest,
              run("/usr/bin/codesign", ["--verify", "--verbose", app.path]).status == 0 else {
            throw PatchError.msg("SpliceKit couldn’t verify the saved app. Keep \(folder(in: parent).path). Go back and select the matching original app to install again, or contact support.")
        }
        return app
    }

    /// A second fallback must not discard the first receipt. Save it under
    /// this transaction's lock and put it back on a clean rollback.
    func relocate(in parent: URL, backup: URL, restoring: Bool) throws {
        let active = Self.record(for: parent.appendingPathComponent(name))
        let source = restoring ? backup : active
        let target = restoring ? active : backup
        guard let recordContents else { throw PatchContents.changed(source) }
        try PatchContents.require(recordContents, at: source)
        guard PatchTransaction.move(source, target, UInt32(RENAME_EXCL)) == 0 else {
            throw PatchError.msg("Couldn’t move the recovery record at \(source.path). Keep both recovery folders.")
        }
        try PatchContents.require(recordContents, at: target)
    }

    func verify(in parent: URL) throws {
        guard try Self.read(for: parent.appendingPathComponent(name)) == self else {
            throw PatchError.msg("The recovery record for \(name) changed. Keep the recovery folder and contact support.")
        }
    }

    /// Called only under the publication lock. Retire the small record,
    /// leaving every file from the interrupted transaction in place.
    func clear(in parent: URL, using move: PatchTransaction.Move) throws {
        let app = parent.appendingPathComponent(name)
        try verify(in: parent)
        let record = Self.record(for: app)
        guard let recordContents else { throw PatchContents.changed(record) }
        try PatchTransaction.retireRecord(record, using: move) { file in
            try PatchContents.require(recordContents, at: file)
        }
    }
}
