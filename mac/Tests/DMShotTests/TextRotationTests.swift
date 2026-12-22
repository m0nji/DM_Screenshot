import XCTest
import AppKit
@testable import DMShot

final class TextRotationTests: XCTestCase {
    private func text(_ s: String = "Muster", x: CGFloat = 100, y: CGFloat = 100,
                      rotation: CGFloat = 0) -> Annotation {
        Annotation(kind: .text, colorHex: "#EF4444", strokeWidth: 5,
                   x: x, y: y, width: 0, height: 0, text: s, rotation: rotation)
    }

    private func center(_ a: Annotation) -> CGPoint {
        let r = SelectionGeometry.bounds(for: a)
        return SelectionGeometry.rotatedPoint(CGPoint(x: r.midX, y: r.midY), for: a)
    }

    private func assertEqual(_ a: CGPoint, _ b: CGPoint, accuracy: CGFloat = 0.01,
                             file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(a.x, b.x, accuracy: accuracy, file: file, line: line)
        XCTAssertEqual(a.y, b.y, accuracy: accuracy, file: file, line: line)
    }

    // MARK: Geometry

    func testRotatingKeepsCentreAndTurnsClockwise() {
        let a = text()
        let c = center(a)
        // Pointer sweeps from straight above to straight right of the centre.
        let r = SelectionGeometry.rotated(
            a, from: CGPoint(x: c.x, y: c.y - 50), to: CGPoint(x: c.x + 80, y: c.y), coarse: false)
        XCTAssertEqual(r.rotation, 90, accuracy: 0.001)
        assertEqual(center(r), c)
        // Clockwise quarter turn: the text's top-left ends up top-right of the centre.
        XCTAssertGreaterThan(r.x, c.x)
        XCTAssertLessThan(r.y, c.y)
    }

    func testSnapping() {
        XCTAssertEqual(SelectionGeometry.snappedRotation(1.5, coarse: false), 0)
        XCTAssertEqual(SelectionGeometry.snappedRotation(88.5, coarse: false), 90)
        XCTAssertEqual(SelectionGeometry.snappedRotation(37.4, coarse: false), 37.4)
        XCTAssertEqual(SelectionGeometry.snappedRotation(37.6, coarse: true), 45)
        XCTAssertEqual(SelectionGeometry.snappedRotation(270, coarse: false), -90)
        XCTAssertEqual(SelectionGeometry.snappedRotation(-180, coarse: false), 180)
    }

    func testBodyHitFollowsRotation() {
        let a = text("A long line of text", rotation: 90)
        let size = SelectionGeometry.bounds(for: a).size
        // Rotated 90° clockwise around the top-left: the text runs downwards, to the left.
        XCTAssertTrue(SelectionGeometry.bodyHit(
            a, at: CGPoint(x: a.x - size.height / 2, y: a.y + size.width - 5)))
        XCTAssertFalse(SelectionGeometry.bodyHit(
            a, at: CGPoint(x: a.x + size.width - 5, y: a.y + size.height / 2)))
    }

    func testVisualBoundsOfQuarterTurnSwapsSides() {
        let a = text(rotation: 90)
        let size = SelectionGeometry.bounds(for: a).size
        let v = SelectionGeometry.visualBounds(for: a)
        XCTAssertEqual(v.width, size.height, accuracy: 0.01)
        XCTAssertEqual(v.height, size.width, accuracy: 0.01)
        XCTAssertEqual(v.maxX, a.x, accuracy: 0.01)
    }

    func testResizingRotatedTextKeepsOppositeCornerAndAngle() {
        let a = text(rotation: 30)
        let before = SelectionGeometry.frameCorners(for: a)     // TL, TR, BR, BL
        for (handle, dragged, fixed) in [
            (SelectionHandle.topLeft, 0, 2), (.topRight, 1, 3), (.bottomRight, 2, 0), (.bottomLeft, 3, 1),
        ] {
            // Pull the corner away from the opposite one, to twice the diagonal.
            let target = CGPoint(x: 2 * before[dragged].x - before[fixed].x,
                                 y: 2 * before[dragged].y - before[fixed].y)
            let r = SelectionGeometry.resized(a, dragging: handle, to: target)
            XCTAssertEqual(r.rotation, 30)
            XCTAssertEqual(r.strokeWidth, a.strokeWidth * 2, accuracy: 0.01)
            assertEqual(SelectionGeometry.frameCorners(for: r)[fixed], before[fixed])
        }
    }

    func testRotationHandleMovesToAnotherEdgeWhenTopIsNotVisible() {
        let visible = CGRect(x: 0, y: 0, width: 400, height: 400)
        XCTAssertEqual(SelectionGeometry.rotationSide(for: text(), offset: 26, visible: visible), .top)
        XCTAssertEqual(SelectionGeometry.rotationSide(for: text(y: 2), offset: 26, visible: visible), .bottom)
    }

    // MARK: Persistence

    func testAnnotationsSavedBeforeRotationStillDecode() throws {
        let a = text(rotation: 42)
        let data = try JSONEncoder().encode(a)
        XCTAssertEqual(try JSONDecoder().decode(Annotation.self, from: data), a)

        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        json["rotation"] = nil
        let old = try JSONDecoder().decode(
            Annotation.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertEqual(old.rotation, 0)
        XCTAssertEqual(old.id, a.id)
        XCTAssertEqual(old.text, a.text)
    }

    // MARK: Rendering + canvas

    private func whiteImage(_ w: Int = 400, _ h: Int = 300) -> CGImage {
        let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(.white)
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        return ctx.makeImage()!
    }

    /// Bounding box (top-left origin) of all non-white pixels.
    private func inkBounds(_ image: CGImage) -> CGRect {
        let rep = NSBitmapImageRep(cgImage: image)
        var box = CGRect.null
        for y in 0..<rep.pixelsHigh {
            for x in 0..<rep.pixelsWide {
                guard let c = rep.colorAt(x: x, y: y), c.greenComponent < 0.8 else { continue }
                box = box.union(CGRect(x: x, y: y, width: 1, height: 1))
            }
        }
        return box
    }

    func testExportedTextLiesInsideRotatedFrame() throws {
        let a = text("Muster Text", x: 200, y: 60, rotation: 90)
        let model = makeEditorModel()
        model.load(image: whiteImage(), entryID: "t", annotations: [a])
        let ink = inkBounds(try XCTUnwrap(model.flatten()))
        XCTAssertGreaterThan(ink.height, ink.width * 2)
        XCTAssertTrue(SelectionGeometry.visualBounds(for: a).insetBy(dx: -2, dy: -2).contains(ink),
                      "\(ink) vs \(SelectionGeometry.visualBounds(for: a))")
    }

    private func makeCanvas(_ annotations: [Annotation]) -> (EditorModel, CanvasNSView, NSWindow) {
        let model = makeEditorModel()
        model.load(image: whiteImage(), entryID: "t", annotations: annotations)
        let view = CanvasNSView(model: model, pad: 0)
        view.frame = NSRect(x: 0, y: 0, width: 400, height: 300)   // pad 0 → 1:1 with the image
        let window = NSWindow(contentRect: view.frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        return (model, view, window)
    }

    private func event(_ type: NSEvent.EventType, _ p: CGPoint, in view: NSView, clicks: Int = 1) -> NSEvent {
        NSEvent.mouseEvent(
            with: type, location: view.convert(p, to: nil), modifierFlags: [], timestamp: 0,
            windowNumber: view.window!.windowNumber, context: nil, eventNumber: 0,
            clickCount: clicks, pressure: 1)!
    }

    func testDraggingHandleRotatesAsOneUndoStep() {
        let a = text()
        let (model, view, window) = makeCanvas([a])
        defer { window.close() }
        model.selectedID = a.id
        let c = center(a)
        let handle = SelectionGeometry.rotationHandle(
            for: a, side: .top, offset: SelectionGeometry.viewRotationHandleOffset).center

        view.mouseDown(with: event(.leftMouseDown, handle, in: view))
        view.mouseDragged(with: event(.leftMouseDragged, CGPoint(x: c.x + 40, y: c.y - 40), in: view))
        view.mouseDragged(with: event(.leftMouseDragged, CGPoint(x: c.x + 60, y: c.y), in: view))
        XCTAssertEqual(model.annotations[0].rotation, 0, "live only until mouse-up")
        view.mouseUp(with: event(.leftMouseUp, CGPoint(x: c.x + 60, y: c.y), in: view))

        XCTAssertEqual(model.annotations[0].rotation, 90, accuracy: 0.001)
        assertEqual(center(model.annotations[0]), c)
        model.undo()
        XCTAssertEqual(model.annotations, [a])
        XCTAssertFalse(model.canUndo)
    }

    func testInlineEditorUsesTheTextsRotation() throws {
        let a = text("Muster Text", x: 200, y: 60, rotation: 40)
        let (_, view, window) = makeCanvas([a])
        defer { window.close() }
        let c = center(a)
        view.mouseDown(with: event(.leftMouseDown, c, in: view, clicks: 2))
        let editor = try XCTUnwrap(view.subviews.compactMap { $0 as? NSTextView }.first)
        // A point 50 px along the editor's first line must land where the rendered text runs.
        let along = editor.convert(CGPoint(x: 50, y: 0), to: view)
        assertEqual(along, SelectionGeometry.rotatedPoint(CGPoint(x: a.x + 50, y: a.y), for: a), accuracy: 0.5)
    }
}
