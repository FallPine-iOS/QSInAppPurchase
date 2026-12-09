//
//  QSPurchaseResult.swift
//  QSInAppPurchase
//

import Foundation

/// 单次购买结果
public enum QSPurchaseResult: Equatable, Sendable {
    /// 已本地验签、刷新权益并完成交付确认
    case success(QSPurchaseTransaction)
    /// 用户主动取消购买
    case userCancelled
    /// 等待批准（如家长批准 / SCA 强认证），后续通过交易监听完成交付
    case pending
}
