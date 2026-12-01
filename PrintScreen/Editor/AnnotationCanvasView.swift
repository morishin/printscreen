import AppKit
import SwiftUI

struct AnnotationCanvas: NSViewRepresentable {
    let model: EditorModel

    func makeNSView(context: Context) -> AnnotationCanvasView {
        let view = AnnotationCanvasView(model: model)
        model.canvasNeedsDisplay = { [weak view] in view?.refresh() }
        model.finishTextEditing = { [weak view] in view?.commitText() }
        model.colorDidChange = { [weak view] in view?.setEditingTextColor($0) }
        return view
    }

    func updateNSView(_ nsView: AnnotationCanvasView, context: Context) {
        _ = model.tool
        nsView.window?.invalidateCursorRects(for: nsView)
        nsView.refresh()
    }
}

/// 画像と注釈を描き、マウス操作で注釈を作る。
final class AnnotationCanvasView: NSView, NSTextFieldDelegate {
    private let model: EditorModel
    /// ドラッグ中の図形
    private var draft: Annotation?
    private var dragStart: CGPoint?
    private var moveOrigin: CGPoint?
    private var movingOriginal: Annotation?
    private var textField: NSTextField?
    /// 編集中のテキスト注釈（既存のものを編集しているとき）
    private var editingTextID: UUID?
    private var editingTextOrigin: CGPoint = .zero
    /// 入力中の文字に縁取りをつけるか。確定したときに反映する。
    private var editingTextOutlined = true
    /// 文字の縁取りを切り替えるボタン。入力中もフォーカスを奪わないようにサブビューにする。
    private let outlineButton = TextOutlineButton()
    /// 選択中の文字の四隅に出す、大きさを変えるハンドル。
    private var resizeHandles: [ResizeHandle] = []
    /// 大きさを変え始めたときの文字
    private var resizingOriginal: Annotation?
    private var didCheckpointForResize = false

    init(model: EditorModel) {
        self.model = model
        super.init(frame: .zero)
        outlineButton.isHidden = true
        outlineButton.onToggle = { [weak self] in self?.toggleTextOutline() }
        addSubview(outlineButton)
        for corner in ResizeHandle.Corner.allCases {
            let handle = ResizeHandle(corner: corner)
            handle.isHidden = true
            handle.onDrag = { [weak self] phase, event in self?.resizeText(from: corner, phase: phase, event: event) }
            addSubview(handle)
            resizeHandles.append(handle)
        }
    }

    func refresh() {
        needsDisplay = true
        updateOverlays()
        updateHoverCursorAtMouse()
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        // 開いた直後から Esc やツールのキーを受け取る
        window?.makeFirstResponder(self)
    }

    // MARK: 座標変換

    /// 画像を表示する領域（アスペクト比を保って中央に配置）
    private var imageRect: CGRect {
        let size = model.imageSize
        let inset = bounds.insetBy(dx: 12, dy: 12)
        let scale = min(inset.width / size.width, inset.height / size.height, 1 / model.pixelScale * 1)
        let w = size.width * scale, h = size.height * scale
        return CGRect(x: bounds.midX - w / 2, y: bounds.midY - h / 2, width: w, height: h)
    }

    /// 表示上の 1 ポイントが画像の何ピクセルか
    private var viewScale: CGFloat { imageRect.width / model.imageSize.width }

    private func toImage(_ p: CGPoint) -> CGPoint {
        let r = imageRect
        return CGPoint(x: (p.x - r.minX) / viewScale, y: (p.y - r.minY) / viewScale)
    }

    private func toView(_ p: CGPoint) -> CGPoint {
        let r = imageRect
        return CGPoint(x: r.minX + p.x * viewScale, y: r.minY + p.y * viewScale)
    }

    private func clampToImage(_ p: CGPoint) -> CGPoint {
        CGPoint(x: min(max(0, p.x), model.imageSize.width), y: min(max(0, p.y), model.imageSize.height))
    }

    // MARK: 描画

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let r = imageRect

        // 影
        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: 2), blur: 10, color: NSColor.black.withAlphaComponent(0.35).cgColor)
        ctx.setFillColor(NSColor.white.cgColor)
        ctx.fill(r)
        ctx.restoreGState()

        ctx.saveGState()
        ctx.clip(to: r)
        ctx.translateBy(x: r.minX, y: r.minY)
        ctx.scaleBy(x: viewScale, y: viewScale)
        ctx.interpolationQuality = .high
        AnnotationRenderer.drawImage(model.image, in: ctx, rect: CGRect(origin: .zero, size: model.imageSize))
        for a in model.annotations where a.id != editingTextID {
            AnnotationRenderer.draw(a, in: ctx, imageSize: model.imageSize, mosaicImage: model.mosaicImage)
        }
        if let draft {
            AnnotationRenderer.draw(draft, in: ctx, imageSize: model.imageSize, mosaicImage: model.mosaicImage)
            if case .mosaic(let rect) = draft.shape {
                ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.8).cgColor)
                ctx.setLineWidth(1 / viewScale)
                ctx.setLineDash(phase: 0, lengths: [4 / viewScale, 4 / viewScale])
                ctx.stroke(rect.standardized)
            }
        }
        ctx.restoreGState()

        drawEditingText()

        // 選択枠
        if let viewRect = selectionViewRect {
            ctx.saveGState()
            ctx.setStrokeColor(overlayColor.cgColor)
            ctx.setLineWidth(1.5)
            ctx.setLineDash(phase: 0, lengths: [5, 3])
            ctx.stroke(viewRect)
            ctx.restoreGState()
        }
    }

    /// 入力中の文字の縁取りと点線の枠。文字そのものは入力欄が描く。
    private func drawEditingText() {
        guard let field = textField else { return }
        if let editor = field.currentEditor() as? NSTextView, let container = editor.textContainer {
            // 入力欄の文字と重なるように、入力欄の中で文字が始まる位置に描く
            let start = CGPoint(x: editor.textContainerOrigin.x + container.lineFragmentPadding,
                                y: editor.textContainerOrigin.y)
            let origin = convert(start, from: editor)
            if editor.string.isEmpty {
                placeholder.draw(at: origin)
            }
        }
        if editingTextOutlined, let editor = field.currentEditor() as? NSTextView,
           let container = editor.textContainer {
            let start = CGPoint(x: editor.textContainerOrigin.x + container.lineFragmentPadding,
                                y: editor.textContainerOrigin.y)
            let origin = convert(start, from: editor)
            let attributes = Annotation.textOutlineAttributes(fontSize: textFontSize * viewScale,
                                                              color: editingTextColor)
            NSAttributedString(string: editor.string, attributes: attributes).draw(at: origin)
        }
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.saveGState()
        ctx.setStrokeColor(overlayColor.cgColor)
        ctx.setLineWidth(1.5)
        ctx.setLineDash(phase: 0, lengths: [5, 3])
        ctx.stroke(editingTextRect.insetBy(dx: -5, dy: -5))
        ctx.restoreGState()
    }

    /// 選択枠、ハンドル、縁取りボタンの色。選択中か入力中のものの色にする。
    private var overlayColor: NSColor {
        if textField != nil { return editingTextColor }
        return selectedAnnotation?.color ?? .controlAccentColor
    }

    /// 入力中の文字の色を変える。入力欄の設定を変えると入力が終わることがあるので、入力欄の中の文字だけを変える。
    func setEditingTextColor(_ color: NSColor) {
        guard textField != nil else { return }
        editingTextColor = color
        if let editor = textField?.currentEditor() as? NSTextView {
            editor.textColor = color
            editor.typingAttributes[.foregroundColor] = color
        }
        refresh()
    }

    private var selectedAnnotation: Annotation? {
        guard let id = model.selectedID else { return nil }
        return model.annotations.first { $0.id == id }
    }

    /// 選択枠（ビュー座標）。
    private var selectionViewRect: CGRect? {
        guard let a = selectedAnnotation else { return nil }
        let b = a.bounds.standardized
        return CGRect(origin: toView(b.origin), size: CGSize(width: b.width * viewScale, height: b.height * viewScale))
            .insetBy(dx: -5, dy: -5)
    }

    /// 縁取り切り替えボタンの位置。選択中か入力中の文字の上に出し、上に余裕がなければ下に出す。
    private var textOutlineButtonRect: CGRect? {
        let frame: CGRect
        if textField != nil {
            frame = editingTextRect.insetBy(dx: -5, dy: -5)
        } else if let a = selectedAnnotation, case .text = a.shape, let rect = selectionViewRect {
            frame = rect
        } else {
            return nil
        }
        let size: CGFloat = 24
        let y = frame.minY - size - 6 >= bounds.minY + 2 ? frame.minY - size - 6 : frame.maxY + 6
        return CGRect(x: frame.midX - size / 2, y: y, width: size, height: size)
    }

    private func updateOverlays() {
        updateResizeHandles()
        guard let rect = textOutlineButtonRect else {
            outlineButton.isHidden = true
            return
        }
        outlineButton.frame = rect
        outlineButton.color = overlayColor
        outlineButton.isOn = textField != nil ? editingTextOutlined : (selectedAnnotation?.textOutlined ?? true)
        outlineButton.isHidden = false
    }

    private func updateResizeHandles() {
        guard textField == nil, let a = selectedAnnotation, case .text = a.shape, let frame = selectionViewRect else {
            resizeHandles.forEach { $0.isHidden = true }
            return
        }
        let size: CGFloat = 10
        for handle in resizeHandles {
            let x = handle.corner.isRight ? frame.maxX : frame.minX
            let y = handle.corner.isBottom ? frame.maxY : frame.minY
            handle.frame = CGRect(x: x - size / 2, y: y - size / 2, width: size, height: size)
            handle.color = overlayColor
            handle.isHidden = false
        }
    }

    /// 四隅のハンドルのドラッグで文字の大きさを無段階に変える。反対側の角は動かさない。
    private func resizeText(from corner: ResizeHandle.Corner, phase: ResizeHandle.Phase, event: NSEvent) {
        switch phase {
        case .began:
            resizingOriginal = selectedAnnotation
            didCheckpointForResize = false
        case .ended:
            resizingOriginal = nil
        case .changed:
            guard let original = resizingOriginal,
                  case .text(_, let string, let fontSize) = original.shape else { return }
            let b = original.bounds.standardized
            guard b.width > 0, b.height > 0 else { return }
            let anchor = CGPoint(x: corner.isRight ? b.minX : b.maxX, y: corner.isBottom ? b.minY : b.maxY)
            let dragged = CGPoint(x: corner.isRight ? b.maxX : b.minX, y: corner.isBottom ? b.maxY : b.minY)
            // ドラッグした点を対角線に投影して倍率を出す
            let p = toImage(convert(event.locationInWindow, from: nil))
            let d = CGPoint(x: dragged.x - anchor.x, y: dragged.y - anchor.y)
            let scale = ((p.x - anchor.x) * d.x + (p.y - anchor.y) * d.y) / (d.x * d.x + d.y * d.y)
            let newFontSize = max(fontSize * scale, 8 * model.pixelScale)
            var resized = original
            resized.shape = .text(origin: .zero, string: string, fontSize: newFontSize)
            let size = resized.bounds.size
            let origin = CGPoint(x: corner.isRight ? anchor.x : anchor.x - size.width,
                                 y: corner.isBottom ? anchor.y : anchor.y - size.height)
            if !didCheckpointForResize {
                model.checkpoint()
                didCheckpointForResize = true
            }
            model.update(original.id) { $0.shape = .text(origin: origin, string: string, fontSize: newFontSize) }
        }
    }

    private func toggleTextOutline() {
        if textField != nil {
            editingTextOutlined.toggle()
            model.textOutlined = editingTextOutlined
            repositionTextField()
            needsDisplay = true
        } else {
            model.toggleSelectedTextOutline()
        }
    }

    private var toolCursor: NSCursor {
        switch model.tool {
        case .select: .arrow
        case .text: .iBeam
        default: .crosshair
        }
    }

    override func resetCursorRects() {
        addCursorRect(imageRect, cursor: toolCursor)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect],
                                       owner: self))
    }

    override func mouseMoved(with event: NSEvent) {
        updateHoverCursor(at: convert(event.locationInWindow, from: nil))
    }

    /// ドラッグで動かせるものの上では移動のカーソルにする。
    private func updateHoverCursor(at viewPoint: CGPoint) {
        // 入力欄やハンドルなど、上に重なったビューのカーソルはそのままにする
        guard let superview, hitTest(convert(viewPoint, to: superview)) === self,
              imageRect.contains(viewPoint), moveOrigin == nil, dragStart == nil else { return }
        (isDraggable(at: toImage(viewPoint)) ? NSCursor.openHand : toolCursor).set()
    }

    private func isDraggable(at p: CGPoint) -> Bool {
        guard let hit = model.annotation(at: p) else { return false }
        switch model.tool {
        case .select: return true
        case .text: if case .text = hit.shape { return true } else { return false }
        default: return false
        }
    }

    private func updateHoverCursorAtMouse() {
        guard let window else { return }
        updateHoverCursor(at: convert(window.mouseLocationOutsideOfEventStream, from: nil))
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        repositionTextField()
        updateOverlays()
        window?.invalidateCursorRects(for: self)
    }

    // MARK: マウス

    override func mouseDown(with event: NSEvent) {
        let viewPoint = convert(event.locationInWindow, from: nil)
        let p = toImage(viewPoint)

        if textField != nil {
            commitText()
            if model.tool == .text { return }
        }

        switch model.tool {
        case .select:
            if let hit = model.annotation(at: p) {
                let wasSelected = model.selectedID == hit.id
                model.selectedID = hit.id
                if event.clickCount == 2, case .text = hit.shape {
                    beginEditingText(hit)
                    return
                }
                moveOrigin = p
                movingOriginal = hit
                // 選択中の文字は、ドラッグしなければクリックで編集する
                if wasSelected, case .text = hit.shape { pendingTextEditID = hit.id }
            } else {
                model.selectedID = nil
            }
        case .text:
            // 既存の文字はドラッグで移動し、ドラッグしなければクリックで編集する
            if let hit = model.annotation(at: p), case .text = hit.shape {
                model.selectedID = hit.id
                moveOrigin = p
                movingOriginal = hit
                pendingTextEditID = hit.id
            } else if imageRect.contains(viewPoint) {
                beginNewText(at: p)
                return // 下でフォーカスを戻すと入力欄が閉じてしまう
            }
        default:
            guard imageRect.contains(viewPoint) else { return }
            let start = clampToImage(p)
            dragStart = start
            draft = makeShape(from: start, to: start)
        }
        window?.makeFirstResponder(self)
    }

    override func mouseDragged(with event: NSEvent) {
        let p = toImage(convert(event.locationInWindow, from: nil))
        if let moveOrigin, let movingOriginal {
            if pendingTextEditID != nil {
                // 少し動いただけならクリックとみなす
                guard hypot(p.x - moveOrigin.x, p.y - moveOrigin.y) * viewScale >= 3 else { return }
                pendingTextEditID = nil
            }
            NSCursor.closedHand.set()
            if model.selectedID == movingOriginal.id, self.movingOriginal != nil {
                let moved = movingOriginal.offsetBy(dx: p.x - moveOrigin.x, dy: p.y - moveOrigin.y)
                if !didCheckpointForMove {
                    model.checkpoint()
                    didCheckpointForMove = true
                }
                model.update(movingOriginal.id) { $0 = moved }
            }
            return
        }
        guard let dragStart else { return }
        var end = clampToImage(p)
        if event.modifierFlags.contains(.shift) { end = constrain(from: dragStart, to: end) }
        if case .pen(let pts) = draft?.shape {
            draft?.shape = .pen(pts + [end])
        } else {
            draft = makeShape(from: dragStart, to: end, id: draft?.id)
        }
        needsDisplay = true
    }

    private var didCheckpointForMove = false
    /// ドラッグせずに離したら編集を始める文字
    private var pendingTextEditID: UUID?

    override func mouseUp(with event: NSEvent) {
        defer {
            dragStart = nil
            draft = nil
            moveOrigin = nil
            movingOriginal = nil
            didCheckpointForMove = false
            pendingTextEditID = nil
            needsDisplay = true
            updateHoverCursor(at: convert(event.locationInWindow, from: nil))
        }
        if let id = pendingTextEditID, let annotation = model.annotations.first(where: { $0.id == id }) {
            beginEditingText(annotation)
            return
        }
        guard let draft else { return }
        if isMeaningful(draft) { model.add(draft) }
    }

    override func keyDown(with event: NSEvent) {
        switch Int(event.keyCode) {
        case 51, 117: // delete, forward delete
            model.deleteSelection()
        case 53: // esc
            model.handleEscape()
        case 36, 76: // return, enter
            // 選択中の文字を編集する
            if let a = selectedAnnotation, case .text = a.shape {
                beginEditingText(a)
            } else {
                super.keyDown(with: event)
            }
        default:
            // 修飾キーなしの 1 文字でツールを切り替える
            if event.modifierFlags.intersection([.command, .control, .option]).isEmpty,
               let chars = event.charactersIgnoringModifiers?.lowercased(),
               let tool = EditorTool.allCases.first(where: { $0.key == chars }) {
                model.tool = tool
            } else {
                super.keyDown(with: event)
            }
        }
    }

    // MARK: 図形

    private func makeShape(from a: CGPoint, to b: CGPoint, id: UUID? = nil) -> Annotation {
        let rect = CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(a.x - b.x), height: abs(a.y - b.y))
        let shape: Annotation.Shape = switch model.tool {
        case .arrow: .arrow(a, b)
        case .line: .line(a, b)
        case .rect: .rect(rect)
        case .ellipse: .ellipse(rect)
        case .fill: .fill(rect)
        case .mosaic: .mosaic(rect)
        case .pen: .pen([a, b])
        case .select, .text: .line(a, b)
        }
        var annotation = Annotation(shape: shape, color: model.color, lineWidth: model.currentLineWidth,
                                    isDashed: model.lineStyle == .dashed, cornerRadius: model.currentCornerRadius)
        if let id { annotation.id = id }
        return annotation
    }

    /// Shift を押しながらのとき、線は 45 度刻み、四角は正方形にする。
    private func constrain(from a: CGPoint, to b: CGPoint) -> CGPoint {
        let dx = b.x - a.x, dy = b.y - a.y
        switch model.tool {
        case .arrow, .line:
            let angle = (atan2(dy, dx) / (.pi / 4)).rounded() * (.pi / 4)
            let len = hypot(dx, dy)
            return CGPoint(x: a.x + cos(angle) * len, y: a.y + sin(angle) * len)
        case .rect, .ellipse, .fill, .mosaic:
            let side = max(abs(dx), abs(dy))
            return CGPoint(x: a.x + (dx < 0 ? -side : side), y: a.y + (dy < 0 ? -side : side))
        default:
            return b
        }
    }

    private func isMeaningful(_ a: Annotation) -> Bool {
        let minSize = 3 * model.pixelScale
        switch a.shape {
        case .pen(let pts): return pts.count > 1
        case .arrow(let p, let q), .line(let p, let q): return hypot(p.x - q.x, p.y - q.y) > minSize
        default: return a.bounds.width > minSize || a.bounds.height > minSize
        }
    }

    // MARK: 文字入力

    private func beginNewText(at p: CGPoint) {
        editingTextID = nil
        editingTextOrigin = p
        editingTextOutlined = model.textOutlined
        showTextField(string: "", fontSize: model.currentFontSize, color: model.color)
    }

    private func beginEditingText(_ annotation: Annotation) {
        guard case .text(let origin, let string, let fontSize) = annotation.shape else { return }
        editingTextID = annotation.id
        editingTextOrigin = origin
        editingTextOutlined = annotation.textOutlined
        showTextField(string: string, fontSize: fontSize, color: annotation.color)
        needsDisplay = true
    }

    private func showTextField(string: String, fontSize: CGFloat, color: NSColor) {
        model.selectedID = nil
        let field = NSTextField(string: string)
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.isEditable = true
        field.usesSingleLineMode = false
        field.cell?.wraps = false
        field.cell?.isScrollable = true
        field.font = NSFont.systemFont(ofSize: fontSize * viewScale, weight: .bold)
        field.textColor = color
        editingTextColor = color
        field.delegate = self
        addSubview(field)
        textField = field
        model.isEditingText = true
        textFontSize = fontSize
        repositionTextField()
        window?.makeFirstResponder(field)
        // 入力欄に入ってから、点線の枠に合わせてボタンを置き直す
        refresh()
    }

    private var textFontSize: CGFloat = 0
    /// 入力中の文字の色。確定したときに反映する。
    private var editingTextColor: NSColor = .controlAccentColor
    private static let placeholderText = String(localized: "Enter text")

    /// 未入力のときに出す案内。入力する文字と同じ色と縁取りにして、背景に埋もれないようにする。
    /// 入力欄の placeholder を入力中に変えると入力が終わってしまうので、キャンバスに描く。
    private var placeholder: NSAttributedString {
        let color = editingTextColor
        var attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: textFontSize * viewScale, weight: .bold),
            .foregroundColor: color.withAlphaComponent(0.6),
        ]
        if editingTextOutlined {
            attributes[.strokeColor] = (color.isLight ? NSColor.black : NSColor.white).withAlphaComponent(0.6)
            attributes[.strokeWidth] = -3 // 負の値は塗りと線の両方
        }
        return NSAttributedString(string: Self.placeholderText, attributes: attributes)
    }
    /// 入力中の文字の範囲（ビュー座標）。点線の枠とボタンをこれに合わせる。
    /// 入力欄が実際に文字を並べた範囲を使い、表示とずれないようにする。
    private var editingTextRect: CGRect {
        guard let field = textField else { return .zero }
        guard let editor = field.currentEditor() as? NSTextView,
              let layoutManager = editor.layoutManager, let container = editor.textContainer else {
            return field.frame
        }
        layoutManager.ensureLayout(for: container)
        var used = layoutManager.usedRect(for: container)
        used.origin.x += editor.textContainerOrigin.x
        used.origin.y += editor.textContainerOrigin.y
        // 未入力のときは「文字を入力」の大きさまで広げる
        if editor.string.isEmpty {
            used.origin.x = editor.textContainerOrigin.x + container.lineFragmentPadding
            used.size = placeholder.size()
        }
        return convert(used, from: editor)
    }

    private func repositionTextField() {
        guard let field = textField else { return }
        let font = NSFont.systemFont(ofSize: textFontSize * viewScale, weight: .bold)
        field.font = font
        // 入力中は stringValue が古いことがあるので、入力欄の中の文字で大きさを測る
        let editor = field.currentEditor() as? NSTextView
        let text = editor?.string ?? field.stringValue
        let measured = NSAttributedString(string: text.isEmpty ? Self.placeholderText : text,
                                          attributes: [.font: font])
            .boundingRect(with: CGSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude),
                          options: [.usesLineFragmentOrigin, .usesFontLeading]).size
        // 次の 1 文字が入る余裕を持たせて、入力欄の中で横にスクロールしないようにする
        let width = ceil(measured.width) + 4 + font.pointSize
        let height = ceil(max(measured.height, font.ascender - font.descender + font.leading)) + 2
        let origin = toView(editingTextOrigin)
        field.frame = CGRect(x: origin.x - 2, y: origin.y, width: width, height: height)
        (editor?.superview as? NSClipView)?.scroll(to: .zero)
        updateOverlays()
    }

    func controlTextDidChange(_ obj: Notification) {
        repositionTextField()
        needsDisplay = true
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        if selector == #selector(NSResponder.insertNewline(_:)) {
            // Return で確定、Shift+Return で改行
            if NSApp.currentEvent?.modifierFlags.contains(.shift) == true {
                textView.insertNewlineIgnoringFieldEditor(nil)
                return true
            }
            commitText()
            return true
        }
        if selector == #selector(NSResponder.cancelOperation(_:)) {
            commitText()
            model.tool = .select
            return true
        }
        return false
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        commitText()
    }

    func commitText() {
        guard let field = textField else { return }
        textField = nil
        model.isEditingText = false
        let string = field.stringValue
        field.delegate = nil
        field.removeFromSuperview()
        if let id = editingTextID {
            model.checkpoint()
            if string.isEmpty {
                model.annotations.removeAll { $0.id == id }
            } else {
                let fontSize = textFontSize
                let origin = editingTextOrigin
                let outlined = editingTextOutlined
                let color = editingTextColor
                model.update(id) {
                    $0.shape = .text(origin: origin, string: string, fontSize: fontSize)
                    $0.color = color
                    $0.textOutlined = outlined
                }
                model.selectedID = id
            }
        } else if !string.isEmpty {
            let annotation = Annotation(shape: .text(origin: editingTextOrigin, string: string, fontSize: textFontSize),
                                        color: model.color, lineWidth: model.currentLineWidth,
                                        textOutlined: editingTextOutlined)
            model.add(annotation)
            // 確定したら選択して、縁取りのボタンを出す
            model.selectedID = annotation.id
        }
        editingTextID = nil
        window?.makeFirstResponder(self)
        refresh()
    }
}

/// 選択中の文字の角に出す、大きさを変えるハンドル。フォーカスを奪わない。
private final class ResizeHandle: NSView {
    enum Corner: CaseIterable {
        case topLeft, topRight, bottomLeft, bottomRight
        var isRight: Bool { self == .topRight || self == .bottomRight }
        var isBottom: Bool { self == .bottomLeft || self == .bottomRight }
        var cursorPosition: NSCursor.FrameResizePosition {
            switch self {
            case .topLeft: .topLeft
            case .topRight: .topRight
            case .bottomLeft: .bottomLeft
            case .bottomRight: .bottomRight
            }
        }
    }
    enum Phase { case began, changed, ended }

    let corner: Corner
    var color: NSColor = .controlAccentColor { didSet { needsDisplay = true } }
    var onDrag: ((Phase, NSEvent) -> Void)?

    init(corner: Corner) {
        self.corner = corner
        super.init(frame: .zero)
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) { onDrag?(.began, event) }
    override func mouseDragged(with event: NSEvent) { onDrag?(.changed, event) }
    override func mouseUp(with event: NSEvent) { onDrag?(.ended, event) }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .frameResize(position: corner.cursorPosition, directions: .all))
    }

    override func draw(_ dirtyRect: NSRect) {
        let path = NSBezierPath(rect: bounds.insetBy(dx: 1, dy: 1))
        NSColor.white.setFill()
        path.fill()
        color.setStroke()
        path.lineWidth = 1.5
        path.stroke()
    }
}

/// 文字の縁取りを切り替える丸いボタン。押してもフォーカスを奪わないので、入力中の文字は確定しない。
private final class TextOutlineButton: NSView {
    var isOn = true { didSet { needsDisplay = true } }
    var color: NSColor = .controlAccentColor { didSet { needsDisplay = true } }
    var onToggle: (() -> Void)?

    override var acceptsFirstResponder: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        onToggle?()
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .arrow)
    }

    override func draw(_ dirtyRect: NSRect) {
        let rect = bounds
        let circle = NSBezierPath(ovalIn: rect.insetBy(dx: 1, dy: 1))
        // 白などの明るい色でも見えるように、文字と下地の色を選ぶ
        let contrast: NSColor = color.isLight ? .black : .white
        (isOn ? color : contrast).setFill()
        circle.fill()
        (color.isLight ? NSColor.black : color).setStroke()
        circle.lineWidth = 1.5
        circle.stroke()
        let label = NSAttributedString(string: "a", attributes: [
            .font: NSFont.systemFont(ofSize: 15, weight: .bold),
            .foregroundColor: isOn ? contrast : color,
        ])
        let size = label.size()
        // 親と同じく上下を反転した座標で描く
        label.draw(at: CGPoint(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2 - 1))
    }

    override var isFlipped: Bool { true }
}
