//
//  Product+Ex.swift
//  QSInAppPurchase
//

import Foundation
import StoreKit

public extension Product {
    // MARK: - Property

    /// 当前用户是否符合该商品的免费试用资格
    var isFreeTrial: Bool {
        get async {
            guard paymentMode == .freeTrial else {
                return false
            }
            return await subscription?.isEligibleForIntroOffer ?? false
        }
    }

    /// 首期优惠支付方式
    var paymentMode: Product.SubscriptionOffer.PaymentMode? {
        subscription?.introductoryOffer?.paymentMode
    }

    /// 试用周期数值（7 的倍数天会归一为周）
    var trialPeriodValue: Int? {
        guard let period = subscription?.introductoryOffer?.period else { return nil }
        return normalizedPeriod(period).value
    }

    /// 试用周期单位（7 的倍数天会归一为周）
    var trialPeriodUnit: Product.SubscriptionPeriod.Unit? {
        guard let period = subscription?.introductoryOffer?.period else { return nil }
        return normalizedPeriod(period).unit
    }

    /// 订阅周期数值（7 的倍数天会归一为周）
    var subscriptionPeriodValue: Int? {
        guard let period = subscription?.subscriptionPeriod else { return nil }
        return normalizedPeriod(period).value
    }

    /// 订阅周期单位（7 的倍数天会归一为周）
    var subscriptionPeriodUnit: Product.SubscriptionPeriod.Unit? {
        guard let period = subscription?.subscriptionPeriod else { return nil }
        return normalizedPeriod(period).unit
    }

    /// 本地化原价展示字符串（直接使用 StoreKit 2 原生 `displayPrice`）
    var currencyPrice: String {
        displayPrice
    }

    /// 本地化首期优惠价展示字符串
    var discountCurrencyPrice: String? {
        subscription?.introductoryOffer?.displayPrice
    }

    /// 首期优惠折扣百分比（如 40 表示立省 40%），支持 `.payAsYouGo` 与 `.payUpFront`
    var discountRate: Int? {
        guard let subscription,
              let offer = subscription.introductoryOffer,
              offer.paymentMode == .payAsYouGo || offer.paymentMode == .payUpFront,
              price > 0 else {
            return nil
        }

        let subscriptionPeriod = subscription.subscriptionPeriod
        guard let ratio = periodRatio(of: offer.period, relativeTo: subscriptionPeriod),
              ratio > 0 else {
            return nil
        }

        let equivalentOriginalPrice = price * ratio
        guard equivalentOriginalPrice > 0 else {
            return nil
        }

        let savedAmount = equivalentOriginalPrice - offer.price
        guard savedAmount > 0 else {
            return nil
        }

        let percentageDecimal = (savedAmount / equivalentOriginalPrice) * 100
        let percentage = NSDecimalNumber(decimal: percentageDecimal).doubleValue
        guard percentage.isFinite, percentage > 0 else {
            return nil
        }

        return min(100, Int(floor(percentage)))
    }

    /// 订阅每周平均价格（仅订阅商品有效，非订阅返回 `nil`）。
    /// 换算口径：年 = `年数 × 52` 周，月 = `月数 × 52 / 12` 周，周 = `周数`，日 = `天数 / 7`。
    var weekAveragePrice: String? {
        guard let period = subscription?.subscriptionPeriod,
              let weeks = periodInWeeks(period),
              weeks > 0 else {
            return nil
        }

        let weeklyPrice = price / weeks
        return weeklyPrice.formatted(priceFormatStyle)
    }

    // MARK: - Private Func

    private func normalizedPeriod(_ period: Product.SubscriptionPeriod) -> (value: Int, unit: Product.SubscriptionPeriod.Unit) {
        if period.unit == .day, period.value > 0, period.value % 7 == 0 {
            return (period.value / 7, .week)
        }
        return (period.value, period.unit)
    }

    private func periodInWeeks(_ period: Product.SubscriptionPeriod) -> Decimal? {
        guard period.value > 0 else { return nil }
        let count = Decimal(period.value)
        switch period.unit {
        case .year:
            return count * 52
        case .month:
            return (count * 52) / 12
        case .week:
            return count
        case .day:
            return count / 7
        @unknown default:
            return nil
        }
    }

    private func periodRatio(
        of target: Product.SubscriptionPeriod,
        relativeTo base: Product.SubscriptionPeriod
    ) -> Decimal? {
        guard target.value > 0, base.value > 0 else { return nil }
        if target.unit == base.unit {
            return Decimal(target.value) / Decimal(base.value)
        }
        guard let targetWeeks = periodInWeeks(target),
              let baseWeeks = periodInWeeks(base),
              baseWeeks > 0 else {
            return nil
        }
        return targetWeeks / baseWeeks
    }
}
