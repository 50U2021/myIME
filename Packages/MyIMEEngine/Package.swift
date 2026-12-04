// swift-tools-version: 6.1
import PackageDescription

let package = Package(
    name: "MyIMEEngine",
    platforms: [.iOS(.v17), .macOS(.v13)],
    products: [
        .library(name: "MyIMEEngine", targets: ["MyIMEEngine"])
    ],
    dependencies: [
        // azooKey の変換エンジン。Mac版azooKeyと同じ版に固定（版が上がると破壊的変更があり得るため）
        .package(
            url: "https://github.com/azooKey/AzooKeyKanaKanjiConverter",
            revision: "6da817432df43103904332a237a424a1ff015d14"
        )
    ],
    targets: [
        .target(
            name: "MyIMEEngine",
            dependencies: [
                .product(name: "KanaKanjiConverterModuleWithDefaultDictionary", package: "AzooKeyKanaKanjiConverter")
            ]
        ),
        .testTarget(
            name: "MyIMEEngineTests",
            dependencies: ["MyIMEEngine"]
        )
    ],
    swiftLanguageModes: [.v5]
)
