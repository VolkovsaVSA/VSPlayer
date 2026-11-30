// swift-tools-version:5.9
import Foundation
import PackageDescription

let package = Package(
    name: "VSPlayer",
    defaultLocalization: "en",
    platforms: [.macOS(.v10_15), .macCatalyst(.v14), .iOS(.v13), .tvOS(.v13),
                .visionOS(.v1)],
    products: [
        // Products define the executables and libraries produced by a package, and make them visible to other packages.
        .library(
            name: "VSPlayer",
            // todo clang: warning: using sysroot for 'iPhoneSimulator' but targeting 'MacOSX' [-Wincompatible-sysroot]
//            type: .dynamic,
            targets: ["VSPlayer"]
        ),
    ],
    targets: [
        // Targets are the basic building blocks of a package. A target can define a module or a test suite.
        .target(
            name: "VSPlayer",
            dependencies: [
                .product(name: "FFmpegKit", package: "FFmpegKit"),
//                .product(name: "Libass", package: "FFmpegKit"),
//                .product(name: "Libmpv", package: "FFmpegKit"),
                "DisplayCriteria",
            ],
            resources: [.process("Metal/Shaders.metal")],
            swiftSettings: [
                .enableExperimentalFeature("StrictConcurrency"),
            ]
        ),
        .target(
            name: "DisplayCriteria"
        ),
        .testTarget(
            name: "VSPlayerTests",
            dependencies: ["VSPlayer"],
            resources: [.process("Resources")]
        ),
    ]
)

package.dependencies += [
    // This fork fixes libshaderc_combined's bundle identifier for App Store validation
    // and exposes the HLS segment timing offset on MPEG-TS video packets.
    // Pin the upstream PR until its 6.1.4 tag is published.
    .package(url: "https://github.com/VolkovsaVSA/FFmpegKit.git", revision: "856c4ae394b7f6ca98b9a24b25f65fce05af712f"),
]
