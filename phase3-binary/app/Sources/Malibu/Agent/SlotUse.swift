import Foundation

/// Customer slots in use out of the total, with one wording everywhere the app
/// shows slots (#2646).
///
/// The provider's running-request count covers every loaded model and the
/// queue, and leaves out local chats. A count this Mac cannot attribute to the
/// model's slots is not shown; the total then stands alone.
enum SlotUse {
    static let help = String(localized: "Slots running customer requests. Chats on this Mac are not counted.", comment: "Slot use help")

    static func line(total: Int, inUse: Int?) -> String {
        guard let inUse else {
            return total == 1
                ? String(localized: "1 slot", comment: "Slot total when the number in use is unknown")
                : String(localized: "\(total) slots", comment: "Slot total when the number in use is unknown")
        }
        let used = min(max(0, inUse), total)
        return total == 1
            ? String(localized: "\(used) of 1 slot in use", comment: "Slots in use out of one")
            : String(localized: "\(used) of \(total) slots in use", comment: "Slots in use out of the total")
    }

    /// The served model's advertised slots; nil when the provider reports none.
    static func servedModelLine(_ snapshot: AgentSnapshot, activity: EarnLiveActivity?) -> String? {
        guard let total = snapshot.advertisedMaxConcurrency, total > 0 else { return nil }
        guard let running = runningRequests(activity) else { return line(total: total, inUse: nil) }
        guard let models = snapshot.providerEngine?.loadedModels, models.count > 1 else {
            return line(total: total, inUse: running)
        }
        return line(total: total, inUse: models.first(where: \.primary).flatMap { inUse($0, among: models, running: running) })
    }

    /// The slots of a model loaded beside the served one.
    static func loadedModelLine(
        _ model: ProviderEngineStatus.LoadedModel,
        among models: [ProviderEngineStatus.LoadedModel],
        activity: EarnLiveActivity?
    ) -> String? {
        guard let total = model.slotsTotal, total > 0 else { return nil }
        return line(total: total, inUse: runningRequests(activity).flatMap { inUse(model, among: models, running: $0) })
    }

    private static func runningRequests(_ activity: EarnLiveActivity?) -> Int? {
        guard let activity, activity.healthReachable else { return nil }
        return activity.requestsInFlight
    }

    /// One model's share when several are loaded. The running count and the
    /// slots come from different reads, and a held model reports no free slots
    /// without running anything, so the share is known only when the used
    /// slots of all loaded models add up to the running count.
    private static func inUse(
        _ model: ProviderEngineStatus.LoadedModel,
        among models: [ProviderEngineStatus.LoadedModel],
        running: Int
    ) -> Int? {
        func used(_ model: ProviderEngineStatus.LoadedModel) -> Int? {
            guard let total = model.slotsTotal, let free = model.slotsFree else { return nil }
            return max(0, total - free)
        }
        let all = models.compactMap { used($0) }
        guard all.count == models.count, all.reduce(0, +) == running else { return nil }
        return used(model)
    }
}
