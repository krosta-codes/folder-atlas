// swift-tools-version: 5.9
import PackageDescription

let package = Package(name: "InterfaceStudio", platforms: [.macOS(.v14)],
    products: [.library(name: "InterfaceStudio", targets: ["InterfaceStudio"])],
    targets: [.target(name: "InterfaceStudio")])
