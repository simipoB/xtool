import ArgumentParser
import Foundation
import Subprocess
import XCLIUtils
import XUtils

/// `xcrun` for build scripts: SDK queries against xtool's Darwin SDK, and finding or running tools
/// with SDKROOT set — the Metal toolchain's through xtool, the rest from the SDK's toolset, the
/// Swift toolchain or PATH.
struct XcrunCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "xcrun",
        abstract: "Find or run a developer tool with an SDK, as xcrun does",
        discussion: """
        xcrun [-sdk NAME] [-f] TOOL [ARGUMENTS], or xcrun [-sdk NAME] --show-sdk-path (also \
        --show-sdk-version, --show-sdk-build-version, --show-sdk-platform-path, \
        --show-sdk-platform-version). NAME is iphoneos, iphonesimulator or macosx (with or without \
        a version) or an SDK path; without one, SDKROOT, else macosx. Started through a link named \
        xcrun, xtool runs this command.
        """
    )

    @Argument(parsing: .captureForPassthrough, help: "xcrun's arguments")
    var arguments: [String] = []

    struct Invocation: Equatable {
        var sdk: String?
        var find = false
        var show: String?
        var tool: String?
        var toolArguments: [String] = []
    }

    static func invocation(_ arguments: [String]) throws -> Invocation {
        var invocation = Invocation()
        var rest = arguments[...]
        while let argument = rest.popFirst() {
            switch argument {
            case "-sdk", "--sdk", "--toolchain":
                guard let value = rest.popFirst() else { throw ValidationError("\(argument) needs a value") }
                if argument != "--toolchain" { invocation.sdk = value }
            case let option where option.hasPrefix("--sdk="):
                invocation.sdk = String(option.dropFirst("--sdk=".count))
            case "-f", "--find":
                invocation.find = true
            case "-r", "--run", "-v", "--verbose", "-l", "--log", "-n", "--no-cache", "-k", "--kill-cache":
                break
            case "--show-sdk-path", "--show-sdk-version", "--show-sdk-build-version",
                 "--show-sdk-platform-path", "--show-sdk-platform-version":
                invocation.show = String(argument.dropFirst(2))
            case let option where option.hasPrefix("-"):
                throw ValidationError("Unsupported xcrun option: \(option)")
            default:
                invocation.tool = argument
                invocation.toolArguments = Array(rest)
                return invocation
            }
        }
        guard invocation.show != nil || invocation.tool != nil else {
            throw ValidationError("Give a tool to find or run, or a --show-sdk-... query")
        }
        return invocation
    }

    struct SDK: Equatable {
        var path: URL
        var version: String
        var buildVersion: String?
        var platformPath: URL
    }

    /// The SDK `name` names: a path, a canonical name (iphoneos27.2) or a platform name (iphoneos).
    static func sdk(named name: String, developerDirectory: URL) throws -> SDK {
        let platforms = developerDirectory.appending(path: "Platforms")
        var candidates: [(sdk: SDK, canonical: String, platform: String, plainName: Bool)] = []
        for platform in (try? FileManager.default.contentsOfDirectory(at: platforms, includingPropertiesForKeys: nil)) ?? [] {
            let sdks = platform.appending(path: "Developer/SDKs")
            for path in (try? FileManager.default.contentsOfDirectory(at: sdks, includingPropertiesForKeys: nil)) ?? []
            where path.pathExtension == "sdk" {
                guard let data = try? Data(contentsOf: path.appending(path: "SDKSettings.json")),
                      let settings = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let canonical = settings["CanonicalName"] as? String,
                      let version = settings["Version"] as? String
                else { continue }
                let platformName = (settings["DefaultProperties"] as? [String: Any])?["PLATFORM_NAME"] as? String
                    ?? canonical.trimmingCharacters(in: CharacterSet(charactersIn: "0123456789."))
                let systemVersion = path.appending(path: "System/Library/CoreServices/SystemVersion.plist")
                let build = (try? Data(contentsOf: systemVersion))
                    .flatMap { try? PropertyListSerialization.propertyList(from: $0, format: nil) as? [String: Any] }?["ProductBuildVersion"] as? String
                // The plain-named SDK (iPhoneOS.sdk) is the platform's default one.
                let plain = !path.deletingPathExtension().lastPathComponent.contains(where: \.isNumber)
                candidates.append((SDK(path: path, version: version, buildVersion: build, platformPath: platform),
                                   canonical, platformName, plain))
            }
        }
        let byPath = URL(fileURLWithPath: name).standardizedFileURL
        if name.contains("/"), let match = candidates.first(where: { $0.sdk.path.standardizedFileURL == byPath }) {
            return match.sdk
        }
        let lowered = name.lowercased()
        if let match = candidates.first(where: { $0.canonical == lowered })
            ?? candidates.filter({ $0.platform == lowered }).sorted(by: { $0.plainName && !$1.plainName }).first {
            return match.sdk
        }
        throw Console.Error("SDK \"\(name)\" cannot be located (xtool's Darwin SDK has: \(Set(candidates.map(\.canonical)).sorted().joined(separator: ", ")))")
    }

    func run() async throws {
        let invocation = try Self.invocation(arguments)
        guard let darwinSDK = try DarwinSDK.current() else {
            throw Console.Error("Darwin SDK not installed: run xtool setup")
        }
        let sdkName = invocation.sdk ?? ProcessInfo.processInfo.environment["SDKROOT"].flatMap { $0.isEmpty ? nil : $0 } ?? "macosx"
        let sdk = try Self.sdk(named: sdkName, developerDirectory: darwinSDK.developerDirectory)

        if let show = invocation.show {
            let value: String? = switch show {
            case "show-sdk-path": sdk.path.path
            case "show-sdk-version", "show-sdk-platform-version": sdk.version
            case "show-sdk-build-version": sdk.buildVersion
            case "show-sdk-platform-path": sdk.platformPath.path
            default: nil
            }
            guard let value else { throw Console.Error("No value for --\(show)") }
            d.out.print(value)
            return
        }
        guard let tool = invocation.tool else { return }
        let path = try await Self.find(tool, darwinSDK: darwinSDK)
        if invocation.find {
            d.out.print(path.path)
            return
        }
        var environment = ProcessInfo.processInfo.environment
        environment["SDKROOT"] = sdk.path.path
        let result = try await Subprocess.run(
            .path(FilePath(path.path)),
            arguments: Arguments(invocation.toolArguments),
            environment: Environment(environment),
            input: .fileDescriptor(.standardInput, closeAfterSpawningProcess: false),
            output: .xtoolOutput(),
            error: .xtoolError(),
        )
        switch result.terminationStatus {
        case .exited(0): break
        case .exited(let code): throw ExitCode(numericCast(code))
        case .signaled(let signal): throw ExitCode(128 + numericCast(signal))
        }
    }

    /// An executable for `tool`. Tools xtool provides itself (the Metal toolchain's, emulated ones)
    /// get a link to xtool named after them, which runs as that tool.
    static func find(_ tool: String, darwinSDK: DarwinSDK) async throws -> URL {
        guard !tool.contains("/") else { return URL(fileURLWithPath: tool) }
        let toolset = darwinSDK.bundle.appending(path: "toolset/bin")
        if tool == "ld" {
            return toolset.appending(path: LinkerTool.proxyName)
        }
        if MetalToolchainManager.toolNames.contains(tool) || EmulatedTools.liveValue.tools[tool] != nil
            || [XcodebuildCommand.configuration.commandName, configuration.commandName].contains(tool) {
            if FileManager.default.isExecutableFile(atPath: toolset.appending(path: tool).path) {
                return toolset.appending(path: tool)
            }
            return try providedToolLink(tool)
        }
        if FileManager.default.isExecutableFile(atPath: toolset.appending(path: tool).path) {
            return toolset.appending(path: tool)
        }
        let toolchainBin = URL(fileURLWithPath: try await d.toolchain.toolchainRoot.string).appending(path: "usr/bin")
        for directory in [toolchainBin.path] + (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map(String.init) {
            let candidate = URL(fileURLWithPath: directory).appending(path: tool)
            if FileManager.default.isExecutableFile(atPath: candidate.path), !isLinkToXtool(candidate) {
                return candidate
            }
        }
        throw Console.Error("unable to find utility \"\(tool)\", not a developer tool or in PATH")
    }

    private static func providedToolLink(_ tool: String) throws -> URL {
        guard let executable = Bundle.main.executablePath else { throw Console.Error("Cannot find xtool's own executable") }
        let directory = d.persistentDirectory.appending(path: "tool-links")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let link = directory.appending(path: tool)
        if (try? FileManager.default.destinationOfSymbolicLink(atPath: link.path)) != executable {
            try? FileManager.default.removeItem(at: link)
            try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: executable)
        }
        return link
    }

    /// A link of ours on PATH (xtool mac-tools): running it would be running xcrun's own tool again.
    private static func isLinkToXtool(_ url: URL) -> Bool {
        guard let executable = Bundle.main.executablePath else { return false }
        return url.resolvingSymlinksInPath().path == URL(fileURLWithPath: executable).resolvingSymlinksInPath().path
    }
}
