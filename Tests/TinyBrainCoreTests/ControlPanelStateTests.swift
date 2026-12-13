import XCTest
@testable import TinyBrainCore

final class ControlPanelStateTests: XCTestCase {
    func testPermissionLossCannotLookEnabled() {
        XCTAssertEqual(ControlPanelState.suggestions(enabled:true,accessibilityTrusted:false),.permissionRequired)
        XCTAssertEqual(ControlPanelState.suggestions(enabled:false,accessibilityTrusted:true),.paused)
        XCTAssertEqual(ControlPanelState.suggestions(enabled:true,accessibilityTrusted:true),.ready)
    }
    func testSyncDistinguishesMissingSourcePauseAndCurrentWork() {
        XCTAssertEqual(ControlPanelState.sync(sourceAvailable:false,enabled:true,importing:false),.unavailable)
        XCTAssertEqual(ControlPanelState.sync(sourceAvailable:true,enabled:false,importing:false),.paused)
        XCTAssertEqual(ControlPanelState.sync(sourceAvailable:true,enabled:false,importing:true),.working)
        XCTAssertEqual(ControlPanelState.sync(sourceAvailable:true,enabled:true,importing:false),.ready)
    }
    func testModelListIsNotProofThatSelectedModelExists() {
        XCTAssertEqual(ControlPanelState.model("missing",available:["local"],refreshing:false),.unavailable)
        XCTAssertEqual(ControlPanelState.model("local",available:["local"],refreshing:true),.working)
        XCTAssertEqual(ControlPanelState.model("local",available:["local"],refreshing:false),.ready)
        XCTAssertEqual(ControlPanelState.model("",available:[""],refreshing:false),.unavailable)
    }
    func testStateTitlesAreNonEmptyAndLocalized() {
        XCTAssertEqual(ControlPanelState.ready.title, "Доступно")
        XCTAssertEqual(ControlPanelState.working.title, "Перевіряю…")
        XCTAssertEqual(ControlPanelState.paused.title, "Вимкнено")
        XCTAssertEqual(ControlPanelState.permissionRequired.title, "Потрібен дозвіл")
        XCTAssertEqual(ControlPanelState.unavailable.title, "Недоступно")
    }
}
