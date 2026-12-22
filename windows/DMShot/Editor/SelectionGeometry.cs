using System.Windows;
namespace DMShot.Editor;

/// <summary>
/// Pure geometry for selecting / hit-testing / resizing annotations. Kept free of any
/// WPF control so it can be unit-tested without a UI thread.
/// </summary>
public static class SelectionGeometry
{
    public const double RotationHandleOffset = 26;   // frame edge → rotation handle (view space)
    public const double RotationHandleRadius = 8;

    public static bool IsLine(Annotation a) =>
        a.Kind is ToolKind.Arrow or ToolKind.Underline or ToolKind.Highlighter;

    /// <summary>The annotation's upright frame; text rotation is NOT applied (see
    /// <see cref="VisualBounds"/>).</summary>
    public static Rect BBox(Annotation a)
    {
        switch (a.Kind)
        {
            case ToolKind.Step:
                double d = Math.Max(22, a.StrokeWidth * 7);
                return new Rect(a.X0, a.Y0, d, d);
            case ToolKind.Text:
            {
                double fs = TextLayout.FontSizeForStroke(a.StrokeWidth);
                var sz = TextLayout.Measure(a.Text ?? "", fs);
                return new Rect(a.X0, a.Y0, sz.Width, sz.Height);
            }
            case ToolKind.Underline:
            case ToolKind.Highlighter:
                return new Rect(Math.Min(a.X0, a.X1), a.Y1 - 6, Math.Abs(a.X1 - a.X0), 12);
            default:
                return new Rect(Math.Min(a.X0, a.X1), Math.Min(a.Y0, a.Y1),
                                Math.Abs(a.X1 - a.X0), Math.Abs(a.Y1 - a.Y0));
        }
    }

    /// <summary>Badge ∪ comment for a step — the grab area for moving it.</summary>
    public static Rect StepBounds(Annotation a)
    {
        var badge = BBox(a);   // step case returns the badge rect
        return StepGeometry.BubbleRect(a) is { } bubble ? Rect.Union(badge, bubble) : badge;
    }

    /// <summary>Drag handles. Lines: 2 endpoints. Everything else: 4 bbox corners (TL,TR,BL,BR).</summary>
    public static IReadOnlyList<Point> Handles(Annotation a)
    {
        if (IsLine(a))
        {
            return a.Kind == ToolKind.Arrow
                ? new[] { new Point(a.X0, a.Y0), new Point(a.X1, a.Y1) }
                : new[] { new Point(a.X0, a.Y1), new Point(a.X1, a.Y1) };
        }
        var b = BBox(a);
        return new[]
        {
            ToRotated(b.TopLeft, a), ToRotated(b.TopRight, a),
            ToRotated(b.BottomLeft, a), ToRotated(b.BottomRight, a),
        };
    }

    // ===== Rotation (text only) — mirrors mac SelectionGeometry.swift =====

    public enum RotationSide { Top, Bottom, Right, Left }

    private static readonly RotationSide[] RotationSides =
        { RotationSide.Top, RotationSide.Bottom, RotationSide.Right, RotationSide.Left };

    /// <summary>Maps a point of the annotation's upright frame (BBox) to image space.</summary>
    public static Point ToRotated(Point p, Annotation a) => Rotate(p, new Point(a.X0, a.Y0), a.Rotation);

    /// <summary>Inverse of <see cref="ToRotated"/>: image space → the upright frame.</summary>
    public static Point ToUpright(Point p, Annotation a) => Rotate(p, new Point(a.X0, a.Y0), -a.Rotation);

    private static Point Rotate(Point p, Point c, double degrees)
    {
        if (degrees == 0) return p;
        double r = degrees * Math.PI / 180, dx = p.X - c.X, dy = p.Y - c.Y;
        return new Point(c.X + dx * Math.Cos(r) - dy * Math.Sin(r),
                         c.Y + dx * Math.Sin(r) + dy * Math.Cos(r));
    }

    /// <summary>Axis-aligned image-space box around the (possibly rotated) annotation.</summary>
    public static Rect VisualBounds(Annotation a) => RotatedBounds(BBox(a), a);

    /// <summary>Axis-aligned box around <paramref name="r"/> (given in the upright frame).</summary>
    public static Rect RotatedBounds(Rect r, Annotation a)
    {
        if (a.Rotation == 0) return r;
        var box = new Rect(ToRotated(r.TopLeft, a), ToRotated(r.BottomRight, a));
        box.Union(ToRotated(r.TopRight, a));
        box.Union(ToRotated(r.BottomLeft, a));
        return box;
    }

    /// <summary>Where the rotation handle sits: <paramref name="offset"/> away from the middle
    /// of one frame edge. Anchor is that edge's midpoint (start of the connecting line).</summary>
    public static (Point Anchor, Point Center) RotationHandle(Annotation a, RotationSide side, double offset)
    {
        var b = BBox(a);
        double mx = b.X + b.Width / 2, my = b.Y + b.Height / 2;
        var (edge, dir) = side switch
        {
            RotationSide.Bottom => (new Point(mx, b.Bottom), new Vector(0, 1)),
            RotationSide.Right => (new Point(b.Right, my), new Vector(1, 0)),
            RotationSide.Left => (new Point(b.Left, my), new Vector(-1, 0)),
            _ => (new Point(mx, b.Top), new Vector(0, -1)),
        };
        return (ToRotated(edge, a), ToRotated(edge + dir * offset, a));
    }

    /// <summary>Prefers the top edge; falls back to another one when the handle would lie outside
    /// <paramref name="visible"/> (e.g. text at the very top of a Quick-Edit capture).</summary>
    public static RotationSide PickRotationSide(Annotation a, double offset, Rect visible)
    {
        foreach (var side in RotationSides)
            if (visible.Contains(RotationHandle(a, side, offset).Center)) return side;
        return RotationSide.Top;
    }

    /// <summary>Rotate gesture: turns the text around its centre by the angle the pointer swept
    /// from <paramref name="start"/> to <paramref name="p"/>, always from the mouse-down snapshot.
    /// <paramref name="coarse"/> (Shift) steps in 15° increments.</summary>
    public static void RotateTo(Annotation a, Annotation original, Point start, Point p, bool coarse)
    {
        var b = BBox(original);
        var center = ToRotated(new Point(b.X + b.Width / 2, b.Y + b.Height / 2), original);
        if ((start - center).Length <= 0.001 || (p - center).Length <= 0.001) return;
        double swept = Math.Atan2(p.Y - center.Y, p.X - center.X)
                     - Math.Atan2(start.Y - center.Y, start.X - center.X);
        a.Rotation = SnapRotation(original.Rotation + swept * 180 / Math.PI, coarse);
        var origin = Rotate(new Point(center.X - b.Width / 2, center.Y - b.Height / 2), center, a.Rotation);
        a.X0 = origin.X; a.Y0 = origin.Y;
        a.X1 = a.X0; a.Y1 = a.Y0;
    }

    /// <summary>Normalizes to (-180, 180]. Coarse → 15° steps; otherwise only a light magnet at
    /// the right angles, so straight text is easy to get back.</summary>
    public static double SnapRotation(double degrees, bool coarse)
    {
        double d = degrees;
        double quarter = Math.Round(d / 90, MidpointRounding.AwayFromZero) * 90;
        if (coarse) d = Math.Round(d / 15, MidpointRounding.AwayFromZero) * 15;
        else if (Math.Abs(d - quarter) <= 2) d = quarter;
        d %= 360;
        if (d > 180) d -= 360;
        if (d <= -180) d += 360;
        return d == 0 ? 0 : d;   // no negative zero
    }

    /// <summary>Index of the handle within <paramref name="radius"/> of p, or -1.</summary>
    public static int HitHandle(Point p, Annotation a, double radius)
    {
        var hs = Handles(a);
        int nearest = -1;
        double distance = radius;
        for (int i = 0; i < hs.Count; i++)
        {
            double candidate = (p - hs[i]).Length;
            if (candidate <= radius && (nearest < 0 || candidate < distance))
            {
                nearest = i;
                distance = candidate;
            }
        }
        return nearest;
    }

    /// <summary>Applies a resize: the given handle follows p, the opposite corner stays put.</summary>
    public static void ResizeTo(Annotation a, int handle, Point p)
        => ResizeTo(a, a.Clone(), handle, p);

    /// <summary>Resize from the immutable mouse-down snapshot, never the previous frame.</summary>
    public static void ResizeTo(Annotation a, Annotation original, int handle, Point p)
    {
        a.X0 = original.X0; a.Y0 = original.Y0;
        a.X1 = original.X1; a.Y1 = original.Y1;
        a.StrokeWidth = original.StrokeWidth;
        if (a.Kind == ToolKind.Text)
        {
            // Text resize scales the FONT (the box hugs the text). The dragged corner's
            // distance from the anchored opposite corner sets the new height ratio.
            // Worked out in the text's upright frame, then the new corner is turned back.
            var bbox = BBox(a);
            if (bbox.Height < 0.5) return;
            var corners = new[] { bbox.TopLeft, bbox.TopRight, bbox.BottomLeft, bbox.BottomRight };
            var tAnchor = corners[3 - handle];    // diagonally opposite corner
            double newHeight = Math.Abs(ToUpright(p, original).Y - tAnchor.Y);
            double scale = Math.Max(0.05, newHeight / bbox.Height);
            double newFont = Math.Max(TextLayout.MinFontSize, TextLayout.FontSizeForStroke(a.StrokeWidth) * scale);
            a.StrokeWidth = TextLayout.StrokeForFontSize(newFont);
            var sz = TextLayout.Measure(a.Text ?? "", newFont);
            bool left = handle == 0 || handle == 2;   // TL or BL
            bool top  = handle == 0 || handle == 1;   // TL or TR
            var origin = ToRotated(new Point(left ? tAnchor.X - sz.Width : tAnchor.X,
                                             top ? tAnchor.Y - sz.Height : tAnchor.Y), original);
            a.X0 = origin.X;
            a.Y0 = origin.Y;
            a.X1 = a.X0; a.Y1 = a.Y0;
            return;
        }
        if (IsLine(a))
        {
            if (a.Kind == ToolKind.Arrow)
            {
                if (handle == 0) { a.X0 = p.X; a.Y0 = p.Y; } else { a.X1 = p.X; a.Y1 = p.Y; }
            }
            else
            {
                if (handle == 0) a.X0 = p.X; else a.X1 = p.X;
                a.Y0 = p.Y; a.Y1 = p.Y;
            }
            return;
        }
        var hs = Handles(a);
        var anchor = hs[3 - handle]; // diagonally opposite corner
        if (a.Kind == ToolKind.Step)
        {
            // Steps store their diameter in StrokeWidth, not X1/Y1. Keep the
            // dragged rectangle's center, as on macOS, using Windows' diameter.
            double diameter = Math.Max(22, Math.Min(Math.Abs(p.X - anchor.X), Math.Abs(p.Y - anchor.Y)));
            a.StrokeWidth = diameter / 7;
            a.X0 = (anchor.X + p.X - diameter) / 2;
            a.Y0 = (anchor.Y + p.Y - diameter) / 2;
            a.X1 = a.X0; a.Y1 = a.Y0;
            return;
        }
        a.X0 = anchor.X; a.Y0 = anchor.Y; a.X1 = p.X; a.Y1 = p.Y;
    }

    public static Annotation? HitTest(IReadOnlyList<Annotation> annotations, Point p)
    {
        for (int i = annotations.Count - 1; i >= 0; i--) // topmost first
        {
            var a = annotations[i];
            if (IsLine(a))
            {
                var (x0, y0, x1, y1) = a.Kind == ToolKind.Arrow
                    ? (a.X0, a.Y0, a.X1, a.Y1) : (a.X0, a.Y1, a.X1, a.Y1);
                if (DistToSegment(p, new Point(x0, y0), new Point(x1, y1)) <= Math.Max(8, a.StrokeWidth + 6))
                    return a;
            }
            else
            {
                var b = a.Kind == ToolKind.Step ? StepBounds(a) : BBox(a);
                b.Inflate(6, 6);
                if (b.Contains(ToUpright(p, a))) return a;
            }
        }
        return null;
    }

    public static double DistToSegment(Point p, Point a, Point b)
    {
        double dx = b.X - a.X, dy = b.Y - a.Y;
        double len2 = dx * dx + dy * dy;
        if (len2 < 1e-6) return (p - a).Length;
        double t = Math.Clamp(((p.X - a.X) * dx + (p.Y - a.Y) * dy) / len2, 0, 1);
        var proj = new Point(a.X + t * dx, a.Y + t * dy);
        return (p - proj).Length;
    }
}
