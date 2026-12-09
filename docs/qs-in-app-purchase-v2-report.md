# QSInAppPurchase 审查复核与 2.0.0 优化设计报告

> 审查日期：2026-12-09 · 定稿状态：全部设计决策已确认（当前 Pod 版本 `1.3.1`，2.0.0 最低平台提升至 `iOS 17.0` / `watchOS 10.0`，`Swift 5`）。本文档为最终实施与验收基线，尚未改动业务源码。

---

## 一、范围与已确认决策

本报告以 [1.3.1 风险清单](./purchase-restore-vip-review.md) 为依据。2.0 优先保证两件事：每笔已付款的本库会员交易得到正确交付，每次权益刷新能够准确说明用户当前是否拥有 VIP。宿主只需要本地会员权限时，交付即本地启用或更新对应权益。以下为已全部确认的 2.0.0 设计口径：

| 决策项 | 2.0.0 最终方案 |
| --- | --- |
| 最低系统 | **iOS 17.0+ / watchOS 10.0+**。iOS 从 15 提到 17 是独立的破坏性变更，并非修复交易逻辑所必需；仍支持 iOS 15/16 的宿主需保留兼容版本或单独回移修复。 |
| 版本策略 | 升级至 **2.0.0**，允许公开 API 破坏性重构（结果模型、强类型错误、只读状态、多播监听）。 |
| 商品归属与启动时序 | **强制显式配置 `vipProductIDs`**，合并为 `start(configuration:)` 一步启动，并支持后续调用 `updateConfiguration(_:)` 动态更新配置（如远端下发新 SKU）并触发重扫。库只交付名单内的自动续订、会员买断及配置了有效期的非自动续订；购买前拦截未启动、名单外商品、消耗品和不支持的类型；监听到其他模块交易时交还其所有者处理。 |
| 验签与交付 | 纯客户端 StoreKit 2 验签，**无需服务端验单**。库只为自己负责的商品确认交付；交易交付按交易 ID 与状态指纹协调，会员状态根据全部当前权益计算。 |
| 账单宽限期与离线兜底 | 在线读到 `subscriptionStatus` 时，认可 `.subscribed` 与 `.inGracePeriod`（均为 VIP），不认可纯 `.inBillingRetryPeriod` / `.expired` / `.revoked`。**离线或读取 `subscriptionStatus` 失败时，信任 `Transaction.currentEntitlements` 中未撤销、未升级的已验证交易**，待联网或回前台后复核。 |
| 非自动续订 | `nonRenewableDurations` 指定每个非自动续订商品的有效时长；通过 `nonRenewableExpirationPolicy` 配置复购规则，**默认 `.stackDurations`（累加，基于 `Transaction.all` 去重并排除撤销交易顺延时长）**，支持切换为 `.fromLatestPurchase`（不叠加）。 |
| 历史订单标识 | `hasHistoryTransactions` **延续 1.x 口径**：统计当前账号在 App 内任意商品的已验证历史交易，遍历 `Transaction.all` 命中首条即 `return`。 |
| API 风格 | **Swift Concurrency**（`async throws` / 结果枚举 + 多播观察者 / `AsyncStream`）。 |
| 续订取消与试用取消 | 关闭自动续订不提前剥夺当期 VIP 权益（符合 App Store 审核规范）。**同时提供** `observeRenewalState`（状态快照与变化，支持同周期“关 → 开 → 再关”）和**可选持久化可靠事件流** `observeRenewalEvents`（区分取消续订 / 取消免费试用，带唯一 `eventID` 确认与 1.x 旧记录迁移）。 |
| 周均价换算口径 | `weekAveragePrice` 中月周期按 **1 个月 = `52 / 12` 周 × 月数** 计算（与年卡 `年数 × 52` 严格对齐），周卡按 `周数`，日卡按 `天数 / 7`。 |

---

## 二、对 `purchase-restore-vip-review.md` 10 项内容的复核与修正

| # | 原报告项 | 源码位置 | 复核结论与 2.0 修正 |
| --- | --- | --- | --- |
| 1 | 本地 VIP 缓存跳过新交易 | [QSPurchase.swift](../QSInAppPurchase/QSInAppPurchase/QSPurchase/QSPurchase.swift#L248-L254) | 移除时间戳授权。`cachedIsVipHint` 只用于冷启动首帧占位；成功交付过某笔交易也不能跳过后续权益扫描。 |
| 2 | 交易在业务交付前被结束 | [QSPurchase.swift](../QSInAppPurchase/QSInAppPurchase/QSPurchase/QSPurchase.swift#L256-L257) · [L312-L315](../QSInAppPurchase/QSInAppPurchase/QSPurchase/QSPurchase.swift#L312-L315) | 统一协调主动购买、更新和未完成交易。验证归属、幂等应用本地权益、记录状态指纹后才 `finish()`；普通权益扫描只读。未验证及非本库商品不发货、不结束。 |
| 3 | 多次操作共享回调、`.pending` 无结果 | [QSPurchase.swift](../QSInAppPurchase/QSInAppPurchase/QSPurchase/QSPurchase.swift#L65-L90) · [L345-L359](../QSInAppPurchase/QSInAppPurchase/QSPurchase/QSPurchase.swift#L345-L359) | 单次购买直接返回 `.success`、`.userCancelled`、`.pending` 或抛出强类型错误；同商品防连点。延迟批准由交易监听接续。 |
| 4 | 恢复购买靠 3 秒延时和全局 `isVip` | [QSPurchase.swift](../QSInAppPurchase/QSInAppPurchase/QSPurchase/QSPurchase.swift#L94-L123) | 用户主动恢复时，先 `AppStore.sync()`，再等待同步之后的有效权益扫描快照；区分恢复成功、确认无权益、同步失败和会员候选无法验证。 |
| 5 | 单笔交易覆盖全局 VIP | [QSPurchase.swift](../QSInAppPurchase/QSInAppPurchase/QSPurchase/QSPurchase.swift#L126-L142) · [L260-L309](../QSInAppPurchase/QSInAppPurchase/QSPurchase/QSPurchase.swift#L260-L309) | 只汇总已验证、配置内、未撤销且未被升级替代的会员权益。在线认可 `.subscribed` 与 `.inGracePeriod`，不认可纯 `.inBillingRetryPeriod`；离线信任 `currentEntitlements` 并在回前台后复核。 |
| 6 | 启动扫描延迟结果覆盖新权益 | [QSPurchase.swift](../QSInAppPurchase/QSInAppPurchase/QSPurchase/QSPurchase.swift#L152-L173) | `start(configuration:)` 幂等注册监听并必做首次权益扫描；未启动前不误发 `.inactive`。未完成交易和历史记录独立处理；失效扫描结果在发布前丢弃。 |
| 7 | 关闭试用续订先通知 `false` 再 `true` | [QSPurchase.swift](../QSInAppPurchase/QSInAppPurchase/QSPurchase/QSPurchase.swift#L197-L246) | 先判是否有优惠（无优惠直接 `false`）；有优惠时，iOS 17.2+/watchOS 10.2+ 读 `transaction.offer?.paymentMode`，17.0–17.1 读 `transaction.offerPaymentModeStringRepresentation`（全大写 `"FREE_TRIAL"` 等），缺失或未知保留 `nil`。关闭续订不影响当期 VIP。 |
| 8 | 跨到期时间运行时继续显示有效 | [QSPurchase.swift](../QSInAppPurchase/QSInAppPurchase/QSPurchase/QSPurchase.swift#L389-L398) | iOS 通过 `#if canImport(UIKit) && !os(watchOS)` 监听前台通知触发扫描；watchOS 由宿主在 `scenePhase == .active` 时主动调用刷新。定时器按最近有效期或宽限期结束日触发复核。 |
| 9 | 未校验与非会员共用 `false` | [QSPurchase.swift](../QSInAppPurchase/QSInAppPurchase/QSPurchase/QSPurchase.swift#L389-L398) · [L419](../QSInAppPurchase/QSInAppPurchase/QSPurchase/QSPurchase.swift#L419) | 公开只读三态 `.unknown` / `.active` / `.inactive`。首次确定结果后通知；其后仅在状态变化时通知。无法核验时单独返回错误，不覆盖已有状态。 |
| 10 | 取消事件误去重或漏投递 | [QSPurchase.swift](../QSInAppPurchase/QSInAppPurchase/QSPurchase/QSPurchase.swift#L208-L241) | 同时提供 `observeRenewalState` 与持久化可靠事件流 `observeRenewalEvents`；后者按唯一 `eventID` 落盘与确认，并迁移 1.x 旧取消记录。同步清理 [L227-L228](../QSInAppPurchase/QSInAppPurchase/QSPurchase/QSPurchase.swift#L227-L228) 重复嵌套判断。 |

---

## 三、原报告未覆盖的遗漏问题清单

以下问题在 [purchase-restore-vip-review.md](./purchase-restore-vip-review.md) 中**未提及**，在 2.0.0 中一并修复：

### 价格计算与商品加载

1. **条件性崩溃 · `discountRate` 除零导致运行时崩溃** — [SKProduct+Ex.swift](../QSInAppPurchase/QSInAppPurchase/QSPurchase/SKProduct+Ex.swift#L106-L119)
   - 当 `price == 0` 时，`(originalPrice - discountPrice) / originalPrice` 得到 `NaN`/`inf`，执行 `Int(floor(...))` 直接触发 Swift Fatal Error 崩溃（来自代码路径分析，尚无线上零原价样本）。需校验原价大于零、结果有限且处于有效区间，否则返回 `nil`。
   - 仅支持 `.payAsYouGo`，未处理 `.payUpFront` 预付优惠；2.0.0 统一按优惠周期折算等价原价再算折扣率，并屏蔽折扣价不低于原价的异常情况。

2. **P1（付费页展示时，否则 P2）· `weekAveragePrice` 多周期订阅价格计算错误** — [SKProduct+Ex.swift](../QSInAppPurchase/QSInAppPurchase/QSPurchase/SKProduct+Ex.swift#L122-L138)
   - `.year` 分支写死 `/ 52.0`、`.month` 分支写死 `/ 4.0`，**完全忽略 `subscriptionPeriod.value`**：季卡（3 个月）周均价算贵 3 倍，半年卡算贵 6 倍，2 年卡算贵 2 倍。
   - `.week` 分支当 `value > 1`（如双周卡）时直接返回总价，未除以 `value`。
   - 2.0.0 统一按 `year = value * 52`、`month = value * 52 / 12`、`week = value`、`day = value / 7` 计算，并用 `priceFormatStyle` 保留本地化货币格式。

3. **P1 · `getProducts` 缓存整表覆盖导致商品丢失** — [QSPurchase.swift](../QSInAppPurchase/QSInAppPurchase/QSPurchase/QSPurchase.swift#L22-L52)
   - [L47](../QSInAppPurchase/QSInAppPurchase/QSPurchase/QSPurchase.swift#L47) 直接 `products = sorted` 覆盖全量缓存，分批查询商品会导致先前缓存商品丢失、`getProduct(by:)` 返回 `nil`。改为 `[String: Product]` 增量合并缓存，并支持 `forceRefresh`。

### P1 · 性能、数据格式与并发缺陷

4. **`checkHistoryTransactions` 的 `switch break` 未跳出循环** — [QSPurchase.swift](../QSInAppPurchase/QSInAppPurchase/QSPurchase/QSPurchase.swift#L179-L188)
   - Swift 中 `switch` 内的 `break` 仅跳出 `switch`，不会终止外层 `for await result in Transaction.all`，命中第一条已验证订单后仍会遍历完整历史交易列表。改为命中即 `return`。

5. **回调价格与时间戳格式隐患** — [QSPurchase.swift](../QSInAppPurchase/QSInAppPurchase/QSPurchase/QSPurchase.swift#L272-L274) · [L302-L304](../QSInAppPurchase/QSInAppPurchase/QSPurchase/QSPurchase.swift#L302-L304)
   - `String(date.timeIntervalSince1970 * 1000)` 为 `Double` 转字符串，带小数点（如 `"1765261113123.456"`），2.0.0 改为 `Int64` 毫秒整数时间戳。
   - `transaction.price?.formatted()` 受本地化影响（欧洲地区返回 `"9,99"`），且缺少币种代码；2.0.0 统一提供非本地化标准 `Decimal` 数字字符串 + `currencyCode` + `jwsRepresentation`。

6. **单播闭包覆盖与冷启动漏接首波事件** — [QSPurchase.swift](../QSInAppPurchase/QSInAppPurchase/QSPurchase/QSPurchase.swift#L424-L440)
   - 原单播闭包属性互相覆盖，且 `private init()` 立刻启动监听。2.0.0 改为 `start(configuration:)` 后启动，全部通知支持多播观察（状态支持 `deliverCurrent: true`，可靠事件支持持久队列与补发）。

7. **交叉清理回调与缺少并发防重入** — [QSPurchase.swift](../QSInAppPurchase/QSInAppPurchase/QSPurchase/QSPurchase.swift#L86-L89) · [L118-L121](../QSInAppPurchase/QSInAppPurchase/QSPurchase/QSPurchase.swift#L118-L121)
   - 原代码购买失败清空恢复回调、恢复失败清空购买回调，且缺少同商品购买防连点与恢复并发保护。

8. **缺少 StoreKit 2 关键扩展参数与强类型错误**
   - `purchase()` 暴露 `options: Set<Product.PurchaseOption>`（支持 `appAccountToken`、`promotionalOffer` 等）；所有错误使用强类型 `QSPurchaseError`。

### P2 · 代码卫生、性能与工程配置

9. **高频构造 `NumberFormatter` & 污染宿主 `Decimal` 命名空间** — [SKProduct+Ex.swift](../QSInAppPurchase/QSInAppPurchase/QSPurchase/SKProduct+Ex.swift#L13-L21) · [L141-L145](../QSInAppPurchase/QSInAppPurchase/QSPurchase/SKProduct+Ex.swift#L141-L145)
   - 改为直接使用 StoreKit 2 原生 `displayPrice` 和 `price.formatted(priceFormatStyle)`；移除 `public extension Decimal { var doubleValue: Double }`；文件重命名为 `Product+Ex.swift`。

10. **存储键冲突、代码拼写与工程文档不一致**
    - `UserDefaults` Key 统一加 `com.qspurchase.v2.` 命名空间前缀。
    - 修正 `purchaseSuccesHandler` 拼写与重复嵌套 `if`。
    - 清理 [QSInAppPurchase.podspec](../QSInAppPurchase.podspec#L40-L41) 重复 `spec.license`；同步升级 `README.md` 与迁移指南；补齐 `StoreKitTest` 测试覆盖。

---

## 四、QSInAppPurchase 2.0.0 架构与 API 设计方案

### 1. 模块与文件规划（一类一文件）

全部位于 `QSInAppPurchase/QSInAppPurchase/QSPurchase/` 下（直接匹配 Podspec 的 `*.{swift}`）：

| 文件 | 职责 |
| --- | --- |
| `QSPurchase.swift` | `@MainActor public final class QSPurchase`，核心调度、监听、单飞合并刷新、购买、恢复与多播分发 |
| `QSPurchaseConfiguration.swift` | 显式会员商品名单 `vipProductIDs`、非自动续订时长 `nonRenewableDurations`、复购策略 `QSNonRenewableExpirationPolicy`（默认 `.stackDurations`）、冷启动提示开关 |
| `QSVipState.swift` | `unknown` / `active` / `inactive` 及派生属性 `isVip`、`isVerified` |
| `QSPurchaseError.swift` | 强类型 `LocalizedError` 枚举（含 `notStarted`、`unconfiguredProduct`、`unsupportedProductType`、`missingNonRenewableDuration`、`productNotFound`、`purchaseInProgress`、`restoreInProgress`、`unverifiedTransaction`、`unverifiedEntitlementCandidates`、`storeKitError`） |
| `QSPurchaseTransaction.swift` | 标准化交易模型（含非本地化价格、币种、`Int64` 毫秒时间、`isFreeTrial: Bool?`、`jwsRepresentation`） |
| `QSPurchaseResult.swift` | 单次购买结果枚举（`success` / `userCancelled` / `pending`） |
| `QSRestoreResult.swift` | 恢复购买结果枚举（`restored` / `noActiveEntitlements`） |
| `QSRenewalState.swift` | 订阅当前续订状态模型（`productID`、`transactionID`、`originalTransactionID`、`willAutoRenew`、`expirationDate`、`isFreeTrial: Bool?`） |
| `QSRenewalEvent.swift` | 可靠上报事件模型（唯一 `eventID`、`kind`（`.autoRenewCancelled` / `.freeTrialCancelled` / `.autoRenewResumed`）、`productID`、`transactionID`、`expirationDate`、`isFreeTrial: Bool?`、`observedAt`） |
| `QSPurchaseObservation.swift` | 观察者生命周期凭证（调用 `cancel()` 或释放后自动解绑，不触碰 `@MainActor deinit` 问题） |
| `QSPurchaseStorage.swift` | 交易状态指纹记录、冷启动占位提示、1.x 旧键迁移及持久化可靠事件队列（带 `com.qspurchase.v2.` 前缀） |
| `Product+Ex.swift` | 替代 `SKProduct+Ex.swift`，修复除零、`52/12` 月转周均价、`.payUpFront` 折扣率与格式化性能 |

### 2. 交易交付与权益刷新

**购买、更新和补单**共用交易处理入口。对于本库会员商品，成功交付指已应用该商品权益，或已记录并应用其后续到期、升级、撤销结果。仅派发回调或看到全局 `isVip == true` 都不足以证明交付完成。[Apple 对 finish() 的说明](https://developer.apple.com/documentation/storekit/transaction/finish%28%29)

```mermaid
flowchart TD
    P["主动购买"] --> Gate{"已 start 且在 vipProductIDs 内、类型受支持？"}
    Gate -->|否| Reject["支付前抛出强类型错误"]
    Gate -->|是| Buy["调用 StoreKit 购买"]
    Buy -->|取消或待批准| Return["返回本次结果"]
    Buy -->|抛错| Err["抛出本次错误"]
    Buy -->|交易结果| Verify{"本地验签"}
    Stream["交易更新或未完成交易"] --> Verify
    Verify -->|失败| Fail["记录验证失败；主动购买抛出错误"]
    Verify -->|通过| Owner{"属于本库 vipProductIDs？"}
    Owner -->|否| Ignore["由商品所有者处理，不代为 finish"]
    Owner -->|是| Handle["按交易 ID 协调在途任务，提取状态指纹"]
    Handle --> Apply["触发合并刷新，幂等应用本次交易结果"]
    Apply --> Record["记录复合指纹 (transactionID, revocationDate, isUpgraded)"]
    Record --> Finish["需要结束的交易由唯一处理者 finish"]
    Finish --> Done["返回主动购买结果，按变化通知观察者"]
```

**启动、恢复、配置更新和生命周期刷新**共用单飞合并刷新器（内部产出包含 `activeVipEntitlements` 与 `unverifiedVipCandidates` 的完整扫描快照）。普通扫描没有结束交易的职责。

```mermaid
flowchart TD
    Start["start(configuration:)"] --> Listen["立即监听 updates；处理 unfinished"]
    Start --> History["独立查询 Transaction.all (任意已验证订单命中即 return)"]
    Start --> Refresh["请求最新权益扫描快照"]
    Trigger["交易变化、updateConfiguration、前台活跃、到期复核"] --> Refresh
    Restore["用户主动恢复"] --> Sync{"AppStore.sync 成功？"}
    Sync -->|否| SyncErr["抛出同步错误"]
    Sync -->|是| Refresh
    Refresh --> Scan["扫描 currentEntitlements (+ 累加模式下的 Transaction.all)"]
    Scan --> Fresh{"本轮仍是最新？"}
    Fresh -->|否| Scan
    Fresh -->|是| Decide{"扫描快照结论"}
    Decide -->|存在有效会员权益| Active["发布 active；恢复返回 restored"]
    Decide -->|确认无有效权益且无未验证会员候选| Inactive["发布 inactive；恢复返回 noActiveEntitlements"]
    Decide -->|无有效权益但有未验证会员候选| Unknown["保持现有状态；主动刷新/恢复抛验证错误，后台刷新走诊断回调"]
```

### 3. 公开 API 草案

```swift
// 1. 配置并一步启动（必填 vipProductIDs）
let config = QSPurchaseConfiguration(
    vipProductIDs: ["com.example.vip.monthly", "com.example.vip.lifetime", "com.example.vip.30days"],
    nonRenewableDurations: ["com.example.vip.30days": 30 * 24 * 3600],
    nonRenewableExpirationPolicy: .stackDurations // 默认累加；可切换 .fromLatestPurchase
)
QSPurchase.shared.start(configuration: config)

// 远端下发新 SKU 时可动态更新配置并触发重扫
QSPurchase.shared.updateConfiguration(updatedConfig)

// 2. 只读状态查询
let state: QSVipState = QSPurchase.shared.vipState          // .unknown / .active / .inactive
let isVip: Bool = QSPurchase.shared.isVip
let coldStartHint: Bool = QSPurchase.shared.cachedIsVipHint // 仅冷启动首帧展示占位用
let entitlements: [QSPurchaseTransaction] = QSPurchase.shared.activeVipEntitlements
let renewalStates: [QSRenewalState] = QSPurchase.shared.currentRenewalStates
let hasHistory: Bool = QSPurchase.shared.hasHistoryTransactions

// 3. 商品加载（字典增量合并缓存）
let products = try await QSPurchase.shared.getProducts(
    productIds: ["com.example.vip.monthly", "com.example.vip.lifetime"],
    forceRefresh: false
)
guard let product = QSPurchase.shared.getProduct(by: "com.example.vip.monthly") else { return }

// 4. 发起购买（独立结果 + 防重入 + 支持 PurchaseOption）
let result = try await QSPurchase.shared.purchase(
    product: product,
    options: [.appAccountToken(userUUID)]
)
switch result {
case .success(let transaction):
    print(transaction) // 已确认本库商品交付并 finish
case .userCancelled:
    break
case .pending:
    break // 停止加载；批准后由监听完成交付
}

// 5. 用户点击恢复（区分恢复成功、确认无权益、同步失败、未验证候选错误）
let restoreResult = try await QSPurchase.shared.restorePurchases()
switch restoreResult {
case .restored(let entitlements):
    break
case .noActiveEntitlements:
    break
}

// 6. 主动刷新权益（watchOS 可在 scenePhase == .active 时调用）
let latestState = try await QSPurchase.shared.refreshEntitlements()

// 7. 多播观察者 & AsyncStream
let vipToken = QSPurchase.shared.observeVipState(deliverCurrent: true) { state in
    // 首次校验完成必通知，后续仅变化时通知
}

// SwiftUI 可在 .task 中消费 vipStateStream()；页面退出自动取消
// for await state in QSPurchase.shared.vipStateStream() { ... }

let txToken = QSPurchase.shared.observeTransactionUpdates { transaction in
    // 接收 .pending 后续批准、自动续订、跨设备购买、退款/撤销更新
}

// 8A. 续订状态观察（适合 UI 展示；同周期关→开→再关均可观察，无需确认）
let renewalStateToken = QSPurchase.shared.observeRenewalState(deliverCurrent: true) { states in
    print(states)
}

// 8B. 可靠续订事件流（适合埋点/挽留上报；持久化 eventID，重启不丢，确认后移除）
let renewalEventToken = QSPurchase.shared.observeRenewalEvents { event in
    // event.kind 可区分 .autoRenewCancelled / .freeTrialCancelled / .autoRenewResumed
    // 上报成功后调用确认：
    QSPurchase.shared.acknowledgeRenewalEvent(id: event.eventID)
}

// 可选：监听后台扫描/监听过程中遇到的验证或状态诊断错误
let diagnosticToken = QSPurchase.shared.observeDiagnostics { error in
    print("诊断日志：\(error)")
}
```

### 4. 关键实现规则与边界定义

- **同笔交易并发协调与去重指纹**：购买返回、`Transaction.updates`、`Transaction.unfinished` 共用按 `transactionID` 登记的在途任务，避免同一笔交易并发重复交付。本地交付记录使用复合状态指纹 `(transactionID, revocationDate, isUpgraded)`：相同指纹不重复向 `observeTransactionUpdates` 补发，退款或升级导致指纹变化时仍重算权益并通知观察者。
- **单飞合并刷新器（完整快照）**：内部维护唯一在途扫描任务与脏标记 `needsAnotherRefresh`；每轮产出内部快照 `RefreshSnapshot(vipState, activeVipEntitlements, unverifiedVipCandidates, renewalStates, earliestExpirationDate)`。后台触发（启动/前台/定时器）若快照仅有未验证会员候选，则保持当前 `vipState` 不变并通过 `observeDiagnostics` 上报；主动调用 `refreshEntitlements()` / `restorePurchases()` 时则向调用者抛出 `QSPurchaseError.unverifiedEntitlementCandidates`。
- **自动续订、宽限期与离线回退**：
  - 在线获取到 `transaction.subscriptionStatus` 时：`.subscribed` 与 `.inGracePeriod` 视为有效 VIP；纯 `.inBillingRetryPeriod`、`.expired`、`.revoked` 不授予 VIP。定时器按到期日或 `renewalInfo.gracePeriodExpirationDate` 调度复核。
  - 离线或读取 `subscriptionStatus` 失败（为 `nil`）时：信任 `Transaction.currentEntitlements` 中 `revocationDate == nil && !isUpgraded` 的已验证交易，保持有网/断网宽限期行为一致，待回前台或下次刷新时复核。
- **非自动续订（默认累加）**：
  - `.stackDurations`（默认）：遍历 `Transaction.all` 筛选该商品 ID 下所有已验证且 `revocationDate == nil` 的交易，按 `transactionID` 去重并按 `purchaseDate` 升序排列；逐笔累加时长：`currentEnd = max(currentEnd, tx.purchaseDate) + duration`。只要最终 `currentEnd > now` 即为有效 VIP，到期日取 `currentEnd`。
  - `.fromLatestPurchase`：仅取 `Transaction.currentEntitlements` 中该商品的最新已验证未撤销交易，计算 `tx.purchaseDate + duration > now`。
  - 若更改已售商品的有效期，应使用新商品 ID，避免修改历史已购订单的时长承诺。
- **试用识别真值表（iOS 17.0–17.1 与 17.2+）**：
  - **无优惠交易**（`17.2+` `transaction.offer == nil`；`17.0–17.1` `transaction.offerType == nil`）→ `isFreeTrial = false`。
  - **有优惠交易**：
    - `iOS 17.2+ / watchOS 10.2+`：读 `transaction.offer?.paymentMode`——`.freeTrial` → `true`；其他已知模式 → `false`；`nil` → `nil`（未知）。
    - `iOS 17.0–17.1 / watchOS 10.0–10.1`：读 `@backDeployed` 的 `transaction.offerPaymentModeStringRepresentation`——`"FREE_TRIAL"` → `true`（注意 JWS 原值为全大写，**禁止**拿 `Product.SubscriptionOffer.PaymentMode.freeTrial.rawValue` `"freeTrial"` 比较）；`"PAY_AS_YOU_GO"` / `"PAY_UP_FRONT"` / `"ONE_TIME"` → `false`；缺失或其他未知值 → `nil`。
- **历史订单标识 `hasHistoryTransactions`**：在独立 `Task` 中遍历 `Transaction.all`，不阻塞监听与首屏扫描；账号下任意商品命中首条 `.verified` 交易立即置 `true` 并 `return`。
- **续订事件持久化与 1.x 迁移**：
  - 每次权益刷新生成最新续订状态快照，与上次快照对比产出状态变化（同周期“关 → 开 → 再关”均可捕获）；当观察到取消续订（或取消免费试用）变化时，若未命中已迁移的 1.x 基线，则先持久化带唯一 `UUID` `eventID` 的事件再分发给 `observeRenewalEvents`；重启后自动重投未确认事件，直到宿主调用 `acknowledgeRenewalEvent(id:)`。
  - 首次升级 2.0 时，拆分迁移 1.x 的 `kCancelAutoRenewTransactionIds` 与 `kCancelFreeTrialTransactionIds`（按 `、` 分割、去空、转 `Set<String>`），写入 v2 迁移基线并标记迁移版本（幂等可重入）；旧记录仅抑制对应旧交易的首次重复上报，不屏蔽同周期后续再次关闭的新变化；旧 `kExpirationTimestampKey` 不参与任何授权。
- **价格与折扣计算（`Product+Ex.swift`）**：
  - `currencyPrice` 直接返回 `displayPrice`；`discountCurrencyPrice` 返回 `subscription?.introductoryOffer?.displayPrice`。
  - `weekAveragePrice`：仅对订阅商品返回格式化周均价（非订阅返回 `nil`），周期换算为 `year: value * 52`、`month: value * 52 / 12`、`week: value`、`day: value / 7`，用 `weeklyPrice.formatted(priceFormatStyle)` 格式化。
  - `discountRate`：要求 `price > 0` 且 `introductoryOffer.paymentMode` 为 `.payAsYouGo` 或 `.payUpFront`；按 `offer.period` 与 `subscriptionPeriod` 的等价天数比折算出对应原价，计算 `floor((equivalentOriginal - offer.price) / equivalentOriginal * 100)`，校验有限且 `> 0` 后转为 `Int`（上限 100），异常返回 `nil`。

---

## 五、实施顺序与发布验收

实施顺序：
1. 创建模型、配置、错误、观察凭证与本地存储（含 1.x 迁移）。
2. 重构 `QSPurchase.swift`（单飞快照刷新、按 ID 在途协调与复合指纹、非自动续订累加、多播观察与可靠事件流、前台/到期复核）。
3. 重构并替换 `SKProduct+Ex.swift` 为 `Product+Ex.swift`。
4. 更新 `QSInAppPurchase.xcodeproj/project.pbxproj`、`QSInAppPurchase.podspec`（`2.0.0`、`iOS 17.0` / `watchOS 10.0`、清理重复 `license`）与 `README.md`（含 1.x → 2.0 迁移指南）。
5. 补齐 `StoreKitTest` 测试并执行 iOS 17.0 / watchOS 10.0 实际编译与 Podspec 校验。

### 2.0.0 发布前验收矩阵

| 场景 | 通过标准 |
| --- | --- |
| 老会员冷启动，订单已完成、没有新交易 | `start(configuration:)` 主动扫描，从 `.unknown` 变为 `.active`；重复 `start` 不增加监听。并发收到新权益时，旧扫描不发布过时结果。 |
| 动态更新配置 | `updateConfiguration(_:)` 新增 SKU 后立即重扫生效，不再被支付前拦截。 |
| 同笔交易从购买结果、监听或补单进入 | 只交付一次，主动请求取得自己的结果；在记录后、`finish()` 前中断，重启能完成补单；同 ID 后续退款/升级指纹变化仍重算权益并通知。 |
| 恢复购买 | 同步成功后仅有未验证会员候选，抛出验证错误；确认空集返回 `.noActiveEntitlements`；有效与未验证候选并存时返回 `.restored`；同步抛错单独抛出。每次调用只结束一次。 |
| 账单宽限期（有网与断网） | 有网宽限期内为 VIP；断网读不到 `subscriptionStatus` 时仍信任 `currentEntitlements` 保持 VIP，不闪烁；宽限期结束定时器复核，纯扣款重试不授予 VIP。 |
| 请求非会员买断、名单外商品或消耗品 | 主动购买在支付前抛出强类型错误；监听到这类交易时不交付、不代为 `finish()`，也不改变 VIP 状态。 |
| 取消、待批准和退款 | 取消或待批准时调用方立刻结束加载；批准后监听完成交付；撤销其中一个商品时，其他有效商品仍保留 VIP。 |
| 非自动续订累加与切换 | 默认 `.stackDurations` 下 30 天卡第 20 天复购到第 60 天（去重并排除撤销）；切换 `.fromLatestPurchase` 后按第 50 天计算；重装恢复结论一致。 |
| 试用取消、事件投递与 1.x 迁移 | 无优惠判 `false`，17.2+ 与 17.0–17.1（`"FREE_TRIAL"`）准确识别试用，字段缺失判 `nil`；关闭续订不提前停权；同周期再取消可观察；未确认可靠事件重启可重投；1.x 旧取消记录不重复上报，旧时间戳不开通 VIP。 |
| 历史订单与跨到期日运行 | `hasHistoryTransactions` 任意已验证历史订单命中即 `return`；iOS 前台、watchOS 主动刷新与到期定时器均触发复核。 |
| 商品缓存与价格扩展 | 分批查商品保留既有缓存，强刷按请求顺序返回；零原价不崩溃；`.payUpFront` 折扣率正确；月均周价按 `52/12` 计算且保留本地币种格式。 |

发布记录须分别记录 **iOS 17.0 与 watchOS 10.0 最低部署目标的实际编译结果**（watchOS 须实际编译打包进 Pod 的源码），并同步通过 Podspec 校验与 StoreKit Test 验证。
