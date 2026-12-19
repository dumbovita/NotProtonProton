import Sparkle

// Not used: the fork has no update feed of its own, and upstream's would replace it with
// upstream's app. Needs SUFeedURL and SUPublicEDKey in Info.plist to come back.
@MainActor
final class AppUpdater {

    private let controller: SPUStandardUpdaterController

    init() {
        #if DEBUG
        let scheduling = false
        #else
        let scheduling = true
        #endif
        controller = SPUStandardUpdaterController(
            startingUpdater: scheduling,
            updaterDelegate: nil,
            userDriverDelegate: nil
        )
    }

    func check() {
        #if !DEBUG
        controller.checkForUpdates(nil)
        #endif
    }
}
