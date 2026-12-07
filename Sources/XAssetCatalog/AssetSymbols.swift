import Foundation

/// Generates GeneratedAssetSymbols.swift / .h / -Index.plist the way Xcode's actool does.
public struct AssetSymbolGenerator: Sendable {
    public var catalogs: [URL]
    public var bundleIdentifier: String

    public init(catalogs: [URL], bundleIdentifier: String) {
        self.catalogs = catalogs
        self.bundleIdentifier = bundleIdentifier
    }

    struct Symbol {
        var name: String
        var namespaces: [String]
        var catalog: String
        var relativePath: String
        var swiftName: String
        var objcName: String
    }

    private func symbols() throws -> (colors: [Symbol], images: [Symbol]) {
        var colors: [Symbol] = []
        var images: [Symbol] = []
        for url in catalogs {
            let catalog = try AssetCatalog.load(url)
            for asset in catalog.assets {
                let base = asset.name.split(separator: "/").last.map(String.init) ?? asset.name
                switch asset.kind {
                case .color:
                    colors.append(Symbol(
                        name: asset.name, namespaces: asset.namespaces, catalog: url.path, relativePath: asset.relativePath,
                        swiftName: Self.swiftIdentifier(base, droppingSuffix: "Color"),
                        objcName: "ACColorName" + Self.objcIdentifier(asset.name)))
                case .image:
                    images.append(Symbol(
                        name: asset.name, namespaces: asset.namespaces, catalog: url.path, relativePath: asset.relativePath,
                        swiftName: Self.swiftIdentifier(base, droppingSuffix: "Image"),
                        objcName: "ACImageName" + Self.objcIdentifier(asset.name)))
                default:
                    break
                }
            }
        }
        return (colors, images)
    }

    public func write(swift: URL?, objc: URL?, index: URL?) throws {
        let (colors, images) = try symbols()
        if let swift { try swiftSource(colors: colors, images: images).write(to: swift, atomically: true, encoding: .utf8) }
        if let objc { try objcHeader(colors: colors, images: images).write(to: objc, atomically: true, encoding: .utf8) }
        if let index {
            func entries(_ list: [Symbol]) -> [[String: String]] {
                list.map { [
                    "catalogPath": $0.catalog, "objcSymbol": $0.objcName,
                    "relativePath": $0.relativePath, "swiftSymbol": $0.swiftName,
                ] }
            }
            let plist: [String: Any] = ["colors": entries(colors), "images": entries(images), "symbols": [Any]()]
            try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0).write(to: index)
        }
    }

    // MARK: - Naming

    static let swiftKeywords: Set<String> = [
        "associatedtype", "class", "deinit", "enum", "extension", "fileprivate", "func", "import", "init", "inout",
        "internal", "let", "open", "operator", "private", "protocol", "public", "rethrows", "static", "struct",
        "subscript", "typealias", "var", "break", "case", "continue", "default", "defer", "do", "else",
        "fallthrough", "for", "guard", "if", "in", "repeat", "return", "switch", "where", "while", "as", "Any",
        "catch", "false", "is", "nil", "super", "self", "Self", "throw", "throws", "true", "try",
    ]

    static func words(_ name: String) -> [String] {
        var words: [String] = []
        var current = ""
        let chars = Array(name)
        for (i, c) in chars.enumerated() {
            guard c.isLetter || c.isNumber else {
                if !current.isEmpty { words.append(current); current = "" }
                continue
            }
            if !current.isEmpty, let last = current.last {
                let next = i + 1 < chars.count ? chars[i + 1] : nil
                let lowerToUpper = last.isLowercase && c.isUppercase
                let acronymEnd = last.isUppercase && c.isUppercase && (next?.isLowercase ?? false)
                let digitBoundary = last.isNumber != c.isNumber && !c.isNumber && last.isNumber
                if lowerToUpper || acronymEnd || digitBoundary {
                    words.append(current)
                    current = ""
                }
            }
            current.append(c)
        }
        if !current.isEmpty { words.append(current) }
        return words
    }

    static func swiftIdentifier(_ name: String, droppingSuffix suffix: String) -> String {
        var parts = words(name)
        if parts.count > 1, parts.last?.lowercased() == suffix.lowercased() { parts.removeLast() }
        guard let first = parts.first else { return "_" }
        var identifier = first.lowercased() + parts.dropFirst().map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined()
        if identifier.first?.isNumber == true { identifier = "_" + identifier }
        return swiftKeywords.contains(identifier) ? "`\(identifier)`" : identifier
    }

    static func typeIdentifier(_ name: String) -> String {
        let parts = words(name)
        var identifier = parts.map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined()
        if identifier.isEmpty || identifier.first?.isNumber == true { identifier = "_" + identifier }
        return identifier
    }

    static func objcIdentifier(_ name: String) -> String {
        words(name).map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined()
    }

    // MARK: - Swift

    private static let availability = "@available(iOS 17.0, macOS 14.0, tvOS 17.0, watchOS 10.0, *)"

    /// Renders symbols nested by namespace folder. `member` renders one leaf at an indent.
    private func nested(_ symbols: [Symbol], indent: String, member: (Symbol, String) -> String) -> String {
        var out = ""
        // Group by first namespace level, keeping the overall order by name.
        var groups: [(String?, [Symbol])] = []
        for symbol in symbols.sorted(by: { $0.name < $1.name }) {
            let key = symbol.namespaces.first
            if key != nil, let index = groups.firstIndex(where: { $0.0 == key }) {
                groups[index].1.append(symbol)
            } else {
                groups.append((key, [symbol]))
            }
        }
        for (namespace, members) in groups {
            if let namespace {
                out += "\(indent)/// The \"\(members[0].namespacePrefix(through: namespace))\" asset catalog resource namespace.\n"
                out += "\(indent)enum \(Self.typeIdentifier(namespace)) {\n\n"
                let inner = members.map { s -> Symbol in
                    var s = s
                    s.namespaces.removeFirst()
                    return s
                }
                out += nested(inner, indent: indent + "    ", member: member)
                out += "\(indent)}\n\n"
            } else {
                for symbol in members { out += member(symbol, indent) }
            }
        }
        return out
    }

    private func path(_ symbol: Symbol, original: [Symbol]) -> String {
        // the dotted path from the root type, e.g. ".Icons.star"
        let full = original.first { $0.name == symbol.name }!
        return "." + (full.namespaces.map(Self.typeIdentifier) + [full.swiftName]).joined(separator: ".")
    }

    func swiftSource(colors: [Symbol], images: [Symbol]) -> String {
        var out = """
        import Foundation
        #if canImport(AppKit)
        import AppKit
        #endif
        #if canImport(UIKit)
        import UIKit
        #endif
        #if canImport(SwiftUI)
        import SwiftUI
        #endif
        #if canImport(DeveloperToolsSupport)
        import DeveloperToolsSupport
        #endif

        #if SWIFT_PACKAGE
        private let resourceBundle = Foundation.Bundle.module
        #else
        private class ResourceBundleClass {}
        private let resourceBundle = Foundation.Bundle(for: ResourceBundleClass.self)
        #endif


        """

        func resourceSection(_ list: [Symbol], kind: String, type: String) -> String {
            var s = "// MARK: - \(kind) Symbols -\n\n\(Self.availability)\nextension DeveloperToolsSupport.\(type) {\n\n"
            s += nested(list, indent: "    ") { symbol, indent in
                "\(indent)/// The \"\(symbol.name)\" asset catalog \(kind.lowercased()) resource.\n"
                    + "\(indent)static let \(symbol.swiftName) = DeveloperToolsSupport.\(type)(name: \"\(symbol.name)\", bundle: resourceBundle)\n\n"
            }
            return s + "}\n\n"
        }

        func platformExtension(
            _ list: [Symbol], kind: String, header: String, type: String, guardCondition: String
        ) -> String {
            var s = header + "extension \(type) {\n\n"
            s += nested(list, indent: "    ") { symbol, indent in
                "\(indent)/// The \"\(symbol.name)\" asset catalog \(kind).\n"
                    + "\(indent)static var \(symbol.swiftName): \(type) {\n"
                    + "#if \(guardCondition)\n"
                    + "\(indent)    .init(resource: \(path(symbol, original: list)))\n"
                    + "#else\n"
                    + "\(indent)    .init()\n"
                    + "#endif\n"
                    + "\(indent)}\n\n"
            }
            return s + "}\n#endif\n\n"
        }

        let appKitHeader = "#if canImport(AppKit)\n@available(macOS 14.0, *)\n@available(macCatalyst, unavailable)\n"
        let uiKitHeader = "#if canImport(UIKit)\n@available(iOS 17.0, tvOS 17.0, *)\n@available(watchOS, unavailable)\n"

        if !colors.isEmpty { out += resourceSection(colors, kind: "Color", type: "ColorResource") }
        if !images.isEmpty { out += resourceSection(images, kind: "Image", type: "ImageResource") }

        if !colors.isEmpty {
            out += "// MARK: - Color Symbol Extensions -\n\n"
            out += platformExtension(colors, kind: "color", header: appKitHeader, type: "AppKit.NSColor",
                                     guardCondition: "!targetEnvironment(macCatalyst)")
            out += platformExtension(colors, kind: "color", header: uiKitHeader, type: "UIKit.UIColor",
                                     guardCondition: "!os(watchOS)")
            out += "#if canImport(SwiftUI)\n\(Self.availability)\nextension SwiftUI.Color {\n\n"
            out += nested(colors, indent: "    ") { symbol, indent in
                "\(indent)/// The \"\(symbol.name)\" asset catalog color.\n"
                    + "\(indent)static var \(symbol.swiftName): SwiftUI.Color { .init(\(path(symbol, original: colors))) }\n\n"
            }
            out += "}\n\n\(Self.availability)\nextension SwiftUI.ShapeStyle where Self == SwiftUI.Color {\n\n"
            out += nested(colors, indent: "    ") { symbol, indent in
                "\(indent)/// The \"\(symbol.name)\" asset catalog color.\n"
                    + "\(indent)static var \(symbol.swiftName): SwiftUI.Color { .init(\(path(symbol, original: colors))) }\n\n"
            }
            out += "}\n#endif\n\n"
        }

        if !images.isEmpty {
            out += "// MARK: - Image Symbol Extensions -\n\n"
            out += platformExtension(images, kind: "image", header: appKitHeader, type: "AppKit.NSImage",
                                     guardCondition: "!targetEnvironment(macCatalyst)")
            out += platformExtension(images, kind: "image", header: uiKitHeader, type: "UIKit.UIImage",
                                     guardCondition: "!os(watchOS)")
        }
        if !colors.isEmpty || !images.isEmpty {
            out += "// MARK: - Thinnable Asset Support -\n\n"
            if !colors.isEmpty { out += Self.thinnableColorSupport + "\n" }
            if !images.isEmpty { out += Self.thinnableImageSupport + "\n" }
        }
        return out
    }

    private static let thinnableColorSupport = #"""
@available(iOS 17.0, macOS 14.0, tvOS 17.0, watchOS 10.0, *)
@available(watchOS, unavailable)
extension DeveloperToolsSupport.ColorResource {

    private init?(thinnableName: Swift.String, bundle: Foundation.Bundle) {
#if canImport(AppKit) && os(macOS)
        if AppKit.NSColor(named: NSColor.Name(thinnableName), bundle: bundle) != nil {
            self.init(name: thinnableName, bundle: bundle)
        } else {
            return nil
        }
#elseif canImport(UIKit) && !os(watchOS)
        if UIKit.UIColor(named: thinnableName, in: bundle, compatibleWith: nil) != nil {
            self.init(name: thinnableName, bundle: bundle)
        } else {
            return nil
        }
#else
        return nil
#endif
    }

}

#if canImport(AppKit)
@available(macOS 14.0, *)
@available(macCatalyst, unavailable)
extension AppKit.NSColor {

    private convenience init?(thinnableResource: DeveloperToolsSupport.ColorResource?) {
#if !targetEnvironment(macCatalyst)
        if let resource = thinnableResource {
            self.init(resource: resource)
        } else {
            return nil
        }
#else
        return nil
#endif
    }

}
#endif

#if canImport(UIKit)
@available(iOS 17.0, tvOS 17.0, *)
@available(watchOS, unavailable)
extension UIKit.UIColor {

    private convenience init?(thinnableResource: DeveloperToolsSupport.ColorResource?) {
#if !os(watchOS)
        if let resource = thinnableResource {
            self.init(resource: resource)
        } else {
            return nil
        }
#else
        return nil
#endif
    }

}
#endif

#if canImport(SwiftUI)
@available(iOS 17.0, macOS 14.0, tvOS 17.0, watchOS 10.0, *)
extension SwiftUI.Color {

    private init?(thinnableResource: DeveloperToolsSupport.ColorResource?) {
        if let resource = thinnableResource {
            self.init(resource)
        } else {
            return nil
        }
    }

}

@available(iOS 17.0, macOS 14.0, tvOS 17.0, watchOS 10.0, *)
extension SwiftUI.ShapeStyle where Self == SwiftUI.Color {

    private init?(thinnableResource: DeveloperToolsSupport.ColorResource?) {
        if let resource = thinnableResource {
            self.init(resource)
        } else {
            return nil
        }
    }

}
#endif

"""#

    private static let thinnableImageSupport = #"""
@available(iOS 17.0, macOS 14.0, tvOS 17.0, watchOS 10.0, *)
@available(watchOS, unavailable)
extension DeveloperToolsSupport.ImageResource {

    private init?(thinnableName: Swift.String, bundle: Foundation.Bundle) {
#if canImport(AppKit) && os(macOS)
        if bundle.image(forResource: NSImage.Name(thinnableName)) != nil {
            self.init(name: thinnableName, bundle: bundle)
        } else {
            return nil
        }
#elseif canImport(UIKit) && !os(watchOS)
        if UIKit.UIImage(named: thinnableName, in: bundle, compatibleWith: nil) != nil {
            self.init(name: thinnableName, bundle: bundle)
        } else {
            return nil
        }
#else
        return nil
#endif
    }

}

#if canImport(AppKit)
@available(macOS 14.0, *)
@available(macCatalyst, unavailable)
extension AppKit.NSImage {

    private convenience init?(thinnableResource: DeveloperToolsSupport.ImageResource?) {
#if !targetEnvironment(macCatalyst)
        if let resource = thinnableResource {
            self.init(resource: resource)
        } else {
            return nil
        }
#else
        return nil
#endif
    }

}
#endif

#if canImport(UIKit)
@available(iOS 17.0, tvOS 17.0, *)
@available(watchOS, unavailable)
extension UIKit.UIImage {

    private convenience init?(thinnableResource: DeveloperToolsSupport.ImageResource?) {
#if !os(watchOS)
        if let resource = thinnableResource {
            self.init(resource: resource)
        } else {
            return nil
        }
#else
        return nil
#endif
    }

}
#endif

"""#

    // MARK: - Objective-C

    func objcHeader(colors: [Symbol], images: [Symbol]) -> String {
        var out = """
        #import <Foundation/Foundation.h>

        #if __has_attribute(swift_private)
        #define AC_SWIFT_PRIVATE __attribute__((swift_private))
        #else
        #define AC_SWIFT_PRIVATE
        #endif

        /// The resource bundle ID.
        static NSString * const ACBundleID AC_SWIFT_PRIVATE = @"\(bundleIdentifier)";


        """
        for (list, kind) in [(colors, "color"), (images, "image")] {
            let ordered = list.sorted { ($0.namespaces.count, $0.name) < ($1.namespaces.count, $1.name) }
            for symbol in ordered {
                out += "/// The \"\(symbol.name)\" asset catalog \(kind) resource.\n"
                out += "static NSString * const \(symbol.objcName) AC_SWIFT_PRIVATE = @\"\(symbol.name)\";\n\n"
            }
        }
        return out + "#undef AC_SWIFT_PRIVATE\n"
    }
}

extension AssetSymbolGenerator.Symbol {
    func namespacePrefix(through namespace: String) -> String {
        let parts = name.split(separator: "/").map(String.init)
        guard let index = parts.firstIndex(of: namespace) else { return namespace }
        return parts[...index].joined(separator: "/")
    }
}
