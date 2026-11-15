import SwiftUI
import AppKit

/// AppDelegate 持有全局对象 + 自建菜单栏(NSStatusItem + NSPanel)。
/// 菜单栏不再用 SwiftUI 的 MenuBarExtra(.window)——那个宿主窗口不透明,拿不到原生毛玻璃。
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let manager = ProcessManager()
    let settings = AppSettings()
    let updater = UpdaterModel()
    private var statusController: StatusItemController?

    /// 必须赶在窗口状态恢复之前:把当前屏幕放不下的旧几何状态清掉。
    /// willFinishLaunching 早于 AppKit 的 window restoration,didFinishLaunching 就来不及了。
    func applicationWillFinishLaunching(_ notification: Notification) {
        WindowStateSanitizer.sanitize()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusController = StatusItemController(manager: manager, settings: settings)
    }

    /// Closing the main window should leave DevManager and its managed processes running.
    /// The app remains available from the menu bar and terminates only through an explicit quit.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }
}

@main
struct DevManagerApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    /// 主窗口内容区的最小尺寸。同时交给 NSWindow.contentMinSize 和内容视图的兜底 frame。
    static let minContentSize = CGSize(width: 900, height: 560)

    private var manager: ProcessManager { appDelegate.manager }
    private var settings: AppSettings { appDelegate.settings }

    var body: some Scene {
        // 完整主窗口（设置也内嵌在这里，全屏 + 返回）
        Window("DevManager", id: "main") {
            MainWindow()
                .environment(manager)
                .environment(settings)
                .environmentObject(appDelegate.updater)
                // alignment 必须是 .topLeading:默认的 .center 在可用空间不足时会把内容
                // 上下对半裁，顶部的侧栏搜索框 / 详情标题行直接被吃进标题栏(见 WindowStateSanitizer)。
                // 顶左对齐后即使再溢出，被裁掉的也只会是右下角。
                .frame(minWidth: Self.minContentSize.width,
                       minHeight: Self.minContentSize.height,
                       alignment: .topLeading)
                .background(WindowGeometryGuard(minContentSize: Self.minContentSize))
                .preferredColorScheme(settings.colorScheme)
        }
        .windowResizability(.contentMinSize)
        .commands {
            // 让菜单 “Settings…” 和 ⌘, 打开内嵌设置页，而不是独立窗口
            CommandGroup(replacing: .appSettings) {
                Button(settings.t("settings")) {
                    settings.showSettings = true
                    NSApp.activate(ignoringOtherApps: true)
                }
                .keyboardShortcut(",", modifiers: .command)
            }
            // ⌘K 快速启动
            CommandGroup(after: .toolbar) {
                Button(settings.resolvedLanguage == .zh ? "快速启动" : "Quick Launch") {
                    settings.showPalette = true
                }
                .keyboardShortcut("k", modifiers: .command)
            }
        }
    }
}

// MARK: - 窗口几何自愈

/// macOS 会把窗口 frame 和 NavigationSplitView 的分栏布局自动存进 UserDefaults
/// (键名形如 "NSWindow Frame main" / "NSSplitView Subview Frames main, SidebarNavigationSplitView")。
///
/// 换外接屏、改显示器缩放档位之后，这份状态可能记着当前屏幕根本放不下的尺寸
/// ——实测见过分栏子视图高 1524.5pt，而窗口内容区只有 560pt。
/// 恢复后整个界面按那块旧画布排版、窗口只露出其中一段：侧栏的搜索框 / PROFILES 区、
/// 详情页的项目标题行被挤出可视区，`path` 行顶到标题栏里和窗口标题叠在一起。
///
/// → 启动时(窗口恢复之前)把明显不相容的状态删掉，让 AppKit 重新算一份干净的。
enum WindowStateSanitizer {
    private static let windowFrameKeyPrefix = "NSWindow Frame "
    private static let splitFrameKeyPrefix = "NSSplitView Subview Frames "
    /// 超出屏幕可用区这么多才算不相容，避免把正好铺满屏幕的窗口误删
    private static let tolerance: CGFloat = 4

    static func sanitize(defaults: UserDefaults = .standard,
                         screens: [NSScreen] = NSScreen.screens) {
        // 拿不到屏幕信息(启动极早期 / 无头环境)就什么都别动，宁可布局错也不要误删用户的窗口位置
        guard let usable = maxUsableSize(screens) else { return }

        for (key, value) in defaults.dictionaryRepresentation() {
            let size: CGSize?
            if key.hasPrefix(windowFrameKeyPrefix) {
                size = (value as? String).flatMap(windowFrameSize)
            } else if key.hasPrefix(splitFrameKeyPrefix) {
                size = (value as? [String]).flatMap(splitFramesSize)
            } else {
                continue
            }
            guard let size, exceeds(size, usable) else { continue }
            defaults.removeObject(forKey: key)
        }
    }

    /// 多屏时按各屏可用区的最大宽 / 最大高放宽判定（窗口可能本来就在另一块屏上）
    private static func maxUsableSize(_ screens: [NSScreen]) -> CGSize? {
        let w = screens.map(\.visibleFrame.width).max() ?? 0
        let h = screens.map(\.visibleFrame.height).max() ?? 0
        guard w > 0, h > 0 else { return nil }
        return CGSize(width: w, height: h)
    }

    private static func exceeds(_ size: CGSize, _ usable: CGSize) -> Bool {
        size.width > usable.width + tolerance || size.height > usable.height + tolerance
    }

    /// "961 261 900 612 0 0 1920 1050 " → 900 × 612（后 4 个数是保存时的屏幕 frame，用不着）
    private static func windowFrameSize(_ raw: String) -> CGSize? {
        let nums = raw.split(whereSeparator: \.isWhitespace).compactMap { Double($0) }
        guard nums.count >= 4 else { return nil }
        return CGSize(width: nums[2], height: nums[3])
    }

    /// ["0, 0, 280, 1524.5, NO, NO", "280, 0, 620, 1524.5, NO, NO"] → 620 × 1524.5
    /// 取各子视图的最大宽高(而不是求和)：单个子视图本身就不该超过屏幕，这样判定最保守。
    private static func splitFramesSize(_ rows: [String]) -> CGSize? {
        var size = CGSize.zero
        for row in rows {
            let nums = row.split(separator: ",").compactMap {
                Double($0.trimmingCharacters(in: .whitespaces))
            }
            guard nums.count >= 4 else { continue }
            size.width = max(size.width, nums[2])
            size.height = max(size.height, nums[3])
        }
        return (size.width > 0 || size.height > 0) ? size : nil
    }
}

/// 把“最小尺寸”交给 NSWindow 自己管，并在屏幕参数变化(插拔外接屏 / 改缩放)时把窗口拉回可见区。
///
/// 只靠内容视图的 `.frame(minWidth:minHeight:)` 不够：那只是把内容强行撑大，
/// 窗口被外力弄小时内容照样溢出、照样被裁。真正拦住窗口变小的是 contentMinSize。
struct WindowGeometryGuard: NSViewRepresentable {
    let minContentSize: CGSize

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: .zero)
        context.coordinator.attach(to: view, minContentSize: minContentSize)
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.attach(to: nsView, minContentSize: minContentSize)
    }

    final class Coordinator {
        private var observer: NSObjectProtocol?
        private weak var window: NSWindow?
        private var minContentSize: CGSize = .zero

        deinit {
            if let observer { NotificationCenter.default.removeObserver(observer) }
        }

        func attach(to view: NSView, minContentSize: CGSize) {
            self.minContentSize = minContentSize
            // makeNSView 时视图还没挂进窗口，推到下一轮 runloop 再取 window
            DispatchQueue.main.async { [weak self, weak view] in
                guard let self, let window = view?.window else { return }
                if self.window !== window {
                    self.window = window
                    self.observeScreenChanges()
                }
                self.apply(to: window)
            }
        }

        private func observeScreenChanges() {
            if let observer { NotificationCenter.default.removeObserver(observer) }
            observer = NotificationCenter.default.addObserver(
                forName: NSApplication.didChangeScreenParametersNotification,
                object: nil, queue: .main
            ) { [weak self] _ in
                guard let self, let window = self.window else { return }
                self.apply(to: window)
            }
        }

        private func apply(to window: NSWindow) {
            window.contentMinSize = minContentSize
            clamp(window)
        }

        /// 把窗口夹在 [最小内容尺寸, 当前屏幕可用区] 之间，并保证整扇窗口留在屏幕里
        private func clamp(_ window: NSWindow) {
            guard let screen = window.screen ?? NSScreen.main else { return }
            let visible = screen.visibleFrame
            // contentMinSize 是内容区的，换算成含标题栏的外框尺寸再比
            let minFrame = window.frameRect(
                forContentRect: CGRect(origin: .zero, size: minContentSize)
            ).size

            var frame = window.frame
            frame.size.width = min(max(frame.width, minFrame.width), visible.width)
            frame.size.height = min(max(frame.height, minFrame.height), visible.height)
            frame.origin.x = min(max(frame.minX, visible.minX), visible.maxX - frame.width)
            frame.origin.y = min(max(frame.minY, visible.minY), visible.maxY - frame.height)

            guard frame != window.frame else { return }
            window.setFrame(frame, display: true)
        }
    }
}
