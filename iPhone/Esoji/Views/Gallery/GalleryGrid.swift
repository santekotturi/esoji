import Photos
import SwiftUI
import UIKit

/// The photo grid: a UICollectionView over the gallery's `PHFetchResult`, so a 38,000-photo library scrolls like
/// Photos. Thumbnails come from a `PHCachingImageManager` at the cell's size in pixels; rows about to scroll in are
/// preheated (prefetching), requests for cells that scroll away are cancelled.
struct GalleryGrid: UIViewControllerRepresentable {
    let model: GalleryModel

    func makeUIViewController(context: Context) -> GalleryGridController {
        let controller = GalleryGridController(model: model)
        model.grid = controller
        return controller
    }

    func updateUIViewController(_ controller: GalleryGridController, context: Context) {
        // Read here so SwiftUI calls this again when select mode or the selection changes.
        _ = model.selecting
        _ = model.selected
        model.grid = controller
        controller.setTopInset(model.topInset)
        controller.setBottomInset(model.bottomInset)
        controller.refreshVisible()
    }
}

final class GalleryGridController: UIViewController, UICollectionViewDataSource, UICollectionViewDelegate,
    UICollectionViewDataSourcePrefetching
{
    let model: GalleryModel
    private(set) var collectionView: UICollectionView!
    private let layout = UICollectionViewFlowLayout()
    private let imageManager = PHCachingImageManager()
    private var thumbPixels = CGSize(width: 256, height: 256)
    private let spacing: CGFloat = 2
    /// The first and last item on screen when the visible dates were last worked out.
    private var visibleSpan: ClosedRange<Int>?

    private static let thumbOptions: PHImageRequestOptions = {
        let o = PHImageRequestOptions()
        o.deliveryMode = .opportunistic
        o.resizeMode = .fast
        o.isNetworkAccessAllowed = true
        return o
    }()

    init(model: GalleryModel) {
        self.model = model
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        layout.minimumInteritemSpacing = spacing
        layout.minimumLineSpacing = spacing
        collectionView = UICollectionView(frame: view.bounds, collectionViewLayout: layout)
        collectionView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        collectionView.backgroundColor = .systemBackground
        collectionView.alwaysBounceVertical = true
        collectionView.register(AssetCell.self, forCellWithReuseIdentifier: AssetCell.reuseId)
        collectionView.dataSource = self
        collectionView.delegate = self
        collectionView.prefetchDataSource = self
        view.addSubview(collectionView)
        imageManager.allowsCachingHighQualityImages = false

        // Photos scroll under the header (the title, its dates, the buttons). As in Photos, they blur there (the
        // system's soft scroll edge) and darken (GalleryContent's gradient, with the header in light).
        collectionView.topEdgeEffect.style = .soft
        // As in Photos, the photos run clear under the select-mode toolbar (no frosted band at the bottom).
        collectionView.bottomEdgeEffect.isHidden = true
        dragSelector = DragSelector(grid: self)
    }

    /// Press and hold then drag, or in select mode drag sideways, to select a range (GalleryDragSelect.swift).
    private var dragSelector: DragSelector?

    override func viewWillLayoutSubviews() {
        super.viewWillLayoutSubviews()
        updateItemSize()
        updateInsets()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        // The cells are placed in the collection view's own layout pass, after this one; place them now, so the
        // dates are known before the first scroll.
        collectionView.layoutIfNeeded()
        updateVisibleDates()
    }

    /// Three columns on a portrait iPhone, more as the width grows (landscape, iPad).
    private func updateItemSize() {
        let insets = collectionView.safeAreaInsets
        let width = collectionView.bounds.width - insets.left - insets.right
        guard width > 0 else { return }
        let columns = max(3, Int(width / 125))
        let side = ((width - CGFloat(columns - 1) * spacing) / CGFloat(columns)).rounded(.down)
        guard layout.itemSize.width != side else { return }
        layout.itemSize = CGSize(width: side, height: side)
        layout.sectionInset = UIEdgeInsets(top: 0, left: insets.left, bottom: 0, right: insets.right)
        let scale = view.window?.screen.scale ?? traitCollection.displayScale
        thumbPixels = CGSize(width: side * scale, height: side * scale)
        imageManager.stopCachingImagesForAllAssets()
        layout.invalidateLayout()
    }

    // MARK: Changes

    func reload() {
        guard isViewLoaded else { return }
        imageManager.stopCachingImagesForAllAssets()
        collectionView.reloadData()
        visibleSpan = nil
    }

    /// Animates PhotoKit's changes in place, so the scroll position holds.
    func apply(_ details: PHFetchResultChangeDetails<PHAsset>) {
        guard isViewLoaded else { return }
        guard details.hasIncrementalChanges, view.window != nil else { return collectionView.reloadData() }
        collectionView.performBatchUpdates {
            if let removed = details.removedIndexes, !removed.isEmpty {
                collectionView.deleteItems(at: removed.map { IndexPath(item: $0, section: 0) })
            }
            if let inserted = details.insertedIndexes, !inserted.isEmpty {
                collectionView.insertItems(at: inserted.map { IndexPath(item: $0, section: 0) })
            }
            details.enumerateMoves { from, to in
                self.collectionView.moveItem(at: IndexPath(item: from, section: 0), to: IndexPath(item: to, section: 0))
            }
        }
        if let changed = details.changedIndexes, !changed.isEmpty {
            collectionView.reconfigureItems(at: changed.map { IndexPath(item: $0, section: 0) })
        }
        visibleSpan = nil
        updateVisibleDates()
    }

    /// Select-mode checkmarks on the cells on screen.
    func refreshVisible() {
        guard isViewLoaded else { return }
        for case let cell as AssetCell in collectionView.visibleCells {
            guard let id = cell.representedId else { continue }
            cell.setSelectionState(selecting: model.selecting, selected: model.selected.contains(id))
        }
    }

    // MARK: Data source

    func collectionView(_ collectionView: UICollectionView, numberOfItemsInSection section: Int) -> Int {
        model.list.count
    }

    func collectionView(_ collectionView: UICollectionView, cellForItemAt indexPath: IndexPath) -> UICollectionViewCell {
        let cell = collectionView.dequeueReusableCell(withReuseIdentifier: AssetCell.reuseId, for: indexPath) as! AssetCell
        let asset = model.list[indexPath.item]
        let id = asset.localIdentifier
        cell.setHeartButton(model.hearts ? { [weak self] in self?.tappedHeart(id) } : nil)
        cell.configure(asset)
        cell.setBadge(model.badge?(id))
        cell.setSelectionState(selecting: model.selecting, selected: model.selected.contains(id))
        cell.requestId = imageManager.requestImage(
            for: asset, targetSize: thumbPixels, contentMode: .aspectFill, options: Self.thumbOptions
        ) { [weak cell] image, _ in
            let apply = { if let cell, cell.representedId == id, let image { cell.imageView.image = image } }
            if Thread.isMainThread { apply() } else { DispatchQueue.main.async(execute: apply) }
        }
        return cell
    }

    func collectionView(_ collectionView: UICollectionView, didEndDisplaying cell: UICollectionViewCell,
                        forItemAt indexPath: IndexPath) {
        guard let cell = cell as? AssetCell else { return }
        imageManager.cancelImageRequest(cell.requestId)
        cell.requestId = PHInvalidImageRequestID
    }

    func collectionView(_ collectionView: UICollectionView, prefetchItemsAt indexPaths: [IndexPath]) {
        imageManager.startCachingImages(for: assets(indexPaths), targetSize: thumbPixels, contentMode: .aspectFill,
                                        options: Self.thumbOptions)
    }

    func collectionView(_ collectionView: UICollectionView, cancelPrefetchingForItemsAt indexPaths: [IndexPath]) {
        imageManager.stopCachingImages(for: assets(indexPaths), targetSize: thumbPixels, contentMode: .aspectFill,
                                       options: Self.thumbOptions)
    }

    private func assets(_ paths: [IndexPath]) -> [PHAsset] {
        let n = model.list.count
        return paths.filter { $0.item < n }.map { model.list[$0.item] }
    }

    // MARK: Taps

    /// A thumbnail's own heart (model.hearts): the photo as it is now in the list, to the screen's favorite action.
    private func tappedHeart(_ id: String) {
        guard !model.selecting, let i = model.list.index(of: id) else { return }
        // A heart is looking: updated results wait (the Show card) instead of moving the grid under the finger.
        model.onLooking?()
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        model.onHeart?(model.list[i])
    }

    func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        collectionView.deselectItem(at: indexPath, animated: false)
        guard indexPath.item < model.list.count else { return }
        model.onLooking?()
        if model.selecting {
            let id = model.list[indexPath.item].localIdentifier
            model.toggle(id)
            (collectionView.cellForItem(at: indexPath) as? AssetCell)?
                .setSelectionState(selecting: true, selected: model.selected.contains(id))
        } else {
            model.viewerIndex = indexPath.item
        }
    }

    /// A photo's long-press menu: the photo large (as Photos), with the screen's actions (Not This One, thumbs, Find
    /// More Like This, Favorite), for the whole selection when the photo is in it (then the preview is the cell).
    func collectionView(_ collectionView: UICollectionView, contextMenuConfigurationForItemsAt indexPaths: [IndexPath],
                        point: CGPoint) -> UIContextMenuConfiguration? {
        guard dragSelector?.isDragging != true, let path = indexPaths.first, path.item < model.list.count,
              let all = model.allActions else { return nil }
        let asset = model.list[path.item]
        let id = asset.localIdentifier
        let targets = model.selecting && model.selected.contains(id) ? Array(model.selected) : [id]
        let actions = all(targets)
        guard !actions.isEmpty else { return nil }
        model.onLooking?()
        let placeholder = (collectionView.cellForItem(at: path) as? AssetCell)?.imageView.image
        let bounds = collectionView.bounds.size
        let preview: UIContextMenuContentPreviewProvider? = targets.count == 1 ? { [imageManager] in
            PhotoPreviewController(asset: asset, placeholder: placeholder, manager: imageManager, bounds: bounds)
        } : nil
        return UIContextMenuConfiguration(identifier: id as NSString, previewProvider: preview) { _ in
            UIMenu(children: actions.map { a in
                UIAction(title: a.title, image: UIImage(systemName: a.icon), attributes: a.destructive ? .destructive : []) { _ in
                    MainActor.assumeIsolated { a.run(targets) }
                }
            })
        }
    }

    /// The lift starts from the cell, rounded.
    func collectionView(_ collectionView: UICollectionView, contextMenuConfiguration configuration: UIContextMenuConfiguration,
                        highlightPreviewForItemAt indexPath: IndexPath) -> UITargetedPreview? {
        roundedPreview(indexPath)
    }

    func collectionView(_ collectionView: UICollectionView, contextMenuConfiguration configuration: UIContextMenuConfiguration,
                        dismissalPreviewForItemAt indexPath: IndexPath) -> UITargetedPreview? {
        roundedPreview(indexPath)
    }

    private func roundedPreview(_ indexPath: IndexPath) -> UITargetedPreview? {
        guard let cell = collectionView.cellForItem(at: indexPath) else { return nil }
        let parameters = UIPreviewParameters()
        parameters.visiblePath = UIBezierPath(roundedRect: cell.contentView.bounds, cornerRadius: 10)
        return UITargetedPreview(view: cell.contentView, parameters: parameters)
    }

    /// Holding still won: moving this press now belongs to the menu, not to a drag to select.
    func collectionView(_ collectionView: UICollectionView, willDisplayContextMenu configuration: UIContextMenuConfiguration,
                        animator: (any UIContextMenuInteractionAnimating)?) {
        dragSelector?.menuWillShow()
    }

    /// A tap on the large preview opens the viewer at that photo.
    func collectionView(_ collectionView: UICollectionView, willPerformPreviewActionForMenuWith configuration: UIContextMenuConfiguration,
                        animator: any UIContextMenuInteractionCommitAnimating) {
        guard let id = configuration.identifier as? String, let i = model.list.index(of: id) else { return }
        animator.preferredCommitStyle = .dismiss
        animator.addCompletion { [weak self] in self?.model.viewerIndex = i }
    }

    /// The last item on screen (nil before the grid has laid out).
    var lastVisibleIndex: Int? {
        guard isViewLoaded else { return nil }
        return collectionView.indexPathsForVisibleItems.map(\.item).max()
    }

    /// Extra room above the first row for a floating card (search's status, a set's summary), in points.
    private var extraTop: CGFloat = 0
    /// Extra room below the last row for a card floating at the bottom, in points.
    private var extraBottom: CGFloat = 0

    /// Extra room above the first row; a grid at the top stays at the top.
    func setTopInset(_ inset: CGFloat) {
        guard isViewLoaded, extraTop != inset else { return }
        extraTop = inset
        updateInsets()
    }

    func setBottomInset(_ inset: CGFloat) {
        guard isViewLoaded, extraBottom != inset else { return }
        extraBottom = inset
        collectionView.contentInset.bottom = inset
        collectionView.verticalScrollIndicatorInsets.bottom = inset
    }

    override func viewSafeAreaInsetsDidChange() {
        super.viewSafeAreaInsetsDidChange()
        updateInsets()
    }

    /// The first row starts below the header (and below a floating card, when there is one), so at rest nothing is
    /// covered; scrolled, photos pass under both. At the bottom, the last row clears the select-mode toolbar.
    private func updateInsets() {
        guard isViewLoaded, collectionView.contentInset.top != extraTop else { return }
        let atTop = collectionView.contentOffset.y <= -collectionView.adjustedContentInset.top + 1
        collectionView.contentInset.top = extraTop
        collectionView.verticalScrollIndicatorInsets.top = extraTop
        if atTop { scrollToTop() }
    }

    func scrollToTop() {
        guard isViewLoaded else { return }
        collectionView.setContentOffset(CGPoint(x: 0, y: -collectionView.adjustedContentInset.top), animated: false)
    }

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) { model.onLooking?() }

    /// Keeps the photo the viewer was on in view when it closes.
    func scrollToItem(_ index: Int) {
        guard isViewLoaded, index < model.list.count else { return }
        let path = IndexPath(item: index, section: 0)
        if !collectionView.indexPathsForVisibleItems.contains(path) {
            collectionView.scrollToItem(at: path, at: .centeredVertically, animated: false)
        }
    }

    // MARK: The dates on screen

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        dragSelector?.gridDidScroll()
        updateVisibleDates()
        let under = scrollView.contentOffset.y > -scrollView.adjustedContentInset.top + 2
        if model.underHeader != under { model.underHeader = under }
    }

    /// The header's subtitle: the dates of the photos on screen below the header, as Photos shows ("Nov 7 – 14, 2026"),
    /// worked out again only when the first or last item on screen changes. Ranked lists (search, suggestions, sets)
    /// aren't in date order, so they have none.
    private func updateVisibleDates() {
        guard isViewLoaded, model.source != .results else { return }
        let n = model.list.count
        let top = collectionView.contentOffset.y + collectionView.adjustedContentInset.top
        let bottom = collectionView.contentOffset.y + collectionView.bounds.height - collectionView.adjustedContentInset.bottom
        var lo = Int.max, hi = Int.min
        for cell in collectionView.visibleCells where cell.frame.maxY > top + 1 && cell.frame.minY < bottom - 1 {
            guard let i = collectionView.indexPath(for: cell)?.item, i < n else { continue }
            lo = min(lo, i); hi = max(hi, i)
        }
        guard lo <= hi else {
            if n == 0, model.visibleRange != nil { model.visibleRange = nil }
            return
        }
        guard visibleSpan != lo...hi else { return }
        visibleSpan = lo...hi
        let text = Self.dates(model.list[lo].creationDate, model.list[hi].creationDate)
        if model.visibleRange != text { model.visibleRange = text }
    }

    /// "Nov 17, 2026", "Nov 7 – 14, 2026", "Dec 30, 2025 – Jan 2, 2026".
    static func dates(_ a: Date?, _ b: Date?) -> String? {
        guard let a = a ?? b else { return nil }
        let b = b ?? a
        let (lo, hi) = a < b ? (a, b) : (b, a)
        if Calendar.current.isDate(lo, inSameDayAs: hi) {
            return lo.formatted(.dateTime.month(.abbreviated).day().year())
        }
        return (lo..<hi).formatted(.interval.month(.abbreviated).day().year())
    }
}

/// One square thumbnail: the image, a video's duration, a small heart on favorites, a checkmark when selected.
final class AssetCell: UICollectionViewCell {
    static let reuseId = "asset"
    let imageView = UIImageView()
    var representedId: String?
    var requestId: PHImageRequestID = PHInvalidImageRequestID
    private var isVideo = false
    private let shade = GradientView()
    private let duration = UILabel()
    private let heart = UIImageView(image: UIImage(systemName: "heart.fill"))
    private let dim = UIView()
    private let check = UIImageView()
    /// A tappable heart at the bottom left (in place of the favorite badge) on grids that favorite with one tap.
    private let heartButton = UIButton(type: .custom)
    /// A small label at the top left (the Moment screen's "esoji's pick").
    private let badge = BadgeLabel()
    private var onHeart: (() -> Void)?
    private var isFavorite = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        contentView.backgroundColor = .secondarySystemBackground
        imageView.contentMode = .scaleAspectFill
        imageView.clipsToBounds = true
        duration.font = .monospacedDigitSystemFont(ofSize: 12, weight: .semibold)
        duration.textColor = .white
        heart.tintColor = .white
        heart.contentMode = .scaleAspectFit
        dim.backgroundColor = UIColor.white.withAlphaComponent(0.3)
        let config = UIImage.SymbolConfiguration(paletteColors: [.white, .tintColor])
        check.image = UIImage(systemName: "checkmark.circle.fill", withConfiguration: config)
        check.layer.shadowColor = UIColor.black.cgColor
        check.layer.shadowOpacity = 0.3
        check.layer.shadowRadius = 2
        check.layer.shadowOffset = .zero
        heartButton.isHidden = true
        heartButton.layer.shadowColor = UIColor.black.cgColor
        heartButton.layer.shadowOpacity = 0.45
        heartButton.layer.shadowRadius = 3
        heartButton.layer.shadowOffset = .zero
        heartButton.addAction(UIAction { [weak self] _ in self?.onHeart?() }, for: .touchUpInside)
        badge.isHidden = true
        for v in [imageView, shade, duration, heart, dim, check, heartButton, badge] as [UIView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            contentView.addSubview(v)
        }
        NSLayoutConstraint.activate([
            imageView.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            imageView.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            imageView.topAnchor.constraint(equalTo: contentView.topAnchor),
            imageView.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),
            shade.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            shade.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            shade.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),
            shade.heightAnchor.constraint(equalToConstant: 28),
            duration.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -5),
            duration.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -4),
            heart.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 5),
            heart.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -5),
            heart.widthAnchor.constraint(equalToConstant: 13),
            heart.heightAnchor.constraint(equalToConstant: 12),
            dim.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            dim.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            dim.topAnchor.constraint(equalTo: contentView.topAnchor),
            dim.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),
            check.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -5),
            check.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -5),
            check.widthAnchor.constraint(equalToConstant: 22),
            check.heightAnchor.constraint(equalToConstant: 22),
            heartButton.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            heartButton.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),
            heartButton.widthAnchor.constraint(equalToConstant: 44),
            heartButton.heightAnchor.constraint(equalToConstant: 44),
            badge.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 5),
            badge.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 5),
            badge.trailingAnchor.constraint(lessThanOrEqualTo: contentView.trailingAnchor, constant: -5),
        ])
        isAccessibilityElement = true
        accessibilityTraits = .image
    }
    required init?(coder: NSCoder) { fatalError() }

    func configure(_ asset: PHAsset) {
        representedId = asset.localIdentifier
        let isVideo = asset.mediaType == .video
        self.isVideo = isVideo
        duration.isHidden = !isVideo
        if isVideo { duration.text = Self.format(asset.duration) }
        isFavorite = asset.isFavorite
        heart.isHidden = !asset.isFavorite || onHeart != nil
        shade.isHidden = !isVideo && !asset.isFavorite && onHeart == nil
        updateHeartButton()
        let date = asset.creationDate?.formatted(date: .abbreviated, time: .shortened) ?? ""
        accessibilityLabel = [isVideo ? "Video" : "Photo", asset.isFavorite ? "Favorite" : nil, date]
            .compactMap { $0 }.joined(separator: ", ")
    }

    /// Shows the tappable heart (nil hides it). Call before configure.
    func setHeartButton(_ action: (() -> Void)?) {
        onHeart = action
        heartButton.isHidden = action == nil
    }

    private func updateHeartButton() {
        let config = UIImage.SymbolConfiguration(pointSize: 19, weight: .semibold)
        heartButton.setImage(UIImage(systemName: isFavorite ? "heart.fill" : "heart", withConfiguration: config), for: .normal)
        heartButton.tintColor = isFavorite ? .systemPink : .white
        heartButton.accessibilityLabel = isFavorite ? "Unfavorite" : "Favorite"
        if onHeart != nil {
            // The cell stays one element for VoiceOver; the heart is its action.
            accessibilityCustomActions = [UIAccessibilityCustomAction(name: isFavorite ? "Unfavorite" : "Favorite") { [weak self] _ in
                self?.onHeart?(); return true
            }]
        } else {
            accessibilityCustomActions = nil
        }
    }

    /// Shows a small label at the top left (nil hides it). Call after configure: VoiceOver reads it with the photo.
    func setBadge(_ text: String?) {
        badge.text = text
        badge.isHidden = text == nil
        if let text { accessibilityLabel = [accessibilityLabel, text].compactMap { $0 }.joined(separator: ", ") }
    }

    func setSelectionState(selecting: Bool, selected: Bool) {
        heartButton.isHidden = onHeart == nil || selecting
        let on = selecting && selected
        dim.isHidden = !on
        check.isHidden = !on
        // The checkmark takes the duration's corner.
        duration.isHidden = !isVideo || on
        accessibilityTraits = on ? [.image, .selected] : .image
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        imageView.image = nil
        representedId = nil
    }

    static func format(_ seconds: TimeInterval) -> String {
        let s = Int(seconds.rounded())
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60)
            : String(format: "%d:%02d", s / 60, s % 60)
    }
}

/// A cell's small label: white caption text on a dark capsule, legible on any photo.
final class BadgeLabel: UILabel {
    private let inset = UIEdgeInsets(top: 2, left: 6, bottom: 2, right: 6)
    override init(frame: CGRect) {
        super.init(frame: frame)
        font = .systemFont(ofSize: 11, weight: .semibold)
        textColor = .white
        backgroundColor = UIColor.black.withAlphaComponent(0.55)
        layer.cornerRadius = 8
        layer.cornerCurve = .continuous
        clipsToBounds = true
        isAccessibilityElement = false
    }
    required init?(coder: NSCoder) { fatalError() }
    override func drawText(in rect: CGRect) { super.drawText(in: rect.inset(by: inset)) }
    override var intrinsicContentSize: CGSize {
        let s = super.intrinsicContentSize
        return CGSize(width: s.width + inset.left + inset.right, height: s.height + inset.top + inset.bottom)
    }
}

/// A clear-to-dark gradient under a cell's badges, so white text reads on light photos.
final class GradientView: UIView {
    override class var layerClass: AnyClass { CAGradientLayer.self }
    override init(frame: CGRect) {
        super.init(frame: frame)
        let g = layer as! CAGradientLayer
        g.colors = [UIColor.black.withAlphaComponent(0).cgColor, UIColor.black.withAlphaComponent(0.45).cgColor]
        isUserInteractionEnabled = false
    }
    required init?(coder: NSCoder) { fatalError() }
}
