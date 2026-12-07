import Foundation
import XStringCatalog

/// Stands in for Apple's `xcstringstool` (String Catalog compiler) on Linux: the `compile` and
/// `generate-symbols` subcommands that builds run.
struct XCStringsTool: EmulatedTool {
    var name: String { "xcstringstool" }

    private struct Arguments {
        var subcommand = ""
        var input: String?
        var outputDirectory: String?
        var languages: [String] = []
        var format = "stringsAndStringsdict"
        var serialization = "text"
        var dryRun = false
    }

    private struct UsageError: Error, CustomStringConvertible {
        var description: String
    }

    private func parse(_ arguments: [String]) throws -> Arguments {
        var result = Arguments()
        var rest = arguments[...]
        guard let subcommand = rest.popFirst() else { throw UsageError(description: "Missing subcommand") }
        result.subcommand = subcommand
        while let arg = rest.popFirst() {
            func value() throws -> String {
                guard let value = rest.popFirst() else { throw UsageError(description: "Missing value for \(arg)") }
                return value
            }
            switch arg {
            case "-o", "--output-directory": result.outputDirectory = try value()
            case "-l", "--language": result.languages.append(try value())
            case "-f", "--format": result.format = try value()
            case "--serialization-format": result.serialization = try value()
            case "--dry-run": result.dryRun = true
            // Accepted and ignored: it only affects which strings a full build-all compile keeps.
            case "--force-build-all-strings": break
            default:
                guard !arg.hasPrefix("-"), result.input == nil else {
                    throw UsageError(description: "Unexpected argument '\(arg)'")
                }
                result.input = arg
            }
        }
        return result
    }

    func execute(
        commandLine: [String],
        workingDirectory: String?,
        environment: [String: String]
    ) async throws -> EmulatedToolResult {
        let base = URL(fileURLWithPath: workingDirectory ?? FileManager.default.currentDirectoryPath, isDirectory: true)
        func url(_ path: String) -> URL { URL(fileURLWithPath: path, relativeTo: base).standardizedFileURL }
        func failure(_ message: String) -> EmulatedToolResult {
            .result(status: .exit(1), stdout: Data(), stderr: Data((message + "\n").utf8))
        }

        let args: Arguments
        do {
            args = try parse(Array(commandLine.dropFirst()))
        } catch {
            return failure("xcstringstool: \(error)")
        }
        guard let input = args.input, let outputDirectory = args.outputDirectory else {
            return failure("xcstringstool: an input file and --output-directory are required")
        }
        let inputURL = url(input)
        let outputURL = url(outputDirectory)
        let catalog: StringCatalog
        do {
            catalog = try StringCatalog(contentsOf: inputURL)
        } catch {
            return failure("\(inputURL.path): error: \(error)")
        }

        switch args.subcommand {
        case "compile":
            guard args.format == "stringsAndStringsdict" else {
                return failure("xcstringstool: --format \(args.format) is not supported by xtool yet")
            }
            let compiler = StringCatalogCompiler(
                catalog: catalog, languages: args.languages.isEmpty ? nil : Set(args.languages)
            )
            let outputs: [StringCatalogCompiler.Output]
            do {
                outputs = try compiler.outputs()
            } catch {
                return failure(error.errors.map(\.description).joined(separator: "\n"))
            }
            let paths = outputs.map { outputURL.appendingPathComponent($0.relativePath).path }
            if args.dryRun {
                let text = paths.map { $0 + "\n" }.joined()
                return .result(status: .exit(0), stdout: Data(text.utf8), stderr: Data())
            }
            let format: PropertyListSerialization.PropertyListFormat = args.serialization == "binary" ? .binary : .xml
            for (output, path) in zip(outputs, paths) {
                let file = URL(fileURLWithPath: path)
                try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try PropertyListSerialization.data(fromPropertyList: output.contents, format: format, options: 0)
                    .write(to: file)
            }
            return .result(status: .exit(0), stdout: Data(), stderr: Data())

        case "generate-symbols":
            guard args.languages.allSatisfy({ $0 == "swift" }) else {
                return failure("xcstringstool: only --language swift is supported by xtool")
            }
            let (source, errors) = StringSymbolGenerator(catalog: catalog).generate()
            try FileManager.default.createDirectory(at: outputURL, withIntermediateDirectories: true)
            try Data(source.utf8).write(to: outputURL.appendingPathComponent("GeneratedStringSymbols_\(catalog.table).swift"))
            guard errors.isEmpty else { return failure(errors.map(\.description).joined(separator: "\n")) }
            return .result(status: .exit(0), stdout: Data(), stderr: Data())

        default:
            return failure("xcstringstool: the \(args.subcommand) subcommand is not supported by xtool")
        }
    }
}
