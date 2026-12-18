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
        let path = a["path"].text
        let url = URL(fileURLWithPath: path)
        let ext = url.pathExtension.lowercased()
        let nativeXML = ["fcpxml", "fcpxmld"].contains(ext)
        let xmlURL = ext == "fcpxmld" ? url.appendingPathComponent("Info.fcpxml") : url
        if name == "export_otio" {
            guard !path.isEmpty else { throw ToolFailure("An output path is required.") }
            if nativeXML {
                if ext == "fcpxmld" { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
                _ = try await bridge.call(BridgeRequest("fcpxml.export", ["path": .string(xmlURL.path)]))
                let data = try Data(contentsOf: xmlURL)
                var summary = (try? metadata(data).first?.fields) ?? [:]
                summary.merge(["status": "ok", "path": .string(path), "format": .string(ext), "bytes": .int(data.count)]) { _, new in new }
                return try Value.object(summary).json()
            }
            let source = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathExtension("fcpxml")
            defer { try? FileManager.default.removeItem(at: source) }
            _ = try await bridge.call(BridgeRequest("fcpxml.export", ["path": .string(source.path)]))
            let result = try await convert(["operation": "export", "source": .string(source.path), "path": a["path"], "rate": a["rate"]])
            guard result["status"] == "ok" else {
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
            if let converted = try? await bridge.guardedCall(request, requiring: ["otioTimelineConversionV2"]),
               converted["status"] == "ok", let xml = converted["fcpxml"].stringValue,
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
                    guard let xml = doc["xml"].stringValue, !xml.isEmpty, doc["error"].isNull else {
                        throw ToolFailure(doc["error"].stringValue ?? "Missing FCPXML from adapter.")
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
        let projects = try document.nodes(forXPath: "//project")
        if !projects.isEmpty {
            for project in projects {
                guard try !project.nodes(forXPath: "sequence/spine").isEmpty else {
                    throw ToolFailure("Each FCPXML project requires a sequence and spine.")
                }
            }
            return "project"
        }
        let clips: Set<String> = ["asset-clip", "clip", "ref-clip", "sync-clip", "mc-clip", "audition",
                                  "video", "audio", "title", "gap", "generator", "caption", "storyline"]
        let items = try document.nodes(forXPath: "/fcpxml/* | //event/* | /fcpxml/library/*")
        guard items.contains(where: { clips.contains($0.name ?? "") }) else {
            throw ToolFailure("FCPXML has no project or browser items.")
        }
        return "clips"
    }

    private func insert(_ xml: String, internalImport: Bool = true, requireProject: Bool = false) async throws -> Value {
        let kind = try Self.kind(XMLDocument(xmlString: xml, options: [.nodeLoadExternalEntitiesNever]))
        guard !requireProject || kind == "project" else { throw ToolFailure("Expected a converted project.") }
        let request = BridgeRequest("fcpxml.import", ["xml": .string(xml), "internal": .bool(internalImport)])
        let result: Value
        if internalImport && kind == "project" {
            result = try await bridge.guardedCall(request, requiring: ["fcpxmlImportAcknowledgement"])
        } else {
            result = try await bridge.call(request)
        }
        guard result["importOK"] == true, result["importKind"] == .string(kind),
              result["status"] == "accepted" || (internalImport && result["status"] == "imported") else {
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
