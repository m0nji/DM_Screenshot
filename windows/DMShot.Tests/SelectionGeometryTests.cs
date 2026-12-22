using System.Threading;
using System.Windows;
using DMShot.Editor;
using Xunit;

public class SelectionGeometryTests
{
    private static Annotation Rect(double x0, double y0, double x1, double y1) =>
        new() { Kind = ToolKind.Rectangle, X0 = x0, Y0 = y0, X1 = x1, Y1 = y1 };

    private static Annotation Text(string s, double x, double y, double stroke) =>
        new() { Kind = ToolKind.Text, Text = s, X0 = x, Y0 = y, X1 = x, Y1 = y, StrokeWidth = stroke };

    /// <summary>Runs <paramref name="act"/> on a dedicated STA thread (text BBox/resize
    /// build a WPF FormattedText, which wants STA; xUnit runs MTA by default).</summary>
    private static void OnSta(Action act)
    {
        Exception? ex = null;
        var t = new Thread(() => { try { act(); } catch (Exception e) { ex = e; } });
        t.SetApartmentState(ApartmentState.STA);
        t.Start();
        t.Join();
        if (ex != null) throw ex;
    }

    [Fact]
    public void Text_BBox_IsMultiLine() => OnSta(() =>
    {
        double h1 = SelectionGeometry.BBox(Text("Ag", 10, 20, 4)).Height;
        double h2 = SelectionGeometry.BBox(Text("Ag\nAg", 10, 20, 4)).Height;
        Assert.True(h2 > h1 * 1.6);
    });

    [Fact]
    public void ResizeTo_Text_DoublingHeight_DoublesFontSize_TopLeftAnchored() => OnSta(() =>
    {
        var t = Text("Ag", 100, 100, 6);            // font 30
        double oldFont = TextLayout.FontSizeForStroke(6);
        var bbox = SelectionGeometry.BBox(t);
        // Drag BR (handle index 3); anchor is TL (100,100). Target height = 2x.
        SelectionGeometry.ResizeTo(t, 3, new Point(t.X0 + bbox.Width, t.Y0 + 2 * bbox.Height));
        double newFont = TextLayout.FontSizeForStroke(t.StrokeWidth);
        Assert.Equal(2 * oldFont, newFont, 1);
        Assert.Equal(100, t.X0, 1);   // top-left stays put
        Assert.Equal(100, t.Y0, 1);
    });

    [Fact]
    public void ResizeTo_Text_ClampsToMinimumFont() => OnSta(() =>
    {
        var t = Text("Ag", 0, 0, TextLayout.StrokeForFontSize(10));   // already at floor
        var bbox = SelectionGeometry.BBox(t);
        SelectionGeometry.ResizeTo(t, 3, new Point(bbox.Width, bbox.Height * 0.1));
        Assert.Equal(10, TextLayout.FontSizeForStroke(t.StrokeWidth), 1);
    });

    [Fact]
    public void Rect_Has4Corners_ArrowHas2Endpoints()
    {
        Assert.Equal(4, SelectionGeometry.Handles(Rect(0, 0, 100, 50)).Count);
        var arrow = new Annotation { Kind = ToolKind.Arrow, X0 = 1, Y0 = 2, X1 = 3, Y1 = 4 };
        Assert.Equal(2, SelectionGeometry.Handles(arrow).Count);
    }

    [Fact]
    public void HitHandle_FindsBottomRightCorner()
    {
        var r = Rect(10, 10, 110, 60);
        // BR corner is index 3 in (TL,TR,BL,BR)
        Assert.Equal(3, SelectionGeometry.HitHandle(new Point(110, 60), r, 6));
        Assert.Equal(-1, SelectionGeometry.HitHandle(new Point(60, 35), r, 6)); // center: no handle
    }

    [Fact]
    public void ResizeTo_DraggingBottomRight_GrowsBox_AnchorTopLeftFixed()
    {
        var r = Rect(10, 10, 110, 60);
        SelectionGeometry.ResizeTo(r, 3, new Point(210, 160)); // drag BR
        var b = SelectionGeometry.BBox(r);
        Assert.Equal(10, b.Left);   // TL anchor unchanged
        Assert.Equal(10, b.Top);
        Assert.Equal(200, b.Width); // grew
        Assert.Equal(150, b.Height);
    }

    [Fact]
    public void ResizeTo_DraggingTopLeft_KeepsBottomRightAnchored()
    {
        var r = Rect(10, 10, 110, 60);
        SelectionGeometry.ResizeTo(r, 0, new Point(0, 0)); // drag TL to origin
        var b = SelectionGeometry.BBox(r);
        Assert.Equal(0, b.Left);
        Assert.Equal(0, b.Top);
        Assert.Equal(110, b.Right);   // BR anchor unchanged
        Assert.Equal(60, b.Bottom);
    }

    [Fact]
    public void ResizeTo_Arrow_MovesOnlyDraggedEndpoint()
    {
        var arrow = new Annotation { Kind = ToolKind.Arrow, X0 = 0, Y0 = 0, X1 = 100, Y1 = 100 };
        SelectionGeometry.ResizeTo(arrow, 1, new Point(50, 200));
        Assert.Equal(0, arrow.X0); Assert.Equal(0, arrow.Y0);   // tail unchanged
        Assert.Equal(50, arrow.X1); Assert.Equal(200, arrow.Y1); // head moved
    }

    [Fact]
    public void HitTest_PrefersTopmost()
    {
        var bottom = Rect(0, 0, 100, 100);
        var top = Rect(20, 20, 80, 80);
        var anns = new[] { bottom, top };
        Assert.Same(top, SelectionGeometry.HitTest(anns, new Point(50, 50)));
    }

    [Fact]
    public void HitHandle_GrabRadius_IsForgiving()
    {
        var a = Rect(0, 0, 100, 60);
        // 11px from the TL corner: beyond the old 8px radius, within the new 12px.
        Assert.True(SelectionGeometry.HitHandle(new Point(11, 0), a, 12) >= 0);
        // 13px away: still a clear miss.
        Assert.True(SelectionGeometry.HitHandle(new Point(13, 0), a, 12) < 0);
    }
    [Theory]
    [InlineData(0)]
    [InlineData(1)]
    [InlineData(2)]
    [InlineData(3)]
    public void ResizeGesture_CrossingAnchorAndReturning_IsIndependentOfPreviousFrames(int handle)
    {
        foreach (var kind in new[] { ToolKind.Rectangle, ToolKind.Ellipse, ToolKind.Blur, ToolKind.Step })
        {
            var original = Rect(100, 100, 200, 200);
            original.Kind = kind;
            original.StrokeWidth = 8;
            var live = original.Clone();
            var anchor = SelectionGeometry.Handles(original)[3 - handle];
            var corner = SelectionGeometry.Handles(original)[handle];
            var across = anchor + (anchor - corner);
            SelectionGeometry.ResizeTo(live, original, handle, across);
            SelectionGeometry.ResizeTo(live, original, handle, across + new Vector(20, 20));
            SelectionGeometry.ResizeTo(live, original, handle, corner);
            Assert.Equal(SelectionGeometry.BBox(original), SelectionGeometry.BBox(live));
            Assert.Equal(original.StrokeWidth, live.StrokeWidth, 6);
        }
    }

    [Theory]
    [InlineData(0)]
    [InlineData(1)]
    [InlineData(2)]
    [InlineData(3)]
    public void TextResizeGesture_RepeatedPointerPositionDoesNotDrift(int handle) => OnSta(() =>
    {
        var original = Text("Multi-line\nannotation", 100, 100, 6);
        var live = original.Clone();
        var handles = SelectionGeometry.Handles(original);
        var anchor = handles[3 - handle];
        var target = anchor + (handles[handle] - anchor) * 1.37;
        SelectionGeometry.ResizeTo(live, original, handle, target);
        var expected = live.Clone();
        for (int i = 0; i < 100; i++)
            SelectionGeometry.ResizeTo(live, original, handle, target);
        Assert.Equal(expected.StrokeWidth, live.StrokeWidth);
        Assert.Equal(SelectionGeometry.BBox(expected), SelectionGeometry.BBox(live));
        SelectionGeometry.ResizeTo(live, original, handle, handles[handle]);
        Assert.Equal(original.StrokeWidth, live.StrokeWidth, 6);
        Assert.Equal(SelectionGeometry.BBox(original), SelectionGeometry.BBox(live));
    });

    [Fact]
    public void SmallStepAt55PercentZoom_SelectsNearestCornerAndResizesBadge()
    {
        var step = new Annotation { Kind = ToolKind.Step, X0 = 100, Y0 = 100, StrokeWidth = 4 };
        var original = step.Clone();
        var corner = SelectionGeometry.Handles(step)[3];
        Assert.Equal(3, SelectionGeometry.HitHandle(corner - new Vector(8, 8), step, 12 / 0.55));
        SelectionGeometry.ResizeTo(step, original, 3, new Point(156, 156));
        Assert.Equal(56, SelectionGeometry.BBox(step).Width);
        Assert.Equal(new Point(100, 100), SelectionGeometry.BBox(step).TopLeft);
    }

    // ===== Text rotation (mirrors mac TextRotationTests) =====

    private static Annotation Rotated(string s, double x, double y, double degrees)
    {
        var t = Text(s, x, y, 5);
        t.Rotation = degrees;
        return t;
    }

    private static Point Center(Annotation a)
    {
        var b = SelectionGeometry.BBox(a);
        return SelectionGeometry.ToRotated(new Point(b.X + b.Width / 2, b.Y + b.Height / 2), a);
    }

    [Fact]
    public void RotateTo_KeepsCentre_AndTurnsClockwise() => OnSta(() =>
    {
        var original = Rotated("Muster", 100, 100, 0);
        var a = original.Clone();
        var c = Center(original);
        SelectionGeometry.RotateTo(a, original, new Point(c.X, c.Y - 50), new Point(c.X + 80, c.Y), coarse: false);
        Assert.Equal(90, a.Rotation, 3);
        Assert.Equal(c.X, Center(a).X, 3);
        Assert.Equal(c.Y, Center(a).Y, 3);
        Assert.True(a.X0 > c.X && a.Y0 < c.Y);   // top-left corner ends up top-right
    });

    [Theory]
    [InlineData(1.5, false, 0)]
    [InlineData(88.5, false, 90)]
    [InlineData(37.4, false, 37.4)]
    [InlineData(37.6, true, 45)]
    [InlineData(270, false, -90)]
    [InlineData(-180, false, 180)]
    public void SnapRotation_NormalizesAndSnaps(double degrees, bool coarse, double expected) =>
        Assert.Equal(expected, SelectionGeometry.SnapRotation(degrees, coarse), 6);

    [Fact]
    public void HitTest_FollowsTextRotation() => OnSta(() =>
    {
        var a = Rotated("A long line of text", 100, 100, 90);
        var b = SelectionGeometry.BBox(a);
        Assert.Same(a, SelectionGeometry.HitTest(new[] { a }, new Point(100 - b.Height / 2, 100 + b.Width - 5)));
        Assert.Null(SelectionGeometry.HitTest(new[] { a }, new Point(100 + b.Width - 5, 100 + b.Height / 2)));
        var v = SelectionGeometry.VisualBounds(a);
        Assert.Equal(b.Height, v.Width, 3);
        Assert.Equal(b.Width, v.Height, 3);
    });

    [Theory]
    [InlineData(0)]
    [InlineData(1)]
    [InlineData(2)]
    [InlineData(3)]
    public void ResizeTo_RotatedText_KeepsOppositeCornerAndAngle(int handle) => OnSta(() =>
    {
        var a = Rotated("Muster", 100, 100, 30);
        var before = SelectionGeometry.Handles(a);
        var anchor = before[3 - handle];
        SelectionGeometry.ResizeTo(a, handle, before[handle] + (before[handle] - anchor));
        Assert.Equal(30, a.Rotation);
        Assert.Equal(10, a.StrokeWidth, 1);
        var after = SelectionGeometry.Handles(a)[3 - handle];
        Assert.Equal(anchor.X, after.X, 3);
        Assert.Equal(anchor.Y, after.Y, 3);
    });

    [Fact]
    public void RotationHandle_MovesToAnotherEdge_WhenTopIsNotVisible() => OnSta(() =>
    {
        var visible = new Rect(0, 0, 400, 400);
        Assert.Equal(SelectionGeometry.RotationSide.Top,
            SelectionGeometry.PickRotationSide(Rotated("Muster", 100, 100, 0), 26, visible));
        Assert.Equal(SelectionGeometry.RotationSide.Bottom,
            SelectionGeometry.PickRotationSide(Rotated("Muster", 100, 2, 0), 26, visible));
    });

    [Fact]
    public void Rotation_IsUndoable()
    {
        var m = new EditorModel();
        var a = Rotated("Muster", 100, 100, 0);
        m.Add(a);
        var before = a.Clone();
        a.Rotation = 45;
        m.RecordMutation(a, before);
        m.Undo();
        Assert.Equal(0, a.Rotation);
        m.Redo();
        Assert.Equal(45, a.Rotation);
    }
}
