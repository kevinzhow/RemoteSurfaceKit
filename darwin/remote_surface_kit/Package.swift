// swift-tools-version: 5.9
import PackageDescription

let package = Package(
  name: "remote_surface_kit",
  platforms: [
    .macOS("12.0"),
    // What this plugin compiles for. The bridge it loads at run time needs
    // iOS 18 (native/build-ios.sh), and so does an app that embeds it.
    .iOS("13.0"),
  ],
  products: [
    .library(name: "remote-surface-kit", targets: ["remote_surface_kit"]),
  ],
  dependencies: [
    .package(name: "FlutterFramework", path: "../FlutterFramework"),
  ],
  targets: [
    .target(
      name: "remote_surface_kit",
      dependencies: [
        .product(name: "FlutterFramework", package: "FlutterFramework"),
      ]
    ),
  ]
)
