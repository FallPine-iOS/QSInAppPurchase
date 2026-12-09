//
//  QSRenewalState.swift
//  QSInAppPurchase
//

import Foundation

/// 自动续订商品当前的续订意愿状态
public struct QSRenewalState: Equatable, Sendable {
    // MARK: - Property

    /// 商品 ID
    public let productID: String
    /// 当前周期交易 ID
    public let transactionID: UInt64
    /// 原始交易 ID
    public let originalTransactionID: UInt64
    /// 下期是否自动续订
    public let willAutoRenew: Bool
    /// 本期到期时间（到期前权益仍有效）
    public let expirationDate: Date?
    /// 本期是否处于免费试用；无优惠或非试用为 `false`，无法确认时为 `nil`
    public let isFreeTrial: Bool?

    /// 交易 ID 字符串
    public var transactionIDString: String {
        String(transactionID)
    }

    // MARK: - Lifecycle

    public init(
        productID: String,
        transactionID: UInt64,
        originalTransactionID: UInt64,
        willAutoRenew: Bool,
        expirationDate: Date?,
        isFreeTrial: Bool?
    ) {
        self.productID = productID
        self.transactionID = transactionID
        self.originalTransactionID = originalTransactionID
        self.willAutoRenew = willAutoRenew
        self.expirationDate = expirationDate
        self.isFreeTrial = isFreeTrial
    }
}
