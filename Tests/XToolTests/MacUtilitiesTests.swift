import Foundation
import Testing
@testable import XAssetCatalog
@testable import XToolSupport

private func run(_ tool: any EmulatedTool, _ arguments: [String], in directory: URL) async throws -> (Int32, String, String) {
    let result = try await tool.execute(commandLine: [tool.name] + arguments, workingDirectory: directory.path, environment: [:])
    guard case .result(.exit(let status), let stdout, let stderr) = result else { throw CancellationError() }
    return (status, String(decoding: stdout, as: UTF8.self), String(decoding: stderr, as: UTF8.self))
}

private func scratchDirectory() throws -> URL {
    let directory = FileManager.default.temporaryDirectory.appending(path: "xtool-mac-utilities-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    return directory
}

// A 16x8 baseline JPEG (solid red), made with .NET System.Drawing.
private let redJPEG = Data(base64Encoded: """
/9j/4AAQSkZJRgABAQEAYABgAAD/2wBDAAMCAgMCAgMDAwMEAwMEBQgFBQQEBQoHBwYIDAoMDAsKCwsNDhIQDQ4RDgsLEBYQERMUFRUVDA8XGBYUGBIUFRT/2wBDAQMEBAUEBQkFBQkUDQsNFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBT/wAARCAAIABADASIAAhEBAxEB/8QAHwAAAQUBAQEBAQEAAAAAAAAAAAECAwQFBgcICQoL/8QAtRAAAgEDAwIEAwUFBAQAAAF9AQIDAAQRBRIhMUEGE1FhByJxFDKBkaEII0KxwRVS0fAkM2JyggkKFhcYGRolJicoKSo0NTY3ODk6Q0RFRkdISUpTVFVWV1hZWmNkZWZnaGlqc3R1dnd4eXqDhIWGh4iJipKTlJWWl5iZmqKjpKWmp6ipqrKztLW2t7i5usLDxMXGx8jJytLT1NXW19jZ2uHi4+Tl5ufo6erx8vP09fb3+Pn6/8QAHwEAAwEBAQEBAQEBAQAAAAAAAAECAwQFBgcICQoL/8QAtREAAgECBAQDBAcFBAQAAQJ3AAECAxEEBSExBhJBUQdhcRMiMoEIFEKRobHBCSMzUvAVYnLRChYkNOEl8RcYGRomJygpKjU2Nzg5OkNERUZHSElKU1RVVldYWVpjZGVmZ2hpanN0dXZ3eHl6goOEhYaHiImKkpOUlZaXmJmaoqOkpaanqKmqsrO0tba3uLm6wsPExcbHyMnK0tPU1dbX2Nna4uPk5ebn6Onq8vP09fb3+Pn6/9oADAMBAAIRAxEAPwD50ooor8MP9Uz/2Q==
""", options: .ignoreUnknownCharacters)!

@Test func sipsConvertsAJPEGIconToAResizedPNG() async throws {
    let directory = try scratchDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    try redJPEG.write(to: directory.appending(path: "icon.jpg"))
    try FileManager.default.createDirectory(at: directory.appending(path: "AppIcon.appiconset"), withIntermediateDirectories: true)

    let (status, _, stderr) = try await run(SipsTool(), [
        "-s", "format", "png", "-z", "64", "64", "icon.jpg", "--out", "AppIcon.appiconset/icon.png",
    ], in: directory)
    #expect(status == 0, "\(stderr)")
    let png = try Data(contentsOf: directory.appending(path: "AppIcon.appiconset/icon.png"))
    let image = try PNG.decode(png)
    #expect(image.width == 64 && image.height == 64)
    // Solid red survives decoding and resampling (JPEG rounding aside).
    #expect(image.pixels[0] > 240 && image.pixels[1] < 16 && image.pixels[2] < 16 && image.pixels[3] == 255)

    let (queryStatus, stdout, _) = try await run(SipsTool(), ["-g", "pixelWidth", "-g", "pixelHeight", "icon.jpg"], in: directory)
    #expect(queryStatus == 0)
    #expect(stdout.contains("pixelWidth: 16") && stdout.contains("pixelHeight: 8"))

    // Not an image: an error, and no output file.
    try Data().write(to: directory.appending(path: "empty.jpg"))
    #expect(try await run(SipsTool(), ["-s", "format", "png", "empty.jpg", "--out", "empty.png"], in: directory).0 != 0)
    #expect(!FileManager.default.fileExists(atPath: directory.appending(path: "empty.png").path))
}

@Test func plistBuddyPrintsSetsAddsAndDeletes() async throws {
    let directory = try scratchDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let plist = directory.appending(path: "Info.plist")
    try PropertyListSerialization.data(fromPropertyList: [
        "CFBundleExecutable": "DmIOS", "Count": 3, "Nested": ["List": ["a", "b"]],
    ], format: .binary, options: 0).write(to: plist)

    #expect(try await run(PlistBuddyTool(), ["-c", "Print :CFBundleExecutable", "Info.plist"], in: directory) == (0, "DmIOS\n", ""))
    #expect(try await run(PlistBuddyTool(), ["-c", "Print :Nested:List:1", "Info.plist"], in: directory).1 == "b\n")
    #expect(try await run(PlistBuddyTool(), ["-c", "Print :Missing", "Info.plist"], in: directory).0 != 0)

    let edits = try await run(PlistBuddyTool(), [
        "-c", "Set :Count 7", "-c", "Add :DMTitle string \"Stellar Blade\"", "-c", "Delete :Nested:List:0", plist.path,
    ], in: directory)
    #expect(edits.0 == 0, "\(edits.2)")
    var format = PropertyListSerialization.PropertyListFormat.xml
    let root = try PropertyListSerialization.propertyList(from: Data(contentsOf: plist), format: &format) as? [String: Any]
    #expect(format == .binary)
    #expect(root?["Count"] as? Int == 7)
    #expect(root?["DMTitle"] as? String == "Stellar Blade")
    #expect((root?["Nested"] as? [String: Any])?["List"] as? [String] == ["b"])
    #expect(try await run(PlistBuddyTool(), ["-c", "Add :Count integer 1", "Info.plist"], in: directory).0 != 0)
}

@Test func xattrClearsWithoutChangingFiles() async throws {
    let directory = try scratchDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    try Data("x".utf8).write(to: directory.appending(path: "DmIOS"))
    #expect(try await run(XattrTool(), ["-cr", "DmIOS"], in: directory).0 == 0)
    #expect(try await run(XattrTool(), ["-d", "com.apple.quarantine", "DmIOS"], in: directory).0 == 0)
    #expect(try await run(XattrTool(), ["-cr", "Missing"], in: directory).0 != 0)
    #expect(try await run(XattrTool(), ["-w", "a", "b", "DmIOS"], in: directory).0 != 0)
}
