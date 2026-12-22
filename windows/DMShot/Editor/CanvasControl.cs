using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using DMShot.Platform;
namespace DMShot.Editor;

public sealed class CanvasControl : FrameworkElement
{
    /// <summary>
    /// Work area behind the screenshot (macOS <c>AppDesign.canvasNSColor</c> parity). Bind it
    /// to DmCanvas: it used to be a hardcoded #141418 that ignored the selected design
    /// entirely, so the Windows canvas never followed Graphite Sand at all.
    /// </summary>
    public static readonly DependencyProperty CanvasBackgroundProperty =
        DependencyProperty.Register(
            nameof(CanvasBackground), typeof(Brush), typeof(CanvasControl),
            new FrameworkPropertyMetadata(
                MakeFrozen(Color.FromRgb(0x10, 0x0E, 0x0C)),
                FrameworkPropertyMetadataOptions.AffectsRender));

    public Brush CanvasBackground
    {
        get => (Brush)GetValue(CanvasBackgroundProperty);
        set => SetValue(CanvasBackgroundProperty, value);
    }

    /// <summary>
    /// Diagonal hatch over the empty work area, so it cannot be mistaken for a dark
    /// screenshot (macOS <c>AppDesign.canvasHatchNSColor</c> parity). Null draws none.
    /// </summary>
    public static readonly DependencyProperty CanvasHatchProperty =
        DependencyProperty.Register(
            nameof(CanvasHatch), typeof(Brush), typeof(CanvasControl),
            new FrameworkPropertyMetadata(null, FrameworkPropertyMetadataOptions.AffectsRender));

    public Brush? CanvasHatch
    {
        get => (Brush?)GetValue(CanvasHatchProperty);
        set => SetValue(CanvasHatchProperty, value);
    }

    /// <summary>
    /// Rounds the work area into an inset card (macOS Settings grouping, DM Apps
    /// --dm-radius-sm). 0 keeps the canvas full-bleed, which is what the Quick-Edit overlay
    /// wants inside its own floating panel. Mirrors <c>CanvasNSView.applyCardChrome</c>.
    /// </summary>
    public static readonly DependencyProperty CornerRadiusProperty =
        DependencyProperty.Register(
            nameof(CornerRadius), typeof(double), typeof(CanvasControl),
            new FrameworkPropertyMetadata(0.0, FrameworkPropertyMetadataOptions.AffectsRender,
                (d, _) => ((CanvasControl)d).UpdateCardClip()));

    public double CornerRadius
    {
        get => (double)GetValue(CornerRadiusProperty);
        set => SetValue(CornerRadiusProperty, value);
    }

    private System.Drawing.Bitmap? _source;   // original pixels (for WYSIWYG compositing)
    private int _w, _h;
    // Cached blurred screenshot for the live "Blur" background preview (regenerated when the
    // source or crop changes). Lets the editor show the real blur — same as export — instead of
    // a flat placeholder, matching macOS where drawBackground is shared by export and the canvas.
    private BitmapSource? _blurPreview;
    private (int x, int y, int w, int h) _blurPreviewKey;
    // 5.2: cached composite of the COMMITTED annotations (frozen). Rebuilt only when the
    // model changes, an inline edit starts/ends, or the gesture-active annotation changes;
    // mouse-moves during a drag draw just the active shape as a small GDI patch on top,
    // instead of re-running the full-size RenderComposite + copy every frame.
    private BitmapSource? _composite;
    private Annotation? _compositeExcluded;   // gesture-active annotation left out of the cache
    private Annotation? _compositeEditing;    // _editingAnno the cache was built against
    private bool _compositeDirty = true;
    private Annotation? _draft;                // shape being drawn
    private Annotation? _selected;             // shape selected with the Select tool
    private readonly HashSet<Annotation> _selection = new();
    private Point? _marqueeStart;
    private Rect? _marquee;
    private HashSet<Annotation> _marqueeBase = new();
    private Point _start;
    private Point _last;
    private bool _moving;
    private bool _resizing;
    private int _handle = -1;
    // Rotating a text: pointer position (image space) and handle edge at mouse-down.
    private bool _rotating;
    private Point _rotateStart;
    private SelectionGeometry.RotationSide _rotateSide;
    private Annotation? _editBefore;
    private const double HandleR = 5;
    private double Pad = 24;                   // fit inset; 0 = edge-to-edge true size (Quick-Edit overlay)
    private const double WheelPanStep = 48;   // pixels panned per wheel notch (Delta of 120); tune on hardware
    private double _scale = 1;
    private Point _offset;
    private Point _origin;   // content-space origin: (0,0) when frame off; top-left of FramedContentRect when frame on (crop-aware: (cropX−pad, cropY−pad))
    private bool _space;
    private Point _grabStartView;
    private Point _grabStartPan;

    // Inline text editing
    private TextBox? _textBox;
    private Annotation? _editingAnno;     // existing annotation being re-edited (null for a new one)
    private bool _editingStepFresh;       // true while editing a JUST-placed step's comment
    private bool _editingStepComment;     // true while editing a step's comment (white text in a bubble)
    private Point _editOrigin;            // image-space top-left of the text
    private double _editFontSize;         // on-image font size
    private double _editRotation;         // clockwise degrees around _editOrigin
    private uint _editColor;
    private Point? _textDragStart;        // image-space start of a text-box drag
    private Rect _textDragRect;           // current dragged box (image space)
    private bool _draggingText;

    private static Brush MakeFrozen(Color c) { var b = new SolidColorBrush(c); b.Freeze(); return b; }

    // When the pretty-background frame is ON, fit/zoom/pan are driven by the
    // outer framed extent.  When OFF the full raw image is the content (unchanged).
    private Size ContentSize => Model.BackgroundEnabled
        ? Model.FramedContentRect.Size      // crop-aware; matches _origin, the render transform, and macOS
        : new Size(_w, _h);
    private Size ViewportSize => new(ActualWidth, ActualHeight);

    /// <summary>Image→view transform for a given viewport size. OnRender uses the live
    /// viewport; ArrangeOverride uses its finalSize so the inline editor positions
    /// correctly even before the next render pass.</summary>
    private (double scale, Point offset) ComputeTransform(Size viewport)
    {
        double s = Model.IsFitMode
            ? ViewportMath.BaseScale(ContentSize, viewport, Pad)
            : ViewportMath.ClampScale(Model.UserScale, ContentSize, viewport, Pad);
        return (s, ViewportMath.Offset(ContentSize, viewport, s, Model.Pan));
    }

    private static Color ColorFromArgb(uint argb) =>
        Color.FromArgb((byte)(argb >> 24), (byte)((argb >> 16) & 0xFF), (byte)((argb >> 8) & 0xFF), (byte)(argb & 0xFF));

    private Point ToImage(Point viewPoint)
        => ViewportMath.ViewToImage(viewPoint, _origin, _scale, _offset);

    public EditorModel Model { get; } = new();
    private ToolKind _activeTool = ToolKind.Arrow;
    public ToolKind ActiveTool
    {
        get => _activeTool;
        set { if (_activeTool != value) { CommitTextEdit(); _activeTool = value; } }
    }
    public uint ActiveColor { get; set; } = 0xFFEF4444;   // mac default annotation red
    public double ActiveStroke { get; set; } = 4;
    public int ActiveBlurStrength { get; set; } = 12;

    /// <summary>Inset (DIP) kept around the image when fitting it into the viewport. The main
    /// editor leaves breathing room (24); the Quick-Edit overlay sets 0 so the capture fills its
    /// frame edge-to-edge at true size. Must be set before the first render.</summary>
    public double FitPadding { get => Pad; set => Pad = value; }
    public Annotation? Selected => _selected;
    public event Action? ContentChanged;
    public event Action? SelectionChanged;

    public CanvasControl()
    {
        Model.Changed += () =>
        {
            _selection.RemoveWhere(annotation => !Model.Annotations.Contains(annotation));
            _selected = _selection.FirstOrDefault();
            _compositeDirty = true;
            InvalidateVisual();
            ContentChanged?.Invoke();
        };
        Focusable = true;
    }

    public void Load(System.Drawing.Bitmap image)
    {
        SetSelected(null);
        Model.ClearDocument();
        _source?.Dispose();
        _source = (System.Drawing.Bitmap)image.Clone();
        _w = _source.Width; _h = _source.Height;
        _blurPreview = null;   // drop the stale blur cache for the previous image
        _composite = null; _compositeDirty = true;
        Model.SetImageSize(_w, _h);
        InvalidateVisual();
    }

    public void Reset()
    {
        SetSelected(null);
        Model.ClearDocument();
    }

    /// <summary>Releases the cloned source bitmap and the render caches. Used by owners with a
    /// bounded lifetime (the Quick-Edit overlay closes per capture); OnRender no-ops afterwards.</summary>
    public void DisposeImage()
    {
        _source?.Dispose();
        _source = null;
        _composite = null;
        _blurPreview = null;
        _compositeDirty = true;
    }

    protected override Size MeasureOverride(Size availableSize)
    {
        _textBox?.Measure(new Size(double.PositiveInfinity, double.PositiveInfinity));
        double w = double.IsInfinity(availableSize.Width) ? 0 : availableSize.Width;
        double h = double.IsInfinity(availableSize.Height) ? 0 : availableSize.Height;
        return new Size(w, h);   // fill the cell (Stretch); we fit/zoom internally
    }

    // ===== Inline text editor: hosted as a single managed visual child =====
    protected override int VisualChildrenCount => _textBox is null ? 0 : 1;

    protected override Visual GetVisualChild(int index) =>
        _textBox ?? throw new ArgumentOutOfRangeException(nameof(index));

    protected override Size ArrangeOverride(Size finalSize)
    {
        if (_textBox is not null && _source is not null)
        {
            var (s, off) = ComputeTransform(finalSize);
            // When the frame is ON the content origin is negative (padded), so the
            // inline editor must be shifted by the same origin to stay over the image.
            double originX = Model.BackgroundEnabled ? Model.FramedContentRect.X : 0.0;
            double originY = Model.BackgroundEnabled ? Model.FramedContentRect.Y : 0.0;
            double vx = off.X + (_editOrigin.X - originX) * s;
            double vy = off.Y + (_editOrigin.Y - originY) * s;
            _textBox.FontSize = _editFontSize * s;
            var sz = TextLayout.Measure(_textBox.Text, _editFontSize);
            double w, h;
            if (_editingStepComment)
            {
                double padH = StepGeometry.CommentPadH(_editFontSize) * s;
                double padV = StepGeometry.CommentPadV(_editFontSize) * s;
                _textBox.Padding = new Thickness(padH, padV, padH, padV);
                w = Math.Max(sz.Width, _editFontSize) * s + 2 * padH + 8;   // + caret pad
                h = Math.Max(sz.Height, _editFontSize) * s + 2 * padV;
            }
            else
            {
                w = Math.Max(sz.Width, _editFontSize) * s + 8;   // caret pad
                h = Math.Max(sz.Height, _editFontSize) * s + 4;
            }
            // Default RenderTransformOrigin (0,0) = the text's own pivot.
            _textBox.RenderTransform = _editRotation == 0 ? Transform.Identity : new RotateTransform(_editRotation);
            _textBox.Arrange(new Rect(vx, vy, w, h));
        }
        return finalSize;
    }

    protected override void OnRenderSizeChanged(SizeChangedInfo info)
    {
        base.OnRenderSizeChanged(info);
        UpdateCardClip();
    }

    // Rounded clip over the whole rendered output — the WPF counterpart of the canvas
    // layer's masksToBounds on macOS. A Border with CornerRadius alone would not round the
    // content, so a zoomed-in image would square the corners off again.
    private void UpdateCardClip()
    {
        double r = CornerRadius;
        Clip = r > 0
            ? new RectangleGeometry(new Rect(0, 0, ActualWidth, ActualHeight), r, r)
            : null;
    }

    protected override void OnRender(DrawingContext dc)
    {
        var area = new Rect(0, 0, ActualWidth, ActualHeight);
        dc.DrawRectangle(CanvasBackground, null, area);
        // Hatch on top of the fill, under everything else: where no image covers it,
        // the texture says "empty".
        if (CanvasHatch is Brush hatch) dc.DrawRectangle(hatch, null, area);
        if (_source is null) return;

        // Outer (framed) content extent; equals ViewRect when background is off.
        var vr = Model.FramedContentRect;
        var inner = Model.ViewRect;
        // _origin drives ToImage hit-testing.  When the frame is on the content
        // starts at a negative origin (the padding extends outside the image).
        _origin = Model.BackgroundEnabled ? new Point(vr.X, vr.Y) : new Point(0, 0);
        (_scale, _offset) = ComputeTransform(ViewportSize);

        int pct = (int)Math.Round(_scale * 100);
        if (Model.ZoomPercent != pct)
            Dispatcher.BeginInvoke(() =>
            {
                if (Model.ZoomPercent == pct) return;
                Model.ZoomPercent = pct;
                Model.RaiseZoomChanged();
            });

        dc.PushTransform(new TranslateTransform(_offset.X, _offset.Y));
        dc.PushTransform(new ScaleTransform(_scale, _scale));

        if (Model.BackgroundEnabled)
        {
            // Push3: shifts the drawing coordinate origin so that image-space (0,0)
            // maps to the inner top-left of the frame, not the outer corner.
            // Effective transform: view = offset + scale × (drawing − vr.origin)
            dc.PushTransform(new TranslateTransform(-vr.X, -vr.Y));
            DrawFrameBackground(dc, vr, Model.Style);
            double radius = FrameGeometry.CornerRadius(inner.Size, Model.FrameCorner);
            dc.PushClip(new RectangleGeometry(inner, radius, radius));
        }

        // Committed annotations come from the cache; only the gesture-active shape
        // (draft being drawn, or the selection while moving/resizing/rotating) renders per frame.
        var active = _draft ?? ((_moving || _resizing || _rotating) ? _selected : null);
        dc.DrawImage(CompositeSource(active), new Rect(0, 0, _w, _h));
        if (active is not null) DrawActivePatch(dc, active);

        if (Model.BackgroundEnabled)
        {
            dc.Pop();   // RectangleGeometry clip — screenshot clipped to rounded inner rect
        }

        // Overlays (crop dim, selection, rubber-band) are drawn in image space
        // after the clip is released; push3 (when active) maps them to view correctly.
        if (Model.Crop is { } c)
        {
            var dim = new SolidColorBrush(Color.FromArgb(120, 0, 0, 0));
            dc.DrawRectangle(dim, null, new Rect(0, 0, _w, c.Y));
            dc.DrawRectangle(dim, null, new Rect(0, c.Y + c.Height, _w, Math.Max(0, _h - c.Y - c.Height)));
            dc.DrawRectangle(dim, null, new Rect(0, c.Y, c.X, c.Height));
            dc.DrawRectangle(dim, null, new Rect(c.X + c.Width, c.Y, Math.Max(0, _w - c.X - c.Width), c.Height));
            var pen = new Pen(new SolidColorBrush(Color.FromRgb(0xC9, 0x7B, 0x4A)), 1.5 / _scale);
            dc.DrawRectangle(null, pen, new Rect(c.X, c.Y, c.Width, c.Height));
        }

        foreach (var annotation in _selection) DrawSelection(dc, annotation);
        if (_marquee is { } marquee)
            dc.DrawRectangle(null, new Pen(new SolidColorBrush(Color.FromRgb(0xC9, 0x7B, 0x4A)), 1 / _scale), marquee);

        if (_draggingText)
        {
            var tbPen = new Pen(new SolidColorBrush(Color.FromRgb(0xC9, 0x7B, 0x4A)), 1 / _scale)
                { DashStyle = new DashStyle(new double[] { 4, 3 }, 0) };
            dc.DrawRectangle(null, tbPen, _textDragRect);
        }

        if (Model.BackgroundEnabled)
        {
            dc.Pop();   // TranslateTransform(-vr.X, -vr.Y)  [push3: framed origin shift]
        }

        dc.Pop();   // ScaleTransform
        dc.Pop();   // TranslateTransform
    }

    /// <summary>Frozen composite of the base image + committed annotations, rebuilt only when
    /// the model, the inline-edit filter, or the excluded gesture-active annotation changes.</summary>
    private BitmapSource CompositeSource(Annotation? excluded)
    {
        if (_composite is null || _compositeDirty
            || !ReferenceEquals(_compositeExcluded, excluded)
            || !ReferenceEquals(_compositeEditing, _editingAnno))
        {
            IEnumerable<Annotation> anns = Model.Annotations;
            if (_editingAnno is { Kind: ToolKind.Step } editingStep)
                anns = anns.Select(a => ReferenceEquals(a, editingStep) ? StripComment(a) : a);
            else if (_editingAnno is not null)
                anns = anns.Where(a => !ReferenceEquals(a, _editingAnno));
            if (excluded is not null)
                anns = anns.Where(a => !ReferenceEquals(a, excluded));
            using var comp = Renderer.RenderComposite(_source!, anns);
            _composite = ImageInterop.ToBitmapSource(comp);   // copies pixels + freezes
            _compositeExcluded = excluded;
            _compositeEditing = _editingAnno;
            _compositeDirty = false;
        }
        return _composite;
    }

    /// <summary>Draws the gesture-active annotation through the same GDI path as the committed
    /// composite (true WYSIWYG, incl. live mosaic), but only over its own bounding box.</summary>
    private void DrawActivePatch(DrawingContext dc, Annotation a)
    {
        if (a.Kind == ToolKind.Crop) return;   // crop has no rendered body (overlay only)
        var b = ActiveBounds(a);
        b.Intersect(new Rect(0, 0, _w, _h));   // the composite clips to the image; match it
        if (b.IsEmpty || b.Width < 1 || b.Height < 1) return;
        int x = (int)Math.Floor(b.X), y = (int)Math.Floor(b.Y);
        int w = Math.Min(_w - x, (int)Math.Ceiling(b.Width) + 1);
        int h = Math.Min(_h - y, (int)Math.Ceiling(b.Height) + 1);
        if (w < 1 || h < 1) return;
        using var patch = new System.Drawing.Bitmap(w, h, System.Drawing.Imaging.PixelFormat.Format32bppArgb);
        using (var g = System.Drawing.Graphics.FromImage(patch))
        {
            g.SmoothingMode = System.Drawing.Drawing2D.SmoothingMode.AntiAlias;
            Renderer.DrawAnnotation(g, a, x, y, _source!);
        }
        dc.DrawImage(ImageInterop.ToBitmapSource(patch), new Rect(x, y, w, h));
    }

    /// <summary>Conservative image-space bounds of an annotation's rendered pixels (caps,
    /// badges, bubbles, text overshoot included — a too-large box only costs a few pixels).</summary>
    private static Rect ActiveBounds(Annotation a)
    {
        var r = new Rect(new Point(Math.Min(a.X0, a.X1), Math.Min(a.Y0, a.Y1)),
                         new Point(Math.Max(a.X0, a.X1), Math.Max(a.Y0, a.Y1)));
        double m = a.StrokeWidth + 4;
        switch (a.Kind)
        {
            case ToolKind.Arrow:
                m += ArrowGeometry.PreferredHeadLength(a.StrokeWidth);
                break;
            case ToolKind.Highlighter:
                m += Math.Max(10, a.StrokeWidth * 3);
                break;
            case ToolKind.Text:
            {
                var sz = TextLayout.Measure(a.Text, Math.Max(10, a.StrokeWidth * 5));
                // ×1.6 headroom: the GDI font renders in points (≈1.33× WPF's pixel measure).
                r = SelectionGeometry.RotatedBounds(
                    new Rect(a.X0, a.Y0, sz.Width * 1.6 + 8, sz.Height * 1.6 + 8), a);
                break;
            }
            case ToolKind.Step:
            {
                double d = Math.Max(22, a.StrokeWidth * 7);
                r = new Rect(a.X0, a.Y0, d, d);
                if (!string.IsNullOrEmpty(a.Text))
                {
                    double fs = StepGeometry.CommentFontSize(a);
                    var sz = TextLayout.Measure(a.Text, fs);
                    var bo = StepGeometry.BubbleOrigin(a);
                    double tail = StepGeometry.CommentTailLen(fs);
                    r.Union(new Rect(bo.X - tail, bo.Y - 4,
                                     sz.Width * 1.6 + 2 * StepGeometry.CommentPadH(fs) + tail + 16,
                                     sz.Height * 1.6 + 2 * StepGeometry.CommentPadV(fs) + 8));
                }
                break;
            }
        }
        r.Inflate(m, m);
        return r;
    }

    private void DrawSelection(DrawingContext dc, Annotation a)
    {
        var accent = Color.FromRgb(0xC9, 0x7B, 0x4A);
        double hr = HandleR / _scale;
        if (!SelectionGeometry.IsLine(a))
        {
            var b = SelectionGeometry.BBox(a); b.Inflate(4 / _scale, 4 / _scale);
            var pen = new Pen(new SolidColorBrush(accent), 1.5 / _scale)
                { DashStyle = new DashStyle(new double[] { 4, 3 }, 0) };
            if (a.Rotation != 0) dc.PushTransform(new RotateTransform(a.Rotation, a.X0, a.Y0));
            dc.DrawRectangle(null, pen, b);
            if (a.Rotation != 0) dc.Pop();
        }
        if (ShowsRotationHandle(a)) DrawRotationHandle(dc, a, accent);
        var fill = new SolidColorBrush(accent);
        var white = new Pen(Brushes.White, 1 / _scale);
        foreach (var p in SelectionGeometry.Handles(a))
            dc.DrawRectangle(fill, white, new Rect(p.X - hr, p.Y - hr, hr * 2, hr * 2));
    }

    // ===== Rotation handle (single selected text) =====

    private bool ShowsRotationHandle(Annotation a) =>
        a.Kind == ToolKind.Text && _selection.Count == 1 && ReferenceEquals(a, _selected) && _textBox is null;

    /// <summary>Frame edge the handle sits on: fixed for the length of a rotate gesture,
    /// otherwise the first one whose handle is fully inside the canvas.</summary>
    private SelectionGeometry.RotationSide RotationHandleSide(Annotation a)
    {
        if (_rotating) return _rotateSide;
        const double r = SelectionGeometry.RotationHandleRadius;
        var visible = new Rect(ToImage(new Point(r, r)),
                               ToImage(new Point(Math.Max(r, ActualWidth - r), Math.Max(r, ActualHeight - r))));
        return SelectionGeometry.PickRotationSide(a, SelectionGeometry.RotationHandleOffset / _scale, visible);
    }

    private bool HitRotationHandle(Point p, Annotation a, out SelectionGeometry.RotationSide side)
    {
        side = RotationHandleSide(a);
        var center = SelectionGeometry.RotationHandle(
            a, side, SelectionGeometry.RotationHandleOffset / _scale).Center;
        return (p - center).Length <= (HandleR + 7) / _scale;
    }

    private void DrawRotationHandle(DrawingContext dc, Annotation a, Color accent)
    {
        var (anchor, c) = SelectionGeometry.RotationHandle(
            a, RotationHandleSide(a), SelectionGeometry.RotationHandleOffset / _scale);
        double u = 1 / _scale;   // one view pixel in image space
        double radius = SelectionGeometry.RotationHandleRadius * u;
        var brush = new SolidColorBrush(accent);
        var pen = new Pen(brush, 1.5 * u);
        dc.DrawLine(pen, anchor, c);
        dc.DrawEllipse(Brushes.White, pen, c, radius, radius);

        // Circular arrow: a 270° arc from 0° clockwise to the top, where the head
        // continues it to the right (same glyph as macOS).
        double r = radius * 0.5;
        var arc = new StreamGeometry();
        using (var g = arc.Open())
        {
            g.BeginFigure(new Point(c.X + r, c.Y), false, false);
            g.ArcTo(new Point(c.X, c.Y - r), new Size(r, r), 0, true, SweepDirection.Clockwise, true, false);
        }
        dc.DrawGeometry(null, new Pen(brush, 1.4 * u), arc);
        var head = new StreamGeometry();
        using (var g = head.Open())
        {
            g.BeginFigure(new Point(c.X + 3 * u, c.Y - r), true, true);
            g.LineTo(new Point(c.X - 0.4 * u, c.Y - r - 2.4 * u), true, false);
            g.LineTo(new Point(c.X - 0.4 * u, c.Y - r + 2.4 * u), true, false);
        }
        dc.DrawGeometry(brush, null, head);
    }

    // ===== Frame background helpers =====

    /// <summary>Paints the pretty-background fill behind the composite image (image-space
    /// coordinates, inside the pushed transforms).  Mirrors the WPF drawing done in the
    /// GDI FrameRenderer for export — solid, gradient, or a dark-tinted fill that
    /// approximates the blur (the real Gaussian blur is applied only on export).</summary>
    private void DrawFrameBackground(DrawingContext dc, Rect outer, BackgroundStyle style)
    {
        switch (style.Kind)
        {
            case FrameBackgroundKind.Solid:
                dc.DrawRectangle(new SolidColorBrush(ParseColor(style.SolidHex)), null, outer);
                break;
            case FrameBackgroundKind.Gradient:
                var (s0, s1) = FramePresets.GradientStops(style.Gradient);
                // Point(0,0)→Point(1,1) is relative to the bounding box (default MappingMode).
                var lg = new LinearGradientBrush(ParseColor(s0), ParseColor(s1),
                    new Point(0, 0), new Point(1, 1));
                dc.DrawRectangle(lg, null, outer);
                break;
            case FrameBackgroundKind.Blur:
                var blur = BlurPreviewSource();
                if (blur is null)
                {
                    // Source not ready yet — neutral fill rather than nothing.
                    dc.DrawRectangle(new SolidColorBrush(Color.FromArgb(255, 32, 32, 32)), null, outer);
                    break;
                }
                // Aspect-fill the blurred screenshot across the outer rect, then darken 12 %
                // — identical to FrameRenderer.DrawBlurFill (export), so the preview is WYSIWYG.
                double srcW = blur.PixelWidth, srcH = blur.PixelHeight;
                double fillScale = Math.Max(outer.Width / srcW, outer.Height / srcH);
                double fw = srcW * fillScale, fh = srcH * fillScale;
                var fill = new Rect(
                    outer.X + (outer.Width - fw) / 2, outer.Y + (outer.Height - fh) / 2, fw, fh);
                dc.PushClip(new RectangleGeometry(outer));
                dc.DrawImage(blur, fill);
                dc.DrawRectangle(new SolidColorBrush(Color.FromArgb(
                    (byte)(FramePresets.BlurDarken * 255), 0, 0, 0)), null, outer);
                dc.Pop();
                break;
        }
    }

    /// <summary>Returns a cached, blurred copy of the screenshot (crop-aware) for the live Blur
    /// background preview, regenerating only when the source or crop changes. Reuses the exact
    /// downscale/upscale blur from <see cref="FrameRenderer"/> so the preview matches export.</summary>
    private BitmapSource? BlurPreviewSource()
    {
        if (_source is null) return null;
        var c = Model.Crop;
        var key = c is { } cc ? (cc.X, cc.Y, cc.Width, cc.Height) : (0, 0, _w, _h);
        if (_blurPreview is not null && _blurPreviewKey.Equals(key)) return _blurPreview;

        System.Drawing.Bitmap src = c is { } cr ? ImageInterop.Crop(_source, cr) : _source;
        try
        {
            int radius = Math.Max(1, (int)FrameGeometry.BlurRadius(new Size(src.Width, src.Height)));
            using var blurred = FrameRenderer.BoxBlur(src, radius);
            _blurPreview = ImageInterop.ToBitmapSource(blurred);   // copies pixels + freezes
            _blurPreviewKey = key;
        }
        finally { if (!ReferenceEquals(src, _source)) src.Dispose(); }
        return _blurPreview;
    }

    private static Color ParseColor(string hex)
        => (Color)ColorConverter.ConvertFromString(hex);

    // ===== Zoom / pan =====
    private void ApplyZoom((double Scale, Point Pan) r)
    {
        double bas = ViewportMath.BaseScale(ContentSize, ViewportSize, Pad);
        if (r.Scale <= bas + 0.0001) { Model.IsFitMode = true; Model.Pan = new Point(0, 0); }
        else { Model.IsFitMode = false; Model.UserScale = r.Scale; Model.Pan = r.Pan; }
        InvalidateVisual();
    }

    private void ZoomAt(double factor, Point anchor)
        => ApplyZoom(ViewportMath.PanForZoomAtPoint(anchor, ContentSize, ViewportSize, Pad, _origin,
                                                    _scale, Model.Pan, _scale * factor));

    private Point Center => new(ActualWidth / 2, ActualHeight / 2);
    public void ZoomInCenter()  { if (_source is not null) ZoomAt(ViewportMath.ZoomStep, Center); }
    public void ZoomOutCenter() { if (_source is not null) ZoomAt(1 / ViewportMath.ZoomStep, Center); }
    public void ResetFit()      { Model.ResetZoom(); InvalidateVisual(); }
    public void ActualSize()
    {
        if (_source is null) return;
        ApplyZoom(ViewportMath.PanForZoomAtPoint(Center, ContentSize, ViewportSize, Pad, _origin,
                                                 _scale, Model.Pan, 1.0));
    }

    private void PanBy(double dx, double dy)
    {
        var moved = new Point(Model.Pan.X + dx, Model.Pan.Y + dy);
        Model.Pan = ViewportMath.ClampPan(ContentSize, ViewportSize, _scale, moved);
        InvalidateVisual();
    }

    protected override void OnMouseWheel(MouseWheelEventArgs e)
    {
        if (_source is null) return;
        if (Keyboard.Modifiers.HasFlag(ModifierKeys.Control))
            ZoomAt(e.Delta > 0 ? ViewportMath.ZoomStep : 1 / ViewportMath.ZoomStep, e.GetPosition(this));
        else
        {
            double step = e.Delta / 120.0 * WheelPanStep;   // 120 = one wheel notch; proportional for precision touchpads
            if (Keyboard.Modifiers.HasFlag(ModifierKeys.Shift)) PanBy(step, 0);   // negate if inverted on hardware
            else PanBy(0, step);
        }
        e.Handled = true;
    }

    protected override void OnKeyDown(KeyEventArgs e)
    {
        // The inline text editor owns the keyboard: its Space bubbles here unhandled,
        // and swallowing it both arms pan mode and blocks the character from TextInput.
        if (_textBox is not null) { base.OnKeyDown(e); return; }
        if (e.Key is Key.Delete or Key.Back)
        {
            DeleteSelected();
            e.Handled = true;
            return;
        }
        if (e.Key == Key.Space && !_space) { _space = true; Cursor = Cursors.Hand; e.Handled = true; }
        // Esc deselects (mac parity). Handled, so in Quick-Edit the FIRST Esc peels the
        // selection and only a second one reaches the overlay's close handler.
        if (e.Key == Key.Escape && _selected is not null) { SetSelected(null); e.Handled = true; }
        base.OnKeyDown(e);
    }

    protected override void OnKeyUp(KeyEventArgs e)
    {
        if (_textBox is not null) { base.OnKeyUp(e); return; }
        if (e.Key == Key.Space) { _space = false; Cursor = Cursors.Arrow; e.Handled = true; }
        base.OnKeyUp(e);
    }

    // ===== Drawing / selecting =====
    protected override void OnMouseLeftButtonDown(MouseButtonEventArgs e)
    {
        if (_source is null) return;
        if (_textBox is not null) { CommitTextEdit(); return; }   // a click outside the editor commits it
        Focus();
        if (_space)
        {
            _grabStartView = e.GetPosition(this);
            _grabStartPan = Model.Pan;
            CaptureMouse();
            return;
        }
        var p = ToImage(e.GetPosition(this));

        if (ActiveTool == ToolKind.Select && e.ClickCount == 2)
        {
            var dbl = SelectionGeometry.HitTest(Model.Annotations, p);
            if (dbl is { Kind: ToolKind.Text })
            {
                BeginTextEdit(dbl, new Point(dbl.X0, dbl.Y0),
                    TextLayout.FontSizeForStroke(dbl.StrokeWidth), dbl.ColorArgb, dbl.Text);
                return;
            }
            if (dbl is { Kind: ToolKind.Step } step)
            {
                BeginStepComment(step, fresh: false);
                return;
            }
        }

        if (ActiveTool == ToolKind.Text)
        {
            SetSelected(null);
            _textDragStart = p;
            _textDragRect = new Rect(p, p);
            _draggingText = true;
            CaptureMouse();
            return;
        }

        if (ActiveTool == ToolKind.Select)
        {
            bool extend = Keyboard.Modifiers.HasFlag(ModifierKeys.Shift);
            if (!extend && _selected is not null && ShowsRotationHandle(_selected)
                && HitRotationHandle(p, _selected, out var side))
            {
                _rotateSide = side; _rotateStart = p; _rotating = true;
                _editBefore = _selected.Clone();
                CaptureMouse();
                return;
            }
            if (!extend && _selection.Count == 1 && _selected is not null)
            {
                int h = SelectionGeometry.HitHandle(p, _selected, (HandleR + 7) / _scale);
                if (h >= 0) { _resizing = true; _handle = h; _last = p; _editBefore = _selected.Clone(); CaptureMouse(); return; }
            }
            var hit = SelectionGeometry.HitTest(Model.Annotations, p);
            if (extend && hit is not null)
            {
                ToggleSelected(hit);
                return;
            }
            if (hit is null)
            {
                _marqueeBase = extend ? new HashSet<Annotation>(_selection) : new();
                if (!extend) SetSelected(null);
                _marqueeStart = p;
                _marquee = new Rect(p, p);
                CaptureMouse();
                return;
            }
            SetSelected(hit);
            if (hit is not null) { _moving = true; _last = p; _editBefore = hit.Clone(); CaptureMouse(); }
            return;
        }

        SetSelected(null);
        _start = p;
        _draft = new Annotation
        {
            Kind = ActiveTool, ColorArgb = ActiveColor, StrokeWidth = ActiveStroke, BlurStrength = ActiveBlurStrength,
            X0 = p.X, Y0 = p.Y, X1 = p.X, Y1 = p.Y
        };
        if (ActiveTool == ToolKind.Step) { _draft = Model.CreateStep(); _draft.ColorArgb = ActiveColor; _draft.StrokeWidth = ActiveStroke; _draft.X0 = p.X; _draft.Y0 = p.Y; }
        CaptureMouse();
    }

    protected override void OnMouseMove(MouseEventArgs e)
    {
        if (_space && IsMouseCaptured && Mouse.LeftButton == MouseButtonState.Pressed)
        {
            var cur = e.GetPosition(this);
            var moved = new Point(_grabStartPan.X + (cur.X - _grabStartView.X),
                                  _grabStartPan.Y + (cur.Y - _grabStartView.Y));
            Model.Pan = ViewportMath.ClampPan(ContentSize, ViewportSize, _scale, moved);
            InvalidateVisual();
            return;
        }
        if (_draggingText && _textDragStart is { } ds)
        {
            var pp = ToImage(e.GetPosition(this));
            _textDragRect = new Rect(
                new Point(Math.Min(ds.X, pp.X), Math.Min(ds.Y, pp.Y)),
                new Point(Math.Max(ds.X, pp.X), Math.Max(ds.Y, pp.Y)));
            InvalidateVisual();
            return;
        }
        var p = ToImage(e.GetPosition(this));

        if (_marqueeStart is { } start)
        {
            _marquee = new Rect(start, p);
            _selection.Clear();
            _selection.UnionWith(_marqueeBase);
            _selection.UnionWith(Model.Annotations.Where(annotation => _marquee.Value.IntersectsWith(SelectionGeometry.VisualBounds(annotation))));
            NotifySelectionChanged();
            return;
        }

        if (_rotating && _selected is not null && _editBefore is not null)
        {
            SelectionGeometry.RotateTo(_selected, _editBefore, _rotateStart, p,
                coarse: Keyboard.Modifiers.HasFlag(ModifierKeys.Shift));
            InvalidateVisual(); ContentChanged?.Invoke();
            return;
        }

        if (_resizing && _selected is not null && _editBefore is not null)
        {
            SelectionGeometry.ResizeTo(_selected, _editBefore, _handle, p);
            InvalidateVisual(); ContentChanged?.Invoke();
            return;
        }

        if (_moving && _selected is not null)
        {
            double dx = p.X - _last.X, dy = p.Y - _last.Y;
            _selected.X0 += dx; _selected.Y0 += dy; _selected.X1 += dx; _selected.Y1 += dy;
            _last = p;
            InvalidateVisual(); ContentChanged?.Invoke();
            return;
        }

        if (ActiveTool == ToolKind.Select && _selected is not null)
            Cursor = ShowsRotationHandle(_selected) && HitRotationHandle(p, _selected, out _) ? Cursors.Hand
                : SelectionGeometry.HitHandle(p, _selected, (HandleR + 7) / _scale) >= 0 ? Cursors.SizeNWSE : Cursors.Arrow;

        if (_draft is null) return;
        _draft.X1 = p.X; _draft.Y1 = p.Y;
        InvalidateVisual();
    }

    protected override void OnMouseLeftButtonUp(MouseButtonEventArgs e)
    {
        if (_marqueeStart is not null)
        {
            _marqueeStart = null;
            _marquee = null;
            _marqueeBase.Clear();
            ReleaseMouseCapture();
            InvalidateVisual();
            return;
        }
        if (_space) { if (IsMouseCaptured) ReleaseMouseCapture(); return; }
        if (_draggingText)
        {
            _draggingText = false;
            if (IsMouseCaptured) ReleaseMouseCapture();
            var rect = _textDragRect;
            _textDragStart = null;
            double fontSize = rect.Height >= 2
                ? TextLayout.FontSizeForDragHeight(rect.Height)
                : TextLayout.FontSizeForStroke(ActiveStroke);
            BeginTextEdit(null, new Point(rect.X, rect.Y), fontSize, ActiveColor, "");
            return;
        }
        if (_rotating) { FinishSelectionMutation(); _rotating = false; ReleaseMouseCapture(); InvalidateVisual(); return; }
        if (_resizing) { FinishSelectionMutation(); _resizing = false; _handle = -1; ReleaseMouseCapture(); return; }
        if (_moving) { FinishSelectionMutation(); _moving = false; ReleaseMouseCapture(); return; }
        if (_draft is null) return;
        ReleaseMouseCapture();
        var d = _draft; _draft = null;
        if (d.Kind == ToolKind.Crop)
        {
            // Clamp to the image and require a real drag (matches the macOS
            // editor's > 4 px guard): a bare click used to commit a 0×0 crop,
            // and Copy/Save then threw on new Bitmap(0, 0).
            int x = (int)Math.Min(d.X0, d.X1), y = (int)Math.Min(d.Y0, d.Y1);
            int left = Math.Max(0, x), top = Math.Max(0, y);
            int right = Math.Min(_w, x + (int)Math.Abs(d.X1 - d.X0));
            int bottom = Math.Min(_h, y + (int)Math.Abs(d.Y1 - d.Y0));
            if (right - left > 4 && bottom - top > 4)
                Model.SetCrop(new Capture.PixelRect(left, top, right - left, bottom - top));
            return;
        }
        Model.Add(d);
        SetSelected(d);   // auto-select the fresh shape so size/colour edits apply to it immediately
        if (d.Kind == ToolKind.Step) BeginStepComment(d, fresh: true);
    }

    // ===== Edits applied to the current selection =====
    public void SelectAt(Point p, bool extend = false)
    {
        var hit = SelectionGeometry.HitTest(Model.Annotations, ToImage(p));
        if (extend && hit is not null) ToggleSelected(hit);
        else if (!extend) SetSelected(hit);
    }

    private void ToggleSelected(Annotation annotation)
    {
        if (!_selection.Remove(annotation)) _selection.Add(annotation);
        NotifySelectionChanged();
    }
    public void ApplyColorToSelected(uint argb)
    {
        if (_selected is null) return;
        Model.MutateMany(_selection, annotation => annotation.ColorArgb = argb);
    }
    // Coalesced: slider drags fire per tick — one undo step per gesture instead
    // of Ctrl+Z rewinding the slider one notch at a time.
    public void ApplyStrokeToSelected(double w)
    {
        if (_selected is null) return;
        Model.MutateCoalesced(_selected, "stroke", a => a.StrokeWidth = w);
    }
    public void ApplyBlurToSelected(int strength)
    {
        if (_selected is null || _selected.Kind != ToolKind.Blur) return;
        Model.MutateCoalesced(_selected, "blur", a => a.BlurStrength = strength);
    }
    public void DeleteSelected()
    {
        if (_selected is null) return;
        var selected = _selection.ToArray();
        SetSelected(null);
        Model.RemoveMany(selected);
    }

    private void SetSelected(Annotation? a)
    {
        _selection.Clear();
        if (a is not null) _selection.Add(a);
        NotifySelectionChanged();
    }

    private void NotifySelectionChanged()
    {
        _selected = _selection.FirstOrDefault();
        InvalidateVisual();
        SelectionChanged?.Invoke();
    }

    private void FinishSelectionMutation()
    {
        if (_selected is not null && _editBefore is not null)
            Model.RecordMutation(_selected, _editBefore);
        _editBefore = null;
    }

    // ===== Inline text editing =====
    private static Annotation StripComment(Annotation a) { var c = a.Clone(); c.Text = ""; return c; }

    private void BeginStepComment(Annotation step, bool fresh)
    {
        BeginTextEdit(step, StepGeometry.BubbleOrigin(step), StepGeometry.CommentFontSize(step), step.ColorArgb, step.Text);
        _editingStepFresh = fresh;
        _editingStepComment = true;
        if (_textBox is not null)
        {
            _textBox.Background = new SolidColorBrush(System.Windows.Media.Color.FromArgb(191, 33, 33, 33));
            _textBox.Foreground = Brushes.White;
            _textBox.CaretBrush = Brushes.White;
            _textBox.BorderBrush = new SolidColorBrush(System.Windows.Media.Color.FromArgb(77, 255, 255, 255));
            _textBox.BorderThickness = new Thickness(1);
        }
        InvalidateArrange();
    }

    private void BeginTextEdit(Annotation? existing, Point imageOrigin, double fontSize, uint color, string initial)
    {
        CommitTextEdit();   // safety: never two editors at once
        _editingStepFresh = false;   // plain text edits clear the flags; BeginStepComment sets them after this returns
        _editingStepComment = false;
        _editingAnno = existing;
        _editOrigin = imageOrigin;
        _editFontSize = fontSize;
        _editRotation = existing?.Rotation ?? 0;   // 0 for steps: only text can rotate
        _editColor = color;

        var tb = new TextBox
        {
            Text = initial,
            AcceptsReturn = true,
            AcceptsTab = false,
            BorderThickness = new Thickness(0),
            Background = Brushes.Transparent,
            Foreground = new SolidColorBrush(ColorFromArgb(color)),
            CaretBrush = new SolidColorBrush(ColorFromArgb(color)),
            Padding = new Thickness(0),
            FontFamily = new FontFamily(TextLayout.FontFamily),
            TextWrapping = TextWrapping.NoWrap,
            VerticalContentAlignment = VerticalAlignment.Top,
        };
        tb.TextChanged += (_, _) => { InvalidateMeasure(); InvalidateArrange(); };
        tb.PreviewKeyDown += TextBoxPreviewKeyDown;
        tb.LostKeyboardFocus += (_, _) => CommitTextEdit();
        _textBox = tb;
        AddVisualChild(tb);
        AddLogicalChild(tb);
        InvalidateMeasure(); InvalidateArrange(); InvalidateVisual();
        Dispatcher.BeginInvoke(() =>
        {
            tb.Focus();
            tb.CaretIndex = tb.Text.Length;
        });
    }

    private void TextBoxPreviewKeyDown(object sender, KeyEventArgs e)
    {
        if (e.Key == Key.Escape) { e.Handled = true; CommitTextEdit(); }
        // Enter inserts a newline (AcceptsReturn=true).
    }

    public void CommitTextEdit()
    {
        if (_textBox is null) return;
        var tb = _textBox;
        string raw = tb.Text;
        string trimmed = raw.Trim();
        _textBox = null;                       // guard against re-entry from LostKeyboardFocus
        var existing = _editingAnno;
        _editingAnno = null;
        tb.PreviewKeyDown -= TextBoxPreviewKeyDown;
        RemoveVisualChild(tb);
        RemoveLogicalChild(tb);

        bool wasFresh = _editingStepFresh;
        _editingStepFresh = false;
        if (existing is not null)
        {
            if (existing.Kind == ToolKind.Step)
            {
                // A step keeps its badge even when the comment is empty. A
                // just-placed step folds the comment into its Add command (one
                // undo); a re-edit records its own undo step.
                if (wasFresh) { existing.Text = raw; InvalidateVisual(); ContentChanged?.Invoke(); }
                else Model.Mutate(existing, a => a.Text = raw);
                SetSelected(existing);
            }
            else if (trimmed.Length == 0) Model.Remove(existing);
            else { Model.Mutate(existing, a => a.Text = raw); SetSelected(existing); }
        }
        else if (trimmed.Length != 0)
        {
            var a = new Annotation
            {
                Kind = ToolKind.Text,
                ColorArgb = _editColor,
                StrokeWidth = TextLayout.StrokeForFontSize(_editFontSize),
                X0 = _editOrigin.X, Y0 = _editOrigin.Y, X1 = _editOrigin.X, Y1 = _editOrigin.Y,
                Text = raw,
            };
            Model.Add(a);
            SetSelected(a);
        }
        InvalidateMeasure(); InvalidateArrange(); InvalidateVisual();
        Focus();
    }
}
