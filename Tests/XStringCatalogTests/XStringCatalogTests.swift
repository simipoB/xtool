import Foundation
import Testing
@testable import XStringCatalog

@Suite struct FormatSpecifierTests {
    @Test func scansSpecifiers() {
        let specs = FormatSpecifier.all(in: "%@ has %lld of %2$.2f, %% and %#@files@ %5.1lf")
        #expect(specs.map(\.type) == ["@", "lld", "f", "lf"])
        #expect(specs[2].position == 2)
        #expect(specs[2].text == "%.2f")
    }
}

@Suite struct SymbolNameTests {
    // Expected names are what xcstringstool 27.2 generates.
    @Test(arguments: [
        ("Hello World", "helloWorld"), ("UPPER_SNAKE", "upperSnake"), ("2fa-code", "_2FaCode"), ("a  b__c", "aBC"),
        ("über café", "überCafé"), ("%@ likes %lld posts", "likesPosts"), ("price %.2f %%", "price"),
        ("myURLPath", "myURLPath"), ("URLPath", "urlpath"), ("HTTP error", "httpError"), ("iOS version", "iOSVersion"),
        ("ID", "id"), ("a.b", "aB"), ("ABCdef", "abcdef"), ("item_2_name", "item2Name"), ("Self", "`Self`"),
        ("init", "`init`"), ("type", "type"), ("emoji 🎉 party", "emoji🎉Party"), ("a%%b", "aB"),
        ("tab\tkey", "tabKey"), ("_private", "_Private"), ("__x__", "_X"), ("-dash", "dash"), ("1 2", "_12"),
        ("hello myURL", "helloMyURL"), ("a 2fa", "a2Fa"), ("a éCOLE", "aÉCOLE"), ("go_HOME now", "goHomeNow"),
        ("a+b", "aB"), ("a$b", "a$B"), ("x™y", "x™Y"), ("Int", "int"), ("await", "`await`"), ("Any", "`Any`"),
        ("quote \"q\" back\\slash", "quoteQBackSlash"),
    ])
    func names(key: String, expected: String) throws {
        #expect(try StringSymbolGenerator.symbolName(for: key, path: "x") == expected)
    }

    @Test(arguments: ["self", "Type", "Protocol", "%@", "%2$@"])
    func invalidKeys(key: String) {
        #expect(throws: StringCatalogDiagnostic.self) { try StringSymbolGenerator.symbolName(for: key, path: "x") }
    }
}

@Suite struct CompileTests {
    private func catalog(_ json: String) throws -> StringCatalog {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("T-\(UUID()).xcstrings")
        try Data(json.utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        return try StringCatalog(contentsOf: url)
    }

    @Test func pluralNeedsNumber() throws {
        let c = try catalog("""
        {"sourceLanguage":"en","strings":{"k":{"localizations":{"de":{"variations":{"plural":{
        "one":{"stringUnit":{"state":"translated","value":"eins"}},
        "other":{"stringUnit":{"state":"translated","value":"viele"}}}}}}}},"version":"1.0"}
        """)
        #expect(throws: StringCatalogCompiler.CompileErrors.self) { try StringCatalogCompiler(catalog: c).outputs() }
    }

    @Test func substitutionsArePositional() throws {
        let c = try catalog("""
        {"sourceLanguage":"en","strings":{"k":{"localizations":{"en":{
        "stringUnit":{"state":"translated","value":"%#@files@ in %2$@"},
        "substitutions":{"files":{"argNum":1,"formatSpecifier":"lld","variations":{"plural":{
        "one":{"stringUnit":{"state":"translated","value":"%arg file"}},
        "other":{"stringUnit":{"state":"translated","value":"%arg files"}}}}}}}}}},"version":"1.0"}
        """)
        let outputs = try StringCatalogCompiler(catalog: c).outputs()
        #expect(outputs.map(\.relativePath) == ["en.lproj/\(c.table).stringsdict"])
        let entry = try #require(outputs[0].contents["k"] as? [String: Any])
        #expect(entry["NSStringLocalizedFormatKey"] as? String == "%1$#@files@ in %2$@")
        let files = try #require(entry["files"] as? [String: Any])
        #expect(files["one"] as? String == "%1$lld file")
        #expect(files["NSStringFormatValueTypeKey"] as? String == "lld")
    }
}
