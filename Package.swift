// swift-tools-version: 6.0

import PackageDescription

let package = Package(
  name: "DDCControl",
  platforms: [
    .macOS(.v13)
  ],
  products: [
    .executable(name: "DDCControl", targets: ["DDCControl"]),
    .executable(
      name: "DDCControlVerification",
      targets: ["DDCControlVerification"]
    ),
  ],
  targets: [
    .target(name: "DDCControlCore", path: "Sources/DDCControlCore"),
    .executableTarget(
      name: "DDCControl",
      dependencies: ["DDCControlCore"],
      path: "Sources/DDCControl"
    ),
    .executableTarget(
      name: "DDCControlVerification",
      dependencies: ["DDCControlCore"],
      path: "Sources/DDCControlVerification"
    ),
    .testTarget(
      name: "DDCControlTests",
      dependencies: ["DDCControlCore"],
      path: "Tests/DDCControlTests"
    ),
  ],
  swiftLanguageModes: [.v5]
)
