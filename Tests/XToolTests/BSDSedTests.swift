import Testing
@testable import XToolSupport

@Test func bsdSedInPlaceBecomesGNU() {
    // As build scripts written for a Mac call it.
    #expect(BSDSed.gnuArguments(["-i", "", "s/a/b/", "f"]) == ["-i", "s/a/b/", "f"])
    #expect(BSDSed.gnuArguments(["-i", ".bak", "-e", "s/a/b/", "f"]) == ["-i.bak", "-e", "s/a/b/", "f"])
    // GNU-style calls are left as they are.
    #expect(BSDSed.gnuArguments(["-i", "s/a/b/", "f"]) == ["-i", "s/a/b/", "f"])
    #expect(BSDSed.gnuArguments(["-i.bak", "s/a/b/", "f"]) == ["-i.bak", "s/a/b/", "f"])
    #expect(BSDSed.gnuArguments(["-n", "p", "f"]) == ["-n", "p", "f"])
    #expect(BSDSed.gnuArguments(["-i"]) == ["-i"])
}
