//
//  QSRenewalEvent.swift
//  QSInAppPurchase
//

import Foundation

/// 可靠上报的续订意愿变化类型
public enum QSRenewalEventKind: String, Codable, Equatable, Sendable {
    /// 关闭自动续订
    case autoRenewCancelled
    /// 关闭免费试用自动续订
    case freeTrialCancelled
    /// 同周期重新开启自动续订
    case autoRenewResumed
}

/// 可持久化与确认的续订意愿变化事件
public struct QSRenewalEvent: Codable, Equatable, Sendable {
    // MARK: - Property

    /// 事件唯一标识，用于可靠上报幂等去重与 `acknowledgeRenewalEvent(id:)` 确认
    public let eventID: String
    /// 事件类型
    public let kind: QSRenewalEventKind
    /// 商品 ID
    public let productID: String
    /// 关联的交易 ID
    public let transactionID: UInt64
    /// 本期到期时间
    public let expirationDate: Date?
    /// 是否属于免费试用；无优惠或非试用为 `false`，无法确认时为 `nil`
    public let isFreeTrial: Bool?
    /// 本机观察到该变化的时间
    public let observedAt: Date

    /// 交易 ID 字符串
    public var transactionIDString: String {
        String(transactionID)
    }

    // MARK: - Lifecycle

    public init(
        eventID: String = UUID().uuidString,
        kind: QSRenewalEventKind,
        productID: String,
        transactionID: UInt64,
        expirationDate: Date?,
        isFreeTrial: Bool?,
        observedAt: Date = Date()
    ) {
        self.eventID = eventID
        self.kind = kind
        self.productID = productID
        self.transactionID = transactionID
        self.expirationDate = expirationDate
        self.isFreeTrial = isFreeTrial
        self.observedAt = observedAt
    }
}
