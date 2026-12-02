import AppKit
import SwiftUI

/// 画面収録の許可を案内するウインドウ。起動時、未許可で撮影しようとしたとき、設定のバナーから開く。
final class ScreenCapturePermissionGuide: NSObject, NSWindowDelegate {
    static let shared = ScreenCapturePermissionGuide()

    private var window: NSWindow?
    private let setupPendingKey = "screenCapturePermissionSetupPending"

    func show() {
        if !CGPreflightScreenCaptureAccess() { UserDefaults.standard.set(true, forKey: setupPendingKey) }
        if window == nil {
            let window = NSWindow(contentViewController: NSHostingController(rootView: ScreenCapturePermissionView()))
            window.title = "PrintScreen"
            window.styleMask = [.titled, .closable]
            window.isReleasedWhenClosed = false
            window.delegate = self
            // SwiftUI の大きさが決まる前に中央に置くと、位置がずれる
            if let view = window.contentViewController?.view { window.setContentSize(view.fittingSize) }
            window.center()
            self.window = window
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    /// 案内を出したあとで許可されていたら、一度だけ設定を出す。
    /// メニューバーのアプリなので、再起動しても何も出ないと起動したことがわからない。
    func finishSetupIfNeeded() {
        guard UserDefaults.standard.bool(forKey: setupPendingKey), CGPreflightScreenCaptureAccess() else { return }
        UserDefaults.standard.removeObject(forKey: setupPendingKey)
        window?.close()
        StatusItemController.shared.openSettings()
    }

    /// システム設定の画面収録を開く。案内を見ながら操作できるように、ウインドウは手前に残して脇に寄せる。
    fileprivate func openSystemSettings() {
        window?.level = .floating
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!)
        Task {
            // システム設定のウインドウが出るのを待つ
            for _ in 0..<20 {
                try? await Task.sleep(for: .milliseconds(250))
                if let frame = systemSettingsFrame() {
                    moveAside(from: frame)
                    return
                }
            }
        }
    }

    /// 画面上のシステム設定のウインドウの位置。位置と持ち主は画面収録の許可がなくても取れる。
    private func systemSettingsFrame() -> NSRect? {
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.systempreferences").first,
              let primary = NSScreen.screens.first,
              let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[CFString: Any]]
        else { return nil }
        for info in list where info[kCGWindowOwnerPID] as? pid_t == app.processIdentifier
            && info[kCGWindowLayer] as? Int == 0 {
            guard let dictionary = info[kCGWindowBounds] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: dictionary) else { continue }
            // CoreGraphics は左上が原点なので、AppKit の左下原点に直す
            return NSRect(x: bounds.minX, y: primary.frame.maxY - bounds.maxY,
                          width: bounds.width, height: bounds.height)
        }
        return nil
    }

    /// システム設定の左右の広いほうに並べる。入りきらないときは画面の端に寄せる。
    private func moveAside(from target: NSRect) {
        guard let window,
              let screen = NSScreen.screens.first(where: { $0.frame.intersects(target) }) else { return }
        let visible = screen.visibleFrame
        let size = window.frame.size
        let gap: CGFloat = 12
        let x = target.minX - visible.minX > visible.maxX - target.maxX
            ? max(visible.minX, target.minX - size.width - gap)
            : min(visible.maxX - size.width, target.maxX + gap)
        let y = min(max(visible.minY, target.midY - size.height / 2), visible.maxY - size.height)
        window.setFrame(NSRect(origin: NSPoint(x: x, y: y), size: size), display: true, animate: true)
    }

    /// 許可は起動中のアプリに反映されないことがあるので、起動し直せるようにする。
    fileprivate func relaunch() {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: configuration) { _, error in
            guard error == nil else { return }
            Task { @MainActor in NSApp.terminate(nil) }
        }
    }

    func windowWillClose(_ notification: Notification) {
        // 中身を手放して、許可の確認を止める
        window?.contentViewController = nil
        window = nil
    }
}

private struct ScreenCapturePermissionView: View {
    /// OS の許可ダイアログは基本的に 1 回しか出ないので、2 回目以降はシステム設定を直接開く。
    @AppStorage("screenCaptureAccessRequested") private var requested = false
    @State private var granted = CGPreflightScreenCaptureAccess()

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                Image(systemName: granted ? "checkmark.circle.fill" : "rectangle.dashed.badge.record")
                    .font(.system(size: 32))
                    .foregroundStyle(granted ? AnyShapeStyle(.green) : AnyShapeStyle(.tint))
                VStack(alignment: .leading, spacing: 4) {
                    Text(granted ? "Screen Recording Is Allowed" : "Allow Screen Recording")
                        .font(.title2.bold())
                    Text("PrintScreen needs this permission to take screenshots and record the screen.")
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            if !granted {
                VStack(alignment: .leading, spacing: 10) {
                    step(1, "Open Screen & System Audio Recording in System Settings.")
                    step(2, "Turn on PrintScreen. If it isn’t in the list, add it with the + button, or drag the icon below into the list.")
                    step(3, "Restart PrintScreen.")
                }
                appIcon
            }

            HStack {
                Spacer()
                if granted {
                    Button("Done") { ScreenCapturePermissionGuide.shared.finishSetupIfNeeded() }
                        .keyboardShortcut(.defaultAction)
                } else if requested {
                    Button("Restart PrintScreen") { ScreenCapturePermissionGuide.shared.relaunch() }
                    Button("Open System Settings") { ScreenCapturePermissionGuide.shared.openSystemSettings() }
                        .keyboardShortcut(.defaultAction)
                } else {
                    Button("Allow…") {
                        // 初回は OS のダイアログが出て、アプリがシステム設定の一覧に追加される
                        CGRequestScreenCaptureAccess()
                        requested = true
                    }
                    .keyboardShortcut(.defaultAction)
                }
            }
            .controlSize(.large)
        }
        .padding(20)
        .frame(width: 460)
        .fixedSize(horizontal: false, vertical: true)
        .task {
            while !Task.isCancelled, !granted {
                try? await Task.sleep(for: .seconds(1))
                granted = CGPreflightScreenCaptureAccess()
            }
        }
    }

    private func step(_ number: Int, _ text: LocalizedStringKey) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "\(number).circle.fill")
                .foregroundStyle(.tint)
            Text(text)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var appIcon: some View {
        VStack(spacing: 4) {
            DraggableAppIcon()
                .frame(width: 64, height: 64)
            Text(verbatim: "PrintScreen")
                .font(.caption)
        }
        .frame(maxWidth: .infinity)
        .padding(10)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
    }
}

/// Finder と同じようにアプリ本体をドラッグできるアイコン。システム設定の一覧に落とすと追加できる。
private struct DraggableAppIcon: NSViewRepresentable {
    func makeNSView(context: Context) -> AppIconDragView { AppIconDragView() }
    func updateNSView(_ nsView: AppIconDragView, context: Context) {}
}

private final class AppIconDragView: NSImageView, NSDraggingSource {
    init() {
        super.init(frame: .zero)
        image = NSWorkspace.shared.icon(forFile: Bundle.main.bundlePath)
        imageScaling = .scaleProportionallyUpOrDown
        setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        setContentCompressionResistancePriority(.defaultLow, for: .vertical)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) {}

    override func mouseDragged(with event: NSEvent) {
        let item = NSDraggingItem(pasteboardWriter: Bundle.main.bundleURL as NSURL)
        item.setDraggingFrame(bounds, contents: image)
        beginDraggingSession(with: [item], event: event, source: self)
    }

    func draggingSession(_ session: NSDraggingSession,
                         sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        [.copy, .link, .generic]
    }
}
