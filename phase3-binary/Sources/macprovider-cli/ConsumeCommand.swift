import ArgumentParser
import CryptoKit
import Darwin
import Foundation
import MacProviderCore
import Network
import Security
@preconcurrency import NIO
@preconcurrency import NIOHTTP1
import zlib

struct ConsumeCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "consume",
        abstract: "Start a loopback-only local consumer endpoint.",
        subcommands: [ConsumeRunCommand.self, ConsumeStatusCommand.self, ConsumeBudgetCommand.self],
        defaultSubcommand: ConsumeRunCommand.self
    )
}

struct ConsumeRunCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "run",
        abstract: "Start the local consumer endpoint shell."
    )

    @Option(help: "Loopback address to bind. Default 127.0.0.1.")
    var bind: String = "127.0.0.1"

    @Option(help: "Local HTTP port to bind. Default 11435; port 0 is rejected.")
    var port: Int = 11435

    @Option(name: .customLong("credential-file"), help: "User-private buyer API key file.")
    var credentialFile: String?

    @Option(name: .customLong("upstream-gateway-url"), help: "HTTPS gateway origin. Default https://api.malibu.tech.")
    var upstreamGatewayURL: String = ConsumeEndpointDefaults.upstreamGatewayOrigin

    @Flag(name: .customLong("privacy-class"), inversion: .prefixedNo, help: "Encrypt request and response content to one enrolled code-bound privacy provider; never fall back to plaintext.")
    var privacyClass: Bool = true

    @Option(name: .customLong("privacy-directory-public-key"), help: "Pinned base64url Ed25519 privacy directory public key.")
    var privacyDirectoryPublicKey: String?

    @Option(name: .customLong("privacy-assurance-required"), help: "Require code_bound_attested (default); a weaker provider is rejected.")
    var privacyAssuranceRequired: String? = "code_bound_attested"

    @Option(name: .customLong("allow-model"), parsing: .upToNextOption, help: "Allowed model id. Repeat for multiple models.")
    var allowedModels: [String] = []

    @Option(name: .customLong("budget-usd"), help: "Positive local run exposure cap in USD.")
    var budgetUSD: String?

    @Option(name: .customLong("max-request-usd"), help: "Optional positive per-request exposure cap in USD.")
    var maxRequestUSD: String?

    @Flag(name: .customLong("no-budget"), help: "Explicitly run without a local budget cap.")
    var noBudget: Bool = false

    @Option(name: .customLong("ledger"), help: "Budget ledger path. Relative paths resolve against the startup directory.")
    var ledgerPath: String?

    @Flag(name: .customLong("allow-unpriced"), help: "Allow unpriced requests by reserving the full remaining local budget.")
    var allowUnpriced: Bool = false

    var environmentForTesting: [String: String]?
    var homeDirectoryForTesting: URL?
    var startupDirectoryForTesting: URL?
    var skipTrustedPricingLoadForTesting: Bool = false

    func run() async throws {
        try await run(stopAfterListeningForTesting: false)
    }

    func run(stopAfterListeningForTesting: Bool) async throws {
        do {
            let normalizedBind = try ConsumeEndpointConfig.normalizeBindAddress(bind)
            let origin = try ConsumeEndpointConfig.normalizeUpstreamOrigin(upstreamGatewayURL)
            guard port != 0, (1...65_535).contains(port) else {
                throw ConsumeStartupError(code: "local_bind_rejected")
            }
            let privacy = try ConsumePrivacyConfiguration.parse(
                enabled: privacyClass,
                directoryPublicKey: privacyDirectoryPublicKey ?? (privacyClass ? (environmentForTesting ?? ProcessInfo.processInfo.environment)["MACPROVIDER_PRIVACY_DIRECTORY_PUBLIC_KEY"] : nil),
                requiredAssurance: privacyAssuranceRequired
            )
            let launchID = UUID().uuidString.lowercased()
            let token = try ConsumeLocalToken.generate()
            let budgetConfig = try ConsumeBudgetConfig.parse(
                budgetUSD: budgetUSD,
                maxRequestUSD: maxRequestUSD,
                noBudget: noBudget,
                ledgerPath: ledgerPath,
                allowUnpriced: allowUnpriced,
                runID: launchID,
                homeDirectory: homeDirectoryForTesting ?? FileManager.default.homeDirectoryForCurrentUser,
                startupDirectory: startupDirectoryForTesting ?? URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
            )
            let trustedPricing: ConsumeTrustedPricingState
            if budgetConfig.mode == .unconfigured || skipTrustedPricingLoadForTesting {
                trustedPricing = .notLoaded
            } else {
                trustedPricing = await ConsumeTrustedPricingLoader().load(from: origin)
            }
            var credential = try ConsumeCredentialLoader.load(
                explicitCredentialFile: credentialFile,
                environment: environmentForTesting ?? ProcessInfo.processInfo.environment,
                homeDirectory: homeDirectoryForTesting ?? FileManager.default.homeDirectoryForCurrentUser
            )
            let credentialSourceClass = credential.sourceClass.rawValue
            let credentialStatus = credential.status
            let credentialCustody = ConsumeCredentialCustody(credential: credential)
            credential.zeroize()
            let descriptorStore = ConsumeActiveEndpointStore(
                homeDirectory: homeDirectoryForTesting ?? FileManager.default.homeDirectoryForCurrentUser
            )
            let descriptorLock = try descriptorStore.acquireLock()
            let boundURL = ConsumeEndpointConfig.localBaseURL(bindAddress: normalizedBind, port: port)
            let descriptor = ConsumeEndpointDescriptor(
                boundURL: boundURL,
                processID: Int(getpid()),
                launchID: launchID,
                startedAt: ConsumeEndpointStatus.iso8601(Date()),
                ledgerPathClass: budgetConfig.ledgerPathClass,
                localToken: token.value,
                privacy: privacy
            )
            let runtime = ConsumeEndpointRuntime(
                launchID: launchID,
                boundURL: descriptor.boundURL,
                upstreamOrigin: origin,
                credentialSourceClass: credentialSourceClass,
                credentialStatus: credentialStatus,
                modelAllowlist: allowedModels,
                tokenVerifier: token.verifier,
                credentialCustody: credentialCustody,
                budget: budgetConfig,
                trustedPricing: trustedPricing,
                privacy: privacy
            )
            let server = ConsumeLocalServer(
                bindAddress: normalizedBind,
                port: port,
                runtime: runtime,
                onListening: {
                    try descriptorStore.writeDescriptor(descriptor, lock: descriptorLock)
                    ConsumeEndpointStatus.writeStartup(
                        boundURL: descriptor.boundURL,
                        localToken: token.value,
                        upstreamOrigin: origin,
                        modelAllowlist: allowedModels,
                        budget: budgetConfig,
                        credentialSourceClass: credentialSourceClass,
                        credentialState: credentialStatus.state.rawValue
                    )
                }
            )
            defer {
                try? descriptorStore.removeDescriptor(lock: descriptorLock)
            }
            try server.run(stopAfterListening: stopAfterListeningForTesting)
        } catch let error as ConsumeStartupError {
            ConsumeEndpointStatus.writeStderr("\(error.code)\n")
            throw error.exitCode
        } catch let error as ConsumeCredentialError {
            ConsumeEndpointStatus.writeStderr("\(error.redactedCode)\n")
            throw error.exitCode
        } catch let error as ConsumeBudgetError {
            ConsumeEndpointStatus.writeStderr("\(error.code)\n")
            throw error.exitCode
        }
    }
}

struct ConsumeBudgetCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "budget",
        abstract: "Inspect or recover the local consumer budget ledger.",
        subcommands: [ConsumeBudgetStatusCommand.self, ConsumeBudgetReleaseHeldCommand.self]
    )
}

struct ConsumeBudgetStatusCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "status")

    @Option(name: .customLong("ledger"), help: "Budget ledger path or 'default'.")
    var ledgerPath: String = "default"

    var homeDirectoryForTesting: URL?
    var startupDirectoryForTesting: URL?

    func run() async throws {
        do {
            let ledger = try ConsumeBudgetLedger.open(
                ledgerPath: ledgerPath,
                homeDirectory: homeDirectoryForTesting ?? FileManager.default.homeDirectoryForCurrentUser,
                startupDirectory: startupDirectoryForTesting ?? URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
            )
            let summary = try ledger.summary()
            try StatusCommand.writeJSON([
                "schema_version": "local_consumer_endpoint.budget_status.v1",
                "ledger_path_class": ledger.pathClass,
                "reserved_micro_usd": "\(summary.reserved.rawValue)",
                "settled_micro_usd": "\(summary.settled.rawValue)",
                "held_micro_usd": "\(summary.held.rawValue)",
                "released_micro_usd": "\(summary.released.rawValue)",
                "estimate_exceeded_micro_usd": "\(summary.estimateExceeded.rawValue)",
                "held_reservation_count": summary.heldReservationCount,
            ])
        } catch let error as ConsumeBudgetError {
            ConsumeEndpointStatus.writeStderr("\(error.code)\n")
            throw error.exitCode
        }
    }
}

struct ConsumeBudgetReleaseHeldCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "release-held")

    @Option(name: .customLong("ledger"), help: "Budget ledger path or 'default'.")
    var ledgerPath: String

    @Option(name: .customLong("run-id"), help: "Run id whose held reservations may be released.")
    var runID: String

    @Flag(name: .customLong("confirm-release-held"), help: "Required confirmation for releasing held local reservations.")
    var confirmReleaseHeld: Bool = false

    var homeDirectoryForTesting: URL?
    var startupDirectoryForTesting: URL?

    func run() async throws {
        do {
            guard confirmReleaseHeld else {
                throw ConsumeBudgetError(code: "local_budget_flag_rejected")
            }
            let ledger = try ConsumeBudgetLedger.open(
                ledgerPath: ledgerPath,
                homeDirectory: homeDirectoryForTesting ?? FileManager.default.homeDirectoryForCurrentUser,
                startupDirectory: startupDirectoryForTesting ?? URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
            )
            let released = try ledger.releaseHeld(runID: runID)
            guard released > 0 else {
                throw ConsumeBudgetError(code: "local_no_held_reservations", exitCode: ExitCode(4))
            }
            try StatusCommand.writeJSON([
                "schema_version": "local_consumer_endpoint.release_held.v1",
                "run_id": runID,
                "released_reservation_count": released,
            ])
        } catch let error as ConsumeBudgetError {
            ConsumeEndpointStatus.writeStderr("\(error.code)\n")
            throw error.exitCode
        }
    }
}

struct ConsumeStatusCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "status",
        abstract: "Print redacted local consumer endpoint status."
    )

    var homeDirectoryForTesting: URL?

    func run() async throws {
        let store = ConsumeActiveEndpointStore(
            homeDirectory: homeDirectoryForTesting ?? FileManager.default.homeDirectoryForCurrentUser
        )
        guard let descriptor = try store.readLiveDescriptor() else {
            ConsumeEndpointStatus.writeStderr("local_endpoint_not_running\n")
            throw ExitCode(4)
        }
        do {
            let status = try await ConsumeStatusClient.fetch(descriptor: descriptor)
            try StatusCommand.writeJSON(status)
        } catch {
            ConsumeEndpointStatus.writeStderr("local_endpoint_not_running\n")
            throw ExitCode(4)
        }
    }
}

enum ConsumeEndpointDefaults {
    static let upstreamGatewayOrigin = "https://api.malibu.tech"
}

struct ConsumeBudgetError: Error {
    let code: String
    let exitCode: ExitCode

    init(code: String, exitCode: ExitCode = ExitCode(2)) {
        self.code = code
        self.exitCode = exitCode
    }
}

struct ConsumeMicroUSD: Equatable, Comparable, Sendable {
    let rawValue: Int64

    static let zero = ConsumeMicroUSD(rawValue: 0)

    static func < (lhs: ConsumeMicroUSD, rhs: ConsumeMicroUSD) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    static func + (lhs: ConsumeMicroUSD, rhs: ConsumeMicroUSD) throws -> ConsumeMicroUSD {
        let (value, overflow) = lhs.rawValue.addingReportingOverflow(rhs.rawValue)
        guard !overflow else { throw ConsumeBudgetError(code: "local_pricing_unavailable") }
        return ConsumeMicroUSD(rawValue: value)
    }

    static func - (lhs: ConsumeMicroUSD, rhs: ConsumeMicroUSD) -> ConsumeMicroUSD {
        ConsumeMicroUSD(rawValue: max(0, lhs.rawValue - rhs.rawValue))
    }

    static func parsePositiveUSD(_ raw: String?) throws -> ConsumeMicroUSD? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.range(of: #"^[0-9]+(\.[0-9]{1,6})?$"#, options: .regularExpression) != nil else {
            throw ConsumeBudgetError(code: "local_budget_flag_rejected")
        }
        let parts = trimmed.split(separator: ".", omittingEmptySubsequences: false)
        guard let dollars = Int64(parts[0]) else {
            throw ConsumeBudgetError(code: "local_budget_flag_rejected")
        }
        let microsText: String
        if parts.count == 2 {
            microsText = String(parts[1]).padding(toLength: 6, withPad: "0", startingAt: 0)
        } else {
            microsText = "000000"
        }
        guard let micros = Int64(microsText.prefix(6)) else {
            throw ConsumeBudgetError(code: "local_budget_flag_rejected")
        }
        let (major, overflowMajor) = dollars.multipliedReportingOverflow(by: 1_000_000)
        let (total, overflowTotal) = major.addingReportingOverflow(micros)
        guard !overflowMajor, !overflowTotal, total > 0 else {
            throw ConsumeBudgetError(code: "local_budget_flag_rejected")
        }
        return ConsumeMicroUSD(rawValue: total)
    }
}

struct ConsumePricedExposureEstimate: Equatable, Sendable {
    let amount: ConsumeMicroUSD
    let promptTokenUpperBound: Int64
    let completionTokenUpperBound: Int64
    let rateCardKey: String
}

enum ConsumePricedExposureEstimator {
    static func estimate(
        bodyByteCount: Int,
        request: JSONValue,
        match: ConsumeTrustedRateCardMatch,
        projection: RateCardProjection
    ) throws -> ConsumePricedExposureEstimate {
        guard bodyByteCount >= 0,
              let promptTokens = Int64(exactly: bodyByteCount),
              let completionTokens = explicitOutputTokenBound(from: request) else {
            throw ConsumeBudgetError(code: "local_pricing_unavailable")
        }
        return try estimate(
            promptTokenUpperBound: promptTokens,
            completionTokenUpperBound: completionTokens,
            match: match,
            projection: projection
        )
    }

    static func estimate(
        promptTokenUpperBound promptTokens: Int64,
        completionTokenUpperBound completionTokens: Int64,
        match: ConsumeTrustedRateCardMatch,
        projection: RateCardProjection
    ) throws -> ConsumePricedExposureEstimate {
        guard promptTokens >= 0, completionTokens > 0 else {
            throw ConsumeBudgetError(code: "local_pricing_unavailable")
        }
        let row = match.row
        let prompt = try componentMicroUSD(
            tokens: promptTokens,
            ratePerMtok: row.promptRatePerMtok,
            globalMultiplierPPM: row.globalMultiplierPPM,
            usdPerMillionCredits: projection.usdPerMillionCredits
        )
        let completion = try componentMicroUSD(
            tokens: completionTokens,
            ratePerMtok: row.completionRatePerMtok,
            globalMultiplierPPM: row.globalMultiplierPPM,
            usdPerMillionCredits: projection.usdPerMillionCredits
        )
        let amount = try prompt + completion
        guard amount > .zero else {
            throw ConsumeBudgetError(code: "local_pricing_unavailable")
        }
        return ConsumePricedExposureEstimate(
            amount: amount,
            promptTokenUpperBound: promptTokens,
            completionTokenUpperBound: completionTokens,
            rateCardKey: match.rateCardKey
        )
    }

    static func actualUsageSettlement(
        promptTokens: Int64,
        completionTokens: Int64,
        match: ConsumeTrustedRateCardMatch,
        projection: RateCardProjection
    ) throws -> ConsumeMicroUSD {
        guard promptTokens >= 0, completionTokens >= 0 else {
            throw ConsumeBudgetError(code: "local_pricing_unavailable")
        }
        let row = match.row
        let prompt = try componentMicroUSD(
            tokens: promptTokens,
            ratePerMtok: row.promptRatePerMtok,
            globalMultiplierPPM: row.globalMultiplierPPM,
            usdPerMillionCredits: projection.usdPerMillionCredits
        )
        let completion = try componentMicroUSD(
            tokens: completionTokens,
            ratePerMtok: row.completionRatePerMtok,
            globalMultiplierPPM: row.globalMultiplierPPM,
            usdPerMillionCredits: projection.usdPerMillionCredits
        )
        return try prompt + completion
    }

    private static func explicitOutputTokenBound(from request: JSONValue) -> Int64? {
        request.objectPositiveInt64("max_tokens")
    }

    private static func componentMicroUSD(
        tokens: Int64,
        ratePerMtok: Int64,
        globalMultiplierPPM: Int64,
        usdPerMillionCredits: Double
    ) throws -> ConsumeMicroUSD {
        guard tokens >= 0,
              ratePerMtok >= 0,
              globalMultiplierPPM >= 0,
              usdPerMillionCredits.isFinite,
              usdPerMillionCredits >= 0 else {
            throw ConsumeBudgetError(code: "local_pricing_unavailable")
        }
        if tokens == 0 || ratePerMtok == 0 || globalMultiplierPPM == 0 || usdPerMillionCredits == 0 {
            return .zero
        }
        guard let creditsDecimal = decimalUSDPerMillionCredits(usdPerMillionCredits) else {
            throw ConsumeBudgetError(code: "local_pricing_unavailable")
        }
        let numerator = Decimal(tokens)
            * Decimal(ratePerMtok)
            * Decimal(globalMultiplierPPM)
            * creditsDecimal
        var quotient = numerator / Decimal(1_000_000_000_000 as Int64)
        var rounded = Decimal()
        NSDecimalRound(&rounded, &quotient, 0, .up)
        let number = NSDecimalNumber(decimal: rounded)
        guard number != NSDecimalNumber.notANumber,
              number.compare(NSDecimalNumber(value: Int64.max)) != .orderedDescending,
              number.compare(NSDecimalNumber.zero) != .orderedAscending else {
            throw ConsumeBudgetError(code: "local_pricing_unavailable")
        }
        return ConsumeMicroUSD(rawValue: number.int64Value)
    }

    private static func decimalUSDPerMillionCredits(_ value: Double) -> Decimal? {
        guard value == 1.0 else {
            return nil
        }
        return Decimal(1)
    }
}

enum ConsumeBudgetMode: Equatable, Sendable {
    case unconfigured
    case budget(ConsumeMicroUSD)
    case noBudget

    var startupName: String {
        switch self {
        case .unconfigured: return "unconfigured"
        case .budget: return "budget"
        case .noBudget: return "no_budget"
        }
    }
}

struct ConsumeBudgetConfig: @unchecked Sendable {
    let mode: ConsumeBudgetMode
    let maxRequestMicroUSD: ConsumeMicroUSD?
    let allowUnpriced: Bool
    let ledger: ConsumeBudgetLedger?
    let ledgerPathClass: String?

    static let unconfigured = ConsumeBudgetConfig(
        mode: .unconfigured,
        maxRequestMicroUSD: nil,
        allowUnpriced: false,
        ledger: nil,
        ledgerPathClass: nil
    )

    static func parse(
        budgetUSD: String?,
        maxRequestUSD: String?,
        noBudget: Bool,
        ledgerPath: String?,
        allowUnpriced: Bool,
        runID: String,
        homeDirectory: URL,
        startupDirectory: URL
    ) throws -> ConsumeBudgetConfig {
        let budget = try ConsumeMicroUSD.parsePositiveUSD(budgetUSD)
        let maxRequest = try ConsumeMicroUSD.parsePositiveUSD(maxRequestUSD)
        guard !(budget != nil && noBudget) else {
            throw ConsumeBudgetError(code: "local_budget_flag_rejected")
        }
        guard budget != nil || noBudget || ledgerPath == nil else {
            throw ConsumeBudgetError(code: "local_budget_flag_rejected")
        }

        let mode: ConsumeBudgetMode
        if let budget {
            mode = .budget(budget)
        } else if noBudget {
            mode = .noBudget
        } else {
            mode = .unconfigured
        }
        guard mode != .unconfigured else {
            return ConsumeBudgetConfig(
                mode: mode,
                maxRequestMicroUSD: maxRequest,
                allowUnpriced: allowUnpriced,
                ledger: nil,
                ledgerPathClass: nil
            )
        }
        if mode == .noBudget && ledgerPath == nil {
            return ConsumeBudgetConfig(
                mode: mode,
                maxRequestMicroUSD: maxRequest,
                allowUnpriced: allowUnpriced,
                ledger: nil,
                ledgerPathClass: nil
            )
        }
        let ledger = try ConsumeBudgetLedger.open(
            ledgerPath: ledgerPath ?? "default",
            homeDirectory: homeDirectory,
            startupDirectory: startupDirectory
        )
        try ledger.markHeldReservationsForRestart(excludingRunID: runID)
        return ConsumeBudgetConfig(
            mode: mode,
            maxRequestMicroUSD: maxRequest,
            allowUnpriced: allowUnpriced,
            ledger: ledger,
            ledgerPathClass: ledger.pathClass
        )
    }

    func statusFields(
        trustedPricing: ConsumeTrustedPricingState = .notLoaded,
        pricingEstimateExceeded: Bool = false
    ) -> [String: Any] {
        let summary: ConsumeBudgetLedgerSummary?
        if let ledger {
            summary = try? ledger.summary()
        } else {
            summary = .empty
        }
        let committedExposure = try? summary?.committedExposure()
        let ledgerIsHealthy = summary != nil && committedExposure != nil
        let safeSummary = summary ?? .empty
        let configured: Any
        let used: Any
        let held: Any
        let remaining: Any
        let noBudget: Bool
        switch mode {
        case .unconfigured:
            configured = NSNull()
            used = NSNull()
            held = NSNull()
            remaining = NSNull()
            noBudget = false
        case .budget(let budget):
            configured = "\(budget.rawValue)"
            used = ledgerIsHealthy ? "\(safeSummary.settled.rawValue)" : NSNull()
            held = ledgerIsHealthy ? "\(safeSummary.held.rawValue)" : NSNull()
            if ledgerIsHealthy, let committed = committedExposure {
                remaining = budget > committed ? "\(budget.rawValue - committed.rawValue)" : "0"
            } else {
                remaining = NSNull()
            }
            noBudget = false
        case .noBudget:
            configured = NSNull()
            used = NSNull()
            held = NSNull()
            remaining = NSNull()
            noBudget = true
        }
        let ledgerClass: Any = ledgerPathClass ?? NSNull()
        let ledgerState: Any = ledger == nil ? NSNull() : (ledgerIsHealthy ? "available" : "unavailable")
        let pricingState: String
        let pricingWarnings: [String]
        if case .unconfigured = mode {
            pricingState = "unavailable"
            pricingWarnings = []
        } else if pricingEstimateExceeded {
            pricingState = "estimate_exceeded"
            pricingWarnings = []
        } else {
            pricingState = ledgerIsHealthy ? pricingTrustState(trustedPricing: trustedPricing) : "unavailable"
            pricingWarnings = ledgerIsHealthy ? pricingWarningCodes(trustedPricing: trustedPricing) : []
        }
        return [
            "pricing_trust_state": pricingState,
            "pricing_warning_codes": pricingWarnings,
            "unpriced_override": allowUnpriced,
            "no_budget": noBudget,
            "budget_configured_micro_usd": configured,
            "budget_used_micro_usd": used,
            "budget_held_micro_usd": held,
            "budget_remaining_micro_usd": remaining,
            "ledger_path_class": ledgerClass,
            "budget_ledger_state": ledgerState,
        ]
    }

    func pricingTrustState(trustedPricing: ConsumeTrustedPricingState) -> String {
        if case .available = trustedPricing { return trustedPricing.statusState }
        if allowUnpriced, case .budget = mode { return "unpriced_override" }
        return "unavailable"
    }

    func pricingWarningCodes(trustedPricing: ConsumeTrustedPricingState) -> [String] {
        trustedPricing.warningCodes
    }

    var localWarningTokens: [String] {
        var warnings: [String] = []
        if case .noBudget = mode { warnings.append("no_budget") }
        if allowUnpriced { warnings.append("unpriced_override") }
        return warnings
    }
}

struct ConsumeUpstreamRequest: Sendable {
    let origin: String
    let endpoint: String
    let bearerToken: String
    let body: Data
    let streaming: Bool
    let cancellation: ConsumeUpstreamCancellationHandle?

    init(
        origin: String,
        endpoint: String,
        bearerToken: String,
        body: Data,
        streaming: Bool,
        cancellation: ConsumeUpstreamCancellationHandle? = nil
    ) {
        self.origin = origin
        self.endpoint = endpoint
        self.bearerToken = bearerToken
        self.body = body
        self.streaming = streaming
        self.cancellation = cancellation
    }
}

struct ConsumeUpstreamResponse: Sendable {
    let statusCode: Int
    let headers: [(String, String)]
    let body: Data
    /// Verified outer usage is kept separate from the original endpoint wire body.
    let verifiedUsage: Data?

    init(statusCode: Int, headers: [(String, String)], body: Data, verifiedUsage: Data? = nil) {
        self.statusCode = statusCode
        self.headers = headers
        self.body = body
        self.verifiedUsage = verifiedUsage
    }
}

struct ConsumeSSEValidationResult: Sendable {
    let eventBlocks: [Data]
    let lastUsage: [String: JSONValue]?
}

struct ConsumeUpstreamStreamingResult: Sendable {
    let statusCode: Int
    let headers: [(String, String)]
    let body: Data
    let sseValidation: ConsumeSSEValidationResult?
}

struct ConsumeUpstreamStreamingCallbacks: Sendable {
    let receiveHead: @Sendable (Int, [(String, String)]) throws -> Void
    let receiveEventBlock: @Sendable (Data) throws -> Void
}

final class ConsumeUpstreamCancellationHandle: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelImpl: (@Sendable () -> Void)?
    private var cancelled = false

    func setCancel(_ cancel: @escaping @Sendable () -> Void) {
        lock.lock()
        if cancelled {
            lock.unlock()
            cancel()
            return
        }
        cancelImpl = cancel
        lock.unlock()
    }

    func cancel() {
        let cancel: (@Sendable () -> Void)?
        lock.lock()
        cancelled = true
        cancel = cancelImpl
        cancelImpl = nil
        lock.unlock()
        cancel?()
    }

    func isCancelled() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }
}

enum ConsumeUpstreamForwardError: Error {
    case preDispatchUnavailable
    case possiblyDispatchedUnavailable
    case dispatchedUnavailable
}

private enum ConsumeUpstreamResponseContentCoding {
    case identity
    case gzip
}

struct ConsumeUpstreamTimeouts: Sendable {
    let connectNanoseconds: UInt64
    let sendNanoseconds: UInt64
    let readNanoseconds: UInt64

    static let `default` = ConsumeUpstreamTimeouts(
        connectNanoseconds: 5_000_000_000,
        sendNanoseconds: 5_000_000_000,
        readNanoseconds: 30_000_000_000
    )
}

struct ConsumeReadDeadlinePolicy: Equatable, Sendable {
    let timeoutNanoseconds: UInt64
    let refreshOnProgress: Bool
}

private struct ConsumeUpstreamFailureClassification {
    let status: HTTPResponseStatus
    let forwardedUpstream: Bool
    let mayHaveDispatched: Bool
}

private final class ConsumeChunkedBodyDecoder: @unchecked Sendable {
    private static let maxChunkControlLineBytes = 4096

    private let maxBodyBytes: Int
    private var buffer = Data()
    private var remainingChunkBytes: Int?
    private var needsChunkTerminator = false
    private var needsFinalTerminator = false
    private var decodedBodyBytes = 0
    private(set) var isComplete = false

    init(maxBodyBytes: Int) {
        self.maxBodyBytes = maxBodyBytes
    }

    func append(_ data: Data, onBody: (Data) throws -> Void) throws {
        guard !isComplete else {
            guard data.isEmpty else { throw ConsumeUpstreamForwardError.dispatchedUnavailable }
            return
        }
        buffer.append(data)
        while true {
            if needsFinalTerminator {
                guard buffer.count >= 2 else { return }
                guard buffer[buffer.startIndex] == 13,
                      buffer[buffer.index(after: buffer.startIndex)] == 10 else {
                    throw ConsumeUpstreamForwardError.dispatchedUnavailable
                }
                buffer.removeFirst(2)
                guard buffer.isEmpty else {
                    throw ConsumeUpstreamForwardError.dispatchedUnavailable
                }
                isComplete = true
                needsFinalTerminator = false
                return
            }
            if needsChunkTerminator {
                guard buffer.count >= 2 else { return }
                guard buffer[buffer.startIndex] == 13,
                      buffer[buffer.index(after: buffer.startIndex)] == 10 else {
                    throw ConsumeUpstreamForwardError.dispatchedUnavailable
                }
                buffer.removeFirst(2)
                needsChunkTerminator = false
                remainingChunkBytes = nil
                continue
            }
            if let remaining = remainingChunkBytes {
                guard buffer.count >= remaining else { return }
                if remaining > 0 {
                    try onBody(Data(buffer.prefix(remaining)))
                    buffer.removeFirst(remaining)
                }
                needsChunkTerminator = true
                continue
            }
            guard let lineRange = buffer.range(of: Data([13, 10])) else {
                guard buffer.count <= Self.maxChunkControlLineBytes else {
                    throw ConsumeUpstreamForwardError.dispatchedUnavailable
                }
                return
            }
            let line = buffer[..<lineRange.lowerBound]
            guard line.count <= Self.maxChunkControlLineBytes else {
                throw ConsumeUpstreamForwardError.dispatchedUnavailable
            }
            guard let lineText = String(data: line, encoding: .ascii) else {
                throw ConsumeUpstreamForwardError.dispatchedUnavailable
            }
            let sizeText = lineText.split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false).first ?? ""
            guard let chunkSize = Int(ConsumePinnedUpstreamClient.trimHTTPOptionalWhitespace(sizeText[...]), radix: 16),
                  chunkSize >= 0 else {
                throw ConsumeUpstreamForwardError.dispatchedUnavailable
            }
            guard decodedBodyBytes <= maxBodyBytes - chunkSize else {
                throw ConsumeUpstreamForwardError.dispatchedUnavailable
            }
            buffer.removeSubrange(buffer.startIndex..<lineRange.upperBound)
            if chunkSize == 0 {
                needsFinalTerminator = true
                continue
            }
            remainingChunkBytes = chunkSize
            decodedBodyBytes += chunkSize
        }
    }
}

final class ConsumeSSEIncrementalValidator: @unchecked Sendable {
    private var lineBuffer = Data()
    private var dataLines: [String] = []
    private var eventLines: [String] = []
    private var eventFrameBytes = 0
    private var eventBlocks: [Data] = []
    private var sawDone = false
    private var lastUsage: [String: JSONValue]?

    func receive(_ data: Data, onEvent: (Data) throws -> Void) throws {
        for byte in data {
            if byte == 0x0a {
                var line = lineBuffer
                lineBuffer.removeAll(keepingCapacity: true)
                if line.last == 0x0d {
                    line.removeLast()
                }
                try processLine(line, onEvent: onEvent)
            } else {
                guard lineBuffer.count < ConsumeLocalLimits.sseEventLineBytes + 1 else {
                    throw ConsumeUpstreamForwardError.dispatchedUnavailable
                }
                lineBuffer.append(byte)
            }
        }
    }

    func finish(onEvent: (Data) throws -> Void = { _ in }) throws -> ConsumeSSEValidationResult {
        if !lineBuffer.isEmpty {
            let line = lineBuffer
            lineBuffer.removeAll(keepingCapacity: false)
            try processLine(line, onEvent: onEvent)
        }
        try finishEvent(onEvent: onEvent)
        guard sawDone else {
            throw ConsumeUpstreamForwardError.dispatchedUnavailable
        }
        return ConsumeSSEValidationResult(eventBlocks: eventBlocks, lastUsage: lastUsage)
    }

    private func processLine(_ lineBytes: Data, onEvent: (Data) throws -> Void) throws {
        guard lineBytes.count <= ConsumeLocalLimits.sseEventLineBytes,
              let line = String(data: lineBytes, encoding: .utf8) else {
            throw ConsumeUpstreamForwardError.dispatchedUnavailable
        }
        if line.isEmpty {
            try finishEvent(onEvent: onEvent)
            return
        }
        guard !sawDone else {
            throw ConsumeUpstreamForwardError.dispatchedUnavailable
        }
        eventFrameBytes += line.utf8.count + 1
        guard eventFrameBytes <= ConsumeLocalLimits.sseEventFrameBytes else {
            throw ConsumeUpstreamForwardError.dispatchedUnavailable
        }
        eventLines.append(line)
        if line.hasPrefix(":") {
            return
        }
        if line == "data" {
            dataLines.append("")
            return
        }
        if line.hasPrefix("data:") {
            var value = line.dropFirst(5)
            if value.first == " " {
                value = value.dropFirst()
            }
            dataLines.append(String(value))
            return
        }
        guard line.contains(":") else {
            throw ConsumeUpstreamForwardError.dispatchedUnavailable
        }
    }

    private func finishEvent(onEvent: (Data) throws -> Void) throws {
        defer {
            dataLines.removeAll(keepingCapacity: true)
            eventLines.removeAll(keepingCapacity: true)
            eventFrameBytes = 0
        }
        guard !eventLines.isEmpty else { return }
        let payload = dataLines.joined(separator: "\n")
        if !dataLines.isEmpty {
            if payload == "[DONE]" {
                guard !sawDone else {
                    throw ConsumeUpstreamForwardError.dispatchedUnavailable
                }
                sawDone = true
            } else {
                guard !sawDone,
                      case .object(let root) = try? StrictJSONParser.parse(payload) else {
                    throw ConsumeUpstreamForwardError.dispatchedUnavailable
                }
                if case .object(let usage)? = root["usage"] {
                    lastUsage = usage
                }
            }
        }
        let block = eventLines.joined(separator: "\n") + "\n\n"
        guard let blockData = block.data(using: .utf8),
              blockData.count <= ConsumeLocalLimits.sseEventFrameBytes,
              eventBlocks.count < ConsumeLocalLimits.sseEventBlocks else {
            throw ConsumeUpstreamForwardError.dispatchedUnavailable
        }
        eventBlocks.append(blockData)
        try onEvent(blockData)
    }
}

protocol ConsumeUpstreamClient: Sendable {
    func resolveChatCompletionsEndpoint(
        origin: String,
        on eventLoop: EventLoop
    ) -> EventLoopFuture<String>

    func forwardChatCompletions(
        request: ConsumeUpstreamRequest,
        on eventLoop: EventLoop
    ) -> EventLoopFuture<ConsumeUpstreamResponse>

    func forwardStreamingChatCompletions(
        request: ConsumeUpstreamRequest,
        on eventLoop: EventLoop,
        callbacks: ConsumeUpstreamStreamingCallbacks
    ) -> EventLoopFuture<ConsumeUpstreamStreamingResult>
}

extension ConsumeUpstreamClient {
    func forwardStreamingChatCompletions(
        request: ConsumeUpstreamRequest,
        on eventLoop: EventLoop,
        callbacks: ConsumeUpstreamStreamingCallbacks
    ) -> EventLoopFuture<ConsumeUpstreamStreamingResult> {
        forwardChatCompletions(request: request, on: eventLoop).flatMapThrowing { response in
            return ConsumeUpstreamStreamingResult(
                statusCode: response.statusCode,
                headers: response.headers,
                body: response.body,
                sseValidation: nil
            )
        }
    }
}

final class ConsumePinnedUpstreamClient: ConsumeUpstreamClient, @unchecked Sendable {
    private static let trustedMetadataMaxReadNanoseconds: UInt64 = 10_000_000_000
    private typealias TrustedMetadataParametersFactory = @Sendable (_ serverName: String) -> NWParameters
    private typealias TestEndpointValidator = @Sendable (_ endpoint: String) -> Bool

    private let maxBodyBytes: Int
    private let timeouts: ConsumeUpstreamTimeouts

    private final class ReceiveState: @unchecked Sendable {
        var received = Data()
    }

    private final class StreamingReceiveState: @unchecked Sendable {
        var received = Data()
        var parsedHead: (statusCode: Int, headers: [(String, String)], bodyStart: Int)?
        var bodyMode: StreamingBodyMode?
        var decodedBodyBytes = 0
        var errorBody = Data()
        var validator = ConsumeSSEIncrementalValidator()
    }

    private enum StreamingBodyMode {
        case chunked(ConsumeChunkedBodyDecoder)
        case contentLength(remaining: Int)
        case closeDelimited
    }

    private final class ContinuationGate<Value: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var resumed = false

        func finish(_ result: Result<Value, Error>, continuation: CheckedContinuation<Value, Error>) {
            lock.lock()
            defer { lock.unlock() }
            guard !resumed else { return }
            resumed = true
            switch result {
            case .success(let value):
                continuation.resume(returning: value)
            case .failure(let error):
                continuation.resume(throwing: error)
            }
        }
    }

    private final class DeadlineTimer: @unchecked Sendable {
        private let lock = NSLock()
        private var task: DispatchWorkItem?

        func schedule(nanoseconds: UInt64, _ block: @escaping @Sendable () -> Void) {
            let work = DispatchWorkItem(block: block)
            lock.lock()
            let previous = task
            task = work
            lock.unlock()
            previous?.cancel()
            DispatchQueue.global(qos: .utility).asyncAfter(
                deadline: .now() + .nanoseconds(Int(nanoseconds)),
                execute: work
            )
        }

        func cancel() {
            lock.lock()
            let current = task
            task = nil
            lock.unlock()
            current?.cancel()
        }
    }

    init(
        maxBodyBytes: Int = ConsumeLocalLimits.bodyBytes,
        timeouts: ConsumeUpstreamTimeouts = .default
    ) {
        self.maxBodyBytes = maxBodyBytes
        self.timeouts = timeouts
    }

    func resolveChatCompletionsEndpoint(
        origin: String,
        on eventLoop: EventLoop
    ) -> EventLoopFuture<String> {
        let promise = eventLoop.makePromise(of: String.self)
        Task { @Sendable in
            do {
                let endpoint = try await Self.resolveEndpoint(
                    origin: origin,
                    timeoutNanoseconds: timeouts.connectNanoseconds
                )
                promise.succeed(endpoint)
            } catch {
                promise.fail(error)
            }
        }
        return promise.futureResult
    }

    func forwardChatCompletions(
        request upstreamRequest: ConsumeUpstreamRequest,
        on eventLoop: EventLoop
    ) -> EventLoopFuture<ConsumeUpstreamResponse> {
        let promise = eventLoop.makePromise(of: ConsumeUpstreamResponse.self)
        Task { @Sendable in
            do {
                let response = try await Self.fetch(
                    upstreamRequest: upstreamRequest,
                    maxBodyBytes: maxBodyBytes,
                    timeouts: timeouts
                )
                promise.succeed(response)
            } catch {
                promise.fail(error)
            }
        }
        return promise.futureResult
    }

    func forwardStreamingChatCompletions(
        request upstreamRequest: ConsumeUpstreamRequest,
        on eventLoop: EventLoop,
        callbacks: ConsumeUpstreamStreamingCallbacks
    ) -> EventLoopFuture<ConsumeUpstreamStreamingResult> {
        let promise = eventLoop.makePromise(of: ConsumeUpstreamStreamingResult.self)
        Task { @Sendable in
            do {
                let response = try await Self.fetchStreaming(
                    upstreamRequest: upstreamRequest,
                    maxBodyBytes: maxBodyBytes,
                    timeouts: timeouts,
                    callbacks: callbacks
                )
                promise.succeed(response)
            } catch {
                promise.fail(error)
            }
        }
        return promise.futureResult
    }

    private static func resolveEndpoint(origin: String, timeoutNanoseconds: UInt64) async throws -> String {
        guard let host = upstreamTarget(origin: origin).host else {
            throw ConsumeStartupError(code: "local_upstream_url_rejected")
        }
        return try await resolveGlobalEndpoint(host: host, timeoutNanoseconds: timeoutNanoseconds)
    }

    static func resolveGlobalEndpoint(host: String, timeoutNanoseconds: UInt64) async throws -> String {
        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<String, Error>) in
            let gate = ContinuationGate<String>()
            let deadline = DeadlineTimer()
            @Sendable func finish(_ result: Result<String, Error>) {
                deadline.cancel()
                gate.finish(result, continuation: continuation)
            }
            let resolver = Task.detached(priority: .utility) {
                do {
                    let endpoints = try ConsumeEndpointConfig.validatedGlobalUpstreamEndpoints(host)
                    guard let endpoint = endpoints.first else {
                        throw ConsumeStartupError(code: "local_upstream_url_rejected")
                    }
                    finish(.success(endpoint))
                } catch {
                    finish(.failure(error))
                }
            }
            deadline.schedule(nanoseconds: timeoutNanoseconds) {
                resolver.cancel()
                finish(.failure(ConsumeUpstreamForwardError.preDispatchUnavailable))
            }
        }
    }

    private static func upstreamTarget(origin: String) -> (host: String?, port: Int?) {
        guard let components = URLComponents(string: origin),
              components.scheme == "https",
              components.user == nil,
              components.password == nil,
              components.query == nil,
              components.fragment == nil else {
            return (nil, nil)
        }
        return (components.host, components.port ?? 443)
    }

    static func fetchTrustedMetadata(
        url: URL,
        endpoint: String,
        timeouts: ConsumeUpstreamTimeouts
    ) async throws -> Data {
        try await performTrustedMetadataConnection(
            url: url,
            endpoint: endpoint,
            timeouts: timeouts,
            allowTestEndpoint: false,
            parametersFactory: nil
        )
    }

    #if DEBUG
    static func fetchTestTrustedMetadata(
        url: URL,
        endpoint: String,
        timeouts: ConsumeUpstreamTimeouts,
        parametersFactory: @escaping @Sendable (_ serverName: String) -> NWParameters
    ) async throws -> Data {
        try await performTrustedMetadataConnection(
            url: url,
            endpoint: endpoint,
            timeouts: timeouts,
            allowTestEndpoint: true,
            parametersFactory: parametersFactory
        )
    }
    #endif

    private static func performTrustedMetadataConnection(
        url: URL,
        endpoint: String,
        timeouts: ConsumeUpstreamTimeouts,
        allowTestEndpoint: Bool,
        parametersFactory: TrustedMetadataParametersFactory?
    ) async throws -> Data {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.scheme == "https",
              let host = components.host,
              !host.isEmpty,
              components.user == nil,
              components.password == nil,
              components.query == nil,
              components.fragment == nil,
              components.path == "/v1/rate-card" || components.path == "/v1/rate-card.sig"
        else {
            throw ConsumeTrustedPricingError(.fetchFailed)
        }
        let portValue = components.port ?? 443
        guard (1...65_535).contains(portValue),
              let port = NWEndpoint.Port(rawValue: UInt16(portValue)),
              allowTestEndpoint || ConsumeEndpointConfig.isValidatedGlobalEndpoint(endpoint) else {
            throw ConsumeTrustedPricingError(.fetchFailed)
        }
        let parameters = parametersFactory?(host) ?? tlsParameters(serverName: host)
        let connection = NWConnection(
            host: NWEndpoint.Host(endpoint),
            port: port,
            using: parameters
        )
        let queue = DispatchQueue(label: "macprovider.consume.pricing.\(UUID().uuidString)")
        connection.start(queue: queue)
        do {
            try await waitUntilReady(connection, timeoutNanoseconds: timeouts.connectNanoseconds)
            try await send(
                trustedMetadataRequestBytes(host: host, port: portValue, path: components.path),
                on: connection,
                timeoutNanoseconds: timeouts.sendNanoseconds
            )
            let limit = components.path.hasSuffix(".sig")
                ? ConsumeTrustedPricingLoader.maxSidecarBytes
                : ConsumeTrustedPricingLoader.maxRateCardBytes
            let readDeadline = trustedMetadataReadDeadline(for: timeouts)
            let response = try await readHTTPResponse(
                from: connection,
                maxBodyBytes: limit + 1,
                timeoutNanoseconds: readDeadline.timeoutNanoseconds,
                refreshDeadlineOnProgress: readDeadline.refreshOnProgress
            )
            guard ConsumeTrustedPricingLoader.responseHeadersAreBounded(response.headers),
                  (200..<300).contains(response.statusCode) else {
                throw ConsumeTrustedPricingError(.fetchFailed)
            }
            guard response.body.count <= limit else {
                throw ConsumeTrustedPricingError(
                    components.path.hasSuffix(".sig") ? .oversizedSidecar : .oversizedRateCard
                )
            }
            connection.cancel()
            return response.body
        } catch let error as ConsumeTrustedPricingError {
            connection.cancel()
            throw error
        } catch {
            connection.cancel()
            throw ConsumeTrustedPricingError(.fetchFailed)
        }
    }

    private static func fetch(
        upstreamRequest: ConsumeUpstreamRequest,
        maxBodyBytes: Int,
        timeouts: ConsumeUpstreamTimeouts,
        endpointValidator: TestEndpointValidator? = nil,
        parametersFactory: TrustedMetadataParametersFactory? = nil
    ) async throws -> ConsumeUpstreamResponse {
        guard var components = URLComponents(string: upstreamRequest.origin),
              components.scheme == "https",
              let host = components.host,
              components.user == nil,
              components.password == nil,
              components.query == nil,
              components.fragment == nil else {
            throw ConsumeStartupError(code: "local_upstream_url_rejected")
        }
        let portValue = components.port ?? 443
        guard (1...65_535).contains(portValue),
              let port = NWEndpoint.Port(rawValue: UInt16(portValue)) else {
            throw ConsumeStartupError(code: "local_upstream_url_rejected")
        }
        let endpointIsValid = endpointValidator?(upstreamRequest.endpoint)
            ?? ConsumeEndpointConfig.isValidatedGlobalEndpoint(upstreamRequest.endpoint)
        guard endpointIsValid else {
            throw ConsumeStartupError(code: "local_upstream_url_rejected")
        }
        components.path = "/v1/chat/completions"
        let connection = NWConnection(
            host: NWEndpoint.Host(upstreamRequest.endpoint),
            port: port,
            using: parametersFactory?(host) ?? tlsParameters(serverName: host)
        )
        upstreamRequest.cancellation?.setCancel {
            connection.cancel()
        }
        let queue = DispatchQueue(label: "macprovider.consume.upstream.\(UUID().uuidString)")
        connection.start(queue: queue)
        do {
            try await waitUntilReady(
                connection,
                timeoutNanoseconds: timeouts.connectNanoseconds
            )
        } catch {
            connection.cancel()
            throw ConsumeUpstreamForwardError.preDispatchUnavailable
        }
        let request = httpRequestBytes(
            host: host,
            port: portValue,
            bearerToken: upstreamRequest.bearerToken,
            body: upstreamRequest.body,
            streaming: upstreamRequest.streaming
        )
        do {
            try await send(
                request,
                on: connection,
                timeoutNanoseconds: timeouts.sendNanoseconds
            )
        } catch {
            connection.cancel()
            throw classifySendFailure(error)
        }
        do {
            let response = try await readHTTPResponse(
                from: connection,
                maxBodyBytes: maxBodyBytes,
                timeoutNanoseconds: timeouts.readNanoseconds
            )
            connection.cancel()
            return response
        } catch {
            connection.cancel()
            throw ConsumeUpstreamForwardError.dispatchedUnavailable
        }
    }

    private static func fetchStreaming(
        upstreamRequest: ConsumeUpstreamRequest,
        maxBodyBytes: Int,
        timeouts: ConsumeUpstreamTimeouts,
        callbacks: ConsumeUpstreamStreamingCallbacks,
        endpointValidator: TestEndpointValidator? = nil,
        parametersFactory: TrustedMetadataParametersFactory? = nil
    ) async throws -> ConsumeUpstreamStreamingResult {
        guard var components = URLComponents(string: upstreamRequest.origin),
              components.scheme == "https",
              let host = components.host,
              components.user == nil,
              components.password == nil,
              components.query == nil,
              components.fragment == nil else {
            throw ConsumeStartupError(code: "local_upstream_url_rejected")
        }
        let portValue = components.port ?? 443
        guard (1...65_535).contains(portValue),
              let port = NWEndpoint.Port(rawValue: UInt16(portValue)) else {
            throw ConsumeStartupError(code: "local_upstream_url_rejected")
        }
        let endpointIsValid = endpointValidator?(upstreamRequest.endpoint)
            ?? ConsumeEndpointConfig.isValidatedGlobalEndpoint(upstreamRequest.endpoint)
        guard endpointIsValid else {
            throw ConsumeStartupError(code: "local_upstream_url_rejected")
        }
        components.path = "/v1/chat/completions"
        let connection = NWConnection(
            host: NWEndpoint.Host(upstreamRequest.endpoint),
            port: port,
            using: parametersFactory?(host) ?? tlsParameters(serverName: host)
        )
        upstreamRequest.cancellation?.setCancel {
            connection.cancel()
        }
        let queue = DispatchQueue(label: "macprovider.consume.upstream.stream.\(UUID().uuidString)")
        connection.start(queue: queue)
        do {
            try await waitUntilReady(
                connection,
                timeoutNanoseconds: timeouts.connectNanoseconds
            )
        } catch {
            connection.cancel()
            throw ConsumeUpstreamForwardError.preDispatchUnavailable
        }
        let request = httpRequestBytes(
            host: host,
            port: portValue,
            bearerToken: upstreamRequest.bearerToken,
            body: upstreamRequest.body,
            streaming: true
        )
        do {
            try await send(
                request,
                on: connection,
                timeoutNanoseconds: timeouts.sendNanoseconds
            )
        } catch {
            connection.cancel()
            throw classifySendFailure(error)
        }
        do {
            let response = try await readStreamingHTTPResponse(
                from: connection,
                maxBodyBytes: maxBodyBytes,
                timeoutNanoseconds: timeouts.readNanoseconds,
                callbacks: callbacks
            )
            connection.cancel()
            return response
        } catch {
            connection.cancel()
            throw ConsumeUpstreamForwardError.dispatchedUnavailable
        }
    }

    #if DEBUG
    static func trustedMetadataTLSParametersForTesting(
        serverName: String,
        trustAnchors: [SecCertificate],
        allowLoopback: Bool
    ) -> NWParameters {
        tlsParameters(
            serverName: serverName,
            trustAnchors: trustAnchors,
            prohibitLoopback: !allowLoopback
        )
    }

    static func fetchTestChatCompletions(
        upstreamRequest: ConsumeUpstreamRequest,
        maxBodyBytes: Int,
        timeouts: ConsumeUpstreamTimeouts,
        endpointValidator: @escaping @Sendable (_ endpoint: String) -> Bool,
        parametersFactory: @escaping @Sendable (_ serverName: String) -> NWParameters
    ) async throws -> ConsumeUpstreamResponse {
        try await fetch(
            upstreamRequest: upstreamRequest,
            maxBodyBytes: maxBodyBytes,
            timeouts: timeouts,
            endpointValidator: endpointValidator,
            parametersFactory: parametersFactory
        )
    }

    static func fetchTestStreamingChatCompletions(
        upstreamRequest: ConsumeUpstreamRequest,
        maxBodyBytes: Int,
        timeouts: ConsumeUpstreamTimeouts,
        callbacks: ConsumeUpstreamStreamingCallbacks,
        endpointValidator: @escaping @Sendable (_ endpoint: String) -> Bool,
        parametersFactory: @escaping @Sendable (_ serverName: String) -> NWParameters
    ) async throws -> ConsumeUpstreamStreamingResult {
        try await fetchStreaming(
            upstreamRequest: upstreamRequest,
            maxBodyBytes: maxBodyBytes,
            timeouts: timeouts,
            callbacks: callbacks,
            endpointValidator: endpointValidator,
            parametersFactory: parametersFactory
        )
    }
    #endif

    private static func tlsParameters(
        serverName: String,
        trustAnchors: [SecCertificate] = [],
        prohibitLoopback: Bool = true
    ) -> NWParameters {
        let tls = NWProtocolTLS.Options()
        sec_protocol_options_set_tls_server_name(tls.securityProtocolOptions, serverName)
        if !trustAnchors.isEmpty {
            let anchors = trustAnchors as CFArray
            sec_protocol_options_set_verify_block(tls.securityProtocolOptions, { _, trust, complete in
                let secTrust = sec_trust_copy_ref(trust).takeRetainedValue()
                let anchorStatus = SecTrustSetAnchorCertificates(secTrust, anchors)
                let anchorOnlyStatus = SecTrustSetAnchorCertificatesOnly(secTrust, true)
                guard anchorStatus == errSecSuccess, anchorOnlyStatus == errSecSuccess else {
                    complete(false)
                    return
                }
                var error: CFError?
                complete(SecTrustEvaluateWithError(secTrust, &error))
            }, DispatchQueue(label: "macprovider.consume.pricing.trust.\(UUID().uuidString)"))
        }
        let parameters = NWParameters(tls: tls)
        parameters.prohibitExpensivePaths = true
        if prohibitLoopback {
            parameters.prohibitedInterfaceTypes = [.loopback]
        }
        return parameters
    }

    private static func waitUntilReady(_ connection: NWConnection, timeoutNanoseconds: UInt64) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let gate = ContinuationGate<Void>()
            let deadline = DeadlineTimer()
            @Sendable func finish(_ result: Result<Void, Error>) {
                deadline.cancel()
                gate.finish(result, continuation: continuation)
            }
            deadline.schedule(nanoseconds: timeoutNanoseconds) {
                connection.cancel()
                finish(.failure(ConsumeUpstreamForwardError.dispatchedUnavailable))
            }
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    finish(.success(()))
                case .failed(let error):
                    finish(.failure(error))
                case .cancelled:
                    finish(.failure(ConsumeUpstreamForwardError.preDispatchUnavailable))
                default:
                    break
                }
            }
        }
    }

    private static func send(_ data: Data, on connection: NWConnection, timeoutNanoseconds: UInt64) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let gate = ContinuationGate<Void>()
            let deadline = DeadlineTimer()
            @Sendable func finish(_ result: Result<Void, Error>) {
                deadline.cancel()
                gate.finish(result, continuation: continuation)
            }
            deadline.schedule(nanoseconds: timeoutNanoseconds) {
                connection.cancel()
                finish(.failure(ConsumeUpstreamForwardError.possiblyDispatchedUnavailable))
            }
            connection.send(content: data, completion: .contentProcessed { error in
                if let error {
                    finish(.failure(error))
                } else {
                    finish(.success(()))
                }
            })
        }
    }

    private static func classifySendFailure(_ error: Error) -> ConsumeUpstreamForwardError {
        // After submitting content, neither an error nor cancellation proves that
        // no bytes were sent. Retain exposure without claiming confirmed forwarding.
        .possiblyDispatchedUnavailable
    }

    static func sendFailureClassificationForTesting(_ error: Error) -> ConsumeUpstreamForwardError {
        classifySendFailure(error)
    }

    static func httpRequestBytesForTesting(host: String, port: Int, bearerToken: String, body: Data, streaming: Bool) -> Data {
        httpRequestBytes(host: host, port: port, bearerToken: bearerToken, body: body, streaming: streaming)
    }

    static func trustedMetadataRequestBytesForTesting(host: String, port: Int, path: String) -> Data {
        trustedMetadataRequestBytes(host: host, port: port, path: path)
    }

    static func trustedMetadataReadDeadline(for timeouts: ConsumeUpstreamTimeouts) -> ConsumeReadDeadlinePolicy {
        ConsumeReadDeadlinePolicy(
            timeoutNanoseconds: min(timeouts.readNanoseconds, trustedMetadataMaxReadNanoseconds),
            refreshOnProgress: false
        )
    }

    private static func readHTTPResponse(
        from connection: NWConnection,
        maxBodyBytes: Int,
        timeoutNanoseconds: UInt64,
        refreshDeadlineOnProgress: Bool = true
    ) async throws -> ConsumeUpstreamResponse {
        try await withCheckedThrowingContinuation { continuation in
            let state = ReceiveState()
            let gate = ContinuationGate<ConsumeUpstreamResponse>()
            let headerTerminator = Data([13, 10, 13, 10])
            let deadline = DeadlineTimer()
            @Sendable func finish(_ result: Result<ConsumeUpstreamResponse, Error>) {
                deadline.cancel()
                gate.finish(result, continuation: continuation)
            }
            deadline.schedule(nanoseconds: timeoutNanoseconds) {
                connection.cancel()
                finish(.failure(ConsumeUpstreamForwardError.dispatchedUnavailable))
            }
            @Sendable func receiveNext() {
                connection.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { data, _, isComplete, error in
                    if let error {
                        finish(.failure(error))
                        return
                    }
                    if let data, !data.isEmpty {
                        state.received.append(data)
                        if refreshDeadlineOnProgress {
                            deadline.schedule(nanoseconds: timeoutNanoseconds) {
                                connection.cancel()
                                finish(.failure(ConsumeUpstreamForwardError.dispatchedUnavailable))
                            }
                        }
                    }
                    if let headerRange = state.received.range(of: headerTerminator) {
                        let bodyStart = headerRange.upperBound
                        let rawBodyBytes = state.received.count - bodyStart
                        guard headerRange.lowerBound <= ConsumeLocalLimits.headerBytes,
                              rawBodyBytes <= maxBodyBytes + 64 * 1024 else {
                            finish(.failure(ConsumeUpstreamForwardError.dispatchedUnavailable))
                            return
                        }
                        do {
                            if let response = try parseCompleteHTTPResponseIfAvailable(
                                state.received,
                                maxBodyBytes: maxBodyBytes,
                                allowCloseDelimitedBody: isComplete
                            ) {
                                finish(.success(response))
                                return
                            }
                        } catch {
                            finish(.failure(error))
                            return
                        }
                    } else if state.received.count > ConsumeLocalLimits.headerBytes {
                        finish(.failure(ConsumeUpstreamForwardError.dispatchedUnavailable))
                        return
                    }
                    if isComplete {
                        do {
                            finish(.success(try parseHTTPResponse(state.received, maxBodyBytes: maxBodyBytes)))
                        } catch {
                            finish(.failure(error))
                        }
                    } else {
                        receiveNext()
                    }
                }
            }
            receiveNext()
        }
    }

    private static func readStreamingHTTPResponse(
        from connection: NWConnection,
        maxBodyBytes: Int,
        timeoutNanoseconds: UInt64,
        callbacks: ConsumeUpstreamStreamingCallbacks
    ) async throws -> ConsumeUpstreamStreamingResult {
        try await withCheckedThrowingContinuation { continuation in
            let state = StreamingReceiveState()
            let gate = ContinuationGate<ConsumeUpstreamStreamingResult>()
            let deadline = DeadlineTimer()
            @Sendable func finish(_ result: Result<ConsumeUpstreamStreamingResult, Error>) {
                deadline.cancel()
                gate.finish(result, continuation: continuation)
            }
            deadline.schedule(nanoseconds: timeoutNanoseconds) {
                connection.cancel()
                finish(.failure(ConsumeUpstreamForwardError.dispatchedUnavailable))
            }
            @Sendable func receiveNext() {
                connection.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { data, _, isComplete, error in
                    if let error {
                        finish(.failure(error))
                        return
                    }
                    if let data, !data.isEmpty {
                        deadline.schedule(nanoseconds: timeoutNanoseconds) {
                            connection.cancel()
                            finish(.failure(ConsumeUpstreamForwardError.dispatchedUnavailable))
                        }
                        do {
                            try processStreamingReceivedBytes(
                                data,
                                state: state,
                                maxBodyBytes: maxBodyBytes,
                                callbacks: callbacks
                            )
                        } catch {
                            finish(.failure(error))
                            return
                        }
                    }
                    if isComplete {
                        do {
                            let result = try finishStreamingResponse(
                                state: state,
                                maxBodyBytes: maxBodyBytes,
                                callbacks: callbacks
                            )
                            finish(.success(result))
                        } catch {
                            finish(.failure(error))
                        }
                    } else {
                        receiveNext()
                    }
                }
            }
            receiveNext()
        }
    }

    private static func processStreamingReceivedBytes(
        _ data: Data,
        state: StreamingReceiveState,
        maxBodyBytes: Int,
        callbacks: ConsumeUpstreamStreamingCallbacks
    ) throws {
        if state.parsedHead == nil {
            state.received.append(data)
            guard state.received.count <= ConsumeLocalLimits.headerBytes + maxBodyBytes + 64 * 1024 else {
                throw ConsumeUpstreamForwardError.dispatchedUnavailable
            }
            guard let parsedHead = try parseHTTPResponseHeadIfAvailable(state.received) else {
                guard state.received.count <= ConsumeLocalLimits.headerBytes else {
                    throw ConsumeUpstreamForwardError.dispatchedUnavailable
                }
                return
            }
            state.parsedHead = parsedHead
            let initialBody = Data(state.received[parsedHead.bodyStart...])
            state.received.removeAll(keepingCapacity: false)
            state.bodyMode = try streamingBodyMode(headers: parsedHead.headers, maxBodyBytes: maxBodyBytes)
            if parsedHead.statusCode >= 200, parsedHead.statusCode < 300 {
                let response = ConsumeUpstreamResponse(statusCode: parsedHead.statusCode, headers: parsedHead.headers, body: Data())
                let local = try ConsumeLocalHandler.streamingResponseHeadForLocalDelivery(response)
                let stagedBlocks = ConsumeStreamingEventBlockBuffer()
                if !initialBody.isEmpty {
                    let stagedCallbacks = ConsumeUpstreamStreamingCallbacks(
                        receiveHead: { _, _ in
                            throw ConsumeUpstreamForwardError.dispatchedUnavailable
                        },
                        receiveEventBlock: { block in
                            stagedBlocks.append(block)
                        }
                    )
                    try processStreamingBodyBytes(initialBody, state: state, maxBodyBytes: maxBodyBytes, callbacks: stagedCallbacks)
                }
                try callbacks.receiveHead(local.statusCode, local.headers)
                for block in stagedBlocks.blocks() {
                    try callbacks.receiveEventBlock(block)
                }
            } else {
                if !initialBody.isEmpty {
                    try processStreamingErrorBodyBytes(initialBody, state: state, maxBodyBytes: maxBodyBytes)
                }
            }
            return
        }
        if let parsedHead = state.parsedHead,
           parsedHead.statusCode >= 200,
           parsedHead.statusCode < 300 {
            try processStreamingBodyBytes(data, state: state, maxBodyBytes: maxBodyBytes, callbacks: callbacks)
        } else {
            try processStreamingErrorBodyBytes(data, state: state, maxBodyBytes: maxBodyBytes)
        }
    }

    private static func finishStreamingResponse(
        state: StreamingReceiveState,
        maxBodyBytes: Int,
        callbacks: ConsumeUpstreamStreamingCallbacks
    ) throws -> ConsumeUpstreamStreamingResult {
        guard let parsedHead = state.parsedHead else {
            throw ConsumeUpstreamForwardError.dispatchedUnavailable
        }
        if parsedHead.statusCode >= 200, parsedHead.statusCode < 300 {
            switch state.bodyMode {
            case .chunked(let decoder):
                guard decoder.isComplete else {
                    throw ConsumeUpstreamForwardError.dispatchedUnavailable
                }
            case .contentLength(let remaining):
                guard remaining == 0 else {
                    throw ConsumeUpstreamForwardError.dispatchedUnavailable
                }
            case .closeDelimited:
                break
            case .none:
                throw ConsumeUpstreamForwardError.dispatchedUnavailable
            }
            return ConsumeUpstreamStreamingResult(
                statusCode: parsedHead.statusCode,
                headers: parsedHead.headers,
                body: Data(),
                sseValidation: try state.validator.finish { block in
                    try callbacks.receiveEventBlock(block)
                }
            )
        }
        switch state.bodyMode {
        case .chunked(let decoder):
            guard decoder.isComplete else {
                throw ConsumeUpstreamForwardError.dispatchedUnavailable
            }
        case .contentLength(let remaining):
            guard remaining == 0 else {
                throw ConsumeUpstreamForwardError.dispatchedUnavailable
            }
        case .closeDelimited:
            break
        case .none:
            throw ConsumeUpstreamForwardError.dispatchedUnavailable
        }
        guard let response = try parseCompleteHTTPResponseIfAvailable(
            serializedHTTPResponse(statusCode: parsedHead.statusCode, headers: parsedHead.headers, body: state.errorBody),
            maxBodyBytes: maxBodyBytes,
            allowCloseDelimitedBody: true
        ) else {
            return ConsumeUpstreamStreamingResult(
                statusCode: parsedHead.statusCode,
                headers: parsedHead.headers,
                body: state.errorBody,
                sseValidation: nil
            )
        }
        return ConsumeUpstreamStreamingResult(
            statusCode: response.statusCode,
            headers: response.headers,
            body: response.body,
            sseValidation: nil
        )
    }

    private static func processStreamingBodyBytes(
        _ data: Data,
        state: StreamingReceiveState,
        maxBodyBytes: Int,
        callbacks: ConsumeUpstreamStreamingCallbacks
    ) throws {
        guard let mode = state.bodyMode else {
            throw ConsumeUpstreamForwardError.dispatchedUnavailable
        }
        switch mode {
        case .chunked(let decoder):
            try decoder.append(data) { bodyPart in
                try appendStreamingDecodedBody(bodyPart, state: state, maxBodyBytes: maxBodyBytes, callbacks: callbacks)
            }
        case .contentLength(let remaining):
            guard data.count <= remaining else {
                throw ConsumeUpstreamForwardError.dispatchedUnavailable
            }
            try appendStreamingDecodedBody(data, state: state, maxBodyBytes: maxBodyBytes, callbacks: callbacks)
            state.bodyMode = .contentLength(remaining: remaining - data.count)
        case .closeDelimited:
            try appendStreamingDecodedBody(data, state: state, maxBodyBytes: maxBodyBytes, callbacks: callbacks)
        }
    }

    private static func appendStreamingDecodedBody(
        _ data: Data,
        state: StreamingReceiveState,
        maxBodyBytes: Int,
        callbacks: ConsumeUpstreamStreamingCallbacks
    ) throws {
        guard state.decodedBodyBytes <= maxBodyBytes - data.count else {
            throw ConsumeUpstreamForwardError.dispatchedUnavailable
        }
        state.decodedBodyBytes += data.count
        try state.validator.receive(data) { block in
            try callbacks.receiveEventBlock(block)
        }
    }

    private static func processStreamingErrorBodyBytes(
        _ data: Data,
        state: StreamingReceiveState,
        maxBodyBytes: Int
    ) throws {
        guard let mode = state.bodyMode else {
            throw ConsumeUpstreamForwardError.dispatchedUnavailable
        }
        switch mode {
        case .chunked(let decoder):
            try decoder.append(data) { bodyPart in
                try appendStreamingErrorBody(bodyPart, state: state, maxBodyBytes: maxBodyBytes)
            }
        case .contentLength(let remaining):
            guard data.count <= remaining else {
                throw ConsumeUpstreamForwardError.dispatchedUnavailable
            }
            try appendStreamingErrorBody(data, state: state, maxBodyBytes: maxBodyBytes)
            state.bodyMode = .contentLength(remaining: remaining - data.count)
        case .closeDelimited:
            try appendStreamingErrorBody(data, state: state, maxBodyBytes: maxBodyBytes)
        }
    }

    private static func appendStreamingErrorBody(
        _ data: Data,
        state: StreamingReceiveState,
        maxBodyBytes: Int
    ) throws {
        guard state.errorBody.count <= maxBodyBytes - data.count else {
            throw ConsumeUpstreamForwardError.dispatchedUnavailable
        }
        state.errorBody.append(data)
    }

    private static func streamingBodyMode(headers: [(String, String)], maxBodyBytes: Int) throws -> StreamingBodyMode {
        let usesChunkedTransfer = try chunkedTransferEncoding(headers)
        let declaredContentLength = try contentLength(headers)
        guard !usesChunkedTransfer || declaredContentLength == nil else {
            throw ConsumeUpstreamForwardError.dispatchedUnavailable
        }
        if usesChunkedTransfer {
            return .chunked(ConsumeChunkedBodyDecoder(maxBodyBytes: maxBodyBytes))
        }
        if let declaredContentLength {
            guard declaredContentLength <= maxBodyBytes else {
                throw ConsumeUpstreamForwardError.dispatchedUnavailable
            }
            return .contentLength(remaining: declaredContentLength)
        }
        return .closeDelimited
    }

    private static func parseHTTPResponseHeadIfAvailable(
        _ data: Data
    ) throws -> (statusCode: Int, headers: [(String, String)], bodyStart: Int)? {
        let headerTerminator = Data([13, 10, 13, 10])
        guard let headerRange = data.range(of: headerTerminator),
              let headerText = String(data: data[..<headerRange.lowerBound], encoding: .isoLatin1) else {
            return nil
        }
        guard headerRange.lowerBound <= ConsumeLocalLimits.headerBytes else {
            throw ConsumeUpstreamForwardError.dispatchedUnavailable
        }
        let lines = headerText.components(separatedBy: "\r\n")
        guard let statusLine = lines.first else {
            throw ConsumeUpstreamForwardError.dispatchedUnavailable
        }
        let statusParts = statusLine.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
        guard statusParts.count >= 2,
              statusParts[0].hasPrefix("HTTP/"),
              let statusCode = Int(statusParts[1]),
              (200...599).contains(statusCode) else {
            throw ConsumeUpstreamForwardError.dispatchedUnavailable
        }
        var headers: [(String, String)] = []
        var headerBytes = 0
        for line in lines.dropFirst() {
            guard !line.isEmpty, let colon = line.firstIndex(of: ":") else {
                throw ConsumeUpstreamForwardError.dispatchedUnavailable
            }
            let name = trimHTTPOptionalWhitespace(line[..<colon])
            let value = trimHTTPOptionalWhitespace(line[line.index(after: colon)...])
            guard validHTTPHeaderName(name),
                  validHTTPHeaderValue(value) else {
                throw ConsumeUpstreamForwardError.dispatchedUnavailable
            }
            headerBytes += name.utf8.count + value.utf8.count + 4
            guard headers.count < ConsumeLocalLimits.headerCount,
                  headerBytes <= ConsumeLocalLimits.headerBytes else {
                throw ConsumeUpstreamForwardError.dispatchedUnavailable
            }
            headers.append((name, value))
        }
        return (statusCode, headers, headerRange.upperBound)
    }

    private static func serializedHTTPResponse(statusCode: Int, headers: [(String, String)], body: Data) -> Data {
        var data = Data("HTTP/1.1 \(statusCode) X\r\n".utf8)
        for (name, value) in headers {
            if name.caseInsensitiveCompare("transfer-encoding") == .orderedSame ||
                name.caseInsensitiveCompare("content-length") == .orderedSame {
                continue
            }
            data.append(Data("\(name): \(value)\r\n".utf8))
        }
        data.append(Data("Content-Length: \(body.count)\r\n\r\n".utf8))
        data.append(body)
        return data
    }

    private static func parseHTTPResponse(_ data: Data, maxBodyBytes: Int) throws -> ConsumeUpstreamResponse {
        guard let response = try parseCompleteHTTPResponseIfAvailable(
            data,
            maxBodyBytes: maxBodyBytes,
            allowCloseDelimitedBody: true
        ) else {
            throw ConsumeUpstreamForwardError.dispatchedUnavailable
        }
        return response
    }

    static func parseCompleteHTTPResponseForTesting(
        _ data: Data,
        maxBodyBytes: Int,
        allowCloseDelimitedBody: Bool
    ) throws -> ConsumeUpstreamResponse? {
        try parseCompleteHTTPResponseIfAvailable(
            data,
            maxBodyBytes: maxBodyBytes,
            allowCloseDelimitedBody: allowCloseDelimitedBody
        )
    }

    static func parseStreamingHTTPResponseForTesting(
        _ chunks: [Data],
        maxBodyBytes: Int
    ) throws -> (result: ConsumeUpstreamStreamingResult, heads: [(Int, [(String, String)])], eventBlocks: [Data]) {
        let outcome = parseStreamingHTTPResponseOutcomeForTesting(chunks, maxBodyBytes: maxBodyBytes)
        return (try outcome.result.get(), outcome.heads, outcome.eventBlocks)
    }

    static func parseStreamingHTTPResponseOutcomeForTesting(
        _ chunks: [Data],
        maxBodyBytes: Int
    ) -> (result: Result<ConsumeUpstreamStreamingResult, Error>, heads: [(Int, [(String, String)])], eventBlocks: [Data]) {
        let state = StreamingReceiveState()
        let recorder = ConsumeStreamingParserTestRecorder()
        let callbacks = ConsumeUpstreamStreamingCallbacks(
            receiveHead: { statusCode, headers in
                recorder.appendHead(statusCode, headers)
            },
            receiveEventBlock: { block in
                recorder.appendBlock(block)
            }
        )
        do {
            for chunk in chunks {
                try processStreamingReceivedBytes(
                    chunk,
                    state: state,
                    maxBodyBytes: maxBodyBytes,
                    callbacks: callbacks
                )
            }
            let result = try finishStreamingResponse(
                state: state,
                maxBodyBytes: maxBodyBytes,
                callbacks: callbacks
            )
            return (.success(result), recorder.heads(), recorder.blocks())
        } catch {
            return (.failure(error), recorder.heads(), recorder.blocks())
        }
    }

    private static func parseCompleteHTTPResponseIfAvailable(
        _ data: Data,
        maxBodyBytes: Int,
        allowCloseDelimitedBody: Bool
    ) throws -> ConsumeUpstreamResponse? {
        let headerTerminator = Data([13, 10, 13, 10])
        guard let headerRange = data.range(of: headerTerminator),
              let headerText = String(data: data[..<headerRange.lowerBound], encoding: .isoLatin1) else {
            return nil
        }
        let lines = headerText.components(separatedBy: "\r\n")
        guard let statusLine = lines.first else {
            throw ConsumeUpstreamForwardError.dispatchedUnavailable
        }
        let statusParts = statusLine.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
        guard statusParts.count >= 2,
              statusParts[0].hasPrefix("HTTP/"),
              let statusCode = Int(statusParts[1]),
              (200...599).contains(statusCode) else {
            throw ConsumeUpstreamForwardError.dispatchedUnavailable
        }
        var headers: [(String, String)] = []
        var headerBytes = 0
        for line in lines.dropFirst() {
            guard !line.isEmpty, let colon = line.firstIndex(of: ":") else {
                throw ConsumeUpstreamForwardError.dispatchedUnavailable
            }
            let name = trimHTTPOptionalWhitespace(line[..<colon])
            let value = trimHTTPOptionalWhitespace(line[line.index(after: colon)...])
            guard validHTTPHeaderName(name),
                  validHTTPHeaderValue(value) else {
                throw ConsumeUpstreamForwardError.dispatchedUnavailable
            }
            headerBytes += name.utf8.count + value.utf8.count + 4
            guard headers.count < ConsumeLocalLimits.headerCount,
                  headerBytes <= ConsumeLocalLimits.headerBytes else {
                throw ConsumeUpstreamForwardError.dispatchedUnavailable
            }
            headers.append((name, value))
        }
        let rawBody = data[headerRange.upperBound...]
        let body: Data
        let usesChunkedTransfer = try chunkedTransferEncoding(headers)
        let declaredContentLength = try contentLength(headers)
        guard !usesChunkedTransfer || declaredContentLength == nil else {
            throw ConsumeUpstreamForwardError.dispatchedUnavailable
        }
        if usesChunkedTransfer {
            guard let decoded = try decodeCompleteChunkedBodyIfAvailable(Data(rawBody), maxBodyBytes: maxBodyBytes) else {
                return nil
            }
            body = decoded
        } else if let contentLength = declaredContentLength {
            guard contentLength <= maxBodyBytes else {
                throw ConsumeUpstreamForwardError.dispatchedUnavailable
            }
            guard rawBody.count >= contentLength else {
                return nil
            }
            guard rawBody.count == contentLength else {
                throw ConsumeUpstreamForwardError.dispatchedUnavailable
            }
            body = Data(rawBody)
        } else {
            guard allowCloseDelimitedBody else {
                return nil
            }
            body = Data(rawBody)
        }
        guard body.count <= maxBodyBytes else {
            throw ConsumeUpstreamForwardError.dispatchedUnavailable
        }
        return ConsumeUpstreamResponse(statusCode: statusCode, headers: headers, body: body)
    }

    private static func validHTTPHeaderName(_ name: String) -> Bool {
        guard !name.isEmpty else { return false }
        for byte in name.utf8 {
            switch byte {
            case 0x21, 0x23...0x27, 0x2a, 0x2b, 0x2d, 0x2e, 0x30...0x39, 0x41...0x5a, 0x5e...0x7a, 0x7c, 0x7e:
                continue
            default:
                return false
            }
        }
        return true
    }

    private static func validHTTPHeaderValue(_ value: String) -> Bool {
        for byte in value.utf8 {
            guard byte == 0x09 || (byte >= 0x20 && byte != 0x7f) else {
                return false
            }
        }
        return true
    }

    fileprivate static func trimHTTPOptionalWhitespace(_ value: Substring) -> String {
        var start = value.startIndex
        var end = value.endIndex
        while start < end, value[start] == " " || value[start] == "\t" {
            start = value.index(after: start)
        }
        while start < end {
            let previous = value.index(before: end)
            guard value[previous] == " " || value[previous] == "\t" else { break }
            end = previous
        }
        return String(value[start..<end])
    }

    private static func chunkedTransferEncoding(_ headers: [(String, String)]) throws -> Bool {
        let tokens = headers
            .filter { name, _ in name.caseInsensitiveCompare("transfer-encoding") == .orderedSame }
            .flatMap { _, value in
                value.split(separator: ",", omittingEmptySubsequences: false)
                    .map { trimHTTPOptionalWhitespace($0).lowercased() }
            }
        guard tokens.allSatisfy({ !$0.isEmpty }) else {
            throw ConsumeUpstreamForwardError.dispatchedUnavailable
        }
        guard tokens.isEmpty || tokens == ["chunked"] else {
            throw ConsumeUpstreamForwardError.dispatchedUnavailable
        }
        return !tokens.isEmpty
    }

    private static func contentLength(_ headers: [(String, String)]) throws -> Int? {
        let values = headers.compactMap { name, value -> String? in
            guard name.caseInsensitiveCompare("content-length") == .orderedSame else { return nil }
            return trimHTTPOptionalWhitespace(value[...])
        }
        guard values.count <= 1 else {
            throw ConsumeUpstreamForwardError.dispatchedUnavailable
        }
        guard let value = values.first else {
            return nil
        }
        guard value.range(of: #"^[0-9]+$"#, options: .regularExpression) != nil,
              !value.contains(","),
              let length = Int(value) else {
            throw ConsumeUpstreamForwardError.dispatchedUnavailable
        }
        return length
    }

    private static func decodeCompleteChunkedBodyIfAvailable(_ data: Data, maxBodyBytes: Int) throws -> Data? {
        var index = data.startIndex
        var decoded = Data()
        while true {
            guard let lineRange = data[index...].range(of: Data([13, 10])) else {
                return nil
            }
            let line = data[index..<lineRange.lowerBound]
            guard let lineText = String(data: line, encoding: .ascii) else {
                throw ConsumeUpstreamForwardError.dispatchedUnavailable
            }
            let sizeText = lineText.split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false).first ?? ""
            guard let chunkSize = Int(trimHTTPOptionalWhitespace(sizeText[...]), radix: 16),
                  chunkSize >= 0 else {
                throw ConsumeUpstreamForwardError.dispatchedUnavailable
            }
            index = lineRange.upperBound
            if chunkSize == 0 {
                guard data.distance(from: index, to: data.endIndex) >= 2 else {
                    return nil
                }
                guard data[index] == 13,
                      data[data.index(after: index)] == 10,
                      data.index(index, offsetBy: 2) == data.endIndex else {
                    throw ConsumeUpstreamForwardError.dispatchedUnavailable
                }
                return decoded
            }
            guard chunkSize <= maxBodyBytes - decoded.count else {
                throw ConsumeUpstreamForwardError.dispatchedUnavailable
            }
            let available = data.distance(from: index, to: data.endIndex)
            guard chunkSize <= available,
                  available - chunkSize >= 2 else {
                return nil
            }
            decoded.append(data[index..<data.index(index, offsetBy: chunkSize)])
            guard decoded.count <= maxBodyBytes else {
                throw ConsumeUpstreamForwardError.dispatchedUnavailable
            }
            index = data.index(index, offsetBy: chunkSize)
            guard data[index] == 13,
                  data[data.index(after: index)] == 10 else {
                throw ConsumeUpstreamForwardError.dispatchedUnavailable
            }
            index = data.index(index, offsetBy: 2)
        }
    }

    private static func httpRequestBytes(host: String, port: Int, bearerToken: String, body: Data, streaming: Bool) -> Data {
        let hostHeader = host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
        let authority = port == 443 ? hostHeader : "\(hostHeader):\(port)"
        var request = Data()
        request.append(Data("POST /v1/chat/completions HTTP/1.1\r\n".utf8))
        request.append(Data("Host: \(authority)\r\n".utf8))
        request.append(Data("Authorization: Bearer \(bearerToken)\r\n".utf8))
        request.append(Data("Content-Type: application/json\r\n".utf8))
        request.append(Data("Accept: \(streaming ? "text/event-stream" : "application/json")\r\n".utf8))
        request.append(Data("Accept-Encoding: identity\r\n".utf8))
        request.append(Data("Connection: close\r\n".utf8))
        request.append(Data("Content-Length: \(body.count)\r\n\r\n".utf8))
        request.append(body)
        return request
    }

    private static func trustedMetadataRequestBytes(host: String, port: Int, path: String) -> Data {
        let hostHeader = host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
        let authority = port == 443 ? hostHeader : "\(hostHeader):\(port)"
        return Data(([
            "GET \(path) HTTP/1.1",
            "Host: \(authority)",
            "Accept: application/json",
            "Accept-Encoding: identity",
            "Connection: close",
            "",
            "",
        ].joined(separator: "\r\n")).utf8)
    }
}

final class ConsumePricingAdmissionGate: @unchecked Sendable {
    private let lock = NSLock()
    private var estimateExceeded = false

    func isEstimateExceeded() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return estimateExceeded
    }

    func stopForEstimateExceeded() {
        lock.lock()
        estimateExceeded = true
        lock.unlock()
    }
}

private final class ConsumeNIOContextBox: @unchecked Sendable {
    let context: ChannelHandlerContext

    init(_ context: ChannelHandlerContext) {
        self.context = context
    }
}

private final class ConsumeStreamingCallbackResultBox: @unchecked Sendable {
    private let lock = NSLock()
    private var error: Error?

    func store(_ error: Error?) {
        lock.lock()
        self.error = error
        lock.unlock()
    }

    func load() -> Error? {
        lock.lock()
        defer { lock.unlock() }
        return error
    }
}

private final class ConsumeStreamingEventBlockBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var receivedBlocks: [Data] = []

    func append(_ block: Data) {
        lock.lock()
        receivedBlocks.append(block)
        lock.unlock()
    }

    func blocks() -> [Data] {
        lock.lock()
        defer { lock.unlock() }
        return receivedBlocks
    }
}

private final class ConsumeStreamingParserTestRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var receivedHeads: [(Int, [(String, String)])] = []
    private var receivedBlocks: [Data] = []

    func appendHead(_ statusCode: Int, _ headers: [(String, String)]) {
        lock.lock()
        receivedHeads.append((statusCode, headers))
        lock.unlock()
    }

    func appendBlock(_ block: Data) {
        lock.lock()
        receivedBlocks.append(block)
        lock.unlock()
    }

    func heads() -> [(Int, [(String, String)])] {
        lock.lock()
        defer { lock.unlock() }
        return receivedHeads
    }

    func blocks() -> [Data] {
        lock.lock()
        defer { lock.unlock() }
        return receivedBlocks
    }
}

struct ConsumeBudgetLedgerSummary: Equatable {
    static let empty = ConsumeBudgetLedgerSummary(
        reserved: .zero,
        settled: .zero,
        held: .zero,
        released: .zero,
        estimateExceeded: .zero,
        heldReservationCount: 0
    )

    let reserved: ConsumeMicroUSD
    let settled: ConsumeMicroUSD
    let held: ConsumeMicroUSD
    let released: ConsumeMicroUSD
    let estimateExceeded: ConsumeMicroUSD
    let heldReservationCount: Int

    func committedExposure() throws -> ConsumeMicroUSD {
        try settled + held + reserved + estimateExceeded
    }
}

enum ConsumeBudgetAdmissionResult: Equatable {
    case held(ConsumeMicroUSD)
    case reserved(reservationID: String, amount: ConsumeMicroUSD)
    case budgetExceeded
    case requestCapExceeded
}

final class ConsumeBudgetLedger: @unchecked Sendable {
    static let schemaVersion = "local_consumer_endpoint.ledger.v1"
    static let phase3ALegacySchemaVersion = "local_consumer_endpoint.ledger.phase3a.v1"

    let url: URL
    let lockURL: URL
    let pathClass: String
    private let parentURL: URL
    private let parentFD: Int32
    private let parentIdentity: LedgerFileIdentity
    private let parentChain: [LedgerPathIdentity]
    private let lockFD: Int32
    private let lockIdentity: LedgerFileIdentity
    private let ledgerFD: Int32
    private let ledgerIdentity: LedgerFileIdentity
    private let lock = NSLock()
    private var ledgerHealthy = true

    private init(
        url: URL,
        lockURL: URL,
        pathClass: String,
        parentURL: URL,
        parentFD: Int32,
        parentIdentity: LedgerFileIdentity,
        parentChain: [LedgerPathIdentity],
        lockFD: Int32,
        lockIdentity: LedgerFileIdentity,
        ledgerFD: Int32,
        ledgerIdentity: LedgerFileIdentity
    ) {
        self.url = url
        self.lockURL = lockURL
        self.pathClass = pathClass
        self.parentURL = parentURL
        self.parentFD = parentFD
        self.parentIdentity = parentIdentity
        self.parentChain = parentChain
        self.lockFD = lockFD
        self.lockIdentity = lockIdentity
        self.ledgerFD = ledgerFD
        self.ledgerIdentity = ledgerIdentity
    }

    deinit {
        close(ledgerFD)
        _ = flock(lockFD, LOCK_UN)
        close(lockFD)
        close(parentFD)
    }

    static func open(
        ledgerPath: String,
        homeDirectory: URL,
        startupDirectory: URL
    ) throws -> ConsumeBudgetLedger {
        let resolved = try resolve(ledgerPath: ledgerPath, homeDirectory: homeDirectory, startupDirectory: startupDirectory)
        let parentURL = resolved.url.deletingLastPathComponent()
        let parent = try openPrivateDirectoryPath(parentURL)
        let parentFD = parent.fd
        var parentFDTransferred = false
        defer {
            if !parentFDTransferred {
                close(parentFD)
            }
        }
        let parentIdentity = parent.identity
        let parentChain = parent.chain
        let lockURL = URL(fileURLWithPath: resolved.url.path + ".lock")
        let ledgerName = resolved.url.lastPathComponent
        let lockName = ledgerName + ".lock"
        let lockFD = try openPrivateStateFileAt(parentFD: parentFD, name: lockName, accessFlags: O_RDWR | O_CLOEXEC | O_NOFOLLOW)
        var lockFDTransferred = false
        var lockAcquired = false
        defer {
            if !lockFDTransferred {
                if lockAcquired {
                    _ = flock(lockFD, LOCK_UN)
                }
                close(lockFD)
            }
        }
        var flockResult: Int32
        repeat {
            flockResult = flock(lockFD, LOCK_EX | LOCK_NB)
        } while flockResult != 0 && errno == EINTR
        guard flockResult == 0 else {
            throw ConsumeBudgetError(code: "local_budget_ledger_unavailable")
        }
        lockAcquired = true
        guard privateRegularFile(lockFD),
              (try? !ConsumeACL.hasExtendedACLEntry(fd: lockFD)) == true,
              (try? verifyLocalFilesystem(fd: lockFD)) != nil else {
            throw ConsumeBudgetError(code: "local_budget_ledger_unavailable")
        }
        let lockIdentity = try ledgerFileIdentity(fd: lockFD)
        let ledgerFD = try openPrivateStateFileAt(
            parentFD: parentFD,
            name: ledgerName,
            accessFlags: O_RDWR | O_APPEND | O_CLOEXEC | O_NOFOLLOW
        )
        var ledgerFDTransferred = false
        defer {
            if !ledgerFDTransferred {
                close(ledgerFD)
            }
        }
        guard privateRegularFile(ledgerFD),
              (try? !ConsumeACL.hasExtendedACLEntry(fd: ledgerFD)) == true,
              (try? verifyLocalFilesystem(fd: ledgerFD)) != nil else {
            throw ConsumeBudgetError(code: "local_budget_ledger_unavailable")
        }
        let identity = try ledgerFileIdentity(fd: ledgerFD)
        guard identity.device == lockIdentity.device else {
            throw ConsumeBudgetError(code: "local_budget_ledger_unavailable")
        }
        parentFDTransferred = true
        lockFDTransferred = true
        ledgerFDTransferred = true
        return ConsumeBudgetLedger(
            url: resolved.url,
            lockURL: lockURL,
            pathClass: resolved.pathClass,
            parentURL: parentURL,
            parentFD: parentFD,
            parentIdentity: parentIdentity,
            parentChain: parentChain,
            lockFD: lockFD,
            lockIdentity: lockIdentity,
            ledgerFD: ledgerFD,
            ledgerIdentity: identity
        )
    }

    static func resolve(ledgerPath: String, homeDirectory: URL, startupDirectory: URL) throws -> (url: URL, pathClass: String) {
        let trimmed = ledgerPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw ConsumeBudgetError(code: "local_budget_flag_rejected")
        }
        if trimmed == "default" {
            return (
                homeDirectory.appendingPathComponent("Library/Application Support/macprovider/consume/ledgers/default.jsonl"),
                "default_user_state"
            )
        }
        if NSString(string: trimmed).isAbsolutePath {
            return (URL(fileURLWithPath: trimmed).standardizedFileURL, "explicit_absolute")
        }
        return (startupDirectory.appendingPathComponent(trimmed).standardizedFileURL, "explicit_relative")
    }

    func reserve(
        runID: String,
        amount: ConsumeMicroUSD,
        reason: String,
        unpricedOverride: Bool = false,
        noBudget: Bool = false
    ) throws -> String {
        lock.lock()
        defer { lock.unlock() }
        try requireHealthyUnlocked()
        return try reserveUnlocked(
            runID: runID,
            amount: amount,
            reason: reason,
            unpricedOverride: unpricedOverride,
            noBudget: noBudget
        )
    }

    private func reserveUnlocked(
        runID: String,
        amount: ConsumeMicroUSD,
        reason: String,
        unpricedOverride: Bool = false,
        noBudget: Bool = false
    ) throws -> String {
        let reservationID = try Self.randomReservationID()
        try appendRowUnlocked([
            "schema_version": Self.schemaVersion,
            "transition": "reserved",
            "state": "reserved",
            "run_id": runID,
            "reservation_id": reservationID,
            "admission_estimate_micro_usd": "\(amount.rawValue)",
            "unpriced_override": unpricedOverride,
            "no_budget": noBudget,
            "reason": reason,
            "created_at": ConsumeEndpointStatus.iso8601(Date()),
        ])
        return reservationID
    }

    func hold(runID: String, reservationID: String, amount: ConsumeMicroUSD, reason: String) throws {
        lock.lock()
        defer { lock.unlock() }
        try requireHealthyUnlocked()
        try holdUnlocked(runID: runID, reservationID: reservationID, amount: amount, reason: reason)
    }

    private func holdUnlocked(runID: String, reservationID: String, amount: ConsumeMicroUSD, reason: String) throws {
        try appendRowUnlocked([
            "schema_version": Self.schemaVersion,
            "transition": "held",
            "state": "held",
            "run_id": runID,
            "reservation_id": reservationID,
            "admission_estimate_micro_usd": "\(amount.rawValue)",
            "reason": reason,
            "created_at": ConsumeEndpointStatus.iso8601(Date()),
        ])
    }

    func reserveAndHoldUnpricedRemaining(
        runID: String,
        budget: ConsumeMicroUSD,
        maxRequest: ConsumeMicroUSD?
    ) throws -> ConsumeBudgetAdmissionResult {
        lock.lock()
        defer { lock.unlock() }
        try requireHealthyUnlocked()
        let summary = try summaryUnlocked()
        let committed = try summary.committedExposure()
        let remaining = budget - committed
        guard remaining > .zero else {
            return .budgetExceeded
        }
        if let maxRequest, remaining > maxRequest {
            return .requestCapExceeded
        }
        let reservationID = try reserveUnlocked(
            runID: runID,
            amount: remaining,
            reason: "unpriced_proxy_deferred",
            unpricedOverride: true
        )
        try holdUnlocked(
            runID: runID,
            reservationID: reservationID,
            amount: remaining,
            reason: "upstream_proxy_not_implemented"
        )
        return .held(remaining)
    }

    func previewUnpricedRemaining(
        budget: ConsumeMicroUSD,
        maxRequest: ConsumeMicroUSD?
    ) throws -> ConsumeBudgetAdmissionResult {
        lock.lock()
        defer { lock.unlock() }
        try requireHealthyUnlocked()
        let summary = try summaryUnlocked()
        let committed = try summary.committedExposure()
        let remaining = budget - committed
        guard remaining > .zero else {
            return .budgetExceeded
        }
        if let maxRequest, remaining > maxRequest {
            return .requestCapExceeded
        }
        return .held(remaining)
    }

    func previewPricedEstimateForForwarding(
        budget: ConsumeMicroUSD,
        estimate: ConsumeMicroUSD,
        maxRequest: ConsumeMicroUSD?
    ) throws -> ConsumeBudgetAdmissionResult {
        lock.lock()
        defer { lock.unlock() }
        try requireHealthyUnlocked()
        guard estimate > .zero else {
            return .requestCapExceeded
        }
        if let maxRequest, estimate > maxRequest {
            return .requestCapExceeded
        }
        let summary = try summaryUnlocked()
        let committed = try summary.committedExposure()
        let remaining = budget - committed
        guard estimate <= remaining else {
            return .budgetExceeded
        }
        return .held(estimate)
    }

    func reserveAndHoldPricedEstimate(
        runID: String,
        budget: ConsumeMicroUSD,
        estimate: ConsumeMicroUSD,
        maxRequest: ConsumeMicroUSD?
    ) throws -> ConsumeBudgetAdmissionResult {
        lock.lock()
        defer { lock.unlock() }
        try requireHealthyUnlocked()
        guard estimate > .zero else {
            return .requestCapExceeded
        }
        if let maxRequest, estimate > maxRequest {
            return .requestCapExceeded
        }
        let summary = try summaryUnlocked()
        let committed = try summary.committedExposure()
        let remaining = budget - committed
        guard estimate <= remaining else {
            return .budgetExceeded
        }
        let reservationID = try reserveUnlocked(
            runID: runID,
            amount: estimate,
            reason: "priced_proxy_deferred"
        )
        try holdUnlocked(
            runID: runID,
            reservationID: reservationID,
            amount: estimate,
            reason: "upstream_proxy_not_implemented"
        )
        return .held(estimate)
    }

    func reservePricedEstimateForForwarding(
        runID: String,
        budget: ConsumeMicroUSD,
        estimate: ConsumeMicroUSD,
        maxRequest: ConsumeMicroUSD?
    ) throws -> ConsumeBudgetAdmissionResult {
        lock.lock()
        defer { lock.unlock() }
        try requireHealthyUnlocked()
        guard estimate > .zero else {
            return .requestCapExceeded
        }
        if let maxRequest, estimate > maxRequest {
            return .requestCapExceeded
        }
        let summary = try summaryUnlocked()
        let committed = try summary.committedExposure()
        let remaining = budget - committed
        guard estimate <= remaining else {
            return .budgetExceeded
        }
        let reservationID = try reserveUnlocked(
            runID: runID,
            amount: estimate,
            reason: "priced_proxy_forwarding"
        )
        return .reserved(reservationID: reservationID, amount: estimate)
    }

    func reserveNoBudgetEstimateForForwarding(
        runID: String,
        estimate: ConsumeMicroUSD,
        maxRequest: ConsumeMicroUSD?
    ) throws -> ConsumeBudgetAdmissionResult {
        lock.lock()
        defer { lock.unlock() }
        try requireHealthyUnlocked()
        guard estimate > .zero else {
            return .requestCapExceeded
        }
        if let maxRequest, estimate > maxRequest {
            return .requestCapExceeded
        }
        let reservationID = try reserveUnlocked(
            runID: runID,
            amount: estimate,
            reason: "no_budget_proxy_forwarding",
            noBudget: true
        )
        return .reserved(reservationID: reservationID, amount: estimate)
    }

    func settle(
        runID: String,
        reservationID: String,
        reservedAmount: ConsumeMicroUSD,
        settledAmount: ConsumeMicroUSD,
        reason: String
    ) throws {
        lock.lock()
        defer { lock.unlock() }
        try requireHealthyUnlocked()
        try appendRowUnlocked([
            "schema_version": Self.schemaVersion,
            "transition": "settled",
            "state": "settled",
            "run_id": runID,
            "reservation_id": reservationID,
            "admission_estimate_micro_usd": "\(reservedAmount.rawValue)",
            "settled_exposure_micro_usd": "\(settledAmount.rawValue)",
            "reason": reason,
            "created_at": ConsumeEndpointStatus.iso8601(Date()),
        ])
    }

    func estimateExceeded(
        runID: String,
        reservationID: String,
        reservedAmount: ConsumeMicroUSD,
        settledAmount: ConsumeMicroUSD,
        reason: String
    ) throws {
        lock.lock()
        defer { lock.unlock() }
        try requireHealthyUnlocked()
        try appendRowUnlocked([
            "schema_version": Self.schemaVersion,
            "transition": "estimate_exceeded",
            "state": "estimate_exceeded",
            "run_id": runID,
            "reservation_id": reservationID,
            "admission_estimate_micro_usd": "\(reservedAmount.rawValue)",
            "settled_exposure_micro_usd": "\(settledAmount.rawValue)",
            "reason": reason,
            "created_at": ConsumeEndpointStatus.iso8601(Date()),
        ])
    }

    func markHeldReservationsForRestart(excludingRunID: String) throws {
        lock.lock()
        defer { lock.unlock() }
        try requireHealthyUnlocked()
        let states = try reservationStatesUnlocked()
        for state in states.values where state.state == "reserved" && state.runID != excludingRunID {
            try holdUnlocked(runID: state.runID, reservationID: state.reservationID, amount: state.amount, reason: "restart_recovery")
        }
    }

    func releaseHeld(runID: String) throws -> Int {
        lock.lock()
        defer { lock.unlock() }
        try requireHealthyUnlocked()
        let states = try reservationStatesUnlocked()
        var released = 0
        for state in states.values where state.runID == runID && state.state == "held" {
            try appendRowUnlocked([
                "schema_version": Self.schemaVersion,
                "transition": "released",
                "state": "released",
                "run_id": state.runID,
                "reservation_id": state.reservationID,
                "admission_estimate_micro_usd": "\(state.amount.rawValue)",
                "reason": "operator_release_held",
                "created_at": ConsumeEndpointStatus.iso8601(Date()),
            ])
            released += 1
        }
        return released
    }

    func summary() throws -> ConsumeBudgetLedgerSummary {
        lock.lock()
        defer { lock.unlock() }
        try requireHealthyUnlocked()
        return try summaryUnlocked()
    }

    private func summaryUnlocked() throws -> ConsumeBudgetLedgerSummary {
        let states = try reservationStatesUnlocked()
        var reserved = ConsumeMicroUSD.zero
        var settled = ConsumeMicroUSD.zero
        var held = ConsumeMicroUSD.zero
        var released = ConsumeMicroUSD.zero
        var estimateExceeded = ConsumeMicroUSD.zero
        var heldCount = 0
        for state in states.values {
            switch state.state {
            case "reserved":
                reserved = try reserved + state.amount
            case "settled":
                settled = try settled + (state.settledAmount ?? state.amount)
            case "held":
                held = try held + state.amount
                heldCount += 1
            case "released":
                released = try released + state.amount
            case "estimate_exceeded":
                estimateExceeded = try estimateExceeded + (state.settledAmount ?? state.amount)
            default:
                throw markLedgerUnavailable()
            }
        }
        return ConsumeBudgetLedgerSummary(
            reserved: reserved,
            settled: settled,
            held: held,
            released: released,
            estimateExceeded: estimateExceeded,
            heldReservationCount: heldCount
        )
    }

    private struct ReservationState {
        let runID: String
        let reservationID: String
        let amount: ConsumeMicroUSD
        let settledAmount: ConsumeMicroUSD?
        let state: String
    }

    private func reservationStatesUnlocked() throws -> [String: ReservationState] {
        let rows = try readRowsUnlocked()
        var states: [String: ReservationState] = [:]
        for row in rows {
            guard let schemaVersion = row["schema_version"] as? String,
                  Self.supportedLedgerSchemaVersion(schemaVersion),
                  let transition = row["transition"] as? String,
                  let state = row["state"] as? String,
                  transition == state,
                  let runID = row["run_id"] as? String,
                  let reservationID = row["reservation_id"] as? String,
                  let amountText = Self.amountText(from: row, schemaVersion: schemaVersion),
                  let amountRaw = Int64(amountText),
                  amountRaw >= 0,
                  Self.allowedLedgerState(state, schemaVersion: schemaVersion),
                  Self.closedRowSchema(row, state: state, schemaVersion: schemaVersion) else {
                throw markLedgerUnavailable()
            }
            let settledAmount = try Self.settledAmount(from: row, state: state, schemaVersion: schemaVersion)
            let current = states[reservationID]
            guard current == nil || (current?.runID == runID && current?.amount == ConsumeMicroUSD(rawValue: amountRaw)),
                  Self.transitionAllowed(from: current?.state, to: state) else {
                throw markLedgerUnavailable()
            }
            states[reservationID] = ReservationState(
                runID: runID,
                reservationID: reservationID,
                amount: ConsumeMicroUSD(rawValue: amountRaw),
                settledAmount: settledAmount,
                state: state
            )
        }
        return states
    }

    private static func supportedLedgerSchemaVersion(_ schemaVersion: String) -> Bool {
        schemaVersion == Self.schemaVersion || schemaVersion == Self.phase3ALegacySchemaVersion
    }

    private static func amountText(from row: [String: Any], schemaVersion: String) -> String? {
        if schemaVersion == Self.phase3ALegacySchemaVersion {
            return row["amount_micro_usd"] as? String
        }
        return row["admission_estimate_micro_usd"] as? String
    }

    private static func settledAmount(
        from row: [String: Any],
        state: String,
        schemaVersion: String
    ) throws -> ConsumeMicroUSD? {
        guard state == "settled" || state == "estimate_exceeded" else {
            return nil
        }
        guard schemaVersion == Self.schemaVersion else {
            throw ConsumeBudgetError(code: "local_budget_ledger_unavailable")
        }
        guard let amountText = row["settled_exposure_micro_usd"] as? String,
              let amountRaw = Int64(amountText),
              amountRaw >= 0 else {
            throw ConsumeBudgetError(code: "local_budget_ledger_unavailable")
        }
        return ConsumeMicroUSD(rawValue: amountRaw)
    }

    private static func transitionAllowed(from current: String?, to next: String) -> Bool {
        guard let current else { return next == "reserved" }
        switch (current, next) {
        case ("reserved", "held"),
             ("reserved", "settled"),
             ("reserved", "estimate_exceeded"),
             ("held", "released"),
             ("held", "settled"):
            return true
        default:
            return false
        }
    }

    private static func allowedLedgerState(_ state: String, schemaVersion: String) -> Bool {
        if schemaVersion == Self.phase3ALegacySchemaVersion {
            return state == "reserved" || state == "held" || state == "released"
        }
        return state == "reserved" || state == "held" || state == "released" || state == "settled" || state == "estimate_exceeded"
    }

    private static func closedRowSchema(_ row: [String: Any], state: String, schemaVersion: String) -> Bool {
        let amountKey: String
        if schemaVersion == Self.phase3ALegacySchemaVersion {
            amountKey = "amount_micro_usd"
        } else {
            amountKey = "admission_estimate_micro_usd"
        }
        let commonKeys: Set<String> = [
            "schema_version", "transition", "state", "run_id",
            "reservation_id", amountKey, "reason", "created_at",
        ]
        let allowedKeys: Set<String>
        if state == "reserved" {
            allowedKeys = commonKeys.union(["unpriced_override", "no_budget"])
        } else if schemaVersion == Self.schemaVersion, state == "settled" || state == "estimate_exceeded" {
            allowedKeys = commonKeys.union(["settled_exposure_micro_usd"])
        } else {
            allowedKeys = commonKeys
        }
        guard Set(row.keys).isSubset(of: allowedKeys),
              row["schema_version"] is String,
              row["transition"] is String,
              row["state"] is String,
              row["run_id"] is String,
              row["reservation_id"] is String,
              row[amountKey] is String,
              row["reason"] is String,
              row["created_at"] is String else {
            return false
        }
        if schemaVersion == Self.schemaVersion, state == "settled" || state == "estimate_exceeded" {
            guard row["settled_exposure_micro_usd"] is String else { return false }
        } else if row["settled_exposure_micro_usd"] != nil {
            return false
        }
        if let value = row["unpriced_override"], !(value is Bool) { return false }
        if let value = row["no_budget"], !(value is Bool) { return false }
        return true
    }

    private func readRowsUnlocked() throws -> [[String: Any]] {
        do {
            try requireHealthyUnlocked()
            try validatePinnedStateFiles()
        } catch {
            throw markLedgerUnavailable()
        }
        var info = stat()
        guard fstat(ledgerFD, &info) == 0,
              info.st_size >= 0,
              info.st_size <= 16 * 1024 * 1024 else {
            throw markLedgerUnavailable()
        }
        var data = Data()
        data.reserveCapacity(Int(info.st_size))
        var offset: off_t = 0
        var buffer = [UInt8](repeating: 0, count: 4096)
        while offset < info.st_size {
            let remaining = Int(min(Int64(buffer.count), Int64(info.st_size - offset)))
            let count = Darwin.pread(ledgerFD, &buffer, remaining, offset)
            if count < 0, errno == EINTR { continue }
            guard count > 0 else {
                throw markLedgerUnavailable()
            }
            data.append(buffer, count: count)
            offset += off_t(count)
        }
        guard let text = String(data: data, encoding: .utf8) else {
            throw markLedgerUnavailable()
        }
        var rows: [[String: Any]] = []
        if text.isEmpty {
            do {
                try validatePinnedStateFiles()
            } catch {
                throw markLedgerUnavailable()
            }
            return rows
        }
        guard text.hasSuffix("\n") else {
            throw markLedgerUnavailable()
        }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        for (index, line) in lines.enumerated() {
            if line.isEmpty {
                guard index == lines.count - 1, !rows.isEmpty else {
                    throw markLedgerUnavailable()
                }
                continue
            }
            guard case .object(let object) = try? StrictJSONParser.parse(String(line)) else {
                throw markLedgerUnavailable()
            }
            rows.append(object.mapValues { $0.jsonObject })
        }
        do {
            try validatePinnedStateFiles()
        } catch {
            throw markLedgerUnavailable()
        }
        return rows
    }

    private func appendRowUnlocked(_ row: [String: Any]) throws {
        do {
            try requireHealthyUnlocked()
            try validatePinnedStateFiles()
            let data = try JSONSerialization.data(withJSONObject: row, options: [.sortedKeys, .withoutEscapingSlashes])
            var line = Data()
            line.append(data)
            line.append(0x0a)
            try line.withUnsafeBytes { raw in
                var offset = 0
                while offset < raw.count {
                    let written = write(ledgerFD, raw.baseAddress!.advanced(by: offset), raw.count - offset)
                    if written < 0, errno == EINTR { continue }
                    guard written > 0 else { throw ConsumeBudgetError(code: "local_budget_ledger_unavailable") }
                    offset += written
                }
            }
            guard fsync(ledgerFD) == 0 else {
                throw ConsumeBudgetError(code: "local_budget_ledger_unavailable")
            }
            try validatePinnedStateFiles()
        } catch {
            throw markLedgerUnavailable()
        }
    }

    private func requireHealthyUnlocked() throws {
        guard ledgerHealthy else {
            throw ConsumeBudgetError(code: "local_budget_ledger_unavailable")
        }
    }

    private func markLedgerUnavailable() -> ConsumeBudgetError {
        ledgerHealthy = false
        return ConsumeBudgetError(code: "local_budget_ledger_unavailable")
    }

    private static func randomReservationID() throws -> String {
        var bytes = [UInt8](repeating: 0, count: 16)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            throw ConsumeBudgetError(code: "local_budget_ledger_unavailable")
        }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    private static func openPrivateDirectoryPath(_ directory: URL) throws -> (fd: Int32, identity: LedgerFileIdentity, chain: [LedgerPathIdentity]) {
        let standardized = directory.standardizedFileURL
        let components = standardized.pathComponents
        guard components.first == "/", components.count > 1 else {
            throw ConsumeBudgetError(code: "local_budget_ledger_unavailable")
        }
        var currentFD = Darwin.open("/", O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        guard currentFD >= 0 else { throw ConsumeBudgetError(code: "local_budget_ledger_unavailable") }
        var currentURL = URL(fileURLWithPath: "/")
        var chain: [LedgerPathIdentity] = []
        do {
            try validateAncestorDirectory(fd: currentFD)
            chain.append(LedgerPathIdentity(url: currentURL, identity: try ledgerFileIdentity(fd: currentFD)))
            for component in components.dropFirst() {
                guard !component.isEmpty, component != ".", component != "..", !component.contains("/") else {
                    throw ConsumeBudgetError(code: "local_budget_ledger_unavailable")
                }
                var info = stat()
                let statResult = component.withCString {
                    fstatat(currentFD, $0, &info, AT_SYMLINK_NOFOLLOW)
                }
                if statResult != 0 {
                    guard errno == ENOENT else { throw ConsumeBudgetError(code: "local_budget_ledger_unavailable") }
                    let mkdirResult = component.withCString {
                        mkdirat(currentFD, $0, S_IRWXU)
                    }
                    guard mkdirResult == 0 else { throw ConsumeBudgetError(code: "local_budget_ledger_unavailable") }
                    guard fsync(currentFD) == 0 else { throw ConsumeBudgetError(code: "local_budget_ledger_unavailable") }
                } else {
                    guard (info.st_mode & S_IFMT) == S_IFDIR else {
                        throw ConsumeBudgetError(code: "local_budget_ledger_unavailable")
                    }
                }
                let nextFD = component.withCString {
                    Darwin.openat(currentFD, $0, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
                }
                guard nextFD >= 0 else { throw ConsumeBudgetError(code: "local_budget_ledger_unavailable") }
                var nextFDTransferred = false
                defer {
                    if !nextFDTransferred {
                        close(nextFD)
                    }
                }
                try validateAncestorDirectory(fd: nextFD)
                currentURL.appendPathComponent(component)
                chain.append(LedgerPathIdentity(url: currentURL, identity: try ledgerFileIdentity(fd: nextFD)))
                close(currentFD)
                currentFD = nextFD
                nextFDTransferred = true
            }
            try validatePrivateDirectory(fd: currentFD)
            return (currentFD, try ledgerFileIdentity(fd: currentFD), chain)
        } catch {
            close(currentFD)
            throw ConsumeBudgetError(code: "local_budget_ledger_unavailable")
        }
    }

    private static func privateRegularFile(_ fd: Int32) -> Bool {
        var info = stat()
        return fstat(fd, &info) == 0 &&
            (info.st_mode & S_IFMT) == S_IFREG &&
            info.st_uid == geteuid() &&
            (info.st_mode & (S_IRWXG | S_IRWXO)) == 0 &&
            info.st_nlink == 1
    }

    private static func privateDirectory(_ fd: Int32) -> Bool {
        var info = stat()
        return fstat(fd, &info) == 0 &&
            (info.st_mode & S_IFMT) == S_IFDIR &&
            info.st_uid == geteuid() &&
            (info.st_mode & (S_IWGRP | S_IWOTH)) == 0
    }

    private static func validateAncestorDirectory(fd: Int32) throws {
        var info = stat()
        guard fstat(fd, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFDIR,
              (info.st_uid == geteuid() || info.st_uid == 0),
              (info.st_mode & (S_IWGRP | S_IWOTH)) == 0,
              (try? verifyLocalFilesystem(fd: fd)) != nil else {
            throw ConsumeBudgetError(code: "local_budget_ledger_unavailable")
        }
    }

    private static func validatePrivateDirectory(fd: Int32) throws {
        guard privateDirectory(fd),
              (try? !ConsumeACL.hasExtendedAllowEntry(fd: fd)) == true,
              (try? verifyLocalFilesystem(fd: fd)) != nil else {
            throw ConsumeBudgetError(code: "local_budget_ledger_unavailable")
        }
    }

    private static func openPrivateStateFileAt(parentFD: Int32, name: String, accessFlags: Int32) throws -> Int32 {
        guard !name.isEmpty, !name.contains("/") else {
            throw ConsumeBudgetError(code: "local_budget_ledger_unavailable")
        }
        let createFD = name.withCString {
            Darwin.openat(parentFD, $0, accessFlags | O_CREAT | O_EXCL, S_IRUSR | S_IWUSR)
        }
        if createFD >= 0 {
            guard fchmod(createFD, S_IRUSR | S_IWUSR) == 0,
                  privateRegularFile(createFD),
                  (try? !ConsumeACL.hasExtendedACLEntry(fd: createFD)) == true else {
                close(createFD)
                throw ConsumeBudgetError(code: "local_budget_ledger_unavailable")
            }
            guard fsync(parentFD) == 0 else {
                close(createFD)
                throw ConsumeBudgetError(code: "local_budget_ledger_unavailable")
            }
            return createFD
        }
        guard errno == EEXIST else {
            throw ConsumeBudgetError(code: "local_budget_ledger_unavailable")
        }
        let existingFD = name.withCString {
            Darwin.openat(parentFD, $0, accessFlags)
        }
        guard existingFD >= 0 else {
            throw ConsumeBudgetError(code: "local_budget_ledger_unavailable")
        }
        guard privateRegularFile(existingFD),
              (try? !ConsumeACL.hasExtendedACLEntry(fd: existingFD)) == true else {
            close(existingFD)
            throw ConsumeBudgetError(code: "local_budget_ledger_unavailable")
        }
        return existingFD
    }

    private static func verifyLocalFilesystem(fd: Int32) throws {
        var fs = statfs()
        guard fstatfs(fd, &fs) == 0,
              (fs.f_flags & UInt32(MNT_LOCAL)) != 0 else {
            throw ConsumeBudgetError(code: "local_budget_ledger_unavailable")
        }
    }

    private struct LedgerFileIdentity: Equatable {
        let device: UInt64
        let inode: UInt64
    }

    private struct LedgerPathIdentity {
        let url: URL
        let identity: LedgerFileIdentity
    }

    private static func ledgerFileIdentity(fd: Int32) throws -> LedgerFileIdentity {
        var info = stat()
        guard fstat(fd, &info) == 0 else {
            throw ConsumeBudgetError(code: "local_budget_ledger_unavailable")
        }
        return LedgerFileIdentity(device: UInt64(info.st_dev), inode: UInt64(info.st_ino))
    }

    private func validatePinnedLedgerIdentity() throws {
        var opened = stat()
        var named = stat()
        guard fstat(ledgerFD, &opened) == 0,
              lstat(url.path, &named) == 0,
              (named.st_mode & S_IFMT) == S_IFREG,
              UInt64(opened.st_dev) == ledgerIdentity.device,
              UInt64(opened.st_ino) == ledgerIdentity.inode,
              opened.st_dev == named.st_dev,
              opened.st_ino == named.st_ino,
              Self.privateRegularFile(ledgerFD),
              (try? !ConsumeACL.hasExtendedACLEntry(fd: ledgerFD)) == true,
              (try? Self.verifyLocalFilesystem(fd: ledgerFD)) != nil else {
            throw ConsumeBudgetError(code: "local_budget_ledger_unavailable")
        }
    }

    private func validatePinnedParentIdentity() throws {
        for entry in parentChain {
            var named = stat()
            guard lstat(entry.url.path, &named) == 0,
                  (named.st_mode & S_IFMT) == S_IFDIR,
                  UInt64(named.st_dev) == entry.identity.device,
                  UInt64(named.st_ino) == entry.identity.inode,
                  (named.st_uid == geteuid() || named.st_uid == 0),
                  (named.st_mode & (S_IWGRP | S_IWOTH)) == 0 else {
                throw ConsumeBudgetError(code: "local_budget_ledger_unavailable")
            }
        }
        var opened = stat()
        var named = stat()
        guard fstat(parentFD, &opened) == 0,
              lstat(parentURL.path, &named) == 0,
              (named.st_mode & S_IFMT) == S_IFDIR,
              UInt64(opened.st_dev) == parentIdentity.device,
              UInt64(opened.st_ino) == parentIdentity.inode,
              opened.st_dev == named.st_dev,
              opened.st_ino == named.st_ino,
              Self.privateDirectory(parentFD),
              (try? !ConsumeACL.hasExtendedAllowEntry(fd: parentFD)) == true,
              (try? Self.verifyLocalFilesystem(fd: parentFD)) != nil else {
            throw ConsumeBudgetError(code: "local_budget_ledger_unavailable")
        }
    }

    private func validatePinnedLockIdentity() throws {
        var opened = stat()
        var named = stat()
        guard fstat(lockFD, &opened) == 0,
              lstat(lockURL.path, &named) == 0,
              (named.st_mode & S_IFMT) == S_IFREG,
              UInt64(opened.st_dev) == lockIdentity.device,
              UInt64(opened.st_ino) == lockIdentity.inode,
              opened.st_dev == named.st_dev,
              opened.st_ino == named.st_ino,
              Self.privateRegularFile(lockFD),
              (try? !ConsumeACL.hasExtendedACLEntry(fd: lockFD)) == true,
              (try? Self.verifyLocalFilesystem(fd: lockFD)) != nil else {
            throw ConsumeBudgetError(code: "local_budget_ledger_unavailable")
        }
    }

    private func validatePinnedStateFiles() throws {
        try validatePinnedParentIdentity()
        try validatePinnedLockIdentity()
        try validatePinnedLedgerIdentity()
    }
}

struct ConsumeStartupError: Error {
    let code: String
    var exitCode: ExitCode { ExitCode(2) }
}

enum ConsumeACL {
    static func hasExtendedACLEntry(fd: Int32) throws -> Bool {
        errno = 0
        guard let acl = acl_get_fd_np(fd, ACL_TYPE_EXTENDED) else {
            if errno == 0 || errno == ENOENT { return false }
            throw POSIXError(.init(rawValue: errno) ?? .EIO)
        }
        defer { _ = acl_free(UnsafeMutableRawPointer(acl)) }
        var entry: acl_entry_t?
        let result = acl_get_entry(acl, ACL_FIRST_ENTRY.rawValue, &entry)
        guard result >= 0 else {
            throw POSIXError(.init(rawValue: errno) ?? .EIO)
        }
        return entry != nil
    }

    static func hasExtendedAllowEntry(fd: Int32) throws -> Bool {
        errno = 0
        guard let acl = acl_get_fd_np(fd, ACL_TYPE_EXTENDED) else {
            if errno == 0 || errno == ENOENT { return false }
            throw POSIXError(.init(rawValue: errno) ?? .EIO)
        }
        defer { _ = acl_free(UnsafeMutableRawPointer(acl)) }
        var length: ssize_t = 0
        guard let rawText = acl_to_text(acl, &length) else {
            throw POSIXError(.init(rawValue: errno) ?? .EIO)
        }
        defer { _ = acl_free(UnsafeMutableRawPointer(rawText)) }
        return String(cString: rawText).lowercased().contains("allow")
    }
}

struct ConsumeEndpointConfig {
    static func normalizeBindAddress(_ raw: String) throws -> String {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if value == "localhost" { return "127.0.0.1" }
        if value == "::1" { return "::1" }
        let parts = value.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4,
              let first = UInt8(parts[0]),
              first == 127,
              parts.dropFirst().allSatisfy({ UInt8($0) != nil }) else {
            throw ConsumeStartupError(code: "local_bind_rejected")
        }
        return value
    }

    static func normalizeUpstreamOrigin(_ raw: String) throws -> String {
        guard let components = URLComponents(string: raw),
              components.scheme == "https",
              let host = components.host,
              !host.isEmpty,
              isGlobalUpstreamHost(host),
              (try? validatedGlobalUpstreamEndpoints(host))?.isEmpty == false,
              components.user == nil,
              components.password == nil,
              components.query == nil,
              components.fragment == nil,
              components.path.isEmpty || components.path == "/" else {
            throw ConsumeStartupError(code: "local_upstream_url_rejected")
        }
        var normalized = "https://\(host)"
        if let port = components.port {
            normalized += ":\(port)"
        }
        return normalized
    }

    static func requireGloballyResolvingUpstreamHost(_ host: String) throws {
        _ = try validatedGlobalUpstreamEndpoints(host)
    }

    static func validatedGlobalUpstreamEndpoints(_ host: String) throws -> [String] {
        let normalized = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]")).lowercased()
        guard isGlobalUpstreamHost(normalized) else {
            throw ConsumeStartupError(code: "local_upstream_url_rejected")
        }
        var hints = addrinfo()
        hints.ai_socktype = SOCK_STREAM
        hints.ai_protocol = IPPROTO_TCP
        hints.ai_flags = AI_ADDRCONFIG
        var result: UnsafeMutablePointer<addrinfo>?
        let status = getaddrinfo(normalized, nil, &hints, &result)
        guard status == 0, let result else {
            throw ConsumeStartupError(code: "local_upstream_url_rejected")
        }
        defer { freeaddrinfo(result) }
        var endpoints: [String] = []
        var cursor: UnsafeMutablePointer<addrinfo>? = result
        while let current = cursor {
            guard let bytes = globalAddressBytes(from: current.pointee.ai_addr) else {
                throw ConsumeStartupError(code: "local_upstream_url_rejected")
            }
            switch bytes {
            case .ipv4(let address):
                guard isGlobalIPv4(address) else {
                    throw ConsumeStartupError(code: "local_upstream_url_rejected")
                }
            case .ipv6(let address):
                if address[0..<10].allSatisfy({ $0 == 0 }) && address[10] == 0xff && address[11] == 0xff {
                    guard isGlobalIPv4(Array(address[12..<16])) else {
                        throw ConsumeStartupError(code: "local_upstream_url_rejected")
                    }
                } else {
                    guard isGlobalIPv6(address) else {
                        throw ConsumeStartupError(code: "local_upstream_url_rejected")
                    }
                }
            }
            guard let endpoint = numericAddressString(from: current.pointee.ai_addr, length: current.pointee.ai_addrlen) else {
                throw ConsumeStartupError(code: "local_upstream_url_rejected")
            }
            if !endpoints.contains(endpoint) {
                endpoints.append(endpoint)
            }
            cursor = current.pointee.ai_next
        }
        guard !endpoints.isEmpty else {
            throw ConsumeStartupError(code: "local_upstream_url_rejected")
        }
        return endpoints
    }

    static func isValidatedGlobalEndpoint(_ endpoint: String) -> Bool {
        let normalized = endpoint.trimmingCharacters(in: CharacterSet(charactersIn: "[]")).lowercased()
        if let bytes = ipv4Bytes(normalized) {
            return isGlobalIPv4(bytes)
        }
        if let bytes = ipv6Bytes(normalized) {
            if bytes[0..<10].allSatisfy({ $0 == 0 }) && bytes[10] == 0xff && bytes[11] == 0xff {
                return isGlobalIPv4(Array(bytes[12..<16]))
            }
            return isGlobalIPv6(bytes)
        }
        return false
    }

    private enum ResolvedAddressBytes {
        case ipv4([UInt8])
        case ipv6([UInt8])
    }

    private static func globalAddressBytes(from sockaddrPointer: UnsafePointer<sockaddr>?) -> ResolvedAddressBytes? {
        guard let sockaddrPointer else { return nil }
        switch Int32(sockaddrPointer.pointee.sa_family) {
        case AF_INET:
            let address = sockaddrPointer.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
            return .ipv4(withUnsafeBytes(of: address) { Array($0) })
        case AF_INET6:
            let address = sockaddrPointer.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee.sin6_addr }
            return .ipv6(withUnsafeBytes(of: address) { Array($0) })
        default:
            return nil
        }
    }

    private static func numericAddressString(from sockaddrPointer: UnsafePointer<sockaddr>?, length: socklen_t) -> String? {
        guard let sockaddrPointer else { return nil }
        var hostBuffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        let status = getnameinfo(
            sockaddrPointer,
            length,
            &hostBuffer,
            socklen_t(hostBuffer.count),
            nil,
            0,
            NI_NUMERICHOST
        )
        guard status == 0 else { return nil }
        return String(cString: hostBuffer)
    }

    private static func isGlobalUpstreamHost(_ host: String) -> Bool {
        let normalized = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]")).lowercased()
        guard !normalized.isEmpty,
              normalized != "localhost",
              !normalized.hasSuffix(".localhost"),
              !normalized.hasSuffix(".local"),
              normalized != "*" else {
            return false
        }
        if let bytes = ipv4Bytes(normalized) {
            return isGlobalIPv4(bytes)
        }
        if let bytes = ipv6Bytes(normalized) {
            if bytes[0..<10].allSatisfy({ $0 == 0 }) && bytes[10] == 0xff && bytes[11] == 0xff {
                return isGlobalIPv4(Array(bytes[12..<16]))
            }
            return isGlobalIPv6(bytes)
        }
        return true
    }

    private static func ipv4Bytes(_ host: String) -> [UInt8]? {
        var address = in_addr()
        guard inet_pton(AF_INET, host, &address) == 1 else { return nil }
        return withUnsafeBytes(of: &address.s_addr) { Array($0) }
    }

    private static func ipv6Bytes(_ host: String) -> [UInt8]? {
        var address = in6_addr()
        guard inet_pton(AF_INET6, host, &address) == 1 else { return nil }
        return withUnsafeBytes(of: &address) { Array($0) }
    }

    private static func isGlobalIPv4(_ bytes: [UInt8]) -> Bool {
        guard bytes.count == 4 else { return false }
        let first = bytes[0]
        let second = bytes[1]
        switch first {
        case 0, 10, 127:
            return false
        case 100 where (64...127).contains(second):
            return false
        case 169 where second == 254:
            return false
        case 172 where (16...31).contains(second):
            return false
        case 192 where second == 0 || second == 2 || second == 168:
            return false
        case 192 where second == 31 && bytes[2] == 196:
            return false
        case 192 where second == 52 && bytes[2] == 193:
            return false
        case 192 where second == 88 && bytes[2] == 99:
            return false
        case 192 where second == 175 && bytes[2] == 48:
            return false
        case 198 where second == 18 || second == 19 || second == 51:
            return false
        case 203 where second == 0 && bytes[2] == 113:
            return false
        case 224...255:
            return false
        default:
            return true
        }
    }

    private static func isGlobalIPv6(_ bytes: [UInt8]) -> Bool {
        guard bytes.count == 16 else { return false }
        guard (bytes[0] & 0xe0) == 0x20 else { return false }
        if bytes.allSatisfy({ $0 == 0 }) { return false }
        if bytes[0..<15].allSatisfy({ $0 == 0 }) && bytes[15] == 1 { return false }
        if bytes[0] == 0xfc || bytes[0] == 0xfd { return false }
        if bytes[0] == 0xfe && (bytes[1] & 0xc0) == 0x80 { return false }
        if bytes[0] == 0xfe && (bytes[1] & 0xc0) == 0xc0 { return false }
        if bytes[0] == 0xff { return false }
        if bytes[0] == 0x00 && bytes[1] == 0x64 && bytes[2] == 0xff && bytes[3] == 0x9b { return false }
        if bytes[0] == 0x01 && bytes[1] == 0x00 && bytes[2..<8].allSatisfy({ $0 == 0 }) { return false }
        if bytes[0] == 0x20 && bytes[1] == 0x01 && (bytes[2] & 0xfe) == 0x00 { return false }
        if bytes[0] == 0x20 && bytes[1] == 0x01 && bytes[2] == 0x00 && (bytes[3] & 0xf0) == 0x20 { return false }
        if bytes[0] == 0x20 && bytes[1] == 0x01 && bytes[2] == 0x0d && bytes[3] == 0xb8 { return false }
        if bytes[0] == 0x20 && bytes[1] == 0x02 { return false }
        if bytes[0] == 0x3f && (bytes[1] & 0xf0) == 0xf0 { return false }
        return true
    }

    static func localBaseURL(bindAddress: String, port: Int) -> String {
        if bindAddress.contains(":") {
            return "http://[\(bindAddress)]:\(port)"
        }
        return "http://\(bindAddress):\(port)"
    }
}

struct ConsumeLocalToken: Equatable {
    let value: String
    let verifier: ConsumeLocalTokenVerifier

    static func generate() throws -> ConsumeLocalToken {
        let tokenBytes = try randomBytes(count: 32)
        let verifierKey = try randomBytes(count: 32)
        let value = base64URL(tokenBytes)
        return ConsumeLocalToken(
            value: value,
            verifier: ConsumeLocalTokenVerifier(expectedToken: value, key: verifierKey)
        )
    }

    private static func randomBytes(count: Int) throws -> Data {
        var bytes = [UInt8](repeating: 0, count: count)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            throw ConsumeStartupError(code: "local_random_unavailable")
        }
        return Data(bytes)
    }

    private static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

struct ConsumeLocalTokenVerifier: Equatable, Sendable {
    private let expectedDigest: Data
    private let key: Data

    init(expectedToken: String, key: Data) {
        self.key = key
        self.expectedDigest = Self.digest(token: expectedToken, key: key)
    }

    func verify(headers: HTTPHeaders) -> Bool {
        let candidates = acceptedTokenCandidates(headers: headers)
        guard candidates.count == 1 else { return false }
        let presentedDigest = Self.digest(token: candidates[0], key: key)
        return Self.constantTimeEqual(expectedDigest, presentedDigest)
    }

    private func acceptedTokenCandidates(headers: HTTPHeaders) -> [String] {
        var candidates: [String] = []
        for value in headers[canonicalForm: "authorization"] {
            guard value.hasPrefix("Bearer "), value.dropFirst("Bearer ".count).contains(" ") == false else {
                return ["", ""]
            }
            candidates.append(String(value.dropFirst("Bearer ".count)))
        }
        candidates.append(contentsOf: headers[canonicalForm: "api-key"].map(String.init))
        candidates.append(contentsOf: headers[canonicalForm: "x-api-key"].map(String.init))
        return candidates.filter { !$0.isEmpty }
    }

    private static func digest(token: String, key: Data) -> Data {
        let symmetricKey = SymmetricKey(data: key)
        let mac = HMAC<SHA256>.authenticationCode(for: Data(token.utf8), using: symmetricKey)
        return Data(mac)
    }

    private static func constantTimeEqual(_ lhs: Data, _ rhs: Data) -> Bool {
        let count = max(lhs.count, rhs.count)
        var difference = UInt8(lhs.count ^ rhs.count)
        for index in 0..<count {
            let l = index < lhs.count ? lhs[index] : 0
            let r = index < rhs.count ? rhs[index] : 0
            difference |= l ^ r
        }
        return difference == 0
    }
}

enum ConsumeCredentialSourceClass: String {
    case explicitFile = "explicit_file"
    case defaultConfigFile = "default_config_file"
    case environment
    case missing
}

enum ConsumeCredentialState: String {
    case missing
    case loaded
}

struct ConsumeCredential: Equatable {
    var bytes: Data
    let sourceClass: ConsumeCredentialSourceClass
    let status: ConsumeCredentialStatus

    mutating func zeroize() {
        bytes.resetBytes(in: 0..<bytes.count)
    }
}

struct ConsumeCredentialStatus: Equatable, Sendable {
    let state: ConsumeCredentialState
    let fileIdentity: ConsumeFileIdentity?

    static let missing = ConsumeCredentialStatus(state: .missing, fileIdentity: nil)
    static let environmentLoaded = ConsumeCredentialStatus(state: .loaded, fileIdentity: nil)

    func currentState() -> ConsumeCredentialState {
        guard let fileIdentity else { return state }
        return fileIdentity.isStillSafe() ? .loaded : .missing
    }
}

struct ConsumeFileIdentity: Equatable, Sendable {
    let path: String
    let device: UInt64
    let inode: UInt64
    let size: Int64
    let modifiedSeconds: Int64
    let modifiedNanoseconds: Int64
    let mode: UInt16
    let uid: UInt32

    init(path: String, info: stat) {
        self.path = path
        self.device = UInt64(info.st_dev)
        self.inode = UInt64(info.st_ino)
        self.size = Int64(info.st_size)
        self.modifiedSeconds = Int64(info.st_mtimespec.tv_sec)
        self.modifiedNanoseconds = Int64(info.st_mtimespec.tv_nsec)
        self.mode = UInt16(info.st_mode & UInt16.max)
        self.uid = UInt32(info.st_uid)
    }

    func isStillSafe() -> Bool {
        do {
            return try ConsumeCredentialLoader.currentFileIdentity(path: path) == self
        } catch {
            return false
        }
    }
}

enum ConsumeCredentialError: Error {
    case unsafeFile(sourceClass: ConsumeCredentialSourceClass, reason: String)
    case readFailed(sourceClass: ConsumeCredentialSourceClass)
    case rawFlagRejected

    var redactedCode: String {
        switch self {
        case .unsafeFile:
            return "local_credential_file_rejected"
        case .readFailed:
            return "local_credential_missing"
        case .rawFlagRejected:
            return "local_credential_flag_rejected"
        }
    }

    var exitCode: ExitCode { ExitCode(3) }
}

struct ConsumeCredentialLoader {
    static func load(
        explicitCredentialFile: String?,
        environment: [String: String],
        homeDirectory: URL
    ) throws -> ConsumeCredential {
        if let explicitCredentialFile {
            guard !looksLikeRawCredentialFlag(explicitCredentialFile) else {
                throw ConsumeCredentialError.rawFlagRejected
            }
            return try loadFile(path: explicitCredentialFile, sourceClass: .explicitFile)
        }
        if let envFile = nonEmpty(environment["MACPROVIDER_HTTP2_API_KEY_FILE"]) {
            return try loadFile(path: envFile, sourceClass: .explicitFile)
        }
        let defaultFile = homeDirectory
            .appendingPathComponent(".config/macprovider/buyer-api-key")
        if FileManager.default.fileExists(atPath: defaultFile.path) {
            return try loadFile(path: defaultFile.path, sourceClass: .defaultConfigFile)
        }
        for key in ["MACPROVIDER_HTTP2_API_KEY", "MP_API_KEY", "BUYER_TOKEN"] {
            if let value = nonEmpty(environment[key]) {
                let data = Data(value.utf8)
                try validateCredentialBytes(data, sourceClass: .environment)
                return ConsumeCredential(bytes: data, sourceClass: .environment, status: .environmentLoaded)
            }
        }
        return ConsumeCredential(bytes: Data(), sourceClass: .missing, status: .missing)
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    private static func looksLikeRawCredentialFlag(_ value: String) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.contains("/"), !trimmed.contains("\\") else { return false }
        if trimmed.hasPrefix("sk-") || trimmed.hasPrefix("mp_") || trimmed.hasPrefix("malibu_") {
            return true
        }
        return trimmed.count >= 32 && trimmed.range(of: #"^[A-Za-z0-9_\-=.]+$"#, options: .regularExpression) != nil
    }

    private static func currentFileIdentity(path: String, sourceClass: ConsumeCredentialSourceClass) throws -> ConsumeFileIdentity {
        let opened = try openCredentialFile(path: path, sourceClass: sourceClass)
        close(opened.fd)
        return opened.identity
    }

    static func currentFileIdentity(path: String) throws -> ConsumeFileIdentity {
        try currentFileIdentity(path: path, sourceClass: .explicitFile)
    }

    private static func openCredentialFile(
        path: String,
        sourceClass: ConsumeCredentialSourceClass
    ) throws -> (fd: Int32, identity: ConsumeFileIdentity) {
        try validatePathHasNoSymlinkAndSafeParents(URL(fileURLWithPath: path), sourceClass: sourceClass)
        let fd = open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else {
            throw ConsumeCredentialError.readFailed(sourceClass: sourceClass)
        }

        var opened = stat()
        guard fstat(fd, &opened) == 0,
              (opened.st_mode & S_IFMT) == S_IFREG,
              opened.st_uid == geteuid(),
              (opened.st_mode & (S_IRWXG | S_IRWXO)) == 0,
              (opened.st_mode & S_IRUSR) != 0 else {
            close(fd)
            throw ConsumeCredentialError.unsafeFile(sourceClass: sourceClass, reason: "permission_class")
        }
        do {
            try rejectExtendedACL(fd: fd, sourceClass: sourceClass, reason: "file_acl")
        } catch {
            close(fd)
            throw error
        }
        var named = stat()
        guard lstat(path, &named) == 0,
              named.st_dev == opened.st_dev,
              named.st_ino == opened.st_ino else {
            close(fd)
            throw ConsumeCredentialError.unsafeFile(sourceClass: sourceClass, reason: "file_identity_changed")
        }
        return (fd, ConsumeFileIdentity(path: path, info: opened))
    }

    private static func loadFile(path: String, sourceClass: ConsumeCredentialSourceClass) throws -> ConsumeCredential {
        let opened = try openCredentialFile(path: path, sourceClass: sourceClass)
        let fd = opened.fd
        defer { close(fd) }

        var data = Data()
        defer { data.resetBytes(in: 0..<data.count) }
        var buffer = [UInt8](repeating: 0, count: 4096)
        defer {
            for index in buffer.indices {
                buffer[index] = 0
            }
        }
        while true {
            let count = read(fd, &buffer, buffer.count)
            if count < 0, errno == EINTR { continue }
            guard count >= 0 else {
                throw ConsumeCredentialError.readFailed(sourceClass: sourceClass)
            }
            if count == 0 { break }
            data.append(buffer, count: count)
            guard data.count <= 16 * 1024 else {
                throw ConsumeCredentialError.unsafeFile(sourceClass: sourceClass, reason: "too_large")
            }
        }
        trimASCIIWhitespace(&data)
        guard !data.isEmpty else {
            throw ConsumeCredentialError.readFailed(sourceClass: sourceClass)
        }
        try validateCredentialBytes(data, sourceClass: sourceClass)
        var credentialBytes = Data()
        credentialBytes.append(data)
        return ConsumeCredential(
            bytes: credentialBytes,
            sourceClass: sourceClass,
            status: ConsumeCredentialStatus(state: .loaded, fileIdentity: opened.identity)
        )
    }

    private static func trimASCIIWhitespace(_ data: inout Data) {
        while let first = data.first, first == 0x20 || first == 0x09 || first == 0x0a || first == 0x0d {
            data.removeFirst()
        }
        while let last = data.last, last == 0x20 || last == 0x09 || last == 0x0a || last == 0x0d {
            data.removeLast()
        }
    }

    private static func validateCredentialBytes(_ data: Data, sourceClass: ConsumeCredentialSourceClass) throws {
        guard data.allSatisfy({ byte in byte >= 0x21 && byte <= 0x7e }) else {
            switch sourceClass {
            case .explicitFile, .defaultConfigFile:
                throw ConsumeCredentialError.unsafeFile(sourceClass: sourceClass, reason: "credential_control_character")
            case .environment:
                throw ConsumeCredentialError.readFailed(sourceClass: sourceClass)
            case .missing:
                throw ConsumeCredentialError.readFailed(sourceClass: sourceClass)
            }
        }
    }

    private static func validatePathHasNoSymlinkAndSafeParents(_ url: URL, sourceClass: ConsumeCredentialSourceClass) throws {
        let standardized = url.standardizedFileURL
        let components = standardized.pathComponents
        var current = components.first == "/" ? URL(fileURLWithPath: "/") : URL(fileURLWithPath: ".")
        for component in components.dropFirst() {
            current.appendPathComponent(component)
            var info = stat()
            if lstat(current.path, &info) != 0 {
                if current.path == standardized.path { return }
                throw ConsumeCredentialError.unsafeFile(sourceClass: sourceClass, reason: "parent_missing")
            }
            guard (info.st_mode & S_IFMT) != S_IFLNK else {
                throw ConsumeCredentialError.unsafeFile(sourceClass: sourceClass, reason: "symlink_ambiguous")
            }
	            if current.path != standardized.path {
	                guard (info.st_mode & S_IFMT) == S_IFDIR,
	                      (info.st_uid == geteuid() || info.st_uid == 0),
	                      (info.st_mode & (S_IWGRP | S_IWOTH)) == 0 else {
	                    throw ConsumeCredentialError.unsafeFile(sourceClass: sourceClass, reason: "unsafe_parent")
	                }
                let fd = open(current.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
                guard fd >= 0 else {
                    throw ConsumeCredentialError.unsafeFile(sourceClass: sourceClass, reason: "unsafe_parent")
                }
                defer { close(fd) }
                var opened = stat()
                guard fstat(fd, &opened) == 0,
                      opened.st_dev == info.st_dev,
                      opened.st_ino == info.st_ino,
                      (opened.st_mode & S_IFMT) == S_IFDIR,
                      (opened.st_uid == geteuid() || opened.st_uid == 0),
                      (opened.st_mode & (S_IWGRP | S_IWOTH)) == 0,
                      (try? !ConsumeACL.hasExtendedAllowEntry(fd: fd)) == true else {
                    throw ConsumeCredentialError.unsafeFile(sourceClass: sourceClass, reason: "unsafe_parent")
                }
	            }
	        }
	    }

	    private static func rejectExtendedACL(fd: Int32, sourceClass: ConsumeCredentialSourceClass, reason: String) throws {
	        guard (try? !ConsumeACL.hasExtendedACLEntry(fd: fd)) == true else {
	            throw ConsumeCredentialError.unsafeFile(sourceClass: sourceClass, reason: reason)
	        }
	    }
}

struct ConsumePrivacyConfiguration: Equatable, Sendable {
    let directoryPublicKey: String
    let requiredAssurance: String?

    var directoryKeyFingerprint: String {
        guard let bytes = try? RelayBlindBase64URL.decode(directoryPublicKey, exactCount: 32) else { return "" }
        return RelayBlindBase64URL.encode(Data(SHA256.hash(data: bytes)))
    }

    static func parse(enabled: Bool, directoryPublicKey: String?, requiredAssurance: String?) throws -> Self? {
        guard enabled else {
            guard directoryPublicKey == nil, requiredAssurance == nil else {
                throw ConsumeStartupError(code: "local_privacy_configuration_rejected")
            }
            return nil
        }
        guard let directoryPublicKey,
              (try? RelayBlindBase64URL.decode(directoryPublicKey, exactCount: 32)) != nil,
              requiredAssurance == nil || requiredAssurance == "code_bound_attested" else {
            throw ConsumeStartupError(code: "local_privacy_configuration_rejected")
        }
        return Self(directoryPublicKey: directoryPublicKey, requiredAssurance: requiredAssurance)
    }
}

typealias ConsumePrivacyForwarder = @Sendable (ConsumeUpstreamRequest, String) async throws -> ConsumeUpstreamResponse

struct ConsumeEndpointDescriptor: Codable, Equatable {
    static let schemaVersion = "local_consumer_endpoint.descriptor.v1"

    let schemaVersion: String
    let boundURL: String
    let processID: Int
    let launchID: String
    let startedAt: String
    let ledgerPathClass: String?
    let localToken: String
    let privacyClass: String?
    let privacyAssuranceRequired: String?
    let privacyDirectoryKeyFingerprint: String?

    init(
        boundURL: String,
        processID: Int,
        launchID: String,
        startedAt: String,
        ledgerPathClass: String?,
        localToken: String,
        privacy: ConsumePrivacyConfiguration? = nil
    ) {
        self.schemaVersion = Self.schemaVersion
        self.boundURL = boundURL
        self.processID = processID
        self.launchID = launchID
        self.startedAt = startedAt
        self.ledgerPathClass = ledgerPathClass
        self.localToken = localToken
        self.privacyClass = privacy == nil ? nil : "operator_constrained_beta_v1"
        self.privacyAssuranceRequired = privacy?.requiredAssurance
        self.privacyDirectoryKeyFingerprint = privacy?.directoryKeyFingerprint
    }

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case boundURL = "bound_url"
        case processID = "process_id"
        case launchID = "process_launch_id"
        case startedAt = "started_at"
        case ledgerPathClass = "ledger_path_class"
        case localToken = "local_token"
        case privacyClass = "privacy_class"
        case privacyAssuranceRequired = "privacy_assurance_required"
        case privacyDirectoryKeyFingerprint = "privacy_directory_key_fingerprint"
    }
}

final class ConsumeActiveEndpointLock: @unchecked Sendable {
    let fd: Int32
    let rootFD: Int32
    let url: URL

    init(fd: Int32, rootFD: Int32, url: URL) {
        self.fd = fd
        self.rootFD = rootFD
        self.url = url
    }

    deinit {
        _ = flock(fd, LOCK_UN)
        close(fd)
        close(rootFD)
    }
}

struct ConsumeActiveEndpointStore {
    let root: URL

    init(homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser) {
        self.root = homeDirectory
            .appendingPathComponent("Library/Application Support/macprovider/consume", isDirectory: true)
    }

    var descriptorURL: URL { root.appendingPathComponent("active-endpoint.json") }
    var lockURL: URL { root.appendingPathComponent("active-endpoint.lock") }

    func acquireLock() throws -> ConsumeActiveEndpointLock {
        try ensurePrivateRoot()
        let rootFD = try openValidatedRootFD()
        let fd = openat(rootFD, "active-endpoint.lock", O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, S_IRUSR | S_IWUSR)
        guard fd >= 0 else {
            close(rootFD)
            throw ConsumeStartupError(code: "local_active_endpoint_exists")
        }
        var result: Int32
        repeat {
            result = flock(fd, LOCK_EX | LOCK_NB)
        } while result != 0 && errno == EINTR
        guard result == 0 else {
            close(fd)
            close(rootFD)
            throw ConsumeStartupError(code: "local_active_endpoint_exists")
        }
        guard fchmod(fd, S_IRUSR | S_IWUSR) == 0,
              activeEndpointFileIsPrivate(fd: fd),
              rejectExtendedACL(fd: fd) else {
            close(fd)
            close(rootFD)
            throw ConsumeStartupError(code: "local_active_endpoint_exists")
        }
        return ConsumeActiveEndpointLock(fd: fd, rootFD: rootFD, url: lockURL)
    }

    func writeDescriptor(_ descriptor: ConsumeEndpointDescriptor, lock: ConsumeActiveEndpointLock) throws {
        guard lock.url == lockURL else {
            throw ConsumeStartupError(code: "local_active_endpoint_exists")
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        var data = try encoder.encode(descriptor)
        data.append(0x0a)
        let temporaryName = ".active-endpoint.json.tmp-\(UUID().uuidString.lowercased())"
        let fd = openat(lock.rootFD, temporaryName, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC | O_NOFOLLOW, S_IRUSR | S_IWUSR)
        guard fd >= 0 else {
            throw ConsumeStartupError(code: "local_active_endpoint_exists")
        }
        var shouldRemove = true
        defer {
            close(fd)
            if shouldRemove { unlinkat(lock.rootFD, temporaryName, 0) }
        }
        try data.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let written = write(fd, raw.baseAddress!.advanced(by: offset), raw.count - offset)
                if written < 0, errno == EINTR { continue }
                guard written > 0 else { throw ConsumeStartupError(code: "local_active_endpoint_exists") }
                offset += written
            }
        }
        guard fchmod(fd, S_IRUSR | S_IWUSR) == 0,
              activeEndpointFileIsPrivate(fd: fd),
              rejectExtendedACL(fd: fd),
              fsync(fd) == 0 else {
            throw ConsumeStartupError(code: "local_active_endpoint_exists")
        }
        guard renameat(lock.rootFD, temporaryName, lock.rootFD, "active-endpoint.json") == 0 else {
            throw ConsumeStartupError(code: "local_active_endpoint_exists")
        }
        shouldRemove = false
        try fsyncRoot(fd: lock.rootFD)
    }

    func removeDescriptor(lock: ConsumeActiveEndpointLock) throws {
        guard lock.url == lockURL else { return }
        _ = unlinkat(lock.rootFD, "active-endpoint.json", 0)
    }

    func readLiveDescriptor() throws -> ConsumeEndpointDescriptor? {
        guard let descriptor = try readDescriptor() else { return nil }
        guard activeEndpointLockIsHeld() else {
            return nil
        }
        guard processAppearsLive(pid: descriptor.processID) else {
            return nil
        }
        return descriptor
    }

    private func readDescriptor() throws -> ConsumeEndpointDescriptor? {
        try ensurePrivateRoot()
        let rootFD = try openValidatedRootFD()
        defer { close(rootFD) }
        let fd = openat(rootFD, "active-endpoint.json", O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else {
            if errno == ENOENT { return nil }
            throw ConsumeStartupError(code: "local_endpoint_not_running")
        }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFREG,
              activeEndpointFileIsPrivate(fd: fd),
              rejectExtendedACL(fd: fd) else {
            throw ConsumeStartupError(code: "local_endpoint_not_running")
        }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = read(fd, &buffer, buffer.count)
            if count < 0, errno == EINTR { continue }
            guard count >= 0 else { throw ConsumeStartupError(code: "local_endpoint_not_running") }
            if count == 0 { break }
            data.append(buffer, count: count)
            guard data.count <= 16 * 1024 else { throw ConsumeStartupError(code: "local_endpoint_not_running") }
        }
        return try JSONDecoder().decode(ConsumeEndpointDescriptor.self, from: data)
    }

    private func ensurePrivateRoot() throws {
        if !FileManager.default.fileExists(atPath: root.path) {
            try FileManager.default.createDirectory(
                at: root,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        }
        try validatePrivateRootAncestry()
        let fd = try openValidatedRootFD()
        close(fd)
    }

    private func validatePrivateRootAncestry() throws {
        let standardized = root.standardizedFileURL
        let components = standardized.pathComponents
        var current = components.first == "/" ? URL(fileURLWithPath: "/") : URL(fileURLWithPath: ".")
        for component in components.dropFirst() {
            current.appendPathComponent(component)
            var info = stat()
            guard lstat(current.path, &info) == 0,
                  (info.st_mode & S_IFMT) != S_IFLNK,
                  (info.st_mode & S_IFMT) == S_IFDIR,
                  (info.st_uid == geteuid() || info.st_uid == 0),
                  (info.st_mode & (S_IWGRP | S_IWOTH)) == 0 else {
                throw ConsumeStartupError(code: "local_active_endpoint_exists")
            }
            let fd = open(current.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
            guard fd >= 0 else {
                throw ConsumeStartupError(code: "local_active_endpoint_exists")
            }
            defer { close(fd) }
            var opened = stat()
            guard fstat(fd, &opened) == 0,
                  opened.st_dev == info.st_dev,
                  opened.st_ino == info.st_ino,
                  (opened.st_mode & S_IFMT) == S_IFDIR,
                  (opened.st_uid == geteuid() || opened.st_uid == 0),
                  (opened.st_mode & (S_IWGRP | S_IWOTH)) == 0,
                  (try? !ConsumeACL.hasExtendedAllowEntry(fd: fd)) == true else {
                throw ConsumeStartupError(code: "local_active_endpoint_exists")
            }
        }
    }

    private func fsyncRoot(fd: Int32) throws {
        guard fsync(fd) == 0 else { throw ConsumeStartupError(code: "local_active_endpoint_exists") }
    }

    private func activeEndpointLockIsHeld() -> Bool {
        guard let rootFD = try? openValidatedRootFD() else { return false }
        defer { close(rootFD) }
        let fd = openat(rootFD, "active-endpoint.lock", O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        guard activeEndpointFileIsPrivate(fd: fd),
              rejectExtendedACL(fd: fd) else {
            return false
        }
        var result: Int32
        repeat {
            result = flock(fd, LOCK_SH | LOCK_NB)
        } while result != 0 && errno == EINTR
        if result == 0 {
            _ = flock(fd, LOCK_UN)
            return false
        }
        return errno == EWOULDBLOCK || errno == EAGAIN
    }

    private func openValidatedRootFD() throws -> Int32 {
        var named = stat()
        guard lstat(root.path, &named) == 0,
              (named.st_mode & S_IFMT) == S_IFDIR,
              named.st_uid == geteuid(),
              (named.st_mode & 0o777) == S_IRWXU else {
            throw ConsumeStartupError(code: "local_active_endpoint_exists")
        }
        let fd = open(root.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { throw ConsumeStartupError(code: "local_active_endpoint_exists") }
        var opened = stat()
        guard fstat(fd, &opened) == 0,
              opened.st_dev == named.st_dev,
              opened.st_ino == named.st_ino,
              (opened.st_mode & S_IFMT) == S_IFDIR,
              opened.st_uid == geteuid(),
              (opened.st_mode & 0o777) == S_IRWXU,
              rejectExtendedACL(fd: fd) else {
            close(fd)
            throw ConsumeStartupError(code: "local_active_endpoint_exists")
        }
        return fd
    }

    private func activeEndpointFileIsPrivate(fd: Int32) -> Bool {
        var info = stat()
        return fstat(fd, &info) == 0 &&
            (info.st_mode & S_IFMT) == S_IFREG &&
            info.st_uid == geteuid() &&
            (info.st_mode & (S_IRWXG | S_IRWXO)) == 0 &&
            info.st_nlink == 1
    }

    private func rejectExtendedACL(fd: Int32) -> Bool {
        (try? !ConsumeACL.hasExtendedACLEntry(fd: fd)) == true
    }

    private func processAppearsLive(pid: Int) -> Bool {
        guard pid > 0 else { return false }
        if kill(pid_t(pid), 0) == 0 { return true }
        return errno == EPERM
    }
}

struct ConsumeEndpointRuntime: Sendable {
    let launchID: String
    let boundURL: String
    let upstreamOrigin: String
    let credentialSourceClass: String
    let modelAllowlist: [String]
    let tokenVerifier: ConsumeLocalTokenVerifier
    let credentialCustody: ConsumeCredentialCustody
    let budget: ConsumeBudgetConfig
    let trustedPricing: ConsumeTrustedPricingStore
    let upstreamClient: ConsumeUpstreamClient
    let pricingAdmissionGate: ConsumePricingAdmissionGate
    let now: @Sendable () -> Date
    let requestCounter: ConsumeEndpointRequestCounter
    let diagnostics: ConsumeStatusDiagnostics
    let privacy: ConsumePrivacyConfiguration?
    let privacyForwarder: ConsumePrivacyForwarder?

    init(
        launchID: String,
        boundURL: String,
        upstreamOrigin: String,
        credentialSourceClass: String,
        credentialStatus: ConsumeCredentialStatus,
        modelAllowlist: [String],
        tokenVerifier: ConsumeLocalTokenVerifier,
        credentialCustody: ConsumeCredentialCustody? = nil,
        budget: ConsumeBudgetConfig = .unconfigured,
        trustedPricing: ConsumeTrustedPricingState = .notLoaded,
        upstreamClient: ConsumeUpstreamClient = ConsumePinnedUpstreamClient(),
        pricingAdmissionGate: ConsumePricingAdmissionGate = ConsumePricingAdmissionGate(),
        now: @escaping @Sendable () -> Date = { Date() },
        requestCounter: ConsumeEndpointRequestCounter = ConsumeEndpointRequestCounter(),
        privacy: ConsumePrivacyConfiguration? = nil,
        privacyForwarder: ConsumePrivacyForwarder? = nil
    ) {
        self.launchID = launchID
        self.boundURL = boundURL
        self.upstreamOrigin = upstreamOrigin
        self.credentialSourceClass = credentialSourceClass
        self.modelAllowlist = modelAllowlist
        self.tokenVerifier = tokenVerifier
        self.credentialCustody = credentialCustody ?? ConsumeCredentialCustody(status: credentialStatus)
        self.budget = budget
        self.trustedPricing = ConsumeTrustedPricingStore(trustedPricing)
        self.upstreamClient = upstreamClient
        self.pricingAdmissionGate = pricingAdmissionGate
        self.now = now
        self.requestCounter = requestCounter
        self.diagnostics = ConsumeStatusDiagnostics()
        self.privacy = privacy
        self.privacyForwarder = privacyForwarder
    }

    func beginIncompleteConnection() -> Bool {
        requestCounter.beginIncompleteConnection()
    }

    func completePreAuthConnection() {
        requestCounter.completePreAuthConnection()
    }

    func endIncompleteConnection() {
        requestCounter.endIncompleteConnection()
    }

    func beginRequest() -> Bool {
        requestCounter.begin()
    }

    func endRequest() {
        requestCounter.end()
    }

    func reserveBodyBytes(_ count: Int) -> Bool {
        requestCounter.reserveBodyBytes(count)
    }

    func releaseBodyBytes(_ count: Int) {
        requestCounter.releaseBodyBytes(count)
    }

    func reserveUpstreamExchange(
        responseSpoolBytes: Int,
        openStreamingResponse: Bool = false
    ) -> ConsumeEndpointResourceReservation? {
        requestCounter.reserveUpstreamExchange(
            responseSpoolBytes: responseSpoolBytes,
            openStreamingResponse: openStreamingResponse
        )
    }

    func releaseUpstreamExchange(_ reservation: ConsumeEndpointResourceReservation) {
        requestCounter.releaseUpstreamExchange(reservation)
    }

    func statusPayload() -> [String: Any] {
        let resourceSnapshot = requestCounter.resourceSnapshot()
        let diagnosticSnapshot = diagnostics.snapshot()
        var payload: [String: Any] = [
            "schema_version": "local_consumer_endpoint.status.v1",
            "process_launch_id": launchID,
            "bound_url": boundURL,
            "upstream_gateway_origin": upstreamOrigin,
            "credential_source_class": credentialSourceClass,
            "credential_state": credentialCustody.currentState().rawValue,
            "model_allowlist": modelAllowlist,
            "local_auth_state": "required",
            "active_request_count": requestCounter.current(),
            "buffered_request_body_bytes": resourceSnapshot.bufferedBodyBytes,
            "response_spool_bytes": resourceSnapshot.responseSpoolBytes,
            "upstream_worker_task_count": resourceSnapshot.upstreamWorkerTasks,
            "upstream_socket_descriptor_count": resourceSnapshot.upstreamSocketDescriptors,
            "open_streaming_response_count": resourceSnapshot.openStreamingResponses,
            "last_successful_upstream_contact_at": diagnosticSnapshot.lastSuccessfulUpstreamContactAt ?? NSNull(),
            "error_ring": diagnosticSnapshot.errorRing,
            "privacy_class": privacy == nil ? NSNull() : "operator_constrained_beta_v1",
            "privacy_assurance_required": privacy?.requiredAssurance as Any? ?? NSNull(),
            "privacy_directory_key_fingerprint": privacy?.directoryKeyFingerprint as Any? ?? NSNull(),
            "privacy_assurance": diagnosticSnapshot.privacyAssurance as Any? ?? NSNull(),
        ]
        for (key, value) in budget.statusFields(
            trustedPricing: trustedPricing.revalidated(now: now()),
            pricingEstimateExceeded: pricingAdmissionGate.isEstimateExceeded()
        ) {
            payload[key] = value
        }
        return payload
    }
}

final class ConsumeStatusDiagnostics: @unchecked Sendable {
    private let lock = NSLock()
    private var lastSuccessfulUpstreamContactAt: String?
    private var errorRing: [[String: Any]] = []
    private var privacyAssurance: String?

    func recordVerifiedPrivacyAssurance(_ assurance: String) {
        guard assurance == "code_bound_attested" || assurance == "device_bound_self_attested_beta" else { return }
        lock.lock()
        privacyAssurance = assurance
        lock.unlock()
    }

    private static let maxErrorEntries = 100
    private static let minErrorEntries = 5
    private static let maxTotalBytes = 8 * 1024
    private static let maxDiagnosticBodyBytes = 64 * 1024
    private static let maxFieldBytes = [
        "error_type": 48,
        "error_code": 64,
        "canonical_request_id": 40,
    ]

    func recordLocalError(code: String) {
        append(errorType: "macprovider_local_error", errorCode: code, canonicalRequestID: nil)
    }

    func recordUpstreamContact(at date: Date) {
        lock.lock()
        lastSuccessfulUpstreamContactAt = ConsumeEndpointStatus.iso8601(date)
        lock.unlock()
    }

    func recordUpstreamError(response: ConsumeUpstreamResponse) {
        guard response.statusCode >= 400 else { return }
        let headerRequestID = Self.firstRequestID(in: response.headers)
        guard response.body.count <= Self.maxDiagnosticBodyBytes else {
            append(
                errorType: "upstream_error",
                errorCode: "upstream_http_error",
                canonicalRequestID: Self.canonicalRequestID(headerRequestID)
            )
            return
        }
        let parsed = Self.upstreamErrorFields(response.body)
        append(
            errorType: Self.safeErrorClass(parsed.errorType, fallback: "upstream_error"),
            errorCode: Self.safeErrorClass(parsed.errorCode, fallback: "upstream_http_error"),
            canonicalRequestID: Self.canonicalRequestID(headerRequestID ?? parsed.requestID)
        )
    }

    func snapshot() -> (lastSuccessfulUpstreamContactAt: String?, errorRing: [[String: Any]], privacyAssurance: String?) {
        lock.lock()
        defer { lock.unlock() }
        return (lastSuccessfulUpstreamContactAt, errorRing, privacyAssurance)
    }

    private func append(errorType: String, errorCode: String, canonicalRequestID: String?) {
        var truncated = false
        var entry: [String: Any] = [
            "error_type": Self.boundedField(errorType, key: "error_type", truncated: &truncated),
            "error_code": Self.boundedField(errorCode, key: "error_code", truncated: &truncated),
        ]
        if let canonicalRequestID {
            entry["canonical_request_id"] = Self.boundedField(
                canonicalRequestID,
                key: "canonical_request_id",
                truncated: &truncated
            )
        }
        entry["truncated"] = truncated

        lock.lock()
        errorRing.append(entry)
        pruneLocked()
        lock.unlock()
    }

    private func pruneLocked() {
        while errorRing.count > Self.maxErrorEntries {
            errorRing.removeFirst()
        }
        while errorRing.count > Self.minErrorEntries && Self.encodedBytes(errorRing) > Self.maxTotalBytes {
            errorRing.removeFirst()
        }
    }

    private static func boundedField(_ value: String, key: String, truncated: inout Bool) -> String {
        let maximum = maxFieldBytes[key] ?? 64
        guard value.utf8.count > maximum else { return value }
        truncated = true
        var output = ""
        output.reserveCapacity(maximum)
        for scalar in value.unicodeScalars {
            let next = String(scalar)
            guard output.utf8.count + next.utf8.count <= maximum else { break }
            output.append(next)
        }
        return output
    }

    private static func encodedBytes(_ ring: [[String: Any]]) -> Int {
        (try? JSONSerialization.data(withJSONObject: ring, options: []).count) ?? Int.max
    }

    private static func upstreamErrorFields(_ body: Data) -> (errorType: String?, errorCode: String?, requestID: String?) {
        guard let text = String(data: body, encoding: .utf8),
              case .object(let root) = try? StrictJSONParser.parse(text),
              case .object(let error)? = root["error"] else {
            return (nil, nil, nil)
        }
        let errorType = stringValue(error["type"])
        let errorCode = stringValue(error["code"])
        let requestID = stringValue(error["request_id"])
        return (errorType, errorCode, requestID)
    }

    private static func stringValue(_ value: JSONValue?) -> String? {
        guard case .string(let string)? = value else { return nil }
        return string.isEmpty ? nil : string
    }

    private static func firstRequestID(in headers: [(String, String)]) -> String? {
        for preferred in ["x-macprovider-request-id", "x-request-id", "openai-request-id"] {
            if let value = headers.first(where: { name, _ in name.caseInsensitiveCompare(preferred) == .orderedSame })?.1,
               !value.isEmpty {
                return value
            }
        }
        return nil
    }

    private static func canonicalRequestID(_ requestID: String?) -> String? {
        guard let requestID, !requestID.isEmpty else { return nil }
        let digest = SHA256.hash(data: Data(requestID.utf8))
        return "sha256:" + digest.prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    private static func safeErrorClass(_ value: String?, fallback: String) -> String {
        guard let value,
              !value.isEmpty,
              value.unicodeScalars.allSatisfy({ scalar in
                scalar.value == 95 || scalar.value == 45 || scalar.value == 46 ||
                    (97...122).contains(scalar.value) ||
                    (48...57).contains(scalar.value)
              }) else {
            return fallback
        }
        return value
    }
}

final class ConsumeTrustedPricingStore: @unchecked Sendable {
    private let lock = NSLock()
    private var state: ConsumeTrustedPricingState

    init(_ state: ConsumeTrustedPricingState) {
        self.state = state
    }

    func revalidated(now: Date) -> ConsumeTrustedPricingState {
        lock.lock()
        defer { lock.unlock() }
        let revalidated = state.revalidated(now: now)
        state = revalidated
        return revalidated
    }
}

final class ConsumeCredentialCustody: @unchecked Sendable {
    private let lock = NSLock()
    private let status: ConsumeCredentialStatus
    private var credentialBytes: Data

    init(credential: ConsumeCredential) {
        self.status = credential.status
        self.credentialBytes = credential.bytes
    }

    init(status: ConsumeCredentialStatus) {
        self.status = status
        self.credentialBytes = Data()
    }

    deinit {
        credentialBytes.resetBytes(in: 0..<credentialBytes.count)
    }

    func currentState() -> ConsumeCredentialState {
        lock.lock()
        defer { lock.unlock() }
        return status.currentState()
    }

    func upstreamBearerToken() -> String? {
        lock.lock()
        defer { lock.unlock() }
        guard status.currentState() == .loaded,
              let token = String(data: credentialBytes, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
              !token.isEmpty else {
            return nil
        }
        return token
    }
}

enum ConsumeLocalLimits {
    static let requestLineBytes = 8 * 1024
    static let requestTargetBytes = 2 * 1024
    static let headerCount = 96
    static let headerBytes = 64 * 1024
    static let bodyBytes = 1 * 1024 * 1024
    static let nonStreamingResponseSpoolBytes = bodyBytes * 2
    static let sseEventLineBytes = 64 * 1024
    static let sseEventFrameBytes = 256 * 1024
    static let sseEventBlocks = 4096
    static let headerReadTimeout: TimeAmount = .seconds(5)
    static let requestReadTimeout: TimeAmount = .seconds(15)
    static let bodyIdleTimeout: TimeAmount = .seconds(5)

    static var httpDecoderLimitConfiguration: NIOHTTPDecoderLimitConfiguration {
        var configuration = NIOHTTPDecoderLimitConfiguration()
        configuration.maxHeaderFieldSize = headerBytes
        configuration.maxHeaderListSize = headerBytes
        configuration.maxHeaderFieldCount = headerCount
        return configuration
    }
}

enum ConsumeLocalEndpoint: Sendable {
    case status
    case models
    case chatCompletions
    case responses
    case messages

    var privacyFamily: String? {
        switch self {
        case .chatCompletions: return "chat_completions"
        case .responses: return "responses"
        case .messages: return "messages"
        case .status, .models: return nil
        }
    }

    var path: String {
        switch self {
        case .chatCompletions: return "/v1/chat/completions"
        case .responses: return "/v1/responses"
        case .messages: return "/v1/messages"
        case .status: return "/v1/status"
        case .models: return "/v1/models"
        }
    }
}

struct ConsumeValidatedRequest {
    let endpoint: ConsumeLocalEndpoint
}

struct ConsumeEndpointResourceReservation: Sendable {
    let responseSpoolBytes: Int
    let upstreamWorkerTasks: Int
    let upstreamSocketDescriptors: Int
    let openStreamingResponses: Int
}

struct ConsumeEndpointResourceSnapshot: Sendable {
    let bufferedBodyBytes: Int
    let responseSpoolBytes: Int
    let upstreamWorkerTasks: Int
    let upstreamSocketDescriptors: Int
    let openStreamingResponses: Int
}

final class ConsumeEndpointRequestCounter: @unchecked Sendable {
    private let lock = NSLock()
    private let maxIncompleteConnections: Int
    private let maxActiveRequests: Int
    private let maxBufferedBodyBytes: Int
    private let maxResponseSpoolBytes: Int
    private let maxOpenStreamingResponses: Int
    private let maxUpstreamWorkerTasks: Int
    private let maxUpstreamSocketDescriptors: Int
    private var incompleteConnections = 0
    private var value = 0
    private var bufferedBodyBytes = 0
    private var responseSpoolBytes = 0
    private var openStreamingResponses = 0
    private var upstreamWorkerTasks = 0
    private var upstreamSocketDescriptors = 0

    init(
        maxIncompleteConnections: Int = 16,
        maxActiveRequests: Int = 32,
        maxBufferedBodyBytes: Int = 8 * 1024 * 1024,
        maxResponseSpoolBytes: Int = 8 * 1024 * 1024,
        maxOpenStreamingResponses: Int = 16,
        maxUpstreamWorkerTasks: Int = 32,
        maxUpstreamSocketDescriptors: Int = 32
    ) {
        self.maxIncompleteConnections = maxIncompleteConnections
        self.maxActiveRequests = maxActiveRequests
        self.maxBufferedBodyBytes = maxBufferedBodyBytes
        self.maxResponseSpoolBytes = maxResponseSpoolBytes
        self.maxOpenStreamingResponses = maxOpenStreamingResponses
        self.maxUpstreamWorkerTasks = maxUpstreamWorkerTasks
        self.maxUpstreamSocketDescriptors = maxUpstreamSocketDescriptors
    }

    func beginIncompleteConnection() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard incompleteConnections < maxIncompleteConnections else { return false }
        incompleteConnections += 1
        return true
    }

    func completePreAuthConnection() {
        lock.lock()
        if incompleteConnections > 0 {
            incompleteConnections -= 1
        }
        lock.unlock()
    }

    func endIncompleteConnection() {
        completePreAuthConnection()
    }

    func begin() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard value < maxActiveRequests else { return false }
        value += 1
        return true
    }

    func end() {
        lock.lock()
        value = max(0, value - 1)
        lock.unlock()
    }

    func reserveBodyBytes(_ count: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard count >= 0,
              bufferedBodyBytes <= maxBufferedBodyBytes - count else {
            return false
        }
        bufferedBodyBytes += count
        return true
    }

    func releaseBodyBytes(_ count: Int) {
        lock.lock()
        bufferedBodyBytes = max(0, bufferedBodyBytes - max(0, count))
        lock.unlock()
    }

    func reserveUpstreamExchange(
        responseSpoolBytes count: Int,
        openStreamingResponse: Bool = false
    ) -> ConsumeEndpointResourceReservation? {
        lock.lock()
        defer { lock.unlock() }
        let streamingSlots = openStreamingResponse ? 1 : 0
        guard count >= 0,
              responseSpoolBytes <= maxResponseSpoolBytes - count,
              openStreamingResponses <= maxOpenStreamingResponses - streamingSlots,
              upstreamWorkerTasks < maxUpstreamWorkerTasks,
              upstreamSocketDescriptors < maxUpstreamSocketDescriptors else {
            return nil
        }
        responseSpoolBytes += count
        openStreamingResponses += streamingSlots
        upstreamWorkerTasks += 1
        upstreamSocketDescriptors += 1
        return ConsumeEndpointResourceReservation(
            responseSpoolBytes: count,
            upstreamWorkerTasks: 1,
            upstreamSocketDescriptors: 1,
            openStreamingResponses: streamingSlots
        )
    }

    func releaseUpstreamExchange(_ reservation: ConsumeEndpointResourceReservation) {
        lock.lock()
        responseSpoolBytes = max(0, responseSpoolBytes - max(0, reservation.responseSpoolBytes))
        openStreamingResponses = max(0, openStreamingResponses - max(0, reservation.openStreamingResponses))
        upstreamWorkerTasks = max(0, upstreamWorkerTasks - max(0, reservation.upstreamWorkerTasks))
        upstreamSocketDescriptors = max(0, upstreamSocketDescriptors - max(0, reservation.upstreamSocketDescriptors))
        lock.unlock()
    }

    func beginStreamingResponse() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard openStreamingResponses < maxOpenStreamingResponses else { return false }
        openStreamingResponses += 1
        return true
    }

    func endStreamingResponse() {
        lock.lock()
        openStreamingResponses = max(0, openStreamingResponses - 1)
        lock.unlock()
    }

    func current() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func resourceSnapshot() -> ConsumeEndpointResourceSnapshot {
        lock.lock()
        defer { lock.unlock() }
        return ConsumeEndpointResourceSnapshot(
            bufferedBodyBytes: bufferedBodyBytes,
            responseSpoolBytes: responseSpoolBytes,
            upstreamWorkerTasks: upstreamWorkerTasks,
            upstreamSocketDescriptors: upstreamSocketDescriptors,
            openStreamingResponses: openStreamingResponses
        )
    }
}

struct ConsumeEndpointStatus {
    private static let testStderrSink = ConsumeEndpointStatusSink()

    static func writeStartup(
        boundURL: String,
        localToken: String,
        upstreamOrigin: String,
        modelAllowlist: [String],
        budget: ConsumeBudgetConfig = .unconfigured,
        credentialSourceClass: String,
        credentialState: String
    ) {
        let sample = modelAllowlist.prefix(5).joined(separator: ",")
        let allowlistSummary = modelAllowlist.isEmpty
            ? "count=0 warning=empty_model_allowlist"
            : "count=\(modelAllowlist.count) sample=\(sample)"
        var fields = [
            "local_consumer_endpoint=started",
            "base_url=\(boundURL)",
            "local_token=\(localToken)",
            "upstream_gateway_origin=\(upstreamOrigin)",
            "model_allowlist=\(allowlistSummary)",
            "budget_mode=\(budget.mode.startupName)",
            "unpriced_override=\(budget.allowUnpriced)",
        ]
        if !budget.localWarningTokens.isEmpty {
            fields.append("warnings=\(budget.localWarningTokens.joined(separator: ","))")
        }
        fields.append("credential_source_class=\(credentialSourceClass)")
        fields.append("credential_state=\(credentialState)")
        writeStderr(fields.joined(separator: " ") + "\n")
    }

    static func writeStderr(_ text: String) {
        if testStderrSink.write(text) {
            return
        }
        FileHandle.standardError.write(Data(text.utf8))
    }

    static func replaceStderrSinkForTesting(_ sink: ((String) -> Void)?) -> (() -> Void) {
        let previous = testStderrSink.replace(sink)
        return {
            _ = testStderrSink.replace(previous)
        }
    }

    static func iso8601(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }
}

final class ConsumeEndpointStatusSink: @unchecked Sendable {
    private let lock = NSLock()
    private var sink: ((String) -> Void)?

    func replace(_ next: ((String) -> Void)?) -> ((String) -> Void)? {
        lock.lock()
        defer { lock.unlock() }
        let previous = sink
        sink = next
        return previous
    }

    func write(_ text: String) -> Bool {
        lock.lock()
        let current = sink
        lock.unlock()
        guard let current else { return false }
        current(text)
        return true
    }
}

struct ConsumeLocalServer {
    let bindAddress: String
    let port: Int
    let runtime: ConsumeEndpointRuntime
    let onListening: @Sendable () throws -> Void

    func run(stopAfterListening: Bool = false) throws {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        defer { try? group.syncShutdownGracefully() }
        let bootstrap = ServerBootstrap(group: group)
            .serverChannelOption(ChannelOptions.backlog, value: 16)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 0)
            .childChannelInitializer { channel in
                channel.pipeline.addHandler(ConsumeStartLineLimitHandler()).flatMap {
                    channel.pipeline.configureHTTPServerPipeline(
                        withDecoderLimitConfiguration: ConsumeLocalLimits.httpDecoderLimitConfiguration
                    )
                }.flatMap {
                    channel.pipeline.addHandler(ConsumeLocalHandler(runtime: runtime))
                }
            }
        let channel: Channel
        do {
            channel = try bootstrap.bind(host: bindAddress, port: port).wait()
        } catch {
            throw ConsumeStartupError(code: "local_bind_rejected")
        }
        do {
            try onListening()
        } catch {
            try? channel.close().wait()
            throw error
        }
        if stopAfterListening {
            try channel.close().wait()
            return
        }
        try channel.closeFuture.wait()
    }
}

final class ConsumeStartLineLimitHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer
    typealias InboundOut = ByteBuffer

    private var startLineComplete = false
    private var bufferedBytes: [UInt8] = []

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        guard !startLineComplete else {
            context.fireChannelRead(data)
            return
        }
        let bytes = Array(unwrapInboundIn(data).readableBytesView)
        for (index, byte) in bytes.enumerated() {
            bufferedBytes.append(byte)
            guard bufferedBytes.count <= ConsumeLocalLimits.requestLineBytes || byte == 0x0A else {
                context.close(promise: nil)
                return
            }
            if byte == 0x0A {
                var line = bufferedBytes
                line.removeLast()
                if line.last == 0x0D {
                    line.removeLast()
                }
                guard Self.isAllowedStartLine(line) else {
                    context.close(promise: nil)
                    return
                }
                startLineComplete = true
                if index + 1 < bytes.count {
                    bufferedBytes.append(contentsOf: bytes[(index + 1)...])
                }
                var forwarded = context.channel.allocator.buffer(capacity: bufferedBytes.count)
                forwarded.writeBytes(bufferedBytes)
                bufferedBytes.removeAll(keepingCapacity: false)
                context.fireChannelRead(wrapInboundOut(forwarded))
                return
            }
        }
    }

    private static func isAllowedStartLine(_ line: [UInt8]) -> Bool {
        guard line.count <= ConsumeLocalLimits.requestLineBytes,
              let methodEnd = line.firstIndex(of: 0x20) else {
            return false
        }
        let method = line[..<methodEnd]
        guard !method.isEmpty,
              method.allSatisfy(isMethodTokenByte) else {
            return false
        }
        let targetStart = methodEnd + 1
        guard targetStart < line.endIndex,
              let targetEnd = line[targetStart...].firstIndex(of: 0x20),
              targetEnd > targetStart,
              targetEnd - targetStart <= ConsumeLocalLimits.requestTargetBytes else {
            return false
        }
        let versionStart = targetEnd + 1
        guard versionStart < line.endIndex,
              !line[versionStart...].contains(0x20) else {
            return false
        }
        return Array(line[versionStart...]) == Array("HTTP/1.0".utf8)
            || Array(line[versionStart...]) == Array("HTTP/1.1".utf8)
    }

    private static func isMethodTokenByte(_ byte: UInt8) -> Bool {
        switch byte {
        case 0x41...0x5A:
            return true
        default:
            return false
        }
    }
}

final class ConsumeLocalHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = HTTPServerRequestPart
    typealias OutboundOut = HTTPServerResponsePart

    private let runtime: ConsumeEndpointRuntime
    private var requestHead: HTTPRequestHead?
    private var validatedRequest: ConsumeValidatedRequest?
    private var requestBody = Data()
    private var connectionIsIncompletePreAuth = false
    private var requestIsActive = false
    private var reservedBodyBytes = 0
    private var upstreamResourceReservation: ConsumeEndpointResourceReservation?
    private var upstreamForwardIsPending = false
    private var upstreamForwardWasDispatched = false
    private var channelInactiveWhileUpstreamPending = false
    private var responseStarted = false
    private var streamingTerminalErrorStarted = false
    private var upstreamCancellationHandle: ConsumeUpstreamCancellationHandle?
    private var headerDeadlineTask: Scheduled<Void>?
    private var requestDeadlineTask: Scheduled<Void>?
    private var bodyIdleDeadlineTask: Scheduled<Void>?
    private var channelForDeadline: Channel?

    init(runtime: ConsumeEndpointRuntime) {
        self.runtime = runtime
    }

    func channelActive(context: ChannelHandlerContext) {
        guard runtime.beginIncompleteConnection() else {
            context.close(promise: nil)
            return
        }
        connectionIsIncompletePreAuth = true
        channelForDeadline = context.channel
        headerDeadlineTask = context.eventLoop.scheduleTask(in: ConsumeLocalLimits.headerReadTimeout) { [weak self] in
            self?.closeIfHeaderMissing()
        }
        context.fireChannelActive()
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        switch unwrapInboundIn(data) {
        case .head(let head):
            headerDeadlineTask?.cancel()
            headerDeadlineTask = nil
            requestHead = head
            completeIncompletePreAuthConnection()
            guard runtime.beginRequest() else {
                writeLocalError(context: context, status: .serviceUnavailable, code: "local_endpoint_busy")
                return
            }
            requestIsActive = true
            startRequestDeadline(context: context)
            handleHead(head, context: context)
        case .body(var buffer):
            guard !responseStarted else { return }
            guard requestBody.count + buffer.readableBytes <= ConsumeLocalLimits.bodyBytes else {
                writeLocalError(context: context, status: .payloadTooLarge, code: "local_request_too_large")
                return
            }
            let readableBytes = buffer.readableBytes
            guard runtime.reserveBodyBytes(readableBytes) else {
                writeLocalError(context: context, status: .serviceUnavailable, code: "local_endpoint_busy")
                return
            }
            if let bytes = buffer.readBytes(length: buffer.readableBytes) {
                requestBody.append(contentsOf: bytes)
                reservedBodyBytes += bytes.count
                refreshBodyIdleDeadline(context: context)
            } else {
                runtime.releaseBodyBytes(readableBytes)
            }
        case .end:
            cancelPostHeaderDeadlines()
            guard let head = requestHead else {
                context.close(promise: nil)
                return
            }
            guard !responseStarted else {
                endRequestIfNeeded()
                return
            }
            handleEnd(head: head, context: context)
            if !upstreamForwardIsPending {
                endRequestIfNeeded()
            }
        }
    }

    func channelInactive(context: ChannelHandlerContext) {
        headerDeadlineTask?.cancel()
        headerDeadlineTask = nil
        cancelPostHeaderDeadlines()
        channelForDeadline = nil
        if connectionIsIncompletePreAuth {
            runtime.endIncompleteConnection()
            connectionIsIncompletePreAuth = false
        }
        if upstreamForwardIsPending {
            channelInactiveWhileUpstreamPending = true
            upstreamCancellationHandle?.cancel()
            if !upstreamForwardWasDispatched {
                releaseUpstreamResourcesIfNeeded()
                endRequestIfNeeded()
            }
        }
        if !upstreamForwardIsPending {
            endRequestIfNeeded()
        }
    }

    private func handleHead(_ head: HTTPRequestHead, context: ChannelHandlerContext) {
        if head.method == .HEAD {
            writeHeadOnly(context: context, status: .methodNotAllowed, code: "local_endpoint_unsupported")
            return
        }
        if let error = validatePreAuthBoundsAndFraming(head) {
            writeLocalError(context: context, status: error.status, code: error.code)
            return
        }
        if let error = validateBrowserOrigin(head) {
            writeLocalError(context: context, status: error.status, code: error.code)
            return
        }
        let statusNoStore = head.method == .GET && head.uri == "/v1/status"
        guard runtime.tokenVerifier.verify(headers: head.headers) else {
            writeLocalError(
                context: context,
                status: .unauthorized,
                code: "local_auth_required",
                extraHeaders: statusNoStore ? [("cache-control", "no-store")] : []
            )
            return
        }
        do {
            validatedRequest = try validateEndpoint(head)
        } catch let error as ConsumeLocalValidationError {
            writeLocalError(context: context, status: error.status, code: error.code)
        } catch {
            writeLocalError(context: context, status: .badRequest, code: "local_invalid_request")
        }
    }

    private func handleEnd(head: HTTPRequestHead, context: ChannelHandlerContext) {
        guard let validatedRequest else {
            return
        }
        switch validatedRequest.endpoint {
        case .status:
            guard requestBody.isEmpty else {
                writeLocalError(context: context, status: .badRequest, code: "local_invalid_request")
                return
            }
            writeJSON(
                context: context,
                status: .ok,
                body: runtime.statusPayload(),
                extraHeaders: [("cache-control", "no-store")]
            )
        case .models:
            guard requestBody.isEmpty else {
                writeLocalError(context: context, status: .badRequest, code: "local_invalid_request")
                return
            }
            writeLocalModels(context: context)
        case .chatCompletions, .responses, .messages:
            guard let parsed = parseLocalBody(head: head, body: requestBody, requiresJSONObject: true, context: context) else {
                return
            }
            guard let model = parsed.objectString("model"),
                  runtime.modelAllowlist.contains(model) else {
                writeLocalError(context: context, status: .badRequest, code: "local_model_not_allowed")
                return
            }
            if runtime.privacy != nil {
                forwardPrivateRequest(endpoint: validatedRequest.endpoint, parsed: parsed, model: model, context: context)
                return
            }
            writeLocalChatAdmissionFailure(
                model: model,
                request: parsed,
                bodyByteCount: requestBody.count,
                context: context
            )
        }
    }

    private func validatePreAuthBoundsAndFraming(_ head: HTTPRequestHead) -> ConsumeLocalValidationError? {
        let requestLineBytes = "\(head.method.rawValue) \(head.uri) HTTP/\(head.version.major).\(head.version.minor)".utf8.count
        guard requestLineBytes <= ConsumeLocalLimits.requestLineBytes,
              head.uri.utf8.count <= ConsumeLocalLimits.requestTargetBytes else {
            return ConsumeLocalValidationError(status: .payloadTooLarge, code: "local_request_too_large")
        }
        var headerBytes = 0
        var headerCount = 0
        for (name, value) in head.headers {
            headerCount += 1
            headerBytes += name.utf8.count + value.utf8.count + 4
        }
        guard headerCount <= ConsumeLocalLimits.headerCount,
              headerBytes <= ConsumeLocalLimits.headerBytes else {
            return ConsumeLocalValidationError(status: .payloadTooLarge, code: "local_request_too_large")
        }
        let contentLengths = head.headers["content-length"]
        guard contentLengths.count <= 1 else {
            return ConsumeLocalValidationError(status: .badRequest, code: "local_invalid_request")
        }
        for value in contentLengths {
            let normalized = value.trimmingCharacters(in: .whitespaces)
            guard normalized.range(of: #"^[0-9]+$"#, options: .regularExpression) != nil,
                  !value.contains(","),
                  let length = Int(normalized) else {
                return ConsumeLocalValidationError(status: .badRequest, code: "local_invalid_request")
            }
            guard length <= ConsumeLocalLimits.bodyBytes else {
                return ConsumeLocalValidationError(status: .payloadTooLarge, code: "local_request_too_large")
            }
        }
        let transferTokens = head.headers["transfer-encoding"]
            .flatMap { value in
                value.split(separator: ",", omittingEmptySubsequences: false)
                    .map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
            }
        guard transferTokens.allSatisfy({ !$0.isEmpty }) else {
            return ConsumeLocalValidationError(status: .badRequest, code: "local_invalid_request")
        }
        guard contentLengths.isEmpty || transferTokens.isEmpty else {
            return ConsumeLocalValidationError(status: .badRequest, code: "local_invalid_request")
        }
        guard transferTokens.isEmpty || transferTokens == ["chunked"] else {
            return ConsumeLocalValidationError(status: .badRequest, code: "local_invalid_request")
        }
        return nil
    }

    private func validateBrowserOrigin(_ head: HTTPRequestHead) -> ConsumeLocalValidationError? {
        if head.method == .OPTIONS,
           !head.headers[canonicalForm: "access-control-request-method"].isEmpty {
            return ConsumeLocalValidationError(status: .badRequest, code: "local_invalid_request")
        }
        var origins: [String] = []
        for (name, value) in head.headers where name.caseInsensitiveCompare("origin") == .orderedSame {
            origins.append(value)
        }
        guard origins.count <= 1 else {
            return ConsumeLocalValidationError(status: .badRequest, code: "local_invalid_request")
        }
        if let origin = origins.first {
            let normalized = origin.trimmingCharacters(in: .whitespacesAndNewlines)
            guard normalized == origin,
                  origin != "null",
                  !origin.contains(","),
                  origin == runtime.boundURL else {
                return ConsumeLocalValidationError(status: .badRequest, code: "local_invalid_request")
            }
        }
        for site in head.headers[canonicalForm: "sec-fetch-site"] {
            let normalized = site.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard normalized == "same-origin" || normalized == "none" else {
                return ConsumeLocalValidationError(status: .badRequest, code: "local_invalid_request")
            }
        }
        return nil
    }

    private func validateEndpoint(_ head: HTTPRequestHead) throws -> ConsumeValidatedRequest {
        let target = try decodeExactRequestTarget(head.uri)
        switch (head.method, target) {
        case (.GET, "/v1/status"):
            return ConsumeValidatedRequest(endpoint: .status)
        case (.GET, "/v1/models"):
            return ConsumeValidatedRequest(endpoint: .models)
        case (.POST, "/v1/chat/completions"):
            return ConsumeValidatedRequest(endpoint: .chatCompletions)
        case (.POST, "/v1/responses") where runtime.privacy != nil:
            return ConsumeValidatedRequest(endpoint: .responses)
        case (.POST, "/v1/messages") where runtime.privacy != nil:
            return ConsumeValidatedRequest(endpoint: .messages)
        case (.POST, "/v1/status"), (.POST, "/v1/models"), (.GET, "/v1/chat/completions"):
            throw ConsumeLocalValidationError(status: .methodNotAllowed, code: "local_endpoint_unsupported")
        default:
            throw ConsumeLocalValidationError(status: .notFound, code: "local_endpoint_unsupported")
        }
    }

    private func decodeExactRequestTarget(_ rawTarget: String) throws -> String {
        guard rawTarget.first == "/" else {
            throw ConsumeLocalValidationError(status: .badRequest, code: "local_invalid_request")
        }
        if let hash = rawTarget.firstIndex(of: "#"), hash != rawTarget.endIndex {
            throw ConsumeLocalValidationError(status: .badRequest, code: "local_invalid_request")
        }
        if let query = rawTarget.firstIndex(of: "?") {
            let afterQuery = rawTarget.index(after: query)
            guard afterQuery == rawTarget.endIndex else {
                throw ConsumeLocalValidationError(status: .badRequest, code: "local_invalid_request")
            }
            throw ConsumeLocalValidationError(status: .badRequest, code: "local_invalid_request")
        }
        guard !rawTarget.contains("\\") else {
            throw ConsumeLocalValidationError(status: .badRequest, code: "local_invalid_request")
        }
        let lowercase = rawTarget.lowercased()
        guard !lowercase.contains("%2f"), !lowercase.contains("%5c") else {
            throw ConsumeLocalValidationError(status: .badRequest, code: "local_invalid_request")
        }
        let decoded = try percentDecodePath(rawTarget)
        guard decoded == rawTarget else {
            throw ConsumeLocalValidationError(status: .badRequest, code: "local_invalid_request")
        }
        let components = decoded.split(separator: "/", omittingEmptySubsequences: false)
        guard !decoded.contains("//"),
              !components.contains("."),
              !components.contains("..") else {
            throw ConsumeLocalValidationError(status: .badRequest, code: "local_invalid_request")
        }
        return decoded
    }

    private func percentDecodePath(_ rawPath: String) throws -> String {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(rawPath.utf8.count)
        var index = rawPath.utf8.startIndex
        while index < rawPath.utf8.endIndex {
            let byte = rawPath.utf8[index]
            if byte == 0x25 {
                let first = rawPath.utf8.index(after: index)
                guard first < rawPath.utf8.endIndex else {
                    throw ConsumeLocalValidationError(status: .badRequest, code: "local_invalid_request")
                }
                let second = rawPath.utf8.index(after: first)
                guard second < rawPath.utf8.endIndex,
                      let high = hex(rawPath.utf8[first]),
                      let low = hex(rawPath.utf8[second]) else {
                    throw ConsumeLocalValidationError(status: .badRequest, code: "local_invalid_request")
                }
                bytes.append(high << 4 | low)
                index = rawPath.utf8.index(after: second)
            } else {
                bytes.append(byte)
                index = rawPath.utf8.index(after: index)
            }
            guard bytes.count <= ConsumeLocalLimits.requestTargetBytes else {
                throw ConsumeLocalValidationError(status: .payloadTooLarge, code: "local_request_too_large")
            }
        }
        guard let decoded = String(bytes: bytes, encoding: .utf8) else {
            throw ConsumeLocalValidationError(status: .badRequest, code: "local_invalid_request")
        }
        return decoded
    }

    private func hex(_ byte: UInt8) -> UInt8? {
        switch byte {
        case 48...57:
            return byte - 48
        case 65...70:
            return byte - 55
        case 97...102:
            return byte - 87
        default:
            return nil
        }
    }

    private func validateLocalBody(
        head: HTTPRequestHead,
        body: Data,
        requiresJSONObject: Bool,
        context: ChannelHandlerContext
    ) -> Bool {
        parseLocalBody(head: head, body: body, requiresJSONObject: requiresJSONObject, context: context) != nil
    }

    private func parseLocalBody(
        head: HTTPRequestHead,
        body: Data,
        requiresJSONObject: Bool,
        context: ChannelHandlerContext
    ) -> JSONValue? {
        let encodings = head.headers[canonicalForm: "content-encoding"]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
        guard encodings.isEmpty || encodings == ["identity"] else {
            writeLocalError(context: context, status: HTTPResponseStatus(statusCode: 415), code: "local_content_encoding_unsupported")
            return nil
        }
        guard body.count <= ConsumeLocalLimits.bodyBytes else {
            writeLocalError(context: context, status: .payloadTooLarge, code: "local_request_too_large")
            return nil
        }
        guard !requiresJSONObject || !body.isEmpty,
              let text = String(data: body, encoding: .utf8),
              let parsed = try? StrictJSONParser.parse(text),
              !requiresJSONObject || parsed.isObject else {
            writeLocalError(context: context, status: .badRequest, code: "local_invalid_request")
            return nil
        }
        return parsed
    }

    private struct ForwardingPricingSnapshot {
        let match: ConsumeTrustedRateCardMatch
        let projection: RateCardProjection
        let estimate: ConsumePricedExposureEstimate
        let warningCodes: [String]
    }

    private func forwardingPricingSnapshot(
        model: String,
        request: JSONValue,
        bodyByteCount: Int
    ) throws -> ForwardingPricingSnapshot? {
        let trustedPricing = runtime.trustedPricing.revalidated(now: runtime.now())
        guard case .available(let rateCard) = trustedPricing,
              let pricingMatch = trustedPricing.match(model: model),
              pricingMatch.source != .defaultFallback else {
            return nil
        }
        let estimate = try ConsumePricedExposureEstimator.estimate(
            bodyByteCount: bodyByteCount,
            request: request,
            match: pricingMatch,
            projection: rateCard.projection
        )
        return ForwardingPricingSnapshot(
            match: pricingMatch,
            projection: rateCard.projection,
            estimate: estimate,
            warningCodes: trustedPricing.warningCodes(match: pricingMatch)
        )
    }

    /// Admission reads only bounded routing metadata; the original body is encrypted unchanged.
    private func forwardPrivateRequest(endpoint: ConsumeLocalEndpoint, parsed: JSONValue, model: String, context: ChannelHandlerContext) {
        guard let privacy = runtime.privacy, let family = endpoint.privacyFamily,
              case .object(let object) = parsed else {
            writeLocalError(context: context, status: .badRequest, code: "local_privacy_configuration_rejected")
            return
        }
        let capName = family == "responses" ? "max_output_tokens" : "max_tokens"
        let outputCap: Int
        if case .int(let cap)? = object[capName], cap > 0, cap <= Int(Int32.max) {
            outputCap = cap
        } else if family == "chat_completions", case .int(let cap)? = object["max_completion_tokens"], cap > 0, cap <= Int(Int32.max) {
            outputCap = cap
        } else if family != "messages", object[capName] == nil,
                  object["max_completion_tokens"] == nil {
            outputCap = 4096
        } else {
            writeLocalError(context: context, status: .badRequest, code: "local_privacy_output_cap_required")
            return
        }
        if family == "chat_completions", object["max_tokens"] != nil, object["max_completion_tokens"] != nil {
            writeLocalError(context: context, status: .badRequest, code: "local_invalid_request")
            return
        }
        guard object["stream"] == nil || object["stream"] == .bool(true) || object["stream"] == .bool(false),
              !runtime.pricingAdmissionGate.isEstimateExceeded() else {
            writeLocalError(context: context, status: .badRequest, code: "local_invalid_request")
            return
        }
        let streaming = object["stream"] == .bool(true)
        // Share the buyer's exact envelope caps, including its tokenizer framing
        // allowance; reserving only body bytes would understate permitted usage.
        guard let metadata = try? ConsumePrivacyBuyer.requestMetadata(requestBody, family: family, streaming: streaming),
              metadata.model == model, metadata.outputCap == UInt64(outputCap) else {
            writeLocalError(context: context, status: .badRequest, code: "local_invalid_request")
            return
        }
        guard runtime.budget.mode != .unconfigured else {
            writeLocalError(context: context, status: .badRequest, code: "local_budget_required")
            return
        }
        guard let bearer = runtime.credentialCustody.upstreamBearerToken() else {
            writeLocalError(context: context, status: .unauthorized, code: "local_credential_missing")
            return
        }
        let pricing = runtime.trustedPricing.revalidated(now: runtime.now())
        guard case .available(let rateCard) = pricing,
              let match = pricing.match(model: model), match.source != .defaultFallback,
              let estimate = try? ConsumePricedExposureEstimator.estimate(
                promptTokenUpperBound: Int64(metadata.inputCap),
                completionTokenUpperBound: Int64(metadata.outputCap),
                match: match, projection: rateCard.projection
              ) else {
            writeLocalError(context: context, status: .serviceUnavailable, code: "local_pricing_unavailable")
            return
        }
        if let maxRequest = runtime.budget.maxRequestMicroUSD, estimate.amount > maxRequest {
            writeLocalError(context: context, status: HTTPResponseStatus(statusCode: 402), code: "local_request_cap_exceeded")
            return
        }
        // Privacy responses are authenticated completely before delivery, including SSE.
        guard upstreamResourceReservation == nil,
              let resources = runtime.reserveUpstreamExchange(
                responseSpoolBytes: ConsumeLocalLimits.nonStreamingResponseSpoolBytes,
                openStreamingResponse: streaming
              ) else {
            writeLocalError(context: context, status: .serviceUnavailable, code: "local_endpoint_busy")
            return
        }
        upstreamResourceReservation = resources
        let reservation: (id: String, amount: ConsumeMicroUSD)?
        do {
            if let ledger = runtime.budget.ledger {
                let admission: ConsumeBudgetAdmissionResult
                switch runtime.budget.mode {
                case .budget(let budget):
                    admission = try ledger.reservePricedEstimateForForwarding(runID: runtime.launchID, budget: budget, estimate: estimate.amount, maxRequest: runtime.budget.maxRequestMicroUSD)
                case .noBudget:
                    admission = try ledger.reserveNoBudgetEstimateForForwarding(runID: runtime.launchID, estimate: estimate.amount, maxRequest: runtime.budget.maxRequestMicroUSD)
                case .unconfigured:
                    throw ConsumeBudgetError(code: "local_budget_required")
                }
                switch admission {
                case .reserved(let id, let amount): reservation = (id, amount)
                case .budgetExceeded: throw ConsumeBudgetError(code: "local_budget_exceeded")
                case .requestCapExceeded: throw ConsumeBudgetError(code: "local_request_cap_exceeded")
                case .held: throw ConsumeBudgetError(code: "local_budget_ledger_unavailable")
                }
            } else if runtime.budget.mode == .noBudget {
                reservation = nil
            } else {
                throw ConsumeBudgetError(code: "local_budget_ledger_unavailable")
            }
        } catch {
            releaseUpstreamResourcesIfNeeded()
            let code = (error as? ConsumeBudgetError)?.code ?? "local_budget_ledger_unavailable"
            writeLocalError(context: context, status: HTTPResponseStatus(statusCode: code == "local_budget_exceeded" || code == "local_request_cap_exceeded" ? 402 : 503), code: code)
            return
        }
        let cancellation = ConsumeUpstreamCancellationHandle()
        upstreamCancellationHandle = cancellation
        let request = ConsumeUpstreamRequest(origin: runtime.upstreamOrigin, endpoint: endpoint.path, bearerToken: bearer, body: requestBody, streaming: streaming, cancellation: cancellation)
        let promise = context.eventLoop.makePromise(of: ConsumeUpstreamResponse.self)
        let forwarder = runtime.privacyForwarder
        let task = Task { @Sendable in
            do {
                let response: ConsumeUpstreamResponse
                if let forwarder {
                    response = try await forwarder(request, family)
                } else {
                    response = try await ConsumePrivacyBuyer(directoryPublicKey: privacy.directoryPublicKey, requiredAssurance: privacy.requiredAssurance).forward(request, family: family)
                }
                promise.succeed(response)
            } catch { promise.fail(error) }
        }
        cancellation.setCancel { task.cancel() }
        let contextBox = ConsumeNIOContextBox(context)
        upstreamForwardIsPending = true
        // Conservatively retain resources until the buyer classifies a failure.
        upstreamForwardWasDispatched = true
        promise.futureResult.whenComplete { [weak self] result in
            guard let self else { return }
            defer {
                self.releaseUpstreamResourcesIfNeeded()
                self.upstreamForwardIsPending = false
                self.upstreamForwardWasDispatched = false
                self.upstreamCancellationHandle = nil
                self.endRequestIfNeeded()
            }
            do {
                switch result {
                case .success(let response):
                    guard response.statusCode >= 200, response.statusCode < 300,
                          let verifiedUsage = response.verifiedUsage,
                          let usage = try JSONSerialization.jsonObject(with: verifiedUsage) as? [String: Any],
                          case .object(let parsedUsage) = try JSONValue.parse(usage),
                          response.headers.contains(where: { $0.0.lowercased() == "x-macprovider-privacy-class" && $0.1 == "operator_constrained_beta_v1" }),
                          let assurance = response.headers.first(where: { $0.0.lowercased() == "x-macprovider-privacy-assurance" })?.1,
                          assurance == "device_bound_self_attested_beta" || assurance == "code_bound_attested",
                          privacy.requiredAssurance == nil || privacy.requiredAssurance == assurance else {
                        throw ConsumePrivacyBuyerError.doNotResubmit(code: "local_privacy_verification_failed")
                    }
                    if let reservation, let ledger = self.runtime.budget.ledger {
                        let settlement = try self.settlementAmount(usage: parsedUsage, fallbackEstimate: estimate.amount, pricingMatch: match, projection: rateCard.projection)
                        if settlement.amount > reservation.amount {
                            try ledger.estimateExceeded(runID: self.runtime.launchID, reservationID: reservation.id, reservedAmount: reservation.amount, settledAmount: settlement.amount, reason: "verified_privacy_usage")
                            self.runtime.pricingAdmissionGate.stopForEstimateExceeded()
                        } else {
                            try ledger.settle(runID: self.runtime.launchID, reservationID: reservation.id, reservedAmount: reservation.amount, settledAmount: settlement.amount, reason: "verified_privacy_usage")
                        }
                    }
                    self.runtime.diagnostics.recordVerifiedPrivacyAssurance(assurance)
                    guard !self.channelInactiveWhileUpstreamPending else { return }
                    // No Chat-specific response parser: preserve the authenticated endpoint wire.
                    self.writeUpstreamResponse(response, streaming: streaming, context: contextBox.context, extraHeaders: [("cache-control", "no-store")] + self.warningHeaders(self.runtime.budget.localWarningTokens))
                case .failure(let error): throw error
                }
            } catch {
                let dispatched: Bool
                let code: String
                if case ConsumePrivacyBuyerError.preDispatch(let value) = error {
                    dispatched = false
                    code = value
                } else if case ConsumePrivacyBuyerError.doNotResubmit(let value) = error {
                    dispatched = true
                    code = value
                } else {
                    dispatched = true
                    code = "local_privacy_verification_failed"
                }
                if let reservation, let ledger = self.runtime.budget.ledger {
                    do {
                        if dispatched {
                            try ledger.hold(runID: self.runtime.launchID, reservationID: reservation.id, amount: reservation.amount, reason: "privacy_do_not_resubmit")
                        } else {
                            try ledger.settle(runID: self.runtime.launchID, reservationID: reservation.id, reservedAmount: reservation.amount, settledAmount: .zero, reason: "privacy_pre_dispatch_failed")
                        }
                    } catch {
                        self.runtime.pricingAdmissionGate.stopForEstimateExceeded()
                    }
                }
                guard !self.channelInactiveWhileUpstreamPending else { return }
                var errorBody = self.errorEnvelope(code: code, forwardedUpstream: dispatched)
                if dispatched { errorBody["retry"] = "do_not_resubmit" }
                self.runtime.diagnostics.recordLocalError(code: code)
                // Coding SDKs automatically retry 5xx statuses. A postdispatch
                // uncertainty must be terminal even when an SDK ignores the body.
                let errorHeaders = [("cache-control", "no-store")] + (dispatched ? [("x-should-retry", "false")] : [])
                self.writeJSON(context: contextBox.context, status: HTTPResponseStatus(statusCode: dispatched ? 400 : 503), body: errorBody, extraHeaders: errorHeaders)
            }
        }
    }

    private func writeLocalChatAdmissionFailure(model: String, request: JSONValue, bodyByteCount: Int, context: ChannelHandlerContext) {
        let isStreaming = request.objectBool("stream") == true
        let trustedPricing = runtime.trustedPricing.revalidated(now: runtime.now())
        let pricingMatch = trustedPricing.match(model: model)
        let trustedPricingWarnings = trustedPricing.warningCodes(match: pricingMatch)
        let pricingAdmitsCurrentRequest: Bool
        if let pricingMatch {
            pricingAdmitsCurrentRequest = pricingMatch.source != .defaultFallback
        } else {
            pricingAdmitsCurrentRequest = false
        }
        switch runtime.budget.mode {
        case .unconfigured:
            writeLocalError(context: context, status: .badRequest, code: "local_budget_required")
        case .noBudget:
            guard !runtime.pricingAdmissionGate.isEstimateExceeded() else {
                writeLocalError(context: context, status: .serviceUnavailable, code: "local_estimate_exceeded")
                return
            }
            guard pricingAdmitsCurrentRequest,
                  let pricingMatch,
                  case .available(let rateCard) = trustedPricing else {
                writeLocalError(
                    context: context,
                    status: .serviceUnavailable,
                    code: "local_pricing_unavailable",
                    extraHeaders: warningHeaders(runtime.budget.localWarningTokens)
                )
                return
            }
            let estimate: ConsumePricedExposureEstimate
            do {
                estimate = try ConsumePricedExposureEstimator.estimate(
                    bodyByteCount: bodyByteCount,
                    request: request,
                    match: pricingMatch,
                    projection: rateCard.projection
                )
            } catch {
                writeLocalError(context: context, status: .serviceUnavailable, code: "local_pricing_unavailable")
                return
            }
            if let maxRequest = runtime.budget.maxRequestMicroUSD, estimate.amount > maxRequest {
                writeLocalError(context: context, status: HTTPResponseStatus(statusCode: 402), code: "local_request_cap_exceeded")
                return
            }
            let headers = warningHeaders(runtime.budget.localWarningTokens + trustedPricingWarnings)
            let contextBox = ConsumeNIOContextBox(context)
            resolveUpstreamEndpoint(streaming: isStreaming, context: context, extraHeaders: headers) { [weak self] endpoint in
                guard let self else { return false }
                guard !self.channelInactiveWhileUpstreamPending else { return false }
                guard !self.runtime.pricingAdmissionGate.isEstimateExceeded() else {
                    self.writeLocalError(context: contextBox.context, status: .serviceUnavailable, code: "local_estimate_exceeded")
                    return false
                }
                let currentPricing: ForwardingPricingSnapshot
                do {
                    guard let snapshot = try self.forwardingPricingSnapshot(
                        model: model,
                        request: request,
                        bodyByteCount: bodyByteCount
                    ) else {
                        self.writeLocalError(
                            context: contextBox.context,
                            status: .serviceUnavailable,
                            code: "local_pricing_unavailable",
                            extraHeaders: self.warningHeaders(self.runtime.budget.localWarningTokens)
                        )
                        return false
                    }
                    currentPricing = snapshot
                } catch {
                    self.writeLocalError(context: contextBox.context, status: .serviceUnavailable, code: "local_pricing_unavailable")
                    return false
                }
                if let maxRequest = self.runtime.budget.maxRequestMicroUSD, currentPricing.estimate.amount > maxRequest {
                    self.writeLocalError(context: contextBox.context, status: HTTPResponseStatus(statusCode: 402), code: "local_request_cap_exceeded")
                    return false
                }
                let currentHeaders = self.warningHeaders(self.runtime.budget.localWarningTokens + currentPricing.warningCodes)
                guard let bearerToken = self.runtime.credentialCustody.upstreamBearerToken() else {
                    self.writeLocalError(
                        context: contextBox.context,
                        status: .unauthorized,
                        code: "local_credential_missing",
                        extraHeaders: currentHeaders
                    )
                    return false
                }
                guard !self.runtime.pricingAdmissionGate.isEstimateExceeded() else {
                    self.writeLocalError(context: contextBox.context, status: .serviceUnavailable, code: "local_estimate_exceeded")
                    return false
                }
                if let ledger = self.runtime.budget.ledger {
                    do {
                        switch try ledger.reserveNoBudgetEstimateForForwarding(
                            runID: self.runtime.launchID,
                            estimate: currentPricing.estimate.amount,
                            maxRequest: self.runtime.budget.maxRequestMicroUSD
                        ) {
                        case .budgetExceeded:
                            self.writeLocalError(context: contextBox.context, status: HTTPResponseStatus(statusCode: 402), code: "local_budget_exceeded")
                        case .requestCapExceeded:
                            self.writeLocalError(context: contextBox.context, status: HTTPResponseStatus(statusCode: 402), code: "local_request_cap_exceeded")
                        case .held:
                            self.writeLocalError(context: contextBox.context, status: .serviceUnavailable, code: "local_budget_ledger_unavailable")
                        case .reserved(let reservationID, let reservedAmount):
                            self.forwardUpstreamWithLedgerSettlement(
                                body: self.requestBody,
                                streaming: isStreaming,
                                context: contextBox.context,
                                endpoint: endpoint,
                                bearerToken: bearerToken,
                                ledger: ledger,
                                reservationID: reservationID,
                                reservedAmount: reservedAmount,
                                estimate: currentPricing.estimate,
                                pricingMatch: currentPricing.match,
                                projection: currentPricing.projection,
                                extraHeaders: currentHeaders
                            )
                            return true
                        }
                    } catch {
                        self.writeLocalError(context: contextBox.context, status: .serviceUnavailable, code: "local_budget_ledger_unavailable")
                    }
                    return false
                }
                self.forwardUpstreamWithoutLedger(
                    body: self.requestBody,
                    streaming: isStreaming,
                    context: contextBox.context,
                    endpoint: endpoint,
                    bearerToken: bearerToken,
                    extraHeaders: currentHeaders
                )
                return true
            }
            return
        case .budget(let budget):
            guard !runtime.pricingAdmissionGate.isEstimateExceeded() else {
                writeLocalError(context: context, status: .serviceUnavailable, code: "local_estimate_exceeded")
                return
            }
            if pricingAdmitsCurrentRequest,
               let pricingMatch,
               case .available(let rateCard) = trustedPricing {
                let estimate: ConsumePricedExposureEstimate
                do {
                    estimate = try ConsumePricedExposureEstimator.estimate(
                        bodyByteCount: bodyByteCount,
                        request: request,
                        match: pricingMatch,
                        projection: rateCard.projection
                    )
                } catch {
                    if !runtime.budget.allowUnpriced {
                        writeLocalError(context: context, status: .serviceUnavailable, code: "local_pricing_unavailable")
                        return
                    }
                    return writeLocalUnpricedBudgetAdmission(budget: budget, context: context)
                }
                guard estimate.amount > .zero else {
                    writeLocalError(context: context, status: HTTPResponseStatus(statusCode: 402), code: "local_request_cap_exceeded")
                    return
                }
                if let maxRequest = runtime.budget.maxRequestMicroUSD, estimate.amount > maxRequest {
                    writeLocalError(context: context, status: HTTPResponseStatus(statusCode: 402), code: "local_request_cap_exceeded")
                    return
                }
                guard let ledger = runtime.budget.ledger else {
                    writeLocalError(context: context, status: .serviceUnavailable, code: "local_budget_ledger_unavailable")
                    return
                }
                do {
                    switch try ledger.previewPricedEstimateForForwarding(
                        budget: budget,
                        estimate: estimate.amount,
                        maxRequest: runtime.budget.maxRequestMicroUSD
                    ) {
                    case .budgetExceeded:
                        writeLocalError(context: context, status: HTTPResponseStatus(statusCode: 402), code: "local_budget_exceeded")
                        return
                    case .requestCapExceeded:
                        writeLocalError(context: context, status: HTTPResponseStatus(statusCode: 402), code: "local_request_cap_exceeded")
                        return
                    case .held:
                        break
                    case .reserved:
                        writeLocalError(context: context, status: .serviceUnavailable, code: "local_budget_ledger_unavailable")
                        return
                    }
                } catch {
                    writeLocalError(context: context, status: .serviceUnavailable, code: "local_budget_ledger_unavailable")
                    return
                }
                let headers = warningHeaders(runtime.budget.localWarningTokens + trustedPricingWarnings)
                let contextBox = ConsumeNIOContextBox(context)
                resolveUpstreamEndpoint(streaming: isStreaming, context: context, extraHeaders: headers) { [weak self] endpoint in
                    guard let self else { return false }
                    guard !self.channelInactiveWhileUpstreamPending else { return false }
                    guard !self.runtime.pricingAdmissionGate.isEstimateExceeded() else {
                        self.writeLocalError(context: contextBox.context, status: .serviceUnavailable, code: "local_estimate_exceeded")
                        return false
                    }
                    let currentPricing: ForwardingPricingSnapshot
                    do {
                        guard let snapshot = try self.forwardingPricingSnapshot(
                            model: model,
                            request: request,
                            bodyByteCount: bodyByteCount
                        ) else {
                            self.writeLocalError(context: contextBox.context, status: .serviceUnavailable, code: "local_pricing_unavailable")
                            return false
                        }
                        currentPricing = snapshot
                    } catch {
                        self.writeLocalError(context: contextBox.context, status: .serviceUnavailable, code: "local_pricing_unavailable")
                        return false
                    }
                    guard currentPricing.estimate.amount > .zero else {
                        self.writeLocalError(context: contextBox.context, status: HTTPResponseStatus(statusCode: 402), code: "local_request_cap_exceeded")
                        return false
                    }
                    if let maxRequest = self.runtime.budget.maxRequestMicroUSD, currentPricing.estimate.amount > maxRequest {
                        self.writeLocalError(context: contextBox.context, status: HTTPResponseStatus(statusCode: 402), code: "local_request_cap_exceeded")
                        return false
                    }
                    let currentHeaders = self.warningHeaders(self.runtime.budget.localWarningTokens + currentPricing.warningCodes)
                    do {
                        switch try ledger.previewPricedEstimateForForwarding(
                            budget: budget,
                            estimate: currentPricing.estimate.amount,
                            maxRequest: self.runtime.budget.maxRequestMicroUSD
                        ) {
                        case .budgetExceeded:
                            self.writeLocalError(context: contextBox.context, status: HTTPResponseStatus(statusCode: 402), code: "local_budget_exceeded")
                            return false
                        case .requestCapExceeded:
                            self.writeLocalError(context: contextBox.context, status: HTTPResponseStatus(statusCode: 402), code: "local_request_cap_exceeded")
                            return false
                        case .held:
                            break
                        case .reserved:
                            self.writeLocalError(context: contextBox.context, status: .serviceUnavailable, code: "local_budget_ledger_unavailable")
                            return false
                        }
                    } catch {
                        self.writeLocalError(context: contextBox.context, status: .serviceUnavailable, code: "local_budget_ledger_unavailable")
                        return false
                    }
                    guard let bearerToken = self.runtime.credentialCustody.upstreamBearerToken() else {
                        self.writeLocalError(context: contextBox.context, status: .unauthorized, code: "local_credential_missing")
                        return false
                    }
                    guard !self.runtime.pricingAdmissionGate.isEstimateExceeded() else {
                        self.writeLocalError(context: contextBox.context, status: .serviceUnavailable, code: "local_estimate_exceeded")
                        return false
                    }
                    do {
                        switch try ledger.reservePricedEstimateForForwarding(
                            runID: self.runtime.launchID,
                            budget: budget,
                            estimate: currentPricing.estimate.amount,
                            maxRequest: self.runtime.budget.maxRequestMicroUSD
                        ) {
                        case .budgetExceeded:
                            self.writeLocalError(context: contextBox.context, status: HTTPResponseStatus(statusCode: 402), code: "local_budget_exceeded")
                        case .requestCapExceeded:
                            self.writeLocalError(context: contextBox.context, status: HTTPResponseStatus(statusCode: 402), code: "local_request_cap_exceeded")
                        case .held:
                            self.writeLocalError(
                                context: contextBox.context,
                                status: .serviceUnavailable,
                                code: "local_upstream_unavailable",
                                extraHeaders: currentHeaders
                            )
                        case .reserved(let reservationID, let reservedAmount):
                            self.forwardUpstreamWithLedgerSettlement(
                                body: self.requestBody,
                                streaming: isStreaming,
                                context: contextBox.context,
                                endpoint: endpoint,
                                bearerToken: bearerToken,
                                ledger: ledger,
                                reservationID: reservationID,
                                reservedAmount: reservedAmount,
                                estimate: currentPricing.estimate,
                                pricingMatch: currentPricing.match,
                                projection: currentPricing.projection,
                                extraHeaders: currentHeaders
                            )
                            return true
                        }
                    } catch {
                        self.writeLocalError(context: contextBox.context, status: .serviceUnavailable, code: "local_budget_ledger_unavailable")
                    }
                    return false
                }
                return
            } else if !runtime.budget.allowUnpriced {
                writeLocalError(context: context, status: .serviceUnavailable, code: "local_pricing_unavailable")
                return
            }
            writeLocalUnpricedBudgetAdmission(budget: budget, context: context)
        }
    }

    private func forwardUpstreamWithoutLedger(
        body: Data,
        streaming: Bool,
        context: ChannelHandlerContext,
        endpoint: String,
        bearerToken: String,
        extraHeaders: [(String, String)]
    ) {
        if streaming {
            forwardStreamingUpstreamWithoutLedger(
                body: body,
                context: context,
                endpoint: endpoint,
                bearerToken: bearerToken,
                extraHeaders: extraHeaders
            )
            return
        }
        let request = ConsumeUpstreamRequest(
            origin: runtime.upstreamOrigin,
            endpoint: endpoint,
            bearerToken: bearerToken,
            body: body,
            streaming: streaming
        )
        let contextBox = ConsumeNIOContextBox(context)
        upstreamForwardIsPending = true
        upstreamForwardWasDispatched = true
        runtime.upstreamClient.forwardChatCompletions(request: request, on: context.eventLoop).whenComplete { [weak self] result in
            guard let self else { return }
            defer {
                self.releaseUpstreamResourcesIfNeeded()
                self.upstreamForwardIsPending = false
                self.upstreamForwardWasDispatched = false
                self.upstreamCancellationHandle = nil
                self.endRequestIfNeeded()
            }
            switch result {
            case .success(let response):
                guard !self.shouldSuppressLateStreamingWrite(streaming: streaming) else {
                    return
                }
                do {
                    let localResponse = try Self.responseForLocalDelivery(response, streaming: streaming)
                    self.writeUpstreamResponse(
                        localResponse,
                        streaming: streaming,
                        context: contextBox.context,
                        extraHeaders: extraHeaders
                    )
                } catch {
                    self.writeLocalError(
                        context: contextBox.context,
                        status: HTTPResponseStatus(statusCode: 502),
                        code: "local_upstream_unavailable",
                        forwardedUpstream: true,
                        extraHeaders: extraHeaders
                    )
                }
            case .failure(let error):
                let failure = Self.classifyUpstreamFailure(error)
                guard !self.shouldSuppressLateStreamingWrite(streaming: streaming) else {
                    return
                }
                self.writeLocalError(
                    context: contextBox.context,
                    status: failure.status,
                    code: "local_upstream_unavailable",
                    forwardedUpstream: failure.forwardedUpstream,
                    extraHeaders: extraHeaders
                )
            }
        }
    }

    private func forwardStreamingUpstreamWithoutLedger(
        body: Data,
        context: ChannelHandlerContext,
        endpoint: String,
        bearerToken: String,
        extraHeaders: [(String, String)]
    ) {
        let cancellation = ConsumeUpstreamCancellationHandle()
        upstreamCancellationHandle = cancellation
        let request = ConsumeUpstreamRequest(
            origin: runtime.upstreamOrigin,
            endpoint: endpoint,
            bearerToken: bearerToken,
            body: body,
            streaming: true,
            cancellation: cancellation
        )
        let contextBox = ConsumeNIOContextBox(context)
        upstreamForwardIsPending = true
        upstreamForwardWasDispatched = true
        let callbacks = streamingCallbacks(context: contextBox.context, extraHeaders: extraHeaders)
        runtime.upstreamClient.forwardStreamingChatCompletions(request: request, on: context.eventLoop, callbacks: callbacks).whenComplete { [weak self] result in
            guard let self else { return }
            defer {
                self.releaseUpstreamResourcesIfNeeded()
                self.upstreamForwardIsPending = false
                self.upstreamForwardWasDispatched = false
                self.upstreamCancellationHandle = nil
                self.endRequestIfNeeded()
            }
            switch result {
            case .success(let result):
                if result.sseValidation != nil {
                    guard !self.shouldSuppressLateStreamingWrite(streaming: true) else { return }
                    self.writeStreamingEnd(context: contextBox.context)
                    return
                }
                guard !self.shouldSuppressLateStreamingWrite(streaming: true) else { return }
                let response = ConsumeUpstreamResponse(statusCode: result.statusCode, headers: result.headers, body: result.body)
                do {
                    let localResponse = try Self.responseForLocalDelivery(response, streaming: true)
                    self.writeUpstreamResponse(
                        localResponse,
                        streaming: true,
                        context: contextBox.context,
                        extraHeaders: extraHeaders
                    )
                } catch {
                    if self.responseStarted {
                        self.writeStreamingTerminalError(
                            context: contextBox.context,
                            code: "local_upstream_unavailable",
                            forwardedUpstream: true
                        )
                        return
                    }
                    self.writeLocalError(
                        context: contextBox.context,
                        status: HTTPResponseStatus(statusCode: 502),
                        code: "local_upstream_unavailable",
                        forwardedUpstream: true,
                        extraHeaders: extraHeaders
                    )
                }
            case .failure(let error):
                let failure = Self.classifyUpstreamFailure(error)
                guard !self.shouldSuppressLateStreamingWrite(streaming: true) else { return }
                if self.responseStarted {
                    self.writeStreamingTerminalError(
                        context: contextBox.context,
                        code: "local_upstream_unavailable",
                        forwardedUpstream: failure.forwardedUpstream
                    )
                    return
                }
                self.writeLocalError(
                    context: contextBox.context,
                    status: failure.status,
                    code: "local_upstream_unavailable",
                    forwardedUpstream: failure.forwardedUpstream,
                    extraHeaders: extraHeaders
                )
            }
        }
    }

    private func forwardUpstreamWithLedgerSettlement(
        body: Data,
        streaming: Bool,
        context: ChannelHandlerContext,
        endpoint: String,
        bearerToken: String,
        ledger: ConsumeBudgetLedger,
        reservationID: String,
        reservedAmount: ConsumeMicroUSD,
        estimate: ConsumePricedExposureEstimate,
        pricingMatch: ConsumeTrustedRateCardMatch,
        projection: RateCardProjection,
        extraHeaders: [(String, String)]
    ) {
        if streaming {
            forwardStreamingUpstreamWithLedgerSettlement(
                body: body,
                context: context,
                endpoint: endpoint,
                bearerToken: bearerToken,
                ledger: ledger,
                reservationID: reservationID,
                reservedAmount: reservedAmount,
                estimate: estimate,
                pricingMatch: pricingMatch,
                projection: projection,
                extraHeaders: extraHeaders
            )
            return
        }
        let request = ConsumeUpstreamRequest(
            origin: runtime.upstreamOrigin,
            endpoint: endpoint,
            bearerToken: bearerToken,
            body: body,
            streaming: streaming
        )
        let contextBox = ConsumeNIOContextBox(context)
        upstreamForwardIsPending = true
        upstreamForwardWasDispatched = true
        runtime.upstreamClient.forwardChatCompletions(request: request, on: context.eventLoop).whenComplete { [weak self] result in
            guard let self else { return }
            defer {
                self.releaseUpstreamResourcesIfNeeded()
                self.upstreamForwardIsPending = false
                self.upstreamForwardWasDispatched = false
                self.upstreamCancellationHandle = nil
                self.endRequestIfNeeded()
            }
            switch result {
            case .success(let response):
                if self.shouldSuppressLateStreamingWrite(streaming: streaming) {
                    self.settleDisconnectedStreamingReservation(
                        ledger: ledger,
                        reservationID: reservationID,
                        reservedAmount: reservedAmount,
                        estimate: estimate.amount
                    )
                    return
                }
                let localResponse: ConsumeUpstreamResponse
                do {
                    localResponse = try Self.responseForLocalDelivery(response, streaming: streaming)
                    let settlement = try self.settlementAmount(
                        response: localResponse,
                        streaming: streaming,
                        fallbackEstimate: estimate.amount,
                        pricingMatch: pricingMatch,
                        projection: projection
                    )
                    if settlement.amount > reservedAmount {
                        try ledger.estimateExceeded(
                            runID: self.runtime.launchID,
                            reservationID: reservationID,
                            reservedAmount: reservedAmount,
                            settledAmount: settlement.amount,
                            reason: settlement.reason
                        )
                        self.runtime.pricingAdmissionGate.stopForEstimateExceeded()
                    } else {
                        try ledger.settle(
                            runID: self.runtime.launchID,
                            reservationID: reservationID,
                            reservedAmount: reservedAmount,
                            settledAmount: settlement.amount,
                            reason: settlement.reason
                        )
                    }
                } catch ConsumeUpstreamForwardError.dispatchedUnavailable {
                    do {
                        try ledger.settle(
                            runID: self.runtime.launchID,
                            reservationID: reservationID,
                            reservedAmount: reservedAmount,
                            settledAmount: estimate.amount,
                            reason: "settled_to_admission_estimate"
                        )
                    } catch {
                        self.writeLocalError(
                            context: contextBox.context,
                            status: .serviceUnavailable,
                            code: "local_budget_ledger_unavailable",
                            forwardedUpstream: true,
                            extraHeaders: extraHeaders
                        )
                        return
                    }
                    self.writeLocalError(
                        context: contextBox.context,
                        status: HTTPResponseStatus(statusCode: 502),
                        code: "local_upstream_unavailable",
                        forwardedUpstream: true,
                        extraHeaders: extraHeaders
                    )
                    return
                } catch {
                    self.writeLocalError(
                        context: contextBox.context,
                        status: .serviceUnavailable,
                        code: "local_budget_ledger_unavailable",
                        forwardedUpstream: true,
                        extraHeaders: extraHeaders
                    )
                    return
                }
                self.writeUpstreamResponse(
                    localResponse,
                    streaming: streaming,
                    context: contextBox.context,
                    extraHeaders: extraHeaders
                )
            case .failure(let error):
                let failure = Self.classifyUpstreamFailure(error)
                do {
                    if self.shouldSuppressLateStreamingWrite(streaming: streaming) {
                        self.settleDisconnectedStreamingReservation(
                            ledger: ledger,
                            reservationID: reservationID,
                            reservedAmount: reservedAmount,
                            estimate: estimate.amount
                        )
                        return
                    } else if failure.mayHaveDispatched {
                        try ledger.hold(
                            runID: self.runtime.launchID,
                            reservationID: reservationID,
                            amount: reservedAmount,
                            reason: "upstream_proxy_failed"
                        )
                    } else {
                        try ledger.settle(
                            runID: self.runtime.launchID,
                            reservationID: reservationID,
                            reservedAmount: reservedAmount,
                            settledAmount: .zero,
                            reason: "upstream_pre_dispatch_failed"
                        )
                    }
                } catch {
                    guard !self.shouldSuppressLateStreamingWrite(streaming: streaming) else {
                        return
                    }
                    self.writeLocalError(
                        context: contextBox.context,
                        status: .serviceUnavailable,
                        code: "local_budget_ledger_unavailable",
                        forwardedUpstream: failure.forwardedUpstream,
                        extraHeaders: extraHeaders
                    )
                    return
                }
                guard !self.shouldSuppressLateStreamingWrite(streaming: streaming) else {
                    return
                }
                self.writeLocalError(
                    context: contextBox.context,
                    status: failure.status,
                    code: "local_upstream_unavailable",
                    forwardedUpstream: failure.forwardedUpstream,
                    extraHeaders: extraHeaders
                )
            }
        }
    }

    private func forwardStreamingUpstreamWithLedgerSettlement(
        body: Data,
        context: ChannelHandlerContext,
        endpoint: String,
        bearerToken: String,
        ledger: ConsumeBudgetLedger,
        reservationID: String,
        reservedAmount: ConsumeMicroUSD,
        estimate: ConsumePricedExposureEstimate,
        pricingMatch: ConsumeTrustedRateCardMatch,
        projection: RateCardProjection,
        extraHeaders: [(String, String)]
    ) {
        let cancellation = ConsumeUpstreamCancellationHandle()
        upstreamCancellationHandle = cancellation
        let request = ConsumeUpstreamRequest(
            origin: runtime.upstreamOrigin,
            endpoint: endpoint,
            bearerToken: bearerToken,
            body: body,
            streaming: true,
            cancellation: cancellation
        )
        let contextBox = ConsumeNIOContextBox(context)
        upstreamForwardIsPending = true
        upstreamForwardWasDispatched = true
        let callbacks = streamingCallbacks(context: contextBox.context, extraHeaders: extraHeaders)
        runtime.upstreamClient.forwardStreamingChatCompletions(request: request, on: context.eventLoop, callbacks: callbacks).whenComplete { [weak self] result in
            guard let self else { return }
            defer {
                self.releaseUpstreamResourcesIfNeeded()
                self.upstreamForwardIsPending = false
                self.upstreamForwardWasDispatched = false
                self.upstreamCancellationHandle = nil
                self.endRequestIfNeeded()
            }
            switch result {
            case .success(let result):
                if self.shouldSuppressLateStreamingWrite(streaming: true) {
                    self.settleDisconnectedStreamingReservation(
                        ledger: ledger,
                        reservationID: reservationID,
                        reservedAmount: reservedAmount,
                        estimate: estimate.amount
                    )
                    return
                }
                if let sseValidation = result.sseValidation {
                    do {
                        let settlement = try self.settlementAmount(
                            usage: sseValidation.lastUsage,
                            fallbackEstimate: estimate.amount,
                            pricingMatch: pricingMatch,
                            projection: projection
                        )
                        if settlement.amount > reservedAmount {
                            try ledger.estimateExceeded(
                                runID: self.runtime.launchID,
                                reservationID: reservationID,
                                reservedAmount: reservedAmount,
                                settledAmount: settlement.amount,
                                reason: settlement.reason
                            )
                            self.runtime.pricingAdmissionGate.stopForEstimateExceeded()
                        } else {
                            try ledger.settle(
                                runID: self.runtime.launchID,
                                reservationID: reservationID,
                                reservedAmount: reservedAmount,
                                settledAmount: settlement.amount,
                                reason: settlement.reason
                            )
                        }
                    } catch {
                        guard !self.responseStarted else {
                            self.writeStreamingTerminalError(
                                context: contextBox.context,
                                code: "local_budget_ledger_unavailable",
                                forwardedUpstream: true
                            )
                            return
                        }
                        self.writeLocalError(
                            context: contextBox.context,
                            status: .serviceUnavailable,
                            code: "local_budget_ledger_unavailable",
                            forwardedUpstream: true,
                            extraHeaders: extraHeaders
                        )
                        return
                    }
                    self.writeStreamingEnd(context: contextBox.context)
                    return
                }
                let response = ConsumeUpstreamResponse(statusCode: result.statusCode, headers: result.headers, body: result.body)
                let localResponse: ConsumeUpstreamResponse
                let settlement: (amount: ConsumeMicroUSD, reason: String)
                do {
                    localResponse = try Self.responseForLocalDelivery(response, streaming: true)
                    settlement = try self.settlementAmount(
                        response: localResponse,
                        streaming: true,
                        fallbackEstimate: estimate.amount,
                        pricingMatch: pricingMatch,
                        projection: projection
                    )
                } catch ConsumeUpstreamForwardError.dispatchedUnavailable {
                    do {
                        try ledger.settle(
                            runID: self.runtime.launchID,
                            reservationID: reservationID,
                            reservedAmount: reservedAmount,
                            settledAmount: estimate.amount,
                            reason: "settled_to_admission_estimate"
                        )
                    } catch {
                        if self.responseStarted {
                            self.writeStreamingTerminalError(
                                context: contextBox.context,
                                code: "local_budget_ledger_unavailable",
                                forwardedUpstream: true
                            )
                            return
                        }
                        self.writeLocalError(
                            context: contextBox.context,
                            status: .serviceUnavailable,
                            code: "local_budget_ledger_unavailable",
                            forwardedUpstream: true,
                            extraHeaders: extraHeaders
                        )
                        return
                    }
                    self.writeLocalError(
                        context: contextBox.context,
                        status: HTTPResponseStatus(statusCode: 502),
                        code: "local_upstream_unavailable",
                        forwardedUpstream: true,
                        extraHeaders: extraHeaders
                    )
                    return
                } catch {
                    if self.responseStarted {
                        self.writeStreamingTerminalError(
                            context: contextBox.context,
                            code: "local_budget_ledger_unavailable",
                            forwardedUpstream: true
                        )
                        return
                    }
                    self.writeLocalError(
                        context: contextBox.context,
                        status: .serviceUnavailable,
                        code: "local_budget_ledger_unavailable",
                        forwardedUpstream: true,
                        extraHeaders: extraHeaders
                    )
                    return
                }
                do {
                    try ledger.settle(
                        runID: self.runtime.launchID,
                        reservationID: reservationID,
                        reservedAmount: reservedAmount,
                        settledAmount: settlement.amount,
                        reason: settlement.reason
                    )
                    self.writeUpstreamResponse(
                        localResponse,
                        streaming: true,
                        context: contextBox.context,
                        extraHeaders: extraHeaders
                    )
                } catch {
                    if self.responseStarted {
                        self.writeStreamingTerminalError(
                            context: contextBox.context,
                            code: "local_budget_ledger_unavailable",
                            forwardedUpstream: true
                        )
                        return
                    }
                    self.writeLocalError(
                        context: contextBox.context,
                        status: .serviceUnavailable,
                        code: "local_budget_ledger_unavailable",
                        forwardedUpstream: true,
                        extraHeaders: extraHeaders
                    )
                    return
                }
            case .failure(let error):
                let failure = Self.classifyUpstreamFailure(error)
                do {
                    if self.shouldSuppressLateStreamingWrite(streaming: true) || self.responseStarted {
                        try ledger.settle(
                            runID: self.runtime.launchID,
                            reservationID: reservationID,
                            reservedAmount: reservedAmount,
                            settledAmount: estimate.amount,
                            reason: "settled_to_admission_estimate"
                        )
                    } else if failure.mayHaveDispatched {
                        try ledger.settle(
                            runID: self.runtime.launchID,
                            reservationID: reservationID,
                            reservedAmount: reservedAmount,
                            settledAmount: estimate.amount,
                            reason: "settled_to_admission_estimate"
                        )
                    } else {
                        try ledger.settle(
                            runID: self.runtime.launchID,
                            reservationID: reservationID,
                            reservedAmount: reservedAmount,
                            settledAmount: .zero,
                            reason: "upstream_pre_dispatch_failed"
                        )
                    }
                } catch {
                    guard !self.shouldSuppressLateStreamingWrite(streaming: true) else { return }
                    if self.responseStarted {
                        self.writeStreamingTerminalError(
                            context: contextBox.context,
                            code: "local_budget_ledger_unavailable",
                            forwardedUpstream: failure.forwardedUpstream
                        )
                        return
                    }
                    self.writeLocalError(
                        context: contextBox.context,
                        status: .serviceUnavailable,
                        code: "local_budget_ledger_unavailable",
                        forwardedUpstream: failure.forwardedUpstream,
                        extraHeaders: extraHeaders
                    )
                    return
                }
                guard !self.shouldSuppressLateStreamingWrite(streaming: true) else { return }
                if self.responseStarted {
                    self.writeStreamingTerminalError(
                        context: contextBox.context,
                        code: "local_upstream_unavailable",
                        forwardedUpstream: failure.forwardedUpstream
                    )
                    return
                }
                self.writeLocalError(
                    context: contextBox.context,
                    status: failure.status,
                    code: "local_upstream_unavailable",
                    forwardedUpstream: failure.forwardedUpstream,
                    extraHeaders: extraHeaders
                )
            }
        }
    }

    private func resolveUpstreamEndpoint(
        streaming: Bool,
        context: ChannelHandlerContext,
        extraHeaders: [(String, String)],
        onSuccess: @escaping @Sendable (String) -> Bool
    ) {
        let contextBox = ConsumeNIOContextBox(context)
        guard reserveUpstreamResources(streaming: streaming, context: contextBox.context, extraHeaders: extraHeaders) else { return }
        upstreamForwardIsPending = true
        upstreamForwardWasDispatched = false
        channelInactiveWhileUpstreamPending = false
        runtime.upstreamClient.resolveChatCompletionsEndpoint(origin: runtime.upstreamOrigin, on: context.eventLoop).whenComplete { [weak self] result in
            guard let self else { return }
            self.upstreamForwardIsPending = false
            switch result {
            case .success(let endpoint):
                self.upstreamForwardIsPending = false
                if !onSuccess(endpoint) {
                    self.upstreamForwardWasDispatched = false
                    self.releaseUpstreamResourcesIfNeeded()
                    self.endRequestIfNeeded()
                }
            case .failure(let error):
                defer {
                    self.releaseUpstreamResourcesIfNeeded()
                    self.upstreamForwardWasDispatched = false
                    self.endRequestIfNeeded()
                }
                self.upstreamForwardIsPending = false
                let failure = Self.classifyUpstreamFailure(error)
                guard !self.shouldSuppressLateStreamingWrite(streaming: streaming) else {
                    return
                }
                self.writeLocalError(
                    context: contextBox.context,
                    status: failure.status,
                    code: "local_upstream_unavailable",
                    forwardedUpstream: failure.forwardedUpstream,
                    extraHeaders: extraHeaders
                )
            }
        }
    }

    private func reserveUpstreamResources(
        streaming: Bool,
        context: ChannelHandlerContext,
        extraHeaders: [(String, String)]
    ) -> Bool {
        guard upstreamResourceReservation == nil,
              let reservation = runtime.reserveUpstreamExchange(
                responseSpoolBytes: streaming ? 0 : ConsumeLocalLimits.nonStreamingResponseSpoolBytes,
                openStreamingResponse: streaming
              ) else {
            writeLocalError(
                context: context,
                status: .serviceUnavailable,
                code: "local_endpoint_busy",
                extraHeaders: extraHeaders
            )
            return false
        }
        upstreamResourceReservation = reservation
        return true
    }

    private func releaseUpstreamResourcesIfNeeded() {
        guard let reservation = upstreamResourceReservation else { return }
        upstreamResourceReservation = nil
        runtime.releaseUpstreamExchange(reservation)
    }

    private func shouldSuppressLateStreamingWrite(streaming: Bool) -> Bool {
        streaming && channelInactiveWhileUpstreamPending
    }

    private func settleDisconnectedStreamingReservation(
        ledger: ConsumeBudgetLedger,
        reservationID: String,
        reservedAmount: ConsumeMicroUSD,
        estimate: ConsumeMicroUSD
    ) {
        do {
            try ledger.settle(
                runID: runtime.launchID,
                reservationID: reservationID,
                reservedAmount: reservedAmount,
                settledAmount: estimate,
                reason: "settled_to_admission_estimate"
            )
        } catch {
            // The ledger marks itself unavailable on append/identity failure.
            // With the local channel already closed, the safe recovery state is
            // to suppress local writes and let subsequent admission fail closed.
        }
    }

    private static func classifyUpstreamFailure(_ error: Error) -> ConsumeUpstreamFailureClassification {
        if case ConsumeUpstreamForwardError.preDispatchUnavailable = error {
            return ConsumeUpstreamFailureClassification(
                status: .serviceUnavailable,
                forwardedUpstream: false,
                mayHaveDispatched: false
            )
        }
        if case ConsumeUpstreamForwardError.possiblyDispatchedUnavailable = error {
            return ConsumeUpstreamFailureClassification(
                status: .serviceUnavailable,
                forwardedUpstream: false,
                mayHaveDispatched: true
            )
        }
        if case ConsumeUpstreamForwardError.dispatchedUnavailable = error {
            return ConsumeUpstreamFailureClassification(
                status: HTTPResponseStatus(statusCode: 502),
                forwardedUpstream: true,
                mayHaveDispatched: true
            )
        }
        return ConsumeUpstreamFailureClassification(
            status: .serviceUnavailable,
            forwardedUpstream: false,
            mayHaveDispatched: false
        )
    }

    private func settlementAmount(
        response: ConsumeUpstreamResponse,
        streaming: Bool,
        fallbackEstimate: ConsumeMicroUSD,
        pricingMatch: ConsumeTrustedRateCardMatch,
        projection: RateCardProjection
    ) throws -> (amount: ConsumeMicroUSD, reason: String) {
        let usage: [String: JSONValue]?
        if streaming, response.statusCode >= 200, response.statusCode < 300 {
            usage = try Self.lastSSEUsageObject(response.body)
        } else if streaming {
            usage = nil
        } else if let text = String(data: response.body, encoding: .utf8),
                  case .object(let root) = try? StrictJSONParser.parse(text),
                  case .object(let parsedUsage)? = root["usage"] {
            usage = parsedUsage
        } else {
            usage = nil
        }
        return try settlementAmount(
            usage: usage,
            fallbackEstimate: fallbackEstimate,
            pricingMatch: pricingMatch,
            projection: projection
        )
    }

    private func settlementAmount(
        usage: [String: JSONValue]?,
        fallbackEstimate: ConsumeMicroUSD,
        pricingMatch: ConsumeTrustedRateCardMatch,
        projection: RateCardProjection
    ) throws -> (amount: ConsumeMicroUSD, reason: String) {
        guard let usage,
              case .int(let promptTokens)? = usage["prompt_tokens"],
              case .int(let completionTokens)? = usage["completion_tokens"] else {
            return (fallbackEstimate, "settled_to_admission_estimate")
        }
        guard let amount = try? ConsumePricedExposureEstimator.actualUsageSettlement(
            promptTokens: Int64(promptTokens),
            completionTokens: Int64(completionTokens),
            match: pricingMatch,
            projection: projection
        ) else {
            return (fallbackEstimate, "settled_to_admission_estimate")
        }
        return (amount, "settled_to_upstream_usage")
    }

    private static func responseForLocalDelivery(_ response: ConsumeUpstreamResponse, streaming: Bool) throws -> ConsumeUpstreamResponse {
        if streaming, response.statusCode >= 200, response.statusCode < 300 {
            return try streamingResponseForLocalDelivery(response)
        }
        return try nonStreamingResponseForLocalDelivery(response)
    }

    private static func nonStreamingResponseForLocalDelivery(_ response: ConsumeUpstreamResponse) throws -> ConsumeUpstreamResponse {
        switch try upstreamResponseContentCoding(response.headers) {
        case .identity:
            return ConsumeUpstreamResponse(
                statusCode: response.statusCode,
                headers: response.headers.filter { name, _ in
                    name.caseInsensitiveCompare("content-encoding") != .orderedSame &&
                        name.caseInsensitiveCompare("content-length") != .orderedSame
                },
                body: response.body
            )
        case .gzip:
            let decodedBody = try gunzip(response.body, maxDecodedBytes: ConsumeLocalLimits.bodyBytes)
            return ConsumeUpstreamResponse(
                statusCode: response.statusCode,
                headers: response.headers.filter { name, _ in
                    name.caseInsensitiveCompare("content-encoding") != .orderedSame &&
                        name.caseInsensitiveCompare("content-length") != .orderedSame
                },
                body: decodedBody
            )
        }
    }

    static func streamingResponseForLocalDelivery(_ response: ConsumeUpstreamResponse) throws -> ConsumeUpstreamResponse {
        let sanitized = try streamingResponseHeadForLocalDelivery(response)
        _ = try validatedSSEStream(response.body)
        return ConsumeUpstreamResponse(
            statusCode: sanitized.statusCode,
            headers: sanitized.headers,
            body: response.body
        )
    }

    static func streamingResponseHeadForLocalDelivery(_ response: ConsumeUpstreamResponse) throws -> ConsumeUpstreamResponse {
        guard try upstreamResponseContentCoding(response.headers) == .identity,
              upstreamResponseIsEventStream(response.headers) else {
            throw ConsumeUpstreamForwardError.dispatchedUnavailable
        }
        return ConsumeUpstreamResponse(
            statusCode: response.statusCode,
            headers: response.headers.filter { name, _ in
                name.caseInsensitiveCompare("content-encoding") != .orderedSame &&
                    name.caseInsensitiveCompare("content-length") != .orderedSame
            },
            body: Data()
        )
    }

    private static func upstreamResponseIsEventStream(_ headers: [(String, String)]) -> Bool {
        let values = headers
            .filter { name, _ in name.caseInsensitiveCompare("content-type") == .orderedSame }
            .map { _, value in trimHTTPOptionalWhitespace(value[...]).lowercased() }
        guard values.count == 1,
              let value = values.first else {
            return false
        }
        let mediaType = value.split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false).first ?? ""
        return trimHTTPOptionalWhitespace(mediaType[...]) == "text/event-stream"
    }

    private static func lastSSEUsageObject(_ body: Data) throws -> [String: JSONValue]? {
        try validatedSSEStream(body).lastUsage
    }

    static func validatedSSEStream(_ body: Data) throws -> ConsumeSSEValidationResult {
        guard let text = String(data: body, encoding: .utf8) else {
            throw ConsumeUpstreamForwardError.dispatchedUnavailable
        }
        var dataLines: [String] = []
        var eventLines: [String] = []
        var eventFrameBytes = 0
        var eventBlocks: [Data] = []
        var sawDone = false
        var lastUsage: [String: JSONValue]?

        func finishEvent() throws {
            defer {
                dataLines.removeAll(keepingCapacity: true)
                eventLines.removeAll(keepingCapacity: true)
                eventFrameBytes = 0
            }
            if !eventLines.isEmpty {
                let block = eventLines.joined(separator: "\n") + "\n\n"
                guard let blockData = block.data(using: .utf8),
                      blockData.count <= ConsumeLocalLimits.sseEventFrameBytes else {
                    throw ConsumeUpstreamForwardError.dispatchedUnavailable
                }
                guard eventBlocks.count < ConsumeLocalLimits.sseEventBlocks else {
                    throw ConsumeUpstreamForwardError.dispatchedUnavailable
                }
                eventBlocks.append(blockData)
            }
            guard !dataLines.isEmpty else { return }
            let payload = dataLines.joined(separator: "\n")
            if payload == "[DONE]" {
                guard !sawDone else {
                    throw ConsumeUpstreamForwardError.dispatchedUnavailable
                }
                sawDone = true
                return
            }
            guard !sawDone else {
                throw ConsumeUpstreamForwardError.dispatchedUnavailable
            }
            guard case .object(let root) = try? StrictJSONParser.parse(payload) else {
                throw ConsumeUpstreamForwardError.dispatchedUnavailable
            }
            if case .object(let usage)? = root["usage"] {
                lastUsage = usage
            }
        }

        for rawLine in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = rawLine.last == "\r" ? rawLine.dropLast() : rawLine[...]
            guard line.utf8.count <= ConsumeLocalLimits.sseEventLineBytes else {
                throw ConsumeUpstreamForwardError.dispatchedUnavailable
            }
            if line.isEmpty {
                try finishEvent()
                continue
            }
            guard !sawDone else {
                throw ConsumeUpstreamForwardError.dispatchedUnavailable
            }
            eventFrameBytes += line.utf8.count + 1
            guard eventFrameBytes <= ConsumeLocalLimits.sseEventFrameBytes else {
                throw ConsumeUpstreamForwardError.dispatchedUnavailable
            }
            eventLines.append(String(line))
            if line.hasPrefix(":") {
                continue
            }
            if line == "data" {
                dataLines.append("")
                continue
            }
            if line.hasPrefix("data:") {
                var value = line.dropFirst(5)
                if value.first == " " {
                    value = value.dropFirst()
                }
                dataLines.append(String(value))
                continue
            }
            guard line.contains(":") else {
                throw ConsumeUpstreamForwardError.dispatchedUnavailable
            }
        }
        try finishEvent()
        guard sawDone else {
            throw ConsumeUpstreamForwardError.dispatchedUnavailable
        }
        return ConsumeSSEValidationResult(eventBlocks: eventBlocks, lastUsage: lastUsage)
    }

    private static func upstreamResponseContentCoding(_ headers: [(String, String)]) throws -> ConsumeUpstreamResponseContentCoding {
        let tokens = headers
            .filter { name, _ in name.caseInsensitiveCompare("content-encoding") == .orderedSame }
            .flatMap { _, value in
                value.split(separator: ",", omittingEmptySubsequences: false)
                    .map { trimHTTPOptionalWhitespace($0).lowercased() }
            }
        guard tokens.allSatisfy({ !$0.isEmpty }) else {
            throw ConsumeUpstreamForwardError.dispatchedUnavailable
        }
        if tokens.isEmpty || tokens == ["identity"] {
            return .identity
        }
        if tokens == ["gzip"] {
            return .gzip
        }
        throw ConsumeUpstreamForwardError.dispatchedUnavailable
    }

    private static func trimHTTPOptionalWhitespace(_ value: Substring) -> String {
        var start = value.startIndex
        var end = value.endIndex
        while start < end, value[start] == " " || value[start] == "\t" {
            start = value.index(after: start)
        }
        while start < end {
            let previous = value.index(before: end)
            guard value[previous] == " " || value[previous] == "\t" else { break }
            end = previous
        }
        return String(value[start..<end])
    }

    private static func gunzip(_ body: Data, maxDecodedBytes: Int) throws -> Data {
        guard body.count <= Int(UInt32.max), maxDecodedBytes >= 0 else {
            throw ConsumeUpstreamForwardError.dispatchedUnavailable
        }
        var stream = z_stream()
        let initStatus = inflateInit2_(
            &stream,
            16 + MAX_WBITS,
            ZLIB_VERSION,
            Int32(MemoryLayout<z_stream>.size)
        )
        guard initStatus == Z_OK else {
            throw ConsumeUpstreamForwardError.dispatchedUnavailable
        }
        defer { inflateEnd(&stream) }

        return try body.withUnsafeBytes { input in
            stream.next_in = UnsafeMutablePointer<Bytef>(
                mutating: input.bindMemory(to: Bytef.self).baseAddress
            )
            stream.avail_in = uInt(body.count)
            var output = Data()
            let chunkSize = 32 * 1024

            while true {
                var buffer = [UInt8](repeating: 0, count: chunkSize)
                let status = buffer.withUnsafeMutableBytes { rawBuffer -> Int32 in
                    stream.next_out = rawBuffer.bindMemory(to: Bytef.self).baseAddress
                    stream.avail_out = uInt(chunkSize)
                    return inflate(&stream, Z_NO_FLUSH)
                }
                let produced = chunkSize - Int(stream.avail_out)
                if produced > 0 {
                    guard output.count + produced <= maxDecodedBytes else {
                        throw ConsumeUpstreamForwardError.dispatchedUnavailable
                    }
                    output.append(contentsOf: buffer.prefix(produced))
                }

                switch status {
                case Z_STREAM_END:
                    guard stream.avail_in == 0 else {
                        throw ConsumeUpstreamForwardError.dispatchedUnavailable
                    }
                    return output
                case Z_OK:
                    guard produced > 0 || stream.avail_in > 0 else {
                        throw ConsumeUpstreamForwardError.dispatchedUnavailable
                    }
                default:
                    throw ConsumeUpstreamForwardError.dispatchedUnavailable
                }
            }
        }
    }

    private func writeLocalUnpricedBudgetAdmission(budget: ConsumeMicroUSD, context: ChannelHandlerContext) {
        do {
            guard let ledger = runtime.budget.ledger else {
                writeLocalError(context: context, status: .serviceUnavailable, code: "local_budget_ledger_unavailable")
                return
            }
            switch try ledger.previewUnpricedRemaining(
                budget: budget,
                maxRequest: runtime.budget.maxRequestMicroUSD
            ) {
            case .budgetExceeded:
                writeLocalError(context: context, status: HTTPResponseStatus(statusCode: 402), code: "local_budget_exceeded")
                return
            case .requestCapExceeded:
                writeLocalError(context: context, status: HTTPResponseStatus(statusCode: 402), code: "local_request_cap_exceeded")
                return
            case .held:
                break
            case .reserved:
                writeLocalError(context: context, status: .serviceUnavailable, code: "local_budget_ledger_unavailable")
                return
            }
            guard runtime.credentialCustody.upstreamBearerToken() != nil else {
                writeLocalError(context: context, status: .unauthorized, code: "local_credential_missing")
                return
            }
            switch try ledger.reserveAndHoldUnpricedRemaining(
                runID: runtime.launchID,
                budget: budget,
                maxRequest: runtime.budget.maxRequestMicroUSD
            ) {
            case .budgetExceeded:
                writeLocalError(context: context, status: HTTPResponseStatus(statusCode: 402), code: "local_budget_exceeded")
            case .requestCapExceeded:
                writeLocalError(context: context, status: HTTPResponseStatus(statusCode: 402), code: "local_request_cap_exceeded")
            case .held:
                writeLocalError(
                    context: context,
                    status: .serviceUnavailable,
                    code: "local_upstream_unavailable",
                    extraHeaders: warningHeaders(runtime.budget.localWarningTokens)
                )
            case .reserved:
                writeLocalError(context: context, status: .serviceUnavailable, code: "local_budget_ledger_unavailable")
            }
        } catch {
            writeLocalError(context: context, status: .serviceUnavailable, code: "local_budget_ledger_unavailable")
        }
    }

    private func warningHeaders(_ warnings: [String]) -> [(String, String)] {
        guard !warnings.isEmpty else { return [] }
        return [("x-macprovider-warning", warnings.joined(separator: ","))]
    }

    private func writeLocalModels(context: ChannelHandlerContext) {
        let models = runtime.modelAllowlist.map { modelID in
            [
                "id": modelID,
                "object": "model",
                "created": 0,
                "owned_by": "macprovider",
            ] as [String: Any]
        }
        writeJSON(
            context: context,
            status: .ok,
            body: [
                "object": "list",
                "data": models,
            ],
            extraHeaders: [("cache-control", "no-store")]
        )
    }

    private func endRequestIfNeeded() {
        cancelPostHeaderDeadlines()
        if reservedBodyBytes > 0 {
            runtime.releaseBodyBytes(reservedBodyBytes)
            reservedBodyBytes = 0
        }
        guard requestIsActive else { return }
        requestIsActive = false
        runtime.endRequest()
    }

    private func completeIncompletePreAuthConnection() {
        guard connectionIsIncompletePreAuth else { return }
        connectionIsIncompletePreAuth = false
        runtime.completePreAuthConnection()
    }

    private func closeIfHeaderMissing() {
        guard requestHead == nil else { return }
        channelForDeadline?.close(promise: nil)
    }

    private func startRequestDeadline(context: ChannelHandlerContext) {
        requestDeadlineTask?.cancel()
        requestDeadlineTask = context.eventLoop.scheduleTask(in: ConsumeLocalLimits.requestReadTimeout) { [weak self] in
            self?.closeIfRequestIncomplete()
        }
        if shouldReadBody {
            refreshBodyIdleDeadline(context: context)
        }
    }

    private var shouldReadBody: Bool {
        guard let endpoint = validatedRequest?.endpoint else { return true }
        return endpoint == .chatCompletions
    }

    private func refreshBodyIdleDeadline(context: ChannelHandlerContext) {
        bodyIdleDeadlineTask?.cancel()
        bodyIdleDeadlineTask = context.eventLoop.scheduleTask(in: ConsumeLocalLimits.bodyIdleTimeout) { [weak self] in
            self?.closeIfRequestIncomplete()
        }
    }

    private func closeIfRequestIncomplete() {
        guard requestIsActive, !responseStarted else { return }
        channelForDeadline?.close(promise: nil)
    }

    private func cancelPostHeaderDeadlines() {
        requestDeadlineTask?.cancel()
        requestDeadlineTask = nil
        bodyIdleDeadlineTask?.cancel()
        bodyIdleDeadlineTask = nil
    }

    private func writeLocalError(
        context: ChannelHandlerContext,
        status: HTTPResponseStatus,
        code: String,
        forwardedUpstream: Bool = false,
        extraHeaders: [(String, String)] = []
    ) {
        runtime.diagnostics.recordLocalError(code: code)
        writeJSON(
            context: context,
            status: status,
            body: errorEnvelope(code: code, forwardedUpstream: forwardedUpstream),
            extraHeaders: extraHeaders
        )
    }

    private func streamingCallbacks(
        context: ChannelHandlerContext,
        extraHeaders: [(String, String)]
    ) -> ConsumeUpstreamStreamingCallbacks {
        let contextBox = ConsumeNIOContextBox(context)
        return ConsumeUpstreamStreamingCallbacks(
            receiveHead: { [weak self] statusCode, headers in
                guard let self else {
                    throw ConsumeUpstreamForwardError.dispatchedUnavailable
                }
                try self.runStreamingWriteOnEventLoop(contextBox.context) {
                    guard !self.shouldSuppressLateStreamingWrite(streaming: true) else {
                        throw ConsumeUpstreamForwardError.dispatchedUnavailable
                    }
                    self.writeStreamingHead(
                        statusCode: statusCode,
                        headers: headers,
                        context: contextBox.context,
                        extraHeaders: extraHeaders
                    )
                }
            },
            receiveEventBlock: { [weak self] block in
                guard let self else {
                    throw ConsumeUpstreamForwardError.dispatchedUnavailable
                }
                try self.runStreamingWriteOnEventLoop(contextBox.context) {
                    guard !self.shouldSuppressLateStreamingWrite(streaming: true) else {
                        throw ConsumeUpstreamForwardError.dispatchedUnavailable
                    }
                    self.writeStreamingBlock(block, context: contextBox.context)
                }
            }
        )
    }

    private func runStreamingWriteOnEventLoop(
        _ context: ChannelHandlerContext,
        _ operation: @escaping @Sendable () throws -> Void
    ) throws {
        if context.eventLoop.inEventLoop {
            try operation()
            return
        }
        let semaphore = DispatchSemaphore(value: 0)
        let resultBox = ConsumeStreamingCallbackResultBox()
        context.eventLoop.execute {
            do {
                try operation()
                resultBox.store(nil)
            } catch {
                resultBox.store(error)
            }
            semaphore.signal()
        }
        semaphore.wait()
        if let error = resultBox.load() {
            throw error
        }
    }

    private func writeStreamingHead(
        statusCode: Int,
        headers responseHeaders: [(String, String)],
        context: ChannelHandlerContext,
        extraHeaders: [(String, String)]
    ) {
        guard !responseStarted else { return }
        runtime.diagnostics.recordUpstreamContact(at: runtime.now())
        var headers = HTTPHeaders()
        for (name, value) in responseHeaders {
            let normalized = name.lowercased()
            guard Self.allowedUpstreamResponseHeader(normalized),
                  normalized != "content-length",
                  normalized != "content-encoding" else {
                continue
            }
            headers.add(name: name, value: value)
        }
        headers.replaceOrAdd(name: "connection", value: "close")
        for (name, value) in extraHeaders {
            if name.caseInsensitiveCompare("x-macprovider-warning") == .orderedSame,
               let existing = headers.first(name: name),
               !existing.isEmpty {
                headers.replaceOrAdd(name: name, value: "\(existing),\(value)")
            } else {
                headers.replaceOrAdd(name: name, value: value)
            }
        }
        let head = HTTPResponseHead(version: .http1_1, status: HTTPResponseStatus(statusCode: statusCode), headers: headers)
        responseStarted = true
        context.writeAndFlush(wrapOutboundOut(.head(head)), promise: nil)
    }

    private func writeStreamingBlock(_ block: Data, context: ChannelHandlerContext) {
        guard responseStarted, !block.isEmpty else { return }
        var buffer = context.channel.allocator.buffer(capacity: block.count)
        buffer.writeBytes(block)
        context.writeAndFlush(wrapOutboundOut(.body(.byteBuffer(buffer))), promise: nil)
    }

    private func writeStreamingEnd(context: ChannelHandlerContext) {
        guard responseStarted else { return }
        let contextBox = ConsumeNIOContextBox(context)
        contextBox.context.eventLoop.execute { [weak self, contextBox] in
            guard let self else { return }
            contextBox.context.writeAndFlush(self.wrapOutboundOut(.end(nil)), promise: nil)
            contextBox.context.close(promise: nil)
        }
    }

    private func writeStreamingTerminalError(
        context: ChannelHandlerContext,
        code: String,
        forwardedUpstream: Bool
    ) {
        guard responseStarted, !streamingTerminalErrorStarted else { return }
        streamingTerminalErrorStarted = true
        runtime.diagnostics.recordLocalError(code: code)
        let contextBox = ConsumeNIOContextBox(context)
        let payload: Data
        do {
            let envelope = errorEnvelope(code: code, forwardedUpstream: forwardedUpstream)
            payload = try JSONSerialization.data(withJSONObject: envelope, options: [.withoutEscapingSlashes])
        } catch {
            contextBox.context.close(promise: nil)
            return
        }
        contextBox.context.eventLoop.execute { [weak self, contextBox, payload] in
            guard let self else { return }
            guard !self.shouldSuppressLateStreamingWrite(streaming: true) else { return }
            var buffer = contextBox.context.channel.allocator.buffer(capacity: payload.count + 8)
            buffer.writeString("data: ")
            buffer.writeBytes(payload)
            buffer.writeString("\n\n")
            contextBox.context.write(self.wrapOutboundOut(.body(.byteBuffer(buffer))), promise: nil)
            contextBox.context.writeAndFlush(self.wrapOutboundOut(.end(nil)), promise: nil)
            contextBox.context.close(promise: nil)
        }
    }

    private func writeUpstreamResponse(
        _ response: ConsumeUpstreamResponse,
        streaming: Bool,
        context: ChannelHandlerContext,
        extraHeaders: [(String, String)]
    ) {
        runtime.diagnostics.recordUpstreamContact(at: runtime.now())
        runtime.diagnostics.recordUpstreamError(response: response)
        var headers = HTTPHeaders()
        for (name, value) in response.headers {
            let normalized = name.lowercased()
            let verifiedPrivacyHeader = runtime.privacy != nil && response.verifiedUsage != nil && [
                "x-macprovider-privacy-class", "x-macprovider-privacy-assurance",
                "x-macprovider-privacy-mode", "x-macprovider-privacy-mode-disclosure",
                "x-macprovider-response-encryption", "x-macprovider-requested-privacy-mode",
                "x-macprovider-effective-privacy-outcome", "x-malibu-unserved-tools",
            ].contains(normalized)
            guard Self.allowedUpstreamResponseHeader(normalized) || verifiedPrivacyHeader else {
                continue
            }
            headers.add(name: name, value: value)
        }
        headers.replaceOrAdd(name: "connection", value: "close")
        for (name, value) in extraHeaders {
            if name.caseInsensitiveCompare("x-macprovider-warning") == .orderedSame,
               let existing = headers.first(name: name),
               !existing.isEmpty {
                headers.replaceOrAdd(name: name, value: "\(existing),\(value)")
            } else {
                headers.replaceOrAdd(name: name, value: value)
            }
        }
        let streamingBlocks: [Data]?
        if streaming,
           response.statusCode >= 200,
           response.statusCode < 300,
           Self.upstreamResponseIsEventStream(response.headers),
           let parsed = try? Self.validatedSSEStream(response.body) {
            streamingBlocks = parsed.eventBlocks
        } else {
            streamingBlocks = nil
        }
        if streamingBlocks == nil {
            headers.replaceOrAdd(name: "content-length", value: "\(response.body.count)")
        }
        let status = HTTPResponseStatus(statusCode: response.statusCode)
        let head = HTTPResponseHead(version: .http1_1, status: status, headers: headers)
        responseStarted = true
        if let streamingBlocks {
            context.writeAndFlush(wrapOutboundOut(.head(head)), promise: nil)
            for block in streamingBlocks {
                guard !block.isEmpty else { continue }
                var buffer = context.channel.allocator.buffer(capacity: block.count)
                buffer.writeBytes(block)
                context.writeAndFlush(wrapOutboundOut(.body(.byteBuffer(buffer))), promise: nil)
            }
        } else {
            context.write(wrapOutboundOut(.head(head)), promise: nil)
        }
        if streamingBlocks == nil, !response.body.isEmpty {
            var buffer = context.channel.allocator.buffer(capacity: response.body.count)
            buffer.writeBytes(response.body)
            context.write(wrapOutboundOut(.body(.byteBuffer(buffer))), promise: nil)
        }
        context.writeAndFlush(wrapOutboundOut(.end(nil)), promise: nil)
        context.close(promise: nil)
    }

    private static func allowedUpstreamResponseHeader(_ normalizedName: String) -> Bool {
        if normalizedName.hasPrefix("x-ratelimit-") { return true }
        return [
            "content-type",
            "cache-control",
            "retry-after",
            "x-request-id",
            "openai-request-id",
            "x-macprovider-request-id",
            "x-macprovider-receipt",
            "x-macprovider-receipt-signature",
            "x-macprovider-streaming-mode",
            "x-macprovider-warning",
        ].contains(normalizedName)
    }

    private func writeJSON(
        context: ChannelHandlerContext,
        status: HTTPResponseStatus,
        body: Any,
        extraHeaders: [(String, String)] = []
    ) {
        do {
            let data = try body is NSNull
                ? Data()
                : JSONSerialization.data(withJSONObject: body, options: [.withoutEscapingSlashes])
            var headers = HTTPHeaders()
            if !(body is NSNull) {
                headers.add(name: "content-type", value: "application/json")
            }
            headers.add(name: "content-length", value: "\(data.count)")
            headers.add(name: "connection", value: "close")
            for (name, value) in extraHeaders {
                headers.add(name: name, value: value)
            }
            let head = HTTPResponseHead(version: .http1_1, status: status, headers: headers)
            responseStarted = true
            context.write(wrapOutboundOut(.head(head)), promise: nil)
            if !data.isEmpty {
                var buffer = context.channel.allocator.buffer(capacity: data.count)
                buffer.writeBytes(data)
                context.write(wrapOutboundOut(.body(.byteBuffer(buffer))), promise: nil)
            }
            context.writeAndFlush(wrapOutboundOut(.end(nil)), promise: nil)
            context.close(promise: nil)
        } catch {
            context.close(promise: nil)
        }
    }

    private func writeHeadOnly(context: ChannelHandlerContext, status: HTTPResponseStatus, code: String? = nil) {
        if let code {
            runtime.diagnostics.recordLocalError(code: code)
        }
        var headers = HTTPHeaders()
        headers.add(name: "content-length", value: "0")
        headers.add(name: "connection", value: "close")
        let head = HTTPResponseHead(version: .http1_1, status: status, headers: headers)
        responseStarted = true
        context.write(wrapOutboundOut(.head(head)), promise: nil)
        context.writeAndFlush(wrapOutboundOut(.end(nil)), promise: nil)
        context.close(promise: nil)
    }

    private func errorEnvelope(code: String, forwardedUpstream: Bool) -> [String: Any] {
        [
            "error": [
                "message": code,
                "type": "macprovider_local_error",
                "param": NSNull(),
                "code": code,
                "macprovider": ["forwarded_upstream": forwardedUpstream],
            ],
        ]
    }
}

struct ConsumeLocalValidationError: Error {
    let status: HTTPResponseStatus
    let code: String
}

private extension JSONValue {
    var isObject: Bool {
        if case .object = self { return true }
        return false
    }

    func objectString(_ key: String) -> String? {
        guard case .object(let object) = self,
              case .string(let value)? = object[key] else {
            return nil
        }
        return value
    }

    func objectPositiveInt64(_ key: String) -> Int64? {
        guard case .object(let object) = self,
              case .int(let value)? = object[key],
              value > 0 else {
            return nil
        }
        return Int64(value)
    }

    func objectBool(_ key: String) -> Bool? {
        guard case .object(let object) = self,
              case .bool(let value)? = object[key] else {
            return nil
        }
        return value
    }
}

struct ConsumeStatusClient {
    static func fetch(descriptor: ConsumeEndpointDescriptor) async throws -> [String: Any] {
        guard let url = statusURL(from: descriptor.boundURL) else {
            throw ConsumeStartupError(code: "local_endpoint_not_running")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("Bearer \(descriptor.localToken)", forHTTPHeaderField: "Authorization")
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        let session = directLoopbackSession()
        defer { session.invalidateAndCancel() }
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse,
              http.statusCode == 200,
              let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              object["process_launch_id"] as? String == descriptor.launchID else {
            throw ConsumeStartupError(code: "local_endpoint_not_running")
        }
        return object
    }

    private static func statusURL(from boundURL: String) -> URL? {
        guard var components = URLComponents(string: boundURL),
              components.scheme == "http",
              components.user == nil,
              components.password == nil,
              components.query == nil,
              components.fragment == nil,
              components.path.isEmpty || components.path == "/",
              let host = components.host,
              isLoopbackLiteral(host),
              components.port.map({ (1...65535).contains($0) }) ?? false else {
            return nil
        }
        components.path = "/v1/status"
        return components.url
    }

    private static func isLoopbackLiteral(_ host: String) -> Bool {
        let normalized = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]")).lowercased()
        if normalized == "::1" { return true }
        let parts = normalized.split(separator: ".", omittingEmptySubsequences: false)
        return parts.count == 4 &&
            UInt8(parts[0]) == 127 &&
            parts.dropFirst().allSatisfy { UInt8($0) != nil }
    }

    private static func directLoopbackSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 3
        configuration.timeoutIntervalForResource = 5
        configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.httpCookieAcceptPolicy = .never
        configuration.httpAdditionalHeaders = nil
        configuration.connectionProxyDictionary = [:]
        configuration.waitsForConnectivity = false
        return URLSession(configuration: configuration, delegate: NoRedirectURLSessionDelegate(), delegateQueue: nil)
    }
}
