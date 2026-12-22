using System;
using System.Collections.Generic;
using System.Windows;
using System.Windows.Threading;
using DMShot.Localization;
using DMShot.Platform;

namespace DMShot.Video;

public partial class GifViewerWindow : Window
{
    private byte[] _gifBytes;
    private string _gifPath;
    private readonly IClipboardService _clipboard;
    /// <summary>Post-hoc Standard→Small hook (wired by the app layer): receives the
    /// converted GIF + thumbnail on the UI thread to replace history + clipboard.</summary>
    private readonly Func<byte[], System.Drawing.Bitmap, string?>? _onConverted;

    private readonly DispatcherTimer _timer = new();
    private IReadOnlyList<GifPreviewDecoder.Frame> _frames = Array.Empty<GifPreviewDecoder.Frame>();
    private int _frameIndex;
    private bool _closed;
    public Task PendingConversion { get; private set; } = Task.CompletedTask;
    private long _decodeRevision;
    private readonly Func<string?>? _defaultSaveFolder;   // Einstellung, beim Speichern gelesen

    public GifViewerWindow(byte[] gifBytes, string gifPath, IClipboardService clipboard,
                           Func<byte[], System.Drawing.Bitmap, string?>? onConverted = null,
                           Func<string?>? defaultSaveFolder = null)
    {
        InitializeComponent();
        DMShot.Platform.DarkTitleBar.Apply(this);

        // WPF centers on the cursor's monitor. Reserve room for the action bar
        // even on a small display with a high DPI scale.
        WindowStartupLocation = WindowStartupLocation.CenterScreen;
        if (DMShot.Editor.PinWindow.CursorPositionPx() is { } cursor)
        {
            var probe = new System.Drawing.Rectangle((int)cursor.X, (int)cursor.Y, 1, 1);
            var (work, scale) = MonitorMetrics.ForBounds(probe);
            if (work.Width > 1 && work.Height > 1)
            {
                MinWidth = Math.Min(MinWidth, work.Width / scale);
                MinHeight = Math.Min(MinHeight, work.Height / scale);
                Width = Math.Min(Width, work.Width / scale);
                Height = Math.Min(Height, work.Height / scale);
            }
        }

        _gifBytes    = gifBytes;
        _gifPath     = gifPath;
        _clipboard   = clipboard;
        _onConverted = onConverted;
        _defaultSaveFolder = defaultSaveFolder;

        _timer.Tick += OnTimerTick;

        // Stop the timer and release resources when the window closes.
        Closed += (_, _) => { _closed = true; _timer.Stop(); };

        // Decode into fully-composited, full-canvas frames (see GifPreviewDecoder — our
        // encoder writes cropped delta frames that must be composited before display).
        // OFF the dispatcher: a 60 s recording is hundreds of full-canvas frames, and
        // decoding them synchronously here froze the whole app ("Not Responding").
        // Copy/Save work meanwhile — they only need _gifBytes, not the decoded frames.
        _ = LoadFramesAsync(gifBytes);

        // Wire up buttons.
        SaveButton.Click += OnSaveClick;
        CopyButton.Click += OnCopyClick;

        // One-way Standard→Small conversion — only when it would actually shrink.
        if (_onConverted != null && GifResample.IsConvertibleToSmall(gifBytes))
        {
            ConvertButton.Visibility = Visibility.Visible;
            ConvertButton.Click += OnConvertClick;
        }
    }

    /// <summary>Decode on a pool thread, then swap the decoded frames in and (re)start
    /// playback. The decoded BitmapSources are frozen, so cross-thread hand-off is safe.
    /// Serves both the initial GIF and the converted Small GIF.</summary>
    private async System.Threading.Tasks.Task LoadFramesAsync(byte[] bytes)
    {
        long revision = ++_decodeRevision;
        _timer.Stop();
        DecodingLabel.Visibility = Visibility.Visible;
        var frames = await System.Threading.Tasks.Task.Run(() => GifPreviewDecoder.Decode(bytes));
        if (_closed || revision != _decodeRevision) return; // closed or superseded
        DecodingLabel.Visibility = Visibility.Collapsed;
        _frames = frames;
        _frameIndex = 0;
        if (_frames.Count > 0) GifImage.Source = _frames[0].Image;
        if (_frames.Count > 1)
        {
            _timer.Interval = TimeSpan.FromMilliseconds(_frames[0].DelayMs);
            _timer.Start();
        }
    }

    // ── Convert to Small (mac parity) ─────────────────────────────────────────
    private async void OnConvertClick(object sender, RoutedEventArgs e)
    {
        if (!PendingConversion.IsCompleted) return;
        PendingConversion = ConvertAsync();
        await PendingConversion;
    }

    private async Task ConvertAsync()
    {
        try
        {
            ConvertButton.IsEnabled = false;
            ConvertingLabel.Visibility = Visibility.Visible;
            Cursor = System.Windows.Input.Cursors.Wait;
            var bytes = _gifBytes;
            var result = await System.Threading.Tasks.Task.Run(() => GifResample.MakeSmall(bytes));
            Cursor = null;
            ConvertingLabel.Visibility = Visibility.Collapsed;
            if (result is null)
            {
                ConvertButton.IsEnabled = true;   // failed: original untouched
                return;
            }
            var (smallGif, thumb) = result.Value;
            if (_closed) { thumb.Dispose(); return; }
            string? savedPath;
            using (thumb) { savedPath = _onConverted?.Invoke(smallGif, thumb); }
            if (savedPath is null)
            {
                ConvertButton.IsEnabled = true;
                return; // keep the original viewer and allow retry after storage recovers
            }
            _gifPath = savedPath;

            // Swap the viewer to the small GIF; the button is gone (one-way).
            _gifBytes = smallGif;
            ConvertButton.Visibility = Visibility.Collapsed;
            await LoadFramesAsync(smallGif);
        }
        catch (Exception ex)
        {
            if (!_closed) { ConvertButton.IsEnabled = true; Alerts.Show("gifFailedMessage", ex); }
        }
        finally { if (!_closed) { Cursor = null; ConvertingLabel.Visibility = Visibility.Collapsed; } }
    }

    // ── Animation ─────────────────────────────────────────────────────────────
    // Per-frame delays vary, so re-arm the timer to the next frame's delay each tick.
    private void OnTimerTick(object? sender, EventArgs e)
    {
        if (_frames.Count == 0) return;
        _frameIndex = (_frameIndex + 1) % _frames.Count;
        GifImage.Source = _frames[_frameIndex].Image;
        _timer.Interval = TimeSpan.FromMilliseconds(_frames[_frameIndex].DelayMs);
    }

    // ── Save (V18) ────────────────────────────────────────────────────────────
    private void OnSaveClick(object sender, RoutedEventArgs e)
    {
        var dir = DMShot.Settings.SaveLocation.Effective(_defaultSaveFolder?.Invoke());
        try { DMShot.Settings.SaveLocation.EnsureExists(dir); } catch (Exception ex) { System.Diagnostics.Debug.WriteLine(ex); }
        var dlg = new Microsoft.Win32.SaveFileDialog
        {
            InitialDirectory = dir,
            FileName   = DMShot.Editor.ScreenshotFilename.Unique(
                             DMShot.Editor.ScreenshotFilename.Base(DateTime.Now),
                             _ => false,
                             "gif"),
            Filter     = Loc.Instance["saveDialogGifFilter"],
            DefaultExt = "gif",
        };
        if (dlg.ShowDialog() == true
            && Alerts.Guard(() => System.IO.File.WriteAllBytes(dlg.FileName, _gifBytes)))
            DMShot.Settings.SaveLocation.Remember(dlg.FileName, _defaultSaveFolder?.Invoke());
    }

    // ── Copy (V19) ────────────────────────────────────────────────────────────
    private void OnCopyClick(object sender, RoutedEventArgs e)
    {
        if (!Alerts.Guard(() => _clipboard.SetGif(_gifBytes, _gifPath), "clipboardFailedMessage")) return;
        Close(); // Successful copy dismisses the preview, matching macOS.
    }
}
