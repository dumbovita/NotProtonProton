import SwiftUI

enum Pane: String, CaseIterable, Identifiable, Hashable {
    case setup
    case status
    case prefixes
    case backups
    case plugins

    // The start page takes the whole window
    static let sidebar = allCases.filter { $0 != .setup }

    var id: String { rawValue }

    var label: String {
        switch self {
        case .setup: String(localized: "Start Page")
        case .status: String(localized: "Status")
        case .prefixes: String(localized: "Prefixes")
        case .backups: String(localized: "Prefix Backups")
        case .plugins: String(localized: "Plugins")
        }
    }

    var symbol: String {
        switch self {
        case .setup: "sparkles"
        case .status: "checklist"
        case .prefixes: "externaldrive"
        case .backups: "externaldrive.badge.timemachine"
        case .plugins: "puzzlepiece.extension"
        }
    }
}

struct RootView: View {

    @Binding var pane: Pane

    var body: some View {
        if pane == .setup {
            SetupView(pane: $pane)
        } else {
            split
        }
    }

    private var split: some View {
        NavigationSplitView {
            List(selection: $pane) {
                ForEach(Pane.sidebar) { item in
                    Label(item.label, systemImage: item.symbol)
                        .tag(item)
                }
            }
            .listStyle(.sidebar)
            .navigationSplitViewColumnWidth(min: 180, ideal: 200, max: 260)
        } detail: {
            switch pane {
            case .setup, .status: StatusView()
            case .prefixes: PrefixesView()
            case .backups: BackupsView()
            case .plugins: PluginsView()
            }
        }
    }
}
