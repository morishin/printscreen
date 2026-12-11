import AppKit
import IOKit.hid
import SwiftUI

/// 画面収録（必須）と入力監視（任意）の許可を、順番に案内するウインドウ。
/// 起動時、未許可で撮影しようとしたとき、設定のバナーから開く。OS の許可ダイアログは、ここのボタンを押したときに出す。
final class PermissionGuide: NSObject, NSWindowDelegate {
    static let shared = PermissionGuide()

    private var window: NSWindow?
    private let setupPendingKey = "screenCapturePermissionSetupPending"

    private let inputMonitoringSkippedKey = "inputMonitoringGuideSkipped"

    /// 「キーを表示」がオンなのに、入力監視が許可されていない。一度見送ったら、自分から開くまでは案内しない。
    var needsInputMonitoring: Bool {
        AppSettings.shared.showKeystrokes && !KeystrokeMonitor.isTrusted
            && !UserDefaults.standard.bool(forKey: inputMonitoringSkippedKey)
    }

    /// 設定のトグルやボタンから、自分で入力監視の案内を開く。見送った記録は消す。
    func showInputMonitoring() {
        UserDefaults.standard.removeObject(forKey: inputMonitoringSkippedKey)
        show()
    }

    func show() {
        if !CGPreflightScreenCaptureAccess() { UserDefaults.standard.set(true, forKey: setupPendingKey) }
        let permissions: [Permission] = needsInputMonitoring ? [.screenRecording, .inputMonitoring] : [.screenRecording]
        let rootView = PermissionGuideView(permissions: permissions)
        if let window {
            (window.contentViewController as? NSHostingController<PermissionGuideView>)?.rootView = rootView
        } else {
            let window = NSWindow(contentViewController: NSHostingController(rootView: rootView))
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

    /// システム設定の該当ページを開く。案内を見ながら操作できるように、ウインドウは手前に残して脇に寄せる。
    fileprivate func openSystemSettings(for permission: Permission) {
        window?.level = .floating
        NSWorkspace.shared.open(permission.settingsURL)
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

    /// 入力監視は任意。見送ったら、起動のたびに案内しないように「キーを表示」をオフにする。
    fileprivate func skipInputMonitoring() {
        UserDefaults.standard.set(true, forKey: inputMonitoringSkippedKey)
        AppSettings.shared.showKeystrokes = false
        window?.close()
    }

    func windowWillClose(_ notification: Notification) {
        // 中身を手放して、許可の確認を止める
        window?.contentViewController = nil
        window = nil
    }
}

/// 案内する許可。
fileprivate enum Permission {
    case screenRecording
    case inputMonitoring

    var isGranted: Bool {
        switch self {
        case .screenRecording: CGPreflightScreenCaptureAccess()
        case .inputMonitoring: KeystrokeMonitor.isTrusted
        }
    }

    var isRequired: Bool { self == .screenRecording }
    /// 許可しても、起動し直すまで反映されない。
    var needsRestart: Bool { self == .screenRecording }
    /// OS の許可ダイアログは基本的に 1 回しか出ないので、出したかどうかを覚えておく。
    var requestedKey: String {
        switch self {
        case .screenRecording: "screenCaptureAccessRequested"
        case .inputMonitoring: "inputMonitoringAccessRequested"
        }
    }

    var settingsURL: URL {
        switch self {
        case .screenRecording: URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!
        case .inputMonitoring: URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent")!
        }
    }

    var symbol: String {
        switch self {
        case .screenRecording: "rectangle.dashed.badge.record"
        case .inputMonitoring: "keyboard"
        }
    }

    var title: LocalizedStringKey {
        switch self {
        case .screenRecording: "Allow Screen Recording"
        case .inputMonitoring: "Allow Input Monitoring"
        }
    }

    var allowedTitle: LocalizedStringKey {
        switch self {
        case .screenRecording: "Screen Recording Is Allowed"
        case .inputMonitoring: "Input Monitoring Is Allowed"
        }
    }

    var reason: LocalizedStringKey {
        switch self {
        case .screenRecording: "PrintScreen needs this permission to take screenshots and record the screen."
        case .inputMonitoring: "PrintScreen uses this permission only to show pressed keys in recordings."
        }
    }

    var steps: [LocalizedStringKey] {
        switch self {
        case .screenRecording:
            ["Turn on PrintScreen in System Settings.",
             "Restart PrintScreen."]
        case .inputMonitoring:
            ["Turn on PrintScreen in System Settings."]
        }
    }

    /// 初回に OS のダイアログを出す。出したあとは出ないので、システム設定を直接開く。
    func request() {
        switch self {
        case .screenRecording:
            CGRequestScreenCaptureAccess()
        case .inputMonitoring:
            if IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) == kIOHIDAccessTypeUnknown {
                IOHIDRequestAccess(kIOHIDRequestTypeListenEvent)
            } else {
                PermissionGuide.shared.openSystemSettings(for: self)
            }
        }
    }
}

private struct PermissionGuideView: View {
    let permissions: [Permission]
    @State private var index: Int
    @State private var granted: Bool
    @State private var requested: Set<String>

    init(permissions: [Permission]) {
        self.permissions = permissions
        let first = permissions.firstIndex { !$0.isGranted } ?? permissions.count - 1
        _index = State(initialValue: first)
        _granted = State(initialValue: permissions[first].isGranted)
        _requested = State(initialValue: Set(permissions.map(\.requestedKey)
            .filter { UserDefaults.standard.bool(forKey: $0) }))
    }

    private var permission: Permission { permissions[index] }
    private var isRequested: Bool { requested.contains(permission.requestedKey) }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if permissions.count > 1 {
                Text("PrintScreen Setup")
                    .font(.title.bold())
                stepLabel
            }

            HStack(spacing: 12) {
                Image(systemName: granted ? "checkmark.circle.fill" : permission.symbol)
                    .font(.system(size: 32))
                    .foregroundStyle(granted ? AnyShapeStyle(.green) : AnyShapeStyle(.tint))
                VStack(alignment: .leading, spacing: 4) {
                    Text(granted ? permission.allowedTitle : permission.title)
                        .font(.title2.bold())
                    Text(permission.reason)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            if !granted {
                if !permission.isRequired {
                    Text("Skipping turns off Show Pressed Keys.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(Array(permission.steps.enumerated()), id: \.offset) { offset, text in
                        step(permission.steps.count > 1 ? offset + 1 : nil, text)
                    }
                }
                appIcon
            }

            HStack {
                Spacer()
                buttons
            }
            .controlSize(.large)
        }
        .padding(20)
        .frame(width: 460)
        .fixedSize(horizontal: false, vertical: true)
        .task(id: index) {
            while !Task.isCancelled, !granted {
                try? await Task.sleep(for: .seconds(1))
                granted = permission.isGranted
            }
        }
    }

    private var stepLabel: some View {
        HStack(spacing: 8) {
            Text("Step \(index + 1) of \(permissions.count)")
                .font(.callout.weight(.semibold))
            Text(permission.isRequired ? "Required" : "Optional")
                .font(.caption.weight(.semibold))
                .padding(.horizontal, 8)
                .padding(.vertical, 2)
                .background(permission.isRequired ? AnyShapeStyle(.orange.opacity(0.25)) : AnyShapeStyle(.quaternary),
                            in: Capsule())
        }
        .foregroundStyle(.secondary)
    }

    @ViewBuilder
    private var buttons: some View {
        if granted {
            if index < permissions.count - 1 {
                Button("Next") {
                    index += 1
                    granted = permission.isGranted
                }
                .keyboardShortcut(.defaultAction)
            } else {
                Button("Done") { PermissionGuide.shared.finishSetupIfNeeded() }
                    .keyboardShortcut(.defaultAction)
            }
        } else {
            if !permission.isRequired {
                Button("Skip") { PermissionGuide.shared.skipInputMonitoring() }
            }
            if isRequested {
                if permission.needsRestart {
                    Button("Restart PrintScreen") { PermissionGuide.shared.relaunch() }
                }
                Button("Open System Settings") { PermissionGuide.shared.openSystemSettings(for: permission) }
                    .keyboardShortcut(.defaultAction)
            } else {
                Button("Allow…") {
                    permission.request()
                    UserDefaults.standard.set(true, forKey: permission.requestedKey)
                    requested.insert(permission.requestedKey)
                }
                .keyboardShortcut(.defaultAction)
            }
        }
    }

    private func step(_ number: Int?, _ text: LocalizedStringKey) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            if let number {
                Image(systemName: "\(number).circle.fill")
                    .foregroundStyle(.tint)
            }
            Text(text)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var appIcon: some View {
        VStack(spacing: 4) {
            DraggableAppIcon()
                .frame(width: 64, height: 64)
            Text("Not in the list? Drag this icon into it.")
                .font(.caption)
                .foregroundStyle(.secondary)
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
