import Foundation

/// The version of the Xcode an SDK came from, read from `Xcode.app/Contents/version.plist`,
/// in the forms Xcode's build settings use.
struct XcodeVersion {
    /// `XCODE_PRODUCT_BUILD_VERSION`, e.g. `27B52`.
    var build: String
    /// `XCODE_VERSION_ACTUAL`, e.g. `2720` for 27.2.
    var actual: String
    /// `XCODE_VERSION_MAJOR`, e.g. `2700`.
    var major: String
    /// `XCODE_VERSION_MINOR`, e.g. `2720`.
    var minor: String
    /// The marketing version, e.g. `27.2`, as `xcodebuild -version` prints it.
    var shortVersion: String

    init?(developerDirectory: URL) {
        let url = developerDirectory.deletingLastPathComponent().appending(path: "version.plist")
        guard let data = try? Data(contentsOf: url) else { return nil }
        self.init(versionPlist: data)
    }

    init?(versionPlist data: Data) {
        guard let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
            let build = plist["ProductBuildVersion"] as? String,
            let version = plist["CFBundleShortVersionString"] as? String
        else { return nil }
        let parts = version.split(separator: ".").map { Int($0) ?? 0 }
        guard let first = parts.first else { return nil }
        let second = parts.count > 1 ? parts[1] : 0
        let third = parts.count > 2 ? parts[2] : 0
        func format(_ value: Int) -> String { String(format: "%04d", value) }
        self.build = build
        self.shortVersion = version
        self.actual = format(first * 100 + second * 10 + third)
        self.major = format(first * 100)
        self.minor = format(first * 100 + second * 10)
    }
}
