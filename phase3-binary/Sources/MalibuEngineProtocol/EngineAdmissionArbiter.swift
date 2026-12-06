import Foundation

/// Token representing an admitted slot in `EngineAdmissionArbiter`.
public struct EngineAdmissionLease: Sendable, Equatable {
    public let id: UUID
    public let tier: EngineAdmissionTier
    public let tenantID: String?

    public init(id: UUID = UUID(), tier: EngineAdmissionTier, tenantID: String? = nil) {
        self.id = id
        self.tier = tier
        self.tenantID = tenantID
    }
}

public enum EngineExternalAdmissionResult: Sendable, Equatable {
    case admitted(EngineAdmissionLease)
    case rejected(EngineExternalRejectReason)
}

/// Three-tier GPU/batch admission arbiter shared across Malibu buyers (Tier 0),
/// paid external marketplaces (Tier 1), and local interactive clients (Tier 2).
///
/// Invariants:
/// - Tier 0 (`paidMalibu`) reserves `reservedMalibuSlots` when `totalSlots > 1`,
///   immediately preempts Tier 2 local work if slots are needed, and NEVER
///   aborts an already-admitted Tier 1 external request.
/// - Tier 1 (`paidExternal`) admits only into unreserved slots (or a single-slot
///   idle GPU), cannot be preempted once admitted, and reports `externalSlotsOccupied`
///   so Malibu coordinator `slots_free` never double-books the GPU.
/// - Tier 2 (`localInteractive`) yields to both Tier 0 and Tier 1.
public actor EngineAdmissionArbiter {
    private var totalSlots: Int
    private var reservedMalibuSlots: Int
    private let singleSlotMalibuYieldWindowSeconds: TimeInterval
    private var malibuContendedDuringExternal = false
    private var malibuDemandHoldUntil: Date?
    private var activeMalibu: Set<UUID> = []
    private var activeExternal: [UUID: String] = [:]
    private var externalSlotsGeneration: UInt64 = 0
    private var activeLocal: Set<UUID> = []
    private let tenantStore: EngineExternalTenantStore

    public init(
        totalSlots: Int = 1,
        reservedMalibuSlots: Int = 1,
        singleSlotMalibuYieldWindowSeconds: TimeInterval = 5.0,
        tenantStore: EngineExternalTenantStore = EngineExternalTenantStore()
    ) {
        self.totalSlots = max(1, totalSlots)
        self.reservedMalibuSlots = max(0, reservedMalibuSlots)
        self.singleSlotMalibuYieldWindowSeconds = max(0, singleSlotMalibuYieldWindowSeconds)
        self.tenantStore = tenantStore
    }

    public func updateCapacity(totalSlots: Int, reservedMalibuSlots: Int? = nil) {
        self.totalSlots = max(1, totalSlots)
        if let reservedMalibuSlots {
            self.reservedMalibuSlots = max(0, reservedMalibuSlots)
        }
    }

    private var effectiveReservation: Int {
        guard totalSlots > 1 else { return 0 }
        return min(reservedMalibuSlots, totalSlots - 1)
    }

    public var malibuRequestsInFlight: Int { activeMalibu.count }
    public var externalRequestsInFlight: Int { activeExternal.count }
    public var localRequestsInFlight: Int { activeLocal.count }

    /// Slots currently occupied by Tier 1 external traffic that Malibu must subtract
    /// from advertised `slots_free`.
    public var externalSlotsOccupied: Int { activeExternal.count }

    /// Monotonically-ordered `(occupied, generation)` snapshot for race-free external slot propagation.
    public var externalSlotsState: (occupied: Int, generation: UInt64) {
        (activeExternal.count, externalSlotsGeneration)
    }

    public var malibuSlotsFree: Int {
        max(0, totalSlots - activeMalibu.count - activeExternal.count)
    }

    /// Admits a Tier 0 (`paidMalibu`) request. If Tier 2 local work holds needed slots,
    /// invokes `preemptLocal` immediately; never aborts admitted Tier 1 requests.
    public func admitMalibu(preemptLocal: @Sendable () -> Void, now: Date = Date()) -> EngineAdmissionLease? {
        if activeMalibu.count + activeExternal.count >= totalSlots {
            if activeExternal.count > 0 {
                malibuContendedDuringExternal = true
                malibuDemandHoldUntil = now.addingTimeInterval(singleSlotMalibuYieldWindowSeconds)
            }
            return nil
        }
        malibuContendedDuringExternal = false
        malibuDemandHoldUntil = nil
        if activeMalibu.count + activeExternal.count + activeLocal.count >= totalSlots,
           !activeLocal.isEmpty {
            preemptLocal()
        }
        let lease = EngineAdmissionLease(tier: .paidMalibu)
        activeMalibu.insert(lease.id)
        return lease
    }

    /// Admits a Tier 1 (`paidExternal`) request for an authenticated tenant.
    public func admitExternal(
        tenant: EngineTenantSpec,
        preemptLocal: @Sendable () -> Void,
        now: Date = Date()
    ) -> EngineExternalAdmissionResult {
        if let rejection = tenantStore.tryReserveSlot(for: tenant, now: now) {
            return .rejected(rejection)
        }

        // Unreserved slots available to external traffic:
        // If totalSlots == 1, external runs only when Malibu is idle AND has not contended
        // within the single-slot yield window.
        // If totalSlots > 1, external may never take slots reserved for Malibu.
        let occupiedByMalibuOrReserved = max(activeMalibu.count, effectiveReservation)
        let allowedExternalAndMalibu = totalSlots - occupiedByMalibuOrReserved
        let singleSlotYieldHeld = totalSlots == 1 && reservedMalibuSlots > 0 && (
            malibuContendedDuringExternal || (malibuDemandHoldUntil.map { now < $0 } ?? false)
        )
        if singleSlotYieldHeld || activeExternal.count >= allowedExternalAndMalibu || activeMalibu.count + activeExternal.count >= totalSlots {
            tenantStore.rollbackReservationAndNoteBusy(tenantID: tenant.tenantID, reservedAt: now)
            return .rejected(.capacityBusy)
        }

        if activeMalibu.count + activeExternal.count + activeLocal.count >= totalSlots,
           !activeLocal.isEmpty {
            preemptLocal()
        }

        let lease = EngineAdmissionLease(tier: .paidExternal, tenantID: tenant.tenantID)
        activeExternal[lease.id] = tenant.tenantID
        externalSlotsGeneration &+= 1
        return .admitted(lease)
    }

    /// Admits a Tier 2 (`localInteractive`) request when unreserved capacity is free.
    public func admitLocal() -> EngineAdmissionLease? {
        let reserved = effectiveReservation
        let used = activeMalibu.count + activeExternal.count + activeLocal.count
        guard used < totalSlots,
              activeExternal.count + activeLocal.count < max(1, totalSlots - reserved) || totalSlots == 1 else {
            return nil
        }
        if totalSlots > 1 && activeLocal.count >= max(1, min(1, totalSlots - reserved)) {
            return nil
        }
        let lease = EngineAdmissionLease(tier: .localInteractive)
        activeLocal.insert(lease.id)
        return lease
    }

    public func release(
        _ lease: EngineAdmissionLease,
        completed: Bool = true,
        promptTokens: Int = 0,
        completionTokens: Int = 0,
        now: Date = Date()
    ) {
        switch lease.tier {
        case .paidMalibu:
            activeMalibu.remove(lease.id)
        case .paidExternal:
            if let tenantID = activeExternal.removeValue(forKey: lease.id) {
                externalSlotsGeneration &+= 1
                tenantStore.releaseSlot(
                    tenantID: tenantID,
                    completed: completed,
                    promptTokens: promptTokens,
                    completionTokens: completionTokens,
                    now: now
                )
            }
            if (totalSlots == 1 && reservedMalibuSlots > 0 && activeExternal.isEmpty)
                || (activeExternal.isEmpty && malibuContendedDuringExternal) {
                malibuContendedDuringExternal = false
                malibuDemandHoldUntil = now.addingTimeInterval(singleSlotMalibuYieldWindowSeconds)
            }
        case .localInteractive:
            activeLocal.remove(lease.id)
        }
    }

    public func tenantUsageSnapshots() -> [EngineTenantUsageSnapshot] {
        tenantStore.allUsageSnapshots()
    }
}
