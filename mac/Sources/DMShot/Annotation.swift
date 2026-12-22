import Foundation
import CoreGraphics

/// Annotation tools. `select` and `crop` are interaction modes, the rest create shapes.
enum Tool: String, CaseIterable {
    case select, arrow, rect, ellipse, underline, highlighter, step, text, blur, crop
}

/// One non-destructive annotation. Geometry is in IMAGE pixel space (top-left origin).
struct Annotation: Identifiable, Equatable, Codable {
    enum Kind: String, Codable {
        case arrow, rect, ellipse, underline, highlighter, step, text, blur
    }

    var id = UUID()
    var kind: Kind
    var colorHex: String
    var strokeWidth: CGFloat
    // Generic rectangle for rect/ellipse/highlighter/blur. For arrow/underline,
    // start = (x,y), end = (x+width, y+height). For step/text, origin = (x,y).
    var x: CGFloat
    var y: CGFloat
    var width: CGFloat
    var height: CGFloat
    // Extras
    var text: String = ""
    var stepLabel: Int = 0
    var blurRadius: CGFloat = 12
    /// Text only: clockwise degrees around the text's own top-left corner (x, y).
    /// Pivoting on that corner keeps a rotated text in place when its size changes
    /// (font slider, re-edit); the rotate gesture itself turns around the centre.
    var rotation: CGFloat = 0

    var rect: CGRect { CGRect(x: x, y: y, width: width, height: height) }

    /// Normalized rect (handles negative drag).
    var normalizedRect: CGRect { rect.standardized }
}

extension Annotation {
    /// Hand-written so history documents saved before `rotation` existed still
    /// decode; a missing key would otherwise drop all of a document's annotations.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        kind = try c.decode(Kind.self, forKey: .kind)
        colorHex = try c.decode(String.self, forKey: .colorHex)
        strokeWidth = try c.decode(CGFloat.self, forKey: .strokeWidth)
        x = try c.decode(CGFloat.self, forKey: .x)
        y = try c.decode(CGFloat.self, forKey: .y)
        width = try c.decode(CGFloat.self, forKey: .width)
        height = try c.decode(CGFloat.self, forKey: .height)
        text = try c.decode(String.self, forKey: .text)
        stepLabel = try c.decode(Int.self, forKey: .stepLabel)
        blurRadius = try c.decode(CGFloat.self, forKey: .blurRadius)
        rotation = try c.decodeIfPresent(CGFloat.self, forKey: .rotation) ?? 0
    }
}
