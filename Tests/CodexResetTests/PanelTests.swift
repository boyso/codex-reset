import AppKit
import SwiftUI
import XCTest
#if SWIFT_PACKAGE
@testable import CodexReset
#endif

final class PanelTests: XCTestCase {
    @MainActor
    func testNativePanelChangesToWeeklyOnly() async throws {
        _ = NSApplication.shared
        let suite = UUID().uuidString
        let prefs = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        let model = AppModel(codexHome: home.path, preferences: prefs)
        model.connectionMode = "own-server"
        let view = NSHostingView(rootView: ContentView().environmentObject(model))
        view.frame = NSRect(x: 0, y: 0, width: 380, height: 720)
        let panel = NSPanel(contentRect: view.bounds, styleMask: [.borderless], backing: .buffered, defer: false)
        panel.contentView = view
        let next = Int(Date().timeIntervalSince1970) + 3600
        for (index, primary) in [#"{"usedPercent":29,"windowDurationMins":300,"resetsAt":\#(next)}"#, "null"].enumerated() {
            let json = """
            {"rateLimits":{"planType":"Plus","primary":\(primary),"secondary":{"usedPercent":61,"windowDurationMins":10080,"resetsAt":\(next + 86400)}}}
            """
            model.rateLimits = try JSONDecoder().decode(AccountRateLimits.self, from: Data(json.utf8))
            XCTAssertEqual(model.rateLimits?.rateLimits.windows.count, 2 - index)
            try await Task.sleep(nanoseconds: 200_000_000)
            view.layoutSubtreeIfNeeded()
            let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: bitmap)
            let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
            XCTAssertGreaterThan(png.count, 5000)
            if let dir = ProcessInfo.processInfo.environment["PANEL_EVIDENCE"] {
                try png.write(to: URL(fileURLWithPath: dir).appendingPathComponent("panel-\(index).png"))
            }
        }
        withExtendedLifetime(panel) {}
    }
}
