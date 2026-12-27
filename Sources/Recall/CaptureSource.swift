import Foundation
import CoreGraphics
import CoreMedia
import CoreVideo
import ScreenCaptureKit

struct CaptureConfiguration: Equatable {
    let displayID: CGDirectDisplayID
    let width: Int
    let height: Int
    let frameRate: Int32
}

enum CaptureBackend: String {
    case screenCaptureKit
    case displayStream
}

enum CaptureEvent {
    /// An IOSurface-backed BGRA frame, stamped in host time.
    case frame(CVPixelBuffer, CMTime)
    /// The screen did not change since the last frame.
    case idle
}

struct CaptureError: LocalizedError {
    let message: String
    /// Worth retrying as is (the display or content was briefly unavailable), as opposed to a
    /// sign that this capture backend does not work here.
    var isTransient = false
    var errorDescription: String? { message }
}

/// A source of screen frames.
protocol CaptureSource: AnyObject {
    /// Delivers events and calls `completion` on `queue`. `stopHandler` reports an unexpected
    /// stop (display disconnected, capture revoked) and may be called on any thread.
    func start(
        configuration: CaptureConfiguration,
        queue: DispatchQueue,
        eventHandler: @escaping (CaptureEvent) -> Void,
        stopHandler: @escaping (Error) -> Void,
        completion: @escaping (Error?) -> Void
    )
    func stop(completion: @escaping () -> Void)
}

// MARK: - ScreenCaptureKit

/// Captures the display with ScreenCaptureKit and leaves Recall's own windows (the drag HUD)
/// out of the recording.
final class ScreenCaptureKitSource: NSObject, CaptureSource, SCStreamOutput, SCStreamDelegate {
    // Confined to the queue passed to `start`.
    private var stream: SCStream?
    private var isStopped = true
    private var eventHandler: ((CaptureEvent) -> Void)?
    // Also read on ScreenCaptureKit's delegate queue.
    private let stopHandlerLock = NSLock()
    private var stopHandler: ((Error) -> Void)?

    func start(
        configuration: CaptureConfiguration,
        queue: DispatchQueue,
        eventHandler: @escaping (CaptureEvent) -> Void,
        stopHandler: @escaping (Error) -> Void,
        completion: @escaping (Error?) -> Void
    ) {
        isStopped = false
        self.eventHandler = eventHandler
        stopHandlerLock.withCriticalSection { self.stopHandler = stopHandler }

        SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: false) { content, error in
            queue.async {
                self.startStream(content: content, fetchError: error, configuration: configuration, queue: queue, completion: completion)
            }
        }
    }

    private func startStream(
        content: SCShareableContent?,
        fetchError: Error?,
        configuration: CaptureConfiguration,
        queue: DispatchQueue,
        completion: @escaping (Error?) -> Void
    ) {
        do {
            let display = try ScreenCaptureKitSource.display(
                in: content?.displays,
                matching: configuration.displayID,
                id: { $0.displayID },
                isStopped: isStopped,
                fetchError: fetchError
            ).get()
            let ownApplications = ScreenCaptureKitSource.ownApplications(in: content?.applications, processID: { $0.processID })
            let filter = SCContentFilter(display: display, excludingApplications: ownApplications, exceptingWindows: [])
            let stream = SCStream(filter: filter, configuration: ScreenCaptureKitSource.streamConfiguration(for: configuration), delegate: self)
            try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
            self.stream = stream
            stream.startCapture { error in
                queue.async { completion(error) }
            }
        } catch {
            completion(error)
        }
    }

    /// The display to capture among those ScreenCaptureKit listed, or why capture cannot start.
    static func display<Display>(
        in displays: [Display]?,
        matching displayID: CGDirectDisplayID,
        id: (Display) -> CGDirectDisplayID,
        isStopped: Bool,
        fetchError: Error?
    ) -> Result<Display, CaptureError> {
        // stop() may have run while the content was fetched; creating the stream now would
        // leave it capturing with nobody to stop it.
        guard !isStopped else {
            return .failure(CaptureError(message: "Capture was stopped before it started.", isTransient: true))
        }
        guard let displays = displays else {
            return .failure(CaptureError(message: fetchError?.localizedDescription ?? "Shareable content is unavailable.", isTransient: true))
        }
        guard let display = displays.first(where: { id($0) == displayID }) else {
            return .failure(CaptureError(message: "Display \(displayID) is not available.", isTransient: true))
        }
        return .success(display)
    }

    /// Recall's own entry among the listed applications, so its windows stay out of the recording.
    static func ownApplications<Application>(
        in applications: [Application]?,
        processID: (Application) -> pid_t,
        ownProcessID: pid_t = ProcessInfo.processInfo.processIdentifier
    ) -> [Application] {
        let own = (applications ?? []).filter { processID($0) == ownProcessID }
        if own.isEmpty {
            Log.recorder.notice("Recall is not listed by ScreenCaptureKit; its windows stay in the recording")
        }
        return own
    }

    static func streamConfiguration(for configuration: CaptureConfiguration) -> SCStreamConfiguration {
        let streamConfiguration = SCStreamConfiguration()
        streamConfiguration.width = configuration.width
        streamConfiguration.height = configuration.height
        streamConfiguration.minimumFrameInterval = CMTime(value: 1, timescale: configuration.frameRate)
        streamConfiguration.pixelFormat = kCVPixelFormatType_32BGRA
        streamConfiguration.showsCursor = true
        // Room for frames held by the encoder plus the last frame kept for idle chunks.
        streamConfiguration.queueDepth = 6
        return streamConfiguration
    }

    func stop(completion: @escaping () -> Void) {
        isStopped = true
        eventHandler = nil
        stopHandlerLock.withCriticalSection { stopHandler = nil }
        guard let stream = stream else {
            completion()
            return
        }
        self.stream = nil
        stream.stopCapture { _ in
            // Keep the source alive until the stream has stopped.
            _ = self
            completion()
        }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        if let event = ScreenCaptureKitSource.event(from: sampleBuffer, type: type) {
            eventHandler?(event)
        }
    }

    static func event(from sampleBuffer: CMSampleBuffer, type: SCStreamOutputType) -> CaptureEvent? {
        guard type == .screen, let status = frameStatus(of: sampleBuffer) else { return nil }
        switch status {
        case .complete:
            return CMSampleBufferGetImageBuffer(sampleBuffer).map { .frame($0, CMSampleBufferGetPresentationTimeStamp(sampleBuffer)) }
        case .idle, .blank, .suspended, .started:
            // No new image, but proof that the stream works (the start watchdog counts these).
            return .idle
        default:
            return nil
        }
    }

    static func frameStatus(of sampleBuffer: CMSampleBuffer) -> SCFrameStatus? {
        guard sampleBuffer.isValid,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let rawStatus = attachments.first?[.status] as? Int else { return nil }
        return SCFrameStatus(rawValue: rawStatus)
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        let handler = stopHandlerLock.withCriticalSection { stopHandler }
        handler?(error)
    }
}
