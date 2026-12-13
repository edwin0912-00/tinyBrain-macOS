import XCTest
import AppKit
import TinyBrainCore
@testable import TinyBrain

@MainActor final class AssistantShortcutTests:XCTestCase {
    func testShortcutWrapperRejectsExactThreeHundredMillisecondHold() {
        var gesture = AssistantShortcutGesture()
        let binding = AssistantShortcut.fn
        XCTAssertEqual(gesture.observe(type: .flagsChanged, keyCode: 63, flags: .maskSecondaryFn, at: 2.0, binding: binding), .pressed)
        XCTAssertEqual(gesture.observe(type: .flagsChanged, keyCode: 63, flags: [], at: 2.3, binding: binding), .rejected)
        XCTAssertNil(gesture.flush(at: 3.0))
    }

    func testLeavingPanelStopsLearningWithoutChangingSavedKey() {
        let suite = "panel-shortcut-" + UUID().uuidString
        let preferences = UserDefaults(suiteName: suite)!
        defer { preferences.removePersistentDomain(forName: suite) }
        let controller = AutocompleteController(preferences: preferences)
        defer { controller.stop() }
        let original = controller.shortcut
        controller.beginShortcutCheck(learning: true)
        controller.finishShortcutCheck()
        XCTAssertFalse(controller.isLearningShortcut)
        XCTAssertFalse(controller.isCheckingShortcut)
        XCTAssertFalse(controller.observeShortcutCheck(type: .keyDown, keyCode: 0, flags: [], source: "Fixture", keyLabel: "a"))
        XCTAssertEqual(controller.shortcut, original)
        XCTAssertEqual(AssistantShortcut.load(from: preferences), original)
    }

    func testFieldChangeStartsAutomaticPreviewWithoutKeyboardEvent() {
        let controller=AutocompleteController()
        defer { controller.stop() }
        controller.enabled=true; controller.setAutomaticEnabled(true)
        controller.automaticPropose={ _,_,_ in nil }
        controller.observedInputChanged()
        XCTAssertEqual(controller.automaticPreviewState,.preparing)
        controller.setAutomaticEnabled(false)
        controller.observedInputChanged()
        XCTAssertEqual(controller.automaticPreviewState,.idle)
    }

    func testBrowserModeQueryUsesOnlyVerifiedInstalledAdapterTargets() {
        XCTAssertEqual(BrowserMetadataHelper.browserModeQueryTarget("company.thebrowser.browser"),"company.thebrowser.Browser")
        XCTAssertEqual(BrowserMetadataHelper.browserModeQueryTarget("com.google.chrome"),"com.google.Chrome")
        XCTAssertNil(BrowserMetadataHelper.browserModeQueryTarget("com.apple.Safari"))
        XCTAssertNil(BrowserMetadataHelper.browserModeQueryTarget("malicious\" app"))
        XCTAssertFalse(BrowserMetadataHelper.browserAutomationPermissionGranted("unknown.app"))
    }
    func testDelayedDeliveryUsesPhysicalEventTimesForTapDuration() throws {
        var gesture=AssistantShortcutGesture()
        for (type,stamp,flags,expected) in [
            (CGEventType.flagsChanged,UInt64(10_000_000_000),CGEventFlags.maskSecondaryFn,AssistantShortcutGesture.Event.pressed),
            (.flagsChanged,UInt64(10_080_000_000),CGEventFlags(),.released(nil))
        ] {
            let event=try XCTUnwrap(CGEvent(keyboardEventSource:nil,virtualKey:63,keyDown:true))
            event.type=type; event.timestamp=stamp; event.flags=flags
            XCTAssertEqual(gesture.observe(type:type,keyCode:63,flags:flags,at:AutocompleteController.keyboardEventTime(event),binding:.fn),expected)
        }
        XCTAssertEqual(gesture.flush(at:10.5),.complete)
    }

    func testDoubleFnCountsSecondPressInsideWindowEvenWhenReleaseFallsOutside() {
        var gesture=AssistantShortcutGesture()
        XCTAssertEqual(
            gesture.observe(type:.flagsChanged,keyCode:63,flags:.maskSecondaryFn,at:10.00,binding:.fn),
            .pressed
        )
        XCTAssertEqual(
            gesture.observe(type:.flagsChanged,keyCode:63,flags:[],at:10.08,binding:.fn),
            .released(nil)
        )
        XCTAssertEqual(
            gesture.observe(type:.flagsChanged,keyCode:63,flags:.maskSecondaryFn,at:10.40,binding:.fn),
            .pressed
        )
        XCTAssertNil(gesture.flush(at:10.46))
        XCTAssertEqual(
            gesture.observe(type:.flagsChanged,keyCode:63,flags:[],at:10.48,binding:.fn),
            .released(.reply)
        )
        XCTAssertNil(gesture.flush(at:11.0))
    }

    func testRawTapDispatchReturnsBeforeFieldOrUIHandling() async throws {
        let controller=AutocompleteController()
        defer { controller.stop() }
        controller.enabled=true
        let event=try XCTUnwrap(CGEvent(keyboardEventSource:nil,virtualKey:63,keyDown:true))
        event.type = .flagsChanged; event.flags = .maskSecondaryFn
        var delivered=false
        XCTAssertFalse(controller.dispatchEvent(type:.flagsChanged,event:event) { _,_ in delivered=true; return false })
        XCTAssertFalse(delivered, "Raw callback must not run field/UI handling synchronously")
        let done=expectation(description:"deferred event")
        DispatchQueue.main.async { done.fulfill() }
        await fulfillment(of:[done],timeout:1)
        XCTAssertTrue(delivered)
    }

    func testReplayedInputBypassesBothSystemAndEditorShortcutRoutes() throws {
        let controller=AutocompleteController()
        defer { controller.stop() }
        let event=try XCTUnwrap(CGEvent(keyboardEventSource:nil,virtualKey:49,keyDown:true))
        event.setIntegerValueField(.eventSourceUserData,value:0x5442_524E)
        var delivered=false
        XCTAssertFalse(controller.dispatchEvent(type:.keyDown,event:event) { _,_ in delivered=true; return false })
        XCTAssertFalse(delivered)
        let editor=WritingInlineTextView()
        editor.shortcutBinding={ AssistantShortcut(keyCode:49,modifiers:0,label:"Space") }
        let native=try XCTUnwrap(NSEvent(cgEvent:event))
        XCTAssertNotNil(controller.routeLocalShortcut(native,responder:editor))
        XCTAssertFalse(editor.isGesturePending)
    }

    func testRawGateDoesNotStealTabWithoutAnInsertableSuggestion() throws {
        let controller=AutocompleteController()
        defer { controller.stop() }
        controller.enabled=true
        controller.showShortcutFeedback("fixture",failure:true)
        let event=try XCTUnwrap(CGEvent(keyboardEventSource:nil,virtualKey:48,keyDown:true))
        XCTAssertFalse(controller.dispatchEvent(type:.keyDown,event:event) { _,_ in false })
    }
    func testFnKeyDownAndKeyUpRouteDoubleTapInBothRealEditors() {
        let suite="shortcut-tests-"+UUID().uuidString
        let prefs=UserDefaults(suiteName:suite)!
        defer { prefs.removePersistentDomain(forName:suite) }
        let session=AssistantSession(preferences:prefs)
        let assistant=AssistantTextView()
        assistant.session=session; session.editor=assistant
        assistant.shortcutBinding={ .fn }; assistant.recordingBusy={ false }
        session.context="one" // no provider call
        let choice=ModelChoice(channel:.ollama,model:"fixture",title:"Fixture")
        session.availableReplyModels=[choice]; session.replyRoute=choice.id
        let writing=WritingInlineTextView()
        writing.shortcutBinding={ .fn }; writing.isAudioRecordingBusyCheck={ false }
        var actions:[AssistantAction]=[]
        writing.onFnAction={ actions.append($0) }
        let now=ProcessInfo.processInfo.systemUptime
        for (type,time) in [(NSEvent.EventType.keyDown,now),( .keyUp,now+0.08),( .keyDown,now+0.18),( .keyUp,now+0.25)] {
            let event=NSEvent.keyEvent(with:type,location:.zero,modifierFlags:[],timestamp:time,
                windowNumber:0,context:nil,characters:"",charactersIgnoringModifiers:"",isARepeat:false,keyCode:63)!
            if type == .keyDown { assistant.keyDown(with:event); writing.keyDown(with:event) }
            else { assistant.keyUp(with:event); writing.keyUp(with:event) }
        }
        XCTAssertEqual(session.action,.reply)
        XCTAssertTrue(session.status.contains("Потрібен контекст"))
        XCTAssertEqual(actions,[.reply])
        XCTAssertFalse(writing.isGesturePending)
    }

    func testDuplicateFnDeliveryAndRepeatDoNotCreateExtraTaps() {
        var gesture=AssistantShortcutGesture()
        XCTAssertEqual(gesture.observe(type:.flagsChanged,keyCode:63,flags:.maskSecondaryFn,at:10,binding:.fn),.pressed)
        XCTAssertEqual(gesture.observe(type:.keyDown,keyCode:63,flags:[],at:10.01,binding:.fn),.pressed)
        XCTAssertEqual(gesture.observe(type:.keyUp,keyCode:63,flags:[],at:10.08,binding:.fn),.released(nil))
        XCTAssertNil(gesture.observe(type:.flagsChanged,keyCode:63,flags:[],at:10.09,binding:.fn))
        XCTAssertEqual(gesture.flush(at:10.5),.complete)
        XCTAssertNil(gesture.flush(at:10.8))
    }

    func testCapturePersistsSingleKeysAndRefusesAcceptanceKeys() {
        let suite="shortcut-tests-"+UUID().uuidString
        let prefs=UserDefaults(suiteName:suite)!
        defer { prefs.removePersistentDomain(forName:suite) }
        let binding=AssistantShortcut.capture(type:.flagsChanged,keyCode:61,flags:.maskAlternate)!
        binding.save(to:prefs)
        XCTAssertEqual(AssistantShortcut.load(from:prefs),binding)
        XCTAssertEqual(AssistantShortcut.capture(type:.keyDown,keyCode:0,flags:[],keyLabel:"a")?.label,"A")
        XCTAssertEqual(AssistantShortcut.capture(type:.keyDown,keyCode:49,flags:[],keyLabel:" ")?.label,"Space")
        XCTAssertNil(AssistantShortcut.capture(type:.keyDown,keyCode:48,flags:.maskCommand))
        let single=AssistantShortcut(keyCode:0,modifiers:0,label:"A")
        single.save(to:prefs)
        XCTAssertEqual(AssistantShortcut.load(from:prefs),single)
        for code:Int64 in [48,53,36,76] {
            XCTAssertNil(AssistantShortcut.capture(type:.keyDown,keyCode:code,flags:[]))
        }
    }

    func testLearningSpaceWithoutComboEndsRecordingAndPersists() {
        let suite="single-space-"+UUID().uuidString
        let prefs=UserDefaults(suiteName:suite)!
        defer { prefs.removePersistentDomain(forName:suite) }
        let controller=AutocompleteController(preferences:prefs)
        defer { controller.stop() }
        controller.beginShortcutCheck(learning:true)
        XCTAssertTrue(controller.observeShortcutCheck(type:.keyDown,keyCode:49,flags:[],source:"Fixture",keyLabel:" "))
        XCTAssertFalse(controller.isLearningShortcut)
        XCTAssertEqual(controller.shortcut.label,"Space")
        XCTAssertEqual(AssistantShortcut.load(from:prefs),controller.shortcut)
    }

    func testSingleLetterRoutesActualWritingEditorWithoutTypingIt() {
        let binding=AssistantShortcut(keyCode:0,modifiers:0,label:"A")
        let editor=WritingInlineTextView()
        editor.shortcutBinding={ binding }; editor.isAudioRecordingBusyCheck={ false }
        var actions:[AssistantAction]=[]; editor.onFnAction={ actions.append($0) }
        let now=ProcessInfo.processInfo.systemUptime
        for (type,time) in [(NSEvent.EventType.keyDown,now),(.keyUp,now+0.08),(.keyDown,now+0.18),(.keyUp,now+0.25)] {
            let event=NSEvent.keyEvent(with:type,location:.zero,modifierFlags:[],timestamp:time,
                windowNumber:0,context:nil,characters:"a",charactersIgnoringModifiers:"a",isARepeat:false,keyCode:0)!
            if type == .keyDown { editor.keyDown(with:event) } else { editor.keyUp(with:event) }
        }
        XCTAssertEqual(actions,[.reply])
        XCTAssertEqual(editor.string,"")
    }

    func testChordReleaseStillRecognizedAfterModifierLiftsAndHoldIsRejected() {
        let binding=AssistantShortcut(keyCode:40,modifiers:CGEventFlags.maskCommand.rawValue,label:"⌘K")
        var gesture=AssistantShortcutGesture()
        XCTAssertEqual(gesture.observe(type:.keyDown,keyCode:40,flags:.maskCommand,at:10,binding:binding),.pressed)
        XCTAssertEqual(gesture.observe(type:.keyUp,keyCode:40,flags:[],at:10.1,binding:binding),.released(nil))
        XCTAssertEqual(gesture.flush(at:10.5),.complete)
        _ = gesture.observe(type:.keyDown,keyCode:40,flags:.maskCommand,at:11,binding:binding)
        XCTAssertEqual(gesture.observe(type:.keyUp,keyCode:40,flags:[],at:11.6,binding:binding),.rejected)
        XCTAssertNil(gesture.flush(at:12))
    }

    func testActualDiagnosticSeamReportsTapWithoutCallingGeneration() {
        let suite="shortcut-tests-"+UUID().uuidString
        let prefs=UserDefaults(suiteName:suite)!
        defer { prefs.removePersistentDomain(forName:suite) }
        let controller=AutocompleteController(preferences:prefs)
        defer { controller.stop() }
        var modelCalls=0
        controller.propose={ _,_ in modelCalls += 1; return nil }
        controller.beginShortcutCheck(learning:false)
        XCTAssertFalse(controller.observeShortcutCheck(type:.keyDown,keyCode:0,flags:[],source:"Fixture"))
        XCTAssertTrue(controller.isCheckingShortcut)
        XCTAssertTrue(controller.observeShortcutCheck(type:.keyDown,keyCode:63,flags:[],source:"Системний монітор"))
        XCTAssertTrue(controller.shortcutDiagnostic.contains("keyDown"))
        XCTAssertTrue(controller.observeShortcutCheck(type:.keyUp,keyCode:63,flags:[],source:"Системний монітор"))
        XCTAssertTrue(controller.shortcutDiagnostic.contains("натиснута й відпущена"))
        XCTAssertFalse(controller.isCheckingShortcut)
        XCTAssertEqual(modelCalls,0)
    }

    func testChosenModifierRoutesWritingAndRejectsExtraModifierOnRelease() {
        let binding=AssistantShortcut.presets[1]
        let editor=WritingInlineTextView()
        editor.shortcutBinding={ binding }; editor.isAudioRecordingBusyCheck={ false }
        var actions:[AssistantAction]=[]; editor.onFnAction={ actions.append($0) }
        let now=ProcessInfo.processInfo.systemUptime
        for (flags,time) in [(NSEvent.ModifierFlags.option,now),([],now+0.08),(.option,now+0.18),([],now+0.25)] {
            let event=NSEvent.keyEvent(with:.flagsChanged,location:.zero,modifierFlags:flags,timestamp:time,
                windowNumber:0,context:nil,characters:"",charactersIgnoringModifiers:"",isARepeat:false,keyCode:61)!
            editor.flagsChanged(with:event)
        }
        XCTAssertEqual(actions,[.reply])
        var gesture=AssistantShortcutGesture()
        _ = gesture.observe(type:.flagsChanged,keyCode:63,flags:.maskSecondaryFn,at:10,binding:.fn)
        XCTAssertEqual(gesture.observe(type:.flagsChanged,keyCode:63,flags:.maskCommand,at:10.1,binding:.fn),.rejected)
        XCTAssertNil(gesture.flush(at:11))
    }

    func testRecorderWaitsForModifierReleaseSoItCanCaptureAChord() {
        let suite="shortcut-tests-"+UUID().uuidString
        let prefs=UserDefaults(suiteName:suite)!
        defer { prefs.removePersistentDomain(forName:suite) }
        let controller=AutocompleteController(preferences:prefs)
        defer { controller.stop() }
        controller.beginShortcutCheck(learning:true)
        _ = controller.observeShortcutCheck(type:.flagsChanged,keyCode:54,flags:.maskCommand,source:"Fixture")
        XCTAssertTrue(controller.isLearningShortcut)
        _ = controller.observeShortcutCheck(type:.keyDown,keyCode:40,flags:.maskCommand,source:"Fixture",keyLabel:"k")
        XCTAssertFalse(controller.isLearningShortcut)
        XCTAssertEqual(controller.shortcut.label,"⌘K")
        XCTAssertEqual(AssistantShortcut.load(from:prefs),controller.shortcut)
        controller.beginShortcutCheck(learning:true)
        _ = controller.observeShortcutCheck(type:.flagsChanged,keyCode:61,flags:.maskAlternate,source:"Fixture")
        _ = controller.observeShortcutCheck(type:.flagsChanged,keyCode:61,flags:[],source:"Fixture")
        XCTAssertEqual(controller.shortcut,AssistantShortcut.presets[1])
        controller.beginShortcutCheck(learning:true)
        _ = controller.observeShortcutCheck(type:.flagsChanged,keyCode:54,flags:.maskCommand,source:"Fixture")
        _ = controller.observeShortcutCheck(type:.keyDown,keyCode:48,flags:.maskCommand,source:"Fixture")
        _ = controller.observeShortcutCheck(type:.flagsChanged,keyCode:54,flags:[],source:"Fixture")
        XCTAssertTrue(controller.isLearningShortcut)
        XCTAssertEqual(controller.shortcut,AssistantShortcut.presets[1])
    }

    func testCommandChordUsesActualLocalMonitorRouteInFocusedEditor() {
        _ = NSApplication.shared
        let suite="shortcut-tests-"+UUID().uuidString
        let prefs=UserDefaults(suiteName:suite)!
        defer { prefs.removePersistentDomain(forName:suite) }
        let session=AssistantSession(preferences:prefs)
        let controller=AutocompleteController(preferences:prefs)
        let editor=AssistantTextView(frame:NSRect(x:0,y:0,width:400,height:170))
        editor.session=session; session.editor=editor; editor.recordingBusy={ false }
        editor.shortcutBinding={ AssistantShortcut(keyCode:40,modifiers:CGEventFlags.maskCommand.rawValue,label:"⌘K") }
        let choice=ModelChoice(channel:.ollama,model:"fixture",title:"Fixture")
        session.availableReplyModels=[choice]; session.replyRoute=choice.id; session.context="one"
        let window=NSWindow(contentRect:editor.frame,styleMask:[.borderless],backing:.buffered,defer:false)
        window.contentView=editor; XCTAssertTrue(window.makeFirstResponder(editor))
        defer { window.orderOut(nil) }
        let now=ProcessInfo.processInfo.systemUptime
        for (type,time) in [(NSEvent.EventType.keyDown,now),(.keyUp,now+0.08),(.keyDown,now+0.18),(.keyUp,now+0.25)] {
            let event=NSEvent.keyEvent(with:type,location:.zero,modifierFlags:.command,timestamp:time,
                windowNumber:window.windowNumber,context:nil,characters:"k",charactersIgnoringModifiers:"k",isARepeat:false,keyCode:40)!
            XCTAssertNil(controller.routeLocalShortcut(event))
        }
        XCTAssertEqual(session.action,.reply)
        XCTAssertTrue(session.status.contains("Потрібен контекст"))
    }

    func testHIDFnEventsConvertAndReachOwnEditorWithoutAppKitDelivery() throws {
        let controller=AutocompleteController()
        let editor=WritingInlineTextView()
        editor.shortcutBinding={ .fn }; editor.isAudioRecordingBusyCheck={ false }
        var actions:[AssistantAction]=[]; editor.onFnAction={ actions.append($0) }
        let now=ProcessInfo.processInfo.systemUptime
        for (down,time) in [(true,now),(false,now+0.08),(true,now+0.18),(false,now+0.25)] {
            let event=try XCTUnwrap(CGEvent(keyboardEventSource:nil,virtualKey:63,keyDown:down))
            event.type = .flagsChanged
            event.flags = down ? .maskSecondaryFn : []
            event.timestamp=UInt64(time*1_000_000_000)
            let native=try XCTUnwrap(NSEvent(cgEvent:event))
            XCTAssertNil(controller.routeLocalShortcut(native,responder:editor))
        }
        XCTAssertEqual(actions,[.reply])
    }
}
