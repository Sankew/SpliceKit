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

    private static func record(for app: URL) -> URL {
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

    func save(in parent: URL) throws {
        let target = Self.record(for: parent.appendingPathComponent(name))
        let staged = folder(in: parent).appendingPathComponent(target.lastPathComponent)
        try JSONEncoder().encode(self).write(to: staged, options: .withoutOverwriting)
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
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: false)
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
              info.st_size > 0, info.st_size <= 4096,
              let data = try handle.read(upToCount: Int(info.st_size)), data.count == info.st_size,
              let value = try? JSONDecoder().decode(Self.self, from: data),
              FinalCutBundle.identifiers.contains(value.edition),
              !value.name.contains("/"), !value.name.contains("\0"),
              value.name.lowercased().hasSuffix(".app"),
              record(for: file.deletingLastPathComponent().appendingPathComponent(value.name)).path == file.path else {
            throw problem
        }
        return value
    }

    static func read(for app: URL) throws -> Self? {
        let url = record(for: app)
        guard fileType(url) != nil else { return nil }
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
              run("/usr/bin/codesign", ["--verify", "--verbose", app.path]).status == 0 else {
            throw PatchError.msg("SpliceKit couldn’t verify the saved app. Keep \(folder(in: parent).path). Go back and select the matching original app to install again, or contact support.")
        }
        return app
    }

    /// Called only under the publication lock. Retire the small record,
    /// leaving every file from the interrupted transaction in place.
    func clear(in parent: URL) throws {
        let app = parent.appendingPathComponent(name)
        guard try Self.read(for: app) == self, unlink(Self.record(for: app).path) == 0 else {
            throw PatchError.msg("The recovery record for \(name) changed. Keep the recovery folder and contact support.")
        }
    }
}
