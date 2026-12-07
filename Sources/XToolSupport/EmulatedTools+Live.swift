import Dependencies
import Foundation
import Subprocess
import XUtils

// MARK: - Tools

extension EmulatedTools: DependencyKey {
    static let liveValue = EmulatedTools({
        var tools: [any EmulatedTool] = [
            SwiftCompilerTool(),
            MetalTool(),
        ]
        #if !os(macOS)
        tools += [
            LSRegisterTool(),
            EmbeddedBinaryValidationTool(),
            ObjcopyTool(mode: .strip),
            ObjcopyTool(mode: .bitcodeStrip),
            ChmodTool(),
            CodesignTool(),
            DerqTool(),
            ActoolTool(),
            XCStringsTool(),
            AppIntentsMetadataTool(),
            LinkerTool(),
            SipsTool(),
            PlistBuddyTool(),
            XattrTool(),
        ]
        // the rest of the Metal toolchain, for scripts (xcrun metallib, metal-tt, ...)
        tools += MetalToolchainManager.toolNames.subtracting(["metal"]).sorted().map { MetalTool(name: $0) }
        #endif
        return tools
    }())
}

private struct LSRegisterTool: EmulatedTool {
    var name: String { "lsregister" }

    func execute(
        commandLine: [String],
        workingDirectory: String?,
        environment: [String: String]
    ) async throws -> EmulatedToolResult {
        .result(status: .exit(0), stdout: Data(), stderr: Data())
    }
}

private struct EmbeddedBinaryValidationTool: EmulatedTool {
    var name: String { "embeddedBinaryValidationUtility" }

    func execute(
        commandLine: [String],
        workingDirectory: String?,
        environment: [String: String]
    ) async throws -> EmulatedToolResult {
        .result(status: .exit(0), stdout: Data(), stderr: Data())
    }
}

private struct ObjcopyTool: EmulatedTool {
    enum Mode {
        case strip
        case bitcodeStrip

        var name: String {
            switch self {
            case .strip: "strip"
            case .bitcodeStrip: "bitcode_strip"
            }
        }
    }

    let mode: Mode
    var name: String { mode.name }

    func execute(
        commandLine: [String],
        workingDirectory: String?,
        environment: [String: String]
    ) async throws -> EmulatedToolResult {
        let remaining = commandLine.dropFirst().filter { $0 != "-no_atom_info" }
        return try await Subprocess.run(
            .name("llvm-objcopy"),
            arguments: Arguments(
                executablePathOverride: name,
                remainingValues: remaining,
            ),
            environment: Environment(environment),
            workingDirectory: workingDirectory.map { FilePath($0) },
            output: .data(limit: .max),
            error: .data(limit: .max),
        )
        .emulatedToolResult
    }
}

private struct ChmodTool: EmulatedTool {
    var name: String { "chmod" }

    func execute(
        commandLine: [String],
        workingDirectory: String?,
        environment: [String: String]
    ) async throws -> EmulatedToolResult {
        var remaining = Array(commandLine.dropFirst())
        // SetAttributesSpec conditions the -H flag on whether the target is Darwin, rather
        // than whether the host is Darwin
        if let index = remaining.firstIndex(of: "-RH") {
            remaining[index] = "-R"
        }
        return try await Subprocess.run(
            .name("chmod"),
            arguments: Arguments(remaining),
            environment: Environment(environment),
            workingDirectory: workingDirectory.map { FilePath($0) },
            output: .data(limit: .max),
            error: .data(limit: .max),
        )
        .emulatedToolResult
    }
}

struct MetalTool: EmulatedTool {
    var name = "metal"

    func execute(
        commandLine: [String],
        workingDirectory: String?,
        environment: [String: String]
    ) async throws -> EmulatedToolResult {
        #if os(macOS)
        let temporary: URL? = nil
        #else
        // Its own temporary folder under Wine, so runs side by side do not share one.
        let temporary: URL? = FileManager.default.temporaryDirectory.appending(path: "xtool-wine-\(UUID().uuidString)")
        defer { if let temporary { try? FileManager.default.removeItem(at: temporary) } }
        #endif
        let result = try await Subprocess.run(
            MetalToolchainManager.shared.toolCommand(
                name,
                Array(commandLine.dropFirst()),
                environment: Environment(environment),
                workingDirectory: workingDirectory.map { FilePath($0) },
                temporaryDirectory: temporary,
            ),
            // A source on standard input (`metal -x metal -`), as shader build scripts pass it. Without
            // this the tool reads nothing and still succeeds, giving an empty library.
            input: .fileDescriptor(.standardInput, closeAfterSpawningProcess: false),
            output: .data(limit: .max),
            error: .data(limit: .max),
        )
        .emulatedToolResult
        #if os(macOS)
        return result
        #else
        return Self.withoutWineRenameNoise(result)
        #endif
    }

    /// Wine lacks the rename LLVM tries first when it moves a finished output (or module cache
    /// file) into place, so the tool prints "Rename failed: X.tmp (exists) -> X: invalid argument"
    /// and then moves it another way. On success those lines are noise; on failure they stay.
    static func withoutWineRenameNoise(_ result: EmulatedToolResult) -> EmulatedToolResult {
        guard case .result(.exit(0), let stdout, let stderr) = result else { return result }
        // Split the bytes, not a String: Windows tools end lines with \r\n, which Swift counts as one
        // Character that never equals "\n". Each line keeps its own ending.
        var lines: [Data] = []
        var start = stderr.startIndex
        for index in stderr.indices where stderr[index] == 0x0A {
            lines.append(stderr[start...index])
            start = stderr.index(after: index)
        }
        if start < stderr.endIndex { lines.append(stderr[start...]) }
        let kept = lines.filter { line in
            var text = String(decoding: line, as: UTF8.self)
            while text.hasSuffix("\n") || text.hasSuffix("\r") || text.hasSuffix("\r\n") { text.removeLast() }
            return !(text.hasPrefix("Rename failed: ") && text.hasSuffix(": invalid argument"))
        }
        guard kept.count != lines.count else { return result }
        return .result(status: .exit(0), stdout: stdout, stderr: kept.reduce(Data(), +))
    }
}

extension Environment {
    init(_ dictionary: [String: String]) {
        self = .custom([]).updating(
            Dictionary(uniqueKeysWithValues: dictionary.map {
                (Environment.Key(stringLiteral: $0.key), $0.value)
            })
        )
    }
}

extension ExecutionResult where Output == DataOutput, Error == DataOutput {
    var emulatedToolResult: EmulatedToolResult {
        .result(
            status: terminationStatus.emulatedToolExitStatus,
            stdout: standardOutput,
            stderr: standardError
        )
    }
}

extension TerminationStatus {
    var emulatedToolExitStatus: EmulatedToolExitStatus {
        switch self {
        case .exited(let code): .exit(numericCast(code))
        case .signaled(let signal): .uncaughtSignal(numericCast(signal))
        }
    }
}
