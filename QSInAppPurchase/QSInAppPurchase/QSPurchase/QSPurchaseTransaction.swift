//
//  QSPurchaseTransaction.swift
//  QSInAppPurchase
//

import Foundation
import StoreKit

/// 标准化后的已验证交易模型
public struct QSPurchaseTransaction: Equatable, Sendable {
    // MARK: - Property

    /// 商品 ID
    public let productID: String
    /// 商品类型
    public let productType: Product.ProductType
    /// 交易 ID
    public let transactionID: UInt64
    /// 原始交易 ID
    public let originalTransactionID: UInt64
    /// 本次购买时间
    public let purchaseDate: Date
    /// 原始购买时间
    public let originalPurchaseDate: Date
    /// 有效到期时间（自动续订取 StoreKit 到期时间，非自动续订按策略计算，买断为 nil）
    public let expirationDate: Date?
    /// 退款或撤销时间
    public let revocationDate: Date?
    /// 是否已被更高等级订阅升级替代
    public let isUpgraded: Bool
    /// 原始价格数值
    public let price: Decimal?
    /// 非本地化的标准价格字符串（如 "9.99"），适合埋点与服务端解析
    public let priceString: String
    /// 币种代码（如 "USD" / "CNY"）
    public let currencyCode: String?
    /// 是否属于免费试用；无优惠或非试用为 `false`，字段缺失或无法识别时为 `nil`
    public let isFreeTrial: Bool?
    /// StoreKit 2 原始 JWS 签名凭据
    public let jwsRepresentation: String

    /// 交易 ID 字符串
    public var transactionIDString: String {
        String(transactionID)
    }

    /// 原始交易 ID 字符串
    public var originalTransactionIDString: String {
        String(originalTransactionID)
    }

    /// 购买时间毫秒级整数时间戳
    public var purchaseTimestampMs: Int64 {
        Int64((purchaseDate.timeIntervalSince1970 * 1000).rounded())
    }

    /// 原始购买时间毫秒级整数时间戳
    public var originalPurchaseTimestampMs: Int64 {
        Int64((originalPurchaseDate.timeIntervalSince1970 * 1000).rounded())
    }

    /// 交易是否已撤销或退款
    public var isRevoked: Bool {
        revocationDate != nil
    }

    /// 交易状态复合指纹，用于在同 `transactionID` 发生退款/升级变更时避免被错误去重
    internal var deliveryFingerprint: String {
        let revocationPart: String
        if let revocationDate {
            revocationPart = String(Int64((revocationDate.timeIntervalSince1970 * 1000).rounded()))
        } else {
            revocationPart = "none"
        }
        return "\(transactionID)|\(revocationPart)|\(isUpgraded ? "1" : "0")"
    }

    // MARK: - Lifecycle

    internal init(
        transaction: Transaction,
        jwsRepresentation: String,
        effectiveExpirationDate: Date?,
        isFreeTrial: Bool?
    ) {
        self.productID = transaction.productID
        self.productType = transaction.productType
        self.transactionID = transaction.id
        self.originalTransactionID = transaction.originalID
        self.purchaseDate = transaction.purchaseDate
        self.originalPurchaseDate = transaction.originalPurchaseDate
        self.expirationDate = effectiveExpirationDate
        self.revocationDate = transaction.revocationDate
        self.isUpgraded = transaction.isUpgraded
        self.price = transaction.price
        if let price = transaction.price {
            self.priceString = NSDecimalNumber(decimal: price).stringValue
        } else {
            self.priceString = ""
        }
        self.currencyCode = transaction.currency?.identifier
        self.isFreeTrial = isFreeTrial
        self.jwsRepresentation = jwsRepresentation
    }
}
