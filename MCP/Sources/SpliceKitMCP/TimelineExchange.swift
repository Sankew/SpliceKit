import AVFoundation
import CryptoKit
import Darwin
import Foundation
import MCP

struct TimelineExchange {
    let bridge: Bridge
    private let fileInfo: @Sendable (URL) throws -> stat?
    private let linkFile: @Sendable (URL, URL) throws -> Int32
    private let moveExclusive: @Sendable (URL, URL) throws -> Int32

    init(bridge: Bridge, fileInfo: @escaping @Sendable (URL) throws -> stat? = TimelineExchange.readFileInfo,
         linkFile: @escaping @Sendable (URL, URL) throws -> Int32 = { Darwin.link($0.path, $1.path) == 0 ? 0 : errno },
         moveExclusive: @escaping @Sendable (URL, URL) throws -> Int32 = {
             renamex_np($0.path, $1.path, UInt32(RENAME_EXCL)) == 0 ? 0 : errno
         }) {
        self.bridge = bridge
        self.fileInfo = fileInfo
        self.linkFile = linkFile
        self.moveExclusive = moveExclusive
    }

    func convert(_ input: [String: Value]) async throws -> Value {
        let files = FileManager.default
        let candidates: [URL]
        if let override = ProcessInfo.processInfo.environment["SPLICEKIT_OTIO_ADAPTER"], !override.isEmpty {
            guard (override as NSString).isAbsolutePath else {
                throw ToolFailure("SPLICEKIT_OTIO_ADAPTER must be an absolute executable path.")
            }
            candidates = [URL(fileURLWithPath: override)]
        } else {
            candidates = [CompanionTools.checkout?.appendingPathComponent("MCP/otio-adapter"),
                          files.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/splicekit-otio-adapter")]
                .compactMap { $0 }
        }
        guard let adapter = candidates.first(where: { files.isExecutableFile(atPath: $0.path) }) else {
            throw ToolFailure("This format needs an external OpenTimelineIO adapter. Set SPLICEKIT_OTIO_ADAPTER to the absolute path of MCP/otio-adapter in your checkout.")
        }
        let data = try await CompanionTools.run(adapter, arguments: [], input: JSONEncoder().encode(input), timeout: 300)
        return try JSONDecoder().decode(Value.self, from: data)
    }

    private static let boundImportFlags = ["fcpxmlImportAcknowledgement", "fcpxmlProjectReceiptVerified",
                                           "fcpxmlImportDestinationVerified", "fcpxmlImportDestinationCapture"]

    func run(_ name: String, _ a: Arguments,
             importAdapter: (([String: Value]) async throws -> Value)? = nil) async throws -> String {
        if name == "import_fcpxml" {
            return try await insert(a["xml"].text, internalImport: a["internal"] == true).json()
        }
        if name == "flexmusic_render_to_file" {
            guard !a["output_path"].text.isEmpty, ["m4a", "wav"].contains(a["format"].text),
                  a["duration_seconds"].isFiniteNumber, a["duration_seconds"].number > 0 else {
                throw ToolFailure("Provide an output file, m4a or wav format and a positive duration.")
            }
            let output = URL(fileURLWithPath: (a["output_path"].text as NSString).expandingTildeInPath)
            return try await write(output, replace: a["replace_existing"] == true,
                                   audio: ["songUID": a["song_uid"], "durationSeconds": a["duration_seconds"],
                                           "format": a["format"]]).json()
        }
        let path = a["path"].text
        let url: URL
        if path.isEmpty && name != "import_otio" {
            url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                .appendingPathExtension(name == "export_xml" ? "fcpxml" : "otio")
        } else {
            url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
        }
        let ext = url.pathExtension.lowercased()
        let nativeXML = ["fcpxml", "fcpxmld", "xml"].contains(ext)
        let xmlURL = ext == "fcpxmld" ? url.appendingPathComponent("Info.fcpxml") : url
        if name == "export_xml" || name == "export_otio" {
            let replace = !path.isEmpty && a["replace_existing"] == true
            if nativeXML || name == "export_xml" {
                let files = FileManager.default
                var created: stat?
                if ext == "fcpxmld" {
                    if let type = try outputType(url) {
                        guard type == .typeDirectory else { throw ToolFailure("Expected an FCPXML package directory.") }
                    } else {
                        try files.createDirectory(at: url, withIntermediateDirectories: true)
                        created = try fileInfo(url)
                    }
                }
                let receipt: Value
                do { receipt = try await write(xmlURL, replace: created == nil && replace) }
                catch {
                    if let created, let current = try? fileInfo(url),
                       current.st_dev == created.st_dev, current.st_ino == created.st_ino {
                        _ = Darwin.rmdir(url.path)
                    }
                    throw error
                }
                if name == "export_xml" { return try receipt.json() }
                var summary = (try? metadata(Data(contentsOf: xmlURL)).first?.fields) ?? [:]
                summary.merge(receipt.fields) { _, new in new }
                summary["path"] = .string(url.path)
                summary["format"] = .string(ext)
                return try Value.object(summary).json()
            }
            let result = try await exportConverted(to: url, replace: replace, rate: a["rate"],
                capture: { _ = try await write($0, replace: false) }, adapter: convert)
            return try result.json()
        }
        guard !path.isEmpty || a["otio_json"].truthy else { throw ToolFailure("Provide a path or raw otio_json.") }
        let capture = try await bridge.guardedCall(BridgeRequest("fcpxml.captureImportDestination"),
                                                    requiring: Self.boundImportFlags)
        guard !capture.rejectsEdit, capture["status"] == "ok", let token = capture["destinationToken"].stringValue,
              !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ToolFailure("Cannot verify the import destination: \(try capture.json())")
        }
        if nativeXML {
            let data = try Data(contentsOf: xmlURL)
            guard let xml = String(data: data, encoding: .utf8) else { throw ToolFailure("FCPXML must be UTF-8.") }
            let reply = try await insert(xml, expectedToken: token)
            return try report(reply, data: data, format: ext)
        }
        if ext == "otio" || path.isEmpty {
            var input: [String: Value] = ["path": path.isEmpty ? "/dev/null" : .string(url.path)]
            if path.isEmpty { input["otio_json"] = a["otio_json"] }
            // Only the conversion is retriable. Never import a timeline twice after an ambiguous reply.
            let request = BridgeRequest("otio.toFCPXML", input)
            if let converted = try? await bridge.guardedCall(request, requiring: ["otioTimelineConversionV4"]),
               !converted.rejectsEdit, converted["status"] == "ok", let xml = converted["fcpxml"].stringValue,
               let prepared = try? prepareProject(xml) {
                let reply = try await insert(prepared, requireProject: true, expectedToken: token)
                return try report(reply, data: Data(prepared.utf8), format: path.isEmpty ? "otio_json" : ext,
                                  converter: "native")
            }
        }
        try Task.checkCancellation()
        let adapter = importAdapter ?? convert
        var input: [String: Value] = ["operation": "import", "path": a["path"], "rate": a["rate"], "otio_json": a["otio_json"]]
        if ext == "otio" || path.isEmpty {
            // An older adapter can silently turn a marked generator into a
            // gap. Check the actual JSON passed to it, including collections.
            let json: Value = path.isEmpty ? a["otio_json"] : .string(try String(contentsOf: url, encoding: .utf8))
            try Self.checkGeneratorMarkers(json.decodedJSON())
            input["otio_json"] = json
            input["path"] = ""
        }
        let documents = try await adapter(input)
        return try await importDocuments(documents, format: path.isEmpty ? "otio_json" : ext, destinationToken: token)
    }

    private static func checkGeneratorMarkers(_ node: Value) throws {
        if node["OTIO_SCHEMA"].text.hasPrefix("Clip."), !node["markers"].isNull,
           node["markers"].arrayValue?.isEmpty != true {
            let refs = node["media_references"].fields
            let key = node["active_media_reference_key"].stringValue
            let ref = refs.isEmpty && key == nil ? node["media_reference"] : refs[key ?? "DEFAULT_MEDIA"] ?? .null
            if ref["OTIO_SCHEMA"].text.hasPrefix("GeneratorReference."),
               !["Title", "title", "fcpx.title"].contains(ref["generator_kind"].text) {
                let title = ["text_xml", "text_style_def_xml"].contains { key in
                    let value = ref["parameters"][key]
                    return !value.text.isEmpty || !value.list.isEmpty
                }
                guard title else {
                    throw ToolFailure("Cannot preserve a marker on a non-title generator. Move the marker before importing.")
                }
            }
        }
        if let tracks = node.fields["tracks"] { try checkGeneratorMarkers(tracks) }
        for child in node["children"].list { try checkGeneratorMarkers(child) }
    }

    // Older adapters ignore replacement flags. Only the client sees the final
    // path, and it captures consent before either of the two long operations.
    func exportConverted(to destination: URL, replace: Bool, rate: Value,
                         capture: (URL) async throws -> Void,
                         adapter: ([String: Value]) async throws -> Value,
                         exchangeFiles: (URL, URL) throws -> Int32 = TimelineExchange.exchangeFiles) async throws -> Value {
        let files = FileManager.default
        let parent = try parentIdentity(destination, xml: false)
        let before = try destinationStamp(destination)
        let ext = destination.pathExtension.lowercased()
        guard before == nil || (replace && ["otio", "edl", "aaf"].contains(ext)) else {
            throw ToolFailure("Output exists. Request replacement for a regular timeline file or choose a new name.")
        }
        let prefix = before == nil ? ".splicekit-" : ".splicekit-recovery-"
        let folder = destination.deletingLastPathComponent().appendingPathComponent(prefix + UUID().uuidString)
        try files.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        guard let directory = try fileInfo(folder) else { throw ToolFailure("Missing conversion directory.") }
        func ownsDirectory() -> Bool {
            guard let current = try? fileInfo(folder) else { return false }
            return current.st_dev == directory.st_dev && current.st_ino == directory.st_ino
        }
        // A failed capture or nested adapter can leave its own unconfirmed
        // publication inside this folder. Keep the paths reported to the user.
        var retain = true
        defer {
            if ownsDirectory() {
                if retain { _ = Darwin.rmdir(folder.path) }
                else { try? files.removeItem(at: folder) }
            }
        }
        let source = folder.appendingPathComponent("timeline.fcpxml")
        let staged = folder.appendingPathComponent(destination.lastPathComponent)
        try await capture(source)
        guard let captured = try destinationStamp(source) else { throw ToolFailure("Missing captured timeline.") }
        defer {
            if ownsDirectory(), (try? destinationStamp(source)) == captured { _ = Darwin.unlink(source.path) }
        }
        let result = try await adapter(["operation": "export", "source": .string(source.path),
                                        "path": .string(staged.path), "rate": rate, "replaceExisting": false])
        try Task.checkCancellation()
        if result["uncertain"] == true || !result["stagingPath"].isNull {
            throw ToolFailure(try result.json())
        }
        guard !result.rejectsEdit, result["status"] == "ok", result["path"] == .string(staged.path),
              let bytes = result["bytes"].intValue, bytes > 0 else {
            throw ToolFailure(result["error"].stringValue ?? "Invalid export response from OpenTimelineIO adapter.")
        }
        guard try parentIdentity(destination, xml: false) == parent, ownsDirectory(),
              try destinationStamp(source) == captured else {
            throw ToolFailure("Destination directory or captured timeline changed during conversion. Inspect \(folder.path).")
        }
        var receipt = result.fields
        retain = false
        if ext == "otiod" {
            let bundle = try bundleRevision(staged, bytes: bytes)
            retain = true
            guard let code = try? moveExclusive(staged, destination) else { throw uncertainPublication(staged, destination) }
            if code != 0 {
                guard ownsDirectory(), (try? bundleRevision(staged, bytes: bytes)) == bundle else {
                    throw uncertainPublication(staged, destination)
                }
                // Remove only known members of the unchanged, rejected stage.
                for name in bundle.keys.sorted(by: >) {
                    let member = name.isEmpty ? staged : staged.appendingPathComponent(name)
                    if bundle[name]?["size"].intValue != nil { _ = Darwin.unlink(member.path) }
                    else { _ = Darwin.rmdir(member.path) }
                }
                throw ToolFailure("Cannot publish \(destination.path): \(String(cString: strerror(code)))")
            }
            guard (try? bundleRevision(destination, bytes: bytes)) == bundle else {
                throw uncertainPublication(staged, destination)
            }
        } else {
            guard let candidate = try destinationStamp(staged), candidate["size"].intValue == bytes else {
                throw ToolFailure("Missing or incomplete OpenTimelineIO export.")
            }
            // A failed publication can leave a different file in this slot.
            // Never remove the folder recursively after touching the final name.
            func discardCandidate() -> Bool {
                ownsDirectory() && (try? destinationStamp(staged)) == candidate && Darwin.unlink(staged.path) == 0
            }
            if let before {
                guard try destinationStamp(destination) == before else {
                    throw ToolFailure("Destination changed during conversion.")
                }
                try Task.checkCancellation()
                // An open writer may still save to the displaced inode. Never
                // swap back or remove the recovery entry, even on success.
                retain = true
                let code = try exchangeFiles(staged, destination)
                if code != 0 && discardCandidate() {
                    throw ToolFailure("Cannot safely exchange files. Choose a fresh filename. \(String(cString: strerror(code)))")
                }
                guard code == 0, ownsDirectory(), matchesExchangedFile(staged, before),
                      matchesExchangedFile(destination, candidate) else {
                    let failure: Value = ["status": "error", "uncertain": true, "fileExchangeVerified": false,
                                          "path": .string(destination.path), "recoveryPath": .string(staged.path),
                                          "error": "Save conflict. Inspect both files before continuing."]
                    throw ToolFailure(try failure.json())
                }
                receipt["fileExchangeVerified"] = true
                receipt["recoveryPath"] = .string(staged.path)
            } else {
                retain = true
                try publishNew(staged, to: destination, candidate: candidate, discard: discardCandidate)
            }
        }
        receipt["path"] = .string(destination.path)
        return .object(receipt)
    }

    // Match the moved directory and its relative entries without rewriting
    // any media URLs. A rename can advance the root's ctime.
    private func bundleRevision(_ root: URL, bytes: Int) throws -> [String: Value] {
        var entries: [String: Value] = [:]
        var pending = [""]
        var remaining = bytes
        while let name = pending.popLast() {
            let url = name.isEmpty ? root : root.appendingPathComponent(name)
            guard entries[name] == nil, let info = try fileInfo(url), let inode = Int(exactly: info.st_ino) else {
                throw ToolFailure("Missing or ambiguous bundle entry at \(url.path).")
            }
            if info.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR) {
                entries[name] = ["device": .int(Int(info.st_dev)), "inode": .int(inode)]
                for child in try FileManager.default.contentsOfDirectory(atPath: url.path) {
                    pending.append(name.isEmpty ? child : name + "/" + child)
                }
            } else {
                guard var stamp = try destinationStamp(url)?.fields, let size = stamp["size"]?.intValue,
                      size <= remaining else { throw ToolFailure("Incomplete bundle entry at \(url.path).") }
                remaining -= size
                stamp.removeValue(forKey: "ctimeNS")
                entries[name] = .object(stamp)
            }
        }
        guard remaining == 0, (entries["content.otio"]?["size"].intValue ?? 0) > 0,
              let current = try fileInfo(root), Int(current.st_dev) == entries[""]?["device"].intValue,
              Int(exactly: current.st_ino) == entries[""]?["inode"].intValue else {
            throw ToolFailure("Missing or changed OpenTimelineIO bundle at \(root.path).")
        }
        return entries
    }

    static func exchangeFiles(_ staged: URL, _ destination: URL) -> Int32 {
        renamex_np(staged.path, destination.path, UInt32(RENAME_SWAP)) == 0 ? 0 : errno
    }

    private func uncertainPublication(_ staged: URL, _ destination: URL) -> ToolFailure {
        let failure: Value = ["status": "error", "uncertain": true, "path": .string(destination.path),
                              "stagingPath": .string(staged.path),
                              "error": "Cannot verify the new output. Inspect the destination and any retained staging file before continuing."]
        return ToolFailure((try? failure.json()) ?? "Unconfirmed publication. Inspect \(destination.path) and \(staged.path).")
    }

    private func publishNew(_ staged: URL, to destination: URL, candidate: Value,
                            discard: (() -> Bool)? = nil) throws {
        let unsupported = [ENOTSUP, EOPNOTSUPP, EPERM, EINVAL, ENOSYS]
        guard var code = try? linkFile(staged, destination) else { throw uncertainPublication(staged, destination) }
        if unsupported.contains(code) {
            guard (try? destinationStamp(staged)) == candidate, let moved = try? moveExclusive(staged, destination) else {
                throw uncertainPublication(staged, destination)
            }
            code = moved
        } else if code == 0 {
            // Verify the two-link revision before dropping our private name.
            guard matchesExchangedFile(staged, candidate, links: 2),
                  let output = try? fileInfo(destination), Int(output.st_dev) == candidate["device"].intValue,
                  Int(exactly: output.st_ino) == candidate["inode"].intValue, output.st_nlink == 2,
                  Darwin.unlink(staged.path) == 0 else { throw uncertainPublication(staged, destination) }
        }
        guard code == 0 else {
            guard (try? destinationStamp(staged)) == candidate else { throw uncertainPublication(staged, destination) }
            _ = discard?()
            if unsupported.contains(code) { throw ToolFailure("Exclusive publication unavailable. Choose another volume.") }
            throw ToolFailure("Cannot publish \(destination.path): \(String(cString: strerror(code)))")
        }
        guard matchesExchangedFile(destination, candidate) else {
            throw uncertainPublication(staged, destination)
        }
    }

    private func matchesExchangedFile(_ url: URL, _ expected: Value, links: Int = 1) -> Bool {
        // Both rename and link operations can advance ctime.
        guard let current = try? destinationStamp(url, links: links) else { return false }
        return ["device", "inode", "size", "mtimeNS", "sha256"].allSatisfy { current[$0] == expected[$0] }
    }

    static func readFileInfo(_ url: URL) throws -> stat? {
        var info = stat()
        if lstat(url.path, &info) == 0 { return info }
        if errno == ENOENT { return nil }
        throw ToolFailure("Cannot inspect \(url.path): \(String(cString: strerror(errno)))")
    }

    private func outputType(_ url: URL) throws -> FileAttributeType? {
        do { return try FileManager.default.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile { return nil }
    }

    func destinationStamp(_ url: URL, links: Int = 1) throws -> Value? {
        guard let info = try fileInfo(url) else { return nil }
        guard info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG), Int(info.st_nlink) == links,
              let inode = Int(exactly: info.st_ino) else {
            throw ToolFailure("Expected a regular output file without aliases at \(url.path).")
        }
        func nanoseconds(_ stamp: timespec) throws -> Value {
            let (seconds, overflow) = stamp.tv_sec.multipliedReportingOverflow(by: 1_000_000_000)
            let (total, additionOverflow) = seconds.addingReportingOverflow(stamp.tv_nsec)
            guard !overflow, !additionOverflow else { throw ToolFailure("Cannot represent the destination timestamp.") }
            return .int(total)
        }
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw ToolFailure("Cannot read the destination for verification.") }
        defer { close(fd) }
        var opened = stat()
        guard fstat(fd, &opened) == 0, opened.st_dev == info.st_dev, opened.st_ino == info.st_ino,
              opened.st_size == info.st_size else { throw ToolFailure("Destination changed before verification.") }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        var hash = SHA256()
        while let block = try file.read(upToCount: 1_048_576), !block.isEmpty { hash.update(data: block) }
        guard let current = try fileInfo(url), current.st_dev == info.st_dev, current.st_ino == info.st_ino,
              Int(current.st_nlink) == links, current.st_size == info.st_size,
              try nanoseconds(current.st_mtimespec) == nanoseconds(info.st_mtimespec),
              try nanoseconds(current.st_ctimespec) == nanoseconds(info.st_ctimespec) else {
            throw ToolFailure("Destination changed during verification.")
        }
        return ["device": .int(Int(info.st_dev)), "inode": .int(inode), "size": .int(Int(info.st_size)),
                "mtimeNS": try nanoseconds(info.st_mtimespec), "ctimeNS": try nanoseconds(info.st_ctimespec),
                "sha256": .string(hash.finalize().map { String(format: "%02x", $0) }.joined())]
    }

    private func parentIdentity(_ url: URL, xml: Bool) throws -> String {
        let parent = url.deletingLastPathComponent()
        let resolved = parent.resolvingSymlinksInPath()
        for folder in [parent, resolved] {
            var current = folder
            while current.path != "/" {
                if current.pathExtension.lowercased() == "fcpxmld" {
                    guard xml, current.path == folder.path, url.lastPathComponent == "Info.fcpxml",
                          try outputType(current) == .typeDirectory else {
                        throw ToolFailure("Only Info.fcpxml may be exported inside an FCPXML package.")
                    }
                }
                let next = current.deletingLastPathComponent()
                guard next.path != current.path else { break }
                current = next
            }
        }
        guard let info = try fileInfo(resolved), info.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR) else {
            throw ToolFailure("Expected an output directory.")
        }
        return "\(info.st_dev):\(info.st_ino)"
    }

    private func write(_ destination: URL, replace: Bool, audio: [String: Value]? = nil) async throws -> Value {
        let files = FileManager.default
        let ext = destination.pathExtension.lowercased()
        if let audio {
            guard ext.isEmpty || ext == audio["format"]?.text else {
                throw ToolFailure("Output filename extension must match the audio format.")
            }
        } else if !["fcpxml", "xml"].contains(ext) {
            throw ToolFailure("Use .fcpxml, .xml or an FCPXML package for project export.")
        }
        let parent = try parentIdentity(destination, xml: audio == nil)
        let before = try destinationStamp(destination)
        if before != nil {
            guard replace else { throw ToolFailure("Output already exists. Explicit replacement is required.") }
            if audio == nil {
                guard before?["size"].intValue != 0 else { throw ToolFailure("Cannot replace an empty XML file.") }
                let document = try XMLDocument(data: Data(contentsOf: destination), options: [.nodeLoadExternalEntitiesNever])
                guard try Self.kind(document) == "project" else { throw ToolFailure("Expected an existing FCPXML project.") }
            }
        }
        func request(_ url: URL, expected: Value?) -> BridgeRequest {
            var params = audio ?? [:]
            params[audio == nil ? "path" : "outputPath"] = .string(url.path)
            params["replaceExisting"] = .bool(expected != nil)
            params["expectedDestination"] = expected
            return BridgeRequest(audio == nil ? "fcpxml.export" : "flexmusic.renderToFile", params)
        }
        var required = audio == nil ? ["fcpxmlVerifiedPublication", "fcpxmlStructureVerified", "fileRevisionVerified"]
                                    : ["flexMusicSafePublication", "flexMusicVerifiedDuration", "fileRevisionVerified"]
        if before != nil { required.append("fileExchangeVerified") }
        if let receipt = try await bridge.exportIfSupported(request(destination, expected: before), requiring: required) {
            do {
                let result = try verifyOutput(receipt, url: destination, audio: audio, approved: before)
                guard try parentIdentity(destination, xml: audio == nil) == parent,
                      receipt["fileIdentity"] != before, try destinationStamp(destination) == receipt["fileIdentity"] else {
                    throw ToolFailure("Unconfirmed publication. Inspect the destination before retrying.")
                }
                return result
            } catch {
                // Keep both paths if another save overtook a positive receipt.
                guard before != nil, receipt["status"] == "ok" else { throw error }
                let failure: Value = ["status": "error", "uncertain": true, "fileExchangeVerified": false,
                                      "path": .string(destination.path), "recoveryPath": receipt["recoveryPath"],
                                      "error": .string(error.localizedDescription)]
                throw ToolFailure(try failure.json())
            }
        }
        guard before == nil else { throw ToolFailure("Update the bridge for verified replacement or choose a new filename.") }
        var project: Value?
        if audio == nil {
            let state = try await bridge.call(BridgeRequest("timeline.getDetailedState"))
            let seconds = state["duration"].fields["seconds"] ?? (state["itemCount"].intValue == 0 ? 0 : .null)
            guard !state.rejectsEdit, state["sequenceName"].stringValue?.isEmpty == false,
                  seconds.isFiniteNumber, seconds.number >= 0 else {
                throw ToolFailure("Cannot verify the source project name and duration.")
            }
            project = ["projectName": state["sequenceName"], "durationSeconds": seconds]
        }

        // A legacy writer receives only a private pathname, even for an explicit
        // replace request. Its result can only acquire a previously absent name.
        guard try parentIdentity(destination, xml: audio == nil) == parent, try destinationStamp(destination) == nil else {
            throw ToolFailure("Destination changed before export.")
        }
        // Legacy protected writers only allow the exact Info.fcpxml entry
        // inside a package. Keep their private output beside the package.
        let directory = destination.deletingLastPathComponent().resolvingSymlinksInPath()
        let root = directory.pathExtension.lowercased() == "fcpxmld" ? directory.deletingLastPathComponent() : directory
        let folder = root.appendingPathComponent(".splicekit-" + UUID().uuidString)
        try files.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let staged = folder.appendingPathComponent(destination.lastPathComponent)
        guard let directory = try fileInfo(folder) else { throw ToolFailure("Missing export directory.") }
        defer {
            if let current = try? fileInfo(folder), current.st_dev == directory.st_dev, current.st_ino == directory.st_ino {
                _ = Darwin.rmdir(folder.path)
            }
        }
        let receipt = try await bridge.call(request(staged, expected: nil))
        try Task.checkCancellation()
        return try publish(receipt, staged: staged, to: destination, audio: audio, project: project, parent: parent)
    }

    func publish(_ receipt: Value, staged: URL, to destination: URL, audio: [String: Value]? = nil,
                 project: Value? = nil, parent: String? = nil) throws -> Value {
        var result = try verifyOutput(receipt, url: staged, audio: audio, legacy: true, project: project).fields
        let current = try parentIdentity(destination, xml: audio == nil)
        guard parent == nil || parent == current else { throw ToolFailure("Destination directory changed during export.") }
        try Task.checkCancellation()
        guard let candidate = result.removeValue(forKey: "fileIdentity") else { throw ToolFailure("Missing staged revision.") }
        try publishNew(staged, to: destination, candidate: candidate)
        result["path"] = .string(destination.path)
        return .object(result)
    }

    private func measuredDuration(_ url: URL, format: Value) throws -> Double {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let header = try file.read(upToCount: 12) ?? Data()
        let wave = header.starts(with: "RIFF".utf8) && header.dropFirst(8).starts(with: "WAVE".utf8)
        guard format == "wav" ? wave : header.dropFirst(4).starts(with: "ftyp".utf8) else {
            throw ToolFailure("Invalid rendered audio container.")
        }
        let audio = try AVAudioFile(forReading: url)
        let rate = audio.processingFormat.sampleRate
        guard rate.isFinite, rate > 0, audio.length > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: audio.processingFormat, frameCapacity: 65536) else {
            throw ToolFailure("Cannot verify rendered audio.")
        }
        var frames: AVAudioFramePosition = 0
        while frames < audio.length {
            try audio.read(into: buffer)
            guard buffer.frameLength > 0 else { throw ToolFailure("Truncated audio.") }
            frames += AVAudioFramePosition(buffer.frameLength)
        }
        return Double(frames) / rate
    }

    func verifyOutput(_ receipt: Value, url: URL, audio: [String: Value]?, legacy: Bool = false,
                      project: Value? = nil, approved: Value? = nil) throws -> Value {
        guard !receipt.rejectsEdit, receipt["status"] == "ok", receipt["path"] == .string(url.path),
              let size = receipt[audio == nil ? "bytes" : "fileSizeBytes"].intValue, size > 0,
              let stamp = try destinationStamp(url), stamp["size"].intValue == size else {
            throw ToolFailure("Unconfirmed export to \(url.path): \(try receipt.json())")
        }
        if let approved {
            guard receipt["fileExchangeVerified"] == true, let path = receipt["recoveryPath"].stringValue,
                  (path as NSString).isAbsolutePath, path != url.path,
                  matchesExchangedFile(URL(fileURLWithPath: path), approved) else {
                throw ToolFailure("Unconfirmed replacement. Inspect both paths before continuing: \(try receipt.json())")
            }
        }
        if !legacy || receipt.fields["fileIdentity"] != nil {
            let identity = receipt["fileIdentity"]
            var recorded = stamp.fields
            if legacy && identity.fields["sha256"] == nil { recorded.removeValue(forKey: "sha256") }
            guard identity == .object(recorded),
                  ["device", "inode", "size", "mtimeNS", "ctimeNS"].allSatisfy({ identity[$0].intValue != nil }) else {
                throw ToolFailure("Unconfirmed export. The published file identity is missing or changed.")
            }
        }
        var result = receipt.fields
        if let audio {
            guard let requested = audio["durationSeconds"], requested.isFiniteNumber, requested.number > 0,
                  receipt["format"] == audio["format"], receipt["durationSeconds"].isFiniteNumber,
                  receipt["durationSeconds"].number == requested.number else {
                throw ToolFailure("Unconfirmed audio format or requested duration.")
            }
            if legacy {
                result["actualDurationSeconds"] = .double(try measuredDuration(url, format: receipt["format"]))
                result["requestedDurationSeconds"] = result["requestedDurationSeconds"] ?? requested
            }
            var keys = ["requestedDurationSeconds", "actualDurationSeconds"]
            if !legacy || result["fittedDurationSeconds"] != nil { keys.append("fittedDurationSeconds") }
            let lengths = keys.compactMap { result[$0] }
            guard lengths.count == keys.count, lengths.allSatisfy({ $0.isFiniteNumber && $0.number > 0 }),
                  lengths.first?.number == requested.number, legacy || receipt["durationToleranceSeconds"].number == 0.1,
                  let shortest = lengths.map(\.number).min(), let longest = lengths.map(\.number).max(),
                  longest - shortest <= 0.1 + 1e-9 else {
                throw ToolFailure("Unconfirmed audio fit or measured duration: \(try receipt.json())")
            }
        } else {
            guard legacy || (receipt["durationValue"].intValue != nil && receipt["durationTimescale"].intValue != nil) else {
                throw ToolFailure("Missing exact project duration.")
            }
            try verifyProject(url, expected: legacy ? project ?? .null : receipt)
        }
        guard try destinationStamp(url) == stamp else { throw ToolFailure("Export changed during verification.") }
        if legacy { result["fileIdentity"] = stamp } // Private stamp for publication only.
        return .object(result)
    }

    private func verifyProject(_ url: URL, expected: Value) throws {
        let document = try XMLDocument(data: Data(contentsOf: url), options: [.nodeLoadExternalEntitiesNever])
        let projects = try document.nodes(forXPath: "//project")
        guard try Self.kind(document) == "project", projects.count == 1, let project = projects.first as? XMLElement,
              let name = project.attribute(forName: "name")?.stringValue,
              !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, name == expected["projectName"].stringValue,
              !expected["projectUID"].truthy || project.attribute(forName: "uid")?.stringValue == expected["projectUID"].stringValue,
              let sequence = project.elements(forName: "sequence").first,
              let duration = sequence.attribute(forName: "duration")?.stringValue, duration.hasSuffix("s") else {
            throw ToolFailure("Missing or mismatched exported project name, identity or duration.")
        }
        let empty = try sequence.nodes(forXPath: "spine/*").isEmpty
        let parts = duration.dropLast().split(separator: "/", omittingEmptySubsequences: false)
        guard (1...2).contains(parts.count), parts.allSatisfy({ !$0.isEmpty && $0.allSatisfy { $0.isASCII && $0.isNumber } }),
              let value = Int(parts[0]), let scale = (parts.count == 1 ? 1 : Int(parts[1])), scale > 0,
              expected["durationSeconds"].isFiniteNumber,
              abs(Double(value) / Double(scale) - expected["durationSeconds"].number) <= 1e-9,
              (value == 0) == empty else {
            throw ToolFailure("Exported duration does not match the project.")
        }
        if !expected["durationValue"].isNull || !expected["durationTimescale"].isNull {
            guard let numerator = expected["durationValue"].intValue, let denominator = expected["durationTimescale"].intValue,
                  denominator > 0, value.multipliedFullWidth(by: denominator) == numerator.multipliedFullWidth(by: scale) else {
                throw ToolFailure("Exported duration does not match project time.")
            }
        }
        var resources: [String: String] = [:]
        for case let element as XMLElement in try document.nodes(forXPath: "/fcpxml/resources/* | //text-style-def") {
            guard let id = element.attribute(forName: "id")?.stringValue,
                  !id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, resources[id] == nil else {
                throw ToolFailure("Missing or duplicate FCPXML resource ID.")
            }
            resources[id] = element.name
        }
        let required: [String: Set<String>] = [
            "asset-clip": ["asset"], "ref-clip": ["media"], "mc-clip": ["media"],
            "video": ["asset", "effect"], "audio": ["asset", "effect"], "title": ["effect"],
            "filter-video": ["effect"], "filter-audio": ["effect"]
        ]
        let optional: [String: Set<String>] = ["text-style": ["text-style-def"], "filter-video-mask": ["effect"]]
        let timing: Set<String> = ["start", "offset", "duration", "audioStart", "audioDuration", "tcStart",
                                   "posterOffset", "frameDuration", "srcStart", "srcDuration", "startOffset", "endOffset"]
        let requiredTimes = ["gap": ["duration"], "transition": ["duration"], "keyframe": ["time"], "timept": ["time", "value"]]
        let seconds = try NSRegularExpression(pattern: #"\A-?[0-9]+(?:/[1-9][0-9]*)?s\z"#)
        for case let element as XMLElement in try document.nodes(forXPath: "//*") {
            let tag = element.name ?? ""
            let keys = timing.intersection((element.attributes ?? []).compactMap(\.name)).union(requiredTimes[tag] ?? [])
            for key in keys {
                let text = element.attribute(forName: key)?.stringValue ?? ""
                let parts = text.dropLast().split(separator: "/")
                guard seconds.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil,
                      let numerator = Int64(parts[0]), parts.count == 1 || Int32(parts[1]) != nil,
                      !["duration", "audioDuration", "srcDuration"].contains(key) || numerator >= 0,
                      key != "frameDuration" || numerator > 0 else {
                    throw ToolFailure("Invalid or missing \(tag) \(key).")
                }
            }
            if let format = element.attribute(forName: "format")?.stringValue, resources[format] != "format" {
                throw ToolFailure("Unresolved FCPXML format.")
            }
            let ref = element.attribute(forName: "ref")?.stringValue
            if ref != nil || required[tag] != nil {
                guard let ref, let kind = resources[ref], (required[tag] ?? optional[tag])?.contains(kind) != false else {
                    throw ToolFailure("Unresolved or mistyped \(tag) reference.")
                }
            }
        }
        func mediaRefs(_ nodes: [XMLNode]) -> [String] {
            nodes.compactMap { ($0 as? XMLElement)?.attribute(forName: "ref")?.stringValue }
                .filter { resources[$0] == "media" }
        }
        var edges: [String: [String]] = [:]
        for case let media as XMLElement in try document.nodes(forXPath: "/fcpxml/resources/media") {
            if let id = media.attribute(forName: "id")?.stringValue {
                edges[id] = mediaRefs(try media.nodes(forXPath: ".//*[@ref]"))
            }
        }
        let roots = mediaRefs(try document.nodes(forXPath: "//*[@ref and not(ancestor::resources)]"))
        var pending = roots.map { ($0, false) }
        var active = Set<String>(), done = Set<String>()
        while let (ref, leaving) = pending.popLast() {
            if leaving {
                active.remove(ref)
                done.insert(ref)
            } else if !done.contains(ref) {
                guard active.insert(ref).inserted else { throw ToolFailure("Cyclic FCPXML media reference.") }
                pending.append((ref, true))
                pending.append(contentsOf: (edges[ref] ?? []).map { ($0, false) })
            }
        }
    }

    func importDocuments(_ documents: Value, format: String, destinationToken: String,
                         checkCancellation: (Int) throws -> Void = { _ in try Task.checkCancellation() }) async throws -> String {
        guard !documents.list.isEmpty else {
            throw ToolFailure(documents["error"].stringValue ?? "OpenTimelineIO adapter returned no timelines.")
        }
        var entries: [Value] = []
        var imported = 0
        var accepted = 0
        var failed: Int?
        for (index, doc) in documents.list.enumerated() {
            var summary = doc["summary"].fields
            if failed != nil {
                summary["status"] = "skipped"
            } else {
                do {
                    try checkCancellation(index)
                    guard !doc.rejectsEdit, let xml = doc["xml"].stringValue, !xml.isEmpty, doc["error"].isNull else {
                        throw ToolFailure(doc["error"].stringValue ?? "Missing FCPXML from adapter.")
                    }
                    let document = try XMLDocument(xmlString: xml, options: [.nodeLoadExternalEntitiesNever])
                    guard try document.nodes(forXPath: "//project").count == 1 else {
                        throw ToolFailure("Expected one project per converted timeline.")
                    }
                    summary["converter"] = summary["converter"] ?? "external_adapter"
                    let reply = try await insert(xml, requireProject: true, collection: documents.list.count > 1,
                                                 expectedToken: destinationToken)
                    summary.merge(reply.fields) { _, new in new }
                    if reply["status"] == "imported" { imported += 1 } else { accepted += 1 }
                } catch {
                    failed = index
                    if error is CancellationError { summary["cancelled"] = true }
                    summary["status"] = "error"
                    summary["error"] = .string(error.localizedDescription)
                }
            }
            entries.append(.object(summary))
        }
        var report: [String: Value] = ["status": accepted > 0 ? "accepted" : "imported", "format": .string(format),
                                       "timelines_imported": .int(imported), "timelines_accepted": .int(accepted),
                                       "timelines_total": .int(entries.count), "details": .array(entries)]
        if let failed {
            report["status"] = failed == 0 ? "error" : "partial"
            report["failedIndex"] = .int(failed)
            report["skippedIndices"] = .array(((failed + 1)..<entries.count).map(Value.int))
            throw ToolFailure(try Value.object(report).json())
        }
        return try Value.object(report).json()
    }

    private func prepareProject(_ xml: String) throws -> String {
        let document = try XMLDocument(xmlString: xml, options: [.nodeLoadExternalEntitiesNever])
        guard try Self.kind(document) == "project" else { throw ToolFailure("Expected a converted project.") }
        for node in try document.nodes(forXPath: "/fcpxml/library/event/asset-clip | /fcpxml/event/asset-clip") { node.detach() }
        if let root = document.rootElement() {
            for library in try document.nodes(forXPath: "/fcpxml/library") {
                for node in library.children ?? [] { node.detach(); root.addChild(node) }
                library.detach()
            }
        }
        return document.xmlString
    }

    static func kind(_ document: XMLDocument) throws -> String {
        guard document.rootElement()?.name == "fcpxml" else { throw ToolFailure("Expected FCPXML.") }
        let projects = try document.nodes(forXPath: "/fcpxml/project | /fcpxml/event/project | /fcpxml/library/event/project")
        guard try projects.count == document.nodes(forXPath: "//project").count else {
            throw ToolFailure("Unexpected FCPXML project location.")
        }
        if !projects.isEmpty {
            for project in projects {
                guard try project.nodes(forXPath: "sequence").count == 1,
                      try project.nodes(forXPath: "sequence/spine").count == 1 else {
                    throw ToolFailure("Each FCPXML project requires a sequence and spine.")
                }
            }
            return "project"
        }
        let clips: Set<String> = ["asset-clip", "clip", "ref-clip", "sync-clip", "mc-clip", "audition",
                                  "video", "audio", "title", "gap"]
        let items = try document.nodes(forXPath: "/fcpxml/* | /fcpxml/event/* | /fcpxml/library/* | /fcpxml/library/event/*")
        let tags = Set(items.compactMap(\.name)).subtracting(["resources", "import-options", "library", "event",
                                                             "smart-collection", "keyword-collection", "collection-folder"])
        guard !tags.isEmpty, tags.isSubset(of: clips) else {
            throw ToolFailure("FCPXML has no project or browser items.")
        }
        return "clips"
    }

    private func insert(_ xml: String, internalImport: Bool = true, requireProject: Bool = false,
                        collection: Bool = false, expectedToken: String? = nil) async throws -> Value {
        let document = try XMLDocument(xmlString: xml, options: [.nodeLoadExternalEntitiesNever])
        let kind = try Self.kind(document)
        let projectCount = try document.nodes(forXPath: "//project").count
        guard !requireProject || kind == "project" else { throw ToolFailure("Expected a converted project.") }
        let multiple = collection || projectCount > 1
        var params: [String: Value] = ["xml": .string(xml), "internal": .bool(internalImport),
                                       "requireProject": .bool(kind == "project")]
        if internalImport && multiple { params["allowFileFallback"] = false }
        if let expectedToken {
            guard internalImport, !expectedToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw ToolFailure("Expected an internal import and a nonempty destination token.")
            }
            params["expectedDestinationToken"] = .string(expectedToken)
            params["allowFileFallback"] = false
        }
        let request = BridgeRequest("fcpxml.import", params)
        let result: Value
        let verified: Bool
        if expectedToken != nil {
            result = try await bridge.guardedCall(request, requiring: Self.boundImportFlags)
            verified = true
        } else if internalImport && kind == "project" {
            (result, verified) = try await bridge.importProject(request, collection: multiple)
        } else {
            result = try await bridge.call(request)
            verified = false
        }
        let token = result["destinationToken"].stringValue
        let accepted = result["status"] == "accepted" && result.fields["verifiedProjectCount"] == nil && !result["imported"].truthy
        let imported = internalImport && result["status"] == "imported" &&
            (result.fields["imported"] == nil || result["imported"] == true) &&
            (kind != "project" || result["verifiedProjectCount"].intValue == projectCount)
        guard !result.rejectsEdit, result["importOK"] == true, result["importKind"] == .string(kind),
              !verified || token?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false,
              expectedToken == nil || token == expectedToken,
              ["accepted", "parseOK"].allSatisfy({ result.fields[$0] == nil || result[$0] == true }),
              accepted || imported else {
            throw ToolFailure("Unconfirmed \(kind) import. Check Final Cut Pro before retrying: \(try result.json())")
        }
        if internalImport && kind == "project" && !verified {
            var handoff = result.fields
            handoff["status"] = "accepted"
            handoff["imported"] = false
            handoff.removeValue(forKey: "verifiedProjectCount")
            return .object(handoff)
        }
        return result
    }

    private func report(_ reply: Value, data: Data, format: String, converter: Value? = nil) throws -> String {
        let details = (try? metadata(data)) ?? []
        var summary = reply.fields
        summary["format"] = .string(format)
        if let converter { summary["converter"] = converter }
        summary["timelines_total"] = .int(details.count)
        summary["timelines_imported"] = .int(reply["status"] == "imported" ? details.count : 0)
        summary["timelines_accepted"] = .int(reply["status"] == "accepted" ? details.count : 0)
        summary["details"] = .array(details)
        return try Value.object(summary).json()
    }

    private func metadata(_ data: Data) throws -> [Value] {
        let document = try XMLDocument(data: data, options: [.nodeLoadExternalEntitiesNever])
        let clipElements: Set<String> = ["asset-clip", "clip", "ref-clip", "sync-clip", "mc-clip", "video", "audio", "title", "audition"]
        return try document.nodes(forXPath: "//project").compactMap { node in
            guard let project = node as? XMLElement else { return nil }
            let duration = (try? project.nodes(forXPath: "sequence/@duration").first?.stringValue) ?? ""
            let parts = duration.trimmingCharacters(in: CharacterSet(charactersIn: "s")).split(separator: "/").compactMap { Double($0) }
            var info: [String: Value] = ["name": .string(project.attribute(forName: "name")?.stringValue ?? "unknown")]
            if let numerator = parts.first, parts.count == 1 || parts[1] > 0 {
                info["duration_seconds"] = .double(numerator / (parts.count > 1 ? parts[1] : 1))
            }
            // A clip's own audio and video elements are media components. Count
            // storyline items and connected clips, which carry a lane attribute.
            if let spine = try project.nodes(forXPath: "sequence/spine").first {
                let items = try spine.nodes(forXPath: "./* | .//spine/* | .//*[@lane]").compactMap { $0 as? XMLElement }
                info["clips"] = .int(items.filter { clipElements.contains($0.name ?? "") }.count)
                let connectedLanes = items.compactMap { $0.attribute(forName: "lane")?.stringValue }.compactMap(Int.init)
                info["tracks"] = .int(Set(connectedLanes).union([0]).count)
            }
            return .object(info)
        }
    }
}
