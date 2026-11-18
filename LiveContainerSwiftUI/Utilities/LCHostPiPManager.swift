import SwiftUI
import AVKit
import AVFoundation

/// Experimental PiP for the host UI. Does not change guest scene lifecycle settings.
@MainActor
final class LCHostPiPManager: NSObject, ObservableObject, AVPictureInPictureControllerDelegate {
    static let shared = LCHostPiPManager()
    @Published private(set) var isActive = false
    @Published private(set) var isPreparing = false
    @Published private(set) var lastError: String?

    private weak var sourceWindow: UIWindow?
    private var sourcePreview: UIImageView?
    private var controller: AVPictureInPictureController?
    private var contentController: AVPictureInPictureVideoCallViewController?
    private var imageView: UIImageView?
    private var statusLabel: UILabel?
    private var possibleObservation: NSKeyValueObservation?
    private var timer: Timer?
    private var timeoutTask: Task<Void, Never>?
    private var startTask: Task<Void, Never>?
    private var hasRequestedStart = false

    private func visibleHostWindow(preferred: UIWindow?) -> UIWindow? {
        func usable(_ window: UIWindow) -> Bool {
            !window.isHidden && window.alpha > 0.01 && !window.bounds.isEmpty
                && window.rootViewController != nil
                && window.windowScene?.activationState == .foregroundActive
        }
        if let preferred, usable(preferred) { return preferred }
        let windows = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .filter { $0.activationState == .foregroundActive }
            .flatMap { $0.windows }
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
        // Use an attached, visible preview as AVKit's source rather than the
        // entire root view, which also hosts foreign multitask scene surfaces.
        let previewWidth = min(112, window.bounds.width / 3)
        let previewHeight = min(190, window.bounds.height / 3)
        let preview = UIImageView(frame: CGRect(
            x: window.bounds.maxX - window.safeAreaInsets.right - previewWidth - 12,
            y: window.bounds.minY + window.safeAreaInsets.top + 12,
            width: previewWidth, height: previewHeight))
        preview.contentMode = .scaleAspectFit
        preview.backgroundColor = .black
        preview.layer.cornerRadius = 10
        preview.clipsToBounds = true
        preview.isUserInteractionEnabled = false
        preview.autoresizingMask = [.flexibleLeftMargin, .flexibleBottomMargin]
        window.addSubview(preview)
        window.bringSubviewToFront(preview)
        sourcePreview = preview
        let content = AVPictureInPictureVideoCallViewController()
        content.preferredContentSize = window.bounds.size
        let image = UIImageView()
        image.contentMode = .scaleAspectFit
        image.backgroundColor = .black
        image.translatesAutoresizingMaskIntoConstraints = false
        content.view.addSubview(image)
        let label = UILabel()
        label.textColor = .white
        label.backgroundColor = UIColor.black.withAlphaComponent(0.7)
        label.font = .monospacedDigitSystemFont(ofSize: 15, weight: .medium)
        label.textAlignment = .center
        label.translatesAutoresizingMaskIntoConstraints = false
        content.view.addSubview(label)
        NSLayoutConstraint.activate([
            image.leadingAnchor.constraint(equalTo: content.view.leadingAnchor),
            image.trailingAnchor.constraint(equalTo: content.view.trailingAnchor),
            image.topAnchor.constraint(equalTo: content.view.topAnchor),
            image.bottomAnchor.constraint(equalTo: content.view.bottomAnchor),
            label.leadingAnchor.constraint(equalTo: content.view.leadingAnchor),
            label.trailingAnchor.constraint(equalTo: content.view.trailingAnchor),
            label.bottomAnchor.constraint(equalTo: content.view.bottomAnchor),
            label.heightAnchor.constraint(equalToConstant: 28)
        ])
        contentController = content
        imageView = image
        statusLabel = label
        refreshPreview()
        window.layoutIfNeeded()
        let source = AVPictureInPictureController.ContentSource(activeVideoCallSourceView: preview, contentViewController: content)
        let pip = AVPictureInPictureController(contentSource: source)
        pip.delegate = self
        pip.canStartPictureInPictureAutomaticallyFromInline = false
        controller = pip
        isPreparing = true
        possibleObservation = pip.observe(\.isPictureInPicturePossible, options: [.initial, .new]) { [weak self] _, _ in
            Task { @MainActor in self?.startWhenPossible() }
        }
        // Some hosted scene configurations do not update the readiness flag.
        // Match the guest PiP path: request a start after layout and let AVKit
        // report the actual failure instead of timing out without attempting it.
        startTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard !Task.isCancelled, let self, self.controller === pip else { return }
            self.startWhenPossible(attemptAfterLayout: true)
        }
        timeoutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 10_000_000_000)
            guard !Task.isCancelled, let self, self.isPreparing else { return }
            self.lastError = "Đã gửi yêu cầu mở PiP nhưng chưa nhận phản hồi sau 10 giây. isPictureInPicturePossible=\(self.controller?.isPictureInPicturePossible == true)."
            self.clear()
        }
    }

    private func startWhenPossible(attemptAfterLayout: Bool = false) {
        guard isPreparing, !hasRequestedStart, let controller,
              controller.isPictureInPicturePossible || attemptAfterLayout,
              sourcePreview?.window != nil,
              sourceWindow?.windowScene?.activationState == .foregroundActive else { return }
        hasRequestedStart = true
        possibleObservation = nil
        controller.startPictureInPicture()
    }

    func stop() {
        if controller?.isPictureInPictureActive == true {
            controller?.stopPictureInPicture()
        } else {
            clear()
        }
    }

    private func refreshPreview() {
        statusLabel?.text = "iContainer • " + Date().formatted(date: .omitted, time: .standard)
        // Reuse the last foreground image once backgrounded. Offscreen UIKit
        // rendering cannot reliably capture remote guest surfaces.
        guard let window = sourceWindow, window.windowScene?.activationState == .foregroundActive,
              let rootView = window.rootViewController?.view, !rootView.bounds.isEmpty else { return }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        // Capture only the root hierarchy so the source thumbnail is not
        // captured recursively. Virtual guest windows remain in that hierarchy.
        let image = UIGraphicsImageRenderer(bounds: rootView.bounds, format: format).image { _ in
            rootView.drawHierarchy(in: rootView.bounds, afterScreenUpdates: false)
        }
        imageView?.image = image
        sourcePreview?.image = image
    }

    private func clear() {
        startTask?.cancel()
        startTask = nil
        timeoutTask?.cancel()
        timeoutTask = nil
        timer?.invalidate()
        timer = nil
        possibleObservation = nil
        controller?.delegate = nil
        controller = nil
        contentController = nil
        imageView = nil
        statusLabel = nil
        sourcePreview?.removeFromSuperview()
        sourcePreview = nil
        sourceWindow = nil
        hasRequestedStart = false
        isPreparing = false
        isActive = false
        // Audio session is shared with host PiP/media: do not deactivate it here.
    }

    func pictureInPictureControllerDidStartPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        guard controller === pictureInPictureController else { return }
        startTask?.cancel()
        timeoutTask?.cancel()
        isPreparing = false
        isActive = true
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refreshPreview() }
        }
    }

    func pictureInPictureControllerDidStopPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        guard controller === pictureInPictureController else { return }
        clear()
    }

    func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, failedToStartPictureInPictureWithError error: Error) {
        guard controller === pictureInPictureController else { return }
        let failure = error as NSError
        lastError = "\(failure.localizedDescription) [\(failure.domain): \(failure.code)]"
        clear()
    }

    func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController,
                                   restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void) {
        completionHandler(sourceWindow != nil)
    }
}
