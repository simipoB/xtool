import Foundation
import XAppIntents

/// Stands in for Apple's `appintentsmetadataprocessor` on Linux: writes
/// `Metadata.appintents/{extract.actionsdata,version.json}` and the App Shortcuts `.stringsdata`
/// from the compiler's `.swiftconstvalues` files.
struct AppIntentsMetadataTool: EmulatedTool {
    var name: String { "appintentsmetadataprocessor" }

    /// Options that take no value; every other option takes one.
    private static let flags: Set<String> = [
        "--compile-time-extraction", "--deployment-aware-processing", "--no-app-shortcuts-localization",
        "--validate-assistant-intents", "--no-warnings", "--quiet",
    ]

    func execute(
        commandLine: [String],
        workingDirectory: String?,
        environment: [String: String]
    ) async throws -> EmulatedToolResult {
        let base = URL(fileURLWithPath: workingDirectory ?? FileManager.default.currentDirectoryPath, isDirectory: true)
        func url(_ path: String) -> URL { URL(fileURLWithPath: path, relativeTo: base).standardizedFileURL }
        func failure(_ message: String) -> EmulatedToolResult {
            .result(status: .exit(1), stdout: Data(), stderr: Data(("error: " + message + "\n").utf8))
        }

        var options: [String: [String]] = [:]
        var rest = commandLine.dropFirst()
        while let arg = rest.popFirst() {
            guard arg.hasPrefix("--"), !Self.flags.contains(arg) else { continue }
            guard let value = rest.popFirst() else { return failure("missing value for \(arg)") }
            options[arg, default: []].append(value)
        }
        func option(_ name: String) -> String? { options[name]?.last }
        func fileList(_ name: String) -> [URL] {
            (options[name] ?? []).flatMap { list -> [URL] in
                guard let text = try? String(contentsOf: url(list), encoding: .utf8) else { return [] }
                return text.split(whereSeparator: \.isNewline).map { url(String($0)) }
            }
        }

        guard let output = option("--output") else { return failure("--output is required") }
        let toolsVersion = option("--xcode-version") ?? "27B52"
        var messages = ""

        // Like Xcode, do nothing for binaries that don't link App Intents.
        if let binary = option("--binary-file"), let data = try? Data(contentsOf: url(binary)),
            data.range(of: Data("/AppIntents.framework/AppIntents".utf8)) == nil
        {
            if let stringsdata = option("--stringsdata-file") {
                let empty = JSON.object(["tables": [:], "version": 2]).prettyData()
                try? FileManager.default.createDirectory(at: url(stringsdata).deletingLastPathComponent(), withIntermediateDirectories: true)
                try? empty.write(to: url(stringsdata))
            }
            let note = "note: Metadata extraction skipped. No AppIntents.framework dependency found.\n"
            return .result(status: .exit(0), stdout: Data(note.utf8), stderr: Data())
        }

        var extractor = AppIntentsMetadataExtractor(
            toolsVersion: toolsVersion,
            platform: option("--platform-family"),
            deploymentTarget: option("--deployment-target")
        )
        let constValueLists = (options["--swift-const-vals-list"] ?? []).map(url)
        var constValueFiles = fileList("--swift-const-vals-list")
        // On Linux, package targets are object libraries, which Swift Build doesn't extract
        // metadata for: add the const values of every object library the binary linked.
        for dependencyFile in (options["--dependency-file"] ?? []).map(url) {
            for file in Self.objectLibraryConstValues(dependencyInfo: dependencyFile, constValueLists: constValueLists)
            where !constValueFiles.contains(file) {
                constValueFiles.append(file)
            }
        }
        for file in constValueFiles {
            guard let data = try? Data(contentsOf: file) else { continue }
            do {
                try extractor.addConstValues(data)
            } catch {
                return failure("\(file.path): \(error)")
            }
        }
        var staticMetadata: [JSON] = []
        for file in fileList("--static-metadata-file-list") {
            guard let data = try? Data(contentsOf: file), let json = try? JSON(parsing: data) else { continue }
            staticMetadata.append(json)
        }

        let result = extractor.extract(merging: staticMetadata)
        for warning in result.warnings { messages += "warning: \(warning)\n" }

        do {
            if let stringsdata = option("--stringsdata-file") {
                try FileManager.default.createDirectory(at: url(stringsdata).deletingLastPathComponent(), withIntermediateDirectories: true)
                try result.stringsData.write(to: url(stringsdata))
            }
            let metadata = url(output).appending(path: "Metadata.appintents", directoryHint: .isDirectory)
            if result.isEmpty {
                try? FileManager.default.removeItem(at: metadata)
                messages += "note: Metadata extraction skipped. No App Intents types found.\n"
            } else {
                try FileManager.default.createDirectory(at: metadata, withIntermediateDirectories: true)
                try result.actionsData.write(to: metadata.appending(path: "extract.actionsdata"))
                try result.versionData.write(to: metadata.appending(path: "version.json"))
            }
        } catch {
            return failure("\(error)")
        }
        return .result(status: .exit(0), stdout: Data(), stderr: Data(messages.utf8))
    }

    /// The `.swiftconstvalues` of the object libraries (`<Module>.objlib/*.o`) that a linker
    /// dependency-info file lists as inputs.
    ///
    /// Object libraries hold copies of their objects, so the const values are found where Swift
    /// Build compiled the module: `Intermediates.noindex/<Project>.build/<Config>/<Module>-t.build`
    /// (or `<Module>.build`) `/Objects-normal/<arch>/`, with the configuration directory and
    /// architecture taken from this target's own const values list, which lives in the same tree.
    static func objectLibraryConstValues(dependencyInfo: URL, constValueLists: [URL]) -> [URL] {
        guard let data = try? Data(contentsOf: dependencyInfo) else { return [] }
        // Records are a one-byte opcode and a NUL-terminated string; 0x10 is an input file.
        var modules: [String] = []
        for record in data.split(separator: 0) where record.first == 0x10 {
            let path = String(decoding: record.dropFirst(), as: UTF8.self)
            let directory = (path as NSString).deletingLastPathComponent
            guard directory.hasSuffix(".objlib") else { continue }
            let module = ((directory as NSString).lastPathComponent as NSString).deletingPathExtension
            if !modules.contains(module) { modules.append(module) }
        }
        guard !modules.isEmpty else { return [] }

        var results: [URL] = []
        let fileManager = FileManager.default
        for list in constValueLists {
            let components = list.pathComponents
            guard let index = components.lastIndex(of: "Intermediates.noindex"), index + 2 < components.count else {
                continue
            }
            let intermediates = URL(fileURLWithPath: NSString.path(withComponents: Array(components[...index])))
            let configuration = components[index + 2]
            let architecture = list.deletingLastPathComponent().lastPathComponent
            let projects = (try? fileManager.contentsOfDirectory(atPath: intermediates.path))?.sorted() ?? []
            for module in modules {
                for project in projects where project.hasSuffix(".build") {
                    for target in ["\(module)-t.build", "\(module).build"] {
                        let objects = intermediates.appending(path: "\(project)/\(configuration)/\(target)/Objects-normal/\(architecture)")
                        let files = (try? fileManager.contentsOfDirectory(atPath: objects.path)) ?? []
                        for file in files.sorted() where file.hasSuffix(".swiftconstvalues") {
                            let url = objects.appending(path: file)
                            if !results.contains(url) { results.append(url) }
                        }
                    }
                }
            }
        }
        return results
    }
}
