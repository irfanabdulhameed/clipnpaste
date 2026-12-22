import AppKit
import Carbon
import ImageIO
import SwiftUI
import ClipnpasteCore

/// The preview modal: a clip shown large on glass, opened from a card's eye button or Space.
///
/// Text is shown whole, selectable but not editable: drag to select, ⌘A, ⌘C copies the selection
/// (or the whole clip when nothing is selected). An image is shown as large as fits, at full
/// resolution. Esc, Space, ⌘W, the close button or a click outside it closes the modal and gives
/// the keyboard back to the panel; Return pastes the clip as the panel does.
///
/// Motion: the modal grows out of its card: from the card's centre at the card's size (never
/// less than half its own), to its place on `settle` (a spring, bounce 0, never past rest),
/// born blurred (12 → 0 pt on the content, never on the glass) and fading in on `fadeIn` over
/// 140 ms. It leaves faster than it came: 180 ms on an ease-out, halfway back towards the card,
/// fading out and blurring to 8 pt. Reduce Motion: a 120 ms fade in and out, nothing else.
@MainActor
final class PreviewController {
    enum Phase { case closed, open, closing }

    static let header: CGFloat = 52
    /// Room around the glass for its shadow.
    private static let pad: CGFloat = 16
    private static let exitEase = CubicBezier(0.23, 1, 0.32, 1)

    private unowned let controller: PanelController
    private(set) var window = PreviewWindow()
    private let root = PreviewRootView()
    let model = PreviewModel()
    private let content = PreviewContentView()
    private let headerHost: NSHostingView<PreviewHeader>
    private let surface: GlassSurface
    private var textScroll: NSScrollView?
    private(set) var textView: PreviewTextView?
    private var imageHost: NSHostingView<PreviewImageView>?
    private(set) lazy var fx = PreviewFx { [unowned self] in self.render() }
    private(set) var phase: Phase = .closed
    private(set) var clipID: UUID?
    /// From the modal's centre to the card's centre, in window points, and the scale it starts at.
    private var origin = CGPoint.zero
    private var startScale = 0.94
    private var pressed: PreviewModel.Button?
    private var markToken: UUID?
    private var saveToken: UUID?
    /// Downloads; the self-test saves into a temporary folder instead.
    var saveFolder: URL? = ImageSaver.downloads
    private var imageTask: Task<Void, Never>?

    init(controller: PanelController) {
        self.controller = controller
        headerHost = NSHostingView(rootView: PreviewHeader(model: model))
        headerHost.sizingOptions = []
        headerHost.autoresizingMask = [.width, .minYMargin]
        content.wantsLayer = true
        content.layerUsesCoreImageFilters = true
        content.addSubview(headerHost)
        surface = GlassSurface(content: content, cornerRadius: PanelGeometry.radius, material: .glass)
        root.wantsLayer = true
        root.addSubview(surface)
        window.contentView = root
        window.onKey = { [unowned self] in self.key($0) }
        window.onMouse = { [unowned self] in self.mouse($0) }
        window.onResignKey = { [unowned self] in self.lostKeyboard() }
        root.onMouseMoved = { [unowned self] in self.hover(at: $0) }
        root.onMouseExited = { [unowned self] in self.hover(at: nil) }
        model.onCopy = { [unowned self] in self.copyAll() }
        model.onClose = { [unowned self] in self.dismiss(returnKeyboard: true) }
        model.onSave = { [unowned self] in self.saveImage() }
    }

    /// Open or leaving: the panel keeps itself open while the modal has the keyboard.
    var holdsPanel: Bool { phase != .closed }
    var isShown: Bool { phase == .open }
    var isKey: Bool { window.isKeyWindow }
    /// The glass on screen, as it rests.
    var modalScreenRect: NSRect { window.convertToScreen(surface.frame) }

    // MARK: Open

    /// Shows `clip`, grown out of `card` (its frame on screen) when the card is in view.
    func show(_ clip: Clip, from card: NSRect?) {
        guard let screen = controller.screen ?? NSScreen.main else { return }
        imageTask?.cancel()
        clipID = clip.id
        pressed = nil
        model.reset(clip, now: controller.model.now, theme: controller.model.theme)
        surface.material = controller.material
        surface.increaseContrast = controller.model.theme.increaseContrast

        // The window covers the screen, so a click anywhere outside the glass closes the modal
        // instead of landing on a card below it, and the grow from the card is never clipped.
        let vf = screen.visibleFrame
        if window.frame != screen.frame { window.setFrame(screen.frame, display: false) }
        let size = modalSize(for: clip, in: area(in: vf), scale: screen.backingScaleFactor)
        let a = area(in: vf)
        let frameOnScreen = NSRect(x: (a.midX - size.width / 2).rounded(), y: (a.midY - size.height / 2).rounded(),
                                   width: size.width, height: size.height)
        surface.frame = window.convertFromScreen(frameOnScreen)
        layoutContent(for: clip, size: size, scale: screen.backingScaleFactor)

        if let card {
            let c = window.convertFromScreen(card)
            origin = CGPoint(x: c.midX - surface.frame.midX, y: c.midY - surface.frame.midY)
            startScale = min(max(Double(card.width / size.width), 0.5), 0.92)
        } else {
            origin = CGPoint(x: 0, y: -40)
            startScale = 0.94
        }

        let first = phase == .closed
        phase = .open
        if Motion.reduce {
            fx.grow.set(1)
            fx.blur.set(0)
            if first { fx.op.set(0) }
            fx.op.tween(to: 1, ms: 120)
        } else {
            if first {
                fx.grow.set(0)
                fx.op.set(0)
                fx.blur.set(12)
            }
            fx.grow.spring(to: 1, duration: Motion.settle)
            fx.blur.spring(to: 0, duration: Motion.settle)
            fx.op.tween(to: 1, ms: 140, ease: Motion.fadeIn)
        }
        // The from-state is drawn before the window shows, so its first frame starts the grow.
        MotionClock.shared.flush()
        window.ignoresMouseEvents = false
        window.orderFrontRegardless()
        if !DebugFlags.drivesPanel { window.makeKey() }
        if let textView { window.makeFirstResponder(textView) }
        hover(at: window.mouseLocationOutsideOfEventStream)
        controller.trace("preview opened for a \(clip.kind == .text ? "text" : "image") clip")
    }

    /// Where the modal may sit: above the panel when there is room there, else the whole screen.
    private func area(in vf: NSRect) -> NSRect {
        let top = controller.glassScreenRect.maxY
        let above = NSRect(x: vf.minX, y: top, width: vf.width, height: vf.maxY - top)
        return (above.height >= 360 ? above : vf).insetBy(dx: 24, dy: 24)
    }

    private func modalSize(for clip: Clip, in a: NSRect, scale: CGFloat) -> CGSize {
        let maxH = min(a.height, 760)
        switch clip.kind {
        case .text:
            let w = min(720, a.width).rounded()
            let text = clip.plainText ?? ""
            var textH = maxH
            // Measured only when it can fit; a long clip simply takes the full height and scrolls.
            if text.utf16.count < 8000 {
                let bound = PreviewTextView.attributed(text).boundingRect(
                    with: NSSize(width: w - 2 * PreviewTextView.inset.width, height: .greatestFiniteMagnitude),
                    options: [.usesLineFragmentOrigin, .usesFontLeading])
                textH = ceil(bound.height) + 2 * PreviewTextView.inset.height + 2
            }
            let h = min(max(Self.header + textH, 120), maxH).rounded()
            return CGSize(width: w, height: h)
        case .image:
            let pw = CGFloat(clip.pixelWidth ?? 1280), ph = CGFloat(clip.pixelHeight ?? 800)
            let nw = max(pw / scale, 1), nh = max(ph / scale, 1)
            let maxW = min(a.width, 1200) - 2 * Self.pad, maxImgH = maxH - Self.header - Self.pad
            let f = min(1, maxW / nw, maxImgH / nh)
            let iw = (nw * f).rounded(), ih = (nh * f).rounded()
            return CGSize(width: max(iw + 2 * Self.pad, 360), height: max(Self.header + ih + Self.pad, 200))
        }
    }

    private func layoutContent(for clip: Clip, size: CGSize, scale: CGFloat) {
        textScroll?.removeFromSuperview()
        textScroll = nil
        textView = nil
        imageHost?.removeFromSuperview()
        imageHost = nil
        content.frame = NSRect(origin: .zero, size: size)
        headerHost.frame = NSRect(x: 0, y: size.height - Self.header, width: size.width, height: Self.header)
        let body = NSRect(x: 0, y: 0, width: size.width, height: size.height - Self.header)
        switch clip.kind {
        case .text:
            let (scroll, text) = PreviewTextView.make(clip.plainText ?? "", frame: body)
            content.addSubview(scroll)
            textScroll = scroll
            textView = text
        case .image:
            let host = NSHostingView(rootView: PreviewImageView(model: model))
            host.sizingOptions = []
            host.frame = body
            content.addSubview(host)
            imageHost = host
            loadImage(clip, box: body.insetBy(dx: Self.pad, dy: 0).size, scale: scale)
        }
    }

    /// The card's thumbnail at once, then the file decoded at the size it is shown.
    private func loadImage(_ clip: Clip, box: CGSize, scale: CGFloat) {
        if case .image(let img, let alpha) = ThumbnailStore.shared.cached(clip.id) {
            model.image = img
            model.hasAlpha = alpha
        }
        guard let url = clip.imageURL else { return }
        let maxPixel = Int((max(box.width, box.height) * scale).rounded(.up))
        let id = clip.id
        imageTask = Task { [weak self] in
            let decoded = await Task.detached(priority: .userInitiated) { Self.decode(url, maxPixel: maxPixel) }.value
            guard let self, !Task.isCancelled, self.clipID == id, let decoded else { return }
            self.model.image = decoded.image
            self.model.hasAlpha = decoded.alpha
        }
    }

    private struct Decoded: @unchecked Sendable {
        let image: CGImage
        let alpha: Bool
    }

    nonisolated private static func decode(_ url: URL, maxPixel: Int) -> Decoded? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: max(maxPixel, 1),
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let img = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
        let info = img.alphaInfo
        let alpha = !(info == .none || info == .noneSkipFirst || info == .noneSkipLast)
        return Decoded(image: img, alpha: alpha)
    }

    /// `--scene preview-… --shot FILE`: the modal drawn offscreen to a PNG at 2×, with 40 pt
    /// around it (the screen can't be captured without Screen Recording).
    func snapshot(to path: String) {
        let r = surface.frame.insetBy(dx: -40, dy: -40)
        guard let rep = root.bitmapImageRepForCachingDisplay(in: r) else { return }
        root.cacheDisplay(in: r, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
    }

    // MARK: Close

    /// Closes the modal. `returnKeyboard`: the panel takes the keyboard back (Esc, the close
    /// button); false when the panel itself is closing or a paste is on its way.
    func dismiss(returnKeyboard: Bool) {
        guard phase == .open else { return }
        phase = .closing
        imageTask?.cancel()
        window.ignoresMouseEvents = true
        setPressed(nil)
        model.hovered = nil
        NSCursor.arrow.set()
        if returnKeyboard { controller.previewClosed() }
        let gone: () -> Void = { [weak self] in
            guard let self, self.phase == .closing, self.fx.op.v <= 0.001 else { return }
            self.cut()
        }
        if Motion.reduce {
            fx.op.tween(to: 0, ms: 120, done: gone)
        } else {
            fx.grow.tween(to: 0.5, ms: 180, ease: Self.exitEase)
            fx.blur.tween(to: 8, ms: 180, ease: Self.exitEase)
            fx.op.tween(to: 0, ms: 150, ease: Self.exitEase, done: gone)
        }
    }

    /// Ordered out at once, at rest for the next open.
    func cut() {
        guard phase != .closed else { return }
        phase = .closed
        window.orderOut(nil)
        fx.grow.set(1)
        fx.op.set(1)
        fx.blur.set(0)
        textScroll?.removeFromSuperview()
        textScroll = nil
        textView = nil
        imageHost?.removeFromSuperview()
        imageHost = nil
        model.image = nil
        clipID = nil
    }

    /// Another app took the keyboard (⌘Tab, a click in another Space): everything closes.
    private func lostKeyboard() {
        guard phase == .open, !DebugFlags.drivesPanel else { return }
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.phase == .open, !self.window.isKeyWindow else { return }
                self.dismiss(returnKeyboard: false)
                if NSApp.keyWindow !== self.controller.panel {
                    self.controller.close(because: "the preview lost the keyboard to \(self.controller.keyHolder)")
                }
            }
        }
    }

    // MARK: Drawing

    private func render() {
        let p = fx.grow.v
        let s = startScale + (1 - startScale) * p
        let dx = origin.x * (1 - p), dy = origin.y * (1 - p)
        if let layer = surface.layer {
            var t = CardCell.scale(s, about: CGPoint(x: surface.bounds.midX, y: surface.bounds.midY),
                                   anchor: layer.anchorPoint, size: surface.bounds.size)
            if abs(dx) > 0.01 || abs(dy) > 0.01 {
                let flipped = layer.superlayer?.isGeometryFlipped ?? false
                t = CATransform3DConcat(t, CATransform3DMakeTranslation(dx, flipped ? -dy : dy, 0))
            }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            if !CATransform3DEqualToTransform(layer.transform, t) { layer.transform = t }
            CATransaction.commit()
        }
        LayerLook.opacity(surface.layer, fx.op.v)
        LayerLook.blur(content.layer, fx.blur.v)
    }

    // MARK: Input

    private func buttonRects() -> [(PreviewModel.Button, NSRect)] {
        let f = surface.frame
        let y = f.maxY - Self.header / 2 - 14
        let close = NSRect(x: f.maxX - 12 - 28, y: y, width: 28, height: 28)
        let copy = close.offsetBy(dx: -32, dy: 0)
        var rects: [(PreviewModel.Button, NSRect)] = [(.close, close.insetBy(dx: -2, dy: -2)), (.copy, copy.insetBy(dx: -2, dy: -2))]
        if model.canSave { rects.append((.save, copy.offsetBy(dx: -32, dy: 0).insetBy(dx: -2, dy: -2))) }
        return rects
    }

    private func button(at p: NSPoint) -> PreviewModel.Button? {
        buttonRects().first { $0.1.contains(p) }?.0
    }

    private func hover(at p: NSPoint?) {
        guard phase == .open, pressed == nil else { return }
        let b = p.flatMap(button(at:))
        if b != model.hovered {
            model.hovered = b
            if let b, !Motion.reduce { model.look.anim(b.cardButton).pop() }
        }
        // The pointer: an I-beam over the text, an arrow elsewhere (the app is never active, so
        // the text view's own cursor rects don't apply).
        if let p, b == nil, let scroll = textScroll,
           scroll.convert(scroll.bounds, to: nil).contains(p) {
            NSCursor.iBeam.set()
        } else {
            NSCursor.arrow.set()
        }
    }

    private func setPressed(_ b: PreviewModel.Button?) {
        let old = pressed
        pressed = b
        model.pressed = b
        guard !Motion.reduce, old != b else { return }
        if let old { model.look.anim(old.cardButton).spring(to: 1, duration: Motion.quick) }
        if let b { model.look.anim(b.cardButton).tween(to: Motion.dipControl, ms: Motion.dipMs, ease: Motion.popUp) }
    }

    /// Returns true when the event is handled here.
    private func mouse(_ e: NSEvent) -> Bool {
        guard phase == .open else { return true }
        let p = e.locationInWindow
        switch e.type {
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            if !surface.frame.contains(p) {
                dismiss(returnKeyboard: true)
                return true
            }
            if e.type == .leftMouseDown, let b = button(at: p) {
                setPressed(b)
                return true
            }
            return false
        case .leftMouseDragged:
            guard let b = pressed else { return false }
            model.pressed = button(at: p) == b ? b : nil
            return true
        case .leftMouseUp:
            guard let b = pressed else { return false }
            setPressed(nil)
            if button(at: p) == b {
                switch b {
                case .copy: copyAll()
                case .save: saveImage()
                case .close: dismiss(returnKeyboard: true)
                }
            }
            hover(at: p)
            return true
        case .scrollWheel:
            // Outside the glass the wheel does nothing.
            return !surface.frame.contains(p)
        default:
            return false
        }
    }

    /// Returns true when the key is handled here; the rest go to the text view (scrolling, the
    /// arrow keys moving the selection).
    func key(_ e: NSEvent) -> Bool {
        guard phase == .open, let id = clipID else { return true }
        let flags = e.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let cmd = flags.contains(.command), plain = flags.subtracting([.shift, .function, .numericPad, .capsLock]).isEmpty
        let key = e.charactersIgnoringModifiers?.lowercased()
        switch Int(e.keyCode) {
        case kVK_Escape:
            dismiss(returnKeyboard: true)
            return true
        case kVK_Space where plain:
            if !e.isARepeat { dismiss(returnKeyboard: true) }
            return true
        case kVK_Return, kVK_ANSI_KeypadEnter:
            if !e.isARepeat { controller.pasteFromPreview(id) }
            return true
        case kVK_LeftArrow, kVK_RightArrow, kVK_UpArrow, kVK_DownArrow, kVK_PageUp, kVK_PageDown, kVK_Home, kVK_End:
            // Scrolling and moving the selection belong to the text view.
            return !cmd && textView == nil
        default:
            break
        }
        // Anything else typed would only beep in text that can't be edited.
        guard cmd, !flags.contains(.control), !flags.contains(.option) else { return true }
        switch key {
        case "c":
            if let text = selectedText() {
                copySelection(text)
            } else {
                copyAll()
            }
            return true
        case "a":
            textView?.selectAll(nil)
            return true
        case "s":
            if !e.isARepeat { saveImage() }
            return true
        case "w":
            dismiss(returnKeyboard: true)
            return true
        case ",":
            dismiss(returnKeyboard: false)
            controller.openSettings()
            return true
        default:
            return true
        }
    }

    /// The text selected now, if any.
    func selectedText() -> String? {
        guard let tv = textView else { return nil }
        let ns = tv.string as NSString
        let parts = tv.selectedRanges.map(\.rangeValue).filter { $0.length > 0 }.map { ns.substring(with: $0) }
        let s = parts.joined(separator: "\n")
        return s.isEmpty ? nil : s
    }

    /// A part of the text, copied as plain text. It is a new copy, so it is saved as a new clip.
    private func copySelection(_ text: String) {
        if let intercept = controller.copyInterceptor {
            intercept(clipID ?? UUID())
        } else {
            let pb = NSPasteboard.general
            pb.clearContents()
            pb.setString(text, forType: .string)
        }
        confirmCopy(.done)
    }

    /// The whole clip, as the card's copy button copies it.
    private func copyAll() {
        guard let id = clipID else { return }
        controller.copyFromPreview(id)
        confirmCopy(controller.model.marks[id] ?? .done)
    }

    /// An image's file, copied into Downloads. The save button turns into a checkmark inside a
    /// 1.08 pop (a warning sign when it failed), and back after 1.5 s, as copy does.
    func saveImage() {
        guard model.canSave, let id = clipID, let clip = controller.model.clips.first(where: { $0.id == id }) else { return }
        let saved = ImageSaver.save(clip, to: saveFolder)
        controller.trace(saved.map { "preview saved the image to \($0.path)" } ?? "preview could not save the image")
        model.saveMark = saved == nil ? .failed : .done
        if !Motion.reduce { model.look.anim(PreviewModel.Button.save.cardButton).pop() }
        let token = UUID()
        saveToken = token
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.5))
            guard let self, self.saveToken == token else { return }
            self.model.saveMark = nil
        }
    }

    /// The copy button flips to a checkmark inside a 1.08 pop, and back after 1.5 s (hard cuts).
    private func confirmCopy(_ mark: CopyMark) {
        model.mark = mark
        if !Motion.reduce { model.look.copy.pop() }
        let token = UUID()
        markToken = token
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.5))
            guard let self, self.markToken == token else { return }
            self.model.mark = nil
        }
    }
}

// MARK: - Motion

/// The modal's grow (0 at the card, 1 in place), opacity and content blur.
@MainActor
final class PreviewFx: MotionTarget {
    let grow: Anim, op: Anim, blur: Anim
    private let draw: () -> Void

    init(_ draw: @escaping () -> Void) {
        self.draw = draw
        grow = Anim(1, owner: nil, eps: 0.0005)
        op = Anim(1, owner: nil, eps: 0.002)
        blur = Anim(0, owner: nil, eps: 0.05)
        for a in [grow, op, blur] { a.owner = self }
    }

    var busy: Bool { grow.busy || op.busy || blur.busy }
    func render() { draw() }
}

// MARK: - Model and views

@MainActor @Observable
final class PreviewModel {
    enum Button: Sendable {
        case save, copy, close
        /// The card's pop and dip slots: save borrows the eye's, which the modal doesn't show.
        var cardButton: CardButton {
            switch self {
            case .save: .preview
            case .copy: .copy
            case .close: .remove
            }
        }
    }

    var clip: Clip?
    var now = Date()
    var theme = Theme()
    var hovered: Button?
    var pressed: Button?
    var mark: CopyMark?
    var saveMark: CopyMark?
    var image: CGImage?
    var hasAlpha = false
    /// The buttons' pop and dip, as on a card.
    let look = CardLook()
    @ObservationIgnored var onCopy: () -> Void = {}
    @ObservationIgnored var onClose: () -> Void = {}
    @ObservationIgnored var onSave: () -> Void = {}

    /// Only images are saved; text is copied.
    var canSave: Bool { clip?.kind == .image }

    func reset(_ clip: Clip, now: Date, theme: Theme) {
        self.clip = clip
        self.now = now
        self.theme = theme
        hovered = nil
        pressed = nil
        mark = nil
        saveMark = nil
        image = nil
        hasAlpha = false
        look.rest()
    }
}

/// 52 pt: the source app's icon, what the clip is, its size and age; the copy and close buttons.
struct PreviewHeader: View {
    let model: PreviewModel

    var body: some View {
        let theme = model.theme
        ZStack(alignment: .bottom) {
            HStack(spacing: 10) {
                if let clip = model.clip {
                    Image(nsImage: AppIcons.icon(for: clip.sourceBundleID))
                        .resizable()
                        .interpolation(.high)
                        .frame(width: 20, height: 20)
                    Text(clip.kind == .text ? "Text" : "Image")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(theme.label)
                    Text(meta(clip))
                        .font(.system(size: 12))
                        .foregroundStyle(theme.label2)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: 8)
                HStack(spacing: 4) {
                    if model.canSave {
                        CardButtonView(symbol: saveSymbol, help: "Save to Downloads",
                                       hovered: model.hovered == .save, pressed: model.pressed == .save,
                                       focused: false, disabled: false, theme: theme, look: model.look, button: .preview)
                            .accessibilityAddTraits(.isButton)
                            .accessibilityAction { model.onSave() }
                    }
                    CardButtonView(symbol: copySymbol, help: "Copy",
                                   hovered: model.hovered == .copy, pressed: model.pressed == .copy,
                                   focused: false, disabled: false, theme: theme, look: model.look, button: .copy)
                        .accessibilityAddTraits(.isButton)
                        .accessibilityAction { model.onCopy() }
                    CardButtonView(symbol: "xmark", help: "Close",
                                   hovered: model.hovered == .close, pressed: model.pressed == .close,
                                   focused: false, disabled: false, theme: theme, look: model.look, button: .remove)
                        .accessibilityAddTraits(.isButton)
                        .accessibilityAction { model.onClose() }
                }
            }
            .padding(.leading, 16)
            .padding(.trailing, 12)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            Rectangle()
                .fill(Color(nsColor: Palette.cardHair))
                .frame(height: 0.5)
        }
    }

    private var copySymbol: String {
        switch model.mark {
        case .done: "checkmark"
        case .failed: "exclamationmark.triangle"
        case nil: "doc.on.doc"
        }
    }

    private var saveSymbol: String {
        switch model.saveMark {
        case .done: "checkmark"
        case .failed: "exclamationmark.triangle"
        case nil: "square.and.arrow.down"
        }
    }

    /// "1,284 characters · Safari · 2 min" or "1920 × 1080 · Preview · Yesterday".
    private func meta(_ clip: Clip) -> String {
        var parts: [String] = []
        switch clip.kind {
        case .text: parts.append(ClipText.characters(clip.characterCount))
        case .image:
            if let w = clip.pixelWidth, let h = clip.pixelHeight { parts.append(ClipText.dimensions(w, h)) }
        }
        if let app = clip.sourceAppName { parts.append(app) }
        parts.append(ClipText.time(clip.createdAt, now: model.now))
        return parts.joined(separator: " · ")
    }
}

/// The picture, as large as fits, on a checkerboard when it has transparency.
struct PreviewImageView: View {
    let model: PreviewModel

    var body: some View {
        let theme = model.theme
        ZStack {
            if let img = model.image {
                Image(decorative: img, scale: 1)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFit()
                    .background {
                        if model.hasAlpha { Checkerboard(a: theme.checkA, b: theme.checkB) }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            } else {
                RoundedRectangle(cornerRadius: 8, style: .continuous).fill(theme.loadFill)
            }
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 16)
        .padding(.top, 0)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement()
        .accessibilityLabel(model.clip.map { ClipText.spoken($0, now: model.now, missing: false) } ?? "Image")
    }
}

/// The text: selectable, never editable.
final class PreviewTextView: NSTextView {
    static let inset = NSSize(width: 20, height: 14)
    static let font = NSFont.systemFont(ofSize: 14)

    static func attributed(_ s: String) -> NSAttributedString {
        let para = NSMutableParagraphStyle()
        para.lineSpacing = 4
        return NSAttributedString(string: s, attributes: [
            .font: font, .foregroundColor: Palette.label, .paragraphStyle: para,
        ])
    }

    static func make(_ s: String, frame: NSRect) -> (NSScrollView, PreviewTextView) {
        let scroll = NSScrollView(frame: frame)
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = false
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.borderType = .noBorder
        scroll.autoresizingMask = [.width, .height]
        let tv = PreviewTextView(frame: NSRect(origin: .zero, size: frame.size))
        tv.isEditable = false
        tv.isSelectable = true
        tv.isRichText = false
        tv.importsGraphics = false
        tv.drawsBackground = false
        tv.textContainerInset = inset
        tv.textContainer?.lineFragmentPadding = 0
        tv.textContainer?.widthTracksTextView = true
        tv.isVerticallyResizable = true
        tv.isHorizontallyResizable = false
        tv.autoresizingMask = [.width]
        tv.minSize = NSSize(width: 0, height: frame.height)
        tv.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        tv.usesFindBar = false
        tv.isAutomaticLinkDetectionEnabled = false
        // The app is never active, so the system would draw the selection grey; the accent shows it plainly.
        tv.selectedTextAttributes = [.backgroundColor: NSColor.controlAccentColor.withAlphaComponent(0.32)]
        tv.textStorage?.setAttributedString(attributed(s))
        tv.setAccessibilityLabel("Clip text")
        scroll.documentView = tv
        return (scroll, tv)
    }

    // Only plain-text copy, handled by the modal, so the clip's own formatting never leaks in.
    override func menu(for event: NSEvent) -> NSMenu? { nil }
}

/// The content inside the glass.
final class PreviewContentView: NSView {
    override var isFlipped: Bool { false }
}

/// Covers the screen: reports the pointer from anywhere, and takes clicks outside the glass so
/// they close the modal rather than reach the panel below.
final class PreviewRootView: NSView {
    var onMouseMoved: ((NSPoint) -> Void)?
    var onMouseExited: (() -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        // Not quite clear, or the window server would send the clicks through to the windows below.
        layer?.backgroundColor = NSColor(white: 0, alpha: 0.004).cgColor
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas { removeTrackingArea(area) }
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }

    override func mouseMoved(with event: NSEvent) { onMouseMoved?(event.locationInWindow) }
    override func mouseEntered(with event: NSEvent) { onMouseMoved?(event.locationInWindow) }
    override func mouseExited(with event: NSEvent) { onMouseExited?() }
    override func mouseDown(with event: NSEvent) {}
}

/// The modal's window: borderless, above the panel, takes the keyboard without making the app
/// active (the app you were in stays in front).
final class PreviewWindow: NSPanel {
    var onKey: ((NSEvent) -> Bool)?
    var onMouse: ((NSEvent) -> Bool)?
    var onResignKey: (() -> Void)?

    init() {
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isFloatingPanel = true
        level = .screenSaver
        collectionBehavior = [.canJoinAllSpaces, .canJoinAllApplications, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        hidesOnDeactivate = false
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        animationBehavior = .none
        isReleasedWhenClosed = false
        becomesKeyOnlyIfNeeded = false
        title = "Preview"
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func sendEvent(_ event: NSEvent) {
        switch event.type {
        case .keyDown:
            if onKey?(event) == true { return }
        case .leftMouseDown, .leftMouseDragged, .leftMouseUp, .rightMouseDown, .otherMouseDown, .scrollWheel:
            if onMouse?(event) == true { return }
        default:
            break
        }
        super.sendEvent(event)
    }

    override func resignKey() {
        super.resignKey()
        onResignKey?()
    }

    // Esc is handled by the modal.
    override func cancelOperation(_ sender: Any?) {}
}
