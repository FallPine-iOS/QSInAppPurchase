//
//  QSRestoreResult.swift
//  QSInAppPurchase
//

import Foundation

/// 恢复购买结果
public enum QSRestoreResult: Equatable, Sendable {
    /// 同步并核验成功，存在有效可恢复会员权益
    case restored(entitlements: [QSPurchaseTransaction])
    /// 同步并核验成功，确认当前账号无有效会员权益
    case noActiveEntitlements
}
