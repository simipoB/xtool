import Foundation
import Subprocess
import XUtils

/// Runs `ld64.lld` the way Apple's `ld` treats dead stripping.
///
/// ld64 dead-strips only objects whose header has `MH_SUBSECTIONS_VIA_SYMBOLS`: everything in an
/// object without it is kept with `-dead_strip`, such as assembly files that `.incbin` data no
/// symbol refers to (found at run time by section name). lld strips such sections. So when the
/// link dead-strips, the objects without the flag are passed to lld as copies whose sections are
/// marked `S_ATTR_NO_DEAD_STRIP`. The inputs themselves are never changed.
struct LinkerTool: EmulatedTool {
    static let proxyName = "xtool-ld"
    var name: String { Self.proxyName }

    func execute(
        commandLine: [String],
        workingDirectory: String?,
        environment: [String: String]
    ) async throws -> EmulatedToolResult {
        let linker = URL(fileURLWithPath: commandLine[0]).deletingLastPathComponent().appending(path: "ld64.lld")
        let base = URL(fileURLWithPath: workingDirectory ?? FileManager.default.currentDirectoryPath, isDirectory: true)
        var arguments = Array(commandLine.dropFirst())
        // Outside the output's folder, which is the app bundle when linking an app's executable.
        let scratch = FileManager.default.temporaryDirectory.appending(path: "xtool-ld-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: scratch) }
        if let rewritten = try Self.keepingUnscatteredObjects(arguments, base: base, scratch: scratch) {
            arguments = rewritten
        }
        let result = try await Subprocess.run(
            .path(FilePath(linker.path)),
            arguments: Arguments(arguments),
            environment: Environment(environment),
            workingDirectory: workingDirectory.map { FilePath($0) },
            output: .data(limit: .max),
            error: .data(limit: .max),
        )
        return result.emulatedToolResult
    }

    /// The arguments with the objects that lack `MH_SUBSECTIONS_VIA_SYMBOLS` replaced by
    /// no-dead-strip copies, or nil when the link doesn't dead-strip or has no such object.
    /// The copies and the response file go in `copies`, which the caller removes after the link.
    static func keepingUnscatteredObjects(_ original: [String], base: URL, scratch copies: URL) throws -> [String]? {
        let base = URL(fileURLWithPath: base.path, isDirectory: true)
        var arguments = try expandResponseFiles(original, base: base)
        guard arguments.contains("-dead_strip") else { return nil }
        var copied = 0

        func substitute(_ path: String) throws -> String? {
            let url = URL(fileURLWithPath: path, relativeTo: base)
            guard url.pathExtension == "o", MachO.isUnscatteredObject(url) else { return nil }
            try FileManager.default.createDirectory(at: copies, withIntermediateDirectories: true)
            let copy = copies.appending(path: "\(copied)-\(url.lastPathComponent)")
            copied += 1
            try FileManager.default.copyItem(at: url, to: copy)
            try MachO.markSectionsNoDeadStrip(copy)
            return copy.path
        }

        var index = 0
        while index < arguments.count {
            let argument = arguments[index]
            if argument == "-filelist", index + 1 < arguments.count {
                // "path" or "path,directory" (the entries are relative to the directory)
                let spec = arguments[index + 1]
                let parts = spec.split(separator: ",", maxSplits: 1).map(String.init)
                let list = URL(fileURLWithPath: parts[0], relativeTo: base)
                let directory = parts.count > 1 ? URL(fileURLWithPath: parts[1], relativeTo: base) : nil
                let entries = try String(contentsOf: list, encoding: .utf8).split(whereSeparator: \.isNewline).map(String.init)
                var changed = false
                let newEntries = try entries.map { entry -> String in
                    let path = directory.map { $0.appending(path: entry).path } ?? entry
                    if let copy = try substitute(path) {
                        changed = true
                        return copy
                    }
                    return directory == nil ? entry : path
                }
                if changed {
                    try FileManager.default.createDirectory(at: copies, withIntermediateDirectories: true)
                    let newList = copies.appending(path: "\(copied)-\(list.lastPathComponent)")
                    copied += 1
                    try (newEntries.joined(separator: "\n") + "\n").write(to: newList, atomically: true, encoding: .utf8)
                    arguments[index + 1] = newList.path
                }
                index += 2
                continue
            }
            if !argument.hasPrefix("-"), argument.hasSuffix(".o"), let copy = try substitute(argument) {
                arguments[index] = copy
            }
            index += 1
        }
        guard copied > 0 else { return nil }
        // The expanded arguments can exceed ARG_MAX: hand them over in a response file.
        let responseFile = copies.appending(path: "link.resp")
        let quoted = arguments.map { argument in
            "\"" + argument.replacing("\\", with: "\\\\").replacing("\"", with: "\\\"") + "\""
        }
        try (quoted.joined(separator: "\n") + "\n").write(to: responseFile, atomically: true, encoding: .utf8)
        return ["@" + responseFile.path]
    }

    /// Expands `@file` arguments (GNU quoting, as clang writes them).
    static func expandResponseFiles(_ arguments: [String], base: URL, depth: Int = 0) throws -> [String] {
        guard depth < 8 else { return arguments }
        let base = URL(fileURLWithPath: base.path, isDirectory: true)
        return try arguments.flatMap { argument -> [String] in
            guard argument.hasPrefix("@") else { return [argument] }
            let url = URL(fileURLWithPath: String(argument.dropFirst()), relativeTo: base)
            guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [argument] }
            return try expandResponseFiles(tokenize(text), base: base, depth: depth + 1)
        }
    }

    static func tokenize(_ text: String) -> [String] {
        var tokens: [String] = []
        var current = ""
        var inToken = false
        var quote: Character?
        var iterator = text.makeIterator()
        while let c = iterator.next() {
            if let q = quote {
                if c == q {
                    quote = nil
                } else if c == "\\" && q == "\"", let next = iterator.next() {
                    current.append(next)
                } else {
                    current.append(c)
                }
            } else if c == "\"" || c == "'" {
                quote = c
                inToken = true
            } else if c == "\\", let next = iterator.next() {
                if !next.isNewline { current.append(next) }
                inToken = true
            } else if c.isWhitespace {
                if inToken { tokens.append(current) }
                current = ""
                inToken = false
            } else {
                current.append(c)
                inToken = true
            }
        }
        if inToken { tokens.append(current) }
        return tokens
    }

    enum MachO {
        static let magic64: UInt32 = 0xfeed_facf
        static let objectFileType: UInt32 = 1
        static let subsectionsViaSymbols: UInt32 = 0x2000
        static let segment64: UInt32 = 0x19
        static let noDeadStrip: UInt32 = 0x1000_0000
        static let debug: UInt32 = 0x0200_0000
        /// S_ZEROFILL, S_GB_ZEROFILL, S_THREAD_LOCAL_ZEROFILL
        static let zeroFillTypes: Set<UInt32> = [0x01, 0x0C, 0x12]

        /// A 64-bit Mach-O object without `MH_SUBSECTIONS_VIA_SYMBOLS`.
        static func isUnscatteredObject(_ url: URL) -> Bool {
            guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
            defer { try? handle.close() }
            guard let header = try? handle.read(upToCount: 28), header.count == 28 else { return false }
            let words = header.withUnsafeBytes { raw in (0..<7).map { raw.loadUnaligned(fromByteOffset: $0 * 4, as: UInt32.self) } }
            return words[0] == magic64 && words[3] == objectFileType && words[6] & subsectionsViaSymbols == 0
        }

        /// Sets `S_ATTR_NO_DEAD_STRIP` on every non-debug section of the object, in place.
        static func markSectionsNoDeadStrip(_ url: URL) throws {
            let handle = try FileHandle(forUpdating: url)
            defer { try? handle.close() }
            guard let header = try handle.read(upToCount: 32), header.count == 32 else { return }
            func word(_ data: Data, _ offset: Int) -> UInt32 {
                data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self) }
            }
            let commandCount = Int(word(header, 16)), commandsSize = Int(word(header, 20))
            guard var commands = try handle.read(upToCount: commandsSize), commands.count == commandsSize else { return }
            var offset = 0
            for _ in 0..<commandCount {
                guard offset + 8 <= commands.count else { break }
                let command = word(commands, offset), size = Int(word(commands, offset + 4))
                if command == segment64, offset + 72 <= commands.count {
                    let sectionCount = Int(word(commands, offset + 64))
                    for section in 0..<sectionCount {
                        let flagsOffset = offset + 72 + section * 80 + 64
                        guard flagsOffset + 4 <= commands.count else { break }
                        var flags = word(commands, flagsOffset)
                        // Not debug info, nor zero-fill sections: lld would carry the attribute into the
                        // output's __bss, where tools that compare the whole flags word with S_ZEROFILL then
                        // take it for file-backed data. Unreferenced zero-fill holds nothing to keep.
                        guard flags & debug == 0, !zeroFillTypes.contains(flags & 0xFF) else { continue }
                        flags |= noDeadStrip
                        withUnsafeBytes(of: flags.littleEndian) { commands.replaceSubrange(flagsOffset..<(flagsOffset + 4), with: $0) }
                    }
                }
                guard size > 0 else { break }
                offset += size
            }
            try handle.seek(toOffset: 32)
            try handle.write(contentsOf: commands)
        }
    }
}
