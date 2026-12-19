// swift-tools-version:5.10
import PackageDescription

let package = Package(
    name: "bench-vapor",
    platforms: [.macOS(.v13)],
    dependencies: [
        .package(url: "https://github.com/vapor/vapor.git", exact: "4.122.4"),
    ],
    targets: [
        .executableTarget(
            name: "BenchVapor",
            dependencies: [.product(name: "Vapor", package: "vapor")],
            path: "Sources/BenchVapor"
        ),
    ]
)
