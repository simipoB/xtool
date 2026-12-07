import Foundation
import XPIF

struct BuildDescription {
    var directory: URL
    var pif: XPIF.Container
    var configuration: BuildConfiguration
    var triple: String
    var hotReloadable = false
    /// Settings given on the command line (`KEY=VALUE`), as xcodebuild takes them.
    var settingOverrides: [String: String] = [:]

    /// Builds as `xcodebuild build` does: the named configuration, built in place in Xcode's derived
    /// data layout (`Build/Products/<configuration>-<platform>`), rather than installed for xtool.
    struct XcodebuildLayout {
        var configurationName: String
        var derivedData: URL
    }

    var xcodebuildLayout: XcodebuildLayout?

    struct TargetSelection {
        var application: XPIF.GUID
        var buildTargets: [XPIF.GUID]
        var buildImplicitDependencies: Bool
    }

    var targetSelection: TargetSelection?
}

enum BuildConfiguration: String, CaseIterable, Sendable {
    case debug
    case release

    var swiftBuildValue: String {
        switch self {
        case .debug: "Debug"
        case .release: "Release"
        }
    }
}
