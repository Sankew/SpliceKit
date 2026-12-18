import Foundation
import CoreFoundation
import Security

typealias CommandResult = (output: String, status: Int32)
typealias CommandRunner = @Sendable (String, [String]) -> CommandResult

/// Drain output while the child runs. Waiting first deadlocks on a full pipe.
func runCommand(_ path: String, _ arguments: [String]) -> CommandResult {
    let process = Process()
    let pipe = Pipe()
    process.standardInput = FileHandle.nullDevice
    process.standardOutput = pipe
    process.standardError = pipe
    process.executableURL = URL(fileURLWithPath: path)
    process.arguments = arguments
    do {
        try process.run()
    } catch {
        return (error.localizedDescription, 127)
    }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    return (String(decoding: data, as: UTF8.self), process.terminationStatus)
}

func shellResult(_ command: String) -> CommandResult {
    runCommand("/bin/zsh", ["-c", command])
}

/// Run a shell command synchronously, returning output.
@discardableResult
func shell(_ command: String) -> String {
    shellResult(command).output
}

/// Single-quote a string for safe shell interpolation.
func shellQuote(_ value: String) -> String {
    "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
}

struct PatcherEntitlements {
    let values: [String: Any]
    static let requiredKeys = [
        "com.apple.security.cs.disable-library-validation",
        "com.apple.security.personal-information.photos-library"
    ]

    static func read(from url: URL) -> Self? {
        var code: SecStaticCode?
        var information: CFDictionary?
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code,
              SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &information) == errSecSuccess,
              let fields = information as? [String: Any],
              let values = fields[kSecCodeInfoEntitlementsDict as String] as? [String: Any] else { return nil }
        return Self(values: values)
    }

    func isEnabled(_ key: String) -> Bool {
        guard let value = values[key] as? NSNumber, CFGetTypeID(value) == CFBooleanGetTypeID() else { return false }
        return value.boolValue
    }

    var missingRequiredKey: String? {
        Self.requiredKeys.first { !isEnabled($0) }
    }

    var diagnosticLines: [String] {
        let keys = ["com.apple.security.app-sandbox", "com.apple.security.cs.allow-dyld-environment-variables",
                    "com.apple.security.get-task-allow"] + Self.requiredKeys
        return keys.map { key in
            let present = Self.requiredKeys.contains(key) ? isEnabled(key) : values[key] != nil
            let label = key.components(separatedBy: ".").last ?? key
            return "Entitlement \(label): \(present ? "present" : "MISSING")"
        }
    }
}

/// Create a project-local MCP configuration without replacing another client's settings.
func writeMCPConfiguration(in directory: URL, server: URL) throws {
    let configuration = ["mcpServers": ["splicekit": ["command": server.path]]]
    var data = try JSONSerialization.data(withJSONObject: configuration, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
    data.append(0x0A)
    try data.write(to: directory.appendingPathComponent(".mcp.json"), options: .withoutOverwriting)
}

private func normalizeExecutablePath(_ path: String) -> String {
    let expanded = (path as NSString).expandingTildeInPath
    return (expanded as NSString).standardizingPath
}

private func firstExecutablePath(in output: String) -> String? {
    let fm = FileManager.default
    for rawLine in output.split(whereSeparator: \.isNewline) {
        let candidate = normalizeExecutablePath(String(rawLine).trimmingCharacters(in: .whitespacesAndNewlines))
        if !candidate.isEmpty && fm.isExecutableFile(atPath: candidate) {
            return candidate
        }
    }
    return nil
}

func resolveExecutable(named executableName: String) -> String? {
    let trimmedName = executableName.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmedName.isEmpty else { return nil }

    let fm = FileManager.default
    let home = NSHomeDirectory()
    let overrideEnvName = "SPLICEKIT_" + trimmedName
        .uppercased()
        .replacingOccurrences(of: "-", with: "_") + "_PATH"

    var seen = Set<String>()
    var candidates: [String] = []
    func addCandidate(_ path: String?) {
        guard let path else { return }
        let normalized = normalizeExecutablePath(path)
        guard !normalized.isEmpty else { return }
        if seen.insert(normalized).inserted {
            candidates.append(normalized)
        }
    }

    addCandidate(ProcessInfo.processInfo.environment[overrideEnvName])
    if let pathEnv = ProcessInfo.processInfo.environment["PATH"] {
        for directory in pathEnv.split(separator: ":") where !directory.isEmpty {
            addCandidate(String(directory) + "/\(trimmedName)")
        }
    }

    [
        home + "/Applications/SpliceKit/tools/\(trimmedName)",
        home + "/.local/bin/\(trimmedName)",
        home + "/.pyenv/shims/\(trimmedName)",
        home + "/.asdf/shims/\(trimmedName)",
        home + "/.nix-profile/bin/\(trimmedName)",
        "/nix/var/nix/profiles/default/bin/\(trimmedName)",
        "/opt/homebrew/bin/\(trimmedName)",
        "/usr/local/bin/\(trimmedName)",
        "/opt/local/bin/\(trimmedName)",
        "/usr/bin/\(trimmedName)"
    ].forEach(addCandidate)

    for candidate in candidates where fm.isExecutableFile(atPath: candidate) {
        return candidate
    }

    let shellCommand = "command -v \(shellQuote(trimmedName)) 2>/dev/null || which \(shellQuote(trimmedName)) 2>/dev/null"
    var shells: [String] = []
    func addShell(_ path: String?) {
        guard let path else { return }
        let normalized = normalizeExecutablePath(path)
        guard !normalized.isEmpty, !shells.contains(normalized), fm.isExecutableFile(atPath: normalized) else {
            return
        }
        shells.append(normalized)
    }

    addShell(ProcessInfo.processInfo.environment["SHELL"])
    addShell("/bin/zsh")
    addShell("/bin/bash")
    addShell("/bin/sh")

    for shellPath in shells {
        let result = runCommand(shellPath, ["-lc", shellCommand])
        guard result.status == 0,
              let resolved = firstExecutablePath(in: result.output) else {
            continue
        }
        return resolved
    }

    return nil
}

/// Find the best available codesigning identity on this machine.
/// Prefers Apple Development, then Developer ID Application, then any available.
func preferredSigningIdentity() -> String? {
    let output = runCommand("/usr/bin/security", ["find-identity", "-v", "-p", "codesigning"]).output
    let identities = output
        .split(separator: "\n")
        .compactMap { line -> (hash: String, label: String)? in
            let parts = line.split(omittingEmptySubsequences: true, whereSeparator: \.isWhitespace)
            guard parts.count >= 3,
                  let firstQuote = line.firstIndex(of: "\""),
                  let lastQuote = line.lastIndex(of: "\""),
                  firstQuote != lastQuote else {
                return nil
            }
            return (
                hash: String(parts[1]),
                label: String(line[line.index(after: firstQuote)..<lastQuote])
            )
        }

    if let identity = identities.first(where: { $0.label.hasPrefix("Apple Development:") }) {
        return identity.hash
    }
    if let identity = identities.first(where: { $0.label.hasPrefix("Developer ID Application:") }) {
        return identity.hash
    }
    return identities.first?.hash
}

/// Read a value from an Info.plist inside an app or framework bundle.
/// Searches common plist locations (Contents/Info.plist, Versions/A/Resources/Info.plist, etc.)
func readBundleValue(_ key: String, bundlePath: String) -> String {
    let fm = FileManager.default
    let plistCandidates = [
        bundlePath + "/Contents/Info.plist",
        bundlePath + "/Versions/A/Resources/Info.plist",
        bundlePath + "/Resources/Info.plist"
    ]

    for plistPath in plistCandidates where fm.fileExists(atPath: plistPath) {
        guard let data = fm.contents(atPath: plistPath),
              let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let value = info[key] as? String, !value.isEmpty else { continue }
        return value
    }

    return ""
}

/// Read a bundle version from either CFBundleShortVersionString or CFBundleVersion.
func readBundleVersion(_ bundlePath: String) -> String {
    for key in ["CFBundleShortVersionString", "CFBundleVersion"] {
        let value = readBundleValue(key, bundlePath: bundlePath)
        if !value.isEmpty {
            return value
        }
    }
    return ""
}

/// Read the CFBundleIdentifier from a bundle.
func readBundleIdentifier(_ bundlePath: String) -> String {
    readBundleValue("CFBundleIdentifier", bundlePath: bundlePath)
}
