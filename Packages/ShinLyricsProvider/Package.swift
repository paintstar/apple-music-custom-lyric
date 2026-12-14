// swift-tools-version: 6.0
import PackageDescription

// 在线歌曲信息与歌词文本获取层（网易云与 LRCLIB）。
// 仅访问 music.163.com、interface3.music.163.com 与 lrclib.net，不依赖存储或 UI。
let package = Package(
    name: "ShinLyricsProvider",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(name: "ShinLyricsProvider", targets: ["ShinLyricsProvider"])
    ],
    dependencies: [
        .package(path: "../ShinAppleKit")
    ],
    targets: [
        .target(
            name: "ShinLyricsProvider",
            dependencies: [.product(name: "ShinAppleKit", package: "ShinAppleKit")]
        ),
        .testTarget(name: "ShinLyricsProviderTests", dependencies: ["ShinLyricsProvider"])
    ]
)
