import XCTest
@testable import TinyBrainCore

final class LocalAssistantTests:XCTestCase {
    func testExactDoubleWindowAndHoldEdgesUseTimestampBounds() {
        var gesture = FnGesture()
        gesture.press(at: 0.9)
        XCTAssertNil(gesture.release(at: 1.0))
        gesture.press(at: 1.35)
        XCTAssertEqual(gesture.release(at: 1.4), .reply)
        XCTAssertNil(gesture.flush(at: 2.0))

        gesture.press(at: 2.0)
        XCTAssertNil(gesture.release(at: 2.3), "A full 300ms hold is not a short tap")
        XCTAssertNil(gesture.flush(at: 3.0))
    }

    func testReplyContextNeedsARealMessageNotOneStoredWord() {
        XCTAssertFalse(LocalAssistant.replyContextReady(""))
        XCTAssertFalse(LocalAssistant.replyContextReady("Тест"))
        XCTAssertFalse(LocalAssistant.replyContextReady("Кому саме?"))
        XCTAssertTrue(LocalAssistant.replyContextReady("Олена запросила мене на каву завтра"))
    }

    func testReplyPromptUsesNeedContextMarkerAndConcreteNaturalStyle() {
        let prompt = LocalAssistant.systemPrompt(action: .reply, style: .natural)
        XCTAssertTrue(prompt.contains("TINYBRAIN_NEEDS_CONTEXT"))
        XCTAssertTrue(prompt.contains("long dashes"))
        XCTAssertTrue(prompt.contains("slang"))
        XCTAssertFalse(prompt.contains("ask one short clarifying question"))
    }

    func testReplyPromptPrefersStrongestGroundedReplyOverRefusal() {
        let reply = LocalAssistant.systemPrompt(action: .reply, style: .natural)
        XCTAssertTrue(reply.contains("strongest grounded reply"))
        XCTAssertTrue(reply.contains("not a reason to refuse"))
        XCTAssertTrue(reply.contains("latest exchange"))
        XCTAssertTrue(reply.contains("Never invent dates, promises, names or commitments"))
        let complete = LocalAssistant.systemPrompt(action: .complete, style: .natural)
        XCTAssertFalse(complete.contains("strongest grounded reply"))
    }
    func testFnSingleDoubleHoldAndInterrupt() {
        var gesture = FnGesture()
        gesture.press(at:0); XCTAssertNil(gesture.release(at:0.1))
        XCTAssertNil(gesture.flush(at:0.3))
        XCTAssertEqual(gesture.flush(at:0.5),.complete)
        gesture.press(at:1); XCTAssertNil(gesture.release(at:1.1))
        gesture.press(at:1.2); XCTAssertEqual(gesture.release(at:1.25),.reply)
        XCTAssertNil(gesture.flush(at:2))
        gesture.press(at:3); XCTAssertNil(gesture.release(at:4)); XCTAssertNil(gesture.flush(at:5))
        gesture.press(at:6); _ = gesture.release(at:6.1); gesture.cancel(); XCTAssertNil(gesture.flush(at:7))
    }

    func testSecondFnTapCountsFromItsPressStart() {
        var gesture = FnGesture()
        gesture.press(at:10.00)
        XCTAssertNil(gesture.release(at:10.08))

        gesture.press(at:10.40) // 0.32 seconds after first release
        XCTAssertNil(gesture.flush(at:10.46)) // the single-tap timer cannot flush while tap two is held
        XCTAssertEqual(gesture.release(at:10.48), .reply) // short tap ends 0.40 after first release
        XCTAssertNil(gesture.flush(at:11.0))
    }

    func testFnTapOutsideWindowRemainsSingleAndLongSecondTapCancels() {
        var late = FnGesture()
        late.press(at:10.00)
        XCTAssertNil(late.release(at:10.08))
        late.press(at:10.44) // second press starts 0.36 seconds after first release
        XCTAssertNil(late.release(at:10.52))
        XCTAssertEqual(late.flush(at:10.90), .complete)

        var held = FnGesture()
        held.press(at:20.00)
        XCTAssertNil(held.release(at:20.08))
        held.press(at:20.20)
        XCTAssertNil(held.release(at:20.51)) // second tap lasted over 300 ms
        XCTAssertNil(held.flush(at:21.0))
    }

    func testFnGestureRejectsBackwardsAndNonfiniteTimes() {
        var backwards = FnGesture()
        backwards.press(at:10.00)
        XCTAssertNil(backwards.release(at:10.08))
        backwards.press(at:10.00) // malformed event time precedes the first release
        XCTAssertNil(backwards.release(at:10.10))
        XCTAssertNil(backwards.flush(at:11.0))

        var nonfinitePress = FnGesture()
        nonfinitePress.press(at:.nan)
        XCTAssertNil(nonfinitePress.release(at:10.10))
        XCTAssertNil(nonfinitePress.flush(at:11.0))

        var nonfiniteFlush = FnGesture()
        nonfiniteFlush.press(at:30.0)
        XCTAssertNil(nonfiniteFlush.release(at:30.1))
        XCTAssertNil(nonfiniteFlush.flush(at:.infinity))
    }
    func testLocalProofAndPayloadBounds() throws {
        let local:[String:Any] = ["details":["format":"gguf"],"model_info":["general.architecture":"gemma"]]
        XCTAssertTrue(LocalAssistant.isLocal(status:["cloud":["disabled":true]],model:local))
        XCTAssertFalse(LocalAssistant.isLocal(status:["cloud":["disabled":false]],model:local))
        XCTAssertFalse(LocalAssistant.isLocal(status:[:],model:local))
        var remote=local; remote["remote_host"]="https://example.com"
        XCTAssertFalse(LocalAssistant.isLocal(status:["cloud":["disabled":true]],model:remote))
        let payload = LocalAssistant.context(before:String(repeating:"x",count:9000),after:"tail",screen:String(repeating:"y",count:20000),sources:[])
        XCTAssertLessThan(payload.count,12000)
        XCTAssertTrue(payload.contains("tail"))
    }
}
