// Start page, shown until NotProton is installed or the user skips it

import SwiftUI

struct SetupView: View {

    @Environment(SystemStatus.self) private var status
    @Binding var pane: Pane
    @State private var showsInstall = false

    var body: some View {
        Group {
            if showsInstall {
                InstallView(pane: $pane, isShown: $showsInstall)
            } else {
                checklist
            }
        }
        .modifier(UnlicensedInstallDialog(status: status))
        // Installing is the only run this page can start
        .onChange(of: status.activity != nil) { _, running in if running { showsInstall = true } }
        .task { await status.checkSetup() }
        // Steam, CrossOver and System Settings are all left and come back from
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            if !showsInstall { Task { await status.checkSetup() } }
        }
    }

    private var checklist: some View {
        VStack(spacing: 0) {
            header
            if let snapshot = status.snapshot {
                Form {
                    Section { steamRow(snapshot) }
                    Section { crossOverRow(snapshot) }
                    Section { accessRow(snapshot) }
                }
                .formStyle(.grouped)
                .scrollContentBackground(.hidden)
            } else {
                ProgressView("Checking")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            if let failure = status.failure {
                StatusRow(title: String(localized: "Failed"), value: failure, tone: .bad)
                    .padding(10)
            }
            Divider()
            footer
        }
    }

    private var header: some View {
        SetupHeader(
            title: String(localized: "Welcome to NotProton"),
            detail: String(localized: "Play Windows games from your Steam library. NotProton needs these three things first.")
        )
    }

    private var footer: some View {
        HStack(spacing: 12) {
            Button("Set Up Later") {
                status.skipSetup()
                pane = .status
            }
            Spacer()
            Button("Install") { Task { await status.requestInstall() } }
            .buttonStyle(.borderedProminent)
            .keyboardShortcut(.defaultAction)
            .disabled(!status.isReadyToInstall)
        }
        .padding(16)
    }

    private func steamRow(_ snapshot: StatusSnapshot) -> some View {
        let choose = StatusAction(label: String(localized: "Choose\u{2026}"), isEnabled: status.isIdle) {
            Task {
                await status.chooseSteam()
                await status.checkSetup()
            }
        }
        let path = SupportPaths.Steam.app.path(percentEncoded: false)
        return switch snapshot.steam {
        case .steamMissing:
            StatusRow(
                title: "Steam", value: String(localized: "Steam not found."), tone: .bad,
                detail: String(localized: "Choose your copy of Steam, or download it and come back here."),
                secondaryAction: link(String(localized: "Get Steam"), "https://store.steampowered.com/about/"),
                action: choose
            )
        case .foreign:
            StatusRow(
                title: "Steam", value: String(localized: "Another dylib is present."), tone: .warning,
                detail: String(localized: "Repair your Steam install before installing NotProton."),
                secondaryAction: choose,
                action: StatusAction(label: String(localized: "Repair"), isEnabled: status.isIdle) {
                    pane = .status
                    status.pendingConfirmation = .replaceSteam
                }
            )
        case .notInstalled, .installed, .outdated:
            StatusRow(
                title: "Steam", value: path, tone: snapshot.steamCannotUpdate ? .warning : .ok,
                detail: snapshot.steamCannotUpdate ? SteamBundle.cannotUpdateHint : nil,
                action: choose
            )
        }
    }

    private func crossOverRow(_ snapshot: StatusSnapshot) -> some View {
        let choose = StatusAction(label: String(localized: "Choose\u{2026}"), isEnabled: status.isIdle) {
            Task { await status.addCrossOver() }
        }
        let get = link(String(localized: "Get CrossOver"), "https://www.codeweavers.com/crossover/download")

        if let install = status.usableCrossOver {
            let path = install.bundle.path
            guard snapshot.crossOverLicense[install.id]?.licensed == false else {
                return StatusRow(title: "CrossOver", value: path, tone: .ok, action: choose)
            }
            return StatusRow(
                title: "CrossOver", value: CrossOverLicense.notActivatedTitle, tone: .warning,
                detail: "\(String(localized: "Open CrossOver to activate it.")) \(CrossOverLicense.trialUnsupported)",
                secondaryAction: choose,
                action: StatusAction(label: String(localized: "Open CrossOver")) {
                    NSWorkspace.shared.open(install.bundle)
                }
            )
        }
        for install in snapshot.crossOver {
            guard case .unsupportedBuild(let version) = install.support else { continue }
            return StatusRow(
                title: "CrossOver",
                value: String(localized: "Version \(version) not supported (supported: \(SupportedRunners.versionList))"),
                tone: .bad, detail: install.bundle.path,
                secondaryAction: get, action: choose
            )
        }
        return StatusRow(
            title: "CrossOver", value: String(localized: "Not found. Supported: \(SupportedRunners.versionList)."),
            tone: .bad, detail: String(localized: "Choose your copy of CrossOver, or download it and come back here."),
            secondaryAction: get, action: choose
        )
    }

    private func accessRow(_ snapshot: StatusSnapshot) -> some View {
        let title = String(localized: "App Management permission")
        switch status.steamAccess {
        case .allowed:
            return StatusRow(title: title, value: String(localized: "NotProton can change Steam."), tone: .ok)
        case .unknown:
            return StatusRow(
                title: title,
                value: String(localized: "NotProton adds its files to Steam, and macOS only allows that with this permission."),
                tone: .neutral,
                action: StatusAction(
                    label: String(localized: "Allow\u{2026}"),
                    isEnabled: status.isIdle && snapshot.steam != .steamMissing
                ) { Task { await status.requestSteamAccess() } }
            )
        case .refused(let remedy):
            return StatusRow(
                title: title, value: remedy.advice, tone: .warning,
                detail: remedy == .appManagement
                    ? String(localized: "Turn on NotProton under Privacy & Security, App Management, then come back here.") : nil,
                action: remedy.settingsPane.map { settings in
                    StatusAction(label: Remedy.settingsButton) { Remedy.openSettings(settings) }
                }
            )
        }
    }

    private func link(_ label: String, _ address: String) -> StatusAction {
        StatusAction(label: label) {
            if let url = URL(string: address) { NSWorkspace.shared.open(url) }
        }
    }
}

private struct SetupHeader: View {
    let title: String
    var detail: String?

    var body: some View {
        VStack(spacing: 6) {
            Image(nsImage: NSApplication.shared.applicationIconImage)
                .resizable()
                .frame(width: 72, height: 72)
                .accessibilityHidden(true)
            Text(title)
                .font(.largeTitle.bold())
                .accessibilityAddTraits(.isHeader)
            if let detail {
                Text(detail)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
        }
        .padding(.top, 20)
        .padding(.horizontal, 20)
    }
}

// Follows the install the start page began, then shows how it ended
struct InstallView: View {

    @Environment(SystemStatus.self) private var status
    @Binding var pane: Pane
    @Binding var isShown: Bool

    private var failed: Bool { !status.isBusy && status.failure != nil }
    private var finished: Bool { !status.isBusy && status.failure == nil }

    var body: some View {
        VStack(spacing: 0) {
            SetupHeader(title: title)
            Form {
                Section {
                    ForEach(SystemStatus.InstallStage.allCases, id: \.self) { row($0) }
                }
                if finished, let outcome = status.outcome {
                    Section { StatusRow(title: String(localized: "Done"), value: outcome, tone: .ok) }
                }
                if finished, status.showsSteamInputNotice {
                    Section {
                        StatusRow(
                            title: SystemStatus.steamInputNoticeTitle, value: SystemStatus.steamInputNotice, tone: .warning)
                    }
                }
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)
            Divider()
            footer
        }
    }

    private var title: String {
        if failed { return String(localized: "NotProton was not installed") }
        return finished ? String(localized: "NotProton is installed") : String(localized: "Installing NotProton")
    }

    private func row(_ stage: SystemStatus.InstallStage) -> some View {
        let isCurrent = stage == status.installStage && !finished
        let isDone = finished || stage.rawValue < status.installStage.rawValue
        let skipped = isDone ? status.installSkipped[stage] : nil
        let value: String? =
            if isCurrent { failed ? status.failure : status.activity }
            else { skipped }
        return VStack(alignment: .leading, spacing: 8) {
            StatusRow(
                title: stage.label, value: value,
                tone: skipped != nil ? .warning : isDone ? .ok : isCurrent && failed ? .bad : .neutral
            )
            if isCurrent, !failed {
                Group {
                    if let percent = status.downloadPercent {
                        ProgressView(value: Double(percent), total: 100)
                    } else {
                        ProgressView().progressViewStyle(.linear)
                    }
                }
                .padding(.leading, StatusMetrics.textInset)
                .accessibilityLabel(stage.label)
            }
        }
    }

    private var footer: some View {
        HStack(spacing: 12) {
            if failed {
                Button("Back") {
                    status.clearFailure()
                    isShown = false
                }
                Spacer()
                if let settings = status.failureRemedy?.settingsPane {
                    Button(Remedy.settingsButton) { Remedy.openSettings(settings) }
                }
                Button("Retry") { Task { await status.requestInstall() } }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!status.canInstall)
            } else {
                if status.canCancel {
                    Button("Skip Video Codecs") { status.cancel() }
                }
                Spacer()
                Button("Done") {
                    status.dismissSteamInputNotice()
                    pane = .status
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(!finished)
            }
        }
        .padding(16)
    }
}
