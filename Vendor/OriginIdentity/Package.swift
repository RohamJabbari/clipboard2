// swift-tools-version: 5.9
// OriginIdentity: sign in to Origin Identity from Apple apps. Vendored from the origin repository,
// packages/identity-swift (branch main, commit 4e78928): release builds only see this repository. Update by
// copying Sources/ again; do not edit it here. Its tests live in the origin repository.
import PackageDescription

let package = Package(
    name: "OriginIdentity",
    platforms: [.iOS(.v17), .macOS(.v14), .tvOS(.v17)],
    products: [
        .library(name: "OriginIdentity", targets: ["OriginIdentity"]),
    ],
    targets: [
        .target(name: "OriginIdentity"),
    ]
)
