import ArgumentParser
import Dependencies
import Foundation
import XCLIUtils
import XUtils

/// `xcodebuild` for scripts that build an Xcode project for iOS: the build action with the usual
/// arguments, the products where Xcode puts them, and xcodebuild's result lines and exit status.
struct XcodebuildCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "xcodebuild",
        abstract: "Build an Xcode project for iOS as xcodebuild does",
        discussion: """
        Takes xcodebuild's arguments for a build: -project or -workspace, -scheme, -configuration, \
        -destination (iOS), -sdk (iphoneos), -derivedDataPath, KEY=VALUE settings and the build \
        action. The products go where Xcode puts them: <derived data>/Build/Products/\
        <configuration>-iphoneos, or under SYMROOT when it is set. Started through a link named \
        xcodebuild, xtool runs this command.
        """
    )

    @Option(name: .customLong("project", withSingleDash: true), help: "The .xcodeproj to build")
    var project: String?

    @Option(name: .customLong("workspace", withSingleDash: true), help: "The .xcworkspace to build")
    var workspace: String?

    @Option(name: .customLong("scheme", withSingleDash: true), help: "The scheme to build")
    var scheme: String?

    @Option(name: .customLong("configuration", withSingleDash: true), help: "The build configuration (default: Release)")
    var configuration: String?

    @Option(name: .customLong("destination", withSingleDash: true), help: "An iOS destination, such as generic/platform=iOS")
    var destinations: [String] = []

    @Option(name: .customLong("sdk", withSingleDash: true), help: "iphoneos")
    var sdk: String?

    @Option(name: .customLong("derivedDataPath", withSingleDash: true), help: "The derived data folder")
    var derivedDataPath: String?

    @Flag(name: .customLong("quiet", withSingleDash: true), help: "Print only warnings and errors")
    var quiet = false

    @Flag(name: .customLong("verbose", withSingleDash: true), help: "Print every build event")
    var verbose = false

    @Flag(name: .customLong("disableSandbox"), help: "Disable the sandbox when evaluating Swift Package manifests")
    var disableSandbox = false

    @Flag(name: .customLong("version", withSingleDash: true), help: "Print the Xcode version the SDK came from, as xcodebuild -version does")
    var printVersion = false

    @Option(name: .customLong("jobs", withSingleDash: true), help: "Accepted for xcodebuild compatibility; the build already runs tasks in parallel")
    var jobs: Int?

    @Argument(help: ArgumentHelp("The action (build) and KEY=VALUE build settings", valueName: "action|setting=value"))
    var arguments: [String] = []

    struct Invocation: Equatable {
        var settings: [String: String]
        var configurationName: String
    }

    /// Splits the positional arguments and checks what this command can do.
    static func invocation(
        arguments: [String], configuration: String?, destinations: [String], sdk: String?
    ) throws -> Invocation {
        var actions: [String] = []
        var settings: [String: String] = [:]
        for argument in arguments {
            if let equals = argument.firstIndex(of: "="), equals != argument.startIndex {
                settings[String(argument[..<equals])] = String(argument[argument.index(after: equals)...])
            } else {
                actions.append(argument)
            }
        }
        guard actions.isEmpty || actions == ["build"] else {
            throw ValidationError("Only the build action is supported, got: \(actions.joined(separator: " "))")
        }
        for destination in destinations {
            // "generic/platform=iOS", "platform=iOS,name=...", "id=..." (a device: also iOS here)
            let fields = Dictionary(destination.split(separator: ",").compactMap { field -> (String, String)? in
                guard let equals = field.firstIndex(of: "=") else { return nil }
                return (String(field[..<equals]), String(field[field.index(after: equals)...]))
            }, uniquingKeysWith: { _, last in last })
            let platform = fields["generic/platform"] ?? fields["platform"]
            guard platform == nil || platform == "iOS" else {
                throw ValidationError("Only iOS device destinations are supported, got '\(destination)'")
            }
        }
        if let sdk, !sdk.hasPrefix("iphoneos") {
            throw ValidationError("Only the iphoneos SDK is supported, got '\(sdk)'")
        }
        return Invocation(settings: settings, configurationName: configuration ?? "Release")
    }

    func run() async throws {
        if printVersion {
            guard let sdk = try DarwinSDK.current(), let xcode = XcodeVersion(developerDirectory: sdk.developerDirectory) else {
                throw Console.Error("No Darwin SDK with an Xcode version.plist: run 'xtool setup' first.")
            }
            print("Xcode \(xcode.shortVersion)\nBuild version \(xcode.build)")
            return
        }
        let invocation = try Self.invocation(
            arguments: arguments, configuration: configuration, destinations: destinations, sdk: sdk
        )
        let current = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
        let container: URL
        if let path = workspace ?? project {
            container = URL(fileURLWithPath: path, relativeTo: current).standardizedFileURL
            guard FileManager.default.fileExists(atPath: container.path) else {
                throw Console.Error("'\(path)' does not exist.")
            }
        } else {
            let contents = try FileManager.default.contentsOfDirectory(at: current, includingPropertiesForKeys: nil)
            let found = contents.filter { $0.pathExtension == "xcworkspace" }.nilIfEmpty
                ?? contents.filter { $0.pathExtension == "xcodeproj" }
            guard found.count == 1 else {
                throw Console.Error("""
                    \(found.isEmpty ? "No" : "More than one") Xcode workspace or project in \(current.path): \
                    name one with -project or -workspace.
                    """)
            }
            container = found[0]
        }
        let root = container.deletingLastPathComponent()
        let config = root.appending(path: "xtool.yml")
        let schema = FileManager.default.fileExists(atPath: config.path) ? try await PackSchema(url: config) : .default
        let project = XToolProject.xcode(.init(base: .init(rootDirectory: root, schema: schema), container: container))

        try await EnsureSDKOperation(quiet: true).run()

        var description = try await withDependencies {
            $0.swiftPMPIFDumper.disableManifestSandbox = disableSandbox
        } operation: {
            try await project.describe(
                configuration: invocation.configurationName.lowercased() == "debug" ? .debug : .release,
                triple: PackOperation.defaultTriple,
                scheme: scheme
            )
        }
        let derivedData = derivedDataPath.map { URL(fileURLWithPath: $0, relativeTo: current).standardizedFileURL }
            ?? root.appending(path: "xtool/.xtool-tmp/xcodebuild")
        description.xcodebuildLayout = .init(configurationName: invocation.configurationName, derivedData: derivedData)
        description.settingOverrides = invocation.settings

        let coordinator = try await BuildCoordinator(description: description)
        let result: Result<ProjectBuildResult, any Error>
        do {
            result = .success(try await ProjectBuildOperation(
                buildCoordinator: coordinator, verbose: verbose, inPlace: true
            ).run())
        } catch {
            result = .failure(error)
        }
        await coordinator.close()
        switch result {
        case .success(let built):
            if !quiet { d.out.print("\(built.url.path)") }
            d.out.print("** BUILD SUCCEEDED **")
        case .failure(let error as CancellationError):
            throw error
        case .failure(let error):
            d.out.print("error: \(error)")
            d.out.print("** BUILD FAILED **")
            throw ExitCode(65)
        }
    }
}

extension Array {
    fileprivate var nilIfEmpty: Self? { isEmpty ? nil : self }
}
