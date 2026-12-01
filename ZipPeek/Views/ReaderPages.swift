import AppKit
import SwiftUI
import ZipPeekCore

/// ページをめくる部分。Mac 標準のページめくり部品（NSPageController）を使うので、
/// トラックパッドの2本指スワイプが、ほかの Mac のアプリと同じ手ざわりになる。
/// 並べるのは「見開きの組」。右から左に読むときは、画面の並びを逆にして、次の組が左に来るようにする
struct ReaderPages: NSViewControllerRepresentable {
    let model: ReaderModel
    // 下の値が変わったら、ページめくり部品に伝える
    let spreadIndex: Int
    let layout: ReaderModel.Layout
    let rightToLeft: Bool
    let generation: Int

    func makeNSViewController(context: Context) -> ReaderPagesController {
        ReaderPagesController(model: model)
    }

    func updateNSViewController(_ controller: ReaderPagesController, context: Context) {
        controller.sync(animated: !context.environment.accessibilityReduceMotion)
    }
}

@MainActor
final class ReaderPagesController: NSPageController, NSPageControllerDelegate {
    private let model: ReaderModel
    /// 今の並び（組の数・読む向き・並べ方・読み直しの回数）。変わったら並べ直す
    private var arrangedKey = ""
    private var isAnimating = false
    /// 指でめくっている最中（この間は、こちらからページを動かさない）
    private var isSwiping = false

    init(model: ReaderModel) {
        self.model = model
        super.init(nibName: nil, bundle: nil)
        delegate = self
        transitionStyle = .horizontalStrip
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) は使わない") }

    override func loadView() {
        let v = NSView()
        // 層つきにすると、めくっている間も本物の表示が使われる（スナップ写真ではなく）
        v.wantsLayer = true
        v.layer?.backgroundColor = NSColor.black.cgColor
        view = v
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        sync(animated: false)
    }

    /// 窓の大きさが決まったとき・変わったときに、今のページの表示も同じ大きさにする
    /// （最初は大きさ 0 のまま置かれるので、ここで合わせないと1ページ目が出ない）
    override func viewDidLayout() {
        super.viewDidLayout()
        guard !isSwiping, !isAnimating, let page = selectedViewController?.view, page.frame != view.bounds else { return }
        page.frame = view.bounds
    }

    /// 画面上の並び順（左から）での番号
    private func visualIndex(forSpread s: Int) -> Int {
        model.rightToLeft ? model.spreads.count - 1 - s : s
    }

    private func spread(forVisualIndex v: Int) -> Int {
        model.rightToLeft ? model.spreads.count - 1 - v : v
    }

    /// 並べる物は「組の最初の値（ページ番号か、案内を表す値）」で表す。
    /// 途中で案内が足されて組の数が変わっても、同じ値は同じ組を指す
    private func key(forVisualIndex v: Int) -> Int {
        model.spreads[spread(forVisualIndex: v)].first ?? 0
    }

    /// モデルの状態に合わせる（並べ直し、または今の組への移動）
    func sync(animated: Bool) {
        guard isViewLoaded, !model.spreads.isEmpty, !isSwiping else { return }
        let key = "\(model.spreads.count)-\(model.rightToLeft)-\(model.layout.rawValue)-\(model.generation)"
        let target = visualIndex(forSpread: model.spreadIndex)
        if key != arrangedKey {
            arrangedKey = key
            arrangedObjects = (0..<model.spreads.count).map { NSNumber(value: self.key(forVisualIndex: $0)) }
            selectedIndex = target
            (selectedViewController as? ReaderSpreadViewController)?.show(key: model.currentSpread.first, force: true)
            model.prefetchAround()
            return
        }
        guard target != selectedIndex, !isAnimating else { return }
        if animated {
            isAnimating = true
            NSAnimationContext.runAnimationGroup({ _ in
                self.animator().selectedIndex = target
            }, completionHandler: {
                // 自分で動かしたアニメーションでは、終わりを自分で知らせる決まり
                MainActor.assumeIsolated {
                    self.completeTransition()
                    self.isAnimating = false
                    self.model.prefetchAround()
                    // アニメーションの途中でさらにページが変わっていたら、追いかける
                    self.sync(animated: false)
                }
            })
        } else {
            selectedIndex = target
            model.prefetchAround()
        }
    }

    // MARK: NSPageControllerDelegate

    func pageController(_ pageController: NSPageController, identifierFor object: Any) -> NSPageController.ObjectIdentifier {
        "spread"
    }

    func pageController(_ pageController: NSPageController,
                        viewControllerForIdentifier identifier: NSPageController.ObjectIdentifier) -> NSViewController {
        ReaderSpreadViewController(model: model)
    }

    func pageController(_ pageController: NSPageController, prepare viewController: NSViewController, with object: Any?) {
        (viewController as? ReaderSpreadViewController)?.show(key: (object as? NSNumber)?.intValue, force: false)
    }

    func pageControllerWillStartLiveTransition(_ pageController: NSPageController) {
        isSwiping = true
    }

    /// スワイプでめくり終えた（アニメーションはまだ途中）
    func pageController(_ pageController: NSPageController, didTransitionTo object: Any) {
        guard let key = (object as? NSNumber)?.intValue else { return }
        model.go(toSpreadStartingAt: key)
    }

    func pageControllerDidEndLiveTransition(_ pageController: NSPageController) {
        completeTransition()
        isSwiping = false
        model.prefetchAround()
        // めくっている間にボタンやキーで別のページが選ばれていたら、そちらへ合わせる
        sync(animated: false)
    }
}

/// 見開き1組分（1〜2ページ）の表示
@MainActor
final class ReaderSpreadViewController: NSViewController {
    private let model: ReaderModel
    private let scroll = PageScrollView()
    private let canvas = PageCanvasView()
    private let spinner = NSProgressIndicator()
    private let message = NSTextField(wrappingLabelWithString: "")
    /// 「次は ○○」の案内
    private let guideCaption = NSTextField(labelWithString: "")
    private let guideName = NSTextField(wrappingLabelWithString: "")
    private let guideHint = NSTextField(wrappingLabelWithString: "")
    private let guideButton = NSButton(title: "", target: nil, action: nil)
    private lazy var guide = NSStackView(views: [guideCaption, guideName, guideHint, guideButton])
    private var guideForward = true
    /// 今出しているもの（組の番号だけでなく、並べ方・向き・読み直しの回数も含めて覚える）
    private var shownKey = ""
    private var token = 0
    private var loading: Task<Void, Never>?

    init(model: ReaderModel) {
        self.model = model
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) は使わない") }

    override func loadView() {
        scroll.drawsBackground = true
        scroll.backgroundColor = .black
        scroll.borderType = .noBorder
        scroll.hasVerticalScroller = false
        scroll.hasHorizontalScroller = false
        scroll.allowsMagnification = true
        scroll.minMagnification = 1
        scroll.maxMagnification = 6
        scroll.horizontalScrollElasticity = .none
        scroll.verticalScrollElasticity = .none
        scroll.documentView = canvas
        scroll.autoresizingMask = [.width, .height]

        spinner.style = .spinning
        spinner.controlSize = .regular
        spinner.isDisplayedWhenStopped = false
        spinner.appearance = NSAppearance(named: .darkAqua)
        spinner.translatesAutoresizingMaskIntoConstraints = false

        message.alignment = .center
        message.textColor = .white
        message.font = .systemFont(ofSize: NSFont.systemFontSize)
        message.isHidden = true
        message.translatesAutoresizingMaskIntoConstraints = false

        guideCaption.font = .systemFont(ofSize: NSFont.systemFontSize)
        guideCaption.textColor = NSColor(white: 0.72, alpha: 1)
        guideName.font = .systemFont(ofSize: 24, weight: .semibold)
        guideName.textColor = .white
        guideName.alignment = .center
        guideName.maximumNumberOfLines = 3
        guideName.lineBreakMode = .byTruncatingMiddle
        guideHint.font = .systemFont(ofSize: NSFont.systemFontSize)
        guideHint.textColor = NSColor(white: 0.72, alpha: 1)
        guideHint.alignment = .center
        guideButton.bezelStyle = .rounded
        guideButton.controlSize = .large
        guideButton.target = self
        guideButton.action = #selector(openNeighbor)
        guide.orientation = .vertical
        guide.alignment = .centerX
        guide.spacing = 10
        guide.setCustomSpacing(18, after: guideHint)
        guide.appearance = NSAppearance(named: .darkAqua)
        guide.isHidden = true
        guide.translatesAutoresizingMaskIntoConstraints = false

        let container = NSView()
        container.autoresizingMask = [.width, .height]
        container.wantsLayer = true
        container.layer?.backgroundColor = NSColor.black.cgColor
        scroll.frame = container.bounds
        container.addSubview(scroll)
        container.addSubview(spinner)
        container.addSubview(message)
        container.addSubview(guide)
        NSLayoutConstraint.activate([
            guide.centerXAnchor.constraint(equalTo: container.centerXAnchor),
            guide.centerYAnchor.constraint(equalTo: container.centerYAnchor),
            guide.widthAnchor.constraint(lessThanOrEqualTo: container.widthAnchor, constant: -80),
            spinner.centerXAnchor.constraint(equalTo: container.centerXAnchor),
            spinner.centerYAnchor.constraint(equalTo: container.centerYAnchor),
            message.centerXAnchor.constraint(equalTo: container.centerXAnchor),
            message.centerYAnchor.constraint(equalTo: container.centerYAnchor),
            message.widthAnchor.constraint(lessThanOrEqualTo: container.widthAnchor, constant: -48)
        ])

        // ダブルクリックで拡大／元に戻す
        let twice = NSClickGestureRecognizer(target: self, action: #selector(toggleZoom(_:)))
        twice.numberOfClicksRequired = 2
        canvas.addGestureRecognizer(twice)
        view = container
    }

    /// その値（ページ番号か、案内を表す値）で始まる組を表示する。nil なら空にする（部品の準備用）
    func show(key spreadKey: Int?, force: Bool) {
        _ = view // 画面の部品を用意しておく
        let key = "\(spreadKey.map(String.init) ?? "-")-\(model.layout.rawValue)-\(model.rightToLeft)-\(model.generation)-\(model.spreads.count)"
        if !force, key == shownKey { return }
        shownKey = key
        token += 1
        loading?.cancel()
        scroll.magnification = 1
        message.isHidden = true
        guide.isHidden = true
        canvas.setAccessibilityElement(true)

        guard let spreadKey, let pages = model.spread(startingAt: spreadKey) else {
            canvas.images = []
            canvas.setAccessibilityLabel(nil)
            spinner.stopAnimation(nil)
            return
        }
        // ページではないもの：「次は ○○」の案内と、その先（開いている最中の表示）
        if spreadKey < 0 {
            canvas.images = []
            canvas.setAccessibilityLabel(nil)
            canvas.setAccessibilityElement(false)
            switch spreadKey {
            case ReaderModel.Slot.nextGuide: showGuide(forward: true)
            case ReaderModel.Slot.previousGuide: showGuide(forward: false)
            default: spinner.startAnimation(nil)
            }
            return
        }
        // 画面の左から並べる順（右から左に読むなら、先のページが右）
        let visual = model.rightToLeft ? Array(pages.reversed()) : pages
        let total = model.pages.count
        canvas.setAccessibilityLabel(pages.count == 1
            ? String(localized: "Page \(pages[0] + 1) of \(total)")
            : String(localized: "Pages \(pages[0] + 1) and \(pages[1] + 1) of \(total)"))

        guard let loader = model.loader else {
            canvas.images = []
            spinner.stopAnimation(nil)
            message.stringValue = model.openError ?? ""
            message.isHidden = false
            return
        }
        canvas.images = visual.map { loader.cached(page: $0) }
        guard canvas.images.contains(where: { $0 == nil }) else {
            spinner.stopAnimation(nil)
            return
        }
        spinner.startAnimation(nil)
        let mine = token
        loading = Task { [weak self] in
            var failure: String?
            for (slot, page) in visual.enumerated() {
                do {
                    let image = try await loader.image(page: page)
                    guard let self, self.token == mine else { return }
                    self.canvas.images[slot] = image
                } catch {
                    failure = error.localizedDescription
                }
            }
            guard let self, self.token == mine else { return }
            self.spinner.stopAnimation(nil)
            if let failure, self.canvas.images.allSatisfy({ $0 == nil }) {
                self.message.stringValue = failure
                self.message.isHidden = false
            }
        }
    }

    private func showGuide(forward: Bool) {
        spinner.stopAnimation(nil)
        guard let neighbor = forward ? model.nextNeighbor : model.previousNeighbor else { return }
        guideForward = forward
        guideCaption.stringValue = forward ? String(localized: "Up Next") : String(localized: "Before This")
        guideName.stringValue = neighbor.name
        guideHint.stringValue = forward
            ? String(localized: "Turn the page once more to keep reading.")
            : String(localized: "Turn back once more to open it at its last page.")
        guideButton.title = String(localized: "Open")
        guide.isHidden = false
    }

    @objc private func openNeighbor() {
        if guideForward { model.openNext() } else { model.openPrevious() }
    }

    @objc private func toggleZoom(_ sender: NSClickGestureRecognizer) {
        let point = sender.location(in: canvas)
        NSAnimationContext.runAnimationGroup { context in
            context.duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : 0.2
            scroll.animator().setMagnification(scroll.magnification > 1.01 ? 1 : 2.5, centeredAt: point)
        }
    }
}

/// 拡大していないときは、スクロール（2本指スワイプ）をページめくりに回す
final class PageScrollView: NSScrollView {
    override func scrollWheel(with event: NSEvent) {
        if magnification <= minMagnification + 0.001 {
            nextResponder?.scrollWheel(with: event)
        } else {
            super.scrollWheel(with: event)
        }
    }

    /// 中の絵は、いつも窓いっぱいの大きさにしておく（拡大は magnification が行う）
    override func tile() {
        super.tile()
        if let doc = documentView, doc.frame.size != frame.size { doc.setFrameSize(frame.size) }
    }
}

/// 1〜2枚の画像を、縦横比を保ったまま枠いっぱいに並べて描く
final class PageCanvasView: NSView {
    /// 左から並べる順。まだ読めていないものは nil
    var images: [CGImage?] = [] {
        didSet { needsDisplay = true }
    }

    override var isOpaque: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) は使わない") }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.black.setFill()
        bounds.fill()
        let ready = images.compactMap { $0 }
        guard !ready.isEmpty, ready.count == images.count, bounds.width > 0, bounds.height > 0,
              let context = NSGraphicsContext.current?.cgContext else { return }
        // 高さをそろえて横に並べ、幅が足りなければ全体を縮める
        var height = bounds.height
        var widths = ready.map { height * CGFloat($0.width) / CGFloat(max($0.height, 1)) }
        let total = widths.reduce(0, +)
        if total > bounds.width {
            let k = bounds.width / total
            height *= k
            widths = widths.map { $0 * k }
        }
        context.interpolationQuality = .high
        var x = bounds.midX - widths.reduce(0, +) / 2
        let y = bounds.midY - height / 2
        for (image, w) in zip(ready, widths) {
            context.draw(image, in: CGRect(x: x, y: y, width: w, height: height).integral)
            x += w
        }
    }
}
