// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "UUDisplay",
    platforms: [.macOS(.v14)],
    dependencies: [
        // 权限引导：打开系统设置隐私页 + 拖拽授权悬浮面板（上游 jaywcjlove/PermissionFlow v2.11.3，MIT；内置副本，@State 已换成 @StateObject 盒子）
        .package(path: "Vendor/PermissionFlow"),
        // 首次启动功能导览（上游 rampatra/TourKit v1.0.0 / 0cac3a5，MIT；内置副本，@State 已换成 @StateObject 盒子）
        .package(path: "Vendor/TourKit"),
    ],
    targets: [
        .target(name: "CGVirtualDisplayBridge"),
        .executableTarget(name: "vdprobe", dependencies: ["CGVirtualDisplayBridge"]),
        .executableTarget(name: "uuprobe"),
        .executableTarget(name: "uuwatch"),
        .executableTarget(name: "audioprobe"),
        .executableTarget(name: "UUDisplay", dependencies: [
            "CGVirtualDisplayBridge",
            .product(name: "PermissionFlow", package: "PermissionFlow"),
            .product(name: "SystemSettingsKit", package: "PermissionFlow"),
            .product(name: "TourKit", package: "TourKit"),
        ]),
        .executableTarget(name: "dispoff", dependencies: ["CGVirtualDisplayBridge"]),
    ]
)
