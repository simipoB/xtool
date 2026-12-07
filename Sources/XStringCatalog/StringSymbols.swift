import Foundation

/// Generates `LocalizedStringResource` symbols for manually managed strings, matching
/// `xcstringstool generate-symbols --language swift` from Xcode 27.
public struct StringSymbolGenerator: Sendable {
    public var catalog: StringCatalog

    public init(catalog: StringCatalog) {
        self.catalog = catalog
    }

    struct Argument: Equatable {
        var number: Int
        /// The substitution name, used as the parameter label; nil for `_ argN`.
        var label: String?
        var type: String
        /// The specifier for the default value's interpolation, e.g. `%lld`; nil for strings.
        var specifier: String?

        var name: String { label ?? "arg\(number)" }
    }

    struct Symbol {
        var key: String
        var name: String
        var comment: String?
        var arguments: [Argument]
    }

    /// The generated source (empty when no string is eligible) and any errors; symbols for the
    /// other strings are still generated when some fail.
    public func generate() -> (source: String, errors: [StringCatalogDiagnostic]) {
        var errors: [StringCatalogDiagnostic] = []
        var symbols: [Symbol] = []
        let keys = catalog.strings.keys
            .filter { catalog.strings[$0]!.extractionState == "manual" }
            .sorted { $0.unicodeScalars.lexicographicallyPrecedes($1.unicodeScalars) }
        for key in keys {
            do {
                let entry = catalog.strings[key]!
                symbols.append(Symbol(
                    key: key, name: try Self.symbolName(for: key, path: catalog.path),
                    comment: entry.comment, arguments: try arguments(for: key, entry: entry)
                ))
            } catch let error as StringCatalogDiagnostic {
                errors.append(error)
            } catch {}
        }
        // Keys that map to the same name are all errors.
        var byName: [String: [String]] = [:]
        for symbol in symbols { byName[symbol.name, default: []].append(symbol.key) }
        symbols.removeAll { symbol in
            let clashing = byName[symbol.name]!
            guard clashing.count > 1 else { return false }
            let other = clashing.first { $0 != symbol.key }!
            errors.append(StringCatalogDiagnostic(
                path: catalog.path,
                message: "This string key would generate the same symbol as “\(other)”. Please change the key "
                    + "or disable symbol generation for this string.",
                context: "allLocales: \(symbol.key)"
            ))
            return true
        }
        return (symbols.isEmpty ? "" : render(symbols), errors)
    }

    // MARK: - Rendering

    private func render(_ symbols: [Symbol]) -> String {
        let table = catalog.table
        let file = "\(table).xcstrings"
        let availability = "@available(macOS 13, iOS 16, tvOS 16, watchOS 9, *)"
        var out = """
        // \n// GeneratedStringSymbols_\(table).swift
        // Auto-Generated symbols for localized strings defined in “\(file)”.
        // \n
        import Foundation

        #if SWIFT_PACKAGE
        private nonisolated let resourceBundle = Foundation.Bundle.module
        \(availability)
        private nonisolated let resourceBundleDescription = LocalizedStringResource.BundleDescription.atURL(resourceBundle.bundleURL)
        #else

        private class ResourceBundleClass {}
        \(availability)
        private nonisolated let resourceBundleDescription = LocalizedStringResource.BundleDescription.forClass(ResourceBundleClass.self)
        #endif

        \(availability)
        nonisolated extension LocalizedStringResource {

        """
        let namespaced = table != "Localizable"
        var indent = "    "
        if namespaced {
            out += "\(indent)/// Namespace for strings in file “\(file)”.\n"
            out += "\(indent)enum \(Self.typeName(table)) {\n"
            indent += "    "
        }
        out += symbols.map { member($0, indent: indent, file: file) }.joined(separator: "\n\n")
        out += "\n"
        if namespaced { out += "    }\n" }
        out += "}"
        return out
    }

    private func member(_ symbol: Symbol, indent: String, file: String) -> String {
        var out = "\(indent)/**\n"
        if let comment = symbol.comment, !comment.isEmpty {
            out += "\(indent) \(comment.replacingOccurrences(of: "*/", with: "* /"))\n"
            out += "\(indent) \n"
        }
        out += "\(indent) Localized string for key “\(symbol.key)” in table “\(file)”.\n"
        out += "\(indent) */\n"
        let literal = Self.stringLiteral(symbol.key)
        let tail = "table: \"\(catalog.table)\", bundle: resourceBundleDescription)"
        if symbol.arguments.isEmpty {
            out += "\(indent)static var \(symbol.name): LocalizedStringResource {\n"
            out += "\(indent)    LocalizedStringResource(\(literal), \(tail)\n"
        } else {
            let parameters = symbol.arguments.map { argument in
                (argument.label == nil ? "_ " : "") + "\(argument.name): \(argument.type)"
            }
            let defaultValue = symbol.arguments.map { argument in
                argument.specifier.map { "\\(\(argument.name), specifier: \"\($0)\")" } ?? "\\(\(argument.name))"
            }.joined()
            out += "\(indent)static func \(symbol.name)(\(parameters.joined(separator: ", "))) -> LocalizedStringResource {\n"
            out += "\(indent)    LocalizedStringResource(\(literal), defaultValue: \"\(defaultValue)\", \(tail)\n"
        }
        out += "\(indent)}"
        return out
    }

    static func stringLiteral(_ string: String) -> String {
        var out = "\""
        for scalar in string.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            case "\0": out += "\\0"
            default:
                if scalar.value < 0x20 {
                    out += "\\u{\(String(scalar.value, radix: 16))}"
                } else {
                    out.unicodeScalars.append(scalar)
                }
            }
        }
        return out + "\""
    }

    // MARK: - Names

    static let keywords: Set<String> = [
        "associatedtype", "class", "deinit", "enum", "extension", "fileprivate", "func", "import", "init", "inout",
        "internal", "let", "open", "operator", "private", "protocol", "public", "rethrows", "static", "struct",
        "subscript", "typealias", "var", "break", "case", "continue", "default", "defer", "do", "else",
        "fallthrough", "for", "guard", "if", "in", "repeat", "return", "switch", "where", "while", "as", "Any",
        "catch", "false", "is", "nil", "super", "Self", "throw", "throws", "true", "try", "await",
    ]
    /// Names that can't be used even with backticks.
    static let reserved: Set<String> = ["self", "Type", "Protocol"]

    static func symbolName(for key: String, path: String) throws -> String {
        func fail(_ message: String) -> StringCatalogDiagnostic {
            StringCatalogDiagnostic(path: path, message: message, context: "allLocales: \(key)")
        }
        let tooClose = "This key is too close to a reserved keyword in Swift. Please rename the key."
        if reserved.contains(key) { throw fail(tooClose) }
        if keywords.contains(key) { return "`\(key)`" }

        let tokens = words(strippingSpecifiers(key))
        guard !tokens.isEmpty else {
            throw fail("Unable to derive a symbol name from this key. It only contains characters that are invalid in Swift.")
        }
        let prefixed = key.hasPrefix("_") || tokens[0].first?.isNumber == true
        var name = prefixed ? "_" : ""
        for (index, token) in tokens.enumerated() {
            if index == 0, !prefixed {
                name += token.first?.isUppercase == true ? token.lowercased() : token
            } else {
                name += capitalized(token)
            }
        }
        if reserved.contains(name) { throw fail(tooClose) }
        return keywords.contains(name) ? "`\(name)`" : name
    }

    /// Upper-cases a word's first letter; a word in capitals is lower-cased first.
    private static func capitalized(_ word: String) -> String {
        let letters = word.filter(\.isLetter)
        var word = word
        if !letters.isEmpty, letters.allSatisfy(\.isUppercase) { word = word.lowercased() }
        guard let index = word.firstIndex(where: \.isLetter) else { return word }
        return word[..<index] + word[index].uppercased() + word[word.index(after: index)...]
    }

    /// Splits a key into words at characters that can't appear in an identifier. Symbols that
    /// Swift allows in identifiers (such as `$`, `™` or emoji) stay, as words of their own.
    static func words(_ string: String) -> [String] {
        var words: [String] = []
        var current = ""
        for character in string {
            if character.isLetter || character.isNumber {
                current.append(character)
                continue
            }
            if !current.isEmpty { words.append(current); current = "" }
            let keep = character == "$" || character.unicodeScalars.allSatisfy {
                $0.properties.generalCategory == .otherSymbol || $0.properties.isEmojiPresentation
                    || $0.properties.isVariationSelector || $0.properties.isJoinControl
            }
            if keep, !character.isWhitespace { words.append(String(character)) }
        }
        if !current.isEmpty { words.append(current) }
        return words
    }

    /// The key with its format specifiers (and `%%`) replaced by spaces.
    static func strippingSpecifiers(_ key: String) -> String {
        var out = ""
        let chars = Array(key)
        var i = 0
        let specifiers = FormatSpecifier.all(in: key)
        var next = 0
        while i < chars.count {
            if chars[i] == "%", i + 1 < chars.count, chars[i + 1] == "%" {
                out += " "
                i += 2
                continue
            }
            if chars[i] == "%", next < specifiers.count {
                // Skip to the end of this specifier: its conversion character.
                let spec = specifiers[next]
                let position = spec.position.map { "\($0)$" } ?? ""
                let written = Array("%" + position + spec.text.dropFirst())
                if i + written.count <= chars.count, Array(chars[i..<(i + written.count)]) == written {
                    out += " "
                    i += written.count
                    next += 1
                    continue
                }
            }
            out.append(chars[i])
            i += 1
        }
        return out
    }

    static func typeName(_ table: String) -> String {
        let tokens = words(table)
        let name = tokens.map(capitalized).joined()
        return name.first?.isNumber == true || name.isEmpty ? "_" + name : name
    }

    // MARK: - Arguments

    /// The text whose format specifiers become arguments: the source language's value, or the key.
    private func sourceText(_ node: StringCatalog.Node?) -> (String, [String: StringCatalog.Substitution])? {
        switch node {
        case .unit(let value, let substitutions)?:
            return (value, substitutions)
        case .variations(_, let cases)?:
            return sourceText(cases["other"] ?? cases.sorted { $0.key < $1.key }.first?.value)
        default:
            return nil
        }
    }

    func arguments(for key: String, entry: StringCatalog.Entry) throws -> [Argument] {
        let (text, substitutions) = sourceText(entry.localizations[catalog.sourceLanguage]) ?? (key, [:])
        var arguments: [Argument] = []
        var sequential = 0
        // Walk specifiers and %#@name@ tokens in order of appearance.
        var tokens: [(offset: Int, argument: () throws -> Argument?)] = []
        let chars = Array(text)
        var i = 0
        while i < chars.count {
            guard chars[i] == "%", i + 1 < chars.count else { i += 1; continue }
            if chars[i + 1] == "%" { i += 2; continue }
            var j = i + 1
            var digits = ""
            while j < chars.count, chars[j].isASCII, chars[j].isNumber { digits.append(chars[j]); j += 1 }
            var position: Int?
            if !digits.isEmpty, j < chars.count, chars[j] == "$" { position = Int(digits); j += 1 } else { j = i + 1 }
            if j + 1 < chars.count, chars[j] == "#", chars[j + 1] == "@",
               let end = chars[(j + 2)...].firstIndex(of: "@") {
                let name = String(chars[(j + 2)..<end])
                if let substitution = substitutions[name] {
                    tokens.append((i, {
                        sequential += 1
                        let number = substitution.argNum ?? position ?? sequential
                        let spec = "%" + substitution.formatSpecifier
                        return Argument(number: number, label: name, type: try self.swiftType(spec, key: key),
                                        specifier: substitution.formatSpecifier == "@" ? nil : spec)
                    }))
                }
                i = end + 1
                continue
            }
            i += 1
        }
        let specifiers = FormatSpecifier.all(in: text)
        // Pair specifiers with their offsets by scanning again (they appear in order).
        var searchFrom = text.startIndex
        for spec in specifiers {
            let written = "%" + (spec.position.map { "\($0)$" } ?? "") + spec.text.dropFirst()
            guard let range = text.range(of: written, range: searchFrom..<text.endIndex) else { continue }
            searchFrom = range.upperBound
            let offset = text.distance(from: text.startIndex, to: range.lowerBound)
            tokens.append((offset, {
                sequential += 1
                let number = spec.position ?? sequential
                return Argument(number: number, label: nil, type: try self.swiftType(written, key: key, type: spec.type),
                                specifier: spec.type == "@" ? nil : spec.text)
            }))
        }
        for token in tokens.sorted(by: { $0.offset < $1.offset }) {
            guard let argument = try token.argument() else { continue }
            if !arguments.contains(where: { $0.number == argument.number }) { arguments.append(argument) }
        }
        return arguments.sorted { $0.number < $1.number }
    }

    private func swiftType(_ written: String, key: String, type: String? = nil) throws -> String {
        let type = type ?? FormatSpecifier.all(in: written).first?.type ?? ""
        switch type {
        case "@": return "String"
        case "d": return "Int32"
        case "u": return "UInt32"
        case "ld", "lld": return "Int"
        case "lu", "llu": return "UInt"
        case "f": return "Float"
        case "lf", "g": return "Double"
        default:
            throw StringCatalogDiagnostic(
                path: catalog.path,
                message: "Unable to create a Swift type from the format specifier “\(written)”.",
                context: "allLocales: \(key)"
            )
        }
    }
}
