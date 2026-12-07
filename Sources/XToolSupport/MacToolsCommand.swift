import ArgumentParser
import Foundation
import XCLIUtils
import XUtils

/// Links named after macOS build commands, for build scripts written for a Mac.
struct MacToolsCommand: ParsableCommand {
    static let names = ["xcodebuild", "xcrun", "codesign", "sips", "PlistBuddy", "xattr", "sed"]
    static let fontsDirectory = "/System/Library/Fonts/Supplemental"

    static let configuration = CommandConfiguration(
        commandName: "mac-tools",
        abstract: "Link the macOS build commands that xtool provides into a directory",
        discussion: """
        Makes \(names.joined(separator: ", ")) in DIRECTORY links to xtool, which runs as the \
        command a link is named after (sed: GNU sed taking BSD sed's `-i ''`). With DIRECTORY \
        first on PATH, a build script written for a Mac finds them. plutil comes with the Swift \
        toolchain.

        Scripts that run a tool by its macOS path need it there too: --system (as root) links \
        /usr/libexec/PlistBuddy and, when missing, /usr/bin/plutil. --fonts DIR (as root) links \
        the .ttf/.ttc files of DIR, copies of a Mac's fonts, into \(fontsDirectory).
        """
    )

    @Argument(help: "Where to make the links")
    var directory: String

    @Flag(help: "Also link /usr/libexec/PlistBuddy and /usr/bin/plutil (needs root)")
    var system = false

    @Option(help: ArgumentHelp("Link these font files into \(fontsDirectory) (needs root)", valueName: "dir"))
    var fonts: String?

    func run() throws {
        #if os(macOS)
        throw Console.Error("macOS has these commands: mac-tools is for Linux and Windows.")
        #else
        guard let executable = Bundle.main.executablePath else {
            throw Console.Error("Cannot find xtool's own executable")
        }
        let directory = URL(fileURLWithPath: directory, isDirectory: true).standardizedFileURL
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for name in Self.names {
            try Self.link(directory.appending(path: name).path, to: executable)
        }
        d.out.print("Linked \(Self.names.joined(separator: ", ")) in \(directory.path)")
        if system {
            try Self.link("/usr/libexec/PlistBuddy", to: directory.appending(path: "PlistBuddy").path)
            d.out.print("Linked /usr/libexec/PlistBuddy")
            if !FileManager.default.fileExists(atPath: "/usr/bin/plutil") {
                guard let plutil = Self.onPath("plutil") else {
                    throw Console.Error("No plutil on PATH to link as /usr/bin/plutil (it comes with the Swift toolchain)")
                }
                try Self.link("/usr/bin/plutil", to: plutil)
                d.out.print("Linked /usr/bin/plutil to \(plutil)")
            }
        }
        if let fonts {
            let files = try FileManager.default.contentsOfDirectory(atPath: fonts)
                .filter { $0.lowercased().hasSuffix(".ttf") || $0.lowercased().hasSuffix(".ttc") }
                .sorted()
            guard !files.isEmpty else { throw Console.Error("No .ttf or .ttc files in \(fonts)") }
            try FileManager.default.createDirectory(atPath: Self.fontsDirectory, withIntermediateDirectories: true)
            let source = URL(fileURLWithPath: fonts, isDirectory: true).standardizedFileURL
            for file in files {
                try Self.link("\(Self.fontsDirectory)/\(file)", to: source.appending(path: file).path)
            }
            d.out.print("Linked \(files.joined(separator: ", ")) in \(Self.fontsDirectory)")
        }
        d.out.print("export PATH=\"\(directory.path):$PATH\"")
        #endif
    }

    /// A link at `path` to `destination`, replacing an earlier link but never a file.
    static func link(_ path: String, to destination: String) throws {
        do {
            if (try? FileManager.default.destinationOfSymbolicLink(atPath: path)) != nil {
                try FileManager.default.removeItem(atPath: path)
            } else if FileManager.default.fileExists(atPath: path) {
                throw Console.Error("\(path) exists and is not a link: not replacing it")
            }
            try FileManager.default.createDirectory(
                atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true
            )
            try FileManager.default.createSymbolicLink(atPath: path, withDestinationPath: destination)
        } catch let error as CocoaError where error.code == .fileWriteNoPermission {
            throw Console.Error("No permission to write \(path): run this as root (sudo)")
        }
    }

    static func onPath(_ name: String) -> String? {
        (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":")
            .map { "\($0)/\(name)" }
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }
}

/// BSD sed's in-place option on GNU sed. BSD's -i always takes a backup suffix as the next
/// argument (`-i ''` for none); GNU's takes it attached (`-i.bak`) or not at all. A next
/// argument that is empty or starts with "." is BSD's suffix; anything else is left alone, so
/// a GNU-style `sed -i 's/a/b/' file` still works.
enum BSDSed {
    static func gnuArguments(_ arguments: [String]) -> [String] {
        var out: [String] = []
        var index = arguments.startIndex
        while index < arguments.endIndex {
            let argument = arguments[index]
            let next = arguments.index(after: index)
            if argument == "-i", next < arguments.endIndex, arguments[next].isEmpty || arguments[next].hasPrefix(".") {
                out.append("-i" + arguments[next])
                index = arguments.index(after: next)
                continue
            }
            out.append(argument)
            index = next
        }
        return out
    }

    /// Replaces this process with the system's sed.
    static func exec(_ arguments: [String]) -> Never {
        let sed = ["/usr/bin/sed", "/bin/sed"].first { FileManager.default.isExecutableFile(atPath: $0) } ?? "/usr/bin/sed"
        let argv = ([sed] + gnuArguments(arguments)).map { strdup($0) } + [nil]
        execv(sed, argv)
        perror(sed)
        exit(127)
    }
}
