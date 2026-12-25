import Cocoa
import SwiftUI

/// This helps manage the stateful nature of NSCursor hiding and unhiding.
class Cursor {
    private static var counter: UInt = 0

    static var isVisible: Bool {
        counter == 0
    }

    static func hide() {
        counter += 1
        NSCursor.hide()
    }

    /// Unhide the cursor. Returns true if the cursor was previously hidden.
    static func unhide() -> Bool {
        // Its always safe to call unhide when the counter is zero because it
        // won't go negative.
        NSCursor.unhide()

        if counter > 0 {
            counter -= 1
            return true
        }

        return false
    }

    static func unhideCompletely() -> UInt {
        let counter = self.counter
        for _ in 0 ..< counter {
            assert(unhide())
        }
        assert(self.counter == 0)
        return counter
    }
}

enum CursorStyle {
    case `default`
    case grabIdle
    case grabActive
    case horizontalText
    case verticalText
    case link
    case resizeLeft
    case resizeRight
    case resizeUp
    case resizeDown
    case resizeUpDown
    case resizeLeftRight
    case contextMenu
    case crosshair
    case operationNotAllowed
}

extension CursorStyle {
    var cursor: NSCursor {
        switch self {
        case .default:
            return .arrow
        case .grabIdle:
            return .openHand
        case .grabActive:
            return .closedHand
        case .horizontalText:
            return NSCursor.prominentIBeam
        case .verticalText:
            return .iBeamCursorForVerticalLayout
        case .link:
            return .pointingHand
        case .resizeLeft:
            if #available(macOS 15.0, *) {
                return .columnResize(directions: .left)
            } else {
                return .resizeLeft
            }
        case .resizeRight:
            if #available(macOS 15.0, *) {
                return .columnResize(directions: .right)
            } else {
                return .resizeRight
            }
        case .resizeUp:
            if #available(macOS 15.0, *) {
                return .rowResize(directions: .up)
            } else {
                return .resizeUp
            }
        case .resizeDown:
            if #available(macOS 15.0, *) {
                return .rowResize(directions: .down)
            } else {
                return .resizeDown
            }
        case .resizeUpDown:
            if #available(macOS 15.0, *) {
                return .rowResize
            } else {
                return .resizeUpDown
            }
        case .resizeLeftRight:
            if #available(macOS 15.0, *) {
                return .columnResize
            } else {
                return .resizeLeftRight
            }
        case .contextMenu:
            return .contextualMenu
        case .crosshair:
            return .crosshair
        case .operationNotAllowed:
            return .operationNotAllowed
        }
    }
}

extension NSCursor {
    /// The terminal's text pointer: the system I-beam's size and weight,
    /// but orange with a dark outline so it's easier to find on both light
    /// and dark backgrounds. Drawn once; hotspot at the center like `.iBeam`.
    static let prominentIBeam: NSCursor = {
        let size = NSSize(width: 12, height: 22)
        let image = NSImage(size: size, flipped: false) { rect in
            let midX = rect.midX
            let top = rect.maxY - 2
            let bottom = rect.minY + 2
            let serif: CGFloat = 3.5

            let path = NSBezierPath()
            path.move(to: NSPoint(x: midX, y: bottom))
            path.line(to: NSPoint(x: midX, y: top))
            path.move(to: NSPoint(x: midX - serif, y: top))
            path.line(to: NSPoint(x: midX + serif, y: top))
            path.move(to: NSPoint(x: midX - serif, y: bottom))
            path.line(to: NSPoint(x: midX + serif, y: bottom))
            path.lineCapStyle = .round

            NSColor.black.withAlphaComponent(0.85).setStroke()
            path.lineWidth = 3
            path.stroke()

            NSColor(red: 1.0, green: 0.48, blue: 0.0, alpha: 1).setStroke()
            path.lineWidth = 1.25
            path.stroke()
            return true
        }
        return NSCursor(image: image, hotSpot: NSPoint(x: size.width / 2, y: size.height / 2))
    }()
}
