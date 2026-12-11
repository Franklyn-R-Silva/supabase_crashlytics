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
    // Never depend on another plugin here either: Flutter would then copy
    // this package elsewhere, and the forwarders' ../../../../src includes
    // would point nowhere.
    dependencies: [],
    targets: [
        .target(
            name: "supabase_crashlytics",
            dependencies: ["supabase_crashlytics_native"],
            resources: [
                .process("PrivacyInfo.xcprivacy")
            ]
        ),
        // The C shared with Android, through forwarder files: a SwiftPM
        // target holds one language, and only files inside the package.
        .target(name: "supabase_crashlytics_native"),
    ]
)
