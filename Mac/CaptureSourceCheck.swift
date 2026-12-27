import CoreGraphics
import Foundation

/// Watches that a running capture still delivers its own display (#391).
///
/// After a sleep with two receivers, a stream started on one virtual display
/// kept running but delivered the other display's picture, aspect-fit into
/// its own output size. Nothing on our side errors when that happens, so the
/// only witness is SCK's per-frame `screenRect`: the global desktop rect the
/// frame was captured from. Brief disagreement is normal while a display is
/// resized or dragged (the frame and `CGDisplayBounds` update a moment
/// apart); only a mismatch that outlasts `tolerance` counts.
struct CaptureSourceCheck {
    static let tolerance: TimeInterval = 1.5

    private var mismatchSince: Date?
    private var displayBounds: (id: CGDirectDisplayID, rect: CGRect, sampledAt: Date)?

    mutating func expectedBounds(for id: CGDirectDisplayID, now: Date = Date(),
                                 read: (CGDirectDisplayID) -> CGRect = CGDisplayBounds) -> CGRect {
        // Only the display arrangement changes these bounds. Avoid a per-frame
        // WindowServer lookup while preserving the check across moves and resizes.
        if let displayBounds, displayBounds.id == id,
           now.timeIntervalSince(displayBounds.sampledAt) < 0.1 {
            return displayBounds.rect
        }
        let rect = read(id)
        displayBounds = (id, rect, now)
        return rect
    }

    /// Feed one complete frame. Returns true once, when the stream has been
    /// delivering some other rect for longer than `tolerance`; the caller
    /// then re-attaches capture and should start a fresh check.
    mutating func frame(screenRect: CGRect, expected: CGRect, now: Date = Date()) -> Bool {
        guard !screenRect.isEmpty, !expected.isEmpty, screenRect != expected else {
            mismatchSince = nil
            return false
        }
        guard let since = mismatchSince else {
            mismatchSince = now
            return false
        }
        guard now.timeIntervalSince(since) >= Self.tolerance else { return false }
        mismatchSince = nil
        return true
    }
}
