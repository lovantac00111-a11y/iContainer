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
    private var controller: AVPictureInPictureController?
    private var contentController: AVPictureInPictureVideoCallViewController?
    private var imageView: UIImageView?
    private var statusLabel: UILabel?
    private var possibleObservation: NSKeyValueObservation?
    private var timer: Timer?
    private var timeoutTask: Task<Void, Never>?
    private var hasRequestedStart = false

    func start(window: UIWindow?) {
        guard controller == nil else { return }
        lastError = nil
        guard AVPictureInPictureController.isPictureInPictureSupported(),
              let window, let sourceView = window.rootViewController?.view,
              !window.isHidden, window.windowScene?.activationState == .foregroundActive else {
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
        let source = AVPictureInPictureController.ContentSource(activeVideoCallSourceView: sourceView, contentViewController: content)
        let pip = AVPictureInPictureController(contentSource: source)
        pip.delegate = self
        pip.canStartPictureInPictureAutomaticallyFromInline = false
        controller = pip
        isPreparing = true
        possibleObservation = pip.observe(\.isPictureInPicturePossible, options: [.initial, .new]) { [weak self] _, _ in
            Task { @MainActor in self?.startWhenPossible() }
        }
        timeoutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            guard !Task.isCancelled, let self, self.isPreparing else { return }
            self.lastError = "iOS chưa cho phép mở PiP iContainer. Hãy thử lại khi đang ở màn hình chính của ứng dụng."
            self.clear()
        }
    }

    private func startWhenPossible() {
        guard isPreparing, !hasRequestedStart, let controller, controller.isPictureInPicturePossible else { return }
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
              !window.bounds.isEmpty else { return }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        imageView?.image = UIGraphicsImageRenderer(bounds: window.bounds, format: format).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: false)
        }
    }

    private func clear() {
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
        sourceWindow = nil
        hasRequestedStart = false
        isPreparing = false
        isActive = false
        // Audio session is shared with host PiP/media: do not deactivate it here.
    }

    func pictureInPictureControllerDidStartPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        timeoutTask?.cancel()
        isPreparing = false
        isActive = true
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refreshPreview() }
        }
    }

    func pictureInPictureControllerDidStopPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        clear()
    }

    func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, failedToStartPictureInPictureWithError error: Error) {
        lastError = error.localizedDescription
        clear()
    }

    func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController,
                                   restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void) {
        completionHandler(sourceWindow != nil)
    }
}
