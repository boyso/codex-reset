import AppKit
import XCTest
@testable import CodexReset

final class SettingsWindowTests: XCTestCase {
    @MainActor
    func testAppearanceDefaultsAndPersistence() {
        let suite = UUID().uuidString
        let preferences = UserDefaults(suiteName: suite)!
        defer { preferences.removePersistentDomain(forName: suite) }
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        func load() -> AppModel {
            AppModel(codexHome: home.path, preferences: preferences)
        }

        XCTAssertEqual(load().appearance, .system)
        preferences.set("zh", forKey: "language")
        XCTAssertEqual(load().appearance, .system)
        XCTAssertNil(preferences.object(forKey: "appearance"))
        preferences.set("unknown", forKey: "appearance")
        let model = load()
        XCTAssertEqual(model.appearance, .system)
        for choice in [Appearance.dark, .light, .system] {
            model.appearance = choice
            XCTAssertEqual(load().appearance, choice)
            XCTAssertEqual(preferences.string(forKey: "language"), "zh")
        }
    }

    @MainActor
    func testSettingsWindowFollowsApplicationAndReleasesOverrides() {
        let app = NSApplication.shared
        let original = app.appearance
        defer { app.appearance = original }

        let suite = UUID().uuidString
        let preferences = UserDefaults(suiteName: suite)!
        defer { preferences.removePersistentDomain(forName: suite) }
        preferences.set("dark", forKey: "appearance")
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        let model = AppModel(codexHome: home.path, preferences: preferences)
        let binding = MenuBarController.bindAppearance(model: model)
        defer { binding.cancel() }
        let window = MenuBarController.makeSettingsWindow(model: model)
        defer { window.close() }
        let content = window.contentViewController?.view

        XCTAssertEqual(app.appearance?.name, .darkAqua)
        XCTAssertEqual(content?.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]), .darkAqua)
        model.appearance = .light
        XCTAssertEqual(app.appearance?.name, .aqua)
        XCTAssertEqual(content?.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]), .aqua)
        model.appearance = .system
        XCTAssertNil(app.appearance)
        for appearance in [NSAppearance.Name.darkAqua, .aqua, .darkAqua] {
            app.appearance = NSAppearance(named: appearance)
            XCTAssertEqual(content?.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]), appearance)
        }
        XCTAssertFalse(window.isReleasedWhenClosed)
    }
}
