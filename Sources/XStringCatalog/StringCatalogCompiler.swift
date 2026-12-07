import Foundation

/// Compiles a String Catalog into `.strings` and `.stringsdict` files per language, like
/// `xcstringstool compile`.
public struct StringCatalogCompiler: Sendable {
    public struct Output: @unchecked Sendable {
        /// The path relative to the output directory, e.g. `de.lproj/Localizable.strings`.
        public var relativePath: String
        /// A property list dictionary of strings and nested dictionaries.
        public var contents: [String: Any]
    }

    public var catalog: StringCatalog
    /// Languages to compile; nil compiles every language in the catalog.
    public var languages: Set<String>?

    public init(catalog: StringCatalog, languages: Set<String>? = nil) {
        self.catalog = catalog
        self.languages = languages
    }

    private static let pluralOrder = ["zero", "one", "two", "few", "many", "other"]

    /// The files a compilation produces, in a stable order, or the catalog's errors.
    public func outputs() throws(CompileErrors) -> [Output] {
        var errors: [StringCatalogDiagnostic] = []
        var strings: [String: [String: String]] = [:]
        var stringsdict: [String: [String: [String: Any]]] = [:]
        for key in catalog.strings.keys.sorted() {
            let entry = catalog.strings[key]!
            for (language, node) in entry.localizations {
                if let languages, !languages.contains(language) { continue }
                if !entry.shouldTranslate, language != catalog.sourceLanguage { continue }
                do {
                    switch node {
                    case .empty:
                        continue
                    case .unit(let value, let substitutions) where substitutions.isEmpty:
                        strings[language, default: [:]][key] = value
                    case .variations(kind: "device", let cases):
                        var devices: [String: Any] = [:]
                        for (device, caseNode) in cases {
                            if device == "other", case .unit(let value, let subs) = caseNode, subs.isEmpty {
                                strings[language, default: [:]][key] = value
                            } else if let converted = try convert(caseNode, key: key, language: language, path: "device.\(device)") {
                                devices[device] = converted
                            }
                        }
                        if !devices.isEmpty {
                            stringsdict[language, default: [:]][key] = ["NSStringDeviceSpecificRuleType": devices]
                        }
                    default:
                        if let converted = try convert(node, key: key, language: language, path: nil) as? [String: Any] {
                            stringsdict[language, default: [:]][key] = converted
                        }
                    }
                } catch let error as StringCatalogDiagnostic {
                    errors.append(error)
                } catch {}
            }
        }
        guard errors.isEmpty else { throw CompileErrors(errors: errors) }
        var outputs: [Output] = []
        for language in Set(strings.keys).union(stringsdict.keys).sorted() {
            if let table = strings[language], !table.isEmpty {
                outputs.append(Output(relativePath: "\(language).lproj/\(catalog.table).strings", contents: table))
            }
            if let table = stringsdict[language], !table.isEmpty {
                outputs.append(Output(relativePath: "\(language).lproj/\(catalog.table).stringsdict",
                                      contents: table))
            }
        }
        return outputs
    }

    public struct CompileErrors: Error, Sendable {
        public var errors: [StringCatalogDiagnostic]
    }

    /// A stringsdict value for a node: a plain string, or a dictionary with a format key.
    private func convert(_ node: StringCatalog.Node, key: String, language: String, path: String?) throws -> Any? {
        switch node {
        case .empty:
            return nil
        case .unit(let value, let substitutions) where substitutions.isEmpty:
            return value
        case .unit(let value, let substitutions):
            var formatKey = value
            var result: [String: Any] = [:]
            for name in substitutions.keys.sorted() {
                let substitution = substitutions[name]!
                let spec = substitution.formatSpecifier
                let argument = substitution.argNum.map { "%\($0)$\(spec)" } ?? "%\(spec)"
                if let argNum = substitution.argNum {
                    formatKey = formatKey.replacingOccurrences(of: "%#@\(name)@", with: "%\(argNum)$#@\(name)@")
                }
                guard case .variations(kind: "plural", let cases) = substitution.node else { continue }
                var plural = pluralHeader(type: spec)
                for (form, caseNode) in cases {
                    if case .unit(let text, _) = caseNode {
                        plural[form] = text.replacingOccurrences(of: "%arg", with: argument)
                    }
                }
                result[name] = plural
            }
            result["NSStringLocalizedFormatKey"] = formatKey
            return result
        case .variations(kind: "plural", let cases):
            var texts: [(String, String)] = []
            for form in Self.pluralOrder + cases.keys.filter({ !Self.pluralOrder.contains($0) }).sorted() {
                if case .unit(let text, _)? = cases[form] { texts.append((form, text)) }
            }
            guard let type = texts.lazy.compactMap({ FormatSpecifier.all(in: $0.1).first?.type }).first else {
                throw StringCatalogDiagnostic(
                    path: catalog.path,
                    message: "Plural variation requires referencing the number in the string. To maintain "
                        + "grammatical correctness for strings that do not reference the number of items, use "
                        + "separate top-level strings for one and greater than one.",
                    context: "\(language): \(key)" + (path.map { "|==|\($0)" } ?? "")
                )
            }
            var plural = pluralHeader(type: type)
            for (form, text) in texts { plural[form] = text }
            return ["NSStringLocalizedFormatKey": "%#@value@", "value": plural]
        case .variations:
            // Other variation kinds (and device variations nested elsewhere) have no stringsdict form here.
            return nil
        }
    }

    private func pluralHeader(type: String) -> [String: Any] {
        ["NSStringFormatSpecTypeKey": "NSStringPluralRuleType", "NSStringFormatValueTypeKey": type]
    }
}
