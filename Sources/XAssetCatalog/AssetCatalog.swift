import Foundation

/// A parsed `.xcassets` folder.
public struct AssetCatalog: Sendable {
    public var url: URL
    public var assets: [Asset]

    public struct Asset: Sendable {
        public enum Kind: Sendable {
            case image(ImageSet)
            case color([ColorEntry])
            case data([DataEntry])
            case appIcon([IconEntry])
            case unsupported(String)
        }

        /// The lookup name, including namespace folders ("Icons/Star").
        public var name: String
        /// Path relative to the catalog root, e.g. "./Icons/Star.imageset".
        public var relativePath: String
        /// Namespace folders enclosing the asset, outermost first.
        public var namespaces: [String]
        public var directory: URL
        public var kind: Kind
    }

    /// The device/appearance traits an entry applies to.
    public struct Traits: Hashable, Sendable {
        public var idiom = "universal"
        public var scale = 1
        public var appearance = Appearance.any
        public var locale: String?
        public var displayGamut: String?
        public var subtype: Int = 0
    }

    public enum Appearance: String, Sendable, CaseIterable {
        case any = "UIAppearanceAny"
        case dark = "UIAppearanceDark"
        case highContrastAny = "UIAppearanceHighContrastAny"
        case highContrastDark = "UIAppearanceHighContrastDark"
        case light = "UIAppearanceLight"
        case highContrastLight = "UIAppearanceHighContrastLight"

        var id: UInt16 {
            switch self {
            case .any: 0
            case .dark: 1
            case .highContrastAny: 2
            case .highContrastDark: 3
            case .light: 4
            case .highContrastLight: 5
            }
        }
    }

    public struct ImageSet: Sendable {
        public enum RenderingIntent: Sendable { case automatic, template, original }
        public var images: [ImageEntry]
        public var renderingIntent: RenderingIntent
        /// `compression-type` from Contents.json ("lossless", "automatic", ...), if set.
        public var compression: String?
    }

    public struct ImageEntry: Sendable {
        public var file: URL
        public var traits: Traits
    }

    public struct ColorEntry: Sendable {
        public var traits: Traits
        public var color: ColorValue
    }

    public enum ColorValue: Sendable {
        /// Components in the given color space (RGBA, or white + alpha for gray spaces).
        case components(space: ColorSpace, values: [Double])
        case system(name: String)
    }

    public enum ColorSpace: String, Sendable {
        case sRGB = "srgb"
        case displayP3 = "display-p3"
        case grayGamma22 = "gray-gamma-22"
        case extendedSRGB = "extended-srgb"
        case extendedLinearSRGB = "extended-linear-srgb"
        case extendedGray = "extended-gray"

        var carID: UInt32 {
            switch self {
            case .sRGB: 1
            case .grayGamma22: 2
            case .displayP3: 3
            case .extendedSRGB: 4
            case .extendedLinearSRGB: 5
            case .extendedGray: 6
            }
        }

        var isGray: Bool { self == .grayGamma22 || self == .extendedGray }
    }

    public struct DataEntry: Sendable {
        public var file: URL
        public var traits: Traits
        public var uti: String
    }

    public struct IconEntry: Sendable {
        public var file: URL
        public var idiom: String
        public var platform: String?
        /// Point size, e.g. 60 for "60x60"; nil when unspecified.
        public var size: Double?
        public var scale: Int
        public var appearance: String?
    }

    public struct ParseError: Error, CustomStringConvertible {
        public var description: String
    }

    public static func load(_ url: URL) throws -> AssetCatalog {
        var assets: [Asset] = []
        try walk(url, root: url, namespaces: [], into: &assets)
        return AssetCatalog(url: url, assets: assets)
    }

    private static func walk(_ dir: URL, root: URL, namespaces: [String], into assets: inout [Asset]) throws {
        let fm = FileManager.default
        let children = try fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.isDirectoryKey])
            .filter { !$0.lastPathComponent.hasPrefix(".") }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        for child in children {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: child.path, isDirectory: &isDir), isDir.boolValue else { continue }
            let ext = child.pathExtension
            let base = child.deletingPathExtension().lastPathComponent
            let relative = "./" + child.path.dropFirst(root.path.count + 1)
            if ext.isEmpty {
                let json = try contents(of: child)
                let properties = json["properties"] as? [String: Any]
                let providesNamespace = properties?["provides-namespace"] as? Bool ?? false
                try walk(child, root: root, namespaces: providesNamespace ? namespaces + [base] : namespaces, into: &assets)
                continue
            }
            let name = (namespaces + [base]).joined(separator: "/")
            func asset(_ kind: Asset.Kind) -> Asset {
                Asset(name: name, relativePath: String(relative), namespaces: namespaces, directory: child, kind: kind)
            }
            switch ext {
            case "imageset":
                assets.append(asset(.image(try parseImageSet(child))))
            case "colorset":
                assets.append(asset(.color(try parseColorSet(child))))
            case "dataset":
                assets.append(asset(.data(try parseDataSet(child))))
            case "appiconset":
                assets.append(asset(.appIcon(try parseIconSet(child))))
            default:
                assets.append(asset(.unsupported(ext)))
            }
        }
    }

    static func contents(of dir: URL) throws -> [String: Any] {
        let file = dir.appendingPathComponent("Contents.json")
        guard let data = FileManager.default.contents(atPath: file.path) else { return [:] }
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ParseError(description: "\(file.path): expected a JSON object")
        }
        return json
    }

    static func traits(_ entry: [String: Any]) -> Traits {
        var traits = Traits()
        traits.idiom = entry["idiom"] as? String ?? "universal"
        if let scale = entry["scale"] as? String, let value = Int(scale.dropLast()) {
            traits.scale = value
        }
        traits.locale = entry["locale"] as? String
        traits.displayGamut = entry["display-gamut"] as? String
        var luminosity: String?
        var highContrast = false
        for appearance in entry["appearances"] as? [[String: Any]] ?? [] {
            switch appearance["appearance"] as? String {
            case "luminosity": luminosity = appearance["value"] as? String
            case "contrast": highContrast = (appearance["value"] as? String) == "high"
            default: break
            }
        }
        switch (luminosity, highContrast) {
        case ("dark", false): traits.appearance = .dark
        case ("dark", true): traits.appearance = .highContrastDark
        case ("light", false): traits.appearance = .light
        case ("light", true): traits.appearance = .highContrastLight
        case (_, true): traits.appearance = .highContrastAny
        default: traits.appearance = .any
        }
        return traits
    }

    private static func parseImageSet(_ dir: URL) throws -> ImageSet {
        let json = try contents(of: dir)
        let properties = json["properties"] as? [String: Any] ?? [:]
        let intent: ImageSet.RenderingIntent = switch properties["template-rendering-intent"] as? String {
        case "template": .template
        case "original": .original
        default: .automatic
        }
        let images = (json["images"] as? [[String: Any]] ?? []).compactMap { entry -> ImageEntry? in
            guard let filename = entry["filename"] as? String else { return nil }
            return ImageEntry(file: dir.appendingPathComponent(filename), traits: traits(entry))
        }
        return ImageSet(images: images, renderingIntent: intent,
                        compression: properties["compression-type"] as? String)
    }

    private static func parseColorSet(_ dir: URL) throws -> [ColorEntry] {
        let json = try contents(of: dir)
        return try (json["colors"] as? [[String: Any]] ?? []).compactMap { entry -> ColorEntry? in
            guard let color = entry["color"] as? [String: Any] else { return nil }
            let value: ColorValue
            if let reference = color["reference"] as? String {
                value = .system(name: reference)
            } else {
                let spaceName = color["color-space"] as? String ?? "srgb"
                guard let space = ColorSpace(rawValue: spaceName) else {
                    throw ParseError(description: "\(dir.path): unsupported color space '\(spaceName)'")
                }
                let comps = color["components"] as? [String: Any] ?? [:]
                let keys = space.isGray ? ["white", "alpha"] : ["red", "green", "blue", "alpha"]
                value = .components(space: space, values: keys.map { component(comps[$0], isAlpha: $0 == "alpha") })
            }
            return ColorEntry(traits: traits(entry), color: value)
        }
    }

    /// Xcode writes components as "0.500" (float), "128" (0-255) or "0x80" (0-255). Floats are
    /// stored by actool at single precision, so round-trip through Float to match it.
    static func component(_ raw: Any?, isAlpha: Bool) -> Double {
        if let number = raw as? NSNumber { return Double(Float(truncating: number)) }
        guard let string = (raw as? String)?.trimmingCharacters(in: .whitespaces), !string.isEmpty else {
            return isAlpha ? 1 : 0
        }
        if string.lowercased().hasPrefix("0x"), let value = Int(string.dropFirst(2), radix: 16) {
            return Double(value) / 255
        }
        if string.contains("."), let value = Float(string) { return Double(value) }
        if let value = Int(string) {
            // integers are the 8-bit form, except a bare 0/1 alpha
            return isAlpha && value <= 1 ? Double(value) : Double(value) / 255
        }
        return Double(Float(string) ?? 0)
    }

    private static func parseDataSet(_ dir: URL) throws -> [DataEntry] {
        let json = try contents(of: dir)
        return (json["data"] as? [[String: Any]] ?? []).compactMap { entry -> DataEntry? in
            guard let filename = entry["filename"] as? String else { return nil }
            return DataEntry(
                file: dir.appendingPathComponent(filename),
                traits: traits(entry),
                uti: entry["universal-type-identifier"] as? String ?? "public.data"
            )
        }
    }

    private static func parseIconSet(_ dir: URL) throws -> [IconEntry] {
        let json = try contents(of: dir)
        return (json["images"] as? [[String: Any]] ?? []).compactMap { entry -> IconEntry? in
            guard let filename = entry["filename"] as? String else { return nil }
            let size = (entry["size"] as? String)?.split(separator: "x").first.flatMap { Double($0) }
            let scale = (entry["scale"] as? String).flatMap { Int($0.dropLast()) } ?? 1
            let appearance = (entry["appearances"] as? [[String: Any]])?.first?["value"] as? String
            return IconEntry(
                file: dir.appendingPathComponent(filename),
                idiom: entry["idiom"] as? String ?? "universal",
                platform: entry["platform"] as? String,
                size: size,
                scale: scale,
                appearance: appearance
            )
        }
    }
}
