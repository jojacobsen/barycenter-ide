import XCTest
@testable import Barycenter

/// Guards against the 0.9.0 launch crash: SwiftPM's generated `Bundle.module`
/// calls fatalError in a packaged app on any Mac but the build machine.
final class ResourceBundleTests: XCTestCase {

    private var repoRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    }

    func testNoBundleModuleInAppOrVendoredCode() throws {
        var offenders: [String] = []
        for dir in ["Sources", "Vendor"] {
            let base = repoRoot.appendingPathComponent(dir)
            guard let e = FileManager.default.enumerator(at: base, includingPropertiesForKeys: nil) else { continue }
            for case let url as URL in e where url.pathExtension == "swift" {
                let text = try String(contentsOf: url, encoding: .utf8)
                for (i, line) in text.components(separatedBy: "\n").enumerated() {
                    let code = line.components(separatedBy: "//").first ?? ""
                    if code.contains("Bundle.module") {
                        offenders.append("\(url.lastPathComponent):\(i + 1)")
                    }
                }
            }
        }
        XCTAssertEqual(offenders, [], "Bundle.module aborts the packaged app; use AppResources / a safe lookup")
    }

    func testFindsBundleInPackagedAppResources() throws {
        // The layout build_app.sh produces — and that crashed on other Macs.
        let app = FileManager.default.temporaryDirectory
            .appendingPathComponent("BundleTest-\(UUID().uuidString)/Fake.app")
        let res = app.appendingPathComponent("Contents/Resources/\(AppResources.bundleName)")
        try FileManager.default.createDirectory(at: res, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: res.appendingPathComponent("marked.min.js"))
        try """
        <?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict>
        <key>CFBundleIdentifier</key><string>test.fake</string></dict></plist>
        """.write(to: app.appendingPathComponent("Contents/Info.plist"), atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: app.deletingLastPathComponent()) }

        let fakeMain = try XCTUnwrap(Bundle(url: app))
        let found = try XCTUnwrap(AppResources.find(in: fakeMain))
        XCTAssertNotNil(found.url(forResource: "marked.min", withExtension: "js"))
    }

    func testMissingBundleDoesNotCrash() {
        // Under XCTest the main bundle has no Barycenter resources: the lookup must
        // return nil instead of aborting.
        _ = AppResources.bundle
    }
}
