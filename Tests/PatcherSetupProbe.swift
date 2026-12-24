// Compiled in a disposable directory by test_patcher_setup.py.
import Darwin
import Foundation

@main
struct PatcherSetupProbe {
    static func awaitResume() {
        FileHandle.standardOutput.write(Data("ready\n".utf8))
        guard readLine() == "resume" else { exit(2) }
    }

    // Record the actual return before Foundation or the handshake can
    // disturb errno. Let the parent inspect both files before cleanup.
    static func observedMove(_ source: URL, _ target: URL, _ flags: UInt32) -> Int32 {
        let result = PatchTransaction.move(source, target, flags)
        let saved = errno
        if source.lastPathComponent == "beat-detector" || target.lastPathComponent == "beat-detector" {
            let event: [Any] = [source.path, target.path, flags, result, result == 0 ? 0 : saved]
            let line = try! JSONSerialization.data(withJSONObject: event)
            FileHandle.standardOutput.write(line + Data([10]))
            guard readLine() == "resume" else { exit(2) }
        }
        errno = saved
        return result
    }

    static func main() async {
        let args = CommandLine.arguments
        let root = URL(fileURLWithPath: args[2])
        let name = args.last?.hasPrefix("other-") == true ? "Other.app" : "FCP.app"
        let sourceApp = root.appendingPathComponent("Original/" + name)
        let parent = root.appendingPathComponent("Applications/SpliceKit")
        let destination = parent.appendingPathComponent(name)
        let executables: PatchConsumers.Paths = {
            guard args.last?.contains("consumer") == true else { return [] }
            // The process list has kernel paths. Foundation would shorten /private/var to /var.
            guard let resolved = realpath(root.path, nil) else { return [] }
            defer { free(resolved) }
            let prefix = String(cString: resolved) + "/"
            // Use the real process list, but inspect only our disposable apps.
            return try PatchConsumers.executablePaths().filter { $0.hasPrefix(prefix) }
        }
        do {
            switch args[1] {
            case "inspect":
                print(FinalCutBundle.isFinalCut(root), FinalCutBundle.linkage(of: root))
            case "startup":
                var status = PatchStatus()
                status.copy = try ManagedCopy.selected(at: destination, source: sourceApp, edition: nil)
                func action(_ state: InstallState, running: Bool = false, enabled: Bool = true,
                            settings: Bool = false, repair: Bool = false, changed: Bool = false) -> String {
                    status.state = state
                    status.needsRepair = repair
                    status.stockChanged = changed
                    return StartupAction.decide(status, running: running, enabled: enabled, settingsRequested: settings).rawValue
                }
                print([action(.current), action(.current, running: true), action(.updateAvailable),
                       action(.fcpUpdateAvailable, changed: true), action(.updateAvailable, changed: true),
                       action(.updateAvailable, repair: true), action(.current, enabled: false),
                       action(.current, settings: true), action(.notInstalled)].joined(separator: " "))
                status.copy = nil
                print(action(.current))
            case "pending":
                print(try PatchTransaction.pending(in: parent) != nil)
            case "record":
                print(PatchRecovery.record(for: parent.appendingPathComponent(args[3])).lastPathComponent)
            case "lua-review":
                guard let copy = ManagedCopy(destination) else { throw PatchError.msg("Missing test copy") }
                let review = LuaLaunchReview.required(in: root, for: copy)
                precondition(review == nil || review?.copy == copy)
                print(review?.reason.rawValue ?? "clear")
            case "status", "recovery":
                let result = PatchStatus.inspect(source: sourceApp, app: destination,
                                                 edition: FinalCutBundle.identifier(of: sourceApp),
                                                 version: "1.2.3", build: "7")
                if args[1] == "status" {
                    print(result.state, result.canLaunch, result.stockChanged, result.needsRepair)
                } else {
                    print(result.canRestore, PatchRecovery.pending(in: parent)?.name ?? "none")
                }
            case "selection", "changed-after-confirmation", "access":
                let edition = FinalCutBundle.identifier(of: sourceApp)
                let copy = try ManagedCopy.selected(at: destination, source: sourceApp, edition: edition)
                if args[1] == "changed-after-confirmation" {
                    let prior = root.appendingPathComponent("Prior.app")
                    try FileManager.default.moveItem(at: destination, to: prior)
                    try FileManager.default.copyItem(at: prior, to: destination)
                }
                if args[1] != "selection" {
                    // Exercise the launch and removal gate without opening or trashing an app.
                    let lock = try InstallationLock(in: parent)
                    defer { withExtendedLifetime(lock) {} }
                    try lock.checkAccess(to: destination, source: sourceApp, confirmed: copy, executables: executables)
                    if args.last == "hold-access" { awaitResume() }
                }
                print(copy.edition)
            case "rollback":
                var transaction = try PatchTransaction(lock: InstallationLock(in: root))
                defer { try? transaction.cleanUp() }
                let staged = transaction.directory.appendingPathComponent("replacement")
                try Data("new".utf8).write(to: staged)
                let old = root.appendingPathComponent("old")
                try transaction.add(staged, to: old, previous: PatchContents(old))
                let second = transaction.directory.appendingPathComponent("other")
                try Data("second".utf8).write(to: second)
                try transaction.add(second, to: root.appendingPathComponent("second"), previous: nil)
                try transaction.publish(using: { source, target, flags in
                    if target.lastPathComponent == "second" {
                        errno = EIO
                        return -1
                    }
                    return PatchTransaction.move(source, target, flags)
                })
            case "install", "rebuild", "update", "restore":
                let operation: PatchOperation
                switch args[1] {
                case "install": operation = .install
                case "update": operation = .update
                case "restore": operation = .restore
                default: operation = .rebuild
                }
                let scenario = args[3]
                let payload = root.appendingPathComponent("payload")
                let library = root.appendingPathComponent("Library").path + "/"
                let edition = FinalCutBundle.identifier(of: sourceApp)
                let inspection = PatchStatus.inspect(source: sourceApp, app: destination, edition: edition,
                                                     version: "1.2.3", build: "7")
                if scenario == "hold-selection" { awaitResume() }
                let installation = PatchInstallation(
                    operation: operation, source: sourceApp,
                    home: root, resources: payload, version: "1.2.3", build: "7",
                    selectedEdition: edition ?? inspection.copy?.edition ?? inspection.recovery?.edition,
                    selectedCopy: inspection.copy, selectedRecovery: inspection.recovery,
                    selectedPending: inspection.pending,
                    run: { program, arguments in
                        if program == "/bin/bash" && scenario == "missing" { return ("no tools", 10) }
                        let staged = root.appendingPathComponent("Applications/SpliceKit").path + "/.SpliceKit-"
                        precondition(arguments.last!.hasPrefix(staged))
                        if program == payload.appendingPathComponent("tools/insert_dylib").path {
                            precondition(operation.needsHelper)
                            // Model the helper's output with an already-linked test fixture.
                            if scenario != "unchanged" {
                                do {
                                    let binary = URL(fileURLWithPath: arguments.last!)
                                    try FileManager.default.removeItem(at: binary)
                                    try FileManager.default.copyItem(at: root.appendingPathComponent("linked"), to: binary)
                                } catch { return (error.localizedDescription, 1) }
                            }
                            return ("", 0)
                        }
                        precondition(program == "/usr/bin/codesign" || program == "/usr/bin/xattr")
                        if scenario == "trust-saved-signature" && arguments.first == "--verify" &&
                            arguments.last!.contains("/Replacement-") {
                            return ("", 0) // Isolate the content check from signature validation.
                        }
                        if scenario == "invalid" && arguments.first == "--verify" {
                            return ("invalid signature", 1)
                        }
                        if program == "/usr/bin/codesign" && arguments.first != "--verify" {
                            precondition(arguments.contains("-"))
                        }
                        return runCommand(program, arguments)
                    },
                    signingIdentity: { nil }, locateTool: { _ in nil },
                    move: { source, target, flags in
                        // Bypass every simulated refusal, edit and interruption below.
                        if scenario == "hold-native-publisher" {
                            return observedMove(source, target, flags)
                        }
                        if source.deletingLastPathComponent().path == parent.path &&
                            ((scenario == "hold-marker-retirement" && source.lastPathComponent == ".SpliceKit-install-pending") ||
                             (scenario == "hold-receipt-retirement" && source.lastPathComponent.hasPrefix(".SpliceKit-recovery-"))) {
                            awaitResume()
                        }
                        if scenario == "hold-script-failure", target.path == destination.path {
                            awaitResume() // A user can now edit a successfully published script.
                            errno = EIO
                            return -1
                        }
                        if (scenario.hasSuffix("-reversing-consumer") || scenario == "hold-fallback-reverse-gap-consumer")
                            && target.path == destination.path {
                            errno = EIO
                            return -1
                        }
                        if scenario == "late-lua-edit" && target.lastPathComponent == "added.lua" {
                            precondition(flags == UInt32(RENAME_EXCL))
                            try! Data("my script".utf8).write(to: target, options: .withoutOverwriting)
                        }
                        if scenario.hasPrefix("split-") && source.path.hasPrefix(library) != target.path.hasPrefix(library) {
                            errno = EXDEV
                            return -1
                        }
                        if scenario.hasSuffix("stop-at-app") && target.lastPathComponent == "FCP.app" {
                            errno = EIO
                            return -1
                        }
                        // Fail the second tool and optionally the reverse move of the first.
                        let inStaging = target.path.contains("/.SpliceKit-")
                        let rollback = inStaging && flags == UInt32(RENAME_SWAP)
                        if scenario.contains("fallback-") && flags == UInt32(RENAME_SWAP) {
                            errno = ENOTSUP
                            return -1
                        }
                        if scenario == "fallback-retry-failure" && source.lastPathComponent.hasPrefix("Replacement-") &&
                            target.path == destination.path {
                            errno = EIO
                            return -1
                        }
                        let mixer = parent.appendingPathComponent("tools/SpliceKitMixer").path
                        let atSwap = scenario == "hold-swap-change" && flags == UInt32(RENAME_SWAP) && target.path == mixer
                        let atFallback = scenario == "hold-fallback-change" && flags == UInt32(RENAME_EXCL) && source.path == mixer
                        if atSwap || atFallback { awaitResume() }
                        if (scenario == "fallback-failed-rollback" || scenario == "interrupt-fallback-rollback")
                            && !inStaging && target.lastPathComponent == "FCP.app" {
                            if scenario == "interrupt-fallback-rollback" && source.lastPathComponent == "FCP.app" {
                                _exit(86) // Compensation is about to put the old copy back.
                            }
                            errno = EIO
                            return -1
                        }
                        if scenario == "fallback-failure" && !inStaging &&
                            target.lastPathComponent == "silence-detector" && source.lastPathComponent != "silence-detector" {
                            errno = EIO
                            return -1
                        }
                        if scenario == "hold-rollback" && rollback { awaitResume() }
                        if (scenario == "rollback" || scenario == "failed-rollback" || scenario == "hold-rollback") &&
                            (target.lastPathComponent == "structure-analyzer" || (rollback && scenario == "failed-rollback")) {
                            errno = EIO
                            return -1
                        }
                        let status = PatchTransaction.move(source, target, flags)
                        if status == 0 && (scenario == "hold-retire" || scenario.hasSuffix("-retire-consumer"))
                            && target.path == destination.path {
                            awaitResume() // Last move succeeded. Cleanup still owns the old items.
                        }
                        if status == 0 && scenario == "hold-consumer" && target.lastPathComponent == "last.lua" {
                            awaitResume()
                        }
                        if status == 0 && (scenario == "hold-fallback-consumer" || scenario == "hold-fallback-embedded-consumer")
                            && source.path == destination.path {
                            awaitResume() // The former app is in staging. The final exclusive move is next.
                        }
                        if status == 0 && scenario.hasSuffix("-first-consumer") && !inStaging
                            && target.lastPathComponent == "silence-detector" { awaitResume() }
                        if status == 0 && scenario == "hold-fallback-tool-gap-consumer" && inStaging
                            && source.path == parent.appendingPathComponent("tools/silence-detector").path { awaitResume() }
                        if status == 0 && scenario.hasSuffix("-reversing-consumer") && inStaging
                            && source.lastPathComponent == "last.lua" { awaitResume() }
                        if status == 0 && scenario == "hold-fallback-reverse-gap-consumer" && inStaging
                            && source.path == parent.appendingPathComponent("tools/whisper-transcriber").path
                            && target.lastPathComponent != source.lastPathComponent { awaitResume() }
                        if status == 0 && scenario == "interrupt-fallback-incoming" &&
                            inStaging && target.lastPathComponent.hasPrefix("Replacement-") {
                            _exit(86) // The original enhanced copy is still live.
                        }
                        if status == 0 && scenario == "changed-before-app" && !inStaging &&
                            target.lastPathComponent == "silence-detector" {
                            let prior = root.appendingPathComponent("Prior.app")
                            if !FileManager.default.fileExists(atPath: prior.path) {
                                try! FileManager.default.moveItem(at: destination, to: prior)
                                try! FileManager.default.copyItem(at: prior, to: destination)
                            }
                        }
                        if inStaging && status == 0 && scenario == "interrupt-fallback-" + target.lastPathComponent {
                            _exit(86) // Old item is in staging and the new item is still pending.
                        }
                        if !inStaging && status == 0 && scenario == "interrupt-" + target.lastPathComponent {
                            _exit(86) // Simulate process death without running any cleanup.
                        }
                        return status
                    },
                    volume: { folder in
                        if scenario.hasPrefix("split-") { return folder.path.hasPrefix(library) ? 2 : 1 }
                        return try PatchTransaction.device(folder)
                    }, executables: executables)
                try await installation.install(step: { step in
                    if (scenario == "hold-staging" && step == .copyApp) ||
                       ((scenario == "hold-publish" || scenario == "hold-fallback-publish") && step == .publish) ||
                       (scenario == "hold-cleanup" && step == .done) { awaitResume() }
                    if scenario == "cancel", step == .verifyApp {
                        withUnsafeCurrentTask { $0?.cancel() }
                    }
                }, log: { if !scenario.hasPrefix("hold-") { print($0) } }, checkRunning: {
                    if scenario == "running" || FileManager.default.fileExists(atPath: root.appendingPathComponent("running").path) {
                        throw PatchError.msg("copy is running")
                    }
                })
            case "request":
                let result = DeveloperToolsIssue.requestInstaller { program, arguments in
                    precondition(program == "/usr/bin/xcode-select" && arguments == ["--install"])
                    return ("fixture result", Int32(args[3])!)
                }
                precondition(!result.canRequestInstaller)
                print(result.localizedDescription)
            case "helper":
                let helper = SetupHelper(resources: root, run: { program, arguments in
                    // No real network, compiler or system installer in this probe.
                    if program == "/bin/bash" && arguments.last == "patcher" {
                        let detail = args.count > 4 ? args[4] : "fixture probe"
                        return (detail, args[3] == "checksum" ? 0 : Int32(args[3])!)
                    }
                    precondition(program == "/usr/bin/curl")
                    if args[3] == "checksum" {
                        try! Data("unexpected download".utf8).write(to: root.appendingPathComponent("main.c"))
                        return ("", 0)
                    }
                    precondition(args[3] == "0")
                    return ("fixture download failed", 1)
                })
                print(try helper.prepare(in: root).path)
            default:
                fatalError("unknown action")
            }
        } catch {
            if let issue = error as? DeveloperToolsIssue, issue.canRequestInstaller { print("Open Installer") }
            print(error.localizedDescription)
            exit(1)
        }
    }
}
