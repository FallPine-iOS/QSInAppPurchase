//
//  QSPurchaseConfiguration.swift
//  QSInAppPurchase
//

import Foundation

/// 非自动续订商品复购时的有效期计算策略
public enum QSNonRenewableExpirationPolicy: String, Equatable, Sendable {
    /// 累加时长：基于 `Transaction.all` 去重并排除撤销交易，按购买时间顺延有效期（例如 30 天卡第 20 天复购，延至第 60 天）
    case stackDurations
    /// 不叠加：仅按该商品最新一笔未撤销交易的 `purchaseDate + duration` 计算（例如 30 天卡第 20 天复购，到第 50 天）
    case fromLatestPurchase
}

/// 内购配置项
public struct QSPurchaseConfiguration: Equatable, Sendable {
    // MARK: - Property

    /// 显式配置的会员商品 ID 白名单（必填）。
    /// 库只负责该名单内的自动续订、会员买断及配置了有效期的非自动续订商品。
    public var vipProductIDs: Set<String>

    /// 非自动续订商品的有效期映射（Key 为商品 ID，Value 为单次购买有效时长，单位：秒）。
    public var nonRenewableDurations: [String: TimeInterval]

    /// 非自动续订商品的复购有效期计算策略，默认 `.stackDurations`（累加）。
    public var nonRenewableExpirationPolicy: QSNonRenewableExpirationPolicy

    /// 冷启动完成首次校验前，是否允许通过 `cachedIsVipHint` 读取本地展示占位提示（绝不参与真实授权校验），默认 `true`。
    public var allowsCachedVipHint: Bool

    // MARK: - Lifecycle

    public init(
        vipProductIDs: Set<String>,
        nonRenewableDurations: [String: TimeInterval] = [:],
        nonRenewableExpirationPolicy: QSNonRenewableExpirationPolicy = .stackDurations,
        allowsCachedVipHint: Bool = true
    ) {
        self.vipProductIDs = vipProductIDs
        self.nonRenewableDurations = nonRenewableDurations
        self.nonRenewableExpirationPolicy = nonRenewableExpirationPolicy
        self.allowsCachedVipHint = allowsCachedVipHint
    }
}
