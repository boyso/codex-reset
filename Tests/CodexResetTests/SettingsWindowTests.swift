import AppKit
import XCTest
@testable import CodexReset

final class SettingsWindowTests: XCTestCase {
    @MainActor
    func testLightSettingsCardKeepsLightControlsAcrossAppearanceChanges() {
        let app = NSApplication.shared
        let original = app.appearance
        defer { app.appearance = original }

        app.appearance = NSAppearance(named: .darkAqua)
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let model = AppModel(codexHome: home.path)
        let window = MenuBarController.makeSettingsWindow(model: model)
        defer { window.close() }

        for appearance in [NSAppearance.Name.darkAqua, .aqua, .darkAqua] {
            app.appearance = NSAppearance(named: appearance)
            let content = window.contentViewController?.view
            XCTAssertEqual(content?.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]), .aqua)
            XCTAssertEqual(app.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]), appearance)
        }
        XCTAssertFalse(window.isReleasedWhenClosed)
    }
}
