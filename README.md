# QSInAppPurchase

QSInAppPurchase 是一个基于 StoreKit 2 封装的会员应用内购买工具，支持自动续订、终身买断（非消耗品）和非自动续订商品，提供 Swift Concurrency 异步结果接口、只读三态 VIP 状态管理、多播观察与可靠续订变化事件上报，以及订阅价格展示扩展。

当前版本：`2.0.0`

## 环境要求

- iOS 17.0+
- watchOS 10.0+
- Swift 5
- StoreKit 2

## 安装

### 方式一：Swift Package Manager（推荐）

1. 在 Xcode 中打开 `File` → `Add Package Dependencies...`
2. 输入仓库地址：
   ```text
   https://github.com/fallpine/QSInAppPurchase.git
   ```
3. 选择版本规则（如 `Up to Next Major Version`，起始版本 `2.0.0`）并添加到目标 Target。

或在 `Package.swift` 中添加依赖：

```swift
dependencies: [
    .package(url: "https://github.com/fallpine/QSInAppPurchase.git", from: "2.0.0")
]
```

### 方式二：CocoaPods（Git 源引入）

> 由于 CocoaPods 官方 Trunk 仓库已于 2026 年 12 月 2 日转为只读，`2.0.0` 及后续版本不再发布至 Trunk，CocoaPods 项目请直接通过 Git 地址与 Tag 引入。

在 `Podfile` 中添加：

```ruby
pod 'QSInAppPurchase', :git => 'https://github.com/fallpine/QSInAppPurchase.git', :tag => '2.0.0'
```

然后执行：

```bash
pod install
```

## 快速开始

### 1. 配置并启动

2.0 要求显式配置 `vipProductIDs` 后再启动监听与首次权益扫描。若服务端后续动态下发新会员 SKU，可随时调用 `updateConfiguration(_:)`：

```swift
import StoreKit
import QSInAppPurchase

let config = QSPurchaseConfiguration(
    vipProductIDs: [
        "com.example.vip.monthly",
        "com.example.vip.yearly",
        "com.example.vip.lifetime",
        "com.example.vip.30days"
    ],
    nonRenewableDurations: [
        "com.example.vip.30days": 30 * 24 * 3600
    ],
    nonRenewableExpirationPolicy: .stackDurations // 默认累加；可切换 .fromLatestPurchase
)

QSPurchase.shared.start(configuration: config)
```

> 说明：2.0 暂不支持消耗品（`.consumable`）。调起支付前会自动拦截未启动、名单外、消耗品及未配置有效期的非自动续订商品；监听到非本库商品交易时不交付也不代为 `finish()`。

### 2. 读取与监听会员状态

`vipState` 为只读三态：`.unknown`（校验中）、`.active`（已确认有效）、`.inactive`（已确认无有效权益）。

```swift
let state = QSPurchase.shared.vipState
let isVip = QSPurchase.shared.isVip
let coldStartHint = QSPurchase.shared.cachedIsVipHint // 仅用于冷启动首帧展示占位
let entitlements = QSPurchase.shared.activeVipEntitlements
let hasHistory = QSPurchase.shared.hasHistoryTransactions
```

多播回调监听（持有返回的 `QSPurchaseObservation` 期间生效，释放或调用 `cancel()` 后自动解绑）：

```swift
let vipToken = QSPurchase.shared.observeVipState(deliverCurrent: true) { state in
    print("VIP 状态变化：\(state)")
}
```

SwiftUI 中可直接使用 `AsyncStream`：

```swift
.task {
    for await state in QSPurchase.shared.vipStateStream() {
        print("VIP 状态：\(state)")
    }
}
```

## 获取商品

`getProducts` 按 `productID` 增量合并缓存，不会覆盖先前拉取的其他商品，并按入参顺序返回：

```swift
do {
    let products = try await QSPurchase.shared.getProducts(
        productIds: [
            "com.example.vip.monthly",
            "com.example.vip.yearly"
        ],
        forceRefresh: false
    )
    print("商品列表：\(products)")
} catch {
    print("获取商品失败：\(error.localizedDescription)")
}

let monthlyProduct = QSPurchase.shared.getProduct(by: "com.example.vip.monthly")
```

## 购买商品

每次购买独立返回 `QSPurchaseResult` 或抛出强类型 `QSPurchaseError`，支持传入 `Product.PurchaseOption`（如 `appAccountToken`）：

```swift
do {
    let result = try await QSPurchase.shared.purchase(
        productID: "com.example.vip.monthly",
        options: [.appAccountToken(userUUID)]
    )

    switch result {
    case let .success(transaction):
        print("购买成功：\(transaction.productID)")
        print("交易 ID：\(transaction.transactionIDString)")
        print("原始交易 ID：\(transaction.originalTransactionIDString)")
        print("购买时间（毫秒）：\(transaction.purchaseTimestampMs)")
        print("标准价格：\(transaction.priceString) \(transaction.currencyCode ?? "")")
        print("是否免费试用：\(String(describing: transaction.isFreeTrial))")
        print("JWS 凭据：\(transaction.jwsRepresentation)")

    case .userCancelled:
        print("用户取消购买")

    case .pending:
        print("等待批准，后续通过交易监听完成")
    }
} catch let error as QSPurchaseError {
    print("购买失败：\(error.localizedDescription)")
}
```

监听延迟批准、自动续订、跨设备购买及退款/撤销更新：

```swift
let txToken = QSPurchase.shared.observeTransactionUpdates { transaction in
    print("收到交易更新：\(transaction.productID), revoked=\(transaction.isRevoked)")
}
```

## 恢复购买

仅在用户主动点击“恢复购买”时调用，明确区分“恢复成功 / 无有效权益 / 同步失败 / 存在无法验证的会员候选”：

```swift
do {
    let restoreResult = try await QSPurchase.shared.restorePurchases()
    switch restoreResult {
    case let .restored(entitlements):
        print("恢复成功，有效会员权益数：\(entitlements.count)")
    case .noActiveEntitlements:
        print("当前账号没有可恢复的有效会员权益")
    }
} catch let error as QSPurchaseError {
    print("恢复失败：\(error.localizedDescription)")
}
```

## 主动刷新权益

iOS 回到前台与临近到期时间时会自动复核；watchOS 宿主可在 `scenePhase == .active` 时主动调用：

```swift
do {
    let state = try await QSPurchase.shared.refreshEntitlements()
    print("最新状态：\(state)")
} catch {
    print("核验异常：\(error.localizedDescription)")
}
```

## 续订意愿观察与可靠取消事件

关闭自动续订或关闭免费试用不会提前收回当期 VIP 权益，直到期满或退款撤销才触发停权。

### 1. UI 状态观察（支持同周期关 → 开 → 再关）

```swift
let renewalStateToken = QSPurchase.shared.observeRenewalState(deliverCurrent: true) { states in
    for state in states {
        print("\(state.productID) willAutoRenew=\(state.willAutoRenew) isFreeTrial=\(String(describing: state.isFreeTrial))")
    }
}
```

### 2. 可靠事件上报（持久化 `eventID`，重启不丢）

```swift
let renewalEventToken = QSPurchase.shared.observeRenewalEvents { event in
    switch event.kind {
    case .autoRenewCancelled:
        print("取消自动续订：\(event.productID), eventID=\(event.eventID)")
    case .freeTrialCancelled:
        print("取消免费试用：\(event.productID), eventID=\(event.eventID)")
    case .autoRenewResumed:
        print("恢复自动续订：\(event.productID), eventID=\(event.eventID)")
    }

    // 业务上报成功后确认，事件将从持久化队列移除
    QSPurchase.shared.acknowledgeRenewalEvent(id: event.eventID)
}
```

## Product 扩展字段

```swift
product.isFreeTrial                // async Bool：当前用户是否符合免费试用资格
product.currencyPrice              // 本地化原价（StoreKit 2 displayPrice）
product.discountCurrencyPrice      // 首期优惠价
product.discountRate               // 首期折扣比例（支持 payAsYouGo 与 payUpFront）
product.weekAveragePrice           // 每周平均价格（月按 52/12 周、年按 52 周计算）
product.trialPeriodValue           // 试用周期数值
product.trialPeriodUnit            // 试用周期单位
product.subscriptionPeriodValue    // 订阅周期数值
product.subscriptionPeriodUnit     // 订阅周期单位
product.paymentMode                // 订阅首期优惠支付方式
```

## 从 1.x 升级到 2.0 迁移指南

| 变更项 | 1.x | 2.0.0 |
| --- | --- | --- |
| 最低 iOS 版本 | iOS 15.0 | iOS 17.0（watchOS 保持 10.0） |
| 初始化启动 | 访问 `QSPurchase.shared` 自动启动 | 显式调用 `QSPurchase.shared.start(configuration:)`（必填 `vipProductIDs`） |
| 购买接口 | `requestPurchase(product:onSuccess:onFailure:onCancel:)` | `try await purchase(product:options:) -> QSPurchaseResult` |
| 恢复接口 | `restorePurchase(onSuccess:onFailure:)` | `try await restorePurchases() -> QSRestoreResult` |
| 校验接口 | `checkTransactions(onSuccess:onFailure:)` | `try await refreshEntitlements() -> QSVipState` |
| VIP 状态监听 | `var isVip`（可写）+ 单播 `vipAction` | 只读 `vipState` / `isVip` + 多播 `observeVipState` / `vipStateStream()` |
| 取消续订/试用 | `cancelAutoRenewAction` / `cancelFreeTrialAction` + 失败回滚 | `observeRenewalState` + `observeRenewalEvents` + `acknowledgeRenewalEvent(id:)`（自动迁移 1.x 旧记录） |
| Product 扩展 | `SKProduct+Ex.swift`（含全局 `Decimal.doubleValue`） | `Product+Ex.swift`（移除全局 `Decimal` 扩展，`currencyPrice` 改为非可选 `String`） |

## License

QSInAppPurchase is available under the MIT license. See the LICENSE file for more info.
