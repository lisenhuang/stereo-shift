import Combine
import Foundation
import Network
import StoreKit

@MainActor
final class SubscriptionManager: ObservableObject {
    // Product IDs from App Store Connect.
    nonisolated static let weeklyVideoProductID = "com.huanglisen.stereoshift.video.weekly"
    nonisolated static let lifetimeVideoProductID = "com.huanglisen.stereoshift.video.lifetime"
    nonisolated static let defaultVideoProductIDs = [weeklyVideoProductID, lifetimeVideoProductID]

    @Published private(set) var products: [Product] = []
    @Published private(set) var isSubscribed = false
    @Published private(set) var canAccessVideo = false
    // Nil until StoreKit has checked the host's current purchases on this launch.
    @Published private(set) var canUseWebShare: Bool?
    @Published private(set) var hasResolvedEntitlements = false
    @Published private(set) var isLoadingProducts = false
    @Published private(set) var isPurchasing = false
    @Published var errorMessage: String?

#if DEBUG
    @Published private(set) var isDebugPaidAccessEnabled = false

    func enableDebugPaidAccessForSession() {
        isDebugPaidAccessEnabled = true
        canUseWebShare = true
        recomputeVideoAccess()
    }
#endif

    private let orderedProductIDs: [String]
    private let productIDSet: Set<String>
    private var updatesTask: Task<Void, Never>?
    private var subscriptionStatusTask: Task<Void, Never>?
    private var webShareExpiryTask: Task<Void, Never>?
    private var expectedWebShareRenewal: Date?
    private var renewalCheckDeadline: Date?
    private let renewalCheckWindow: TimeInterval = 120
    private var entitlementRefreshID = UUID()
    private var pathMonitor: NWPathMonitor?
    private let pathMonitorQueue = DispatchQueue(label: "com.huanglisen.stereoshift.subscription.pathmonitor")
    private let userDefaults: UserDefaults
    private var hasEverSubscribed = false
    private var isNetworkReachable = true

    nonisolated private static let cachedSubscriptionStateKey = "cached_video_subscription_state"
    nonisolated private static let hasCachedSubscriptionStateKey = "has_cached_video_subscription_state"
    nonisolated private static let hasEverSubscribedKey = "has_ever_subscribed_to_video"

    init(productIDs: [String], userDefaults: UserDefaults = .standard) {
        orderedProductIDs = productIDs
        productIDSet = Set(productIDs)
        self.userDefaults = userDefaults

        if userDefaults.bool(forKey: Self.hasCachedSubscriptionStateKey) {
            isSubscribed = userDefaults.bool(forKey: Self.cachedSubscriptionStateKey)
            hasResolvedEntitlements = true
        }
        hasEverSubscribed = userDefaults.bool(forKey: Self.hasEverSubscribedKey) || isSubscribed
        recomputeVideoAccess()

        startPathMonitoring()

        updatesTask = Task { [weak self] in
            await self?.observeTransactionUpdates()
        }

        subscriptionStatusTask = Task { [weak self] in
            for await status in Product.SubscriptionInfo.Status.updates {
                guard let self else { return }
                if case let .verified(transaction) = status.transaction, self.productIDSet.contains(transaction.productID) {
                    await self.refreshEntitlements()
                }
            }
        }

        Task {
            await refreshEntitlements()
            await refreshProducts()
        }
    }

    convenience init() {
        self.init(productIDs: Self.defaultVideoProductIDs)
    }

    deinit {
        updatesTask?.cancel()
        subscriptionStatusTask?.cancel()
        webShareExpiryTask?.cancel()
        pathMonitor?.cancel()
    }

    func refreshProducts() async {
        guard !orderedProductIDs.isEmpty else {
            products = []
            return
        }

        isLoadingProducts = true
        defer { isLoadingProducts = false }

        do {
            let loadedProducts = try await Product.products(for: orderedProductIDs)
            let orderIndex = Dictionary(
                uniqueKeysWithValues: orderedProductIDs.enumerated().map { ($0.element, $0.offset) }
            )
            products = loadedProducts.sorted {
                (orderIndex[$0.id] ?? .max) < (orderIndex[$1.id] ?? .max)
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func refreshEntitlements() async {
        let refreshID = UUID()
        entitlementRefreshID = refreshID
        var hasActiveEntitlement = false
        var shareUntil = Date.distantPast
        var expectsRenewal = false
        var confirmedLoss = false

        for await result in Transaction.currentEntitlements {
            guard case let .verified(transaction) = result else { continue }
            guard productIDSet.contains(transaction.productID) else { continue }
            guard transaction.revocationDate == nil else {
                confirmedLoss = true
                continue
            }
            guard !transaction.isUpgraded else { continue }
            if transaction.expirationDate.map({ $0 > Date() }) ?? true {
                hasActiveEntitlement = true
            }
            if transaction.productID == Self.lifetimeVideoProductID {
                shareUntil = .distantFuture
                break
            }
            if transaction.productID == Self.weeklyVideoProductID, let expiry = transaction.expirationDate {
                let status = await transaction.subscriptionStatus
                // The status update and currentEntitlements can straddle a renewal.
                // Use the expiry belonging to the newest verified transaction in this chain.
                if let status, case let .verified(latest) = status.transaction,
                   latest.originalID == transaction.originalID {
                    if latest.revocationDate != nil || status.state == .revoked {
                        confirmedLoss = true
                    } else if status.state == .subscribed || status.state == .inGracePeriod {
                        shareUntil = max(shareUntil, expiry, latest.expirationDate ?? .distantPast)
                        expectsRenewal = true
                        if case let .verified(renewal) = status.renewalInfo {
                            expectsRenewal = renewal.willAutoRenew
                            if status.state == .inGracePeriod, let end = renewal.gracePeriodExpirationDate {
                                shareUntil = max(shareUntil, end)
                            }
                        }
                    }
                } else {
                    // The current-entitlements transaction itself is verified.
                    shareUntil = max(shareUntil, expiry)
                    expectsRenewal = true
                }
            }
        }

        // A purchase, refund or foreground refresh may have started a newer lookup.
        guard entitlementRefreshID == refreshID else { return }
        webShareExpiryTask?.cancel()
        let remaining = shareUntil.timeIntervalSinceNow
        if remaining > 0 {
            expectedWebShareRenewal = expectsRenewal ? shareUntil : nil
            renewalCheckDeadline = nil
        } else if confirmedLoss {
            expectedWebShareRenewal = nil
            renewalCheckDeadline = nil
        } else if let expiry = expectedWebShareRenewal, renewalCheckDeadline == nil {
            // Hold the session while StoreKit reconciles its snapshots. Withhold all
            // media until the renewed transaction is verified.
            renewalCheckDeadline = min(expiry, Date()).addingTimeInterval(renewalCheckWindow)
        }
        let recheckRemaining = renewalCheckDeadline?.timeIntervalSinceNow ?? 0
        var shareAccess: Bool? = remaining > 0 ? true : (recheckRemaining > 0 ? nil : false)
#if DEBUG
        if isDebugPaidAccessEnabled { shareAccess = true }
#endif
        canUseWebShare = shareAccess
        let nextCheck = recheckRemaining > 0 ? min(2, recheckRemaining) : remaining
        if nextCheck > 0 && shareUntil != .distantFuture {
            webShareExpiryTask = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(nextCheck)) } catch { return }
                await self?.refreshEntitlements()
            }
        }
        isSubscribed = hasActiveEntitlement
        hasResolvedEntitlements = true
        if hasActiveEntitlement {
            hasEverSubscribed = true
            userDefaults.set(true, forKey: Self.hasEverSubscribedKey)
        }
        userDefaults.set(hasActiveEntitlement, forKey: Self.cachedSubscriptionStateKey)
        userDefaults.set(true, forKey: Self.hasCachedSubscriptionStateKey)
        recomputeVideoAccess()
    }

    func purchase(_ product: Product) async {
        guard !isPurchasing else { return }
        isPurchasing = true
        defer { isPurchasing = false }

        do {
            let result = try await product.purchase()
            switch result {
            case let .success(verification):
                let transaction = try verifiedTransaction(from: verification)
                await transaction.finish()
                await refreshEntitlements()
            case .pending:
                errorMessage = NSLocalizedString("Purchase is pending approval.", comment: "")
            case .userCancelled:
                break
            @unknown default:
                break
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func restorePurchases() async {
        do {
            try await AppStore.sync()
            await refreshEntitlements()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func clearError() {
        errorMessage = nil
    }

    private func startPathMonitoring() {
        let monitor = NWPathMonitor()
        pathMonitor = monitor
        monitor.pathUpdateHandler = { [weak self] path in
            let reachable = path.status == .satisfied
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isNetworkReachable = reachable
                self.recomputeVideoAccess()
                if reachable {
                    await self.refreshEntitlements()
                }
            }
        }
        monitor.start(queue: pathMonitorQueue)
    }

    private func recomputeVideoAccess() {
#if DEBUG
        // Memory only: never write the override into StoreKit's cached entitlement state.
        if isDebugPaidAccessEnabled {
            canAccessVideo = true
            return
        }
#endif
        // Offline fallback: if user has ever paid before, allow video while offline.
        canAccessVideo = isSubscribed || (hasEverSubscribed && !isNetworkReachable)
    }

    private func observeTransactionUpdates() async {
        for await result in Transaction.updates {
            guard case let .verified(transaction) = result else { continue }
            guard productIDSet.contains(transaction.productID) else { continue }

            await transaction.finish()
            await refreshEntitlements()
        }
    }

    private func verifiedTransaction(
        from result: VerificationResult<Transaction>
    ) throws -> Transaction {
        switch result {
        case let .verified(transaction):
            return transaction
        case .unverified:
            throw SubscriptionError.verificationFailed
        }
    }
}

enum SubscriptionError: LocalizedError {
    case verificationFailed

    var errorDescription: String? {
        switch self {
        case .verificationFailed:
            return NSLocalizedString("Purchase verification failed.", comment: "")
        }
    }
}
