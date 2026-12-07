import Foundation
import XAssetCatalog

/// Stands in for Apple's `actool` (asset catalog compiler) on Linux.
struct ActoolTool: EmulatedTool {
    var name: String { "actool" }

    /// Version we report; SwiftBuild only uses it to pick command-line options.
    static let shortVersion = "27.2"
    static let bundleVersion = "25408"

    private static let flagsWithoutValue: Set<String> = [
        "--version", "--notices", "--warnings", "--errors", "--compress-pngs", "--include-all-app-icons",
        "--print-asset-tag-combinations", "--skip-app-store-deployment", "--include-sticker-content",
        "--enable-incremental-distill", "--print-contents",
    ]

    private struct Arguments {
        var inputs: [String] = []
        var values: [String: [String]] = [:]
        var flags: Set<String> = []

        func value(_ name: String) -> String? { values[name]?.last }
        func all(_ name: String) -> [String] { values[name] ?? [] }
    }

    private func parse(_ arguments: [String]) -> Arguments {
        var result = Arguments()
        var index = 0
        while index < arguments.count {
            let arg = arguments[index]
            if arg.hasPrefix("--") {
                if Self.flagsWithoutValue.contains(arg) || index + 1 >= arguments.count {
                    result.flags.insert(arg)
                } else {
                    result.values[arg, default: []].append(arguments[index + 1])
                    index += 1
                }
            } else {
                result.inputs.append(arg)
            }
            index += 1
        }
        return result
    }

    func execute(
        commandLine: [String],
        workingDirectory: String?,
        environment: [String: String]
    ) async throws -> EmulatedToolResult {
        let args = parse(Array(commandLine.dropFirst()))
        let format = args.value("--output-format") ?? "human-readable-text"
        let base = URL(fileURLWithPath: workingDirectory ?? FileManager.default.currentDirectoryPath, isDirectory: true)
        func url(_ path: String) -> URL { URL(fileURLWithPath: path, relativeTo: base).standardizedFileURL }

        if args.flags.contains("--version") {
            return output(format: format, results: ["com.apple.actool.version": [
                "bundle-version": Self.bundleVersion, "short-bundle-version": Self.shortVersion,
            ]], status: 0)
        }
        if args.flags.contains("--print-asset-tag-combinations") {
            // xtool doesn't support On-Demand Resources tags yet: report none.
            return output(format: format, results: ["com.apple.actool.asset-tag-combinations": [Any]()], status: 0)
        }

        let catalogs = args.inputs.map(url).filter { $0.pathExtension == "xcassets" }
        let skipped = args.inputs.map(url).filter { $0.pathExtension != "xcassets" }

        var options = AssetCatalogCompiler.Options()
        options.platform = args.value("--platform") ?? "iphoneos"
        options.minimumDeploymentTarget = args.value("--minimum-deployment-target") ?? ""
        options.targetDevices = args.all("--target-device")
        options.appIcon = args.value("--app-icon")
        options.alternateAppIcons = args.all("--alternate-app-icon")
        options.includeAllAppIcons = args.flags.contains("--include-all-app-icons")
        options.accentColor = args.value("--accent-color")
        options.developmentRegion = args.value("--development-region")

        var compilation = AssetCatalogCompiler.Result()
        var outputFiles: [String] = []
        do {
            if let outputDir = args.value("--compile") {
                compilation = try AssetCatalogCompiler(options: options)
                    .compile(catalogs: catalogs, outputDirectory: url(outputDir))
                outputFiles += compilation.outputFiles
            }
            if let plistPath = args.value("--output-partial-info-plist") {
                let plist = compilation.infoPlist.mapValues { $0.value }
                try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
                    .write(to: url(plistPath))
                outputFiles.append(url(plistPath).path)
            }
            let swiftSymbols = args.value("--generate-swift-asset-symbols").map(url)
            let objcSymbols = args.value("--generate-objc-asset-symbols").map(url)
            let symbolIndex = args.value("--generate-asset-symbol-index").map(url)
            if swiftSymbols != nil || objcSymbols != nil || symbolIndex != nil {
                try AssetSymbolGenerator(catalogs: catalogs, bundleIdentifier: args.value("--bundle-identifier") ?? "")
                    .write(swift: swiftSymbols, objc: objcSymbols, index: symbolIndex)
                outputFiles += [swiftSymbols, objcSymbols, symbolIndex].compactMap { $0?.path }
            }
            if let depsPath = args.value("--export-dependency-info") {
                try dependencyInfo(inputs: catalogs.map(\.path), outputs: outputFiles).write(to: url(depsPath))
            }
        } catch {
            compilation.diagnostics.append(.init(severity: .error, message: "\(error)", catalog: nil, item: nil))
        }
        for file in skipped {
            compilation.diagnostics.append(.init(
                severity: .warning, message: "xtool's actool skipped unsupported input \(file.lastPathComponent)",
                catalog: nil, item: nil))
        }

        let hasErrors = compilation.diagnostics.contains { $0.severity == .error }
        var results: [String: Any] = ["com.apple.actool.compilation-results": ["output-files": outputFiles.sorted()]]
        for (severity, key) in [
            (AssetCatalogCompiler.Diagnostic.Severity.notice, "com.apple.actool.document.notices"),
            (.warning, "com.apple.actool.document.warnings"),
            (.error, "com.apple.actool.errors"),
        ] {
            let items = compilation.diagnostics.filter { $0.severity == severity }
            guard !items.isEmpty else { continue }
            results[key] = items.map { diagnostic -> [String: Any] in
                var dict: [String: Any] = ["description": diagnostic.message, "message": diagnostic.message]
                if let catalog = diagnostic.catalog { dict["catalog"] = catalog }
                if let item = diagnostic.item { dict["affected-items"] = [item] }
                return dict
            }
        }
        return output(format: format, results: results, diagnostics: compilation.diagnostics, status: hasErrors ? 1 : 0)
    }

    private func output(
        format: String,
        results: [String: Any],
        diagnostics: [AssetCatalogCompiler.Diagnostic] = [],
        status: Int32
    ) -> EmulatedToolResult {
        let stdout: Data
        if format == "xml1" || format == "binary1" {
            stdout = (try? PropertyListSerialization.data(fromPropertyList: results, format: .xml, options: 0)) ?? Data()
        } else {
            var text = ""
            for diagnostic in diagnostics {
                let kind = switch diagnostic.severity {
                case .notice: "note"
                case .warning: "warning"
                case .error: "error"
                }
                let location = [diagnostic.catalog, diagnostic.item].compactMap { $0 }.joined(separator: ":")
                text += location.isEmpty ? "actool: \(kind): \(diagnostic.message)\n" : "\(location): \(kind): \(diagnostic.message)\n"
            }
            for (key, value) in results.sorted(by: { $0.key < $1.key }) {
                if key == "com.apple.actool.compilation-results", let dict = value as? [String: Any] {
                    text += "/* \(key) */\n"
                    for file in dict["output-files"] as? [String] ?? [] { text += file + "\n" }
                } else if key == "com.apple.actool.version", let dict = value as? [String: String] {
                    text += "/* \(key) */\n"
                    for (k, v) in dict.sorted(by: { $0.key < $1.key }) { text += "\(k): \(v)\n" }
                }
            }
            stdout = Data(text.utf8)
        }
        return .result(status: .exit(status), stdout: stdout, stderr: Data())
    }

    /// ld64-style dependency info: 0x00 version, 0x10 input, 0x40 output, NUL-terminated strings.
    private func dependencyInfo(inputs: [String], outputs: [String]) -> Data {
        var data = Data()
        func record(_ kind: UInt8, _ string: String) {
            data.append(kind)
            data.append(contentsOf: Array(string.utf8))
            data.append(0)
        }
        record(0x00, "actool-\(Self.bundleVersion)")
        for input in inputs { record(0x10, input) }
        for output in outputs.sorted() { record(0x40, output) }
        return data
    }
}
