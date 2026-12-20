import CoreGraphics
import DesktopCore
@testable import MacRemote
import XCTest

final class RemoteInputTests: XCTestCase {
    private let bounds = CGRect(x: -1440, y: 200, width: 1440, height: 900)

    func testModifiedKeyRepeatAndReleaseOrder() throws {
        var posted = [CGEvent]()
        let input = RemoteInput(authorized: { true }, deliver: { posted.append($0) })
        let shift = CGEventFlags.maskShift.rawValue
        try input.post(Input(.flags, code: 56, flags: shift), in: bounds)
        try input.post(Input(.keyDown, code: 12, flags: shift), in: bounds)
        try input.post(Input(.keyDown, code: 12, flags: shift), in: bounds)
        try input.post(Input(.keyUp, code: 12, flags: shift), in: bounds)
        try input.post(Input(.flags, code: 56), in: bounds)
        input.releaseAll()
        XCTAssertFalse(input.hasHeldInput)
        XCTAssertEqual(posted.map(\.type), [.flagsChanged, .keyDown, .keyDown, .keyUp, .flagsChanged])
        XCTAssertEqual(posted.map { $0.getIntegerValueField(.keyboardEventKeycode) }, [56, 12, 12, 12, 56])
        XCTAssertEqual(posted.map { $0.getIntegerValueField(.keyboardEventAutorepeat) }, [0, 0, 1, 0, 0])
        XCTAssertEqual(posted.map { $0.flags.contains(.maskShift) }, [true, true, true, true, false])
    }

    func testSecondaryClickDragScrollAndFocusLoss() throws {
        var posted = [CGEvent]()
        let input = RemoteInput(authorized: { true }, deliver: { posted.append($0) })
        try input.post(Input(.down, x: 0.5, y: 0.25, code: 1, clicks: 2), in: bounds)
        try input.post(Input(.move, x: 1, y: 1), in: bounds)
        input.releaseAll()
        input.releaseAll()
        try input.post(Input(.up, code: 1), in: bounds)
        try input.post(Input(.scroll, x: 0, y: 0, dx: -20, dy: 32), in: bounds)
        XCTAssertEqual(posted.map(\.type), [.rightMouseDown, .rightMouseDragged, .rightMouseUp, .scrollWheel])
        XCTAssertEqual(posted.first?.getIntegerValueField(.mouseEventClickState), 2)
        XCTAssertEqual(posted.map(\.location), [
            CGPoint(x: -720, y: 425), CGPoint(x: -1, y: 1099),
            CGPoint(x: -1, y: 1099), CGPoint(x: -1440, y: 200)
        ])
        XCTAssertEqual(posted.last?.getIntegerValueField(.scrollWheelEventPointDeltaAxis1), 32)
        XCTAssertEqual(posted.last?.getIntegerValueField(.scrollWheelEventPointDeltaAxis2), -20)
        XCTAssertFalse(input.hasHeldInput)
    }
}
