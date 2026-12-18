// Compiled in a disposable directory by test_patcher_setup.py.
import Foundation

@main
struct PatcherSetupProbe {
    static func main() async {
        let args = CommandLine.arguments
        let root = URL(fileURLWithPath: args[2])
        do {
            switch args[1] {
            case "inspect":
                print(FinalCutBundle.isFinalCut(root), FinalCutBundle.linkage(of: root))
            case "request":
                let result = DeveloperToolsIssue.requestInstaller { program, arguments in
                    precondition(program == "/usr/bin/xcode-select" && arguments == ["--install"])
                    return ("fixture result", Int32(args[3])!)
                }
                print(result.localizedDescription)
            case "helper":
                let helper = SetupHelper(resources: root, run: { program, arguments in
                    // No real network, compiler or system installer in this probe.
                    if program == "/bin/bash" && arguments.last == "patcher" {
                        return ("fixture probe", Int32(args[3])!)
                    }
                    precondition(program == "/usr/bin/curl" && args[3] == "0")
                    return ("fixture download failed", 1)
                })
                print(try helper.prepare(in: root).path)
            default:
                fatalError("unknown action")
            }
        } catch {
            print(error.localizedDescription)
            exit(1)
        }
    }
}
