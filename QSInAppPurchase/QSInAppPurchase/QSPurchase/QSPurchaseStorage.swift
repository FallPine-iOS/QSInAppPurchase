//
//  QSPurchaseStorage.swift
//  QSInAppPurchase
//

import Foundation

/// 内购本地持久化存储（带 `com.qspurchase.v2.` 命名空间前缀与 1.x 旧记录迁移）
@MainActor
internal final class QSPurchaseStorage {
    // MARK: - Key

    private enum Key {
        static let cachedVipHint = "com.qspurchase.v2.cachedVipHint"
        static let deliveredTransactionFingerprints = "com.qspurchase.v2.deliveredTransactionFingerprints"
        static let pendingRenewalEvents = "com.qspurchase.v2.pendingRenewalEvents"
        static let lastWillAutoRenewByTransactionID = "com.qspurchase.v2.lastWillAutoRenewByTransactionID"
        static let migratedLegacyAutoRenewCancelIDs = "com.qspurchase.v2.migratedLegacyAutoRenewCancelIDs"
        static let migratedLegacyFreeTrialCancelIDs = "com.qspurchase.v2.migratedLegacyFreeTrialCancelIDs"
        static let legacyMigrationVersion = "com.qspurchase.v2.legacyMigrationVersion"
    }

    private enum LegacyKey {
        static let cancelAutoRenewTransactionIds = "kCancelAutoRenewTransactionIds"
        static let cancelFreeTrialTransactionIds = "kCancelFreeTrialTransactionIds"
    }

    private static let currentMigrationVersion = 1
    private static let maxDeliveredFingerprints = 500
    private static let maxTrackedRenewalStates = 500

    // MARK: - Func

    /// 幂等迁移 1.x 取消续订与取消试用记录；旧 `kExpirationTimestampKey` 绝不参与授权
    internal func migrateLegacyRecordsIfNeeded() {
        guard userDefaults.integer(forKey: Key.legacyMigrationVersion) < Self.currentMigrationVersion else {
            return
        }

        let legacyAutoRenewIDs = parseLegacyTransactionIDs(
            from: userDefaults.string(forKey: LegacyKey.cancelAutoRenewTransactionIds)
        )
        let legacyFreeTrialIDs = parseLegacyTransactionIDs(
            from: userDefaults.string(forKey: LegacyKey.cancelFreeTrialTransactionIds)
        )

        var mergedAutoRenew = migratedLegacyAutoRenewCancelIDs
        mergedAutoRenew.formUnion(legacyAutoRenewIDs)
        migratedLegacyAutoRenewCancelIDs = mergedAutoRenew

        var mergedFreeTrial = migratedLegacyFreeTrialCancelIDs
        mergedFreeTrial.formUnion(legacyFreeTrialIDs)
        migratedLegacyFreeTrialCancelIDs = mergedFreeTrial

        userDefaults.set(Self.currentMigrationVersion, forKey: Key.legacyMigrationVersion)
    }

    internal func hasDeliveredTransaction(fingerprint: String) -> Bool {
        deliveredFingerprints.contains(fingerprint)
    }

    internal func recordDeliveredTransaction(fingerprint: String) {
        var list = deliveredFingerprints
        guard !list.contains(fingerprint) else { return }
        list.append(fingerprint)
        if list.count > Self.maxDeliveredFingerprints {
            list.removeFirst(list.count - Self.maxDeliveredFingerprints)
        }
        deliveredFingerprints = list
    }

    internal func lastKnownWillAutoRenew(for transactionID: UInt64) -> Bool? {
        lastWillAutoRenewMap[String(transactionID)]
    }

    internal func setLastKnownWillAutoRenew(_ willAutoRenew: Bool, for transactionID: UInt64) {
        var map = lastWillAutoRenewMap
        map[String(transactionID)] = willAutoRenew
        if map.count > Self.maxTrackedRenewalStates {
            let overflow = map.count - Self.maxTrackedRenewalStates
            let keysToRemove = map.keys.sorted().prefix(overflow)
            for key in keysToRemove {
                map.removeValue(forKey: key)
            }
        }
        lastWillAutoRenewMap = map
    }

    internal func isLegacyMigratedAutoRenewCancel(transactionID: UInt64) -> Bool {
        migratedLegacyAutoRenewCancelIDs.contains(String(transactionID))
    }

    internal func isLegacyMigratedFreeTrialCancel(transactionID: UInt64) -> Bool {
        migratedLegacyFreeTrialCancelIDs.contains(String(transactionID))
    }

    internal func loadPendingRenewalEvents() -> [QSRenewalEvent] {
        guard let data = userDefaults.data(forKey: Key.pendingRenewalEvents) else {
            return []
        }
        return (try? JSONDecoder().decode([QSRenewalEvent].self, from: data)) ?? []
    }

    internal func appendPendingRenewalEvent(_ event: QSRenewalEvent) {
        var events = loadPendingRenewalEvents()
        guard !events.contains(where: { $0.eventID == event.eventID }) else { return }
        events.append(event)
        savePendingRenewalEvents(events)
    }

    internal func acknowledgePendingRenewalEvent(id: String) {
        var events = loadPendingRenewalEvents()
        let beforeCount = events.count
        events.removeAll { $0.eventID == id }
        if events.count != beforeCount {
            savePendingRenewalEvents(events)
        }
    }

    // MARK: - Private Func

    private func parseLegacyTransactionIDs(from raw: String?) -> Set<String> {
        guard let raw, !raw.isEmpty else { return [] }
        let items = raw
            .components(separatedBy: "、")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return Set(items)
    }

    private func savePendingRenewalEvents(_ events: [QSRenewalEvent]) {
        if events.isEmpty {
            userDefaults.removeObject(forKey: Key.pendingRenewalEvents)
            return
        }
        if let data = try? JSONEncoder().encode(events) {
            userDefaults.set(data, forKey: Key.pendingRenewalEvents)
        }
    }

    // MARK: - Property

    private let userDefaults: UserDefaults

    internal var cachedVipHint: Bool {
        get {
            userDefaults.bool(forKey: Key.cachedVipHint)
        }
        set {
            userDefaults.set(newValue, forKey: Key.cachedVipHint)
        }
    }

    private var deliveredFingerprints: [String] {
        get {
            userDefaults.stringArray(forKey: Key.deliveredTransactionFingerprints) ?? []
        }
        set {
            userDefaults.set(newValue, forKey: Key.deliveredTransactionFingerprints)
        }
    }

    private var lastWillAutoRenewMap: [String: Bool] {
        get {
            (userDefaults.dictionary(forKey: Key.lastWillAutoRenewByTransactionID) as? [String: Bool]) ?? [:]
        }
        set {
            userDefaults.set(newValue, forKey: Key.lastWillAutoRenewByTransactionID)
        }
    }

    private var migratedLegacyAutoRenewCancelIDs: Set<String> {
        get {
            Set(userDefaults.stringArray(forKey: Key.migratedLegacyAutoRenewCancelIDs) ?? [])
        }
        set {
            userDefaults.set(Array(newValue), forKey: Key.migratedLegacyAutoRenewCancelIDs)
        }
    }

    private var migratedLegacyFreeTrialCancelIDs: Set<String> {
        get {
            Set(userDefaults.stringArray(forKey: Key.migratedLegacyFreeTrialCancelIDs) ?? [])
        }
        set {
            userDefaults.set(Array(newValue), forKey: Key.migratedLegacyFreeTrialCancelIDs)
        }
    }

    // MARK: - Lifecycle

    internal init(userDefaults: UserDefaults = .standard) {
        self.userDefaults = userDefaults
    }
}
