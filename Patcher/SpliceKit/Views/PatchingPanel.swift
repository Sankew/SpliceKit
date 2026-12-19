import SwiftUI

struct PatchingPanel: View {
    @ObservedObject var model: PatcherModel

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(model.operation == .restore ? "Restoring SpliceKit" : (model.isUpdateMode ? "Updating SpliceKit" : "Setting Up"))
                .font(.title.bold())

            if let issue = model.toolsIssue {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        Label("Command Line Tools", systemImage: "hammer")
                            .font(.headline)
                        Text(issue.localizedDescription)
                        if case .missing = issue {
                            Text("Choose Open Installer, then click Install in Apple’s window. Review the license and click Done when installation finishes. Click Retry here to check again.")
                        }
                        if case .repair = issue {
                            Text("After repairing the selection or SDK, click Retry.")
                        } else {
                            Text("If no window appears, open Terminal and run this command, or follow Apple’s instructions.")
                                .foregroundStyle(.secondary)
                            Text("/usr/bin/xcode-select --install")
                                .font(.body.monospaced())
                        }
                        Link("Apple’s installation instructions", destination: URL(string: "https://developer.apple.com/documentation/xcode/installing-the-command-line-tools")!)
                    }
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            } else if let err = model.errorMessage {
                ScrollView {
                    Label(err, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            } else {
                Text(model.isUpdateMode ? "Updating SpliceKit framework and tools." : "SpliceKit is enhancing Final Cut Pro. This may take several minutes.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                VStack(alignment: .leading, spacing: 8) {
                    ForEach(PatchStep.allCases, id: \.self) { step in
                        if step != .done {
                            HStack(spacing: 10) {
                                stepIcon(for: step)
                                    .frame(width: 20, height: 20)
                                Text(step.rawValue)
                                    .font(.callout)
                                    .foregroundStyle(model.currentStep == step ? .primary : .secondary)
                            }
                        }
                    }
                }
                Spacer()
            }

            HStack {
                if model.errorMessage != nil || model.toolsIssue != nil {
                    Button("Back", action: model.goBack)
                    Spacer()
                    if case .missing = model.toolsIssue {
                        Button("Open Installer…", action: model.requestDeveloperTools)
                    }
                    Button("Retry") { model.start(model.operation) }
                        .buttonStyle(.borderedProminent)
                } else {
                    Spacer()
                    Button(model.isCancelling ? "Cancelling…" : "Cancel", action: model.cancel)
                        .disabled(model.isCancelling || model.currentStep == .publish || model.currentStep == .done)
                }
            }
            .disabled(model.isRequestingTools)
        }
        .padding(24)
    }

    @ViewBuilder
    private func stepIcon(for step: PatchStep) -> some View {
        if model.completedSteps.contains(step) {
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(.green)
        } else if model.currentStep == step {
            ProgressView()
                .controlSize(.small)
        } else {
            Image(systemName: "circle")
                .foregroundStyle(.quaternary)
        }
    }
}
