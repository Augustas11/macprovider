import Foundation
#if canImport(Sparkle)
import Sparkle
#endif

/// Owns the independent Sparkle updater for `Malibu.app` (`app-vX.Y.Z` track).
/// Disabled automatically under XCTest or bundles lacking Sparkle feed keys so
/// unit tests never display updater prompts or perform network fetches.
@MainActor
final class SparkleUpdaterController: ObservableObject {
    static let shared = SparkleUpdaterController()

    #if canImport(Sparkle)
    private let controller: SPUStandardUpdaterController?
    #endif

    init(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        bundle: Bundle = .main
    ) {
        #if canImport(Sparkle)
        let isTestHost = environment["XCTestConfigurationFilePath"] != nil
        let hasFeedKey = (bundle.object(forInfoDictionaryKey: "SUFeedURL") as? String)?.isEmpty == false
        let hasPublicKey = (bundle.object(forInfoDictionaryKey: "SUPublicEDKey") as? String)?.isEmpty == false
        if isTestHost || !hasFeedKey || !hasPublicKey {
            self.controller = nil
        } else {
            self.controller = SPUStandardUpdaterController(
                startingUpdater: true,
                updaterDelegate: nil,
                userDriverDelegate: nil
            )
        }
        #endif
    }

    var canCheckForUpdates: Bool {
        #if canImport(Sparkle)
        return controller?.updater.canCheckForUpdates ?? false
        #else
        return false
        #endif
    }

    func checkForUpdates() {
        #if canImport(Sparkle)
        controller?.checkForUpdates(nil)
        #endif
    }
}
