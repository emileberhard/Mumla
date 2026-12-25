// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "Sentry",
    products: [
        .library(name: "Sentry", targets: ["Sentry", "SentryCppHelper"])
    ],
    targets: [
        .binaryTarget(
            name: "Sentry",
            url: "https://github.com/getsentry/sentry-cocoa/releases/download/9.36.1/Sentry.xcframework.zip",
            checksum: "feb1eb5c335015ad2011c9ea83ef5a9efb53ed2e6b2fcc02170005d9b2cec1ac"
        ),
        .target(name: "SentryCppHelper", linkerSettings: [.linkedLibrary("c++")])
    ]
)
