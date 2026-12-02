import UIKit
import AVKit

/// FlashDown's own full-screen player for videos that are streamed (not saved yet). It looks like the system player
/// but has a Download button right in its controls, which fade in and out together.
private final class PlayerLayerView: UIView {
    override class var layerClass: AnyClass { AVPlayerLayer.self }
    var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
}

@MainActor
final class StreamPlayerViewController: UIViewController, AVPictureInPictureControllerDelegate {
    private(set) var url: URL
    private(set) var headers: [String: String]
    let titleText: String
    private var startTime: Double
    private let player: AVPlayer
    /// True while the player is up but the stream address is still being found (it shows a spinner meanwhile).
    private var waiting = false
    private let spinner = UIActivityIndicatorView(style: .large)
    private let layerView = PlayerLayerView()
    private let controls = UIView()
    private var pip: AVPictureInPictureController?
    private var timeObserver: Any?
    private var statusObserver: NSKeyValueObservation?
    private var rateObserver: NSKeyValueObservation?
    private var hideWork: DispatchWorkItem?
    private let slider = UISlider()
    private let elapsed = UILabel()
    private let remaining = UILabel()
    private let playButton = UIButton(type: .system)
    private var scrubbing = false
    private var pipStarting = false
    private var restoring = false
    private var torn = false
    private var started = false
    private var speed: Float = 1
    private var manualPiP = false
    private var observers: [NSObjectProtocol] = []

    /// With no `url` the player opens straight away on a spinner; hand it the address later with `provide`.
    init(url: URL?, headers: [String: String], title: String, start: Double) {
        self.headers = headers
        self.titleText = title
        if let url = url {
            self.url = url
            let saved = url.isFileURL ? Media.position(url) : 0
            self.startTime = start > 0 ? start : (saved > 5 ? saved - 2 : 0)
            let asset = url.isFileURL ? AVURLAsset(url: url)
                : AVURLAsset(url: url, options: headers.isEmpty ? nil : ["AVURLAssetHTTPHeaderFieldsKey": headers])
            player = AVPlayer(playerItem: AVPlayerItem(asset: asset))
        } else {
            self.url = URL(string: "about:blank")!
            self.startTime = start
            player = AVPlayer()
            waiting = true
        }
        super.init(nibName: nil, bundle: nil)
        modalPresentationStyle = .fullScreen
    }
    required init?(coder: NSCoder) { fatalError() }

    override var supportedInterfaceOrientations: UIInterfaceOrientationMask { .allButUpsideDown }
    override var prefersHomeIndicatorAutoHidden: Bool { true }
    override var prefersStatusBarHidden: Bool { true }

    private var fillMode = false
    @objc private func pinched(_ g: UIPinchGestureRecognizer) {
        let layer = layerView.layer
        switch g.state {
        case .changed:
            // Follow the fingers a little so it feels live, within a sensible range.
            let s = max(0.85, min(g.scale, 1.5))
            CATransaction.begin(); CATransaction.setDisableActions(true)
            layer.transform = CATransform3DMakeScale(s, s, 1)
            CATransaction.commit()
        case .ended, .cancelled:
            let wantFill = g.scale > 1.0 ? true : (g.scale < 1.0 ? false : fillMode)
            if wantFill != fillMode {
                fillMode = wantFill
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
            }
            CATransaction.begin(); CATransaction.setDisableActions(true)
            layer.transform = CATransform3DIdentity
            layerView.playerLayer.videoGravity = fillMode ? .resizeAspectFill : .resizeAspect
            CATransaction.commit()
            let fade = CATransition(); fade.type = .fade; fade.duration = 0.2
            layer.add(fade, forKey: "gravity")
        default: break
        }
    }

    /// The stream address was found: load it and start playing.
    func provide(url: URL, headers: [String: String]) {
        self.url = url
        self.headers = headers
        let asset = AVURLAsset(url: url, options: headers.isEmpty ? nil : ["AVURLAssetHTTPHeaderFieldsKey": headers])
        player.replaceCurrentItem(with: AVPlayerItem(asset: asset))
        observeItem()
        waiting = false
        started = true
        spinner.stopAnimating()
        if startTime > 1 { player.seek(to: CMTime(seconds: startTime, preferredTimescale: 600)) }
        player.play()
        scheduleHide()
    }

    /// No address turned up: leave quietly so the page can carry on.
    func abortWaiting() {
        guard waiting else { return }
        teardown()
        dismiss(animated: false)
    }

    private func observeItem() {
        statusObserver = player.currentItem?.observe(\.status, options: [.new]) { [weak self] item, _ in
            let failed = item.status == .failed
            let message = item.error?.localizedDescription
            Task { @MainActor in
                guard let self = self, failed else { return }
                AppState.shared.show(message ?? "iOS can't play this video.")
                self.closeTapped()
            }
        }
    }

    // MARK: building

    private func makeButton(_ symbol: String, point: CGFloat = 19, diameter: CGFloat = 46) -> UIButton {
        let b = UIButton(type: .system)
        var cfg: UIButton.Configuration
        if #available(iOS 26.0, *) { cfg = UIButton.Configuration.glass() }
        else { cfg = UIButton.Configuration.filled(); cfg.baseBackgroundColor = UIColor.black.withAlphaComponent(0.5) }
        cfg.image = UIImage(systemName: symbol)
        cfg.cornerStyle = .capsule
        cfg.baseForegroundColor = .white
        cfg.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(pointSize: point, weight: .semibold)
        b.configuration = cfg
        b.translatesAutoresizingMaskIntoConstraints = false
        b.widthAnchor.constraint(equalToConstant: diameter).isActive = true
        b.heightAnchor.constraint(equalToConstant: diameter).isActive = true
        return b
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
        try? AVAudioSession.sharedInstance().setActive(true)

        layerView.translatesAutoresizingMaskIntoConstraints = false
        layerView.playerLayer.player = player
        layerView.playerLayer.videoGravity = .resizeAspect
        view.addSubview(layerView)
        controls.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(controls)
        NSLayoutConstraint.activate([
            layerView.topAnchor.constraint(equalTo: view.topAnchor), layerView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            layerView.leadingAnchor.constraint(equalTo: view.leadingAnchor), layerView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            controls.topAnchor.constraint(equalTo: view.topAnchor), controls.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            controls.leadingAnchor.constraint(equalTo: view.leadingAnchor), controls.trailingAnchor.constraint(equalTo: view.trailingAnchor),
        ])
        let tap = UITapGestureRecognizer(target: self, action: #selector(toggleControls))
        view.addGestureRecognizer(tap)
        // Pinch like Apple's player: spread to fill the screen, pinch back to fit the whole picture.
        let pinch = UIPinchGestureRecognizer(target: self, action: #selector(pinched(_:)))
        view.addGestureRecognizer(pinch)

        // Top row: close, Download, Picture in Picture, speed.
        let close = makeButton("xmark")
        close.addAction(UIAction { [weak self] _ in self?.closeTapped() }, for: .touchUpInside)
        let dl = makeButton("arrow.down.circle")
        dl.addAction(UIAction { [weak self, weak dl] _ in
            guard let self = self, let dl = dl else { return }
            AppState.shared.downloadStream(url: self.url, headers: self.headers, name: self.titleText)
            UINotificationFeedbackGenerator().notificationOccurred(.success)
            dl.configuration?.image = UIImage(systemName: "checkmark.circle.fill")
            dl.configuration?.baseForegroundColor = UIColor(red: 0.66, green: 0.56, blue: 0.97, alpha: 1)
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
                dl.configuration?.image = UIImage(systemName: "arrow.down.circle")
                dl.configuration?.baseForegroundColor = .white
            }
            self.scheduleHide()
        }, for: .touchUpInside)
        let pipButton = makeButton("pip.enter")
        pipButton.addAction(UIAction { [weak self] _ in
            guard let p = self?.pip else { return }
            if p.isPictureInPictureActive { p.stopPictureInPicture() } else { self?.manualPiP = true; p.startPictureInPicture() }
        }, for: .touchUpInside)
        let speedButton = makeButton("gauge.with.dots.needle.67percent")
        speedButton.showsMenuAsPrimaryAction = true
        speedButton.menu = UIMenu(children: [0.5, 1.0, 1.25, 1.5, 2.0].map { r in
            UIAction(title: r == 1 ? "Normal" : "\(r)×", state: r == 1 ? .on : .off) { [weak self] _ in
                self?.speed = Float(r)
                if self?.player.timeControlStatus != .paused { self?.player.rate = Float(r) }
            }
        })
        dl.isHidden = url.isFileURL
        let top = UIStackView(arrangedSubviews: [close, dl, pipButton, speedButton])
        top.axis = .horizontal
        top.spacing = 10
        top.translatesAutoresizingMaskIntoConstraints = false
        controls.addSubview(top)

        // Centre: back 10, play / pause, forward 10.
        let back = makeButton("gobackward.10", point: 24, diameter: 60)
        back.addAction(UIAction { [weak self] _ in self?.skip(-10) }, for: .touchUpInside)
        let fwd = makeButton("goforward.10", point: 24, diameter: 60)
        fwd.addAction(UIAction { [weak self] _ in self?.skip(10) }, for: .touchUpInside)
        var pcfg = UIButton.Configuration.plain()
        if #available(iOS 26.0, *) { pcfg = UIButton.Configuration.glass() }
        else { pcfg = UIButton.Configuration.filled(); pcfg.baseBackgroundColor = UIColor.black.withAlphaComponent(0.5) }
        pcfg.cornerStyle = .capsule
        pcfg.baseForegroundColor = .white
        pcfg.image = UIImage(systemName: "pause.fill")
        pcfg.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(pointSize: 32, weight: .bold)
        playButton.configuration = pcfg
        playButton.translatesAutoresizingMaskIntoConstraints = false
        playButton.widthAnchor.constraint(equalToConstant: 84).isActive = true
        playButton.heightAnchor.constraint(equalToConstant: 84).isActive = true
        playButton.addAction(UIAction { [weak self] _ in self?.togglePlay() }, for: .touchUpInside)
        let mid = UIStackView(arrangedSubviews: [back, playButton, fwd])
        mid.axis = .horizontal
        mid.spacing = 36
        mid.alignment = .center
        mid.translatesAutoresizingMaskIntoConstraints = false
        controls.addSubview(mid)

        // Bottom: time, scrubber, time.
        let bar: UIVisualEffectView
        if #available(iOS 26.0, *) { bar = UIVisualEffectView(effect: UIGlassEffect()) }
        else { bar = UIVisualEffectView(effect: UIBlurEffect(style: .systemChromeMaterialDark)) }
        bar.translatesAutoresizingMaskIntoConstraints = false
        bar.clipsToBounds = true
        bar.layer.cornerRadius = 26
        controls.addSubview(bar)
        for l in [elapsed, remaining] {
            l.font = .monospacedDigitSystemFont(ofSize: 13, weight: .medium)
            l.textColor = UIColor.white.withAlphaComponent(0.85)
            l.text = "0:00"
            l.setContentHuggingPriority(.required, for: .horizontal)
        }
        slider.minimumTrackTintColor = .white
        slider.maximumTrackTintColor = UIColor.white.withAlphaComponent(0.3)
        slider.setThumbImage(UIImage(systemName: "circle.fill")?.withTintColor(.white, renderingMode: .alwaysOriginal)
            .withConfiguration(UIImage.SymbolConfiguration(pointSize: 12)), for: .normal)
        slider.addAction(UIAction { [weak self] _ in self?.scrubbing = true; self?.scheduleHide() }, for: .touchDown)
        slider.addAction(UIAction { [weak self] _ in
            guard let self = self else { return }
            self.elapsed.text = Media.clock(Double(self.slider.value))
        }, for: .valueChanged)
        slider.addAction(UIAction { [weak self] _ in
            guard let self = self else { return }
            self.scrubbing = false
            self.player.seek(to: CMTime(seconds: Double(self.slider.value), preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        }, for: [.touchUpInside, .touchUpOutside, .touchCancel])
        let row = UIStackView(arrangedSubviews: [elapsed, slider, remaining])
        row.axis = .horizontal
        row.spacing = 12
        row.alignment = .center
        row.translatesAutoresizingMaskIntoConstraints = false
        bar.contentView.addSubview(row)

        NSLayoutConstraint.activate([
            top.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 8),
            top.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 16),
            mid.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            mid.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            bar.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 12),
            bar.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -12),
            bar.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -12),
            bar.heightAnchor.constraint(equalToConstant: 52),
            row.leadingAnchor.constraint(equalTo: bar.contentView.leadingAnchor, constant: 18),
            row.trailingAnchor.constraint(equalTo: bar.contentView.trailingAnchor, constant: -18),
            row.centerYAnchor.constraint(equalTo: bar.contentView.centerYAnchor),
        ])

        if AVPictureInPictureController.isPictureInPictureSupported() {
            pip = AVPictureInPictureController(playerLayer: layerView.playerLayer)
            pip?.delegate = self
            pip?.canStartPictureInPictureAutomaticallyFromInline = true
        } else {
            pipButton.isHidden = true
        }

        observeItem()
        spinner.color = .white
        spinner.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(spinner)
        NSLayoutConstraint.activate([spinner.centerXAnchor.constraint(equalTo: view.centerXAnchor),
                                     spinner.centerYAnchor.constraint(equalTo: view.centerYAnchor)])
        
        rateObserver = player.observe(\.timeControlStatus, options: [.new]) { [weak self] p, _ in
            let playing = p.timeControlStatus != .paused
            Task { @MainActor in
                self?.playButton.configuration?.image = UIImage(systemName: playing ? "pause.fill" : "play.fill")
                if playing { self?.scheduleHide() } else { self?.showControls() }
            }
        }
        // Like YouTube Premium: leaving the app keeps the picture (Picture in Picture) or at least the sound going.
        let nc = NotificationCenter.default
        observers.append(nc.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self = self, self.pip?.isPictureInPictureActive != true else { return }
                self.layerView.playerLayer.player = nil          // audio carries on without a visible picture
                if self.player.timeControlStatus == .paused { return }
                self.player.play()
            }
        })
        observers.append(nc.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self = self else { return }
                self.layerView.playerLayer.player = self.player
            }
        })
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.5, preferredTimescale: 600), queue: .main) { [weak self] t in
            Task { @MainActor in self?.tick(t.seconds) }
        }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        if !started && !waiting {
            started = true
            if startTime > 1 { player.seek(to: CMTime(seconds: startTime, preferredTimescale: 600)) }
            player.play()
        }
        scheduleHide()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        guard isBeingDismissed, !pipStarting, pip?.isPictureInPictureActive != true else { return }
        teardown()
    }

    // MARK: behaviour

    private func tick(_ t: Double) {
        guard let dur = player.currentItem?.duration.seconds, dur.isFinite, dur > 0 else { return }
        if url.isFileURL, t > 1 { Media.setPosition(url, t > dur - 8 ? 0 : t) }
        if !scrubbing {
            slider.maximumValue = Float(dur)
            slider.value = Float(t)
            elapsed.text = Media.clock(t)
        }
        remaining.text = "-" + Media.clock(max(0, dur - t))
    }

    private func skip(_ s: Double) {
        let now = player.currentTime().seconds
        player.seek(to: CMTime(seconds: max(0, now + s), preferredTimescale: 600))
        scheduleHide()
    }

    private func togglePlay() {
        if player.timeControlStatus == .paused { player.rate = speed } else { player.pause() }
    }

    @objc private func toggleControls() {
        if controls.alpha < 0.5 { showControls() } else { hideControls() }
    }

    private func showControls() {
        hideWork?.cancel()
        UIView.animate(withDuration: 0.2) { self.controls.alpha = 1 }
        controls.isUserInteractionEnabled = true
        scheduleHide()
    }

    private func hideControls() {
        UIView.animate(withDuration: 0.25) { self.controls.alpha = 0 }
        controls.isUserInteractionEnabled = false
    }

    private func scheduleHide() {
        hideWork?.cancel()
        guard player.timeControlStatus != .paused else { return }
        let w = DispatchWorkItem { [weak self] in if self?.scrubbing != true { self?.hideControls() } }
        hideWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.5, execute: w)
    }

    /// The page tab this video came from, so it can carry on there after this player closes.
    weak var sourceTab: BrowserTab?

    private func closeTapped() {
        let t = player.currentTime().seconds
        let was = player.timeControlStatus != .paused
        let tab = sourceTab
        defer { if !waiting { tab?.resumeInPage(time: t, play: was) } }
        if pip?.isPictureInPictureActive == true { pip?.stopPictureInPicture() }
        teardown()
        dismiss(animated: true)
    }

    /// Still on screen, being presented, or playing in Picture in Picture.
    var isAlive: Bool {
        presentingViewController != nil || isBeingPresented || view.window != nil || pip?.isPictureInPictureActive == true
    }
    func forceTeardown() { teardown() }

    private func teardown() {
        guard !torn else { return }
        torn = true
        hideWork?.cancel()
        player.pause()
        if let o = timeObserver { player.removeTimeObserver(o) }
        timeObserver = nil
        statusObserver = nil
        rateObserver = nil
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        observers = []
        BrowserStore.shared.tabs.forEach { $0.setMediaSuspended(false) }
        AppState.shared.activeStream = nil
    }

    // MARK: Picture in Picture

    func pictureInPictureControllerWillStartPictureInPicture(_ c: AVPictureInPictureController) {
        // Leaving the app starts it automatically and the player stays put; the button tucks the player away too.
        guard manualPiP else { return }
        manualPiP = false
        pipStarting = true
        if presentingViewController != nil { dismiss(animated: true) }
    }
    func pictureInPictureControllerDidStartPictureInPicture(_ c: AVPictureInPictureController) { pipStarting = false }
    func pictureInPictureController(_ c: AVPictureInPictureController,
                                    restoreUserInterfaceForPictureInPictureStopWithCompletionHandler done: @escaping (Bool) -> Void) {
        restoring = true
        if presentingViewController == nil, let top = Presenter.top() { top.present(self, animated: true) { done(true) } } else { done(true) }
    }
    func pictureInPictureControllerDidStopPictureInPicture(_ c: AVPictureInPictureController) {
        pipStarting = false
        // Closing the floating window ends playback, as in YouTube; returning to the app (restore) keeps it.
        if !restoring && UIApplication.shared.applicationState != .background { teardown(); if presentingViewController != nil { dismiss(animated: false) } }
        restoring = false
    }
}
