import Foundation
import CoreGraphics
import CoreMedia
import CoreVideo
import IOSurface
import ScreenCaptureKit

struct CaptureSourceTests {
    private struct FetchFailure: LocalizedError {
        var errorDescription: String? { "content fetch failed" }
    }

    /// A BGRA sample buffer stamped at `seconds`, with an SCStreamFrameInfo status when given.
    private static func sampleBuffer(status: Int?, seconds: Int64 = 5) throws -> CMSampleBuffer {
        var pixelBuffer: CVPixelBuffer?
        CVPixelBufferCreate(kCFAllocatorDefault, 16, 16, kCVPixelFormatType_32BGRA, nil, &pixelBuffer)
        var format: CMVideoFormatDescription?
        var buffer: CMSampleBuffer?
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: CMTime(value: seconds, timescale: 1), decodeTimeStamp: .invalid)
        guard let image = pixelBuffer,
              CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: image, formatDescriptionOut: &format) == noErr,
              let format = format,
              CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: image, formatDescription: format, sampleTiming: &timing, sampleBufferOut: &buffer) == noErr,
              let sample = buffer,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true) else {
            throw TestFailure(description: "Could not create a sample buffer")
        }
        if let status = status {
            let frameInfo = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self) as NSMutableDictionary
            frameInfo[SCStreamFrameInfo.status.rawValue] = status
        }
        return sample
    }

    private static func surface() throws -> IOSurface {
        guard let surface = IOSurface(properties: [
            .width: 16, .height: 16, .bytesPerElement: 4, .pixelFormat: kCVPixelFormatType_32BGRA
        ]) else {
            throw TestFailure(description: "Could not create an IOSurface")
        }
        return surface
    }

    // MARK: - ScreenCaptureKit

    static func testScreenCaptureKitMapsFrameStatusToEvents() throws {
        let complete = try sampleBuffer(status: SCFrameStatus.complete.rawValue, seconds: 7)
        guard case .frame(_, let time)? = ScreenCaptureKitSource.event(from: complete, type: .screen) else {
            throw TestFailure(description: "A complete frame should become a frame event")
        }
        try check(time == CMTime(value: 7, timescale: 1), "The frame keeps its presentation time")

        for status in [SCFrameStatus.idle, .blank, .suspended, .started] {
            let event = ScreenCaptureKitSource.event(from: try sampleBuffer(status: status.rawValue), type: .screen)
            guard case .idle? = event else {
                throw TestFailure(description: "Status \(status.rawValue) should count as idle")
            }
        }
        try check(ScreenCaptureKitSource.event(from: try sampleBuffer(status: SCFrameStatus.stopped.rawValue), type: .screen) == nil, "A stopped frame carries no event")
    }

    static func testScreenCaptureKitIgnoresUnusableSampleBuffers() throws {
        try check(ScreenCaptureKitSource.event(from: try sampleBuffer(status: nil), type: .screen) == nil, "Frames without a status are ignored")
        let audio = SCStreamOutputType(rawValue: 1) ?? .screen
        try check(audio != .screen, "Expected a non-screen output type")
        try check(ScreenCaptureKitSource.event(from: try sampleBuffer(status: SCFrameStatus.complete.rawValue), type: audio) == nil, "Only screen output is recorded")

        let invalid = try sampleBuffer(status: SCFrameStatus.complete.rawValue)
        CMSampleBufferInvalidate(invalid)
        try check(ScreenCaptureKitSource.frameStatus(of: invalid) == nil, "Invalid sample buffers have no status")
    }

    static func testScreenCaptureKitDisplayResolution() throws {
        let displays: [CGDirectDisplayID] = [1, 2, 3]
        func resolve(_ list: [CGDirectDisplayID]?, _ id: CGDirectDisplayID, stopped: Bool = false, error: Error? = nil) -> Result<CGDirectDisplayID, CaptureError> {
            return ScreenCaptureKitSource.display(in: list, matching: id, id: { $0 }, isStopped: stopped, fetchError: error)
        }

        try check((try? resolve(displays, 2).get()) == 2, "The requested display should be found")

        let failures: [(Result<CGDirectDisplayID, CaptureError>, String)] = [
            (resolve(displays, 2, stopped: true), "Capture was stopped before it started."),
            (resolve(nil, 2, error: FetchFailure()), "content fetch failed"),
            (resolve(nil, 2), "Shareable content is unavailable."),
            (resolve(displays, 9), "Display 9 is not available.")
        ]
        for (result, message) in failures {
            guard case .failure(let error) = result else {
                throw TestFailure(description: "Expected failure: \(message)")
            }
            try check(error.message == message, "Expected \"\(message)\", got \"\(error.message)\"")
            try check(error.isTransient, "\"\(message)\" should be worth retrying")
        }
    }

    static func testScreenCaptureKitExcludesOnlyOwnApplication() throws {
        let processIDs: [pid_t] = [10, 20, 30]
        try check(ScreenCaptureKitSource.ownApplications(in: processIDs, processID: { $0 }, ownProcessID: 20) == [20], "Only Recall itself is excluded")
        try check(ScreenCaptureKitSource.ownApplications(in: processIDs, processID: { $0 }, ownProcessID: 99).isEmpty, "Nothing is excluded when Recall is not listed")
        try check(ScreenCaptureKitSource.ownApplications(in: nil as [pid_t]?, processID: { $0 }).isEmpty, "Nothing is excluded without content")
    }

    static func testScreenCaptureKitStreamConfiguration() throws {
        let configuration = ScreenCaptureKitSource.streamConfiguration(for: CaptureConfiguration(displayID: 1, width: 1280, height: 720, frameRate: 30))
        try check(configuration.width == 1280 && configuration.height == 720, "Output size should follow the configuration")
        try check(configuration.minimumFrameInterval == CMTime(value: 1, timescale: 30), "Frame interval should follow the frame rate")
        try check(configuration.pixelFormat == kCVPixelFormatType_32BGRA, "Frames should be BGRA")
        try check(configuration.showsCursor, "The cursor should be recorded")
    }

    // MARK: - CGDisplayStream

    static func testDisplayStreamMapsStatusToEvents() throws {
        var events: [CaptureEvent] = []
        var stops: [Error] = []
        func handle(_ status: CGDisplayStreamFrameStatus, _ surface: IOSurface?) {
            DisplayStreamSource.handle(status: status, displayTime: 0, frameSurface: surface, eventHandler: { events.append($0) }, stopHandler: { stops.append($0) })
        }

        handle(.frameComplete, try surface())
        guard events.count == 1, case .frame = events[0] else {
            throw TestFailure(description: "A complete frame should become a frame event")
        }
        handle(.frameComplete, nil)
        handle(.frameBlank, nil)
        try check(events.count == 1 && stops.isEmpty, "Frames without a surface and blank frames are ignored")

        handle(.frameIdle, nil)
        guard events.count == 2, case .idle = events[1] else {
            throw TestFailure(description: "An idle frame should become an idle event")
        }
        handle(.stopped, nil)
        try check(stops.count == 1, "A stopped stream should be reported")
    }

    static func testDisplayStreamStartFailure() throws {
        try check(DisplayStreamSource.startFailure(.success) == nil, "A started stream is no failure")
        try check(DisplayStreamSource.startFailure(nil)?.message == "Failed to create the display stream.", "A missing stream should be reported")
        let message = DisplayStreamSource.startFailure(.cannotComplete)?.message
        try check(message == "Display stream start failed: \(CGError.cannotComplete.rawValue)", "Start errors should carry their code, got \(String(describing: message))")
    }

    // MARK: - Factory and display info

    static func testMakeSourceFollowsBackend() throws {
        try check(RecorderEngine.makeSource(.screenCaptureKit) is ScreenCaptureKitSource, "Expected a ScreenCaptureKit source")
        try check(RecorderEngine.makeSource(.displayStream) is DisplayStreamSource, "Expected a display stream source")
    }

    static func testMainDisplayHasEvenDimensions() throws {
        let provider = DefaultDisplayInfoProvider()
        for native in [false, true] {
            let display = provider.mainDisplay(nativeResolution: native)
            try check(display.id == CGMainDisplayID(), "The main display should be recorded")
            try check(display.width % 2 == 0 && display.height % 2 == 0, "Encoders need even dimensions, got \(display.width)x\(display.height)")
        }
        let points = provider.mainDisplay(nativeResolution: false)
        let pixels = provider.mainDisplay(nativeResolution: true)
        try check(pixels.width >= points.width, "Native resolution is never smaller than the point size")
    }
}
