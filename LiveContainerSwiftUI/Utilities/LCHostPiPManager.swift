import SwiftUI
import AVKit
import AVFoundation
import QuartzCore

private final class LCHostPiPContentView: UIView {
    var onLayout: (() -> Void)?
    override func layoutSubviews() {
        super.layoutSubviews()
        onLayout?()
    }
}

/// Moves the actual host view into video-call PiP, as guest multitask PiP does.
@MainActor
final class LCHostPiPManager: NSObject, ObservableObject, AVPictureInPictureControllerDelegate {
    @objc static let shared = LCHostPiPManager()
    @Published private(set) var isActive = false
    @Published private(set) var isPreparing = false
    @Published private(set) var isReadyForAutomaticStart = false
    @Published var automaticEnabled = UserDefaults.standard.bool(forKey: "LCHostPiPAutomatic") {
        didSet {
            guard automaticEnabled != oldValue else { return }
            UserDefaults.standard.set(automaticEnabled, forKey: "LCHostPiPAutomatic")
            controller?.canStartPictureInPictureAutomaticallyFromInline = automaticEnabled
            if automaticEnabled {
                suppressAutomaticUntilForeground = false
                armAutomaticPiP()
            } else {
                rearmTask?.cancel()
                isReadyForAutomaticStart = false
                if !isActive && !isPreparing { clear() }
            }
        }
    }
    @Published private(set) var lastError: String?
    @Published private(set) var statusText = "Chưa mở PiP hệ thống"

    private var sourceWindow: UIWindow?
    private var sourceAnchor: UIView?
    private var controller: AVPictureInPictureController?
    private var contentController: AVPictureInPictureVideoCallViewController?
    private var canvas: UIView?
    private var hostedView: UIView?
    private weak var originalSuperview: UIView?
    private var originalIndex = 0
    private var originalBounds = CGRect.zero
    private var originalCenter = CGPoint.zero
    private var originalTransform = CGAffineTransform.identity
    private var originalAutoresizing: UIView.AutoresizingMask = []
    private var originalTranslatesConstraints = true
    private var originalConstraints: [NSLayoutConstraint] = []
    private var possibleObservation: NSKeyValueObservation?
    private var startTask: Task<Void, Never>?
    private var timeoutTask: Task<Void, Never>?
    private var stopTimeoutTask: Task<Void, Never>?
    private var hasRequestedStart = false
    private var movedHostView = false
    private weak var automaticWindow: UIWindow?
    private var suppressAutomaticUntilForeground = false
    private var rearmTask: Task<Void, Never>?
    private var isRestoringInterface = false
    private var isStopping = false
    private var pipTransitionSnapshot: UIView?
    private var pendingHostSnapshot: UIView?
    private var restorationCover: UIView?
    private var restoreDisplayLink: CADisplayLink?
    private var restorationFrames = 0
    private weak var restoringHostController: UIViewController?
    private var originalAdditionalSafeAreaInsets = UIEdgeInsets.zero
    private var needsHostLayoutRestoration = false
    private var needsHostControllerReattachment = false

    private var guestPiPBusy: Bool {
        if #available(iOS 16.0, *) { return PiPManager.shared?.isPiPBusy == true }
        return false
    }

    // An idle automatic host controller yields to guest PiP. An active or
    // requested host start keeps ownership until its stop callback completes.
    @objc func prepareForGuestPiP() -> Bool {
        guard !isActive, !isPreparing, !hasRequestedStart, !isStopping,
              controller?.isPictureInPictureActive != true else { return false }
        controller?.canStartPictureInPictureAutomaticallyFromInline = false
        controller?.stopPictureInPicture()
        clear()
        return true
    }

    @objc func guestPiPDidStop() {
        scheduleAutomaticPreparation()
    }

    func hostBecameActive(window: UIWindow?) {
        automaticWindow = visibleHostWindow(preferred: window)
        refreshRestoredHostLayout(window: automaticWindow, complete: controller == nil)
        suppressAutomaticUntilForeground = false
        if controller?.isPictureInPictureActive == true {
            // Opening iContainer restores its full interface; didStop rearms PiP.
            if !isRestoringInterface {
                isRestoringInterface = true
                restoreHostView()
            }
            if !isStopping, let pip = controller {
                isStopping = true
                installStopTimeout(pip)
                pip.stopPictureInPicture()
            }
        } else {
            armAutomaticPiP()
        }
    }

    func hostDisconnected(window: UIWindow?) {
        guard let window, window === automaticWindow || window === sourceWindow else { return }
        automaticWindow = nil
        stop()
        finishRestorationVisuals()
    }

    private func armAutomaticPiP() {
        guard automaticEnabled, !suppressAutomaticUntilForeground, !guestPiPBusy, controller == nil,
              let window = automaticWindow, !window.isHidden, !window.bounds.isEmpty,
              window.windowScene?.activationState == .foregroundActive else { return }
        prepare(window: window, automatic: true)
    }

    private func scheduleAutomaticPreparation() {
        guard automaticEnabled, !suppressAutomaticUntilForeground else { return }
        rearmTask?.cancel()
        rearmTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard !Task.isCancelled else { return }
            self?.armAutomaticPiP()
        }
    }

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
        guard !guestPiPBusy else {
            lastError = "Hãy dừng PiP đa nhiệm trước khi bật PiP iContainer."
            return
        }
        suppressAutomaticUntilForeground = false
        if let controller {
            if !isActive && !isPreparing { beginManualStart(controller) }
            return
        }
        prepare(window: window, automatic: false)
    }

    private func prepare(window: UIWindow?, automatic: Bool) {
        guard controller == nil else { return }
        lastError = nil
        guard AVPictureInPictureController.isPictureInPictureSupported(),
              let window = visibleHostWindow(preferred: window),
              let root = window.rootViewController?.view, let parent = root.superview,
              !root.bounds.isEmpty else {
            lastError = "PiP chưa khả dụng. Hãy mở cửa sổ chính iContainer và thử lại."
            return
        }
        if guestPiPBusy {
            if !automatic { lastError = "Hãy dừng PiP của app đang mở trước khi bật PiP iContainer." }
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
        automaticWindow = window
        hostedView = root
        rememberHostGeometry(root, parent: parent)

        // Keep AVKit's source in the host window while the real view is moved.
        let anchor = UIView(frame: window.bounds)
        anchor.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        anchor.isUserInteractionEnabled = false
        window.addSubview(anchor)
        sourceAnchor = anchor
        let content = AVPictureInPictureVideoCallViewController()
        content.preferredContentSize = originalBounds.size
        let container = LCHostPiPContentView()
        container.backgroundColor = .black
        container.onLayout = { [weak self] in self?.layoutHostedView() }
        content.view = container
        let canvas = UIView(frame: CGRect(origin: .zero, size: originalBounds.size))
        canvas.backgroundColor = .black
        container.addSubview(canvas)
        self.canvas = canvas
        contentController = content
        let source = AVPictureInPictureController.ContentSource(activeVideoCallSourceView: anchor, contentViewController: content)
        let pip = AVPictureInPictureController(contentSource: source)
        pip.delegate = self
        pip.canStartPictureInPictureAutomaticallyFromInline = automaticEnabled
        controller = pip
        possibleObservation = pip.observe(\.isPictureInPicturePossible, options: [.initial, .new]) { [weak self] observed, _ in
            Task { @MainActor in
                guard let self, self.controller === observed else { return }
                if self.isPreparing {
                    self.requestStart(requirePossible: true)
                } else if !self.isActive && !self.movedHostView {
                    self.isReadyForAutomaticStart = self.automaticEnabled && observed.isPictureInPicturePossible
                    self.statusText = self.isReadyForAutomaticStart
                        ? "Sẵn sàng tự mở PiP khi về Home hoặc chuyển ứng dụng."
                        : "Đang chờ iOS cho phép tự mở PiP."
                }
            }
        }
        if automatic {
            isReadyForAutomaticStart = pip.isPictureInPicturePossible
            statusText = isReadyForAutomaticStart
                ? "Sẵn sàng tự mở PiP khi về Home hoặc chuyển ứng dụng."
                : "Đang chờ iOS cho phép tự mở PiP."
        } else {
            beginManualStart(pip)
        }
    }

    private func rememberHostGeometry(_ root: UIView, parent: UIView) {
        originalSuperview = parent
        originalIndex = parent.subviews.firstIndex(of: root) ?? 0
        originalBounds = root.bounds
        originalCenter = root.center
        originalTransform = root.transform
        originalAutoresizing = root.autoresizingMask
        originalTranslatesConstraints = root.translatesAutoresizingMaskIntoConstraints
        originalConstraints = parent.constraints.filter { ($0.firstItem as? UIView) === root || ($0.secondItem as? UIView) === root }
        if let hostController = sourceWindow?.rootViewController, hostController.viewIfLoaded === root {
            restoringHostController = hostController
            originalAdditionalSafeAreaInsets = hostController.additionalSafeAreaInsets
        }
    }

    private func beginManualStart(_ pip: AVPictureInPictureController) {
        isPreparing = true
        isReadyForAutomaticStart = false
        statusText = "Đang mở PiP iContainer."
        requestStart(requirePossible: true)
        startTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard !Task.isCancelled, let self, self.controller === pip else { return }
            self.requestStart(requirePossible: false)
        }
        installStartTimeout(pip)
    }

    private func installStartTimeout(_ pip: AVPictureInPictureController) {
        timeoutTask?.cancel()
        timeoutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 10_000_000_000)
            guard !Task.isCancelled, let self, self.controller === pip, self.isPreparing else { return }
            self.lastError = "PiP chưa bắt đầu sau 10 giây. possible=\(pip.isPictureInPicturePossible), requested=\(self.hasRequestedStart)."
            self.clear()
            self.scheduleAutomaticPreparation()
        }
    }

    private func requestStart(requirePossible: Bool) {
        guard isPreparing, !hasRequestedStart, let controller,
              !requirePossible || controller.isPictureInPicturePossible,
              sourceAnchor?.window != nil, sourceWindow?.windowScene?.activationState == .foregroundActive else { return }
        hasRequestedStart = true
        possibleObservation = nil
        controller.startPictureInPicture()
    }

    private func moveHostView() {
        guard !movedHostView, let root = hostedView, let canvas, let parent = root.superview else { return }
        // An automatic controller may have waited through resizing/rotation.
        rememberHostGeometry(root, parent: parent)
        needsHostLayoutRestoration = true
        needsHostControllerReattachment = true
        contentController?.preferredContentSize = originalBounds.size
        NSLayoutConstraint.deactivate(originalConstraints)
        root.removeFromSuperview()
        root.translatesAutoresizingMaskIntoConstraints = true
        root.autoresizingMask = []
        canvas.addSubview(root)
        // Scale a wrapper, never the game/host view or its internal scene surfaces.
        root.bounds = originalBounds
        root.center = CGPoint(x: originalBounds.width / 2, y: originalBounds.height / 2)
        root.transform = originalTransform
        movedHostView = true
        sourceAnchor?.backgroundColor = .systemBackground
        sourceAnchor?.isUserInteractionEnabled = true
        if let anchor = sourceAnchor {
            let restore = UIButton(type: .system)
            restore.setTitle("Trở lại iContainer", for: .normal)
            restore.addTarget(self, action: #selector(restoreTapped), for: .touchUpInside)
            restore.frame = anchor.bounds
            restore.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            anchor.addSubview(restore)
        }
        layoutHostedView()
    }

    private func layoutHostedView() {
        guard let canvas, let target = contentController?.view, !target.bounds.isEmpty,
              originalBounds.width > 0, originalBounds.height > 0 else { return }
        let scale = min(target.bounds.width / originalBounds.width, target.bounds.height / originalBounds.height)
        canvas.bounds = CGRect(origin: .zero, size: originalBounds.size)
        canvas.transform = CGAffineTransform(scaleX: scale, y: scale)
        canvas.center = CGPoint(x: target.bounds.midX, y: target.bounds.midY)
    }

    private func restoreHostView() {
        guard let root = hostedView else { return }
        guard movedHostView else {
            // AVKit may ask to restore its UI after willStop has already moved it.
            showRestorationCover(for: root)
            return
        }
        // AVKit still renders the outgoing PiP during the restore animation.
        // Leave a compositor snapshot there instead of exposing the black canvas.
        if let canvas, let snapshot = canvas.snapshotView(afterScreenUpdates: false) {
            snapshot.frame = canvas.bounds
            canvas.addSubview(snapshot)
            pipTransitionSnapshot = snapshot
        }
        pendingHostSnapshot = root.snapshotView(afterScreenUpdates: false)
        UIView.performWithoutAnimation {
            root.removeFromSuperview()
            root.transform = originalTransform
            root.bounds = originalBounds
            root.center = originalCenter
            root.autoresizingMask = originalAutoresizing
            root.translatesAutoresizingMaskIntoConstraints = originalTranslatesConstraints
            if let parent = originalSuperview ?? sourceWindow {
                parent.insertSubview(root, at: min(originalIndex, parent.subviews.count))
                NSLayoutConstraint.activate(originalConstraints)
                parent.setNeedsLayout()
                parent.layoutIfNeeded()
                root.layoutIfNeeded()
            }
        }
        movedHostView = false
        refreshRestoredHostLayout(window: sourceWindow)
        // Keep the source attached until AVKit's stop animation completes.
        sourceAnchor?.backgroundColor = .clear
        sourceAnchor?.isUserInteractionEnabled = false
        sourceAnchor?.subviews.forEach { $0.removeFromSuperview() }
        showRestorationCover(for: root)
    }

    private func refreshRestoredHostLayout(window: UIWindow?, complete: Bool = false) {
        guard needsHostLayoutRestoration, !movedHostView, let window,
              window.windowScene?.activationState == .foregroundActive,
              let host = restoringHostController, window.rootViewController === host,
              let root = host.viewIfLoaded, root.window === window else { return }
        UIView.performWithoutAnimation {
            if needsHostControllerReattachment {
                // Moving a root hosting view to AVKit leaves its controller tied
                // to the original window with cached PiP safe-area information.
                // Reinstall the SAME controller through UIWindow so UIKit restores
                // its window relationship and propagates insets to SwiftUI/nav bars.
                // Keep guest scenes held throughout this temporary view detach.
                needsHostControllerReattachment = false
                window.rootViewController = nil
                window.rootViewController = host
            }
            host.setNeedsStatusBarAppearanceUpdate()
            host.additionalSafeAreaInsets = originalAdditionalSafeAreaInsets
            root.setNeedsUpdateConstraints()
            root.setNeedsLayout()
            window.setNeedsLayout()
            window.layoutIfNeeded()
            root.layoutIfNeeded()
        }
        if complete {
            needsHostLayoutRestoration = false
            if #available(iOS 16.0, *) { MultitaskDockManager.restoreAfterPiP(in: window) }
        }
    }

    private func showRestorationCover(for root: UIView) {
        guard restorationCover == nil, let cover = pendingHostSnapshot, let window = sourceWindow,
              root.window === window,
              isRestoringInterface || window.windowScene?.activationState == .foregroundActive else { return }
        cover.frame = root.convert(root.bounds, to: window)
        cover.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        cover.isUserInteractionEnabled = false
        window.addSubview(cover)
        restorationCover = cover
        pendingHostSnapshot = nil
        restorationFrames = 0
        let link = CADisplayLink(target: self, selector: #selector(restorationFrameDidDisplay))
        restoreDisplayLink = link
        link.add(to: .main, forMode: .common)
    }

    @objc private func restorationFrameDidDisplay() {
        guard let window = restorationCover?.window else {
            finishRestorationVisuals()
            return
        }
        guard window.windowScene?.activationState == .foregroundActive else { return }
        // Give remote game surfaces time to commit in their restored window.
        restorationFrames += 1
        if restorationFrames >= 3 { finishRestorationVisuals() }
    }

    private func finishRestorationVisuals() {
        restoreDisplayLink?.invalidate()
        restoreDisplayLink = nil
        refreshRestoredHostLayout(window: restorationCover?.window ?? sourceWindow ?? automaticWindow, complete: true)
        restorationCover?.removeFromSuperview()
        restorationCover = nil
        if !movedHostView, #available(iOS 16.0, *) {
            AppSceneViewController.setHostPiPBackgroundEnabled(false)
        }
    }

    private func installStopTimeout(_ pip: AVPictureInPictureController) {
        stopTimeoutTask?.cancel()
        stopTimeoutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            guard !Task.isCancelled, let self, self.controller === pip, self.isStopping else { return }
            self.clear()
            self.scheduleAutomaticPreparation()
        }
    }

    @objc private func restoreTapped() { stop() }

    func stop() {
        suppressAutomaticUntilForeground = true
        rearmTask?.cancel()
        controller?.canStartPictureInPictureAutomaticallyFromInline = false
        if controller?.isPictureInPictureActive == true {
            if !isStopping, let pip = controller {
                isStopping = true
                installStopTimeout(pip)
                pip.stopPictureInPicture()
            }
        }
        else { clear() }
    }

    private func clear() {
        rearmTask?.cancel()
        rearmTask = nil
        restoreHostView()
        if restorationCover == nil {
            refreshRestoredHostLayout(window: sourceWindow, complete: true)
        }
        if restorationCover == nil, #available(iOS 16.0, *) {
            AppSceneViewController.setHostPiPBackgroundEnabled(false)
        }
        startTask?.cancel()
        startTask = nil
        timeoutTask?.cancel()
        timeoutTask = nil
        stopTimeoutTask?.cancel()
        stopTimeoutTask = nil
        possibleObservation = nil
        controller?.delegate = nil
        controller = nil
        (contentController?.view as? LCHostPiPContentView)?.onLayout = nil
        contentController = nil
        canvas = nil
        pipTransitionSnapshot = nil
        pendingHostSnapshot = nil
        hostedView = nil
        originalSuperview = nil
        originalConstraints = []
        sourceAnchor?.removeFromSuperview()
        sourceAnchor = nil
        sourceWindow = nil
        hasRequestedStart = false
        isPreparing = false
        isReadyForAutomaticStart = false
        isActive = false
        isRestoringInterface = false
        isStopping = false
        statusText = "Chưa mở PiP hệ thống"
        if automaticEnabled && suppressAutomaticUntilForeground {
            statusText = "Đã dừng PiP. Tự mở sẽ sẵn sàng khi bạn mở lại iContainer."
        }
    }

    func pictureInPictureControllerWillStartPictureInPicture(_ pip: AVPictureInPictureController) {
        guard controller === pip else { return }
        guard !guestPiPBusy else {
            pip.canStartPictureInPictureAutomaticallyFromInline = false
            pip.stopPictureInPicture()
            clear()
            return
        }
        finishRestorationVisuals()
        hasRequestedStart = true
        isPreparing = true
        isReadyForAutomaticStart = false
        if timeoutTask == nil { installStartTimeout(pip) }
        if #available(iOS 16.0, *) { AppSceneViewController.setHostPiPBackgroundEnabled(true) }
        moveHostView()
    }
    func pictureInPictureControllerDidStartPictureInPicture(_ pip: AVPictureInPictureController) {
        guard controller === pip else { return }
        startTask?.cancel()
        timeoutTask?.cancel()
        isPreparing = false
        isActive = true
        statusText = "PiP iContainer đang hoạt động."
    }
    func pictureInPictureControllerWillStopPictureInPicture(_ pip: AVPictureInPictureController) {
        guard controller === pip else { return }
        isStopping = true
        restoreHostView()
    }
    func pictureInPictureControllerDidStopPictureInPicture(_ pip: AVPictureInPictureController) {
        guard controller === pip else { return }
        clear()
        scheduleAutomaticPreparation()
    }
    func pictureInPictureController(_ pip: AVPictureInPictureController, failedToStartPictureInPictureWithError error: Error) {
        guard controller === pip else { return }
        let failure = error as NSError
        lastError = "\(failure.localizedDescription) [\(failure.domain): \(failure.code)]"
        clear()
        scheduleAutomaticPreparation()
    }
    func pictureInPictureController(_ pip: AVPictureInPictureController,
                                   restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void) {
        guard controller === pip else { completionHandler(false); return }
        isRestoringInterface = true
        restoreHostView()
        let restored = sourceWindow != nil && hostedView?.window === sourceWindow
        // Let UIKit commit the restored layout before AVKit reveals the host.
        DispatchQueue.main.async { completionHandler(restored) }
    }
}
