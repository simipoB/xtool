import Testing
@testable import XToolSupport

@Test func xcodebuildTakesBuildScriptArguments() throws {
    // As dm/ios/tools/build_ipa.sh-style scripts call it.
    let command = try XcodebuildCommand.parse([
        "-project", "DmIOS.xcodeproj", "-scheme", "DmIOS", "-configuration", "Release",
        "-destination", "generic/platform=iOS", "-derivedDataPath", "/tmp/dd",
        "CODE_SIGNING_ALLOWED=NO", "CODE_SIGN_IDENTITY=", "SYMROOT=/tmp/dd/Build/Products", "A=b=c", "build",
    ])
    #expect(command.project == "DmIOS.xcodeproj")
    #expect(command.scheme == "DmIOS")
    #expect(command.derivedDataPath == "/tmp/dd")
    let invocation = try XcodebuildCommand.invocation(
        arguments: command.arguments, configuration: command.configuration,
        destinations: command.destinations, sdk: command.sdk
    )
    #expect(invocation == .init(settings: [
        "CODE_SIGNING_ALLOWED": "NO", "CODE_SIGN_IDENTITY": "", "SYMROOT": "/tmp/dd/Build/Products", "A": "b=c",
    ], configurationName: "Release"))
}

@Test func xcodebuildRefusesWhatItCannotBuild() {
    #expect(throws: (any Error).self) {
        try XcodebuildCommand.invocation(arguments: ["archive"], configuration: nil, destinations: [], sdk: nil)
    }
    #expect(throws: (any Error).self) {
        try XcodebuildCommand.invocation(arguments: [], configuration: nil, destinations: ["platform=macOS"], sdk: nil)
    }
    #expect(throws: (any Error).self) {
        try XcodebuildCommand.invocation(arguments: [], configuration: nil, destinations: [], sdk: "iphonesimulator")
    }
    #expect((try? XcodebuildCommand.invocation(
        arguments: [], configuration: nil, destinations: ["platform=iOS,id=00008"], sdk: "iphoneos26.0"
    ))?.configurationName == "Release")
}
