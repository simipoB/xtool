import ArgumentParser
import Dependencies
import Foundation
import XCLIUtils
import XKit

struct CodesignTool: EmulatedTool {
    @Dependency(\.signer) private var signer

    var name: String { "codesign" }

    func execute(
        commandLine: [String],
        workingDirectory: String?,
        environment: [String: String]
    ) async throws -> EmulatedToolResult {
        do {
            if let display = try await displayEntitlements(commandLine: commandLine, workingDirectory: workingDirectory) {
                return display
            }
            try await execute(commandLine: commandLine, workingDirectory: workingDirectory)
            return .result(status: .exit(0), stdout: Data(), stderr: Data())
        } catch {
            return .result(status: .exit(1), stdout: Data(), stderr: Data("codesign: \(error)\n".utf8))
        }
    }

    /// `codesign -d --entitlements - [--xml] FILE` (also `:-`): prints the signature's XML entitlements, and
    /// fails when the file has no signature or no entitlements. Nil for every other command line.
    private func displayEntitlements(commandLine: [String], workingDirectory: String?) async throws -> EmulatedToolResult? {
        var arguments = Array(commandLine.dropFirst())
        guard let displayIndex = arguments.firstIndex(where: { $0 == "-d" || $0 == "--display" }),
              let entIndex = arguments.firstIndex(of: "--entitlements"), entIndex + 1 < arguments.count,
              ["-", ":-"].contains(arguments[entIndex + 1])
        else { return nil }
        arguments.removeSubrange(entIndex...(entIndex + 1))
        arguments.remove(at: arguments.firstIndex(where: { $0 == "-d" || $0 == "--display" }) ?? displayIndex)
        arguments.removeAll { $0 == "--xml" || $0 == "-v" || $0 == "--verbose" }
        guard arguments.count == 1, !arguments[0].hasPrefix("-") else { return nil }
        let directory = URL(fileURLWithPath: workingDirectory ?? FileManager.default.currentDirectoryPath, isDirectory: true)
        var url = URL(fileURLWithPath: arguments[0], relativeTo: directory).standardizedFileURL
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue {
            // A bundle: its main executable.
            let info = url.appending(path: "Info.plist")
            guard let plist = try? PropertyListSerialization.propertyList(from: Data(contentsOf: info), format: nil) as? [String: Any],
                  let executable = plist["CFBundleExecutable"] as? String
            else { throw Console.Error("\(url.path): bundle format unrecognized") }
            url = url.appending(path: executable)
        }
        let stderr = Data("Executable=\(url.path)\n".utf8)
        guard let xml = try await signer.analyze(executable: url) else {
            return .result(status: .exit(1), stdout: Data(), stderr: stderr + Data("codesign: no entitlements in the signature\n".utf8))
        }
        return .result(status: .exit(0), stdout: xml, stderr: stderr)
    }

    private func execute(commandLine: [String], workingDirectory: String?) async throws {
        // Unsupported operations, including `-r- --display`, must fail. SwiftBuild
        // probes runtime dylib signatures before/after signing and restores the old
        // file when the outputs match; successful empty output would undo signing.
        let options = try Options.parse(Array(commandLine.dropFirst()))
        guard options.requirements == nil else {
            throw Console.Error("Code requirement operations (-r/--requirements) are not supported yet")
        }
        guard !options.display, options.force, options.sign == "-", options.timestamp == nil || options.timestamp == "none" else {
            throw Console.Error("""
            Codesign emulator received unsupported arguments:
              \(commandLine.joined(separator: " "))
            Please file a bug report at https://github.com/xtool-org/xtool/issues/new/choose.
            """)
        }
        let preservedMetadata = try options.preservedMetadata()
        let directory = URL(
            fileURLWithPath: workingDirectory ?? FileManager.default.currentDirectoryPath,
            isDirectory: true,
        )
        let path = URL(fileURLWithPath: options.path, relativeTo: directory).standardizedFileURL
        let entitlements: Data?
        if let entitlementsPath = options.entitlements {
            let data = try Data(contentsOf: URL(fileURLWithPath: entitlementsPath, relativeTo: directory))
            // rcodesign accepts some ill-formed plists; we should validate first
            _ = try PropertyListSerialization.propertyList(from: data, format: nil)
            entitlements = data
        } else if !preservedMetadata.contains(.entitlements) {
            entitlements = try PropertyListSerialization.data(fromPropertyList: [:], format: .xml, options: 0)
        } else {
            entitlements = nil
        }
        // The signature's XML entitlement slot must contain XML even when the
        // supplied plist is binary. RCodesign handles this conversion and derives
        // matching DER, including when importing an older XML-only signature.
        try await signer.sign(
            app: path,
            identity: .adhoc,
            entitlementMapping: entitlements.map { [path: $0] } ?? [:],
            deep: false,
            progress: { _ in }
        )
    }

    private struct Options: ParsableArguments {
        @Flag var force = false
        @Option var sign: String?
        @Option(name: [.customShort("r", allowingJoined: true), .long]) var requirements: String?
        @Flag(name: [.customShort("d"), .long]) var display = false
        @Option var entitlements: String?
        @Option var preserveMetadata: String?
        @Option var timestamp: String?
        // Ad-hoc signing never looks up a keychain identity.
        @Option var keychain: String?
        @Flag var verbose = false
        @Flag var generateEntitlementDer = false
        // we need to accept this flag, but can ignore it
        // https://github.com/swiftlang/swift-build/blob/d417bbcd/Sources/SWBTaskExecution/TaskActions/CodeSignTaskAction.swift#L33
        @Flag var generatePreEncryptHashes = false
        @Argument var path: String

        enum PreservedMetadata: String {
            case identifier
            case entitlements
            case flags
        }

        func preservedMetadata() throws -> Set<PreservedMetadata> {
            guard let preserveMetadata else { return [] }
            let mapped = try preserveMetadata
                .split(separator: ",", omittingEmptySubsequences: false)
                .map { field in
                    guard let value = PreservedMetadata(rawValue: String(field)) else {
                        throw Console.Error("Unsupported preserved metadata: \(field)")
                    }
                    return value
                }
            return Set(mapped)
        }
    }
}
