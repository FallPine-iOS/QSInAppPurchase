//
//  QSPurchaseObservation.swift
//  QSInAppPurchase
//

import Foundation

/// 观察者生命周期凭证，持有期间持续接收通知；释放或调用 `cancel()` 后自动停止监听
@MainActor
public final class QSPurchaseObservation {
    // MARK: - Func

    /// 主动取消监听
    public func cancel() {
        onCancel?()
        onCancel = nil
    }

    // MARK: - Property

    private var onCancel: (() -> Void)?

    // MARK: - Lifecycle

    internal init(onCancel: @escaping () -> Void) {
        self.onCancel = onCancel
    }
}
