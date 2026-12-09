//
//  QSPurchase.swift
//  QSInAppPurchase
//

import Foundation
import StoreKit
#if canImport(UIKit) && !os(watchOS)
import UIKit
#endif

/// StoreKit 2 会员内购核心管理类（2.0.0）
@MainActor
public final class QSPurchase {
    // MARK: - Internal Model

    private struct RefreshSnapshot: Sendable {
        let isConfigurationEmpty: Bool
        let activeVipEntitlements: [QSPurchaseTransaction]
        let unverifiedVipProductIDs: [String]
        let firstUnverifiedReason: String?
        let renewalStates: [QSRenewalState]
        let nextReverifyDate: Date?
    }

    private final class ObserverBox<Value> {
        weak var token: QSPurchaseObservation?
        let handler: (Value) -> Void

        init(token: QSPurchaseObservation, handler: @escaping (Value) -> Void) {
            self.token = token
            self.handler = handler
        }
    }

    // MARK: - Lifecycle

    public static let shared = QSPurchase()

    private init(storage: QSPurchaseStorage? = nil) {
        self.storage = storage ?? QSPurchaseStorage()
    }

    deinit {
        updatesTask?.cancel()
        unfinishedTask?.cancel()
        historyTask?.cancel()
        expirationTimerTask?.cancel()
        activeRefreshTask?.cancel()
        #if canImport(UIKit) && !os(watchOS)
        foregroundTask?.cancel()
        #endif
    }

    // MARK: - Public Func

    /// 显式配置并启动内购监听与首次权益扫描（重复调用幂等，不会重复注册监听）
    public func start(configuration: QSPurchaseConfiguration) {
        if isStarted {
            updateConfiguration(configuration)
            return
        }

        self.configuration = configuration
        self.isStarted = true
        storage.migrateLegacyRecordsIfNeeded()

        if configuration.vipProductIDs.isEmpty {
            notifyDiagnostics(.emptyVipProductIDs)
        }

        startTransactionUpdatesListener()
        startForegroundReverificationIfNeeded()
        scheduleUnfinishedTransactionsProcessing()
        scheduleHistoryTransactionsCheck()

        Task { [weak self] in
            await self?.refreshEntitlementsForBackground()
        }
    }

    /// 动态更新配置（例如远端下发新会员 SKU 后），已启动时会立即补查未完成交易并刷新权益
    public func updateConfiguration(_ configuration: QSPurchaseConfiguration) {
        self.configuration = configuration
        if configuration.vipProductIDs.isEmpty {
            notifyDiagnostics(.emptyVipProductIDs)
        }

        guard isStarted else { return }

        scheduleUnfinishedTransactionsProcessing()
        Task { [weak self] in
            await self?.refreshEntitlementsForBackground()
        }
    }

    /// 获取商品列表（按 `productID` 增量合并缓存，并按入参顺序返回）
    public func getProducts(
        productIds: [String],
        forceRefresh: Bool = false
    ) async throws -> [Product] {
        guard !productIds.isEmpty else { return [] }

        let idsToFetch: [String]
        if forceRefresh {
            idsToFetch = Array(Set(productIds))
        } else {
            let missing = productIds.filter { cachedProducts[$0] == nil }
            idsToFetch = Array(Set(missing))
        }

        if !idsToFetch.isEmpty {
            do {
                let fetchedProducts = try await Product.products(for: idsToFetch)
                for product in fetchedProducts {
                    cachedProducts[product.id] = product
                }
            } catch {
                throw QSPurchaseError.storeKitError(error.localizedDescription)
            }
        }

        return productIds.compactMap { cachedProducts[$0] }
    }

    /// 通过商品 ID 读取已缓存商品
    public func getProduct(by id: String) -> Product? {
        cachedProducts[id]
    }

    /// 发起购买（自动拦截未启动、名单外、消耗品与缺失时长的非自动续订商品，并防同商品连点）
    public func purchase(
        product: Product,
        options: Set<Product.PurchaseOption> = []
    ) async throws -> QSPurchaseResult {
        try validatePurchasableProduct(product)

        guard !inFlightPurchaseProductIDs.contains(product.id) else {
            throw QSPurchaseError.purchaseInProgress(productID: product.id)
        }

        inFlightPurchaseProductIDs.insert(product.id)
        defer { inFlightPurchaseProductIDs.remove(product.id) }

        let purchaseResult: Product.PurchaseResult
        do {
            purchaseResult = try await product.purchase(options: options)
        } catch {
            throw QSPurchaseError.storeKitError(error.localizedDescription)
        }

        switch purchaseResult {
        case let .success(verificationResult):
            guard let transaction = try await handleIncomingTransaction(
                verificationResult: verificationResult,
                shouldFinish: true
            ) else {
                throw QSPurchaseError.unconfiguredProduct(productID: product.id)
            }
            return .success(transaction)

        case .userCancelled:
            return .userCancelled

        case .pending:
            return .pending

        @unknown default:
            return .pending
        }
    }

    /// 通过商品 ID 发起购买（若本地未缓存则自动拉取一次）
    public func purchase(
        productID: String,
        options: Set<Product.PurchaseOption> = []
    ) async throws -> QSPurchaseResult {
        guard isStarted, let configuration else {
            throw QSPurchaseError.notStarted
        }
        guard !configuration.vipProductIDs.isEmpty else {
            throw QSPurchaseError.emptyVipProductIDs
        }
        guard configuration.vipProductIDs.contains(productID) else {
            throw QSPurchaseError.unconfiguredProduct(productID: productID)
        }

        let product: Product
        if let cached = cachedProducts[productID] {
            product = cached
        } else {
            let fetched = try await getProducts(productIds: [productID], forceRefresh: true)
            guard let matched = fetched.first else {
                throw QSPurchaseError.productNotFound(productID: productID)
            }
            product = matched
        }

        return try await purchase(product: product, options: options)
    }

    /// 用户主动恢复购买（先 `AppStore.sync()`，再等待同步后的最新权益扫描快照）
    public func restorePurchases() async throws -> QSRestoreResult {
        guard isStarted, let configuration else {
            throw QSPurchaseError.notStarted
        }
        guard !configuration.vipProductIDs.isEmpty else {
            throw QSPurchaseError.emptyVipProductIDs
        }
        guard !isRestoring else {
            throw QSPurchaseError.restoreInProgress
        }

        isRestoring = true
        defer { isRestoring = false }

        do {
            try await AppStore.sync()
        } catch {
            throw QSPurchaseError.storeKitError(error.localizedDescription)
        }

        let snapshot = await performCoalescedRefresh()
        if !snapshot.activeVipEntitlements.isEmpty {
            return .restored(entitlements: snapshot.activeVipEntitlements)
        }
        if !snapshot.unverifiedVipProductIDs.isEmpty {
            throw QSPurchaseError.unverifiedEntitlementCandidates(
                productIDs: snapshot.unverifiedVipProductIDs,
                reason: snapshot.firstUnverifiedReason ?? "本地签名验证失败"
            )
        }
        return .noActiveEntitlements
    }

    /// 主动刷新当前会员权益（watchOS 可在 `scenePhase == .active` 时调用）
    @discardableResult
    public func refreshEntitlements() async throws -> QSVipState {
        guard isStarted, let configuration else {
            throw QSPurchaseError.notStarted
        }
        guard !configuration.vipProductIDs.isEmpty else {
            throw QSPurchaseError.emptyVipProductIDs
        }

        let snapshot = await performCoalescedRefresh()
        if snapshot.activeVipEntitlements.isEmpty, !snapshot.unverifiedVipProductIDs.isEmpty {
            throw QSPurchaseError.unverifiedEntitlementCandidates(
                productIDs: snapshot.unverifiedVipProductIDs,
                reason: snapshot.firstUnverifiedReason ?? "本地签名验证失败"
            )
        }
        return vipState
    }

    /// 观察 VIP 状态变化（支持多播；`deliverCurrent == true` 且已有明确结论时立即回调一次）
    public func observeVipState(
        deliverCurrent: Bool = true,
        handler: @escaping (QSVipState) -> Void
    ) -> QSPurchaseObservation {
        let id = UUID()
        let token = QSPurchaseObservation { [weak self] in
            self?.vipStateObservers.removeValue(forKey: id)
        }
        vipStateObservers[id] = ObserverBox(token: token, handler: handler)

        if deliverCurrent, vipState.isVerified {
            handler(vipState)
        }
        return token
    }

    /// 获取 VIP 状态异步流（适用于 SwiftUI `.task`）
    public func vipStateStream(deliverCurrent: Bool = true) -> AsyncStream<QSVipState> {
        AsyncStream { continuation in
            let id = UUID()
            vipStateStreamContinuations[id] = continuation
            if deliverCurrent, vipState.isVerified {
                continuation.yield(vipState)
            }
            continuation.onTermination = { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.vipStateStreamContinuations.removeValue(forKey: id)
                }
            }
        }
    }

    /// 观察本库会员交易的完成或变更（如 `.pending` 后续批准、自动续订、跨设备购买、退款/撤销更新）
    public func observeTransactionUpdates(
        handler: @escaping (QSPurchaseTransaction) -> Void
    ) -> QSPurchaseObservation {
        let id = UUID()
        let token = QSPurchaseObservation { [weak self] in
            self?.transactionUpdateObservers.removeValue(forKey: id)
        }
        transactionUpdateObservers[id] = ObserverBox(token: token, handler: handler)
        return token
    }

    /// 观察自动续订当前的续订意愿快照（适合 UI 展示，支持同周期关 → 开 → 再关，无需确认）
    public func observeRenewalState(
        deliverCurrent: Bool = true,
        handler: @escaping ([QSRenewalState]) -> Void
    ) -> QSPurchaseObservation {
        let id = UUID()
        let token = QSPurchaseObservation { [weak self] in
            self?.renewalStateObservers.removeValue(forKey: id)
        }
        renewalStateObservers[id] = ObserverBox(token: token, handler: handler)

        if deliverCurrent, hasCompletedInitialRenewalSnapshot {
            handler(currentRenewalStates)
        }
        return token
    }

    /// 观察持久化可靠续订变化事件（注册后立即补发所有尚未确认的历史事件；处理成功后请调用 `acknowledgeRenewalEvent(id:)`）
    public func observeRenewalEvents(
        handler: @escaping (QSRenewalEvent) -> Void
    ) -> QSPurchaseObservation {
        let id = UUID()
        let token = QSPurchaseObservation { [weak self] in
            self?.renewalEventObservers.removeValue(forKey: id)
        }
        renewalEventObservers[id] = ObserverBox(token: token, handler: handler)

        let pendingEvents = storage.loadPendingRenewalEvents()
        for event in pendingEvents {
            handler(event)
        }
        return token
    }

    /// 确认某条可靠续订事件已由宿主处理成功，随后从持久化待投递队列中移除
    public func acknowledgeRenewalEvent(id eventID: String) {
        storage.acknowledgePendingRenewalEvent(id: eventID)
    }

    /// 获取当前所有尚未确认的持久化续订事件
    public func pendingRenewalEvents() -> [QSRenewalEvent] {
        storage.loadPendingRenewalEvents()
    }

    /// 观察后台刷新或交易监听过程中产生的诊断错误（如未验证候选、签名失败等）
    public func observeDiagnostics(
        handler: @escaping (QSPurchaseError) -> Void
    ) -> QSPurchaseObservation {
        let id = UUID()
        let token = QSPurchaseObservation { [weak self] in
            self?.diagnosticObservers.removeValue(forKey: id)
        }
        diagnosticObservers[id] = ObserverBox(token: token, handler: handler)
        return token
    }

    // MARK: - Private Func

    private func validatePurchasableProduct(_ product: Product) throws {
        guard isStarted, let configuration else {
            throw QSPurchaseError.notStarted
        }
        guard !configuration.vipProductIDs.isEmpty else {
            throw QSPurchaseError.emptyVipProductIDs
        }
        guard product.type != .consumable else {
            throw QSPurchaseError.unsupportedProductType(productID: product.id, productType: product.type)
        }
        guard configuration.vipProductIDs.contains(product.id) else {
            throw QSPurchaseError.unconfiguredProduct(productID: product.id)
        }
        if product.type == .nonRenewable {
            guard (configuration.nonRenewableDurations[product.id] ?? 0) > 0 else {
                throw QSPurchaseError.missingNonRenewableDuration(productID: product.id)
            }
        }
    }

    private func isOwnedVipTransaction(
        _ transaction: Transaction,
        configuration: QSPurchaseConfiguration
    ) -> Bool {
        guard transaction.productType != .consumable else {
            return false
        }
        guard configuration.vipProductIDs.contains(transaction.productID) else {
            return false
        }
        if transaction.productType == .nonRenewable {
            return (configuration.nonRenewableDurations[transaction.productID] ?? 0) > 0
        }
        return transaction.productType == .autoRenewable || transaction.productType == .nonConsumable
    }

    private func startTransactionUpdatesListener() {
        guard updatesTask == nil else { return }
        updatesTask = Task { [weak self] in
            for await verificationResult in Transaction.updates {
                guard let self else { break }
                if Task.isCancelled { break }
                do {
                    _ = try await self.handleIncomingTransaction(
                        verificationResult: verificationResult,
                        shouldFinish: true
                    )
                } catch {
                    // 诊断错误已在 handleIncomingTransaction 中上报
                }
            }
        }
    }

    private func scheduleUnfinishedTransactionsProcessing() {
        unfinishedTask?.cancel()
        unfinishedTask = Task { [weak self] in
            for await verificationResult in Transaction.unfinished {
                guard let self else { break }
                if Task.isCancelled { break }
                do {
                    _ = try await self.handleIncomingTransaction(
                        verificationResult: verificationResult,
                        shouldFinish: true
                    )
                } catch {
                    // 诊断错误已在 handleIncomingTransaction 中上报
                }
            }
        }
    }

    private func scheduleHistoryTransactionsCheck() {
        guard !hasHistoryTransactions, historyTask == nil else { return }
        historyTask = Task { [weak self] in
            defer { self?.historyTask = nil }
            for await result in Transaction.all {
                guard let self else { return }
                if Task.isCancelled { return }
                if case .verified = result {
                    self.hasHistoryTransactions = true
                    return
                }
            }
        }
    }

    private func startForegroundReverificationIfNeeded() {
        #if canImport(UIKit) && !os(watchOS)
        guard foregroundTask == nil else { return }
        foregroundTask = Task { [weak self] in
            for await _ in NotificationCenter.default.notifications(named: UIApplication.willEnterForegroundNotification) {
                guard let self, !Task.isCancelled else { break }
                await self.refreshEntitlementsForBackground()
            }
        }
        #endif
    }

    private func refreshEntitlementsForBackground() async {
        guard isStarted else { return }
        let snapshot = await performCoalescedRefresh()
        if !snapshot.isConfigurationEmpty,
           snapshot.activeVipEntitlements.isEmpty,
           !snapshot.unverifiedVipProductIDs.isEmpty {
            notifyDiagnostics(
                .unverifiedEntitlementCandidates(
                    productIDs: snapshot.unverifiedVipProductIDs,
                    reason: snapshot.firstUnverifiedReason ?? "本地签名验证失败"
                )
            )
        }
    }

    /// 统一处理来自主动购买、`Transaction.updates`、`Transaction.unfinished` 的交易
    private func handleIncomingTransaction(
        verificationResult: VerificationResult<Transaction>,
        shouldFinish: Bool
    ) async throws -> QSPurchaseTransaction? {
        switch verificationResult {
        case let .unverified(transaction, error):
            let purchaseError = QSPurchaseError.unverifiedTransaction(
                productID: transaction.productID,
                reason: error.localizedDescription
            )
            notifyDiagnostics(purchaseError)
            throw purchaseError

        case let .verified(transaction):
            guard let configuration,
                  isOwnedVipTransaction(transaction, configuration: configuration) else {
                // 非本库商品：不交付、不代为 finish，交由对应模块处理
                return nil
            }

            let initialEffectiveExpirationDate: Date?
            switch transaction.productType {
            case .autoRenewable:
                initialEffectiveExpirationDate = transaction.expirationDate
            case .nonRenewable:
                let duration = configuration.nonRenewableDurations[transaction.productID] ?? 0
                initialEffectiveExpirationDate = transaction.purchaseDate.addingTimeInterval(duration)
            default:
                initialEffectiveExpirationDate = nil
            }

            let baseTransaction = QSPurchaseTransaction(
                transaction: transaction,
                jwsRepresentation: verificationResult.jwsRepresentation,
                effectiveExpirationDate: initialEffectiveExpirationDate,
                isFreeTrial: resolveIsFreeTrial(for: transaction)
            )
            let fingerprint = baseTransaction.deliveryFingerprint

            if let existingTask = inFlightTransactionTasks[fingerprint] {
                return try await existingTask.value
            }

            let task = Task<QSPurchaseTransaction?, Error> { [weak self] in
                guard let self else { return nil }
                let snapshot = await self.performCoalescedRefresh()

                let deliveredTransaction: QSPurchaseTransaction
                if transaction.productType == .nonRenewable,
                   let matched = snapshot.activeVipEntitlements.first(where: { $0.productID == transaction.productID }) {
                    deliveredTransaction = QSPurchaseTransaction(
                        transaction: transaction,
                        jwsRepresentation: verificationResult.jwsRepresentation,
                        effectiveExpirationDate: matched.expirationDate,
                        isFreeTrial: baseTransaction.isFreeTrial
                    )
                } else {
                    deliveredTransaction = baseTransaction
                }

                if !self.storage.hasDeliveredTransaction(fingerprint: fingerprint) {
                    self.storage.recordDeliveredTransaction(fingerprint: fingerprint)
                    self.notifyTransactionObservers(deliveredTransaction)
                }

                if shouldFinish {
                    await transaction.finish()
                }

                return deliveredTransaction
            }

            inFlightTransactionTasks[fingerprint] = task
            defer { inFlightTransactionTasks.removeValue(forKey: fingerprint) }
            return try await task.value
        }
    }

    /// 单飞 + 脏标记串行合并刷新：保证并发触发时旧扫描结果永不覆盖新状态
    private func performCoalescedRefresh() async -> RefreshSnapshot {
        if let activeRefreshTask {
            needsAnotherRefresh = true
            return await activeRefreshTask.value
        }

        let task = Task<RefreshSnapshot, Never> { [weak self] in
            guard let self else {
                return RefreshSnapshot(
                    isConfigurationEmpty: true,
                    activeVipEntitlements: [],
                    unverifiedVipProductIDs: [],
                    firstUnverifiedReason: nil,
                    renewalStates: [],
                    nextReverifyDate: nil
                )
            }

            var latestSnapshot: RefreshSnapshot
            repeat {
                self.needsAnotherRefresh = false
                latestSnapshot = await self.computeEntitlementsSnapshot()
            } while self.needsAnotherRefresh

            self.commitSnapshot(latestSnapshot)
            self.activeRefreshTask = nil
            return latestSnapshot
        }

        activeRefreshTask = task
        return await task.value
    }

    private func computeEntitlementsSnapshot() async -> RefreshSnapshot {
        guard let configuration, !configuration.vipProductIDs.isEmpty else {
            return RefreshSnapshot(
                isConfigurationEmpty: true,
                activeVipEntitlements: [],
                unverifiedVipProductIDs: [],
                firstUnverifiedReason: nil,
                renewalStates: [],
                nextReverifyDate: nil
            )
        }

        let now = Date()
        var activeEntitlements: [QSPurchaseTransaction] = []
        var unverifiedCandidateIDs: [String] = []
        var firstUnverifiedReason: String?
        var renewalStates: [QSRenewalState] = []
        var nextReverifyDate: Date?

        func recordNextReverifyDate(_ candidate: Date?) {
            guard let candidate, candidate > now else { return }
            if let existing = nextReverifyDate {
                if candidate < existing {
                    nextReverifyDate = candidate
                }
            } else {
                nextReverifyDate = candidate
            }
        }

        func recordUnverifiedCandidate(productID: String, reason: String) {
            if !unverifiedCandidateIDs.contains(productID) {
                unverifiedCandidateIDs.append(productID)
            }
            if firstUnverifiedReason == nil {
                firstUnverifiedReason = reason
            }
        }

        // 1. 扫描当前有效权益（自动续订、会员买断、以及不叠加模式下的非自动续订）
        for await verificationResult in Transaction.currentEntitlements {
            switch verificationResult {
            case let .unverified(transaction, error):
                if configuration.vipProductIDs.contains(transaction.productID),
                   transaction.productType != .consumable {
                    recordUnverifiedCandidate(
                        productID: transaction.productID,
                        reason: error.localizedDescription
                    )
                }

            case let .verified(transaction):
                guard isOwnedVipTransaction(transaction, configuration: configuration) else {
                    continue
                }
                guard transaction.revocationDate == nil, !transaction.isUpgraded else {
                    continue
                }

                switch transaction.productType {
                case .autoRenewable:
                    let isFreeTrial = resolveIsFreeTrial(for: transaction)
                    let status = await transaction.subscriptionStatus
                    var isActive = false
                    var reverifyDate: Date? = transaction.expirationDate

                    if let status {
                        let verifiedRenewalInfo: Product.SubscriptionInfo.RenewalInfo?
                        if case let .verified(info) = status.renewalInfo {
                            verifiedRenewalInfo = info
                        } else {
                            verifiedRenewalInfo = nil
                        }

                        switch status.state {
                        case .subscribed:
                            isActive = true
                            reverifyDate = transaction.expirationDate

                        case .inGracePeriod:
                            isActive = true
                            reverifyDate = verifiedRenewalInfo?.gracePeriodExpirationDate ?? transaction.expirationDate

                        case .inBillingRetryPeriod, .expired, .revoked:
                            isActive = false

                        default:
                            isActive = true
                            reverifyDate = transaction.expirationDate
                        }

                        if isActive, let info = verifiedRenewalInfo {
                            renewalStates.append(
                                QSRenewalState(
                                    productID: transaction.productID,
                                    transactionID: transaction.id,
                                    originalTransactionID: transaction.originalID,
                                    willAutoRenew: info.willAutoRenew,
                                    expirationDate: transaction.expirationDate,
                                    isFreeTrial: isFreeTrial
                                )
                            )
                        }
                    } else {
                        // 离线或读取 subscriptionStatus 失败：信任 currentEntitlements 中未撤销、未升级的已验证交易
                        isActive = true
                        reverifyDate = transaction.expirationDate
                    }

                    if isActive {
                        activeEntitlements.append(
                            QSPurchaseTransaction(
                                transaction: transaction,
                                jwsRepresentation: verificationResult.jwsRepresentation,
                                effectiveExpirationDate: transaction.expirationDate,
                                isFreeTrial: isFreeTrial
                            )
                        )
                        recordNextReverifyDate(reverifyDate)
                    }

                case .nonConsumable:
                    activeEntitlements.append(
                        QSPurchaseTransaction(
                            transaction: transaction,
                            jwsRepresentation: verificationResult.jwsRepresentation,
                            effectiveExpirationDate: nil,
                            isFreeTrial: false
                        )
                    )

                case .nonRenewable:
                    guard configuration.nonRenewableExpirationPolicy == .fromLatestPurchase else {
                        // 累加模式由下方基于 Transaction.all 统一重建
                        continue
                    }
                    let duration = configuration.nonRenewableDurations[transaction.productID] ?? 0
                    let expirationDate = transaction.purchaseDate.addingTimeInterval(duration)
                    if expirationDate > now {
                        activeEntitlements.append(
                            QSPurchaseTransaction(
                                transaction: transaction,
                                jwsRepresentation: verificationResult.jwsRepresentation,
                                effectiveExpirationDate: expirationDate,
                                isFreeTrial: false
                            )
                        )
                        recordNextReverifyDate(expirationDate)
                    }

                default:
                    continue
                }
            }
        }

        // 2. 累加模式（默认）：基于 Transaction.all 去重并排除撤销交易重建非自动续订有效期
        if configuration.nonRenewableExpirationPolicy == .stackDurations {
            let stackedProductIDs = configuration.vipProductIDs.filter {
                (configuration.nonRenewableDurations[$0] ?? 0) > 0
            }

            if !stackedProductIDs.isEmpty {
                var groupedTransactions: [String: [UInt64: (Transaction, String)]] = [:]

                for await verificationResult in Transaction.all {
                    switch verificationResult {
                    case let .unverified(transaction, error):
                        if stackedProductIDs.contains(transaction.productID),
                           transaction.productType == .nonRenewable {
                            recordUnverifiedCandidate(
                                productID: transaction.productID,
                                reason: error.localizedDescription
                            )
                        }

                    case let .verified(transaction):
                        guard stackedProductIDs.contains(transaction.productID),
                              transaction.productType == .nonRenewable,
                              transaction.revocationDate == nil else {
                            continue
                        }
                        var productMap = groupedTransactions[transaction.productID] ?? [:]
                        productMap[transaction.id] = (transaction, verificationResult.jwsRepresentation)
                        groupedTransactions[transaction.productID] = productMap
                    }
                }

                for (productID, txMap) in groupedTransactions {
                    guard let duration = configuration.nonRenewableDurations[productID], duration > 0 else {
                        continue
                    }
                    let sortedEntries = txMap.values.sorted { lhs, rhs in
                        if lhs.0.purchaseDate != rhs.0.purchaseDate {
                            return lhs.0.purchaseDate < rhs.0.purchaseDate
                        }
                        return lhs.0.id < rhs.0.id
                    }

                    var currentEnd = Date.distantPast
                    for (transaction, _) in sortedEntries {
                        let start = max(currentEnd, transaction.purchaseDate)
                        currentEnd = start.addingTimeInterval(duration)
                    }

                    if currentEnd > now, let latest = sortedEntries.last {
                        activeEntitlements.append(
                            QSPurchaseTransaction(
                                transaction: latest.0,
                                jwsRepresentation: latest.1,
                                effectiveExpirationDate: currentEnd,
                                isFreeTrial: false
                            )
                        )
                        recordNextReverifyDate(currentEnd)
                    }
                }
            }
        }

        activeEntitlements.sort { lhs, rhs in
            if lhs.productID != rhs.productID {
                return lhs.productID < rhs.productID
            }
            return lhs.transactionID < rhs.transactionID
        }

        renewalStates.sort { lhs, rhs in
            if lhs.productID != rhs.productID {
                return lhs.productID < rhs.productID
            }
            return lhs.transactionID < rhs.transactionID
        }

        return RefreshSnapshot(
            isConfigurationEmpty: false,
            activeVipEntitlements: activeEntitlements,
            unverifiedVipProductIDs: unverifiedCandidateIDs,
            firstUnverifiedReason: firstUnverifiedReason,
            renewalStates: renewalStates,
            nextReverifyDate: nextReverifyDate
        )
    }

    /// 原子提交最新扫描快照（内部无任何 `await` 挂起点）
    private func commitSnapshot(_ snapshot: RefreshSnapshot) {
        guard !snapshot.isConfigurationEmpty else { return }

        // 无有效会员权益且存在未验证会员候选：保留现有状态，不发布虚假的 .inactive，也不延长到期定时器
        if snapshot.activeVipEntitlements.isEmpty, !snapshot.unverifiedVipProductIDs.isEmpty {
            return
        }

        let targetState: QSVipState = snapshot.activeVipEntitlements.isEmpty ? .inactive : .active
        let previousVipState = vipState
        let previousRenewalStates = currentRenewalStates

        activeVipEntitlements = snapshot.activeVipEntitlements
        storage.cachedVipHint = targetState.isVip
        scheduleExpirationReverifyTimer(at: snapshot.nextReverifyDate)

        let newlyPersistedEvents = processRenewalStateTransitions(snapshot.renewalStates)

        if targetState == .active, !hasHistoryTransactions {
            scheduleHistoryTransactionsCheck()
        }

        if previousVipState != targetState {
            vipState = targetState
            notifyVipStateObservers(targetState)
        }

        let shouldBroadcastRenewalStates = !hasCompletedInitialRenewalSnapshot || previousRenewalStates != snapshot.renewalStates
        hasCompletedInitialRenewalSnapshot = true
        currentRenewalStates = snapshot.renewalStates
        if shouldBroadcastRenewalStates {
            notifyRenewalStateObservers(snapshot.renewalStates)
        }

        for event in newlyPersistedEvents {
            notifyRenewalEventObservers(event)
        }
    }

    /// 对比续订意愿变化并先落盘后返回待分发可靠事件
    private func processRenewalStateTransitions(_ states: [QSRenewalState]) -> [QSRenewalEvent] {
        var emittedEvents: [QSRenewalEvent] = []

        for state in states {
            let previousWillAutoRenew = storage.lastKnownWillAutoRenew(for: state.transactionID)
            storage.setLastKnownWillAutoRenew(state.willAutoRenew, for: state.transactionID)

            switch (previousWillAutoRenew, state.willAutoRenew) {
            case (nil, false):
                // 首次在 2.0 观察到已关闭续订：若已被 1.x 旧记录迁移基线覆盖，则抑制首次重复上报
                if !storage.isLegacyMigratedAutoRenewCancel(transactionID: state.transactionID) {
                    let event = QSRenewalEvent(
                        kind: .autoRenewCancelled,
                        productID: state.productID,
                        transactionID: state.transactionID,
                        expirationDate: state.expirationDate,
                        isFreeTrial: state.isFreeTrial
                    )
                    storage.appendPendingRenewalEvent(event)
                    emittedEvents.append(event)
                }

                if state.isFreeTrial == true,
                   !storage.isLegacyMigratedFreeTrialCancel(transactionID: state.transactionID) {
                    let trialEvent = QSRenewalEvent(
                        kind: .freeTrialCancelled,
                        productID: state.productID,
                        transactionID: state.transactionID,
                        expirationDate: state.expirationDate,
                        isFreeTrial: true
                    )
                    storage.appendPendingRenewalEvent(trialEvent)
                    emittedEvents.append(trialEvent)
                }

            case (true, false):
                // 同周期明确从开启转为关闭（含关→开→再关），不受 1.x 迁移基线抑制
                let event = QSRenewalEvent(
                    kind: .autoRenewCancelled,
                    productID: state.productID,
                    transactionID: state.transactionID,
                    expirationDate: state.expirationDate,
                    isFreeTrial: state.isFreeTrial
                )
                storage.appendPendingRenewalEvent(event)
                emittedEvents.append(event)

                if state.isFreeTrial == true {
                    let trialEvent = QSRenewalEvent(
                        kind: .freeTrialCancelled,
                        productID: state.productID,
                        transactionID: state.transactionID,
                        expirationDate: state.expirationDate,
                        isFreeTrial: true
                    )
                    storage.appendPendingRenewalEvent(trialEvent)
                    emittedEvents.append(trialEvent)
                }

            case (false, true):
                let resumedEvent = QSRenewalEvent(
                    kind: .autoRenewResumed,
                    productID: state.productID,
                    transactionID: state.transactionID,
                    expirationDate: state.expirationDate,
                    isFreeTrial: state.isFreeTrial
                )
                storage.appendPendingRenewalEvent(resumedEvent)
                emittedEvents.append(resumedEvent)

            default:
                break
            }
        }

        return emittedEvents
    }

    private func scheduleExpirationReverifyTimer(at date: Date?) {
        expirationTimerTask?.cancel()
        expirationTimerTask = nil

        guard let date else { return }
        let rawDelay = date.timeIntervalSinceNow + 2.0
        guard rawDelay > 0 else { return }

        // 单次定时上限 7 天，避免超长睡眠任务；到期前若重新进入前台会自动复核并重置定时器
        let maxInterval: TimeInterval = 7 * 24 * 3600
        let delay = min(rawDelay, maxInterval)

        expirationTimerTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .seconds(delay))
            } catch {
                return
            }
            guard let self, !Task.isCancelled else { return }
            await self.refreshEntitlementsForBackground()
        }
    }

    /// 精确识别交易是否属于免费试用：
    /// 无优惠 -> `false`；有优惠时按 17.2+ 类型化字段或 17.0–17.1 JWS 字符串识别；缺失/未知 -> `nil`
    private func resolveIsFreeTrial(for transaction: Transaction) -> Bool? {
        if #available(iOS 17.2, watchOS 10.2, *) {
            guard let offer = transaction.offer else {
                return false
            }
            guard let paymentMode = offer.paymentMode else {
                return nil
            }
            return paymentMode == .freeTrial
        } else {
            return resolveLegacyIsFreeTrial(for: transaction)
        }
    }

    @available(iOS, deprecated: 17.2)
    @available(watchOS, deprecated: 10.2)
    private func resolveLegacyIsFreeTrial(for transaction: Transaction) -> Bool? {
        guard transaction.offerType != nil else {
            return false
        }
        guard let rawMode = transaction.offerPaymentModeStringRepresentation else {
            return nil
        }
        switch rawMode {
        case "FREE_TRIAL":
            return true
        case "PAY_AS_YOU_GO", "PAY_UP_FRONT", "ONE_TIME":
            return false
        default:
            return nil
        }
    }

    private func notifyVipStateObservers(_ state: QSVipState) {
        let activeHandlers = pruneAndCollectHandlers(from: &vipStateObservers)
        for handler in activeHandlers {
            handler(state)
        }
        for continuation in vipStateStreamContinuations.values {
            continuation.yield(state)
        }
    }

    private func notifyTransactionObservers(_ transaction: QSPurchaseTransaction) {
        let activeHandlers = pruneAndCollectHandlers(from: &transactionUpdateObservers)
        for handler in activeHandlers {
            handler(transaction)
        }
    }

    private func notifyRenewalStateObservers(_ states: [QSRenewalState]) {
        let activeHandlers = pruneAndCollectHandlers(from: &renewalStateObservers)
        for handler in activeHandlers {
            handler(states)
        }
    }

    private func notifyRenewalEventObservers(_ event: QSRenewalEvent) {
        let activeHandlers = pruneAndCollectHandlers(from: &renewalEventObservers)
        for handler in activeHandlers {
            handler(event)
        }
    }

    private func notifyDiagnostics(_ error: QSPurchaseError) {
        let activeHandlers = pruneAndCollectHandlers(from: &diagnosticObservers)
        for handler in activeHandlers {
            handler(error)
        }
    }

    private func pruneAndCollectHandlers<Value>(
        from storage: inout [UUID: ObserverBox<Value>]
    ) -> [(Value) -> Void] {
        var deadIDs: [UUID] = []
        var handlers: [(Value) -> Void] = []
        for (id, box) in storage {
            if box.token == nil {
                deadIDs.append(id)
            } else {
                handlers.append(box.handler)
            }
        }
        for id in deadIDs {
            storage.removeValue(forKey: id)
        }
        return handlers
    }

    // MARK: - Property

    /// 当前配置项
    public private(set) var configuration: QSPurchaseConfiguration?
    /// 是否已完成 `start(configuration:)` 启动
    public private(set) var isStarted: Bool = false
    /// 当前会员权益状态（只读三态：`.unknown` / `.active` / `.inactive`）
    public private(set) var vipState: QSVipState = .unknown
    /// 是否已确认拥有有效 VIP 权益（`vipState.isVip` 便利读值）
    public var isVip: Bool {
        vipState.isVip
    }
    /// 冷启动首帧展示占位提示（仅用于首屏未校验前的 UI 占位，绝不参与真实授权判断）
    public var cachedIsVipHint: Bool {
        guard configuration?.allowsCachedVipHint ?? true else { return false }
        return storage.cachedVipHint
    }
    /// 当前已验证且有效的本库会员权益列表
    public private(set) var activeVipEntitlements: [QSPurchaseTransaction] = []
    /// 当前活跃自动续订商品的续订意愿快照
    public private(set) var currentRenewalStates: [QSRenewalState] = []
    /// 当前 Apple ID 在 App 内是否存在任意已验证历史交易（延续 1.x 口径）
    public private(set) var hasHistoryTransactions: Bool = false

    private let storage: QSPurchaseStorage
    private var cachedProducts: [String: Product] = [:]
    private var inFlightPurchaseProductIDs: Set<String> = []
    private var isRestoring: Bool = false
    private var hasCompletedInitialRenewalSnapshot: Bool = false

    private var updatesTask: Task<Void, Never>?
    private var unfinishedTask: Task<Void, Never>?
    private var historyTask: Task<Void, Never>?
    private var expirationTimerTask: Task<Void, Never>?
    private var activeRefreshTask: Task<RefreshSnapshot, Never>?
    private var needsAnotherRefresh: Bool = false
    private var inFlightTransactionTasks: [String: Task<QSPurchaseTransaction?, Error>] = [:]

    private var vipStateObservers: [UUID: ObserverBox<QSVipState>] = [:]
    private var vipStateStreamContinuations: [UUID: AsyncStream<QSVipState>.Continuation] = [:]
    private var transactionUpdateObservers: [UUID: ObserverBox<QSPurchaseTransaction>] = [:]
    private var renewalStateObservers: [UUID: ObserverBox<[QSRenewalState]>] = [:]
    private var renewalEventObservers: [UUID: ObserverBox<QSRenewalEvent>] = [:]
    private var diagnosticObservers: [UUID: ObserverBox<QSPurchaseError>] = [:]

    #if canImport(UIKit) && !os(watchOS)
    private var foregroundTask: Task<Void, Never>?
    #endif
}
