import Foundation
import RCodesign

public actor RCodesignSigner: Signer {

    public enum Error: CustomStringConvertible, LocalizedError {
        case badFilePath

        public var description: String {
            switch self {
            case .badFilePath: "A bad file path was provided"
            }
        }

        public var errorDescription: String? { description }
    }

    public init() {}

    public func sign(
        app: URL,
        identity: SignerIdentity,
        entitlementMapping: [URL: Data],
        deep: Bool,
        progress: @escaping @Sendable (Double?) -> Void
    ) throws {
        progress(nil)
        guard app.isFileURL else { throw Error.badFilePath }
        let root = app.standardizedFileURL.pathComponents
        var entitlements: [String: Data] = [:]
        for (bundle, value) in entitlementMapping {
            let components = bundle.standardizedFileURL.pathComponents
            guard bundle.isFileURL, components.starts(with: root) else { throw Error.badFilePath }
            // RCodesign scopes entitlements by bundle-relative path: "" for the
            // app itself and e.g. "PlugIns/Widget.appex" for an extension. Compare
            // path components so a sibling such as App.app-copy cannot match App.app.
            let path = components.dropFirst(root.count).joined(separator: "/")
            guard entitlements[path] == nil else { throw Error.badFilePath }
            entitlements[path] = value
        }

        let signingIdentity: RCodesign.Identity
        switch identity {
        case .real(let certificate, let privateKey):
            signingIdentity = .certificate(certificateDER: try certificate.data(), privateKeyPEM: privateKey.data)
        case .adhoc:
            signingIdentity = .adHoc
        }

        // Files are made plain 0644 while rcodesign signs. Put every mode back afterwards even if
        // changing them or signing fails partway, and keep restoring when one file can't be restored.
        var changedPermissions: [(path: String, original: Int)] = []
        let signResult = Result {
            try updatePermissions(dir: app, changed: &changedPermissions) { _ in 0o644 }
            try RCodesign.sign(at: app, identity: signingIdentity, options: .init(entitlements: entitlements, shallow: !deep))
        }
        var restoreError: (any Swift.Error)?
        for (path, original) in changedPermissions.reversed() {
            do {
                try FileManager.default.setAttributes([.posixPermissions: original], ofItemAtPath: path)
            } catch {
                restoreError = restoreError ?? error
            }
        }
        try signResult.get()
        if let restoreError { throw restoreError }
    }

    /// Sets each regular file's mode to `transform(mode)` and records every file it changed, with its
    /// original mode, once the change has succeeded.
    private func updatePermissions(
        dir: URL, changed: inout [(path: String, original: Int)], transform: (Int) -> Int
    ) throws {
        guard let enumerator = FileManager.default.enumerator(
            at: dir,
            includingPropertiesForKeys: [.isDirectoryKey]
        ) else { throw Error.badFilePath }
        for case let file as URL in enumerator {
            guard try file.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == false else { continue }
            let path = file.path
            let attributes = try FileManager.default.attributesOfItem(atPath: path)
            guard let permissions = attributes[.posixPermissions] as? Int else { continue }
            let newValue = transform(permissions)
            guard newValue != permissions else { continue }
            try FileManager.default.setAttributes([.posixPermissions: newValue], ofItemAtPath: path)
            changed.append((path, permissions))
        }
    }

    public func analyze(executable: URL) throws -> Data? {
        try RCodesign.entitlements(at: executable)
    }

}
