import AppKit
import SwiftUI

// Onboarding is a plain NSWindow hosting a SwiftUI view so we can open it
// without a Scene, from an LSUIElement app that otherwise has no windows.

@MainActor
enum OnboardingWindow {
    static func make(
        agent: MalibuAgent,
        replacementConfirmed: Bool = false,
        repairExistingInstall: Bool = false,
        onDone: @escaping () -> Void
    ) -> NSWindow {
        let root = OnboardingRootView(
            agent: agent,
            replacementConfirmed: replacementConfirmed,
            repairExistingInstall: repairExistingInstall,
            onDone: onDone
        )
        let hosting = NSHostingController(rootView: root)
        let window = NSWindow(contentViewController: hosting)
        window.styleMask = [.titled, .closable]
        window.title = "Set up Malibu"
        window.setContentSize(NSSize(width: 520, height: 680))
        window.center()
        window.isReleasedWhenClosed = false
        return window
    }
}

enum OnboardingCopy {
    static let intro = "Launch Provider installs and configures provider software on this Mac."
    static let introDetail = "Malibu monitors the background provider and shows earnings here while setup continues."
    static let idleDetail = "Installs provider software, picks a model, and registers this Mac for customer work."
    static let repairDetail = "Repairs the background service while preserving your provider identity and downloaded model files."
    static let installingFallback = "Installing provider software. First model download and local checks can take 10-30 minutes. This screen updates as each stage starts."
    static let importingProviderAccess = "Confirming saved provider access before Malibu attaches."
    static let liveDetailPrefix = "Using"
    static let referralCaption = "Paste the code or malibu.tech/j#... link from the person who invited you. Malibu sends it once during setup and does not store the invite."
    static let referralChecking = "Checking provider software..."
    static let referralUnavailable = "Invite entry is unavailable with the currently installed provider software. Update Malibu and provider software, then check again."

    static func advancedFailureDiagnostics(
        message: String,
        installLogLines: [String],
        providerLogLines: [String]
    ) -> [String] {
        var details = [LogTailBuffer.redacted(message)]
        details.append(contentsOf: installLogLines.map(LogTailBuffer.redacted))
        details.append(contentsOf: providerLogLines.map(LogTailBuffer.redacted))
        return details.filter { !$0.isEmpty }
    }
}

private struct OnboardingRootView: View {
    @ObservedObject var agent: MalibuAgent
    let repairExistingInstall: Bool
    let onDone: () -> Void
    @StateObject private var controller: LaunchProviderController
    @State private var selectedLocalModelID: String = LocalStarterModel.recommended().id
    @State private var showEarnInviteSetup = false

    init(
        agent: MalibuAgent,
        replacementConfirmed: Bool,
        repairExistingInstall: Bool,
        onDone: @escaping () -> Void
    ) {
        self.agent = agent
        self.repairExistingInstall = repairExistingInstall
        self.onDone = onDone
        _controller = StateObject(
            wrappedValue: LaunchProviderController(
                agent: agent,
                replacementConfirmed: replacementConfirmed,
                repairExistingInstall: repairExistingInstall
            )
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack(spacing: 14) {
                MalibuBrandTile()
                    .frame(width: 44, height: 44)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Malibu")
                        .font(.system(size: 13, weight: .medium))
                        .tracking(0.5)
                        .foregroundStyle(.secondary)
                    Text("Private local Chat on your Mac. Earn by sharing spare capacity.")
                        .font(.system(size: 28, weight: .semibold))
                }
            }
            Text(OnboardingCopy.intro)
            Text(OnboardingCopy.introDetail)
                .foregroundStyle(.secondary)

            Divider()

            content
            Spacer(minLength: 0)
        }
        .padding(28)
        .frame(minWidth: 460, minHeight: 560)
        .task {
            if !repairExistingInstall {
                await controller.refreshReferralInputAvailability()
            }
            await controller.refreshFromExistingInstall()
        }
    }

    @ViewBuilder
    private var content: some View {
        switch controller.stage {
        case .idle:
            if !repairExistingInstall {
                VStack(alignment: .leading, spacing: 14) {
                    stageRow(
                        title: "Run uncensored AI on this Mac",
                        detail: "No invite or account needed. Runs locally on Apple Silicon with a private OpenAI & Anthropic-compatible API."
                    ) {
                        VStack(alignment: .leading, spacing: 10) {
                            let ramGB = LocalStarterModel.currentMacRAMGB()
                            VStack(alignment: .leading, spacing: 6) {
                                ForEach(LocalStarterModel.catalog) { model in
                                    let fit = model.fit(forRAMGB: ramGB)
                                    let isSelected = selectedLocalModelID == model.id
                                    Button {
                                        selectedLocalModelID = model.id
                                    } label: {
                                        HStack(alignment: .top, spacing: 10) {
                                            Image(systemName: isSelected ? "largecircle.fill.circle" : "circle")
                                                .foregroundStyle(isSelected ? MalibuBrand.coral : .secondary)
                                                .padding(.top, 2)
                                            VStack(alignment: .leading, spacing: 3) {
                                                HStack(spacing: 6) {
                                                    Text(model.displayName)
                                                        .font(.callout.weight(.semibold))
                                                        .foregroundStyle(.primary)
                                                    if model.uncensored {
                                                        Text("Uncensored")
                                                            .font(.caption2.weight(.semibold))
                                                            .padding(.horizontal, 6)
                                                            .padding(.vertical, 2)
                                                            .background(MalibuBrand.coral.opacity(0.14), in: Capsule())
                                                            .foregroundStyle(MalibuBrand.coral)
                                                    }
                                                    Spacer()
                                                    Text(fit.label)
                                                        .font(.caption2)
                                                        .foregroundStyle(fit == .fits ? .green : (fit == .tight ? .orange : .secondary))
                                                }
                                                Text(model.summary)
                                                    .font(.caption)
                                                    .foregroundStyle(.secondary)
                                                    .fixedSize(horizontal: false, vertical: true)
                                            }
                                        }
                                        .padding(10)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .background(
                                            isSelected ? MalibuBrand.coral.opacity(0.07) : Color(nsColor: .controlBackgroundColor),
                                            in: RoundedRectangle(cornerRadius: 8)
                                        )
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 8)
                                                .stroke(isSelected ? MalibuBrand.coral.opacity(0.6) : Color.primary.opacity(0.08), lineWidth: 1)
                                        )
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                            Button("Start Local AI") {
                                Task { await controller.launchLocalOnly(model: selectedLocalModelID) }
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(MalibuBrand.coral)
                            .keyboardShortcut(.defaultAction)
                        }
                    }

                    DisclosureGroup("Have an invite? Earn by sharing spare capacity", isExpanded: $showEarnInviteSetup) {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(OnboardingCopy.idleDetail)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            referralAvailability
                            launchButton(title: "Launch Provider")
                            Text("No wallet needed to start — add one anytime after.")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        }
                        .padding(.top, 8)
                    }
                    .font(.callout)
                }
            } else {
                stageRow(
                    title: "Repair ready",
                    detail: OnboardingCopy.repairDetail
                ) {
                    launchButton(title: "Repair Provider")
                }
            }
        case .runningCLIInstall:
            stageRow(
                title: "Installing provider",
                detail: controller.installProgress?.detail
                    ?? OnboardingCopy.installingFallback
            ) {
                VStack(alignment: .leading, spacing: 10) {
                    installProgressMeter
                    advancedLogDisclosure(lines: controller.installLogLines)
                }
            }
        case .startingAgent:
            stageRow(
                title: "Starting",
                detail: AgentSnapshotPresenter.publicErrorDetail(
                    agent.providerStartFailure ?? agent.snapshot.lastError
                )
                    ?? "Waiting for the background provider to become healthy."
            ) {
                VStack(alignment: .leading, spacing: 8) {
                    ProgressView().controlSize(.small)
                    advancedLogDisclosure(lines: agent.logLines)
                }
            }
        case .importingProviderCredential:
            stageRow(
                title: "Confirming provider access",
                detail: OnboardingCopy.importingProviderAccess
            ) {
                ProgressView().controlSize(.small)
            }
        case let .live(model, _):
            VStack(alignment: .leading, spacing: 16) {
                stageRow(title: "Provider live", detail: "\(OnboardingCopy.liveDetailPrefix) \(model).") {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                }
                HStack(spacing: 12) {
                    metric(title: "USDC", value: "$—")
                    metric(title: "MALIBU", value: "Locked", footnote: "Unlocks at Trusted")
                    Button("Add wallet") { }
                        .buttonStyle(.bordered)
                        .disabled(true)
                }
                Button("Open Malibu") { onDone() }
                    .buttonStyle(.borderedProminent)
                    .tint(MalibuBrand.coral)
            }
        case let .failed(stage, retryable, message):
            stageRow(
                title: retryable ? "Needs retry" : "Setup failed",
                detail: AgentSnapshotPresenter.publicErrorDetail(message)
                    ?? "Details are available in Diagnostics."
            ) {
                VStack(alignment: .leading, spacing: 8) {
                    if stage == "referral", !repairExistingInstall {
                        referralAvailability
                    }
                    if retryable {
                        launchButton(title: "Retry")
                    }
                    advancedFailureDisclosure(message: message)
                }
            }
        }
    }

    @ViewBuilder
    private var installProgressMeter: some View {
        let progress = controller.installProgress ?? .starting
        VStack(alignment: .leading, spacing: 8) {
            ProgressView(value: progress.overallFraction)
                .progressViewStyle(.linear)
            HStack {
                if let started = controller.installStartedAt {
                    Text("Elapsed \(formattedElapsed(since: started))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                Spacer()
                if let percent = progress.percentLabel {
                    Text(percent)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
            VStack(alignment: .leading, spacing: 4) {
                ForEach(CLIInstallRunner.InstallProgress.Stage.allCases.filter { $0 != .starting }, id: \.rawValue) { stage in
                    HStack(spacing: 8) {
                        Image(systemName: stageIcon(for: stage, current: progress.stage))
                            .foregroundStyle(stageColor(for: stage, current: progress.stage))
                            .font(.caption)
                            .frame(width: 12)
                        Text(stage.title)
                            .font(.caption)
                            .foregroundStyle(stage <= progress.stage ? Color.primary : Color.secondary)
                        if stage == progress.stage, let percent = progress.percentLabel {
                            Text(percent)
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
    }

    private func stageIcon(for stage: CLIInstallRunner.InstallProgress.Stage, current: CLIInstallRunner.InstallProgress.Stage) -> String {
        if stage < current { return "checkmark.circle.fill" }
        if stage == current { return "circle.inset.filled" }
        return "circle"
    }

    private func stageColor(for stage: CLIInstallRunner.InstallProgress.Stage, current: CLIInstallRunner.InstallProgress.Stage) -> Color {
        if stage < current { return .green }
        if stage == current { return MalibuBrand.coral }
        return .secondary
    }

    @ViewBuilder
    private func advancedLogDisclosure(lines: [String]) -> some View {
        if !lines.isEmpty {
            DisclosureGroup("Diagnostics") {
                ScrollView {
                    Text(lines.suffix(20).map(LogTailBuffer.redacted).joined(separator: "\n"))
                        .font(.system(.caption, design: .monospaced))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                }
                .frame(maxHeight: 160)
            }
        }
    }

    @ViewBuilder
    private func advancedFailureDisclosure(message: String) -> some View {
        let visibleDetails = OnboardingCopy.advancedFailureDiagnostics(
            message: message,
            installLogLines: controller.installLogLines,
            providerLogLines: agent.logLines
        )
        if !visibleDetails.isEmpty {
            DisclosureGroup("Diagnostics") {
                ScrollView {
                    Text(visibleDetails.suffix(20).joined(separator: "\n"))
                        .font(.system(.caption, design: .monospaced))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                }
                .frame(maxHeight: 160)
            }
        }
    }

    @ViewBuilder
    private func stageRow<Content: View>(title: String, detail: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Text(title).font(.headline)
            }
            Text(detail).font(.callout).foregroundStyle(.secondary)
            content()
        }
    }

    private func metric(title: String, value: String, footnote: String? = nil) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.system(size: 20, weight: .semibold, design: .rounded))
            if let footnote {
                Text(footnote).font(.caption2).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.gray.opacity(0.08)))
    }

    private func launchButton(title: String) -> some View {
        Button {
            Task {
                if case .failed = controller.stage {
                    await controller.retry()
                } else {
                    await controller.launch()
                }
            }
        } label: {
            Text(title)
        }
        .buttonStyle(.borderedProminent)
        .tint(MalibuBrand.coral)
    }

    private var referralField: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text("Invite code (required for private pre-beta)")
                .font(.callout.weight(.medium))
            TextField("MAL1-S-… or invite link", text: $controller.referralInput)
                .textFieldStyle(.roundedBorder)
                .textContentType(.oneTimeCode)
                .disableAutocorrection(true)
            Text(OnboardingCopy.referralCaption)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private var referralAvailability: some View {
        if !controller.referralAvailabilityChecked {
            Text(OnboardingCopy.referralChecking)
                .font(.caption)
                .foregroundStyle(.secondary)
        } else if controller.referralInputAvailable {
            referralField
        } else {
            VStack(alignment: .leading, spacing: 5) {
                Text(OnboardingCopy.referralUnavailable)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Button("Check again") {
                    Task { await controller.refreshReferralInputAvailability() }
                }
                .buttonStyle(.link)
            }
        }
    }

    private func formattedElapsed(since start: Date) -> String {
        let seconds = max(0, Int(Date().timeIntervalSince(start)))
        let minutes = seconds / 60
        let remainder = seconds % 60
        if minutes >= 60 {
            let hours = minutes / 60
            let mins = minutes % 60
            return String(format: "%d:%02d:%02d", hours, mins, remainder)
        }
        return String(format: "%d:%02d", minutes, remainder)
    }
}
