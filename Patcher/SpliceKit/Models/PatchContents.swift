import CryptoKit
import Darwin
import Foundation

/// A rename keeps the object but can change its ctime. Pin the object and
/// actual contents independently of the name and timestamps used by an editor.
struct PatchContents: Equatable, Sendable {
    struct Identity: Equatable, Sendable {
        let device: dev_t
        let inode: ino_t
        let mode: mode_t

        init(_ info: stat) {
            device = info.st_dev
            inode = info.st_ino
            mode = info.st_mode
        }

        static func directory(_ url: URL) throws -> Self {
            let info = try PatchContents.attributes(url)
            guard info.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR) else { throw PatchContents.changed(url) }
            return Self(info)
        }
    }

    let identity: Identity
    let digest: Data

    static func changed(_ url: URL) -> PatchError {
        .msg("The file or folder at \(url.path) changed or couldn’t be verified.")
    }

    private static func attributes(_ url: URL) throws -> stat {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { throw changed(url) }
        return info
    }

    init(_ url: URL) throws {
        let info = try Self.attributes(url)
        identity = Identity(info)
        var hash = SHA256()
        try Self.append(url, info: info, to: &hash)
        digest = Data(hash.finalize())
    }

    /// Include every descendant's name, type and identity. Read regular files
    /// in bounded chunks. Hash a symlink itself without walking its target.
    private static func append(_ url: URL, info: stat, to hash: inout SHA256) throws {
        // The root identity includes the device during a transaction. Keep
        // the saved digest usable after the same volume has been remounted.
        hash.update(data: Data("\(info.st_ino):\(info.st_mode):".utf8))
        switch info.st_mode & mode_t(S_IFMT) {
        case mode_t(S_IFREG):
            let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard fd >= 0 else { throw changed(url) }
            defer { close(fd) }
            var opened = stat()
            guard fstat(fd, &opened) == 0, Identity(opened) == Identity(info) else { throw changed(url) }
            hash.update(data: Data("\(info.st_size):".utf8))
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
            var remaining = info.st_size
            while remaining > 0 {
                guard let block = try handle.read(upToCount: Int(min(remaining, 1_048_576))),
                      !block.isEmpty else { throw changed(url) }
                hash.update(data: block)
                remaining -= off_t(block.count)
            }
        case mode_t(S_IFLNK):
            let link = try FileManager.default.destinationOfSymbolicLink(atPath: url.path)
            hash.update(data: Data("\(link.utf8.count):\(link)".utf8))
        case mode_t(S_IFDIR):
            let names = try FileManager.default.contentsOfDirectory(atPath: url.path).sorted()
            hash.update(data: Data("\(names.count):".utf8))
            for name in names {
                let child = url.appendingPathComponent(name, isDirectory: false)
                let item = try attributes(child)
                guard item.st_dev == info.st_dev else { throw changed(child) }
                hash.update(data: Data("\(name.utf8.count):\(name)".utf8))
                try append(child, info: item, to: &hash)
            }
        default:
            throw changed(url)
        }
        let after = try attributes(url)
        guard Identity(after) == Identity(info), after.st_size == info.st_size,
              after.st_ctimespec.tv_sec == info.st_ctimespec.tv_sec,
              after.st_ctimespec.tv_nsec == info.st_ctimespec.tv_nsec else { throw changed(url) }
    }

    static func require(_ expected: Self?, at url: URL, fullTree: Bool = true) throws {
        guard let expected else {
            if try hasInstallationEntry(url) { throw changed(url) }
            return
        }
        let current = try attributes(url)
        guard Identity(current) == expected.identity else { throw changed(url) }
        // At intermediate app renames the full tree was just checked. Check
        // it again before any reversal, record retirement or backup deletion.
        if !fullTree && current.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR) &&
            url.pathExtension.caseInsensitiveCompare("app") == .orderedSame { return }
        guard try Self(url) == expected else { throw changed(url) }
    }
}

struct PatchChange {
    let source: URL
    let target: URL
    let incoming: PatchContents
    let previous: PatchContents?
    private let sourceFolder: PatchContents.Identity
    private let targetFolder: PatchContents.Identity

    init(_ source: URL, to target: URL, previous: PatchContents?) throws {
        self.source = source
        self.target = target
        self.previous = previous
        sourceFolder = try .directory(source.deletingLastPathComponent())
        targetFolder = try .directory(target.deletingLastPathComponent())
        incoming = try PatchContents(source)
    }

    func verify(published: Bool, fullTree: Bool = true) throws {
        guard try PatchContents.Identity.directory(source.deletingLastPathComponent()) == sourceFolder,
              try PatchContents.Identity.directory(target.deletingLastPathComponent()) == targetFolder else {
            throw PatchContents.changed(target)
        }
        try PatchContents.require(published ? incoming : previous, at: target, fullTree: fullTree)
        try PatchContents.require(published ? previous : incoming, at: source, fullTree: fullTree)
    }
}
