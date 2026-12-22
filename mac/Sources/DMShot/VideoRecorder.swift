import AVFoundation
import ScreenCaptureKit
import CoreMedia
import AppKit

struct VideoSource {
    let displayID: CGDirectDisplayID
    /// nil = full display; else crop rect in POINTS (top-left origin) within the display.
    let cropPoints: CGRect?
    /// Record the mouse pointer (Settings → Capture → Cursor in recordings).
    var showsCursor: Bool = true
}

/// Records a display (optionally cropped) to a temp .mov via SCStream + AVAssetWriter.
/// macOS binding of pipeline steps 1–3. Hard-capped at 60s.
final class VideoRecorder: NSObject, SCStreamOutput, SCStreamDelegate {
    static let maxDuration: TimeInterval = 60

    var onElapsed: ((TimeInterval) -> Void)?
    var onAutoStop: (() -> Void)?
    /// Fired on the main thread when the stream dies mid-recording (display
    /// unplugged, Screen Recording revoked, system teardown) or the movie file
    /// can't be written. Without this the HUD keeps counting over a dead
    /// recording and Stop silently produces nothing.
    var onStreamError: ((Error) -> Void)?

    private let queue = DispatchQueue(label: "info.schwabe.dmshot.recorder")
    private var stream: SCStream?
    private var writer: AVAssetWriter?
    private var input: AVAssetWriterInput?
    private var sessionStarted = false
    // Only touched on `queue`. False once the writer failed or teardown began:
    // AVAssetWriter raises an uncatchable NSException when it is started twice or
    // fed after finishing, so a late frame must never reach it.
    private var acceptsFrames = false
    private var isLive = false          // start() succeeded → failures go to onStreamError
    private var writeError: Error?      // failure before that → thrown by start()
    private var outputURL: URL?
    private var startDate: Date?
    private var timer: Timer?

    func start(source: VideoSource) async throws {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        guard let display = content.displays.first(where: { $0.displayID == source.displayID })
            ?? content.displays.first else { throw CaptureError.noDisplay }

        let screen = ScreenCapture.nsScreen(for: display.displayID)
        let scale = screen?.backingScaleFactor ?? 2

        let config = SCStreamConfiguration()
        config.showsCursor = source.showsCursor         // default on: cursor is wanted in how-to clips
        config.minimumFrameInterval = CMTime(value: 1, timescale: 60)
        config.queueDepth = 6
        if let crop = source.cropPoints {
            config.sourceRect = crop                    // points, top-left within display
            config.width = Int(crop.width * scale)
            config.height = Int(crop.height * scale)
        } else {
            // SCDisplay reports points; multiply by the backing scale like the
            // crop branch, or full-screen recordings come out blurry on Retina.
            config.width = Int(CGFloat(display.width) * scale)
            config.height = Int(CGFloat(display.height) * scale)
        }

        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("dmshot-rec-\(Int(Date().timeIntervalSince1970)).mov")
        try? FileManager.default.removeItem(at: url)
        try prepareWriter(url: url, width: config.width, height: config.height)

        // Exclude our own windows (Stop control, region frame, editor) from the
        // recording. Excluding the application also covers windows created after
        // this snapshot, unlike excludingWindows.
        let ownApp = content.applications.filter {
            $0.bundleIdentifier == Bundle.main.bundleIdentifier
        }
        let filter = SCContentFilter(display: display, excludingApplications: ownApp,
                                     exceptingWindows: [])
        let stream = SCStream(filter: filter, configuration: config, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        self.stream = stream
        try await stream.startCapture()

        // The first frames may arrive before startCapture() returns. If writing them
        // already failed, fail the start instead of reporting a live recording.
        let failure: Error? = await MainActor.run {
            if let error = self.goLive() { return error }
            self.startDate = Date()
            self.timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
                guard let self, let start = self.startDate else { return }
                let elapsed = Date().timeIntervalSince(start)
                self.onElapsed?(elapsed)
                if elapsed >= Self.maxDuration {
                    // Fix 2: invalidate before firing so auto-stop fires exactly once
                    self.timer?.invalidate(); self.timer = nil
                    self.onAutoStop?()
                }
            }
            return nil
        }
        if let failure {
            await cancel()
            throw failure
        }
    }

    /// Creates the writer and arms frame handling. Internal for tests.
    func prepareWriter(url: URL, width: Int, height: Int) throws {
        let w = try AVAssetWriter(outputURL: url, fileType: .mov)
        let settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
        ]
        let inp = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        inp.expectsMediaDataInRealTime = true
        w.add(inp)

        // Publish the writer state via the sample-handler queue BEFORE the
        // stream can deliver its first buffer: didOutputSampleBuffer reads these
        // fields on `queue`, and plain assignments from this async context have
        // no happens-before with that (the teardown paths drain the queue, the
        // setup path didn't). No callbacks exist yet, so sync is uncontended.
        queue.sync {
            self.outputURL = url
            self.writer = w
            self.input = inp
            self.sessionStarted = false
            self.isLive = false
            self.writeError = nil
            self.acceptsFrames = true
        }
    }

    /// From here on write failures are reported through `onStreamError`; returns
    /// one that already happened. Internal for tests.
    func goLive() -> Error? {
        queue.sync {
            isLive = true
            return writeError
        }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
                of type: SCStreamOutputType) {
        guard type == .screen, CMSampleBufferDataIsReady(sampleBuffer) else { return }
        // Append only COMPLETE frames. When the captured area is static (common for
        // a small section), SCStream emits idle/blank frames that carry no fresh
        // surface; appending them fails the AVAssetWriter with AVErrorUnknown
        // (-11800) and aborts the whole recording. Skip any non-complete frame.
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]],
              let statusRaw = attachments.first?[.status] as? Int,
              let status = SCFrameStatus(rawValue: statusRaw), status == .complete
        else { return }
        write(sampleBuffer)
    }

    /// Appends one complete frame. Runs on `queue`; internal for tests.
    func write(_ sampleBuffer: CMSampleBuffer) {
        guard acceptsFrames, let writer, let input else { return }
        if !sessionStarted {
            guard writer.startWriting() else { return failWriting(writer) }
            writer.startSession(atSourceTime: CMSampleBufferGetPresentationTimeStamp(sampleBuffer))
            sessionStarted = true
        }
        if input.isReadyForMoreMediaData, !input.append(sampleBuffer) {
            failWriting(writer)
        }
    }

    /// The writer can't recover once it failed: drop all further frames and report once.
    private func failWriting(_ writer: AVAssetWriter) {
        acceptsFrames = false
        let error = writer.error ?? AVError(.unknown)
        NSLog("[VideoRecorder] writing failed: %@", String(describing: error as NSError))
        writeError = error
        guard isLive else { return }
        DispatchQueue.main.async { [weak self] in self?.onStreamError?(error) }
    }

    /// Waits for in-flight frames and drops any later one, even if stopCapture() failed.
    private func stopAcceptingFrames() async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            queue.async {
                self.acceptsFrames = false
                cont.resume()
            }
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        DispatchQueue.main.async { [weak self] in self?.onStreamError?(error) }
    }

    /// Stop and finalize. Returns the temp .mov URL (nil on failure).
    func stop() async -> URL? {
        await MainActor.run { self.timer?.invalidate(); self.timer = nil }
        try? await stream?.stopCapture()
        // Fix 3: drain in-flight delegate callbacks before markAsFinished
        await stopAcceptingFrames()
        // No complete frame ever arrived → startWriting() never ran; finalizing
        // an unstarted writer is an AVFoundation programming error. Nothing was
        // recorded, so just clean up and report failure.
        guard sessionStarted else {
            if let failed = outputURL { try? FileManager.default.removeItem(at: failed) }
            reset()
            return nil
        }
        input?.markAsFinished()
        await writer?.finishWriting()
        let url = (writer?.status == .completed) ? outputURL : nil
        if url == nil, let failed = outputURL {
            try? FileManager.default.removeItem(at: failed)  // don't leak failed recordings
        }
        reset()
        return url
    }

    /// Stop and discard the temp file.
    func cancel() async {
        // Fix 4: fast cancel — invalidate timer, stop stream, drain barrier, cancelWriting
        await MainActor.run { self.timer?.invalidate(); self.timer = nil }
        try? await stream?.stopCapture()
        await stopAcceptingFrames()
        // markAsFinished not needed before cancelWriting
        writer?.cancelWriting()
        let url = outputURL
        reset()
        if let url { try? FileManager.default.removeItem(at: url) }
    }

    private func reset() {
        // Fix 4 (minor): also invalidate timer in reset so it's always stopped
        timer?.invalidate(); timer = nil
        stream = nil; writer = nil; input = nil; sessionStarted = false
        outputURL = nil; startDate = nil
    }
}
