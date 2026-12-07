import Foundation
import Testing
@testable import XToolSupport

@Test func testXcodeVersionSettings() throws {
    func plist(_ version: String, _ build: String) -> Data {
        Data("""
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0"><dict>
        <key>CFBundleShortVersionString</key><string>\(version)</string>
        <key>ProductBuildVersion</key><string>\(build)</string>
        </dict></plist>
        """.utf8)
    }
    let xcode = try #require(XcodeVersion(versionPlist: plist("27.2", "27B52")))
    #expect(xcode.build == "27B52")
    #expect(xcode.actual == "2720")
    #expect(xcode.major == "2700")
    #expect(xcode.minor == "2720")
    let old = try #require(XcodeVersion(versionPlist: plist("9.4.1", "9F2000")))
    #expect(old.actual == "0941")
    #expect(old.major == "0900")
    #expect(old.minor == "0940")
    #expect(XcodeVersion(versionPlist: Data("junk".utf8)) == nil)
}
