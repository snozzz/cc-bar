// swift-tools-version:5.10
import PackageDescription

let package = Package(
    name: "cc-bar",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "CCBar", targets: ["CCBar"]),
        .library(name: "CCBarCore", targets: ["CCBarCore"]),
    ],
    targets: [
        // 纯逻辑层：额度抓取、账号存储、成本统计。不依赖 UI，便于测试。
        .target(
            name: "CCBarCore",
            path: "Sources/CCBarCore"
        ),
        // 菜单栏 App（AppKit + SwiftUI）
        .executableTarget(
            name: "CCBar",
            dependencies: ["CCBarCore"],
            path: "Sources/CCBar",
            exclude: ["Resources"]
        ),
        .testTarget(
            name: "CCBarCoreTests",
            dependencies: ["CCBarCore"],
            path: "Tests/CCBarCoreTests"
        ),
    ]
)
