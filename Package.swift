// swift-tools-version: 5.10

import PackageDescription

let package = Package(
    name: "itsytv-core",
    platforms: [
        .macOS(.v14),
        .iOS(.v17),
    ],
    products: [
        .library(name: "ItsytvCore", targets: ["ItsytvCore"]),
        .executable(name: "itsytv-engine", targets: ["ItsytvEngine"]),
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-crypto", from: "4.3.0"),
        .package(url: "https://github.com/apple/swift-nio.git", exact: "2.95.0"),
        .package(url: "https://github.com/apple/swift-protobuf.git", exact: "1.39.0"),
        .package(url: "https://github.com/adam-fowler/swift-srp.git", from: "2.1.0"),
    ],
    targets: [
        .target(
            name: "ItsytvCore",
            dependencies: [
                .product(name: "Crypto", package: "swift-crypto", condition: .when(platforms: [.linux])),
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
                .product(name: "SwiftProtobuf", package: "swift-protobuf"),
                .product(name: "SRP", package: "swift-srp"),
            ]
        ),
        .executableTarget(name: "ItsytvEngine", dependencies: ["ItsytvCore"]),
        .testTarget(
            name: "ItsytvCoreTests",
            dependencies: [
                "ItsytvCore",
                .product(name: "Crypto", package: "swift-crypto", condition: .when(platforms: [.linux])),
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
            ]
        ),
    ]
)
