import XCLIUtils
import Foundation
import XKit
import ArgumentParser
import XUtils
import Dependencies
@_spi(SourceKitLSP) import SKLogging

public enum XTool {
    public static func run(arguments: [String]? = nil) async throws {
        configureLogging()
        TemporaryDirectory.prepare()
        var arguments = arguments
        // Started through a link named after a command it stands in for: xcodebuild, xcrun, or one
        // of the emulated tools (codesign, sips, PlistBuddy, metal, ...), for build scripts.
        if arguments == nil, let invokedAs = CommandLine.arguments.first {
            let name = URL(fileURLWithPath: invokedAs).lastPathComponent
            let rest = Array(CommandLine.arguments.dropFirst())
            #if !os(macOS)
            if name == "sed" { BSDSed.exec(rest) }
            #endif
            if [XcodebuildCommand.configuration.commandName, XcrunCommand.configuration.commandName].contains(name) {
                arguments = [name] + rest
            } else if EmulatedTools.liveValue.tools[name] != nil {
                arguments = [EmulateToolCommand.configuration.commandName!, invokedAs] + rest
            }
        }
        await XToolCommand.cancellableMain(arguments)
    }
}

private struct XToolCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "xtool",
        abstract: "Cross-platform Xcode replacement",
        version: "xtool \(XTool.version)",
        subcommands: [
            EmulateToolCommand.self,
        ],
        groupedSubcommands: [
            CommandGroup(
                name: "Configuration",
                subcommands: [
                    SetupCommand.self,
                    AuthCommand.self,
                    SDKCommand.self,
                    MetalToolchainCommand.self,
                ]
            ),
            CommandGroup(
                name: "Development",
                subcommands: [
                    NewCommand.self,
                    DevCommand.self,
                    DSCommand.self,
                    XcodebuildCommand.self,
                    XcrunCommand.self,
                    MacToolsCommand.self,
                ]
            ),
            CommandGroup(
                name: "Device",
                subcommands: [
                    DevicesCommand.self,
                    InstallCommand.self,
                    UninstallCommand.self,
                    LaunchCommand.self,
                ]
            )
        ]
    )
}

#if compiler(<6.2)
private typealias SendableMetatype = Any
#endif

extension ParsableCommand where Self: SendableMetatype {
    fileprivate static func cancellableMain(_ arguments: [String]? = nil) async {
        let (canStart, cont) = AsyncStream.makeStream(of: Never.self)
        let task = Task {
            for await _ in canStart {}
            guard !Task.isCancelled else { return }
            do {
                @Dependency(\.shutdownRegistry) var shutdownRegistry
                defer { await shutdownRegistry.shutdown() }
                var command = try self.parseAsRoot(arguments)
                if var asyncCommand = command as? AsyncParsableCommand {
                    try await asyncCommand.run()
                } else {
                    try command.run()
                }
            } catch where error is CancellationError || Task.isCancelled {
                d.out.print("Cancelled.", stream: .stderr)
                self.exit()
            } catch {
                if ProcessInfo.processInfo.environment["XTL_DEBUG_ERRORS"] != nil {
                    d.out.print("ERROR DETAILS:")
                    d.out.print(String(reflecting: error))
                }
                self.exit(withError: error)
            }
        }

        signal(SIGINT, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGINT)
        source.setEventHandler { task.cancel() }
        source.resume()

        cont.finish()

        await task.value
    }
}

extension XTool {
    fileprivate static func configureLogging() {
        // SKLogging (for swift-tools-protocols)
        LoggingScope.configureDefaultLoggingSubsystem("sh.xtool")
        LogConfig.logLevel = .default
        // xtool
        Signposter.setup()
    }
}
