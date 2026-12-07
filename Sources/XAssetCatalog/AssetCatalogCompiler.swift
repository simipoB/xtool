import Foundation

/// A reimplementation of the parts of Apple's `actool` needed to build apps without macOS.
public struct AssetCatalogCompiler: Sendable {
    public struct Options: Sendable {
        /// SDK platform name, e.g. "iphoneos", "iphonesimulator", "macosx".
        public var platform = "iphoneos"
        public var minimumDeploymentTarget = ""
        /// actool --target-device values ("iphone", "ipad", "mac", ...). Empty means all.
        public var targetDevices: [String] = []
        public var appIcon: String?
        public var alternateAppIcons: [String] = []
        public var includeAllAppIcons = false
        public var accentColor: String?
        public var developmentRegion: String?

        public init() {}
    }

    public struct Diagnostic: Sendable {
        public enum Severity: Sendable { case notice, warning, error }
        public var severity: Severity
        public var message: String
        public var catalog: String?
        public var item: String?

        public init(severity: Severity, message: String, catalog: String?, item: String?) {
            self.severity = severity
            self.message = message
            self.catalog = catalog
            self.item = item
        }
    }

    public struct Result: Sendable {
        public var outputFiles: [String] = []
        public var infoPlist: [String: PlistValue] = [:]
        public var diagnostics: [Diagnostic] = []

        public init() {}
    }

    public var options: Options

    public init(options: Options) {
        self.options = options
    }

    // MARK: - Compile

    public func compile(catalogs: [URL], outputDirectory: URL) throws -> Result {
        var result = Result()
        let loaded = try catalogs.map(AssetCatalog.load)
        var writer = CARWriter()
        writer.platform = carPlatform
        writer.platformVersion = options.minimumDeploymentTarget
        var identifiers = IdentifierTable()
        var localizationIDs: [String: UInt16] = [:]
        var usedAppearances: Set<AssetCatalog.Appearance> = [.any]
        var seenKeys: Set<[CARAttribute: UInt16]> = []

        func diag(_ severity: Diagnostic.Severity, _ message: String, _ catalog: AssetCatalog, _ asset: AssetCatalog.Asset?) {
            result.diagnostics.append(Diagnostic(severity: severity, message: message,
                                                 catalog: catalog.url.path, item: asset?.relativePath))
        }

        func baseKey(_ traits: AssetCatalog.Traits, identifier: UInt16, part: CARPart) -> [CARAttribute: UInt16] {
            usedAppearances.insert(traits.appearance)
            var key: [CARAttribute: UInt16] = [
                .appearance: traits.appearance.id,
                .scale: UInt16(traits.scale),
                .idiom: Self.idiomID(traits.idiom),
                .subtype: UInt16(traits.subtype),
                .identifier: identifier,
                .element: carElement,
                .part: part.rawValue,
            ]
            if let locale = traits.locale, locale != options.developmentRegion {
                let id = localizationIDs[locale] ?? UInt16(localizationIDs.count + 1)
                localizationIDs[locale] = id
                key[.localization] = id
            }
            if let gamut = traits.displayGamut {
                key[.displayGamut] = gamut.lowercased() == "display-p3" ? 1 : 0
            }
            return key
        }

        func add(_ rendition: CARRendition, _ catalog: AssetCatalog, _ asset: AssetCatalog.Asset) {
            guard seenKeys.insert(rendition.key).inserted else {
                diag(.warning, "Ambiguous content: more than one entry matches the same traits; using the first.", catalog, asset)
                return
            }
            writer.renditions.append(rendition)
        }

        let appIconNames = Set([options.appIcon].compactMap { $0 } + options.alternateAppIcons)
        var iconSets: [(catalog: AssetCatalog, asset: AssetCatalog.Asset, entries: [AssetCatalog.IconEntry])] = []
        var colorNames: Set<String> = []

        for catalog in loaded {
            for asset in catalog.assets {
                switch asset.kind {
                case .image(let set):
                    var addedAny = false
                    for image in set.images where idiomIncluded(image.traits.idiom) {
                        let identifier = identifiers.id(for: asset.name)
                        do {
                            guard let rendition = try imageRendition(image, set: set, name: asset.name,
                                                                     key: baseKey(image.traits, identifier: identifier, part: .image))
                            else {
                                diag(.warning, "\(image.file.lastPathComponent): \(image.file.pathExtension.uppercased()) images can't be compiled by xtool's actool yet; use PNG or JPEG.", catalog, asset)
                                continue
                            }
                            add(rendition, catalog, asset)
                            addedAny = true
                        } catch {
                            diag(.error, "\(image.file.lastPathComponent): \(error)", catalog, asset)
                        }
                    }
                    if addedAny {
                        writer.facets.append(.init(name: asset.name, identifier: identifiers.id(for: asset.name), part: .image))
                    }
                case .color(let entries):
                    let identifier = identifiers.id(for: asset.name)
                    var addedAny = false
                    for entry in entries where idiomIncluded(entry.traits.idiom) {
                        var traits = entry.traits
                        traits.scale = 1
                        add(colorRendition(entry.color, name: asset.name,
                                           key: baseKey(traits, identifier: identifier, part: .color)), catalog, asset)
                        addedAny = true
                    }
                    if addedAny {
                        writer.facets.append(.init(name: asset.name, identifier: identifier, part: .color))
                        colorNames.insert(asset.name)
                    }
                case .data(let entries):
                    let identifier = identifiers.id(for: asset.name)
                    var addedAny = false
                    for entry in entries where idiomIncluded(entry.traits.idiom) {
                        guard let contents = FileManager.default.contents(atPath: entry.file.path) else {
                            diag(.error, "Missing file \(entry.file.lastPathComponent)", catalog, asset)
                            continue
                        }
                        var traits = entry.traits
                        traits.scale = 1
                        add(dataRendition(contents, uti: entry.uti,
                                          key: baseKey(traits, identifier: identifier, part: .image)), catalog, asset)
                        addedAny = true
                    }
                    if addedAny {
                        writer.facets.append(.init(name: asset.name, identifier: identifier, part: .image))
                    }
                case .appIcon(let entries):
                    let wanted = appIconNames.contains(asset.name) || options.includeAllAppIcons
                    if wanted { iconSets.append((catalog, asset, entries)) }
                case .unsupported(let ext):
                    diag(.warning, "'.\(ext)' assets are not supported by xtool's actool yet and were skipped.", catalog, asset)
                }
            }
        }

        // App icons
        let fm = FileManager.default
        try fm.createDirectory(at: outputDirectory, withIntermediateDirectories: true)
        var primaryIcons: [String: Any] = [:]
        var alternateIcons: [String: [String: Any]] = [:]
        var alternateIconsPad: [String: [String: Any]] = [:]
        if let primary = options.appIcon, !iconSets.contains(where: { $0.asset.name == primary }) {
            result.diagnostics.append(Diagnostic(
                severity: .error,
                message: "None of the input catalogs contained a matching stickers icon set, app icon set, or icon stack named  \"\(primary)\".",
                catalog: nil, item: nil))
        }
        for set in iconSets {
            do {
                let output = try compileIconSet(set.asset, entries: set.entries, identifiers: &identifiers,
                                                writer: &writer, outputDirectory: outputDirectory)
                result.outputFiles += output.files
                if set.asset.name == options.appIcon {
                    primaryIcons = output.plist
                } else {
                    if let phone = output.plist["CFBundleIcons"] as? [String: Any],
                       let icon = phone["CFBundlePrimaryIcon"] as? [String: Any] {
                        alternateIcons[set.asset.name] = icon
                    }
                    if let pad = output.plist["CFBundleIcons~ipad"] as? [String: Any],
                       let icon = pad["CFBundlePrimaryIcon"] as? [String: Any] {
                        alternateIconsPad[set.asset.name] = icon
                    }
                }
            } catch {
                diag(.error, "\(error)", set.catalog, set.asset)
            }
        }

        var plist: [String: Any] = primaryIcons
        if !alternateIcons.isEmpty {
            var icons = plist["CFBundleIcons"] as? [String: Any] ?? [:]
            icons["CFBundleAlternateIcons"] = alternateIcons
            plist["CFBundleIcons"] = icons
        }
        if !alternateIconsPad.isEmpty {
            var icons = plist["CFBundleIcons~ipad"] as? [String: Any] ?? [:]
            icons["CFBundleAlternateIcons"] = alternateIconsPad
            plist["CFBundleIcons~ipad"] = icons
        }
        if let accent = options.accentColor {
            if colorNames.contains(accent) {
                plist["NSAccentColorName"] = accent
            } else {
                result.diagnostics.append(Diagnostic(severity: .warning,
                    message: "Accent color '\(accent)' is not present in any asset catalogs.", catalog: nil, item: nil))
            }
        }
        if !localizationIDs.isEmpty {
            plist["CFBundleLocalizations"] = localizationIDs.keys.sorted()
        }
        result.infoPlist = plist.mapValues { PlistValue($0) }

        // Assets.car (actool always writes one when there's anything to store)
        if !writer.renditions.isEmpty {
            if writer.renditions.contains(where: { $0.key[.displayGamut] != nil }) {
                writer.keyFormat.insert(.displayGamut, at: writer.keyFormat.firstIndex(of: .dimension2)!)
            }
            writer.appearances = Dictionary(uniqueKeysWithValues: usedAppearances.map { ($0.rawValue, $0.id) })
            writer.localizations = localizationIDs
            let car = outputDirectory.appendingPathComponent("Assets.car")
            try writer.serialize().write(to: car)
            result.outputFiles.append(car.path)
        }
        result.outputFiles.sort()
        return result
    }

    private var carPlatform: String {
        switch options.platform {
        case "iphoneos", "iphonesimulator": "ios"
        case "appletvos", "appletvsimulator": "tvos"
        case "watchos", "watchsimulator": "watchos"
        case "xros", "xrsimulator": "xros"
        default: options.platform
        }
    }

    private var isMac: Bool { options.platform == "macosx" }

    static func idiomID(_ idiom: String) -> UInt16 {
        switch idiom {
        case "iphone": 1
        case "ipad": 2
        case "tv": 3
        case "car": 4
        case "watch": 5
        case "ios-marketing", "marketing": 6
        case "mac": 7
        case "vision": 8
        default: 0
        }
    }

    private func idiomIncluded(_ idiom: String) -> Bool {
        if idiom == "universal" { return true }
        let devices = options.targetDevices.isEmpty ? defaultDevices : options.targetDevices
        return devices.contains(idiom)
    }

    private var defaultDevices: [String] {
        switch carPlatform {
        case "ios": ["iphone", "ipad"]
        case "macosx": ["mac"]
        case "tvos": ["tv"]
        case "watchos": ["watch"]
        case "xros": ["vision"]
        default: []
        }
    }

    // MARK: - Renditions

    private func imageRendition(
        _ image: AssetCatalog.ImageEntry, set: AssetCatalog.ImageSet, name: String, key: [CARAttribute: UInt16]
    ) throws -> CARRendition? {
        guard let data = FileManager.default.contents(atPath: image.file.path) else {
            throw AssetCatalog.ParseError(description: "file not found")
        }
        let renderingFlags: UInt32 = switch set.renderingIntent {
        case .automatic: 2 << 3
        case .template: 1 << 3
        case .original: 3 << 3
        }
        let fileName = image.file.lastPathComponent
        switch image.file.pathExtension.lowercased() {
        case "png":
            let bitmap = try PNG.decode(data)
            return bitmapRendition(bitmap, name: fileName, scale: image.traits.scale, flags: renderingFlags,
                                   layout: CARLayout.image, key: key)
        case "jpg", "jpeg":
            guard let size = JPEG.size(of: data) else {
                throw AssetCatalog.ParseError(description: "could not read JPEG dimensions")
            }
            var header = CSIHeader(layout: CARLayout.image, name: fileName)
            header.flags = renderingFlags
            header.scale100 = UInt32(image.traits.scale * 100)
            header.pixelFormat = CARPixelFormat.jpeg
            var payload = Data()
            payload.appendFourCC("DWAR")
            payload.appendLE(UInt32(0))
            payload.appendLE(UInt32(data.count))
            payload.append(data)
            return CARRendition(key: key, header: header,
                                tlvs: geometryTLVs(width: size.width, height: size.height, bytesPerRow: nil),
                                payload: payload)
        default:
            return nil
        }
    }

    private func bitmapRendition(
        _ bitmap: RGBAImage, name: String, scale: Int, flags: UInt32, layout: UInt16, key: [CARAttribute: UInt16]
    ) -> CARRendition {
        var header = CSIHeader(layout: layout, name: name)
        header.flags = flags
        header.width = UInt32(bitmap.width)
        header.height = UInt32(bitmap.height)
        header.scale100 = UInt32(scale * 100)
        header.pixelFormat = CARPixelFormat.argb
        header.colorSpace = 1
        // CoreUI expects rows padded to 32 bytes (as actool writes them); chunked decoding
        // places chunks at row * bytesPerRow and garbles unpadded multi-chunk images.
        let rowBytes = bitmap.width * 4
        let bytesPerRow = (rowBytes + 31) & ~31
        var pixels = bitmap.premultipliedBGRA()
        if bytesPerRow != rowBytes {
            var padded = Data(capacity: bytesPerRow * bitmap.height)
            let pad = Data(count: bytesPerRow - rowBytes)
            for y in 0..<bitmap.height {
                padded.append(pixels[(y * rowBytes)..<((y + 1) * rowBytes)])
                padded.append(pad)
            }
            pixels = padded
        }
        // Rows compressed as LZFSE streams (LZVN blocks). CoreUI stops partway through large
        // LZVN-compressed chunks (around 400-800 KB of output), so keep chunks to 256 KB of pixels.
        let rowsPerChunk = max(1, (256 * 1024) / bytesPerRow)
        var chunks: [Data] = []
        var row = 0
        while row < bitmap.height {
            let rows = min(rowsPerChunk, bitmap.height - row)
            let slice = pixels[(row * bytesPerRow)..<((row + rows) * bytesPerRow)]
            let stream = LZVN.lzfseStream(Data(slice))
            var chunk = Data()
            chunk.appendFourCC("KCBC")
            chunk.appendLE(UInt32(0))
            chunk.appendLE(UInt32(0))
            chunk.appendLE(UInt32(rows))
            chunk.appendLE(UInt32(stream.count))
            chunk.append(stream)
            chunks.append(chunk)
            row += rows
        }
        var payload = Data()
        payload.appendFourCC("MLEC")
        payload.appendLE(UInt32(1 | (bitmap.isOpaque ? 2 : 0)))
        payload.appendLE(UInt32(4))  // lzfse
        payload.appendLE(UInt32(chunks.count))
        for chunk in chunks { payload.append(chunk) }
        return CARRendition(key: key, header: header,
                            tlvs: geometryTLVs(width: bitmap.width, height: bitmap.height, bytesPerRow: bytesPerRow),
                            payload: payload)
    }

    private func geometryTLVs(width: Int, height: Int, bytesPerRow: Int?) -> [(tag: UInt32, value: Data)] {
        var slices = Data()
        for v in [1, 0, 0, width, height] { slices.appendLE(UInt32(v)) }
        var metrics = Data()
        for v in [1, 0, 0, 0, 0, width, height] { metrics.appendLE(UInt32(v)) }
        var tlvs: [(tag: UInt32, value: Data)] = [
            (0x3E9, slices), (0x3EB, metrics), (0x3EC, blendData(opacity: 1)), (0x3EE, le32(1)),
        ]
        if let bytesPerRow { tlvs.append((0x3EF, le32(UInt32(bytesPerRow)))) }
        return tlvs
    }

    private func blendData(opacity: Float) -> Data {
        var d = Data()
        d.appendLE(UInt32(0))
        d.appendLE(opacity)
        return d
    }

    private func le32(_ v: UInt32) -> Data {
        var d = Data()
        d.appendLE(v)
        return d
    }

    private func colorRendition(_ color: AssetCatalog.ColorValue, name: String, key: [CARAttribute: UInt16]) -> CARRendition {
        var payload = Data()
        payload.appendFourCC("RLOC")
        payload.appendLE(UInt32(1))
        switch color {
        case .components(let space, let values):
            payload.appendLE(space.carID)
            payload.appendLE(UInt32(values.count))
            for v in values { payload.appendLE(v) }
        case .system(let systemName):
            let fallback = SystemColors.lightComponents[systemName] ?? [0, 0, 0, 1]
            payload.appendLE(UInt32(0x100 | 1))
            payload.appendLE(UInt32(4))
            for v in fallback { payload.appendLE(v) }
            payload.appendFourCC("RLOC")
            payload.appendLE(UInt32(1))
            payload.appendLE(UInt32(systemName.utf8.count))
            payload.append(contentsOf: Array(systemName.utf8))
        }
        return CARRendition(key: key, header: CSIHeader(layout: CARLayout.color, name: name),
                            tlvs: [(0x3EC, blendData(opacity: 0)), (0x3EE, le32(1))], payload: payload)
    }

    private func dataRendition(_ contents: Data, uti: String, key: [CARAttribute: UInt16]) -> CARRendition {
        var header = CSIHeader(layout: CARLayout.data, name: "CoreStructuredImage")
        header.scale100 = 100
        header.pixelFormat = CARPixelFormat.data
        var utiData = Data()
        let utiBytes = Array(uti.utf8) + [0]
        utiData.appendLE(UInt32(utiBytes.count))
        utiData.appendLE(UInt32(0))
        utiData.append(contentsOf: utiBytes)
        var payload = Data()
        payload.appendFourCC("DWAR")
        payload.appendLE(UInt32(0))
        payload.appendLE(UInt32(contents.count))
        payload.append(contents)
        return CARRendition(key: key, header: header,
                            tlvs: [(0x3EC, blendData(opacity: 1)), (0x3ED, utiData), (0x3EE, le32(1))],
                            payload: payload)
    }

    // MARK: - App icons

    private func compileIconSet(
        _ asset: AssetCatalog.Asset,
        entries: [AssetCatalog.IconEntry],
        identifiers: inout IdentifierTable,
        writer: inout CARWriter,
        outputDirectory: URL
    ) throws -> (files: [String], plist: [String: Any]) {
        let name = asset.name
        let usable = entries.filter { $0.appearance == nil && ["png", "jpg", "jpeg"].contains($0.file.pathExtension.lowercased()) }
        var decoded: [String: RGBAImage] = [:]
        func image(_ entry: AssetCatalog.IconEntry) throws -> RGBAImage {
            if let cached = decoded[entry.file.path] { return cached }
            guard let data = FileManager.default.contents(atPath: entry.file.path) else {
                throw AssetCatalog.ParseError(description: "\(name): missing \(entry.file.lastPathComponent)")
            }
            let bitmap = try PNG.decode(data)
            decoded[entry.file.path] = bitmap
            return bitmap
        }
        func pixelSize(_ entry: AssetCatalog.IconEntry) -> Double { (entry.size ?? 1024) * Double(entry.scale) }
        /// The best source for a device: an exact match if there is one, else the largest image.
        func source(idioms: [String], points: Double? = nil, scale: Int? = nil) -> AssetCatalog.IconEntry? {
            let candidates = usable.filter { idioms.contains($0.idiom) }
            if let points, let scale, let exact = candidates.first(where: { $0.size == points && $0.scale == scale }) {
                return exact
            }
            return candidates.max { pixelSize($0) < pixelSize($1) }
        }

        var files: [String] = []
        if isMac {
            guard let master = source(idioms: ["mac", "universal"]) ?? usable.max(by: { pixelSize($0) < pixelSize($1) }) else {
                throw AssetCatalog.ParseError(description: "\(name) has no usable macOS images")
            }
            let icns = outputDirectory.appendingPathComponent("\(name).icns")
            try ICNS.make(from: try image(master)).write(to: icns)
            files.append(icns.path)
            return (files, ["CFBundleIconFile": name, "CFBundleIconName": name])
        }

        let devices = options.targetDevices.isEmpty ? ["iphone", "ipad"] : options.targetDevices
        let identifier = identifiers.id(for: name)
        var plist: [String: Any] = [:]
        var addedFacet = false
        for (device, idiomID) in [("iphone", UInt16(1)), ("ipad", UInt16(2))] where devices.contains(device) {
            guard let master = source(idioms: [device, "universal", "ios-marketing"]),
                  let largest = Optional(try image(master)) else { continue }
            // CoreUI multi-size image set: one 1024pt-class entry pointing at icon index 1.
            var sism = Data()
            sism.appendFourCC("SISM")
            sism.appendLE(UInt32(1))
            sism.appendLE(UInt32(1))
            sism.appendLE(UInt32(largest.width))
            sism.appendLE(UInt32(largest.height))
            sism.appendLE(UInt32(1))
            writer.renditions.append(CARRendition(
                key: [.scale: 1, .idiom: idiomID, .identifier: identifier, .element: carElement,
                      .part: CARPart.multisizeImageSet.rawValue],
                header: CSIHeader(layout: CARLayout.multisizeImageSet, name: name),
                tlvs: [(0x3EC, blendData(opacity: 0)), (0x3EE, le32(1))],
                payload: sism))
            writer.renditions.append(bitmapRendition(
                largest, name: master.file.lastPathComponent, scale: 1, flags: 0, layout: CARLayout.image,
                key: [.scale: 1, .idiom: idiomID, .dimension2: 1, .identifier: identifier, .element: carElement,
                      .part: CARPart.iconImage.rawValue]))
            addedFacet = true

            // Loose PNGs for CFBundleIconFiles, as actool writes them for iOS 11+ targets.
            let (points, suffix) = device == "iphone" ? (60.0, "") : (76.0, "~ipad")
            let exact = source(idioms: [device], points: points, scale: 2)
            let bitmap = try exact.map(image) ?? largest
            let pixels = Int(points * 2)
            let loose = outputDirectory.appendingPathComponent("\(name)\(Int(points))x\(Int(points))@2x\(suffix).png")
            try PNG.encode(bitmap.resized(width: pixels, height: pixels)).write(to: loose)
            files.append(loose.path)
        }
        if addedFacet {
            writer.facets.append(.init(name: name, identifier: identifier, part: .iconImage))
        }
        if devices.contains("iphone") {
            plist["CFBundleIcons"] = ["CFBundlePrimaryIcon": [
                "CFBundleIconFiles": ["\(name)60x60"], "CFBundleIconName": name,
            ] as [String: Any]]
        }
        if devices.contains("ipad") {
            let iconFiles = devices.contains("iphone") ? ["\(name)60x60", "\(name)76x76"] : ["\(name)76x76"]
            plist["CFBundleIcons~ipad"] = ["CFBundlePrimaryIcon": [
                "CFBundleIconFiles": iconFiles, "CFBundleIconName": name,
            ] as [String: Any]]
        }
        return (files, plist)
    }
}

/// Assigns each asset name a stable, unique 16-bit identifier.
struct IdentifierTable {
    private var byName: [String: UInt16] = [:]
    private var used: Set<UInt16> = []

    mutating func id(for name: String) -> UInt16 {
        if let id = byName[name] { return id }
        var hash: UInt32 = 2_166_136_261
        for byte in name.utf8 { hash = (hash ^ UInt32(byte)) &* 16_777_619 }
        var candidate = UInt16(truncatingIfNeeded: hash ^ (hash >> 16))
        while candidate == 0 || used.contains(candidate) { candidate &+= 1 }
        used.insert(candidate)
        byName[name] = candidate
        return candidate
    }
}

/// A plist value that can cross concurrency domains.
public struct PlistValue: @unchecked Sendable {
    public let value: Any
    init(_ value: Any) { self.value = value }
}

enum JPEG {
    static func size(of data: Data) -> (width: Int, height: Int)? {
        let b = [UInt8](data)
        guard b.count > 4, b[0] == 0xFF, b[1] == 0xD8 else { return nil }
        var i = 2
        while i + 9 < b.count {
            guard b[i] == 0xFF else { i += 1; continue }
            let marker = b[i + 1]
            if marker == 0xD8 || marker == 0x01 || (0xD0...0xD7).contains(marker) { i += 2; continue }
            let length = Int(b[i + 2]) << 8 | Int(b[i + 3])
            if (0xC0...0xCF).contains(marker) && ![0xC4, 0xC8, 0xCC].contains(marker) {
                let height = Int(b[i + 5]) << 8 | Int(b[i + 6])
                let width = Int(b[i + 7]) << 8 | Int(b[i + 8])
                return (width, height)
            }
            i += 2 + length
        }
        return nil
    }
}

enum ICNS {
    /// Builds an .icns with PNG-encoded members from one large source image.
    static func make(from image: RGBAImage) throws -> Data {
        let members: [(String, Int)] = [
            ("icp4", 16), ("icp5", 32), ("icp6", 64), ("ic07", 128), ("ic08", 256), ("ic09", 512), ("ic10", 1024),
            ("ic11", 32), ("ic12", 64), ("ic13", 256), ("ic14", 512),
        ]
        var body = Data()
        for (type, pixels) in members where pixels <= max(image.width, 16) {
            let png = try PNG.encode(image.resized(width: pixels, height: pixels))
            body.appendFourCC(type)
            body.appendBE(UInt32(png.count + 8))
            body.append(png)
        }
        var out = Data()
        out.appendFourCC("icns")
        out.appendBE(UInt32(body.count + 8))
        out.append(body)
        return out
    }
}

enum SystemColors {
    /// Light-mode sRGB values used as the stored fallback for `reference` colors.
    static let lightComponents: [String: [Double]] = [
        "systemBlueColor": [0, 0.533, 1, 1],
        "systemRedColor": [1, 0.231, 0.188, 1],
        "systemGreenColor": [0.204, 0.78, 0.349, 1],
        "systemOrangeColor": [1, 0.584, 0, 1],
        "systemYellowColor": [1, 0.8, 0, 1],
        "systemPinkColor": [1, 0.176, 0.333, 1],
        "systemPurpleColor": [0.686, 0.322, 0.871, 1],
        "systemTealColor": [0.188, 0.69, 0.78, 1],
        "systemIndigoColor": [0.345, 0.337, 0.839, 1],
        "systemGrayColor": [0.557, 0.557, 0.576, 1],
        "labelColor": [0, 0, 0, 1],
        "secondaryLabelColor": [0.235, 0.235, 0.263, 0.6],
        "systemBackgroundColor": [1, 1, 1, 1],
        "secondarySystemBackgroundColor": [0.949, 0.949, 0.969, 1],
        "whiteColor": [1, 1, 1, 1],
        "blackColor": [0, 0, 0, 1],
        "clearColor": [0, 0, 0, 0],
    ]
}
