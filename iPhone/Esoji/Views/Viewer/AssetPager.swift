import AVKit
import Photos
import SwiftUI
import UIKit

/// Swipes between the photos of one gallery: a UIPageViewController whose pages are made on demand from the list's
/// index, so the viewer pages through 38,000 photos without holding them.
struct AssetPager: UIViewControllerRepresentable {
    let model: GalleryModel
    var onTap: () -> Void
    /// 0…1 while a photo is pulled down to close.
    var onPull: (CGFloat) -> Void
    var onClose: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIViewController(context: Context) -> UIPageViewController {
        let pager = UIPageViewController(transitionStyle: .scroll, navigationOrientation: .horizontal,
                                         options: [.interPageSpacing: 16])
        pager.dataSource = context.coordinator
        pager.delegate = context.coordinator
        pager.view.backgroundColor = .clear
        if let i = model.viewerIndex, let page = context.coordinator.page(i) {
            pager.setViewControllers([page], direction: .forward, animated: false)
        }
        return pager
    }

    func updateUIViewController(_ pager: UIPageViewController, context: Context) {
        context.coordinator.parent = self
        _ = model.version
        guard let i = model.viewerIndex, i < model.list.count else { return }
        let current = pager.viewControllers?.first as? AssetPageController
        let id = model.list[i].localIdentifier
        if current?.asset.localIdentifier == id {
            // Same photo, maybe at a new index (photos added or removed around it): renumber, and drop the cached
            // neighbours by setting the page again.
            if current?.index != i, let current {
                current.index = i
                pager.setViewControllers([current], direction: .forward, animated: false)
            }
            current?.update(model.list[i])
        } else if let page = context.coordinator.page(i) {
            pager.setViewControllers([page], direction: .forward, animated: false)
        }
    }

    @MainActor
    final class Coordinator: NSObject, UIPageViewControllerDataSource, UIPageViewControllerDelegate {
        var parent: AssetPager
        init(_ parent: AssetPager) { self.parent = parent }

        func page(_ i: Int) -> AssetPageController? {
            let list = parent.model.list
            guard i >= 0, i < list.count else { return nil }
            let page = AssetPageController(asset: list[i], index: i)
            page.onTap = { [weak self] in self?.parent.onTap() }
            page.onPull = { [weak self] p in self?.parent.onPull(p) }
            page.onClose = { [weak self] in self?.parent.onClose() }
            return page
        }

        func pageViewController(_ pvc: UIPageViewController, viewControllerBefore vc: UIViewController) -> UIViewController? {
            (vc as? AssetPageController).flatMap { page($0.index - 1) }
        }

        func pageViewController(_ pvc: UIPageViewController, viewControllerAfter vc: UIViewController) -> UIViewController? {
            (vc as? AssetPageController).flatMap { page($0.index + 1) }
        }

        func pageViewController(_ pvc: UIPageViewController, didFinishAnimating finished: Bool,
                                previousViewControllers: [UIViewController], transitionCompleted completed: Bool) {
            guard completed, let current = pvc.viewControllers?.first as? AssetPageController else { return }
            parent.model.viewerIndex = current.index
        }
    }
}

/// One photo or video, full screen. Photos zoom (pinch, double-tap) and load progressively up to full quality,
/// from iCloud if needed. Videos play with the system controls. Pull down to close.
final class AssetPageController: UIViewController, UIScrollViewDelegate, UIGestureRecognizerDelegate {
    private(set) var asset: PHAsset
    var index: Int
    var onTap: (() -> Void)?
    var onPull: ((CGFloat) -> Void)?
    var onClose: (() -> Void)?

    private let scroll = UIScrollView()
    private let imageView = UIImageView()
    private let spinner = UIActivityIndicatorView(style: .medium)
    private var requestId: PHImageRequestID = PHInvalidImageRequestID
    private var gotFinal = false
    private var playerController: AVPlayerViewController?
    private var videoRequest: PHImageRequestID = PHInvalidImageRequestID
    private var lastBounds = CGSize.zero

    init(asset: PHAsset, index: Int) {
        self.asset = asset
        self.index = index
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError() }

    deinit {
        PHImageManager.default().cancelImageRequest(requestId)
        PHImageManager.default().cancelImageRequest(videoRequest)
    }

    /// The same photo after a library change (e.g. favorited): keep the page, take the new object.
    func update(_ asset: PHAsset) { self.asset = asset }

    private var isVideo: Bool { asset.mediaType == .video }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear
        scroll.frame = view.bounds
        scroll.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        scroll.delegate = self
        scroll.showsVerticalScrollIndicator = false
        scroll.showsHorizontalScrollIndicator = false
        scroll.contentInsetAdjustmentBehavior = .never
        scroll.decelerationRate = .fast
        scroll.minimumZoomScale = 1
        scroll.maximumZoomScale = isVideo ? 1 : 4
        imageView.contentMode = .scaleAspectFit
        imageView.isAccessibilityElement = true
        imageView.accessibilityLabel = isVideo ? "Video" : "Photo"
        scroll.addSubview(imageView)
        view.addSubview(scroll)

        spinner.color = .white
        spinner.hidesWhenStopped = true
        spinner.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(spinner)
        NSLayoutConstraint.activate([
            spinner.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            spinner.centerYAnchor.constraint(equalTo: view.centerYAnchor),
        ])

        if !isVideo {
            let double = UITapGestureRecognizer(target: self, action: #selector(doubleTapped(_:)))
            double.numberOfTapsRequired = 2
            view.addGestureRecognizer(double)
            let single = UITapGestureRecognizer(target: self, action: #selector(singleTapped))
            single.require(toFail: double)
            view.addGestureRecognizer(single)
        }
        let pull = UIPanGestureRecognizer(target: self, action: #selector(pulled(_:)))
        pull.delegate = self
        view.addGestureRecognizer(pull)

        loadImage()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        guard view.bounds.size != lastBounds else { return }
        lastBounds = view.bounds.size
        scroll.zoomScale = 1
        layoutImage()
    }

    override func viewSafeAreaInsetsDidChange() {
        super.viewSafeAreaInsetsDidChange()
        if isVideo { layoutImage() }
    }

    /// The photo fitted to the screen at zoom 1, centred by the scroll view's insets.
    private func layoutImage() {
        if isVideo { scroll.frame = videoArea }
        let area = scroll.bounds.size
        guard area.width > 0, area.height > 0, asset.pixelWidth > 0, asset.pixelHeight > 0 else { return }
        let aspect = CGFloat(asset.pixelWidth) / CGFloat(asset.pixelHeight)
        let fit = aspect > area.width / area.height
            ? CGSize(width: area.width, height: area.width / aspect)
            : CGSize(width: area.height * aspect, height: area.height)
        imageView.frame = CGRect(origin: .zero, size: CGSize(width: fit.width.rounded(), height: fit.height.rounded()))
        scroll.contentSize = imageView.frame.size
        centre()
        playerController?.view.frame = videoArea
    }

    /// Videos sit between the viewer's top and bottom bars, so the player's own controls stay clear of them.
    private var videoArea: CGRect {
        let safe = view.safeAreaInsets
        return view.bounds.inset(by: UIEdgeInsets(top: safe.top + 56, left: safe.left, bottom: safe.bottom + 76,
                                                  right: safe.right))
    }

    private func centre() {
        let b = scroll.bounds.size, c = scroll.contentSize
        let x = max((b.width - c.width) / 2, 0), y = max((b.height - c.height) / 2, 0)
        scroll.contentInset = UIEdgeInsets(top: y, left: x, bottom: y, right: x)
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? { imageView }
    func scrollViewDidZoom(_ scrollView: UIScrollView) { centre() }

    // MARK: Loading

    private func loadImage() {
        let options = PHImageRequestOptions()
        options.deliveryMode = .opportunistic
        options.isNetworkAccessAllowed = true
        options.resizeMode = .fast
        options.progressHandler = { [weak self] _, _, _, _ in
            DispatchQueue.main.async { if self?.gotFinal == false { self?.spinner.startAnimating() } }
        }
        // Enough pixels to zoom in on, without decoding a 48 MP original.
        let longest = CGFloat(min(max(asset.pixelWidth, asset.pixelHeight), 4096))
        let aspect = CGFloat(max(asset.pixelWidth, 1)) / CGFloat(max(asset.pixelHeight, 1))
        let target = aspect >= 1 ? CGSize(width: longest, height: longest / aspect)
            : CGSize(width: longest * aspect, height: longest)
        let id = asset.localIdentifier
        requestId = PHImageManager.default().requestImage(
            for: asset, targetSize: target, contentMode: .aspectFit, options: options
        ) { [weak self] image, info in
            let degraded = (info?[PHImageResultIsDegradedKey] as? Bool) == true
            let apply = {
                guard let self, self.asset.localIdentifier == id else { return }
                if let image, !(self.gotFinal && degraded) { self.imageView.image = image }
                if !degraded {
                    self.gotFinal = true
                    self.spinner.stopAnimating()
                }
            }
            if Thread.isMainThread { apply() } else { DispatchQueue.main.async(execute: apply) }
        }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        if isVideo { startVideo() }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        playerController?.player?.pause()
    }

    private func startVideo() {
        if let player = playerController?.player { return player.play() }
        let options = PHVideoRequestOptions()
        options.isNetworkAccessAllowed = true
        options.deliveryMode = .automatic
        spinner.startAnimating()
        videoRequest = PHImageManager.default().requestPlayerItem(forVideo: asset, options: options) { [weak self] item, _ in
            DispatchQueue.main.async {
                guard let self, let item else { self?.spinner.stopAnimating(); return }
                self.spinner.stopAnimating()
                let pc = AVPlayerViewController()
                pc.player = AVPlayer(playerItem: item)
                pc.view.backgroundColor = .clear
                pc.videoGravity = .resizeAspect
                self.addChild(pc)
                pc.view.frame = self.videoArea
                self.view.insertSubview(pc.view, aboveSubview: self.scroll)
                pc.didMove(toParent: self)
                self.playerController = pc
                // Only while on screen: a neighbour page loading in the background stays paused.
                if self.view.window != nil { pc.player?.play() }
            }
        }
    }

    // MARK: Gestures

    @objc private func singleTapped() { onTap?() }

    @objc private func doubleTapped(_ g: UITapGestureRecognizer) {
        if scroll.zoomScale > scroll.minimumZoomScale + 0.01 {
            scroll.setZoomScale(scroll.minimumZoomScale, animated: true)
        } else {
            let p = g.location(in: imageView)
            let scale: CGFloat = 2.5
            let size = CGSize(width: scroll.bounds.width / scale, height: scroll.bounds.height / scale)
            scroll.zoom(to: CGRect(x: p.x - size.width / 2, y: p.y - size.height / 2,
                                   width: size.width, height: size.height), animated: true)
        }
    }

    /// Pull down (at normal zoom) to close; let go early and the photo springs back.
    @objc private func pulled(_ g: UIPanGestureRecognizer) {
        let t = g.translation(in: view)
        let target: UIView = playerController?.view ?? scroll
        switch g.state {
        case .changed:
            let dy = max(t.y, 0)
            let shrink = 1 - min(dy / view.bounds.height, 1) * 0.3
            target.transform = CGAffineTransform(translationX: t.x * 0.5, y: dy).scaledBy(x: shrink, y: shrink)
            onPull?(min(dy / 300, 1))
        case .ended, .cancelled:
            if g.state == .ended, t.y > 120 || g.velocity(in: view).y > 900 {
                onClose?()
            } else {
                UIView.animate(withDuration: 0.25, delay: 0, usingSpringWithDamping: 0.85, initialSpringVelocity: 0) {
                    target.transform = .identity
                }
                onPull?(0)
            }
        default: break
        }
    }

    func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool {
        guard let pan = g as? UIPanGestureRecognizer else { return true }
        guard scroll.zoomScale <= scroll.minimumZoomScale + 0.01 else { return false }
        let v = pan.velocity(in: view)
        return v.y > 0 && v.y > abs(v.x) * 1.5
    }

    func gestureRecognizer(_ g: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { false }
}
