import Foundation
import XAssetCatalog
import XCLIUtils

// macOS command-line utilities that Xcode build phases and iOS build scripts run around a build:
// sips (app icons), PlistBuddy (Info.plist values) and xattr (clearing Finder metadata).

private func resolve(_ path: String, _ workingDirectory: String?) -> URL {
    let directory = URL(fileURLWithPath: workingDirectory ?? FileManager.default.currentDirectoryPath, isDirectory: true)
    return URL(fileURLWithPath: path, relativeTo: directory).standardizedFileURL
}

private func failure(_ tool: String, _ message: String) -> EmulatedToolResult {
    .result(status: .exit(1), stdout: Data(), stderr: Data("\(tool): \(message)\n".utf8))
}

/// `sips`: reads PNG and JPEG, writes PNG. Resizing (-z, -Z, --resample...), `-s format png`,
/// `--out` and the pixel size queries (-g pixelWidth / pixelHeight / format).
struct SipsTool: EmulatedTool {
    var name: String { "sips" }

    func execute(commandLine: [String], workingDirectory: String?, environment: [String: String]) async throws -> EmulatedToolResult {
        var arguments = Array(commandLine.dropFirst())[...]
        var format: String?
        var size: (height: Int?, width: Int?)?
        var maxDimension: Int?
        var queries: [String] = []
        var output: String?
        var inputs: [String] = []
        func value() throws -> String {
            guard let next = arguments.popFirst() else { throw Console.Error("missing value") }
            return next
        }
        func number() throws -> Int {
            let text = try value()
            guard let number = Int(text), number > 0 else { throw Console.Error("not a size: \(text)") }
            return number
        }
        do {
            while let argument = arguments.popFirst() {
                switch argument {
                case "-s", "--setProperty":
                    let key = try value(), setting = try value()
                    switch key {
                    case "format": format = setting.lowercased()
                    case "formatOptions": break  // compression quality: PNG output ignores it
                    default: throw Console.Error("unsupported property: \(key)")
                    }
                case "-z", "--resampleHeightWidth": size = (try number(), try number())
                case "--resampleWidth": size = (nil, try number())
                case "--resampleHeight": size = (try number(), nil)
                case "-Z", "--resampleHeightWidthMax": maxDimension = try number()
                case "-g", "--getProperty": queries.append(try value())
                case "-o", "--out": output = try value()
                case let option where option.hasPrefix("-"): throw Console.Error("unsupported option: \(option)")
                default: inputs.append(argument)
                }
            }
        } catch {
            return failure(name, "\(error)")
        }
        guard !inputs.isEmpty else { return failure(name, "no input file") }
        var stdout = ""
        for input in inputs {
            let url = resolve(input, workingDirectory)
            stdout += url.path + "\n"
            guard let data = try? Data(contentsOf: url) else { return failure(name, "cannot read \(url.path)") }
            let image: ImageConversion.Image
            do { image = try ImageConversion.decode(data) } catch { return failure(name, "\(url.path): \(error)") }
            for query in queries {
                switch query {
                case "pixelWidth": stdout += "  pixelWidth: \(image.width)\n"
                case "pixelHeight": stdout += "  pixelHeight: \(image.height)\n"
                case "format": stdout += "  format: \(data.starts(with: [0x89, 0x50]) ? "png" : "jpeg")\n"
                case "all": stdout += "  pixelWidth: \(image.width)\n  pixelHeight: \(image.height)\n"
                default: return failure(name, "unsupported property: \(query)")
                }
            }
            if !queries.isEmpty && size == nil && maxDimension == nil && format == nil { continue }
            var width = image.width, height = image.height
            if let size {
                // Only one side given: the other keeps the aspect ratio.
                width = size.width ?? max(1, Int((Double(image.width) * Double(size.height!) / Double(image.height)).rounded()))
                height = size.height ?? max(1, Int((Double(image.height) * Double(size.width!) / Double(image.width)).rounded()))
            }
            if let maxDimension, max(width, height) != maxDimension {
                let scale = Double(maxDimension) / Double(max(width, height))
                width = max(1, Int((Double(width) * scale).rounded()))
                height = max(1, Int((Double(height) * scale).rounded()))
            }
            let isPNG = data.starts(with: [0x89, 0x50, 0x4E, 0x47])
            guard (format ?? (isPNG ? "png" : "jpeg")) == "png" else {
                return failure(name, "xtool's sips writes PNG only: add -s format png")
            }
            let destination = output.map { resolve($0, workingDirectory) } ?? url
            let target: URL
            var isDirectory: ObjCBool = false
            if FileManager.default.fileExists(atPath: destination.path, isDirectory: &isDirectory), isDirectory.boolValue {
                target = destination.appending(path: url.deletingPathExtension().lastPathComponent + ".png")
            } else {
                target = destination
            }
            do {
                let png = try ImageConversion.png(ImageConversion.resized(image, width: width, height: height))
                try png.write(to: target, options: .atomic)
            } catch {
                return failure(name, "\(target.path): \(error)")
            }
            stdout += "  \(target.path)\n"
        }
        return .result(status: .exit(0), stdout: Data(stdout.utf8), stderr: Data())
    }
}

/// `PlistBuddy`: Print, Set, Add and Delete with `:`-separated key paths, `-c` commands (several
/// run in order) and `-x` for XML output. The file keeps its format.
struct PlistBuddyTool: EmulatedTool {
    var name: String { "PlistBuddy" }

    func execute(commandLine: [String], workingDirectory: String?, environment: [String: String]) async throws -> EmulatedToolResult {
        var commands: [String] = []
        var xml = false
        var file: String?
        var arguments = Array(commandLine.dropFirst())[...]
        while let argument = arguments.popFirst() {
            switch argument {
            case "-c":
                guard let command = arguments.popFirst() else { return failure(name, "-c needs a command") }
                commands.append(command)
            case "-x": xml = true
            case let option where option.hasPrefix("-"): return failure(name, "unsupported option: \(option)")
            default: file = argument
            }
        }
        guard let file else { return failure(name, "no file") }
        let url = resolve(file, workingDirectory)
        var format = PropertyListSerialization.PropertyListFormat.xml
        var root: Any = [String: Any]()
        if let data = try? Data(contentsOf: url) {
            do {
                root = try PropertyListSerialization.propertyList(from: data, options: .mutableContainersAndLeaves, format: &format)
            } catch {
                return failure(name, "Error Reading File: \(url.path)")
            }
        }
        var stdout = Data()
        var changed = false
        for command in commands {
            let words = Self.split(command)
            guard let verb = words.first else { continue }
            let path = words.count > 1 ? Self.keyPath(words[1]) : []
            switch verb.lowercased() {
            case "print":
                guard let value = Self.value(in: root, at: path) else {
                    return failure("Print", "Entry, \"\(words.count > 1 ? words[1] : "")\", Does Not Exist")
                }
                if xml {
                    stdout += (try? PropertyListSerialization.data(fromPropertyList: value, format: .xml, options: 0)) ?? Data()
                } else {
                    stdout += Data((Self.describe(value, indent: 0) + "\n").utf8)
                }
            case "set", "add":
                guard !path.isEmpty else { return failure(verb, "Set or Add needs an entry") }
                let isAdd = verb.lowercased() == "add"
                let exists = Self.value(in: root, at: path) != nil
                if isAdd && exists { return failure("Add", "\":\(path.joined(separator: ":"))\" Entry Already Exists") }
                if !isAdd && !exists { return failure("Set", "Entry, \":\(path.joined(separator: ":"))\", Does Not Exist") }
                let value: Any
                if isAdd {
                    guard words.count > 2, let made = Self.make(type: words[2], words.count > 3 ? words[3] : "") else {
                        return failure("Add", "Unrecognized Type")
                    }
                    value = made
                } else {
                    // Set keeps the entry's type.
                    let text = words.count > 2 ? words[2] : ""
                    guard let made = Self.make(like: Self.value(in: root, at: path)!, text) else {
                        return failure("Set", "Cannot Perform Set On Containers")
                    }
                    value = made
                }
                guard let updated = Self.setting(value, in: root, at: path) else {
                    return failure(verb, "Entry, \":\(path.dropLast().joined(separator: ":"))\", Does Not Exist")
                }
                root = updated
                changed = true
            case "delete":
                guard Self.value(in: root, at: path) != nil, let updated = Self.setting(nil, in: root, at: path) else {
                    return failure("Delete", "Entry, \":\(path.joined(separator: ":"))\", Does Not Exist")
                }
                root = updated
                changed = true
            case "save":
                break
            default:
                return failure(name, "unsupported command: \(verb)")
            }
        }
        if changed {
            do {
                try PropertyListSerialization.data(fromPropertyList: root, format: format, options: 0).write(to: url, options: .atomic)
            } catch {
                return failure(name, "Error Writing File: \(url.path)")
            }
        }
        return .result(status: .exit(0), stdout: stdout, stderr: Data())
    }

    /// Words of a command, with "..." and '...' quoting and backslash escapes.
    static func split(_ command: String) -> [String] {
        LinkerTool.tokenize(command)
    }

    static func keyPath(_ entry: String) -> [String] {
        entry.split(separator: ":", omittingEmptySubsequences: true).map(String.init)
    }

    static func value(in root: Any, at path: [String]) -> Any? {
        var current: Any = root
        for key in path {
            if let dictionary = current as? [String: Any], let next = dictionary[key] {
                current = next
            } else if let array = current as? [Any], let index = Int(key), array.indices.contains(index) {
                current = array[index]
            } else {
                return nil
            }
        }
        return current
    }

    /// The root with the entry at `path` set to `value` (or removed when nil); nil when its parent is missing.
    static func setting(_ value: Any?, in root: Any, at path: [String]) -> Any? {
        guard let key = path.first else { return value }
        if var dictionary = root as? [String: Any] {
            if path.count == 1 {
                dictionary[key] = value
                return dictionary
            }
            guard let child = dictionary[key], let updated = setting(value, in: child, at: Array(path.dropFirst())) else { return nil }
            dictionary[key] = updated
            return dictionary
        }
        if var array = root as? [Any], let index = Int(key) {
            if path.count == 1 {
                if let value {
                    if array.indices.contains(index) { array[index] = value } else if index == array.count { array.append(value) } else { return nil }
                } else if array.indices.contains(index) {
                    array.remove(at: index)
                } else {
                    return nil
                }
                return array
            }
            guard array.indices.contains(index), let updated = setting(value, in: array[index], at: Array(path.dropFirst())) else { return nil }
            array[index] = updated
            return array
        }
        return nil
    }

    static func make(type: String, _ text: String) -> Any? {
        switch type.lowercased() {
        case "string": text
        case "bool": ["true", "yes", "1"].contains(text.lowercased())
        case "integer": Int(text) ?? 0
        case "real": Double(text) ?? 0
        case "date": ISO8601DateFormatter().date(from: text) ?? Date()
        case "data": Data(text.utf8)
        case "dict": [String: Any]()
        case "array": [Any]()
        default: nil
        }
    }

    static func make(like existing: Any, _ text: String) -> Any? {
        switch existing {
        case is [String: Any], is [Any]: nil
        case is String: text
        case _ where isBool(existing): ["true", "yes", "1"].contains(text.lowercased())
        case is Int: Int(text) ?? 0
        case is Double: Double(text) ?? 0
        case is Date: ISO8601DateFormatter().date(from: text) ?? Date()
        case is Data: Data(text.utf8)
        default: text
        }
    }

    static func isBool(_ value: Any) -> Bool {
        #if canImport(Darwin)
        if let number = value as? NSNumber { return CFGetTypeID(number) == CFBooleanGetTypeID() }
        #endif
        return type(of: value) == Bool.self
    }

    /// PlistBuddy's Print layout.
    static func describe(_ value: Any, indent: Int) -> String {
        let pad = String(repeating: " ", count: indent)
        switch value {
        case let dictionary as [String: Any]:
            let body = dictionary.keys.sorted().map { key in
                "\(pad)    \(key) = \(describe(dictionary[key]!, indent: indent + 4))"
            }
            return (["Dict {"] + body + ["\(pad)}"]).joined(separator: "\n")
        case let array as [Any]:
            let body = array.map { "\(pad)    \(describe($0, indent: indent + 4))" }
            return (["Array {"] + body + ["\(pad)}"]).joined(separator: "\n")
        case let data as Data:
            return String(decoding: data, as: UTF8.self)
        case _ where isBool(value):
            return value as? Bool == true ? "true" : "false"
        default:
            return "\(value)"
        }
    }
}

/// `xattr`: files built here have no Finder information, resource forks or quarantine, so clearing
/// them (-c, -d, with -r) succeeds without changes, and listing shows none.
struct XattrTool: EmulatedTool {
    var name: String { "xattr" }

    func execute(commandLine: [String], workingDirectory: String?, environment: [String: String]) async throws -> EmulatedToolResult {
        let arguments = Array(commandLine.dropFirst())
        let options = arguments.prefix { $0.hasPrefix("-") }.flatMap { $0.dropFirst() }
        guard options.allSatisfy({ "crdslvx".contains($0) }) else {
            // -p / -w: reading or writing an attribute
            return failure(name, "unsupported option in \(arguments.joined(separator: " "))")
        }
        var files = Array(arguments.drop { $0.hasPrefix("-") })
        if options.contains("d") { files = Array(files.dropFirst()) }  // the attribute name
        for file in files where !FileManager.default.fileExists(atPath: resolve(file, workingDirectory).path) {
            return failure(name, "No such file: \(file)")
        }
        return .result(status: .exit(0), stdout: Data(), stderr: Data())
    }
}
