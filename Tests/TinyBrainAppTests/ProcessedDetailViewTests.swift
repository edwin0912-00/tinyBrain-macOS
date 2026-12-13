import XCTest
import SwiftUI
@testable import TinyBrain

final class ProcessedDetailViewTests: XCTestCase {
    func testDiscussionReturnActionEnterSends() {
        // Plain return without modifiers and without marked text sends the message
        let action = DiscussionReturnAction.resolve(modifiers: [], hasMarkedText: false)
        XCTAssertEqual(action, .send)
    }

    func testDiscussionReturnActionShiftEnterInsertsNewline() {
        // Shift+return inserts a newline
        let action = DiscussionReturnAction.resolve(modifiers: .shift, hasMarkedText: false)
        XCTAssertEqual(action, .newline)
    }

    func testDiscussionReturnActionWithMarkedTextAllowsIMEComposition() {
        // When IME is actively composing (hasMarkedText is true), return is handled natively
        let action = DiscussionReturnAction.resolve(modifiers: [], hasMarkedText: true)
        XCTAssertEqual(action, .native)

        let shiftAction = DiscussionReturnAction.resolve(modifiers: .shift, hasMarkedText: true)
        XCTAssertEqual(shiftAction, .native)
    }

    func testDiscussionReturnActionWithOtherModifiersLeavesToNative() {
        // Command+Return, Control+Return, Option+Return should be left to native handling
        XCTAssertEqual(DiscussionReturnAction.resolve(modifiers: .command, hasMarkedText: false), .native)
        XCTAssertEqual(DiscussionReturnAction.resolve(modifiers: .control, hasMarkedText: false), .native)
        XCTAssertEqual(DiscussionReturnAction.resolve(modifiers: .option, hasMarkedText: false), .native)
        XCTAssertEqual(DiscussionReturnAction.resolve(modifiers: [.command, .shift], hasMarkedText: false), .native)
    }
}
