import Photos
import UIKit
import UIKit.UIGestureRecognizerSubclass

/// Drag to select, as in Photos. One pan recognizer, two ways in:
/// - In select mode, a one-finger drag that starts sideways on a thumbnail.
/// - Anywhere, a press held still (within 6 pt) on a thumbnail for a moment (`holdTime`), then moved before the
///   context menu shows. Outside select mode this starts it, with that thumbnail as the anchor. Holding still until
///   the menu shows is the menu's (the large preview); after that the pan stays out of it.
/// Any other drag (vertical, or quick) fails the pan at once, and the grid's own pan, which waits for it to fail,
/// scrolls as before.
/// The range runs in list order from the anchor to the thumbnail under the finger, so dragging down takes whole rows;
/// dragging back shrinks it. An anchor that was already selected makes the drag deselect. Near the top or bottom edge
/// the grid scrolls on its own.
///
/// UIKit's multiple-selection interaction isn't used: it keeps the selection in the collection view (the model keeps
/// its own set of ids, across reloads of a 38,000-photo fetch) and can't start from outside select mode.
@MainActor
final class DragSelector: NSObject, UIGestureRecognizerDelegate {
    private unowned let grid: GalleryGridController
    private let pan = HoldPan()
    private var collectionView: UICollectionView { grid.collectionView }
    private var model: GalleryModel { grid.model }

    /// How long a press must rest before moving it selects instead of scrolling. Shorter than the context menu's
    /// press, so there is a window between the two.
    private static let holdTime: CFTimeInterval = 0.25

    /// The drag in progress: where it started, the thumbnail under the finger, and the selection before it.
    private var anchor: Int?
    private var current = 0
    private var deselecting = false
    private var baseline: Set<String> = []
    private var ids: [Int: String] = [:]
    /// The context menu has shown for the current touch.
    private var menuShown = false
    /// Where the drag keeps the grid: only its own edge scrolling moves it. Starting select mode can change the
    /// header's height, and the grid would jump under the finger and select a row more.
    private var heldOffset: CGFloat?
    /// The finger, in the grid view's coordinates (fixed on screen while the content scrolls under it).
    private var finger: CGPoint = .zero
    private var link: CADisplayLink?
    private let feedback = UISelectionFeedbackGenerator()

    var isDragging: Bool { anchor != nil }

    init(grid: GalleryGridController) {
        self.grid = grid
        super.init()
        pan.maximumNumberOfTouches = 1
        pan.delegate = self
        pan.addTarget(self, action: #selector(panned(_:)))
        pan.holdTime = Self.holdTime
        pan.onHeldMove = { [weak self] in self?.heldMove() }
        let cv = grid.collectionView!
        cv.addGestureRecognizer(pan)
        cv.panGestureRecognizer.require(toFail: pan)
    }

    /// The context menu is showing: holding still won, so moving this touch now belongs to the menu.
    func menuWillShow() {
        menuShown = true
    }

    // MARK: Gestures

    /// A press held still has started to move: it's a drag to select, unless the menu already showed. The menu's lift
    /// may have begun, and while it runs it holds every other gesture back (the grid's scrolling is exempt), so the
    /// grid's other gestures are reset: that ends the lift (no menu) and the tap (the viewer doesn't open).
    private func heldMove() {
        guard !menuShown, anchor == nil, model.list.count > 0, collectionView.indexPathForItem(at: pan.downPoint) != nil
        else { return }
        for g in collectionView.gestureRecognizers ?? [] where g !== pan && g !== collectionView.panGestureRecognizer
            && g !== collectionView.pinchGestureRecognizer && g.isEnabled {
            g.isEnabled = false
            g.isEnabled = true
        }
    }

    func gestureRecognizer(_ g: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        if touch.phase == .began { menuShown = false }
        return true
    }

    func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool {
        guard g === pan, anchor == nil, model.list.count > 0, !menuShown,
              collectionView.indexPathForItem(at: pan.downPoint) != nil else { return false }
        if pan.stillFor >= Self.holdTime { return true }
        guard model.selecting else { return false }
        // Sideways, by the velocity: the translation can still be zero here (it's counted from recognition).
        let v = pan.velocity(in: collectionView), t = pan.translation(in: collectionView)
        return v == .zero ? abs(t.x) > abs(t.y) : abs(v.x) > abs(v.y)
    }

    /// Beside the grid's other recognizers (the context menu's), except its scrolling, which waits for this one.
    func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        other !== collectionView.panGestureRecognizer
    }

    /// The navigation's swipe back (from the edge, or across the content) waits for this one to fail: a drag to select
    /// that starts near the left edge would otherwise drag the screen away instead.
    func gestureRecognizer(_ g: UIGestureRecognizer, shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool {
        guard other is UIPanGestureRecognizer, let v = other.view, v !== collectionView else { return false }
        return collectionView.isDescendant(of: v)
    }

    @objc private func panned(_ g: UIPanGestureRecognizer) {
        let p = g.location(in: grid.view)
        switch g.state {
        case .began:
            guard let i = collectionView.indexPathForItem(at: pan.downPoint)?.item else { return }
            collectionView.contextMenuInteraction?.dismissMenu()
            model.onLooking?()
            if !model.selecting { model.selecting = true }
            begin(at: i)
            move(to: p)
        case .changed:
            move(to: p)
        default:
            end()
        }
    }

    // MARK: The range

    private func begin(at i: Int) {
        guard i < model.list.count else { return }
        anchor = i
        current = i
        ids = [:]
        baseline = model.selected
        deselecting = baseline.contains(id(i))
        feedback.prepare()
        apply()
        heldOffset = collectionView.contentOffset.y
        let link = CADisplayLink(target: self, selector: #selector(tick(_:)))
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    private func move(to p: CGPoint) {
        finger = p
        update()
    }

    private func end() {
        link?.invalidate()
        link = nil
        anchor = nil
        ids = [:]
        heldOffset = nil
        // Held past the top or bottom (the header changed height under the drag): settle.
        let cv = collectionView
        let minY = -cv.adjustedContentInset.top
        let maxY = max(minY, cv.contentSize.height - cv.bounds.height + cv.adjustedContentInset.bottom)
        let y = min(max(cv.contentOffset.y, minY), maxY)
        if y != cv.contentOffset.y { cv.setContentOffset(CGPoint(x: cv.contentOffset.x, y: y), animated: true) }
    }

    /// The grid scrolled: during a drag, anything but the drag's own edge scrolling is put back.
    func gridDidScroll() {
        guard anchor != nil, let y = heldOffset, abs(collectionView.contentOffset.y - y) > 0.5 else { return }
        collectionView.contentOffset.y = y
    }

    /// The thumbnail under the finger (the nearest one when it's between them or past the last), then the range.
    private func update() {
        guard anchor != nil else { return }
        let p = grid.view.convert(finger, to: collectionView)
        let i = collectionView.indexPathForItem(at: p)?.item ?? nearest(to: p)
        guard let i, i != current, i < model.list.count else { return }
        current = i
        apply()
    }

    private func nearest(to p: CGPoint) -> Int? {
        var best: (Int, CGFloat)?
        for cell in collectionView.visibleCells {
            guard let i = collectionView.indexPath(for: cell)?.item else { continue }
            let f = cell.frame
            let dx = max(f.minX - p.x, 0, p.x - f.maxX), dy = max(f.minY - p.y, 0, p.y - f.maxY)
            let d = dx * dx + dy * dy
            if best == nil || d < best!.1 { best = (i, d) }
        }
        return best?.0
    }

    private func id(_ i: Int) -> String {
        if let id = ids[i] { return id }
        let id = model.list[i].localIdentifier
        ids[i] = id
        return id
    }

    /// The selection before the drag, plus (or minus) the range; a tick each time it changes.
    private func apply() {
        guard let anchor else { return }
        let n = model.list.count
        let range = min(anchor, current)...min(max(anchor, current), n - 1)
        let inRange = Set(range.map(id))
        let next = deselecting ? baseline.subtracting(inRange) : baseline.union(inRange)
        guard next != model.selected else { return }
        model.selected = next
        grid.refreshVisible()
        feedback.selectionChanged()
        feedback.prepare()
    }

    /// Scrolls while the finger is near the top or bottom edge, faster the closer it is.
    @objc private func tick(_ link: CADisplayLink) {
        let cv = collectionView
        let y = grid.view.convert(finger, to: cv).y - cv.contentOffset.y
        let top = cv.adjustedContentInset.top, bottom = cv.bounds.height - cv.adjustedContentInset.bottom
        let zone: CGFloat = 60
        var speed: CGFloat = 0
        if y < top + zone { speed = -min((top + zone - y) / zone, 1.5) }
        else if y > bottom - zone { speed = min((y - bottom + zone) / zone, 1.5) }
        guard speed != 0 else { return }
        let minY = -cv.adjustedContentInset.top
        let maxY = max(minY, cv.contentSize.height - cv.bounds.height + cv.adjustedContentInset.bottom)
        // Clamped only in the direction of travel: the grid may be held past an end (above).
        let y0 = cv.contentOffset.y, dy = speed * abs(speed) * 700 * CGFloat(link.duration)
        let y2 = dy < 0 ? max(y0 + dy, min(minY, y0)) : min(y0 + dy, max(maxY, y0))
        guard y2 != y0 else { return }
        heldOffset = y2
        cv.contentOffset.y = y2
        update()
    }
}

/// A pan that knows how long its touch rested before it started to move (more than 6 pt), so a press held still and
/// then dragged can be told from a drag, even a slow one.
final class HoldPan: UIPanGestureRecognizer {
    private(set) var downPoint: CGPoint = .zero
    /// Called once when a touch that rested this long starts to move.
    var holdTime: CFTimeInterval = .infinity
    var onHeldMove: (() -> Void)?
    private(set) var stillFor: CFTimeInterval = 0
    private var downTime: CFTimeInterval = 0
    private var moved = false
    private var tracking = false

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        if let t = touches.first, !tracking {
            tracking = true
            downPoint = t.location(in: view)
            downTime = t.timestamp
            stillFor = 0
            moved = false
        }
        super.touchesBegan(touches, with: event)
    }

    override func reset() {
        super.reset()
        tracking = false
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        if !moved, let t = touches.first {
            let p = t.location(in: view)
            stillFor = t.timestamp - downTime
            moved = hypot(p.x - downPoint.x, p.y - downPoint.y) > 6
            if moved, stillFor >= holdTime { onHeldMove?() }
        }
        super.touchesMoved(touches, with: event)
    }
}

/// A photo's long-press preview: the photo large, filling the width at its own aspect ratio, as Photos shows it. The
/// thumbnail at once, then a screen-sized image.
final class PhotoPreviewController: UIViewController {
    private let asset: PHAsset
    private let manager: PHImageManager
    private let imageView = UIImageView()
    private var request = PHInvalidImageRequestID

    init(asset: PHAsset, placeholder: UIImage?, manager: PHImageManager, bounds: CGSize) {
        self.asset = asset
        self.manager = manager
        super.init(nibName: nil, bundle: nil)
        imageView.image = placeholder
        let aspect = CGFloat(max(asset.pixelWidth, 1)) / CGFloat(max(asset.pixelHeight, 1))
        var size = CGSize(width: bounds.width, height: bounds.width / aspect)
        let tallest = bounds.height * 0.7
        if size.height > tallest { size = CGSize(width: tallest * aspect, height: tallest) }
        preferredContentSize = CGSize(width: size.width.rounded(), height: size.height.rounded())
    }
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .secondarySystemBackground
        imageView.contentMode = .scaleAspectFill
        imageView.clipsToBounds = true
        imageView.frame = view.bounds
        imageView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(imageView)
        let options = PHImageRequestOptions()
        options.deliveryMode = .opportunistic
        options.resizeMode = .fast
        options.isNetworkAccessAllowed = true
        let scale = traitCollection.displayScale
        let target = CGSize(width: preferredContentSize.width * scale, height: preferredContentSize.height * scale)
        request = manager.requestImage(for: asset, targetSize: target, contentMode: .aspectFit, options: options) {
            [weak self] image, _ in
            let apply = { if let image { self?.imageView.image = image } }
            if Thread.isMainThread { apply() } else { DispatchQueue.main.async(execute: apply) }
        }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        manager.cancelImageRequest(request)
    }
}
