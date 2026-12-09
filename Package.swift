// swift-tools-version: 5.9

import PackageDescription

let package = Package(
    name: "QSInAppPurchase",
    platforms: [
        .iOS(.v17),
        .watchOS(.v10)
    ],
    products: [
        .library(
            name: "QSInAppPurchase",
            targets: ["QSInAppPurchase"]
        )
    ],
    targets: [
        .target(
            name: "QSInAppPurchase",
            path: "QSInAppPurchase/QSInAppPurchase/QSPurchase"
        )
    ],
    swiftLanguageVersions: [.v5]
)
