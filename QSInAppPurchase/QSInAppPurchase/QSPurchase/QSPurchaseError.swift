//
//  QSPurchaseError.swift
//  QSInAppPurchase
//

import Foundation
import StoreKit

/// 内购强类型错误
public enum QSPurchaseError: LocalizedError, Equatable, Sendable {
    /// 尚未调用 `start(configuration:)` 启动内购模块
    case notStarted
    /// 配置的 `vipProductIDs` 为空
    case emptyVipProductIDs
    /// 商品不在 `vipProductIDs` 名单内
    case unconfiguredProduct(productID: String)
    /// 不支持的商品类型（例如 2.0 暂不支持消耗品）
    case unsupportedProductType(productID: String, productType: Product.ProductType)
    /// 非自动续订商品未配置有效时长
    case missingNonRenewableDuration(productID: String)
    /// 未找到对应商品
    case productNotFound(productID: String)
    /// 同一商品已有正在进行的购买流程
    case purchaseInProgress(productID: String)
    /// 已有正在进行的恢复购买流程
    case restoreInProgress
    /// 单笔交易本地签名验证失败
    case unverifiedTransaction(productID: String, reason: String)
    /// 权益扫描/恢复中无有效会员权益，但存在无法通过本地签名验证的会员候选交易
    case unverifiedEntitlementCandidates(productIDs: [String], reason: String)
    /// StoreKit 底层错误
    case storeKitError(String)

    // MARK: - Property

    public var errorDescription: String? {
        switch self {
        case .notStarted:
            return "请先调用 QSPurchase.shared.start(configuration:) 完成初始化配置"
        case .emptyVipProductIDs:
            return "vipProductIDs 不能为空，请至少配置一个会员商品 ID"
        case let .unconfiguredProduct(productID):
            return "商品未在 vipProductIDs 中配置：\(productID)"
        case let .unsupportedProductType(productID, productType):
            return "不支持的商品类型：\(productID)（\(productType.rawValue)）"
        case let .missingNonRenewableDuration(productID):
            return "非自动续订商品未配置有效时长：\(productID)"
        case let .productNotFound(productID):
            return "未找到商品：\(productID)"
        case let .purchaseInProgress(productID):
            return "商品正在购买中：\(productID)"
        case .restoreInProgress:
            return "恢复购买正在进行中"
        case let .unverifiedTransaction(productID, reason):
            return "交易签名验证失败（\(productID)）：\(reason)"
        case let .unverifiedEntitlementCandidates(productIDs, reason):
            return "存在无法验证的会员权益候选（\(productIDs.joined(separator: ", "))）：\(reason)"
        case let .storeKitError(message):
            return message
        }
    }
}
