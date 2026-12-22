import AppKit

enum SelectionHandle: Equatable {
    case start
    case end
    case topLeft
    case topRight
    case bottomRight
    case bottomLeft
}

struct SelectionHandlePoint: Equatable {
    var handle: SelectionHandle
    var point: CGPoint
}

enum SelectionGeometry {
    static let viewHandleRadius: CGFloat = 5
    static let viewHandleHitTolerance: CGFloat = 12  // forgiving grab radius (view space)
    static let viewRotationHandleOffset: CGFloat = 26  // frame edge → rotation handle (view space)
    static let viewRotationHandleRadius: CGFloat = 8

    static func handles(for annotation: Annotation) -> [SelectionHandlePoint] {
        switch annotation.kind {
        case .arrow, .underline:
            return [
                SelectionHandlePoint(
                    handle: .start,
                    point: CGPoint(x: annotation.x, y: annotation.y)),
                SelectionHandlePoint(
                    handle: .end,
                    point: CGPoint(x: annotation.x + annotation.width, y: annotation.y + annotation.height)),
            ]
        case .rect, .ellipse, .highlighter, .step, .text, .blur:
            let r = bounds(for: annotation)
            return [
                SelectionHandlePoint(handle: .topLeft, point: CGPoint(x: r.minX, y: r.minY)),
                SelectionHandlePoint(handle: .topRight, point: CGPoint(x: r.maxX, y: r.minY)),
                SelectionHandlePoint(handle: .bottomRight, point: CGPoint(x: r.maxX, y: r.maxY)),
                SelectionHandlePoint(handle: .bottomLeft, point: CGPoint(x: r.minX, y: r.maxY)),
            ].map {
                SelectionHandlePoint(handle: $0.handle, point: rotatedPoint($0.point, for: annotation))
            }
        }
    }

    static func resized(
        _ annotation: Annotation,
        dragging handle: SelectionHandle,
        to point: CGPoint
    ) -> Annotation {
        var resized = annotation
        switch (annotation.kind, handle) {
        case (.arrow, .start), (.underline, .start):
            let end = CGPoint(x: annotation.x + annotation.width, y: annotation.y + annotation.height)
            resized.x = point.x
            resized.y = point.y
            resized.width = end.x - point.x
            resized.height = end.y - point.y
        case (.arrow, .end), (.underline, .end):
            resized.width = point.x - annotation.x
            resized.height = point.y - annotation.y
        case (.text, .topLeft), (.text, .topRight), (.text, .bottomRight), (.text, .bottomLeft):
            // Resize in the text's own upright frame, then turn the new corner back.
            resized = resizedTextAnnotation(
                annotation, dragging: handle, to: unrotatedPoint(point, for: annotation))
            let origin = rotatedPoint(CGPoint(x: resized.x, y: resized.y), for: annotation)
            resized.x = origin.x
            resized.y = origin.y
        case (_, .topLeft), (_, .topRight), (_, .bottomRight), (_, .bottomLeft):
            resized = resizedRectAnnotation(annotation, dragging: handle, to: point)
        case (_, .start), (_, .end):
            break
        }
        return resized
    }

    static func hitHandle(
        at point: CGPoint,
        in annotation: Annotation,
        tolerance: CGFloat
    ) -> SelectionHandle? {
        handles(for: annotation)
            .filter { distance(from: point, to: $0.point) <= tolerance }
            .min { distance(from: point, to: $0.point) < distance(from: point, to: $1.point) }?
            .handle
    }

    private static func resizedRectAnnotation(
        _ annotation: Annotation,
        dragging handle: SelectionHandle,
        to point: CGPoint
    ) -> Annotation {
        let r = bounds(for: annotation)
        let fixed: CGPoint
        switch handle {
        case .topLeft:
            fixed = CGPoint(x: r.maxX, y: r.maxY)
        case .topRight:
            fixed = CGPoint(x: r.minX, y: r.maxY)
        case .bottomRight:
            fixed = CGPoint(x: r.minX, y: r.minY)
        case .bottomLeft:
            fixed = CGPoint(x: r.maxX, y: r.minY)
        case .start, .end:
            return annotation
        }

        var resized = annotation
        let rect = CGRect(
            x: min(point.x, fixed.x),
            y: min(point.y, fixed.y),
            width: abs(point.x - fixed.x),
            height: abs(point.y - fixed.y))
        if annotation.kind == .step {
            resized.x = rect.midX
            resized.y = rect.midY
            resized.width = 0
            resized.height = 0
            let radius = min(rect.width, rect.height) / 2
            resized.strokeWidth = max(1, (radius - 8) / 4)
        } else {
            resized.x = rect.minX
            resized.y = rect.minY
            resized.width = rect.width
            resized.height = rect.height
        }
        return resized
    }

    /// Text resize scales the FONT (the box hugs the text). The dragged corner's
    /// distance from the anchored opposite corner defines the new height; the font
    /// scales by that height ratio, and the opposite corner stays put.
    private static func resizedTextAnnotation(
        _ a: Annotation,
        dragging handle: SelectionHandle,
        to point: CGPoint
    ) -> Annotation {
        let r = bounds(for: a)
        guard r.height > 0.5 else { return a }
        let fixed: CGPoint
        switch handle {
        case .topLeft:     fixed = CGPoint(x: r.maxX, y: r.maxY)
        case .topRight:    fixed = CGPoint(x: r.minX, y: r.maxY)
        case .bottomRight: fixed = CGPoint(x: r.minX, y: r.minY)
        case .bottomLeft:  fixed = CGPoint(x: r.maxX, y: r.minY)
        case .start, .end: return a
        }
        let newHeight = abs(point.y - fixed.y)
        let scale = max(0.05, newHeight / r.height)
        let oldFont = TextLayout.fontSize(forStroke: a.strokeWidth)
        let newFont = max(TextLayout.minFontSize, oldFont * scale)
        var resized = a
        resized.strokeWidth = TextLayout.stroke(forFontSize: newFont)
        let newSize = TextLayout.size(a.text, fontSize: newFont)
        resized.x = (handle == .topLeft || handle == .bottomLeft) ? fixed.x - newSize.width : fixed.x
        resized.y = (handle == .topLeft || handle == .topRight) ? fixed.y - newSize.height : fixed.y
        return resized
    }

    // MARK: - Rotation (text only)

    /// Maps a point of the annotation's upright frame (`bounds`) to image space.
    static func rotatedPoint(_ p: CGPoint, for a: Annotation) -> CGPoint {
        rotate(p, around: CGPoint(x: a.x, y: a.y), degrees: a.rotation)
    }

    /// Inverse of `rotatedPoint`: image space → the annotation's upright frame.
    static func unrotatedPoint(_ p: CGPoint, for a: Annotation) -> CGPoint {
        rotate(p, around: CGPoint(x: a.x, y: a.y), degrees: -a.rotation)
    }

    private static func rotate(_ p: CGPoint, around c: CGPoint, degrees: CGFloat) -> CGPoint {
        guard degrees != 0 else { return p }
        let r = degrees * .pi / 180
        let dx = p.x - c.x, dy = p.y - c.y
        return CGPoint(x: c.x + dx * cos(r) - dy * sin(r), y: c.y + dx * sin(r) + dy * cos(r))
    }

    /// Image-space corners (TL, TR, BR, BL) of the selection frame, grown by `outset`.
    static func frameCorners(for a: Annotation, outset: CGFloat = 0) -> [CGPoint] {
        let r = bounds(for: a).insetBy(dx: -outset, dy: -outset)
        return [
            CGPoint(x: r.minX, y: r.minY), CGPoint(x: r.maxX, y: r.minY),
            CGPoint(x: r.maxX, y: r.maxY), CGPoint(x: r.minX, y: r.maxY),
        ].map { rotatedPoint($0, for: a) }
    }

    /// Axis-aligned image-space box around the (possibly rotated) annotation.
    static func visualBounds(for a: Annotation) -> CGRect {
        guard a.rotation != 0 else { return bounds(for: a) }
        let corners = frameCorners(for: a)
        let xs = corners.map(\.x), ys = corners.map(\.y)
        return CGRect(x: xs.min()!, y: ys.min()!,
                      width: xs.max()! - xs.min()!, height: ys.max()! - ys.min()!)
    }

    enum RotationSide: CaseIterable {
        case top, bottom, right, left
    }

    /// Where the rotation handle sits: `offset` away from the middle of one frame edge.
    /// `anchor` is that edge's midpoint (start of the connecting line).
    static func rotationHandle(
        for a: Annotation, side: RotationSide, offset: CGFloat
    ) -> (anchor: CGPoint, center: CGPoint) {
        let r = bounds(for: a)
        let edge: CGPoint, dir: CGVector
        switch side {
        case .top:    edge = CGPoint(x: r.midX, y: r.minY); dir = CGVector(dx: 0, dy: -1)
        case .bottom: edge = CGPoint(x: r.midX, y: r.maxY); dir = CGVector(dx: 0, dy: 1)
        case .right:  edge = CGPoint(x: r.maxX, y: r.midY); dir = CGVector(dx: 1, dy: 0)
        case .left:   edge = CGPoint(x: r.minX, y: r.midY); dir = CGVector(dx: -1, dy: 0)
        }
        let center = CGPoint(x: edge.x + dir.dx * offset, y: edge.y + dir.dy * offset)
        return (rotatedPoint(edge, for: a), rotatedPoint(center, for: a))
    }

    /// Prefers the top edge; falls back to another one when the handle would lie
    /// outside `visible` (e.g. text at the very top of a Quick-Edit capture).
    static func rotationSide(for a: Annotation, offset: CGFloat, visible: CGRect) -> RotationSide {
        RotationSide.allCases.first {
            visible.contains(rotationHandle(for: a, side: $0, offset: offset).center)
        } ?? .top
    }

    /// Rotate gesture: turns the text around its centre by the angle the pointer
    /// swept from `start` to `point`. `coarse` (Shift) steps in 15° increments.
    static func rotated(
        _ a: Annotation, from start: CGPoint, to point: CGPoint, coarse: Bool
    ) -> Annotation {
        let r = bounds(for: a)
        let center = rotatedPoint(CGPoint(x: r.midX, y: r.midY), for: a)
        guard distance(from: start, to: center) > 0.001,
              distance(from: point, to: center) > 0.001 else { return a }
        let swept = atan2(point.y - center.y, point.x - center.x)
            - atan2(start.y - center.y, start.x - center.x)
        var result = a
        result.rotation = snappedRotation(a.rotation + swept * 180 / .pi, coarse: coarse)
        let origin = rotate(
            CGPoint(x: center.x - r.width / 2, y: center.y - r.height / 2),
            around: center, degrees: result.rotation)
        result.x = origin.x
        result.y = origin.y
        return result
    }

    /// Normalizes to (-180, 180]. Coarse → 15° steps; otherwise only a light magnet
    /// at the right angles, so straight text is easy to get back.
    static func snappedRotation(_ degrees: CGFloat, coarse: Bool) -> CGFloat {
        var d = degrees
        let quarter = (d / 90).rounded() * 90
        if coarse {
            d = (d / 15).rounded() * 15
        } else if abs(d - quarter) <= 2 {
            d = quarter
        }
        d = d.truncatingRemainder(dividingBy: 360)
        if d > 180 { d -= 360 }
        if d <= -180 { d += 360 }
        return d == 0 ? 0 : d   // no negative zero
    }

    /// The annotation's upright frame; text rotation is NOT applied (see `visualBounds`).
    static func bounds(for annotation: Annotation) -> CGRect {
        switch annotation.kind {
        case .step:
            let radius = annotation.strokeWidth * 4 + 8
            return CGRect(
                x: annotation.x - radius,
                y: annotation.y - radius,
                width: radius * 2,
                height: radius * 2)
        case .text:
            let fontSize = TextLayout.fontSize(forStroke: annotation.strokeWidth)
            let size = TextLayout.size(annotation.text, fontSize: fontSize)
            return CGRect(x: annotation.x, y: annotation.y, width: size.width, height: size.height)
        case .arrow, .underline, .rect, .ellipse, .highlighter, .blur:
            return annotation.normalizedRect
        }
    }

    /// The clickable body rectangle (image space) used to select/move an
    /// annotation. Text has no stored size, so it uses its measured bounds
    /// (matching the double-click edit target); every other kind keeps the
    /// legacy stroke-padded stored rect.
    static func bodyHitRect(for annotation: Annotation) -> CGRect {
        switch annotation.kind {
        case .text:
            return bounds(for: annotation).insetBy(dx: -4, dy: -4)
        case .step:
            return StepGeometry.bounds(for: annotation).insetBy(dx: -4, dy: -4)
        default:
            let pad = annotation.strokeWidth + 4
            return annotation.normalizedRect.insetBy(dx: -pad, dy: -pad)
        }
    }

    /// True when `point` selects the annotation's body. Line kinds (arrow,
    /// underline) test distance to the segment instead of rect containment —
    /// a long diagonal arrow's mostly-empty bounding box used to occlude
    /// everything under it. Mirrored in windows SelectionGeometry.
    static func bodyHit(_ annotation: Annotation, at point: CGPoint) -> Bool {
        switch annotation.kind {
        case .arrow, .underline:
            // Same tolerance formula as the Windows SelectionGeometry.HitTest.
            let tolerance = max(8, annotation.strokeWidth + 6)
            let a = CGPoint(x: annotation.x, y: annotation.y)
            let b = CGPoint(x: annotation.x + annotation.width,
                            y: annotation.y + annotation.height)
            return distanceToSegment(point, a, b) <= tolerance
        default:
            return bodyHitRect(for: annotation).contains(unrotatedPoint(point, for: annotation))
        }
    }

    static func distanceToSegment(_ p: CGPoint, _ a: CGPoint, _ b: CGPoint) -> CGFloat {
        let dx = b.x - a.x, dy = b.y - a.y
        let lenSq = dx * dx + dy * dy
        guard lenSq > 0 else { return distance(from: p, to: a) }
        let t = max(0, min(1, ((p.x - a.x) * dx + (p.y - a.y) * dy) / lenSq))
        return distance(from: p, to: CGPoint(x: a.x + t * dx, y: a.y + t * dy))
    }

    private static func distance(from a: CGPoint, to b: CGPoint) -> CGFloat {
        hypot(a.x - b.x, a.y - b.y)
    }
}
