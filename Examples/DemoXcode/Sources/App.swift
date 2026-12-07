import ExampleSupport
import Foundation
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

@main struct DemoApp: App {
    var body: some Scene {
        WindowGroup {
            VStack(spacing: 12) {
                Image(.hero).resizable().frame(width: 60, height: 36)
                Image(.Icons.star).resizable().frame(width: 20, height: 20)
                Text("Assets compiled on Linux").foregroundStyle(Color(.brand))
            }
            .padding()
            .task { checkAssets() }
        }
    }

    private func checkAssets() {
        var failures: [String] = []
        func check(_ ok: Bool, _ what: String) {
            print("[assets] \(ok ? "ok" : "FAIL") \(what)")
            if !ok { failures.append(what) }
        }
        #if canImport(UIKit)
        let hero = UIImage(named: "Hero")
        check(hero != nil, "image Hero loads")
        check(hero?.size == CGSize(width: 10, height: 6), "Hero point size is 10x6 (got \(String(describing: hero?.size)))")
        check(UIImage(named: "Icons/Star") != nil, "namespaced image Icons/Star loads")
        let dark = UITraitCollection(userInterfaceStyle: .dark)
        check(UIImage(named: "Logo", in: nil, compatibleWith: dark) != nil, "dark Logo loads")

        let brand = UIColor(named: "Brand")
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        brand?.resolvedColor(with: UITraitCollection(userInterfaceStyle: .light)).getRed(&r, green: &g, blue: &b, alpha: &a)
        check(abs(r - 0.1) < 0.01 && abs(g - 0.2) < 0.01 && abs(b - 0.3) < 0.01, "Brand light = (0.1, 0.2, 0.3), got (\(r), \(g), \(b))")
        let darkBrand = brand?.resolvedColor(with: dark)
        check(darkBrand?.cgColor.alpha == 0.5, "Brand dark alpha is 0.5")
        check(UIColor(named: "AccentColor") != nil, "AccentColor loads")
        #endif

        let blob = NSDataAsset(name: "Blob")
        check(String(data: blob?.data ?? Data(), encoding: .utf8) == "{\"hello\": \"world\"}\n", "data asset Blob")
        check(blob?.typeIdentifier == "public.json", "Blob type is public.json")

        let bundled = Bundle.main.url(forResource: "message", withExtension: "txt")
            .flatMap { try? String(contentsOf: $0, encoding: .utf8) }
        check(bundled == "Hello from Xcode!\n", "plain resource message.txt")

        // String Catalog (Localizable.xcstrings), compiled to .strings/.stringsdict per language.
        let greeting = NSLocalizedString("greeting", comment: "")
        check(greeting == "Hello", "catalog string greeting = Hello (got \(greeting))")
        let apples = String.localizedStringWithFormat(NSLocalizedString("%lld apples", comment: ""), 1)
        check(apples == "1 apple", "catalog plural one = 1 apple (got \(apples))")
        let german = Bundle.main.path(forResource: "de", ofType: "lproj").flatMap(Bundle.init(path:))
        let hallo = german?.localizedString(forKey: "greeting", value: nil, table: nil)
        check(hallo == "Hallo", "German greeting = Hallo (got \(String(describing: hallo)))")
        let äpfel = german.map { String(format: $0.localizedString(forKey: "%lld apples", value: nil, table: nil),
                                        locale: Locale(identifier: "de"), 3) }
        check(äpfel == "3 Äpfel", "German plural other = 3 Äpfel (got \(String(describing: äpfel)))")

        if failures.isEmpty {
            print("[assets] ALL PASSED")
            Example.pass()
        } else {
            print("[assets] \(failures.count) FAILED")
        }
    }
}
