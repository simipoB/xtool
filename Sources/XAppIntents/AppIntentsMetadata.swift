import Foundation

/// Builds App Intents metadata (`Metadata.appintents/extract.actionsdata`) from the compiler's
/// `.swiftconstvalues` files, as Xcode's `appintentsmetadataprocessor` does with
/// `--compile-time-extraction`.
///
/// Field values and tables were worked out by comparing its output on reference projects
/// (Xcode 27.2, tools 27B52). Xcode writes some arrays and dictionaries in hash order, so its
/// own output isn't byte-stable; ours uses a fixed order.
public struct AppIntentsMetadataExtractor {
    public struct Output {
        /// `extract.actionsdata`.
        public var actionsData: Data
        /// `version.json`.
        public var versionData: Data
        /// The `ExtractedAppShortcutsMetadata.stringsdata` contents.
        public var stringsData: Data
        public var warnings: [String]
        /// Whether anything App Intents related was found.
        public var isEmpty: Bool
    }

    public var toolsVersion: String
    /// The `@available` platform name of the target (`iOS`, `macOS`, ...).
    public var platform: String?
    public var deploymentTarget: String?
    private var types: [ConstType] = []
    private var byName: [String: ConstType] = [:]
    private var warnings: [String] = []

    public init(toolsVersion: String, platform: String? = nil, deploymentTarget: String? = nil) {
        self.toolsVersion = toolsVersion
        self.platform = platform
        self.deploymentTarget = deploymentTarget
    }

    /// Whether `@available` makes the type newer than the deployment target. Xcode leaves the
    /// `mangledTypeName` of such intents empty (the V2 name keeps it).
    func isNewerThanDeployment(_ type: ConstType) -> Bool {
        guard let platform, let deploymentTarget else { return false }
        func parts(_ version: String) -> [Int] { version.split(separator: ".").map { Int($0) ?? 0 } }
        return type.availability.contains { item in
            guard item.platform == platform, let introduced = item.introduced else { return false }
            let a = parts(introduced), b = parts(deploymentTarget)
            for i in 0..<max(a.count, b.count) {
                let x = i < a.count ? a[i] : 0, y = i < b.count ? b[i] : 0
                if x != y { return x > y }
            }
            return false
        }
    }

    /// Adds the contents of one `.swiftconstvalues` file.
    public mutating func addConstValues(_ data: Data) throws {
        guard !data.isEmpty else { return }
        let json = try JSON(parsing: data)
        for item in json.array ?? [] {
            let type = ConstType(json: item)
            guard !type.typeName.isEmpty else { continue }
            types.append(type)
            byName[type.typeName] = type
        }
    }

    public mutating func extract(merging staticMetadata: [JSON] = []) -> Output {
        warnings = []
        summaryStrings = []
        var actions: [String: JSON] = [:]
        var entities: [String: JSON] = [:]
        var queries: [String: JSON] = [:]
        var enums: [JSON] = []

        let defaultQueries = Set(types.filter { $0.conforms(to: "AppEntity") }.compactMap(defaultQueryName))

        for type in types {
            if type.conforms(to: "AppIntent") {
                actions[type.shortName] = action(type)
            }
            if type.conforms(to: "AppEntity") {
                entities[type.shortName] = entity(type)
            }
            if type.conforms(to: "AppEnum") {
                enums.append(appEnum(type))
            }
            if type.conforms(to: "EntityQuery") {
                queries[type.shortName] = query(type, isDefault: defaultQueries.contains(type.typeName))
            }
        }

        var root: [String: JSON] = [
            "assistantEntities": [],
            "assistantIntentNegativePhrases": [],
            "assistantIntents": [],
            "autoShortcuts": [],
            "generator": ["name": "xcode-tools", "version": .string(toolsVersion)],
            "negativePhrases": [],
            "shortcutTileColor": 14,
            "version": 1,
        ]
        var shortcutsTable: [JSON] = []
        var source: String?
        if let provider = types.first(where: { $0.conforms(to: "AppShortcutsProvider") }) {
            root["autoShortcutProviderMangledName"] = .string(provider.mangledTypeName)
            let (shortcuts, table) = autoShortcuts(provider)
            root["autoShortcuts"] = .array(shortcuts)
            shortcutsTable = table
            source = provider.file
            if let color = provider.property("shortcutTileColor", isStatic: true)?.value.memberName {
                if let index = Self.tileColors.firstIndex(of: color) {
                    root["shortcutTileColor"] = .int(index)
                } else {
                    warn("Unknown shortcutTileColor '\(color)'")
                }
            }
        }

        // Static libraries linked into this binary carry their own metadata, which joins ours.
        for other in staticMetadata {
            for (key, value) in other["actions"]?.object ?? [:] where actions[key] == nil { actions[key] = value }
            for (key, value) in other["entities"]?.object ?? [:] where entities[key] == nil { entities[key] = value }
            for (key, value) in other["queries"]?.object ?? [:] where queries[key] == nil { queries[key] = value }
            for value in other["enums"]?.array ?? [] where !enums.contains(where: { $0["identifier"] == value["identifier"] }) {
                enums.append(value)
            }
        }

        root["actions"] = .object(actions)
        root["entities"] = .object(entities)
        root["queries"] = .object(queries)
        root["enums"] = .array(enums.sorted { ($0["identifier"]?.string ?? "") < ($1["identifier"]?.string ?? "") })

        var tables: [String: JSON] = [:]
        if !shortcutsTable.isEmpty { tables["AppShortcuts"] = .array(shortcutsTable) }
        let summaries = Set(summaryStrings).sorted()
        if !summaries.isEmpty { tables["Localizable"] = .array(summaries.map { ["key": .string($0)] }) }
        var strings: [String: JSON] = ["tables": .object(tables), "version": 2]
        if let source { strings["source"] = .string(source) }

        let isEmpty = actions.isEmpty && entities.isEmpty && queries.isEmpty && enums.isEmpty
            && root["autoShortcutProviderMangledName"] == nil
        return Output(
            actionsData: JSON.object(root).compactData(),
            versionData: JSON.object(["toolsVersion": .string(toolsVersion), "version": "3.0"]).prettyData(),
            stringsData: JSON.object(strings).prettyData(),
            warnings: warnings,
            isEmpty: isEmpty
        )
    }

    private var summaryStrings: [String] = []

    private mutating func warn(_ message: String) {
        warnings.append(message)
    }

    // MARK: - Common pieces

    static let wildcard: JSON = ["LNPlatformNameWildcard": ["introducedVersion": "*"]]

    /// `@available` platforms. iOS and macOS were checked against Xcode; the others follow its pattern.
    static let platformNames = [
        "iOS": "LNPlatformNameIOS", "macOS": "LNPlatformNameMACOS", "watchOS": "LNPlatformNameWATCHOS",
        "tvOS": "LNPlatformNameTVOS", "visionOS": "LNPlatformNameVISIONOS", "macCatalyst": "LNPlatformNameMACCATALYST",
    ]

    func availability(_ type: ConstType) -> JSON {
        var result = Self.wildcard.object!
        for (platform, introduced) in type.availability {
            guard let name = Self.platformNames[platform], let introduced else { continue }
            result[name] = ["introducedVersion": .string(introduced)]
        }
        return .object(result)
    }

    static let visible: JSON = ["assistantOnly": false, "isDiscoverable": true]

    /// A `LocalizedStringResource` as metadata: `{"alternatives": [], "key": ..., "table"?: ...}`.
    func localized(_ value: ConstValue?) -> JSON? {
        guard let value, !value.isNil else { return nil }
        if let text = text(of: value) { return ["alternatives": [], "key": .string(text)] }
        if value.initType?.hasSuffix("LocalizedStringResource") == true {
            let key = value.argument("")
                ?? value.argument("stringLiteral")
                ?? value.argument("keyAndValue")
                ?? value.arguments.first.map(ConstValue.init)
            guard let key, let text = text(of: key) else { return nil }
            var result: [String: JSON] = ["alternatives": [], "key": .string(text)]
            if let table = value.argument("table")?.literal { result["table"] = .string(table) }
            return .object(result)
        }
        return nil
    }

    /// A literal or interpolated string, with interpolations written as `${name}`.
    func text(of value: ConstValue) -> String? {
        if let literal = value.literal { return literal }
        guard let segments = value.segments else { return nil }
        var result = ""
        for segment in segments {
            if let literal = segment.literal {
                result += literal
            } else if let parameter = segment.keyPathParameter {
                result += "${\(parameter)}"
            } else if let name = segment.memberName {
                result += "${\(name)}"
            } else {
                return nil
            }
        }
        return result
    }

    func displayRepresentation(_ value: ConstValue) -> JSON? {
        if let title = localized(value), value.initType == nil { return ["title": title] }
        guard value.initType?.hasSuffix("DisplayRepresentation") == true else { return nil }
        var result: [String: JSON] = [:]
        result["title"] = localized(value.argument("title"))
        result["subtitle"] = localized(value.argument("subtitle"))
        if let synonyms = value.argument("synonyms")?.elements, !synonyms.isEmpty {
            result["synonyms"] = .array(synonyms.compactMap(localized))
        }
        if let image = value.argument("image"), !image.isNil {
            if let name = image.argument("systemName")?.literal {
                let systemImage: JSON = ["systemImageName": ["_0": .string(name)]]
                result["image"] = systemImage
                result["imageV2"] = systemImage
            }
        }
        return .object(result)
    }

    // MARK: - Value types

    /// Primitive `typeIdentifier`s.
    static let primitives: [String: Int] = [
        "Swift.String": 0, "Swift.Bool": 1, "Swift.Int": 2, "Swift.Double": 7, "Foundation.Date": 8,
        "Foundation.DateComponents": 9, "CoreLocation.CLPlacemark": 10, "Foundation.URL": 11,
        "Foundation.AttributedString": 12,
    ]

    /// `intents` `typeIdentifier`s.
    static let intentsTypes: [String: Int] = [
        "AppIntents.IntentPerson": 3, "AppIntents.IntentFile": 12, "AppIntents.IntentCurrencyAmount": 14,
    ]

    /// Measurement `unitType`s.
    static let unitTypes: [String: Int] = [
        "UnitLength": 1, "UnitMass": 2, "UnitTemperature": 3, "UnitVolume": 4, "UnitSpeed": 5, "UnitEnergy": 6,
        "UnitDuration": 7, "UnitAcceleration": 8, "UnitAngle": 9, "UnitArea": 10, "UnitConcentrationMass": 11,
        "UnitDispersion": 12, "UnitElectricCharge": 13, "UnitElectricCurrent": 14,
        "UnitElectricPotentialDifference": 15, "UnitElectricResistance": 16, "UnitFrequency": 17,
        "UnitFuelEfficiency": 18, "UnitIlluminance": 19, "UnitInformationStorage": 20, "UnitPower": 21,
        "UnitPressure": 22,
    ]

    static func primitive(_ id: Int) -> JSON { ["primitive": ["wrapper": ["typeIdentifier": .int(id)]]] }
    static func array(of member: JSON) -> JSON { ["array": ["wrapper": ["capabilities": 3, "memberValueType": member]]] }

    indirect enum ValueKind {
        case primitive(Int)
        case intents(Int)
        case measurement(Int)
        case entity(ConstType)
        case enumeration(ConstType)
        case array(ValueType)
    }

    struct ValueType {
        var kind: ValueKind
        var json: JSON

        var resolvableInputTypes: [JSON] {
            let types: [JSON]
            switch kind {
            case .primitive(let id):
                switch id {
                case 0: types = [primitive(2), array(of: primitive(2)), primitive(0)]
                case 2, 7: types = [primitive(2), primitive(7), primitive(0)]
                case 11: types = [primitive(11), primitive(0)]
                case 12: types = [primitive(0), primitive(12)]
                default: types = [json]
                }
            case .intents(let id): types = id == 12 ? [json] : []
            case .measurement(let unit): types = unit <= 7 ? [json] : []
            case .entity, .enumeration, .array: types = []
            }
            return types.map { ["kindValue": 0, "valueType": $0] }
        }

        var entity: ConstType? {
            switch kind {
            case .entity(let type): type
            case .array(let member): member.entity
            default: nil
            }
        }
    }

    func valueType(_ type: TypeName) -> ValueType? {
        if let id = Self.primitives[type.name] { return ValueType(kind: .primitive(id), json: Self.primitive(id)) }
        if let id = Self.intentsTypes[type.name] {
            return ValueType(kind: .intents(id), json: ["intents": ["wrapper": ["typeIdentifier": .int(id)]]])
        }
        if type.name == "Foundation.Measurement", let unit = type.arguments.first,
            let id = Self.unitTypes[ConstType.shortName(unit.name)]
        {
            return ValueType(kind: .measurement(id), json: ["measurement": ["wrapper": ["unitType": .int(id)]]])
        }
        if type.name == "Swift.Array", let member = type.arguments.first.map({ $0.unwrapped }), let element = valueType(member) {
            return ValueType(kind: .array(element), json: Self.array(of: element.json))
        }
        if let declared = byName[type.name] {
            if declared.conforms(to: "AppEntity") {
                return ValueType(kind: .entity(declared), json: ["entity": ["wrapper": ["typeName": .string(declared.shortName)]]])
            }
            if declared.conforms(to: "AppEnum") {
                return ValueType(
                    kind: .enumeration(declared),
                    json: ["linkEnumeration": ["wrapper": ["identifier": .string(declared.shortName)]]]
                )
            }
        }
        return nil
    }

    // MARK: - Actions

    /// `com.apple.link.systemProtocol.*` names, in the order Xcode lists them.
    static let systemProtocols: [(conformance: String, name: String)] = [
        ("ProgressReportingIntent", "ProgressReporting"),
        ("AudioPlaybackIntent", "AudioStarting"),
        ("AudioRecordingIntent", "AudioRecording"),
        ("LiveActivityIntent", "SessionStarting"),
        ("OpenIntent", "OpenEntity"),
        ("DeleteIntent", "DeleteEntity"),
        ("ForegroundContinuableIntent", "ForegroundContinuable"),
    ]

    static let tileColors = [
        "red", "orange", "tangerine", "yellow", "lime", "teal", "lightBlue", "blue", "navy", "grape", "purple",
        "pink", "grayBlue", "grayGreen", "grayBrown",
    ]

    /// `IntentModes` bits: background, foreground (immediate), deferred, dynamic.
    func supportedModes(_ value: ConstValue) -> Int? {
        if value.kind == "Array" {
            return value.elements.reduce(0) { $0 | (supportedModes($1) ?? 0) }
        }
        if let name = value.memberName {
            switch name {
            case "background": return 1
            case "foreground": return 2
            default: return nil
            }
        }
        if value.kind == "StaticFunctionCall", value.payload?["memberLabel"]?.string == "foreground" {
            switch value.arguments.first.map(ConstValue.init)?.memberName {
            case "immediate": return 2
            case "deferred": return 4
            case "dynamic": return 8
            default: return nil
            }
        }
        return nil
    }

    mutating func action(_ type: ConstType) -> JSON {
        var result: [String: JSON] = [
            "assistantDefinedSchemaTraits": [],
            "assistantDefinedSchemas": [],
            "availabilityAnnotations": availability(type),
            "effectiveBundleIdentifiers": [],
            "fullyQualifiedTypeName": .string(type.typeName),
            "identifier": .string(type.shortName),
            "mangledTypeName": .string(isNewerThanDeployment(type) ? "" : type.mangledTypeName),
            "mangledTypeNameByBundleIdentifier": [:],
            "mangledTypeNameByBundleIdentifierV2": [:],
            "mangledTypeNameV2": .string(type.mangledTypeName),
            "presentationStyle": 0,
            "requiredCapabilities": [],
            "typeSpecificMetadata": [],
        ]
        let title = localized(type.property("title", isStatic: true)?.value)
        if title == nil { warn("\(type.typeName): 'title' must be a string literal") }
        result["title"] = title ?? ["alternatives": [], "key": .string(type.shortName)]

        if let description = type.property("description", isStatic: true)?.value, !description.isNil {
            result["descriptionMetadata"] = descriptionMetadata(description)
        }

        let isOpenIntent = type.conforms(to: "OpenIntent")
        let declaredModes = type.property("supportedModes", isStatic: true).flatMap { supportedModes($0.value) }
        // Declared modes that always start in the foreground (immediate, deferred) open the app.
        let openAppWhenRun = type.property("openAppWhenRun", isStatic: true)?.value.bool
            ?? declaredModes.map { $0 & (2 | 4) != 0 } ?? isOpenIntent
        result["openAppWhenRun"] = .bool(openAppWhenRun)
        let discoverable = type.property("isDiscoverable", isStatic: true)?.value.bool ?? true
        result["isDiscoverable"] = .bool(discoverable)
        result["visibilityMetadata"] = ["assistantOnly": false, "isDiscoverable": .bool(discoverable)]

        if let policy = type.property("authenticationPolicy", isStatic: true)?.value {
            let index = ["alwaysAllowed", "requiresAuthentication", "requiresLocalDeviceAuthentication"]
                .firstIndex(of: policy.memberName ?? "")
            result["authenticationPolicy"] = .int(index ?? 0)
            result["isAuthPolExplicit"] = true
        } else {
            result["authenticationPolicy"] = 0
            result["isAuthPolExplicit"] = false
        }

        var modes: Int
        if let declaredModes {
            modes = declaredModes
        } else if type.conforms(to: "ForegroundContinuableIntent") {
            modes = 8
        } else {
            modes = openAppWhenRun ? 2 : 1
        }
        if modes == 0 { modes = 1 }
        result["supportedModes"] = .int(modes)

        var protocols = Self.systemProtocols.filter { type.conforms(to: $0.conformance) }.map(\.name)
        if modes & (4 | 8) != 0, !protocols.contains("ForegroundContinuable") { protocols.append("ForegroundContinuable") }
        let qualified = protocols.map { "com.apple.link.systemProtocol.\($0)" }
        result["systemProtocols"] = .array(qualified.map { .string($0) })
        let protocolMetadata = JSON.array(qualified.flatMap { [.string($0), ["empty": [:]]] })
        result["systemProtocolMetadata"] = protocolMetadata
        result["systemProtocolMetadataV2"] = protocolMetadata

        let (outputType, outputFlags) = output(type)
        result["outputType"] = outputType
        result["outputFlags"] = .int(outputFlags)

        var parameters: [JSON] = []
        var parameterTypes: [String: ValueType] = [:]
        for property in type.properties where property.label.hasPrefix("_") && property.type.hasPrefix("AppIntents.IntentParameter<") {
            if let (json, valueType) = parameter(property, in: type) {
                parameters.append(json)
                parameterTypes[String(property.label.dropFirst())] = valueType
            }
        }
        result["parameters"] = .array(parameters)

        // Open and delete intents describe the entity they act on.
        if isOpenIntent || type.conforms(to: "DeleteIntent") {
            let target = parameterTypes[isOpenIntent ? "target" : "entities"]?.entity
            if let target {
                result["typeSpecificMetadata"] = [
                    "LNActionTypeMetadataKeyEntityMetadata", ["entityMetadata": ["wrapper": entity(target)]],
                    "LNActionTypeMetadataKeyEntityType", ["string": ["wrapper": .string(target.shortName)]],
                ]
            }
        }

        if let summary = type.property("parameterSummary", isStatic: true)?.value,
            let configuration = actionConfiguration(summary, in: type)
        {
            result["actionConfiguration"] = configuration
        }
        return .object(result)
    }

    func descriptionMetadata(_ value: ConstValue) -> JSON {
        var result: [String: JSON] = ["searchKeywords": []]
        if value.initType?.hasSuffix("IntentDescription") == true {
            result["descriptionText"] = localized(value.argument("")) ?? localized(value.arguments.first.map(ConstValue.init))
            if let category = localized(value.argument("categoryName")) {
                result["categoryName"] = ["title": category]
            }
            if let keywords = value.argument("searchKeywords")?.elements {
                result["searchKeywords"] = .array(keywords.compactMap(localized))
            }
        } else {
            result["descriptionText"] = localized(value)
        }
        return .object(result)
    }

    /// The `ReturnsValue` type and result flags (opens intent 1, snippet 2, dialog 4).
    func output(_ type: ConstType) -> (JSON?, Int) {
        guard let result = type.associatedType("PerformResult") else { return (nil, 0) }
        let requirements = (result["opaqueTypeProtocolRequirements"]?.array ?? []).compactMap(\.string)
        var flags = 0
        if requirements.contains("AppIntents.OpensIntent") { flags |= 1 }
        if requirements.contains("AppIntents.ShowsSnippetView") || requirements.contains("AppIntents.ShowsSnippetIntent") {
            flags |= 2
        }
        if requirements.contains("AppIntents.ProvidesDialog") { flags |= 4 }
        let value = (result["opaqueTypeSameTypeRequirements"]?.array ?? [])
            .first { $0["typeAliasName"]?.string == "AppIntents.IntentResult.Value" }?["substitutedTypeName"]?.string
        guard let value, requirements.contains("AppIntents.ReturnsValue") else { return (nil, flags) }
        return (valueType(TypeName(parsing: value).unwrapped)?.json, flags)
    }

    mutating func parameter(_ property: ConstProperty, in type: ConstType) -> (JSON, ValueType)? {
        let name = String(property.label.dropFirst())
        let wrapped = TypeName(parsing: property.type).arguments.first ?? TypeName(name: "")
        guard let valueType = valueType(wrapped.unwrapped) else {
            warn("\(type.typeName).\(name): unsupported parameter type '\(wrapped.unwrapped.name)'")
            return nil
        }
        let call = property.value
        var result: [String: JSON] = [
            "inputConnectionBehavior": 0,
            "isInput": false,
            "isOptional": .bool(wrapped.isOptional),
            "name": .string(name),
            "resolvableInputTypes": .array(valueType.resolvableInputTypes),
            "valueType": valueType.json,
        ]
        result["title"] = localized(call.argument("title")) ?? ["alternatives": [], "key": .string(name)]
        if let description = localized(call.argument("description")) { result["parameterDescription"] = description }
        if let behavior = call.argument("inputConnectionBehavior")?.memberName {
            result["inputConnectionBehavior"] = .int(["default", "never", "connectToPreviousIntentResult"].firstIndex(of: behavior) ?? 0)
            result["isInput"] = .bool(behavior == "connectToPreviousIntentResult")
        }

        var capabilities = 0
        var dynamicOptions = 0
        if let entity = valueType.entity, !entity.conforms(to: "TransientAppEntity") {
            let query = defaultQueryName(entity).flatMap { byName[$0] }
            dynamicOptions = query?.conforms(to: "EntityStringQuery") == true ? 2 : 1
        }
        if let provider = call.argument("optionsProvider"), !provider.isNil {
            capabilities |= 8
            dynamicOptions = max(dynamicOptions, 1)
        }

        var metadata: [(String, JSON)] = []
        func int(_ value: Int) -> JSON { ["int": ["wrapper": .int(value)]] }
        func double(_ value: Double) -> JSON { ["double": ["wrapper": .double(value)]] }

        if let defaultValue = call.argument("default") ?? call.argument("defaultValue"), !defaultValue.isNil {
            if let encoded = encodeDefault(defaultValue, valueType) {
                capabilities |= 1
                metadata.append(("LNValueTypeSpecificMetadataKeyDefaultValue", encoded))
            }
        }
        if let range = call.argument("inclusiveRange"), range.kind == "Tuple",
            let bounds = range.payload?.array?.map(ConstValue.init), bounds.count == 2,
            let lower = bounds[0].literal.flatMap(Double.init), let upper = bounds[1].literal.flatMap(Double.init)
        {
            metadata.append(("LNValueTypeMetadataKeyNumberLowerBound", double(lower)))
            metadata.append(("LNValueTypeMetadataKeyNumberUpperBound", double(upper)))
            metadata.append(("LNValueTypeMetadataKeyNumberRangeType", int(0)))
        }
        if let style = call.argument("controlStyle")?.memberName,
            let index = ["stepper", "field", "slider"].firstIndex(of: style)
        {
            metadata.append(("LNValueTypeMetadataKeyNumberControlStyle", int(index)))
        }
        if let kind = call.argument("kind")?.memberName, let index = ["date", "time", "dateTime"].firstIndex(of: kind) {
            metadata.append(("LNValueTypeMetadataKeyDateFormat", int(index)))
        }
        if let options = call.argument("inputOptions"), !options.isNil {
            let keyboards = ["asciiCapable", "numbersAndPunctuation", "URL", "numberPad", "default"]
            if let keyboard = options.argument("keyboardType")?.memberName, let index = keyboards.firstIndex(of: keyboard) {
                metadata.append(("LNValueTypeMetadataKeyStringKeyboardType", int(index)))
            }
            let capitalizations = ["none", "words", "sentences", "allCharacters"]
            if let capitalization = options.argument("capitalizationType")?.memberName,
                let index = capitalizations.firstIndex(of: capitalization)
            {
                metadata.append(("LNValueTypeMetadataKeyStringCapitalizationType", int(index)))
            }
            for (label, key) in [
                ("multiline", "Multiline"), ("autocorrect", "Autocorrect"), ("smartQuotes", "SmartQuotes"),
                ("smartDashes", "SmartDashes"),
            ] {
                if let flag = options.argument(label)?.bool {
                    metadata.append(("LNValueTypeMetadataKeyString\(key)", int(flag ? 1 : 0)))
                }
            }
        }
        if case .measurement(let unit) = valueType.kind {
            metadata.append(("LNValueTypeMetadataKeyMeasurementUnitType", int(unit)))
            let adjusts = call.argument("defaultUnitAdjustForLocale")?.bool ?? false
            metadata.append(("LNValueTypeMetadataKeyMeasurementUnitAdjustsForLocale", int(adjusts ? 1 : 0)))
            if let negative = call.argument("supportsNegativeNumbers")?.bool {
                metadata.append(("LNValueTypeMetadataKeyMeasurementSupportsNegativeNumbers", int(negative ? 1 : 0)))
            }
            if let unitName = call.argument("defaultUnit")?.memberName {
                let unitClass = wrapped.unwrapped.arguments.first.map { ConstType.shortName($0.name) } ?? ""
                if let symbol = UnitSymbols.symbol(unitClass: unitClass, unit: unitName) {
                    metadata.append(("LNValueTypeMetadataKeyMeasurementDefaultUnitSymbol", ["string": ["wrapper": .string(symbol)]]))
                } else {
                    warn("\(type.typeName).\(name): unknown unit '\(unitClass).\(unitName)'")
                }
            }
        }

        result["capabilities"] = .int(capabilities)
        result["dynamicOptionsSupport"] = .int(dynamicOptions)
        result["typeSpecificMetadata"] = .array(metadata.flatMap { [JSON.string($0.0), $0.1] })
        return (.object(result), valueType)
    }

    func encodeDefault(_ value: ConstValue, _ type: ValueType) -> JSON? {
        switch type.kind {
        case .primitive(0):
            return value.literal.map { ["string": ["wrapper": .string($0)]] }
        case .primitive(1):
            return value.bool.map { ["int": ["wrapper": .int($0 ? 1 : 0)]] }
        case .primitive(2):
            return value.literal.flatMap(Int.init).map { ["int": ["wrapper": .int($0)]] }
        case .primitive(7), .measurement:
            return value.literal.flatMap(Double.init).map { ["double": ["wrapper": .double($0)]] }
        case .enumeration(let declared):
            guard let name = value.memberName else { return nil }
            let raw = declared.cases.first { $0.name == name }?.rawValue ?? name
            return ["string": ["wrapper": .string(raw)]]
        default:
            return nil
        }
    }

    mutating func actionConfiguration(_ value: ConstValue, in type: ConstType) -> JSON? {
        if value.kind == "Builder", let only = value.builderElements.first, value.builderElements.count == 1 {
            return actionConfiguration(only, in: type)
        }
        let initType = value.initType ?? ""
        if initType.hasPrefix("AppIntents.IntentParameterSummary<") {
            guard let format = value.arguments.first.map(ConstValue.init), let segments = format.segments else {
                return nil
            }
            var string = ""
            var identifiers: [JSON] = []
            for segment in segments {
                if let literal = segment.literal {
                    string += literal
                } else if let parameter = segment.keyPathParameter {
                    string += "${\(parameter)}"
                    identifiers.append(.string(parameter))
                }
            }
            summaryStrings.append(string)
            let others = value.arguments.dropFirst().map(ConstValue.init).flatMap(\.builderElements)
                .compactMap(\.keyPathParameter).map { JSON.string($0) }
            return [
                "actionSummary": [
                    "wrapper": [
                        "otherParameterIdentifiers": .array(others),
                        "summaryString": ["formatString": .string(string), "parameterIdentifiers": .array(identifiers)],
                    ]
                ]
            ]
        }
        if initType.hasPrefix("AppIntents.ParameterSummaryWhenCondition<") {
            let args = value.arguments.map(ConstValue.init)
            guard args.count >= 4, let parameter = args[0].keyPathParameter,
                let comparison = args[1].memberName, let op = Self.comparisonOperators[comparison]
            else {
                warn("\(type.typeName): unsupported parameterSummary condition")
                return nil
            }
            var condition: [String: JSON] = ["comparisonOperator": .int(op), "parameterIdentifier": .string(parameter)]
            let compared = args[2]
            if let enumType = byName[TypeName(parsing: compared.json["type"]?.string ?? "").unwrapped.name],
                let name = compared.memberName
            {
                condition["value"] = ["enumeration": ["identifier": .string(enumType.shortName), "value": .string(name)]]
            } else if let flag = compared.bool {
                condition["value"] = ["bool": ["wrapper": .bool(flag)]]
            } else {
                warn("\(type.typeName): unsupported parameterSummary comparison value")
                return nil
            }
            var clause: [String: JSON] = ["condition": .object(condition)]
            clause["when"] = actionConfiguration(args[3], in: type)
            if let otherwise = value.argument("otherwise") {
                clause["otherwise"] = actionConfiguration(otherwise, in: type)
            }
            return ["whenClause": ["wrapper": .object(clause)]]
        }
        warn("\(type.typeName): unsupported parameterSummary '\(initType.isEmpty ? value.kind : initType)'")
        return nil
    }

    /// Xcode wrote 2 for `.equalTo`; the others are not verified yet.
    static let comparisonOperators: [String: Int] = ["equalTo": 2, "notEqualTo": 3]

    // MARK: - Entities, queries, enums

    func defaultQueryName(_ entity: ConstType) -> String? {
        if let call = entity.property("defaultQuery", isStatic: true)?.value, let type = call.initType {
            return type
        }
        return types.first { query in
            query.conforms(to: "EntityQuery")
                && query.associatedType("Entity")?["substitutedTypeName"]?.string == entity.typeName
        }?.typeName
    }

    func displayTypeName(_ type: ConstType) -> (JSON?, JSON?) {
        guard let value = type.property("typeDisplayRepresentation", isStatic: true)?.value else { return (nil, nil) }
        if value.initType?.hasSuffix("TypeDisplayRepresentation") == true {
            // Without a numeric format, Xcode repeats the name as one.
            let name = localized(value.argument("name"))
            return (name, localized(value.argument("numericFormat")) ?? name)
        }
        return (localized(value), nil)
    }

    func entity(_ type: ConstType) -> JSON {
        let (name, numericFormat) = displayTypeName(type)
        var properties: [JSON] = []
        for property in type.properties where property.label.hasPrefix("_") && property.type.hasPrefix("AppIntents.EntityProperty<") {
            let wrapped = TypeName(parsing: property.type).arguments.first ?? TypeName(name: "")
            guard let valueType = valueType(wrapped.unwrapped) else { continue }
            let identifier = String(property.label.dropFirst())
            properties.append([
                "capabilities": 0,
                "identifier": .string(identifier),
                "isOptional": .bool(wrapped.isOptional),
                "title": localized(property.value.argument("title")) ?? ["alternatives": [], "key": .string(identifier)],
                "valueType": valueType.json,
            ])
        }
        let transient = type.conforms(to: "TransientAppEntity")
        var result: [String: JSON] = [
            "assistantDefinedSchemas": [],
            "availabilityAnnotations": availability(type),
            "displayTypeName": name ?? ["alternatives": [], "key": .string(type.shortName)],
            "effectiveBundleIdentifiers": [],
            "entitySyncMetadata": ["entitySyncType": 0],
            "fullyQualifiedTypeName": .string(type.typeName),
            "mangledTypeName": .string(type.mangledTypeName),
            "mangledTypeNameByBundleIdentifier": [:],
            "properties": .array(properties),
            "requiredCapabilities": [],
            "systemProtocolMetadata": [],
            "systemProtocolMetadataV2": [],
            "transient": .bool(transient),
            "typeName": .string(type.shortName),
            "typeSpecificMetadata": [],
            "visibilityMetadata": Self.visible,
        ]
        if let numericFormat { result["numericFormatTypeName"] = numericFormat }
        if !transient, let query = defaultQueryName(type) { result["defaultQueryIdentifier"] = .string(query) }
        return .object(result)
    }

    func query(_ type: ConstType, isDefault: Bool) -> JSON {
        var capabilities = 66
        if type.conforms(to: "EnumerableEntityQuery") { capabilities |= 1 }
        if type.conforms(to: "EntityStringQuery") { capabilities |= 4 }
        let entityName = type.associatedType("Entity")?["substitutedTypeName"]?.string.map(ConstType.shortName) ?? ""
        return [
            "availabilityAnnotations": availability(type),
            "capabilities": .int(capabilities),
            "defaultQueryForEntity": .bool(isDefault),
            "effectiveBundleIdentifiers": [],
            "entityType": .string(entityName),
            "fullyQualifiedIdentifier": .string(type.typeName),
            "identifier": .string(type.shortName),
            "mangledTypeName": .string(type.mangledTypeName),
            "mangledTypeNameByBundleIdentifier": [:],
            "parameters": [],
            "queryType": .string(type.shortName),
            "resultValueType": ["entity": ["wrapper": ["typeName": .string(entityName)]]],
            "sortingOptions": [],
            "visibilityMetadata": Self.visible,
        ]
    }

    func appEnum(_ type: ConstType) -> JSON {
        var representations: [String: JSON] = [:]
        if let dictionary = type.property("caseDisplayRepresentations", isStatic: true)?.value, dictionary.kind == "Dictionary" {
            for entry in dictionary.payload?.array ?? [] {
                guard let key = entry["key"].map(ConstValue.init)?.memberName, let value = entry["value"] else { continue }
                representations[key] = displayRepresentation(ConstValue(json: value))
            }
        }
        let cases: [JSON] = type.cases.map { item in
            [
                "displayRepresentation": representations[item.name] ?? ["title": ["alternatives": [], "key": .string(item.name)]],
                "identifier": .string(item.rawValue ?? item.name),
            ]
        }
        let (name, numericFormat) = displayTypeName(type)
        var result: [String: JSON] = [
            "assistantDefinedSchemas": [],
            "availabilityAnnotations": availability(type),
            "cases": .array(cases),
            "displayTypeName": name ?? ["alternatives": [], "key": .string(type.shortName)],
            "effectiveBundleIdentifiers": [],
            "fullyQualifiedTypeName": .string(type.typeName),
            "identifier": .string(type.shortName),
            "isSystem": false,
            "mangledTypeName": .string(type.mangledTypeName),
            "mangledTypeNameByBundleIdentifier": [:],
            "systemProtocolMetadata": [],
            "visibilityMetadata": Self.visible,
        ]
        if let numericFormat { result["numericFormatTypeName"] = numericFormat }
        return .object(result)
    }

    // MARK: - App Shortcuts

    mutating func autoShortcuts(_ provider: ConstType) -> ([JSON], [JSON]) {
        guard let property = provider.property("appShortcuts", isStatic: true) else { return ([], []) }
        var shortcuts: [JSON] = []
        var table: [JSON] = []
        let elements = property.value.kind == "Array" ? property.value.elements : property.value.builderElements
        for (index, element) in elements.enumerated() {
            guard element.initType == "AppIntents.AppShortcut", let intent = element.argument("intent"),
                let intentTypeName = intent.initType ?? intent.json["type"]?.string
            else {
                warn("\(provider.typeName): unsupported App Shortcut at index \(index)")
                continue
            }
            let intentType = byName[intentTypeName]
            let identifier = ConstType.shortName(intentTypeName)
            let phrases = (element.argument("phrases")?.elements ?? []).compactMap(text(of:))
            var shortcut: [String: JSON] = [
                "actionIdentifier": .string(identifier),
                "availabilityAnnotations": intentType.map(availability) ?? Self.wildcard,
                "phraseTemplates": .array(phrases.map { ["alternatives": [], "key": .string($0)] }),
            ]
            let shortTitle = element.argument("shortTitle")
            shortcut["shortTitle"] = localized(shortTitle)
            if let image = element.argument("systemImageName")?.literal { shortcut["systemImageName"] = .string(image) }
            shortcuts.append(.object(shortcut))

            // The strings table lists each shortcut's phrases with the entity types they mention.
            var parameterTypes: [String: JSON] = [:]
            var parameterNames: [String: JSON] = [:]
            if let intentType {
                for parameter in intentType.properties where parameter.label.hasPrefix("_") && parameter.type.hasPrefix("AppIntents.IntentParameter<") {
                    let name = String(parameter.label.dropFirst())
                    guard phrases.contains(where: { $0.contains("${\(name)}") }),
                        let wrapped = TypeName(parsing: parameter.type).arguments.first,
                        let valueType = valueType(wrapped.unwrapped)
                    else { continue }
                    let declared: ConstType?
                    switch valueType.kind {
                    case .entity(let type), .enumeration(let type): declared = type
                    default: declared = nil
                    }
                    guard let declared else { continue }
                    parameterTypes[name] = .string(declared.shortName)
                    if let key = displayTypeName(declared).0?["key"] { parameterNames[declared.shortName] = [key] }
                }
            }
            var metadata: [String: JSON] = [
                "actionIdentifier": .string(identifier),
                "index": .int(index),
                "parameterDisplayRepresentations": .object(parameterNames),
                "parameterTypes": .object(parameterTypes),
            ]
            if let title = shortTitle.flatMap(text(of:)) { metadata["title"] = .string(title) }
            var entry: [String: JSON] = [
                "appShortcutMetadata": [.object(metadata)],
                "location": ["startingColumn": 0, "startingLine": .int(property.line ?? 0)],
                "values": .array(phrases.map { .string($0) }),
            ]
            if let first = phrases.first { entry["key"] = .string(first) }
            table.append(.object(entry))
        }
        return (shortcuts, table)
    }
}
