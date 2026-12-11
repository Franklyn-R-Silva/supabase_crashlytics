// swift-tools-version: 5.9

import PackageDescription

let package = Package(
    name: "supabase_crashlytics",
    platforms: [
        .iOS("13.0")
    ],
    products: [
        .library(name: "supabase-crashlytics", targets: ["supabase_crashlytics"])
    ],
    // No FlutterFramework package: it exists from Flutter 3.41 on, and
    // pubspec.yaml promises 3.35. Flutter links the framework either way.
    dependencies: [],
    targets: [
        .target(
            name: "supabase_crashlytics",
            dependencies: []
        )
    ]
)
