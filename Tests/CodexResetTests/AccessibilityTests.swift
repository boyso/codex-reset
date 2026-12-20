import XCTest
@testable import CodexReset

final class AccessibilityTests: XCTestCase {
    @MainActor
    func testInitialTrustAndChangesWithoutQuotaPolling() {
        var trusted = true
        let model = AppModel(codexHome: temporaryHome, checkAccessibility: { trusted })
        XCTAssertTrue(model.accessibilityAuthorized)
        trusted = false
        model.refreshAccessibility()
        XCTAssertFalse(model.accessibilityAuthorized)
        trusted = true
        model.refreshAccessibility()
        XCTAssertTrue(model.accessibilityAuthorized)
    }

    @MainActor
    func testSettingsActionRechecksAndPublishesGrantBeforeReturning() {
        var trusted = false
        let model = AppModel(codexHome: temporaryHome, checkAccessibility: { trusted })
        XCTAssertFalse(model.accessibilityAuthorized)
        trusted = true
        model.openAccessibilitySettings { XCTFail("Already trusted") }
        XCTAssertTrue(model.accessibilityAuthorized)
    }

    @MainActor
    func testOpeningSettingsDoesNotAssumeGrant() {
        var trusted = true
        let model = AppModel(codexHome: temporaryHome, checkAccessibility: { trusted })
        trusted = false
        var opened = false
        model.openAccessibilitySettings { opened = true }
        XCTAssertTrue(opened)
        XCTAssertFalse(model.accessibilityAuthorized)
        model.refreshAccessibility()
        XCTAssertFalse(model.accessibilityAuthorized)
    }

    private var temporaryHome: String {
        FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).path
    }
}
