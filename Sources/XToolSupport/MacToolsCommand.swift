import ArgumentParser
import Foundation
import XCLIUtils
import XUtils

/// Links named after macOS build commands, for build scripts written for a Mac.
struct MacToolsCommand: ParsableCommand {
    static let names = ["xcodebuild", "xcrun", "codesign", "sips", "PlistBuddy", "xattr"]

    static let configuration = CommandConfiguration(
        commandName: "mac-tools",
        abstract: "Link the macOS build commands that xtool provides into a directory",
        discussion: """
        Makes \(names.joined(separator: ", ")) in DIRECTORY links to xtool, which runs as the \
        command a link is named after. With DIRECTORY first on PATH, a build script written for a \
        Mac finds them. plutil comes with the Swift toolchain. A script that runs \
        /usr/libexec/PlistBuddy by its full path needs that link as well:
          sudo ln -s DIRECTORY/PlistBuddy /usr/libexec/PlistBuddy
        """
    )

    @Argument(help: "Where to make the links")
    var directory: String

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
            let link = directory.appending(path: name)
            if (try? FileManager.default.destinationOfSymbolicLink(atPath: link.path)) != nil {
                try FileManager.default.removeItem(at: link)
            } else if FileManager.default.fileExists(atPath: link.path) {
                throw Console.Error("\(link.path) exists and is not a link: not replacing it")
            }
            try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: executable)
        }
        d.out.print("Linked \(Self.names.joined(separator: ", ")) in \(directory.path)")
        d.out.print("export PATH=\"\(directory.path):$PATH\"")
        #endif
    }
}
