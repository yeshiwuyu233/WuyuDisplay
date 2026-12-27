import CoreGraphics
import Foundation

/// Maps USB HID Keyboard/Keypad usage codes (Usage Page 0x07, matching
/// UIKit's `UIKeyboardHIDUsage.rawValue`) to macOS virtual key codes
/// (`CGKeyCode` / Carbon `kVK_*`) and modifier masks.
enum HIDKeyMap {
    /// macOS virtual key code for a USB HID usage code, or nil if unmapped.
    static func macKeyCode(forHID usage: Int) -> CGKeyCode? {
        hidToMac[usage]
    }

    /// The `CGEventFlags` bit owned by a modifier key's macOS key code, if any.
    static func modifierFlag(forMacKeyCode code: CGKeyCode) -> CGEventFlags? {
        switch code {
        case 0x38, 0x3C: return .maskShift          // Left / Right Shift
        case 0x3B, 0x3E: return .maskControl        // Left / Right Control
        case 0x3A, 0x3D: return .maskAlternate      // Left / Right Option
        case 0x37, 0x36: return .maskCommand        // Left / Right Command
        case 0x39:       return .maskAlphaShift     // Caps Lock
        default:         return nil
        }
    }

    /// True for modifier keys and Caps Lock (keys that must not auto-repeat).
    static func isModifierOrLock(_ code: CGKeyCode) -> Bool {
        modifierFlag(forMacKeyCode: code) != nil
    }

    /// Convert the wire `RemoteModifiers` bitmask into macOS `CGEventFlags`.
    static func cgEventFlags(fromRemote modifiers: UInt64) -> CGEventFlags {
        var flags: CGEventFlags = []
        if modifiers & RemoteModifiers.shift != 0     { flags.insert(.maskShift) }
        if modifiers & RemoteModifiers.control != 0   { flags.insert(.maskControl) }
        if modifiers & RemoteModifiers.alternate != 0 { flags.insert(.maskAlternate) }
        if modifiers & RemoteModifiers.command != 0   { flags.insert(.maskCommand) }
        if modifiers & RemoteModifiers.capsLock != 0  { flags.insert(.maskAlphaShift) }
        return flags
    }

    /// Complete USB HID Usage Page 0x07 -> macOS ANSI/ISO `CGKeyCode` table.
    private static let hidToMac: [Int: CGKeyCode] = [
        // Letters (A–Z)
        0x04: 0x00, // A
        0x05: 0x0B, // B
        0x06: 0x08, // C
        0x07: 0x02, // D
        0x08: 0x0E, // E
        0x09: 0x03, // F
        0x0A: 0x05, // G
        0x0B: 0x04, // H
        0x0C: 0x22, // I
        0x0D: 0x26, // J
        0x0E: 0x28, // K
        0x0F: 0x25, // L
        0x10: 0x2E, // M
        0x11: 0x2D, // N
        0x12: 0x1F, // O
        0x13: 0x23, // P
        0x14: 0x0C, // Q
        0x15: 0x0F, // R
        0x16: 0x01, // S
        0x17: 0x11, // T
        0x18: 0x20, // U
        0x19: 0x09, // V
        0x1A: 0x0D, // W
        0x1B: 0x07, // X
        0x1C: 0x10, // Y
        0x1D: 0x06, // Z

        // Top-row digits (1–9, 0)
        0x1E: 0x12, // 1
        0x1F: 0x13, // 2
        0x20: 0x14, // 3
        0x21: 0x15, // 4
        0x22: 0x17, // 5
        0x23: 0x16, // 6
        0x24: 0x1A, // 7
        0x25: 0x1C, // 8
        0x26: 0x19, // 9
        0x27: 0x1D, // 0

        // Control & punctuation
        0x28: 0x24, // Return
        0x29: 0x35, // Escape
        0x2A: 0x33, // Delete (Backspace)
        0x2B: 0x30, // Tab
        0x2C: 0x31, // Space
        0x2D: 0x1B, // -
        0x2E: 0x18, // =
        0x2F: 0x21, // [
        0x30: 0x1E, // ]
        0x31: 0x2A, // \
        0x32: 0x2A, // Non-US # / ~ (mapped to backslash on macOS ANSI/ISO)
        0x33: 0x29, // ;
        0x34: 0x27, // '
        0x35: 0x32, // `
        0x36: 0x2B, // ,
        0x37: 0x2F, // .
        0x38: 0x2C, // /
        0x39: 0x39, // Caps Lock

        // Function keys F1–F12
        0x3A: 0x7A, // F1
        0x3B: 0x78, // F2
        0x3C: 0x63, // F3
        0x3D: 0x76, // F4
        0x3E: 0x60, // F5
        0x3F: 0x61, // F6
        0x40: 0x62, // F7
        0x41: 0x64, // F8
        0x42: 0x65, // F9
        0x43: 0x6D, // F10
        0x44: 0x67, // F11
        0x45: 0x6F, // F12

        // Navigation cluster
        0x49: 0x72, // Insert / Help
        0x4A: 0x73, // Home
        0x4B: 0x74, // Page Up
        0x4C: 0x75, // Forward Delete
        0x4D: 0x77, // End
        0x4E: 0x79, // Page Down
        0x4F: 0x7C, // Right Arrow
        0x50: 0x7B, // Left Arrow
        0x51: 0x7D, // Down Arrow
        0x52: 0x7E, // Up Arrow

        // Keypad
        0x53: 0x47, // Num Lock / Clear
        0x54: 0x4B, // Keypad /
        0x55: 0x43, // Keypad *
        0x56: 0x4E, // Keypad -
        0x57: 0x45, // Keypad +
        0x58: 0x4C, // Keypad Enter
        0x59: 0x53, // Keypad 1
        0x5A: 0x54, // Keypad 2
        0x5B: 0x55, // Keypad 3
        0x5C: 0x56, // Keypad 4
        0x5D: 0x57, // Keypad 5
        0x5E: 0x58, // Keypad 6
        0x5F: 0x59, // Keypad 7
        0x60: 0x5B, // Keypad 8
        0x61: 0x5C, // Keypad 9
        0x62: 0x52, // Keypad 0
        0x63: 0x41, // Keypad .
        0x64: 0x0A, // ISO Section (§ / ±)
        0x67: 0x51, // Keypad =

        // Extended Function keys F13–F20
        0x68: 0x69, // F13
        0x69: 0x6B, // F14
        0x6A: 0x71, // F15
        0x6B: 0x6A, // F16
        0x6C: 0x40, // F17
        0x6D: 0x4F, // F18
        0x6E: 0x50, // F19
        0x6F: 0x5A, // F20

        // Modifiers
        0xE0: 0x3B, // Left Control
        0xE1: 0x38, // Left Shift
        0xE2: 0x3A, // Left Option / Alt
        0xE3: 0x37, // Left Command / GUI
        0xE4: 0x3E, // Right Control
        0xE5: 0x3C, // Right Shift
        0xE6: 0x3D, // Right Option / Alt
        0xE7: 0x36, // Right Command / GUI
    ]
}
