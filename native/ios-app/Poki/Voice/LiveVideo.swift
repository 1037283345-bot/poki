import AVFoundation
import ImageIO
import Observation
import WebRTC

@MainActor @Observable
final class LiveVideo {
    enum Source { case screen, camera }

    private(set) var sharing: Source?
    private(set) var available = false
    var cameraFailed = false
    private var sender: RTCRtpSender?
    private var factory: RTCPeerConnectionFactory?
    private var camera: RTCCameraVideoCapturer?
    private var capturer: RTCVideoCapturer?
    private var source: RTCVideoSource?
    private var lastFrame: UInt64?
    private var rendering = false
    private(set) var generation = UUID()

    func prepare(peer: RTCPeerConnection, factory: RTCPeerConnectionFactory) {
        let options = RTCRtpTransceiverInit()
        options.direction = .sendOnly
        sender = peer.addTransceiver(of: .video, init: options)?.sender
        self.factory = factory
    }

    static func acceptsVideo(_ answer: String) -> Bool {
        let lines = answer.split(whereSeparator: \.isNewline)
        guard let start = lines.firstIndex(where: { $0.hasPrefix("m=video ") }),
              let port = lines[start].split(separator: " ").dropFirst().first, (Int(port) ?? 0) > 0 else { return false }
        let video = lines.dropFirst(start + 1).prefix { !$0.hasPrefix("m=") }
        return video.contains(where: { $0 == "a=recvonly" || $0 == "a=sendrecv" })
            && video.contains(where: { $0.lowercased().contains(" h264/") })
    }

    func negotiated(_ answer: String) {
        available = sender != nil && Self.acceptsVideo(answer)
    }

    func start(_ choice: Source) async {
        guard available, sharing == nil, let factory, let sender else { return }
        generation = UUID()
        let token = generation
        sharing = choice
        let source = factory.videoSource()
        self.source = source
        switch choice {
        case .screen:
            capturer = RTCVideoCapturer(delegate: source)
        case .camera:
            let permitted = await AVCaptureDevice.requestAccess(for: .video)
            guard token == generation else { return }
            guard permitted, let device = RTCCameraVideoCapturer.captureDevices().first(where: { $0.position == .back }),
                  let format = RTCCameraVideoCapturer.supportedFormats(for: device).first(where: {
                      let size = CMVideoFormatDescriptionGetDimensions($0.formatDescription)
                      return size.width >= 640 && size.width <= 1280
                          && $0.videoSupportedFrameRateRanges.contains { $0.minFrameRate <= 5 && $0.maxFrameRate >= 5 }
                  }) else {
                stop()
                cameraFailed = true
                return
            }
            let camera = RTCCameraVideoCapturer(delegate: source)
            self.camera = camera
            do {
                try await camera.startCapture(with: device, format: format, fps: 5)
            } catch {
                guard token == generation else { return }
                stop()
                cameraFailed = true
                return
            }
            guard token == generation else { camera.stopCapture(completionHandler: nil); return }
        }
        sender.track = factory.videoTrack(with: source, trackId: "poki-video")
    }

    func stop() {
        generation = UUID()
        sender?.track = nil
        camera?.stopCapture()
        camera = nil
        source = nil
        capturer = nil
        sharing = nil
        lastFrame = nil
        rendering = false
    }

    func close() {
        stop()
        available = false
        sender = nil
        factory = nil
    }

    func offer(_ result: VoicePhoneResult, generation token: UUID) {
        let now = DispatchTime.now().uptimeNanoseconds
        guard sharing == .screen, token == generation, !rendering,
              !result.failed, !result.screenshotIsStale, let data = result.screen,
              lastFrame.map({ now - $0 >= 500_000_000 }) ?? true else { return }
        rendering = true
        lastFrame = now
        Task {
            let frame = await Task.detached(priority: .utility) { Self.frame(data, at: now) }.value
            guard token == generation else { return }
            rendering = false
            guard let frame, let capturer else { return }
            source?.capturer(capturer, didCapture: frame)
        }
    }

    nonisolated private static func frame(_ data: Data, at time: UInt64) -> RTCVideoFrame? {
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                        kCGImageSourceCreateThumbnailWithTransform: true,
                                        kCGImageSourceThumbnailMaxPixelSize: 960]
        guard let imageSource = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(imageSource, 0, options as CFDictionary) else { return nil }
        let width = image.width & ~1
        let height = image.height & ~1
        var buffer: CVPixelBuffer?
        guard CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, nil, &buffer) == kCVReturnSuccess,
              let buffer, CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let context = CGContext(data: CVPixelBufferGetBaseAddress(buffer), width: width, height: height,
                                      bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue) else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return RTCVideoFrame(buffer: RTCCVPixelBuffer(pixelBuffer: buffer), rotation: ._0, timeStampNs: Int64(time))
    }
}
