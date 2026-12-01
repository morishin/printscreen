import AppKit
import Observation

@Observable
final class EditorModel {
    let image: CGImage
    /// 1 ポイントあたりのピクセル数（Retina なら 2）
    let pixelScale: CGFloat
    @ObservationIgnored let mosaicImage: CGImage?

    var annotations: [Annotation] = [] { didSet { canvasNeedsDisplay?() } }
    var selectedID: UUID? { didSet { canvasNeedsDisplay?() } }
    /// 最後に使った描画ツールを次のエディタに引き継ぐ。選択ツールは覚えない。
    var tool: EditorTool = EditorModel.savedTool {
        didSet {
            if tool != .select {
                selectedID = nil
                UserDefaults.standard.set(tool.rawValue, forKey: Self.toolKey)
            }
        }
    }
    /// 最後に使った色を次のエディタに引き継ぐ。
    var color: NSColor = EditorModel.savedColor {
        didSet {
            if let item = PaletteColor.all.first(where: { $0.color == color }) {
                UserDefaults.standard.set(item.hex, forKey: Self.colorKey)
            }
            applyToSelection { $0.color = color }
            colorDidChange?(color)
        }
    }
    /// 最後に使った線の種類を次のエディタに引き継ぐ。
    var lineStyle: LineStyle = EditorModel.savedLineStyle {
        didSet {
            UserDefaults.standard.set(lineStyle.rawValue, forKey: Self.lineStyleKey)
            let dashed = lineStyle == .dashed
            applyToSelection { a in
                if case .text = a.shape { return }
                a.isDashed = dashed
            }
        }
    }
    /// 最後に使った角の丸みを次のエディタに引き継ぐ。
    var cornerStyle: CornerStyle = EditorModel.savedCornerStyle {
        didSet {
            UserDefaults.standard.set(cornerStyle.rawValue, forKey: Self.cornerStyleKey)
            let radius = currentCornerRadius
            applyToSelection { a in
                switch a.shape {
                case .rect, .fill: a.cornerRadius = radius
                default: break
                }
            }
        }
    }
    /// 次に入力する文字に縁取りをつけるか。最後に切り替えた状態を次のエディタにも引き継ぐ。
    @ObservationIgnored var textOutlined = UserDefaults.standard.object(forKey: EditorModel.textOutlinedKey) as? Bool ?? true {
        didSet { UserDefaults.standard.set(textOutlined, forKey: Self.textOutlinedKey) }
    }
    /// 最後に使った太さを次のエディタに引き継ぐ。
    var strokeWidth: StrokeWidth = EditorModel.savedStrokeWidth {
        didSet {
            UserDefaults.standard.set(strokeWidth.rawValue, forKey: Self.strokeWidthKey)
            let width = lineWidth(for: strokeWidth)
            let fontSize = currentFontSize
            applyToSelection { a in
                a.lineWidth = width
                if case .text(let origin, let string, _) = a.shape {
                    a.shape = .text(origin: origin, string: string, fontSize: fontSize)
                }
            }
        }
    }
    /// この画像の保存形式。初期値は設定の形式で、変えても設定には残さない。
    var format: ImageFormat = AppSettings.shared.imageFormat
    /// 保存済みかどうか（閉じるときの確認用）
    var isSaved = false

    /// 文字を入力中かどうか。入力中は ⌘Z や ⌘C を入力欄に渡す。
    var isEditingText = false

    @ObservationIgnored var canvasNeedsDisplay: (() -> Void)?
    /// 色を変えたとき。入力中の文字にも反映する。
    @ObservationIgnored var colorDidChange: ((NSColor) -> Void)?
    /// 入力中の文字を確定する。
    @ObservationIgnored var finishTextEditing: (() -> Void)?
    // canUndo / canRedo でボタンの有効状態を更新するので、監視の対象にする
    private var undoStack: [[Annotation]] = []
    private var redoStack: [[Annotation]] = []

    init(image: CGImage, pixelScale: CGFloat) {
        self.image = image
        self.pixelScale = pixelScale
        self.mosaicImage = AnnotationRenderer.makeMosaicImage(from: image, blockSize: 7 * pixelScale)
    }

    private static let toolKey = "editorTool"
    private static let colorKey = "editorColor"
    private static let strokeWidthKey = "editorStrokeWidth"
    private static let lineStyleKey = "editorLineStyle"
    private static let cornerStyleKey = "editorCornerStyle"
    private static let textOutlinedKey = "editorTextOutlined"

    private static var savedTool: EditorTool {
        UserDefaults.standard.string(forKey: toolKey).flatMap(EditorTool.init(rawValue:))
            .flatMap { $0 == .select ? nil : $0 } ?? .arrow
    }

    private static var savedColor: NSColor {
        let hex = UserDefaults.standard.object(forKey: colorKey) as? Int
        return (PaletteColor.all.first { $0.hex == hex } ?? PaletteColor.all[0]).color
    }

    private static var savedStrokeWidth: StrokeWidth {
        StrokeWidth(rawValue: UserDefaults.standard.integer(forKey: strokeWidthKey)) ?? .thick
    }

    private static var savedLineStyle: LineStyle {
        UserDefaults.standard.string(forKey: lineStyleKey).flatMap(LineStyle.init(rawValue:)) ?? .solid
    }

    private static var savedCornerStyle: CornerStyle {
        UserDefaults.standard.string(forKey: cornerStyleKey).flatMap(CornerStyle.init(rawValue:)) ?? .small
    }

    var imageSize: CGSize { CGSize(width: image.width, height: image.height) }

    func lineWidth(for width: StrokeWidth) -> CGFloat { CGFloat(width.rawValue) * pixelScale }
    var currentLineWidth: CGFloat { lineWidth(for: strokeWidth) }
    var currentCornerRadius: CGFloat { cornerStyle.radius * pixelScale }
    var currentFontSize: CGFloat { (12 + CGFloat(strokeWidth.rawValue) * 3) * pixelScale }

    /// ツールバーの色や太さが効く対象。選択ツールのときは選択中の図形の種類。何も選んでいなければ nil。
    private var styleTarget: EditorTool? {
        guard tool == .select else { return tool }
        guard let id = selectedID, let a = annotations.first(where: { $0.id == id }) else { return nil }
        return switch a.shape {
        case .arrow: .arrow
        case .line: .line
        case .rect: .rect
        case .ellipse: .ellipse
        case .fill: .fill
        case .mosaic: .mosaic
        case .pen: .pen
        case .text: .text
        }
    }

    // ツールバーには、今のツールか選択中の図形に効く項目だけを出す
    var showsColor: Bool { styleTarget != .mosaic }
    var showsStrokeWidth: Bool {
        [.arrow, .line, .rect, .ellipse, .pen, .text].contains(styleTarget)
    }
    var showsLineStyle: Bool { [.arrow, .line, .rect, .ellipse, .pen].contains(styleTarget) }
    var showsCornerStyle: Bool { [.rect, .fill].contains(styleTarget) }

    var canUndo: Bool { !undoStack.isEmpty }
    var canRedo: Bool { !redoStack.isEmpty }

    /// 変更の前に呼んで、元に戻せるようにする。
    func checkpoint() {
        undoStack.append(annotations)
        redoStack.removeAll()
        isSaved = false
    }

    func undo() {
        guard let last = undoStack.popLast() else { return }
        redoStack.append(annotations)
        annotations = last
        selectedID = nil
    }

    func redo() {
        guard let next = redoStack.popLast() else { return }
        undoStack.append(annotations)
        annotations = next
        selectedID = nil
    }

    func add(_ annotation: Annotation) {
        checkpoint()
        annotations.append(annotation)
    }

    func deleteSelection() {
        guard let id = selectedID else { return }
        checkpoint()
        annotations.removeAll { $0.id == id }
        selectedID = nil
    }

    /// Esc。選択ツールに切り替え、すでに選択ツールなら選択を解除する。
    func handleEscape() {
        if tool != .select {
            tool = .select
        } else {
            selectedID = nil
        }
    }

    /// 選択中の文字の縁取りを切り替える。
    func toggleSelectedTextOutline() {
        guard let id = selectedID,
              let current = annotations.first(where: { $0.id == id }),
              case .text = current.shape else { return }
        let outlined = !current.textOutlined
        checkpoint()
        update(id) { $0.textOutlined = outlined }
        textOutlined = outlined
    }

    func annotation(at point: CGPoint) -> Annotation? {
        annotations.last { $0.hitTest(point, tolerance: 6 * pixelScale) }
    }

    func update(_ id: UUID, _ body: (inout Annotation) -> Void) {
        guard let index = annotations.firstIndex(where: { $0.id == id }) else { return }
        body(&annotations[index])
    }

    private func applyToSelection(_ body: (inout Annotation) -> Void) {
        guard let id = selectedID else { return }
        checkpoint()
        update(id, body)
    }

    func renderedImage() -> CGImage? {
        AnnotationRenderer.render(base: image, annotations: annotations, mosaicImage: mosaicImage)
    }
}
