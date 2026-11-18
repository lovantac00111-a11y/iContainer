import SwiftUI
import AVKit
import AVFoundation
import CoreVideo
import CoreMedia

private final class LCHostPiPVideoView: UIView {
    override class var layerClass: AnyClass { AVSampleBufferDisplayLayer.self }
    var videoLayer: AVSampleBufferDisplayLayer { layer as! AVSampleBufferDisplayLayer }
}

/// Experimental host PiP, including a scoped foreground hold for virtual guests.
@MainActor
final class LCHostPiPManager: NSObject, ObservableObject, AVPictureInPictureControllerDelegate, AVPictureInPictureSampleBufferPlaybackDelegate {
    static let shared = LCHostPiPManager()
    @Published private(set) var isActive = false
    @Published private(set) var isPreparing = false
    @Published private(set) var lastError: String?
    @Published private(set) var statusText = "Chưa mở PiP hệ thống"

    private weak var sourceWindow: UIWindow?
    private var sourcePreview: LCHostPiPVideoView?
    private var controller: AVPictureInPictureController?
    private var possibleObservation: NSKeyValueObservation?
    private var timer: Timer?
    private var timeoutTask: Task<Void, Never>?
    private var hasRequestedStart = false
    private var paused = false
    private var lastSnapshot: UIImage?
    private var frameSize = CGSize(width: 360, height: 640)

    private func visibleHostWindow(preferred: UIWindow?) -> UIWindow? {
        func usable(_ window: UIWindow) -> Bool {
            !window.isHidden && window.alpha > 0.01 && !window.bounds.isEmpty
                && window.rootViewController != nil
                && window.windowScene?.activationState == .foregroundActive
        }
        if let preferred, usable(preferred) { return preferred }
        let windows = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .filter { $0.activationState == .foregroundActive }.flatMap { $0.windows }
            .filter { usable($0) && $0.windowLevel == .normal }
        return windows.first(where: { $0.isKeyWindow }) ?? windows.first
    }

    func start(window: UIWindow?) {
        guard controller == nil else { return }
        lastError = nil
        guard AVPictureInPictureController.isPictureInPictureSupported(),
              let window = visibleHostWindow(preferred: window) else {
            lastError = "PiP chưa khả dụng. Hãy mở cửa sổ chính iContainer và thử lại."
            return
        }
        if #available(iOS 16.0, *), PiPManager.shared?.isPiP == true {
            lastError = "Hãy dừng PiP của app đang mở trước khi bật PiP iContainer."
            return
        }
        do {
            let audio = AVAudioSession.sharedInstance()
            try audio.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try audio.setActive(true)
        } catch {
            lastError = error.localizedDescription
            return
        }
        sourceWindow = window
        let factor = min(1, 480 / max(window.bounds.width, window.bounds.height))
        frameSize = CGSize(width: max(2, floor(window.bounds.width * factor / 2) * 2),
                           height: max(2, floor(window.bounds.height * factor / 2) * 2))
        let preview = LCHostPiPVideoView(frame: CGRect(
            x: window.bounds.maxX - window.safeAreaInsets.right - 124,
            y: window.bounds.minY + window.safeAreaInsets.top + 12,
            width: 112, height: min(190, window.bounds.height / 3)))
        preview.backgroundColor = .black
        preview.layer.cornerRadius = 10
        preview.clipsToBounds = true
        preview.isUserInteractionEnabled = false
        preview.autoresizingMask = [.flexibleLeftMargin, .flexibleBottomMargin]
        preview.videoLayer.videoGravity = .resizeAspect
        window.addSubview(preview)
        sourcePreview = preview
        paused = false
        hasRequestedStart = false
        let source = AVPictureInPictureController.ContentSource(sampleBufferDisplayLayer: preview.videoLayer, playbackDelegate: self)
        let pip = AVPictureInPictureController(contentSource: source)
        pip.delegate = self
        pip.requiresLinearPlayback = true
        pip.canStartPictureInPictureAutomaticallyFromInline = true
        controller = pip
        isPreparing = true
        statusText = "Đang hiển thị xem trước trong app, chưa mở PiP hệ thống. Có thể thử về màn hình Home."
        renderFrame()
        guard controller != nil else { return }
        // Feed video before requesting PiP; a ready flag alone is not a frame.
        timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.renderFrame() }
        }
        if let timer { RunLoop.main.add(timer, forMode: .common) }
        possibleObservation = pip.observe(\.isPictureInPicturePossible, options: [.initial, .new]) { [weak self] _, _ in
            Task { @MainActor in self?.startWhenPossible() }
        }
        timeoutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 10_000_000_000)
            guard !Task.isCancelled, let self, self.controller === pip, self.isPreparing else { return }
            self.lastError = "PiP hệ thống chưa bắt đầu sau 10 giây; khung nhỏ vừa thấy chỉ là xem trước trong iContainer. possible=\(pip.isPictureInPicturePossible), requested=\(self.hasRequestedStart), layer=\(preview.videoLayer.status.rawValue)."
            self.clear()
        }
    }

    private func startWhenPossible() {
        guard isPreparing, !hasRequestedStart, let controller, controller.isPictureInPicturePossible,
              sourcePreview?.window != nil, sourceWindow?.windowScene?.activationState == .foregroundActive else { return }
        hasRequestedStart = true
        possibleObservation = nil
        controller.startPictureInPicture()
    }

    func stop() {
        if controller?.isPictureInPictureActive == true { controller?.stopPictureInPicture() }
        else { clear() }
    }

    private func renderFrame() {
        guard !paused, let preview = sourcePreview else { return }
        if preview.videoLayer.status == .failed {
            lastError = preview.videoLayer.error?.localizedDescription ?? "Không thể hiển thị khung hình PiP."
            stop()
            return
        }
        guard preview.videoLayer.isReadyForMoreMediaData else { return }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let rect = CGRect(origin: .zero, size: frameSize)
        if let window = sourceWindow, window.windowScene?.activationState == .foregroundActive,
           let root = window.rootViewController?.view, !root.bounds.isEmpty {
            // The preview is attached to UIWindow, outside the captured root view.
            lastSnapshot = UIGraphicsImageRenderer(size: frameSize, format: format).image { context in
                context.cgContext.scaleBy(x: frameSize.width / root.bounds.width, y: frameSize.height / root.bounds.height)
                root.drawHierarchy(in: root.bounds, afterScreenUpdates: false)
            }
        }
        let image = UIGraphicsImageRenderer(size: frameSize, format: format).image { _ in
            UIColor.black.setFill()
            UIRectFill(rect)
            lastSnapshot?.draw(in: rect)
            let bar = CGRect(x: 0, y: frameSize.height - 28, width: frameSize.width, height: 28)
            UIColor.black.withAlphaComponent(0.8).setFill()
            UIRectFill(bar)
            let text = "iContainer • " + Date().formatted(date: .omitted, time: .standard)
            (text as NSString).draw(at: CGPoint(x: 8, y: bar.minY + 5), withAttributes: [
                .font: UIFont.monospacedDigitSystemFont(ofSize: 13, weight: .medium), .foregroundColor: UIColor.white])
        }
        var pixelBuffer: CVPixelBuffer?
        let attributes: [String: Any] = [kCVPixelBufferCGImageCompatibilityKey as String: true,
                                         kCVPixelBufferCGBitmapContextCompatibilityKey as String: true,
                                         kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()]
        guard CVPixelBufferCreate(kCFAllocatorDefault, Int(frameSize.width), Int(frameSize.height),
                                  kCVPixelFormatType_32BGRA, attributes as CFDictionary, &pixelBuffer) == kCVReturnSuccess,
              let buffer = pixelBuffer, let cgImage = image.cgImage else {
            failFrame("Không thể tạo bộ đệm video PiP.")
            return
        }
        CVPixelBufferLockBaseAddress(buffer, [])
        guard let context = CGContext(data: CVPixelBufferGetBaseAddress(buffer), width: Int(frameSize.width),
                                      height: Int(frameSize.height), bitsPerComponent: 8,
                                      bytesPerRow: CVPixelBufferGetBytesPerRow(buffer), space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue) else {
            CVPixelBufferUnlockBaseAddress(buffer, [])
            failFrame("Không thể vẽ khung hình PiP.")
            return
        }
        context.draw(cgImage, in: rect)
        CVPixelBufferUnlockBaseAddress(buffer, [])
        var description: CMVideoFormatDescription?
        var sample: CMSampleBuffer?
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 2),
                                        presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()), decodeTimeStamp: .invalid)
        guard CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: buffer,
                                                          formatDescriptionOut: &description) == noErr,
              let description,
              CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: buffer,
                  formatDescription: description, sampleTiming: &timing, sampleBufferOut: &sample) == noErr,
              let sample else {
            failFrame("Không thể tạo sample video PiP.")
            return
        }
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true) {
            let dictionary = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(dictionary, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        preview.videoLayer.enqueue(sample)
        startWhenPossible()
    }

    private func failFrame(_ message: String) {
        lastError = message
        stop()
    }

    private func clear() {
        if #available(iOS 16.0, *) {
            AppSceneViewController.setHostPiPBackgroundEnabled(false)
        }
        timeoutTask?.cancel()
        timeoutTask = nil
        timer?.invalidate()
        timer = nil
        possibleObservation = nil
        controller?.delegate = nil
        controller = nil
        sourcePreview?.videoLayer.flushAndRemoveImage()
        sourcePreview?.removeFromSuperview()
        sourcePreview = nil
        lastSnapshot = nil
        sourceWindow = nil
        hasRequestedStart = false
        isPreparing = false
        isActive = false
        statusText = "Chưa mở PiP hệ thống"
        // The audio session is shared with host media; do not deactivate it here.
    }

    func pictureInPictureControllerWillStartPictureInPicture(_ pip: AVPictureInPictureController) {
        guard controller === pip else { return }
        if #available(iOS 16.0, *) {
            AppSceneViewController.setHostPiPBackgroundEnabled(true)
        }
    }

    func pictureInPictureControllerDidStartPictureInPicture(_ pip: AVPictureInPictureController) {
        guard controller === pip else { return }
        timeoutTask?.cancel()
        isPreparing = false
        isActive = true
        statusText = "PiP hệ thống đã mở; đang thử giữ scene của các game đa nhiệm. Cần kiểm tra game/Auto Click khi quay lại."
    }
    func pictureInPictureControllerDidStopPictureInPicture(_ pip: AVPictureInPictureController) {
        guard controller === pip else { return }
        clear()
    }
    func pictureInPictureController(_ pip: AVPictureInPictureController, failedToStartPictureInPictureWithError error: Error) {
        guard controller === pip else { return }
        let failure = error as NSError
        lastError = "\(failure.localizedDescription) [\(failure.domain): \(failure.code)]"
        clear()
    }
    func pictureInPictureController(_ pip: AVPictureInPictureController,
                                   restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void) {
        completionHandler(sourceWindow != nil)
    }

    func pictureInPictureController(_ pip: AVPictureInPictureController, setPlaying playing: Bool) {
        paused = !playing
        pip.invalidatePlaybackState()
    }
    func pictureInPictureControllerTimeRangeForPlayback(_ pip: AVPictureInPictureController) -> CMTimeRange {
        CMTimeRange(start: .zero, duration: .positiveInfinity)
    }
    func pictureInPictureControllerIsPlaybackPaused(_ pip: AVPictureInPictureController) -> Bool { paused }
    func pictureInPictureController(_ pip: AVPictureInPictureController, didTransitionToRenderSize newRenderSize: CMVideoDimensions) {}
    func pictureInPictureController(_ pip: AVPictureInPictureController, skipByInterval skipInterval: CMTime,
                                   completion completionHandler: @escaping () -> Void) { completionHandler() }
}
