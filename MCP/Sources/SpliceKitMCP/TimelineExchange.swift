import Darwin
import Foundation
import MCP

struct TimelineExchange {
    let bridge: Bridge

    private func convert(_ input: [String: Value]) async throws -> Value {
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

    func run(_ name: String, _ a: Arguments) async throws -> String {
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
        let nativeXML = ["fcpxml", "fcpxmld"].contains(ext)
        let xmlURL = ext == "fcpxmld" ? url.appendingPathComponent("Info.fcpxml") : url
        if name == "export_xml" || name == "export_otio" {
            if nativeXML || name == "export_xml" {
                let replace = !path.isEmpty && (name == "export_otio" || a["replace_existing"] == true)
                let files = FileManager.default
                var created = false
                if ext == "fcpxmld" {
                    if let type = try outputType(url) {
                        guard type == .typeDirectory else { throw ToolFailure("Expected an FCPXML package directory.") }
                    } else {
                        try files.createDirectory(at: url, withIntermediateDirectories: true)
                        created = true
                    }
                }
                let receipt: Value
                do { receipt = try await write(xmlURL, replace: replace) }
                catch {
                    if created { _ = url.path.withCString { Darwin.rmdir($0) } }
                    throw error
                }
                if name == "export_xml" { return try receipt.json() }
                var summary = (try? metadata(Data(contentsOf: xmlURL)).first?.fields) ?? [:]
                summary.merge(receipt.fields) { _, new in new }
                summary["path"] = .string(url.path)
                summary["format"] = .string(ext)
                return try Value.object(summary).json()
            }
            let source = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathExtension("fcpxml")
            defer { try? FileManager.default.removeItem(at: source) }
            _ = try await write(source, replace: false)
            let result = try await convert(["operation": "export", "source": .string(source.path), "path": .string(url.path), "rate": a["rate"]])
            guard result["status"] == "ok", result["path"] == .string(url.path), (result["bytes"].intValue ?? 0) > 0 else {
                throw ToolFailure(result["error"].stringValue ?? "Invalid export response from OpenTimelineIO adapter.")
            }
            return try result.json()
        }
        guard !path.isEmpty || a["otio_json"].truthy else { throw ToolFailure("Provide a path or raw otio_json.") }
        if nativeXML {
            let data = try Data(contentsOf: xmlURL)
            guard let xml = String(data: data, encoding: .utf8) else { throw ToolFailure("FCPXML must be UTF-8.") }
            let reply = try await insert(xml)
            return try report(reply, data: data, format: ext)
        }
        if ext == "otio" || path.isEmpty {
            var input: [String: Value] = ["path": path.isEmpty ? "/dev/null" : .string(url.path)]
            if path.isEmpty { input["otio_json"] = a["otio_json"] }
            // Only the conversion is retriable. Never import a timeline twice after an ambiguous reply.
            let request = BridgeRequest("otio.toFCPXML", input)
            if let converted = try? await bridge.guardedCall(request, requiring: ["otioTimelineConversionV3"]),
               !converted.rejectsEdit, converted["status"] == "ok", let xml = converted["fcpxml"].stringValue,
               let prepared = try? prepareProject(xml) {
                let reply = try await insert(prepared, requireProject: true)
                return try report(reply, data: Data(prepared.utf8), format: path.isEmpty ? "otio_json" : ext,
                                  converter: "native")
            }
        }
        try Task.checkCancellation()
        let documents = try await convert(["operation": "import", "path": a["path"], "rate": a["rate"], "otio_json": a["otio_json"]])
        return try await importDocuments(documents, format: path.isEmpty ? "otio_json" : ext)
    }

    private func write(_ destination: URL, replace: Bool, audio: [String: Value]? = nil) async throws -> Value {
        try checkDestination(destination, replace: replace)
        let files = FileManager.default
        let publisher: BridgeRequest
        if var params = audio {
            guard destination.pathExtension.isEmpty || destination.pathExtension.lowercased() == params["format"]?.text else {
                throw ToolFailure("Output filename extension must match the audio format.")
            }
            // The protected renderer checks the real destination against its source media.
            params["outputPath"] = .string(destination.path)
            params["replaceExisting"] = .bool(replace)
            publisher = BridgeRequest("flexmusic.renderToFile", params)
        } else {
            publisher = BridgeRequest("fcpxml.export", ["path": .string(destination.path), "replaceExisting": .bool(replace)])
        }
        let capability = audio == nil ? "otioTimelineConversionV2" : "flexMusicSafePublication"
        if let receipt = try await bridge.exportIfSupported(publisher, requiring: capability) {
            try verifyOutput(receipt, url: destination, format: audio?["format"])
            return receipt
        }
        if audio != nil, try outputType(destination) != nil {
            throw ToolFailure("Update the SpliceKit bridge for safe audio replacement or choose a new filename.")
        }
        // Legacy XML and FlexMusic may delete or truncate their destination before rendering.
        let folder = destination.deletingLastPathComponent().appendingPathComponent(".splicekit-" + UUID().uuidString)
        try files.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: folder) }
        let staged = folder.appendingPathComponent(destination.lastPathComponent)
        let request: BridgeRequest
        if var params = audio {
            params["outputPath"] = .string(staged.path)
            params["replaceExisting"] = false
            request = BridgeRequest("flexmusic.renderToFile", params)
        } else {
            request = BridgeRequest("fcpxml.export", ["path": .string(staged.path), "replaceExisting": false])
        }
        let reply = try await bridge.call(request)
        try Task.checkCancellation()
        return try publish(reply, staged: staged, to: destination, replace: replace, format: audio?["format"])
    }

    func publish(_ reply: Value, staged: URL, to destination: URL, replace: Bool, format: Value?) throws -> Value {
        try verifyOutput(reply, url: staged, format: format)
        // Only the native music publisher can authorize replacing an existing audio file.
        let allowReplacement = format == nil && replace
        try checkDestination(destination, replace: allowReplacement)
        if allowReplacement {
            guard Darwin.rename(staged.path, destination.path) == 0 else {
                throw ToolFailure("Cannot publish \(destination.path): \(String(cString: strerror(errno)))")
            }
        } else {
            try FileManager.default.linkItem(at: staged, to: destination)
        }
        var result = reply.fields
        result["path"] = .string(destination.path)
        return .object(result)
    }

    private func outputType(_ url: URL) throws -> FileAttributeType? {
        do { return try FileManager.default.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile { return nil }
    }

    private func checkDestination(_ url: URL, replace: Bool) throws {
        if let type = try outputType(url) {
            guard type == .typeRegular, replace else {
                throw ToolFailure("Refusing to replace output at \(url.path). Check the path and replace_existing.")
            }
        }
    }

    private func verifyOutput(_ reply: Value, url: URL, format: Value?) throws {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        guard reply["status"] == "ok", reply["path"] == .string(url.path),
              let size = reply[format == nil ? "bytes" : "fileSizeBytes"].intValue, size > 0,
              attributes[.type] as? FileAttributeType == .typeRegular,
              (attributes[.size] as? NSNumber)?.intValue == size else {
            throw ToolFailure("Unconfirmed export to \(url.path): \(try reply.json())")
        }
        if let format {
            guard reply["format"] == format, reply["durationSeconds"].isFiniteNumber, reply["durationSeconds"].number > 0 else {
                throw ToolFailure("Unconfirmed audio format or duration.")
            }
        } else {
            let document = try XMLDocument(data: Data(contentsOf: url), options: [.nodeLoadExternalEntitiesNever])
            guard try Self.kind(document) == "project" else { throw ToolFailure("Missing project in FCPXML export.") }
        }
    }

    func importDocuments(_ documents: Value, format: String) async throws -> String {
        guard !documents.list.isEmpty else {
            throw ToolFailure(documents["error"].stringValue ?? "OpenTimelineIO adapter returned no timelines.")
        }
        var entries: [Value] = []
        var imported = 0
        var accepted = 0
        var failed: Int?
        for (index, doc) in documents.list.enumerated() {
            try Task.checkCancellation()
            var summary = doc["summary"].fields
            if failed != nil {
                summary["status"] = "skipped"
            } else {
                do {
                    guard !doc.rejectsEdit, let xml = doc["xml"].stringValue, !xml.isEmpty, doc["error"].isNull else {
                        throw ToolFailure(doc["error"].stringValue ?? "Missing FCPXML from adapter.")
                    }
                    let document = try XMLDocument(xmlString: xml, options: [.nodeLoadExternalEntitiesNever])
                    guard try document.nodes(forXPath: "//project").count == 1 else {
                        throw ToolFailure("Expected one project per converted timeline.")
                    }
                    summary["converter"] = summary["converter"] ?? "external_adapter"
                    let reply = try await insert(xml, requireProject: true)
                    summary.merge(reply.fields) { _, new in new }
                    if reply["status"] == "imported" { imported += 1 } else { accepted += 1 }
                } catch is CancellationError { throw CancellationError() }
                catch {
                    failed = index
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

    private func insert(_ xml: String, internalImport: Bool = true, requireProject: Bool = false) async throws -> Value {
        let document = try XMLDocument(xmlString: xml, options: [.nodeLoadExternalEntitiesNever])
        let kind = try Self.kind(document)
        let projectCount = try document.nodes(forXPath: "//project").count
        guard !requireProject || kind == "project" else { throw ToolFailure("Expected a converted project.") }
        let request = BridgeRequest("fcpxml.import", ["xml": .string(xml), "internal": .bool(internalImport),
                                                        "requireProject": .bool(kind == "project")])
        let result: Value
        if internalImport && kind == "project" {
            result = try await bridge.guardedCall(request, requiring: ["fcpxmlImportAcknowledgement", "fcpxmlProjectReceiptVerified"])
        } else {
            result = try await bridge.call(request)
        }
        let accepted = result["status"] == "accepted" && !result["verifiedProjectCount"].truthy && !result["imported"].truthy
        let imported = internalImport && result["status"] == "imported" &&
            (result.fields["imported"] == nil || result["imported"] == true) &&
            (kind != "project" || result["verifiedProjectCount"].intValue == projectCount)
        guard !result.rejectsEdit, result["importOK"] == true, result["importKind"] == .string(kind),
              ["accepted", "parseOK"].allSatisfy({ result.fields[$0] == nil || result[$0] == true }),
              accepted || imported else {
            throw ToolFailure("Unconfirmed \(kind) import. Check Final Cut Pro before retrying: \(try result.json())")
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
