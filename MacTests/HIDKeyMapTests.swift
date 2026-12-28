import CoreGraphics
import XCTest

final class HIDKeyMapTests: XCTestCase {
    func testTrackpadCoordinatesStayOnTheSelectedDisplay() {
        let main = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        let extended = CGRect(x: -1194, y: 0, width: 1194, height: 834)
        XCTAssertEqual(InputInjector.pointerLocation(x: 0.5, y: 0.5, in: main), CGPoint(x: 960, y: 540))
        XCTAssertEqual(InputInjector.pointerLocation(x: 0.5, y: 0.5, in: extended), CGPoint(x: -597, y: 417))
        XCTAssertEqual(InputInjector.pointerLocation(x: 1, y: 1, in: extended), CGPoint(x: -1, y: 833))
        XCTAssertEqual(InputInjector.pointerLocation(x: -0.3, y: 1.3, in: main), CGPoint(x: 0, y: 1079))
    }

    func testCrossScreenPointerOnlyCrossesTheSharedEdge() {
        let main = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        let ipad = CGRect(x: -1194, y: 120, width: 1194, height: 834)
        func move(_ x: Double, _ y: Double, dx: Double, dy: Double = 0) -> CGPoint {
            InputInjector.crossScreenLocation(from: CGPoint(x: x, y: y), dx: dx, dy: dy,
                                               extended: ipad, main: main)
        }
        XCTAssertEqual(move(-300, 400, dx: 30), CGPoint(x: -270, y: 400))
        XCTAssertEqual(move(-3, 400, dx: 8), CGPoint(x: 5, y: 400))
        XCTAssertEqual(move(135, 400, dx: -24), CGPoint(x: 111, y: 400))
        XCTAssertEqual(move(4, 400, dx: -10), CGPoint(x: -6, y: 400))
        XCTAssertEqual(move(4, 1000, dx: -10), CGPoint(x: 0, y: 1000))
        // The end point is on the iPad but the motion hits the shared axis
        // below that display, so stay on the Mac instead of jumping across.
        XCTAssertEqual(move(2, 1010, dx: -20, dy: -100), CGPoint(x: 0, y: 910))
        let above = CGRect(x: 320, y: -834, width: 1194, height: 834)
        XCTAssertEqual(InputInjector.crossScreenLocation(from: CGPoint(x: 500, y: -4), dx: 0, dy: 10,
                                                         extended: above, main: main), CGPoint(x: 500, y: 6))
    }

    func testMapsCommonLettersDigitsAndEditingKeys() {
        XCTAssertEqual(HIDKeyMap.macKeyCode(forHID: 0x04), 0x00) // A
        XCTAssertEqual(HIDKeyMap.macKeyCode(forHID: 0x06), 0x08) // C
        XCTAssertEqual(HIDKeyMap.macKeyCode(forHID: 0x19), 0x09) // V
        XCTAssertEqual(HIDKeyMap.macKeyCode(forHID: 0x1E), 0x12) // 1
        XCTAssertEqual(HIDKeyMap.macKeyCode(forHID: 0x27), 0x1D) // 0
        XCTAssertEqual(HIDKeyMap.macKeyCode(forHID: 0x28), 0x24) // Return
        XCTAssertEqual(HIDKeyMap.macKeyCode(forHID: 0x29), 0x35) // Escape
        XCTAssertEqual(HIDKeyMap.macKeyCode(forHID: 0x2A), 0x33) // Backspace
        XCTAssertEqual(HIDKeyMap.macKeyCode(forHID: 0x2B), 0x30) // Tab
        XCTAssertEqual(HIDKeyMap.macKeyCode(forHID: 0x2C), 0x31) // Space
        XCTAssertEqual(HIDKeyMap.macKeyCode(forHID: 0x4C), 0x75) // Forward Delete
        XCTAssertEqual(HIDKeyMap.macKeyCode(forHID: 0x4F), 0x7C) // Right Arrow
        XCTAssertEqual(HIDKeyMap.macKeyCode(forHID: 0x50), 0x7B) // Left Arrow
        XCTAssertEqual(HIDKeyMap.macKeyCode(forHID: 0x51), 0x7D) // Down Arrow
        XCTAssertEqual(HIDKeyMap.macKeyCode(forHID: 0x52), 0x7E) // Up Arrow
        XCTAssertNil(HIDKeyMap.macKeyCode(forHID: 0x00))
    }

    func testMapsModifierKeysAndIdentifiesNonRepeatingKeys() {
        let modifierHIDs: [(Int, CGKeyCode, CGEventFlags)] = [
            (0xE0, 0x3B, .maskControl),
            (0xE1, 0x38, .maskShift),
            (0xE2, 0x3A, .maskAlternate),
            (0xE3, 0x37, .maskCommand),
            (0xE4, 0x3E, .maskControl),
            (0xE5, 0x3C, .maskShift),
            (0xE6, 0x3D, .maskAlternate),
            (0xE7, 0x36, .maskCommand),
            (0x39, 0x39, .maskAlphaShift),
        ]
        for (hid, expectedCode, expectedFlag) in modifierHIDs {
            let code = HIDKeyMap.macKeyCode(forHID: hid)
            XCTAssertEqual(code, expectedCode)
            XCTAssertEqual(code.flatMap(HIDKeyMap.modifierFlag(forMacKeyCode:)), expectedFlag)
            XCTAssertTrue(code.map(HIDKeyMap.isModifierOrLock) ?? false)
        }
        XCTAssertFalse(HIDKeyMap.isModifierOrLock(0x00)) // A repeats
        XCTAssertFalse(HIDKeyMap.isModifierOrLock(0x33)) // Backspace repeats
    }

    func testConvertsRemoteModifiersBitmaskToCGEventFlags() {
        let all = RemoteModifiers.shift
            | RemoteModifiers.control
            | RemoteModifiers.alternate
            | RemoteModifiers.command
            | RemoteModifiers.capsLock
        let flags = HIDKeyMap.cgEventFlags(fromRemote: all)
        XCTAssertTrue(flags.contains(.maskShift))
        XCTAssertTrue(flags.contains(.maskControl))
        XCTAssertTrue(flags.contains(.maskAlternate))
        XCTAssertTrue(flags.contains(.maskCommand))
        XCTAssertTrue(flags.contains(.maskAlphaShift))
        XCTAssertTrue(HIDKeyMap.cgEventFlags(fromRemote: 0).isEmpty)
    }

    func testInputInjectorRejectsInvalidPointerAndScrollInputsWithoutTrapping() {
        let injector = InputInjector(displayID: CGMainDisplayID())
        // Negative / out-of-range button numbers and non-finite coords must never trap
        injector.handlePointer(phase: "down", button: -1, x: 0.5, y: 0.5, modifiers: 0)
        injector.handlePointer(phase: "up", button: 99, x: 0.5, y: 0.5, modifiers: 0)
        injector.handlePointer(phase: "move", button: 0, x: .nan, y: .infinity, modifiers: 0)
        injector.handleScroll(dx: .nan, dy: .infinity, modifiers: 0)
        injector.handleScroll(dx: 500_000, dy: -500_000, modifiers: 0)
        injector.releaseAllKeys()
    }
}
