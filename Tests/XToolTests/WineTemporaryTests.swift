import Foundation
import Testing
@testable import XToolSupport

#if !os(macOS)
@Test func wineSeesLinuxFoldersThroughZ() {
    #expect(MetalToolchainManager.windowsPath(URL(fileURLWithPath: "/tmp/xtool-wine-1")) == #"Z:\tmp\xtool-wine-1"#)
}
#endif
