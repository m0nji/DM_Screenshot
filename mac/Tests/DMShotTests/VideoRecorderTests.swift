import XCTest
import AVFoundation
@testable import DMShot

/// The writer half of the recorder, driven with synthetic frames (no Screen
/// Recording needed). Regression: a failed `startWriting()` was retried on the
/// next frame, which AVFoundation answers with an uncatchable NSException.
final class VideoRecorderTests: XCTestCase {
    private var url: URL!

    override func setUp() {
        url = FileManager.default.temporaryDirectory
            .appendingPathComponent("dmshot-rec-test-\(UUID().uuidString).mov")
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: url)
    }

    private func frame(_ index: Int) throws -> CMSampleBuffer {
        var pixels: CVPixelBuffer?
        CVPixelBufferCreate(nil, 64, 64, kCVPixelFormatType_32BGRA,
                            [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &pixels)
        let buffer = try XCTUnwrap(pixels)
        var format: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(
            allocator: nil, imageBuffer: buffer, formatDescriptionOut: &format)
        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: 30),
            presentationTimeStamp: CMTime(value: CMTimeValue(index), timescale: 30),
            decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(
            allocator: nil, imageBuffer: buffer, formatDescription: try XCTUnwrap(format),
            sampleTiming: &timing, sampleBufferOut: &sample)
        return try XCTUnwrap(sample)
    }

    /// A recorder whose `startWriting()` fails: the output file already exists.
    private func makeFailingRecorder() throws -> VideoRecorder {
        let recorder = VideoRecorder()
        try recorder.prepareWriter(url: url, width: 64, height: 64)
        try Data("taken".utf8).write(to: url)
        return recorder
    }

    func testFailureBeforeLiveIsHandedToStart() async throws {
        let recorder = try makeFailingRecorder()
        recorder.onStreamError = { _ in XCTFail("start() reports this one") }
        for i in 0..<3 { recorder.write(try frame(i)) }   // crashed on the second frame
        XCTAssertNotNil(recorder.goLive())
        await recorder.cancel()
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testFailureWhileLiveIsReportedOnce() async throws {
        let recorder = try makeFailingRecorder()
        let reported = expectation(description: "error reported")
        reported.assertForOverFulfill = true
        recorder.onStreamError = { _ in reported.fulfill() }
        XCTAssertNil(recorder.goLive())
        for i in 0..<3 { recorder.write(try frame(i)) }
        await fulfillment(of: [reported], timeout: 5)
        let result = await recorder.stop()
        XCTAssertNil(result)
    }

    func testLateFramesAfterTeardownAreDropped() async throws {
        let recorder = VideoRecorder()
        try recorder.prepareWriter(url: url, width: 64, height: 64)
        await recorder.cancel()
        recorder.write(try frame(0))

        try recorder.prepareWriter(url: url, width: 64, height: 64)
        XCTAssertNil(recorder.goLive())
        for i in 0..<5 { recorder.write(try frame(i)) }
        let result = await recorder.stop()
        XCTAssertEqual(result, url)
        recorder.write(try frame(6))
        let tracks = try await AVURLAsset(url: url).loadTracks(withMediaType: .video)
        XCTAssertEqual(tracks.count, 1)
    }
}
