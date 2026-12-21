import AppKit
import UniformTypeIdentifiers

// Let the window size the preview, even when the animated image changes.
private final class GIFPreviewImageView: NSImageView {
    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: NSView.noIntrinsicMetric)
    }
}

/// Minimal window that plays an animated GIF (used when a video history entry is
/// clicked — the original .mov is gone by then, so we replay the GIF itself) and
/// lets the user save it to disk.
final class GIFViewerWindow: NSObject {
    private var window: NSWindow?
    private var gifData: Data?
    private var imageView: NSImageView?
    private var convertButton: NSButton?
    private var convertSpinner: NSProgressIndicator?
    /// Post-hoc Standard→Small hook (wired by the app layer): takes the current
    /// GIF, returns the converted one — or nil, in which case nothing changes.
    private var onConvert: ((Data) async -> Data?)?
    /// The "Default save folder" setting, read at save time so edits apply live.
    private let defaultSaveFolder: () -> String

    init(defaultSaveFolder: @escaping () -> String = { "" }) {
        self.defaultSaveFolder = defaultSaveFolder
    }

    func show(gifData: Data, title: String = "GIF", onConvert: ((Data) async -> Data?)? = nil) {
        self.gifData = gifData
        self.onConvert = onConvert
        guard let image = NSImage(data: gifData) else { return }

        let imageView = GIFPreviewImageView()
        imageView.image = image
        imageView.imageScaling = .scaleProportionallyUpOrDown
        imageView.animates = true   // NSImageView auto-animates animated GIFs
        imageView.translatesAutoresizingMaskIntoConstraints = false
        self.imageView = imageView

        let saveButton = NSButton(title: tr(.saveEllipsis), target: self, action: #selector(saveGIF))
        saveButton.bezelStyle = .rounded
        saveButton.translatesAutoresizingMaskIntoConstraints = false

        let copyButton = NSButton(title: tr(.copy), target: self, action: #selector(copyGIF))
        copyButton.bezelStyle = .rounded
        copyButton.keyEquivalent = "c"
        copyButton.keyEquivalentModifierMask = .command
        copyButton.translatesAutoresizingMaskIntoConstraints = false

        let container = NSView()
        container.addSubview(imageView)
        container.addSubview(saveButton)
        container.addSubview(copyButton)
        NSLayoutConstraint.activate([
            imageView.topAnchor.constraint(equalTo: container.topAnchor),
            imageView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            imageView.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            imageView.bottomAnchor.constraint(equalTo: saveButton.topAnchor, constant: -8),
            saveButton.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -12),
            saveButton.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -10),
            copyButton.trailingAnchor.constraint(equalTo: saveButton.leadingAnchor, constant: -8),
            copyButton.centerYAnchor.constraint(equalTo: saveButton.centerYAnchor),
        ])

        var controlsWidth = 24 + copyButton.fittingSize.width + 8 + saveButton.fittingSize.width
        // One-way Standard→Small conversion — only when it would actually shrink.
        if onConvert != nil, GIFResample.isConvertibleToSmall(gifData) {
            let convert = NSButton(title: tr(.gifConvertToSmall), target: self,
                                   action: #selector(convertToSmall))
            convert.bezelStyle = .rounded
            convert.translatesAutoresizingMaskIntoConstraints = false
            let spinner = NSProgressIndicator()
            spinner.style = .spinning
            spinner.controlSize = .small
            spinner.isHidden = true
            spinner.translatesAutoresizingMaskIntoConstraints = false
            container.addSubview(convert)
            container.addSubview(spinner)
            NSLayoutConstraint.activate([
                convert.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 12),
                convert.centerYAnchor.constraint(equalTo: saveButton.centerYAnchor),
                spinner.leadingAnchor.constraint(equalTo: convert.trailingAnchor, constant: 6),
                spinner.centerYAnchor.constraint(equalTo: convert.centerYAnchor),
            ])
            controlsWidth += convert.fittingSize.width + 6 + spinner.fittingSize.width + 8
            convertButton = convert
            convertSpinner = spinner
        }

        let style: NSWindow.StyleMask = [.titled, .closable, .resizable]
        let screen = NSScreen.main
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 900, height: 800)
        let available = NSWindow.contentRect(forFrameRect: visible, styleMask: style).size
        let minimumWidth = min(available.width, max(280, ceil(controlsWidth)))
        let size = Self.contentSize(image: image.size, available: available, minimumWidth: minimumWidth)
        let win = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                           styleMask: style, backing: .buffered, defer: false, screen: screen)
        win.title = title
        win.contentView = container
        win.contentMinSize = NSSize(width: minimumWidth, height: min(available.height, 144))
        win.setFrameOrigin(NSPoint(x: visible.midX - win.frame.width / 2,
                                   y: visible.midY - win.frame.height / 2))
        win.isReleasedWhenClosed = false
        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        window = win
    }

    static func contentSize(image: NSSize, available: NSSize, minimumWidth: CGFloat) -> NSSize {
        let footer: CGFloat = 44
        let width = min(900, available.width)
        let height = max(0, min(700, available.height - footer))
        let scale = min(1, width / max(1, image.width), height / max(1, image.height))
        return NSSize(width: max(minimumWidth, floor(image.width * scale)),
                      height: min(available.height, max(200, floor(image.height * scale)) + footer))
    }

    @objc private func convertToSmall() {
        guard let data = gifData, let onConvert else { return }
        convertButton?.isEnabled = false
        convertSpinner?.isHidden = false
        convertSpinner?.startAnimation(nil)
        Task { @MainActor in
            let small = await onConvert(data)
            convertSpinner?.stopAnimation(nil)
            convertSpinner?.isHidden = true
            if let small {
                gifData = small
                imageView?.image = NSImage(data: small)
                convertButton?.isHidden = true   // one-way; already small now
            } else {
                convertButton?.isEnabled = true  // failed: original untouched
            }
        }
    }

    @objc private func copyGIF() {
        guard let gifData else { return }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("dmshot-copy.gif")
        guard SaveGuard.performOrAlert({ try gifData.write(to: url) }) else { return }
        guard ImageUtils.copyGIF(data: gifData, fileURL: url) else {
            OperationAlert.show(title: .clipboardFailedTitle, body: .clipboardFailedBody)
            return
        }
        close()
        NSApp.hide(nil) // Return focus to the previous app for immediate paste.
    }

    @objc private func saveGIF() {
        guard let gifData else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.gif]
        let dir = SaveLocation.effective(defaultSaveFolder())
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        panel.directoryURL = dir
        panel.nameFieldStringValue = ScreenshotFilename.base(for: Date()) + ".gif"
        if panel.runModal() == .OK, let url = panel.url {
            if SaveGuard.performOrAlert({ try gifData.write(to: url) }) {
                SaveLocation.remember(savedFile: url, defaultPath: defaultSaveFolder())
            }
        }
    }

    func close() { window?.orderOut(nil); window = nil }
}
