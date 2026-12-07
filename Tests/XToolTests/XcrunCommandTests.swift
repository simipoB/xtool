import Foundation
import Testing
@testable import XToolSupport

@Test func xcrunParsesLikeXcrun() throws {
    // As shader build scripts call it.
    #expect(try XcrunCommand.invocation(["-sdk", "iphoneos", "metal", "-c", "-fwrapv", "a.metal", "-o", "a.air"])
        == .init(sdk: "iphoneos", tool: "metal", toolArguments: ["-c", "-fwrapv", "a.metal", "-o", "a.air"]))
    #expect(try XcrunCommand.invocation(["-sdk", "iphoneos", "--show-sdk-version"]) == .init(sdk: "iphoneos", show: "show-sdk-version"))
    #expect(try XcrunCommand.invocation(["-f", "metal"]) == .init(find: true, tool: "metal"))
    #expect(try XcrunCommand.invocation(["--sdk=macosx", "-r", "clang", "-v"]) == .init(sdk: "macosx", tool: "clang", toolArguments: ["-v"]))
    // The tool's own options are its, not xcrun's.
    #expect(try XcrunCommand.invocation(["metal-tt", "-version"]).toolArguments == ["-version"])
    #expect(throws: (any Error).self) { try XcrunCommand.invocation(["--bogus", "metal"]) }
    #expect(throws: (any Error).self) { try XcrunCommand.invocation(["-sdk", "iphoneos"]) }
}

@Test func xcrunFindsSDKsByNameVersionAndPath() throws {
    let developer = FileManager.default.temporaryDirectory.appending(path: "xtool-xcrun-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: developer) }
    func makeSDK(_ platform: String, _ sdk: String, canonical: String, platformName: String, build: String?) throws {
        let path = developer.appending(path: "Platforms/\(platform).platform/Developer/SDKs/\(sdk).sdk")
        try FileManager.default.createDirectory(at: path.appending(path: "System/Library/CoreServices"), withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: [
            "CanonicalName": canonical, "Version": "27.2", "DefaultProperties": ["PLATFORM_NAME": platformName],
        ]).write(to: path.appending(path: "SDKSettings.json"))
        if let build {
            try PropertyListSerialization.data(fromPropertyList: ["ProductBuildVersion": build], format: .xml, options: 0)
                .write(to: path.appending(path: "System/Library/CoreServices/SystemVersion.plist"))
        }
    }
    try makeSDK("iPhoneOS", "iPhoneOS27.2", canonical: "iphoneos27.2", platformName: "iphoneos", build: "24B8118")
    try makeSDK("iPhoneOS", "iPhoneOS", canonical: "iphoneos27.2", platformName: "iphoneos", build: "24B8118")
    try makeSDK("iPhoneSimulator", "iPhoneSimulator", canonical: "iphonesimulator27.2", platformName: "iphonesimulator", build: nil)

    let iphoneos = try XcrunCommand.sdk(named: "iphoneos", developerDirectory: developer)
    #expect(iphoneos.path.lastPathComponent == "iPhoneOS.sdk")
    #expect(iphoneos.version == "27.2" && iphoneos.buildVersion == "24B8118")
    #expect(iphoneos.platformPath.lastPathComponent == "iPhoneOS.platform")
    #expect(try XcrunCommand.sdk(named: "iPhoneOS27.2", developerDirectory: developer).version == "27.2")
    #expect(try XcrunCommand.sdk(named: "iphonesimulator", developerDirectory: developer).path.lastPathComponent == "iPhoneSimulator.sdk")
    #expect(try XcrunCommand.sdk(named: iphoneos.path.path, developerDirectory: developer) == iphoneos)
    #expect(throws: (any Error).self) { try XcrunCommand.sdk(named: "appletvos", developerDirectory: developer) }
}
