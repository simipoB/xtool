import Foundation
import Testing
@testable import XToolSupport

/// A 64-bit Mach-O object with one segment: a regular section, a zero-fill one and a debug one.
private func machObject(subsectionsViaSymbols: Bool) -> Data {
    var data = Data()
    func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) } }
    func u64(_ v: UInt64) { withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) } }
    func name(_ s: String) { data.append(contentsOf: Array(s.utf8) + Array(repeating: 0, count: 16 - s.utf8.count)) }
    let sections: [(String, String, UInt32)] = [("__blob", "__TEXT", 0), ("__bss", "__DATA", 0x1), ("__debug_line", "__DWARF", 0x0200_0000)]
    let commandSize = UInt32(72 + 80 * sections.count)
    u32(0xfeed_facf); u32(0x0100_000c); u32(0); u32(1)  // magic, arm64, subtype, MH_OBJECT
    u32(1); u32(commandSize); u32(subsectionsViaSymbols ? 0x2000 : 0); u32(0)
    u32(0x19); u32(commandSize); name("")
    u64(0); u64(0); u64(0); u64(0); u32(7); u32(7); u32(UInt32(sections.count)); u32(0)
    for (section, segment, flags) in sections {
        name(section); name(segment)
        u64(0); u64(0); u32(0); u32(0); u32(0); u32(0); u32(flags); u32(0); u32(0); u32(0)
    }
    return data
}

private func sectionFlags(_ data: Data) -> [UInt32] {
    (0..<3).map { index in
        data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 32 + 72 + index * 80 + 64, as: UInt32.self) }
    }
}

@Test func linkerMarksOnlyUnscatteredObjects() throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: "xtool-ld-test-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let plain = directory.appending(path: "embed.o")
    let scattered = directory.appending(path: "main.o")
    try machObject(subsectionsViaSymbols: false).write(to: plain)
    try machObject(subsectionsViaSymbols: true).write(to: scattered)
    try "main.o\nembed.o\n".write(to: directory.appending(path: "objects.list"), atomically: true, encoding: .utf8)

    #expect(LinkerTool.MachO.isUnscatteredObject(plain))
    #expect(!LinkerTool.MachO.isUnscatteredObject(scattered))

    let scratch = directory.appending(path: "scratch")
    // Without -dead_strip, nothing changes.
    #expect(try LinkerTool.keepingUnscatteredObjects(
        ["-o", "out/App", "main.o", "embed.o"], base: directory, scratch: scratch) == nil)

    let rewritten = try #require(try LinkerTool.keepingUnscatteredObjects(
        ["-dead_strip", "-o", "App.app/App", "-filelist", "objects.list,\(directory.path)", plain.path],
        base: directory, scratch: scratch))
    // Nothing is written beside the output (an app bundle's executable).
    #expect(!FileManager.default.fileExists(atPath: directory.appending(path: "App.app").path))
    #expect(rewritten.count == 1 && rewritten[0].hasPrefix("@"))
    let arguments = try LinkerTool.expandResponseFiles(rewritten, base: directory)
    let copies = arguments.filter { $0.hasSuffix("-embed.o") }
    #expect(copies.count == 1)
    for copy in copies {
        // The regular section is kept; zero-fill and debug sections are left alone.
        #expect(sectionFlags(try Data(contentsOf: URL(fileURLWithPath: copy))) == [0x1000_0000, 0x1, 0x0200_0000])
    }
    // The inputs themselves are untouched, and the file list now names the copy.
    #expect(sectionFlags(try Data(contentsOf: plain)) == [0, 0x1, 0x0200_0000])
    let listIndex = try #require(arguments.firstIndex(of: "-filelist"))
    let list = try String(contentsOfFile: arguments[listIndex + 1], encoding: .utf8)
    #expect(list.contains("-embed.o") && list.contains(directory.appending(path: "main.o").path))
}

@Test func linkerResponseFilesTokenizeLikeGNU() {
    #expect(LinkerTool.tokenize(#"-o "a b" 'c d' e\ f "g\"h" \#n -x"#) == ["-o", "a b", "c d", "e f", #"g"h"#, "-x"])
}
