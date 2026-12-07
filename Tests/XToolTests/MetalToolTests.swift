import Foundation
import Testing
@testable import XToolSupport

@Test func metalDropsWineRenameNoiseOnlyOnSuccess() {
    // As metal.exe under Wine writes it: \r\n line endings.
    let noise = #"Rename failed: Z:\tmp\k-af63c2c5.air.tmp (exists) -> Z:\tmp\k.air (exists): invalid argument"#
    let warning = "k.metal:3:1: warning: unused variable 'x'\r\n"
    let stderr = Data("\(noise)\r\n\(warning)\(noise)\r\n".utf8)
    guard case .result(_, _, let kept) = MetalTool.withoutWineRenameNoise(.result(status: .exit(0), stdout: Data(), stderr: stderr)) else {
        Issue.record("Expected a result")
        return
    }
    #expect(String(decoding: kept, as: UTF8.self) == warning)
    guard case .result(_, _, let failed) = MetalTool.withoutWineRenameNoise(.result(status: .exit(1), stdout: Data(), stderr: stderr)) else {
        Issue.record("Expected a result")
        return
    }
    #expect(failed == stderr)
}
