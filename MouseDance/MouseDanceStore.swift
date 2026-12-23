import AppKit
import Combine
import CoreGraphics
import ServiceManagement
import SwiftUI

struct ModifierMask: Codable, Hashable {
    var command: Bool
    var option: Bool
    var control: Bool
    var shift: Bool

    static let recommended = ModifierMask(command: true, option: true, control: false, shift: false)

    var isEmpty: Bool {
        !command && !option && !control && !shift
    }

    var displayName: String {
        var parts: [String] = []
        if command { parts.append("Command") }
        if option { parts.append("Option") }
        if control { parts.append("Control") }
        if shift { parts.append("Shift") }
        return parts.joined(separator: " + ")
    }
}

struct DisplayShortcut: Identifiable, Hashable {
    let number: Int
    let displayID: CGDirectDisplayID
    let name: String
    let frame: CGRect
    let visibleFrame: CGRect
    let isPrimary: Bool
    let scaleFactor: CGFloat
    let isBuiltin: Bool

    var id: CGDirectDisplayID { displayID }

    var frameDescription: String {
        return ""
    }

    var pixelSize: CGSize {
        let fallbackWidth = frame.width * max(scaleFactor, 1)
        let fallbackHeight = frame.height * max(scaleFactor, 1)
        let pixelWidth = CGFloat(CGDisplayPixelsWide(displayID))
        let pixelHeight = CGFloat(CGDisplayPixelsHigh(displayID))

        return CGSize(
            width: pixelWidth > 0 ? pixelWidth : fallbackWidth,
            height: pixelHeight > 0 ? pixelHeight : fallbackHeight
        )
    }

    var pixelsPerPointX: CGFloat {
        guard frame.width > 0 else { return max(scaleFactor, 1) }
        return pixelSize.width / frame.width
    }

    var pixelsPerPointY: CGFloat {
        guard frame.height > 0 else { return max(scaleFactor, 1) }
        return pixelSize.height / frame.height
    }

    var localVisibleFrame: CGRect {
        CGRect(
            x: visibleFrame.minX - frame.minX,
            y: visibleFrame.minY - frame.minY,
            width: visibleFrame.width,
            height: visibleFrame.height
        )
    }

    func pointToLocalPixel(_ point: CGPoint) -> CGPoint {
        CGPoint(
            x: (point.x - frame.minX) * pixelsPerPointX,
            y: (point.y - frame.minY) * pixelsPerPointY
        )
    }

    func localPixelToPoint(_ point: CGPoint) -> CGPoint {
        CGPoint(
            x: frame.minX + point.x / pixelsPerPointX,
            y: frame.minY + point.y / pixelsPerPointY
        )
    }

    func usableLocalPixelFrame(edgePadding: CGFloat) -> CGRect {
        let localPixelFrame = CGRect(
            x: localVisibleFrame.minX * pixelsPerPointX,
            y: localVisibleFrame.minY * pixelsPerPointY,
            width: localVisibleFrame.width * pixelsPerPointX,
            height: localVisibleFrame.height * pixelsPerPointY
        )

        let insetX = min(edgePadding * pixelsPerPointX, max(0, localPixelFrame.width / 2 - 1))
        let insetY = min(edgePadding * pixelsPerPointY, max(0, localPixelFrame.height / 2 - 1))
        return localPixelFrame.insetBy(dx: insetX, dy: insetY)
    }

}

enum ScreenJumpService {
    /// currentLocation 与返回的 targetPoint 均为 CG 坐标（左上原点），可直接交给 CGWarpMouseCursorPosition。
    /// DisplayShortcut.frame 是 AppKit 坐标，参与运算前必须先换算，否则落点会在屏幕内上下镜像。
    @MainActor
    @discardableResult
    static func jumpCursor(to target: DisplayShortcut, from source: DisplayShortcut?, currentLocation: CGPoint) -> (error: CGError, targetPoint: CGPoint) {
        let targetFrame = GlobalDisplaySpace.cgRect(fromAppKit: target.frame)
        var targetPoint = CGPoint(x: targetFrame.midX, y: targetFrame.midY)

        if let source {
            let sourceFrame = GlobalDisplaySpace.cgRect(fromAppKit: source.frame)
            if sourceFrame.width > 0, sourceFrame.height > 0 {
                // 按鼠标在当前屏幕内的 xy 百分比位置，等比定位到目标屏幕
                let ratioX = min(max((currentLocation.x - sourceFrame.minX) / sourceFrame.width, 0), 1)
                let ratioY = min(max((currentLocation.y - sourceFrame.minY) / sourceFrame.height, 0), 1)
                targetPoint = CGPoint(
                    x: targetFrame.minX + ratioX * targetFrame.width,
                    y: targetFrame.minY + ratioY * targetFrame.height
                )
            }
        }
        return (CGWarpMouseCursorPosition(targetPoint), targetPoint)
    }
}

/// 通过 CGWindowList 查询指定进程的最前窗口。
/// 只读取 kCGWindowBounds，不需要屏幕录制权限；不依赖 AXUIElement，因此在 App Sandbox 下同样可用。
enum FrontmostWindowQuery {
    struct Window {
        let id: CGWindowID
        /// CG 全局坐标（左上角原点，Y 向下）
        let bounds: CGRect
    }

    static func frontmostWindow(of pid: pid_t) -> Window? {
        guard let infoList = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements],
            kCGNullWindowID
        ) as? [[String: Any]] else {
            return nil
        }

        // 返回结果本身即按 front-to-back 排序，第一个匹配项就是该进程的最前窗口
        for info in infoList {
            guard let ownerPID = info[kCGWindowOwnerPID as String] as? pid_t, ownerPID == pid,
                  let layer = info[kCGWindowLayer as String] as? Int, layer == 0,
                  let boundsDict = info[kCGWindowBounds as String] as? [String: Any],
                  let bounds = CGRect(dictionaryRepresentation: boundsDict as CFDictionary),
                  bounds.width >= 1, bounds.height >= 1 else {
                continue
            }

            let windowID = (info[kCGWindowNumber as String] as? Int).map(CGWindowID.init) ?? kCGNullWindowID
            return Window(id: windowID, bounds: bounds)
        }

        return nil
    }
}

/// CG（左上原点）与 AppKit（左下原点）全局坐标换算，以及窗口与屏幕的归属判定。
@MainActor
enum GlobalDisplaySpace {
    /// 主屏（菜单栏所在屏）高度，AppKit 中其 frame.origin 恒为 (0, 0)
    static var primaryScreenHeight: CGFloat {
        NSScreen.screens.first(where: { $0.frame.origin == .zero })?.frame.height
            ?? NSScreen.screens.first?.frame.height
            ?? 0
    }

    static func appKitRect(fromCG cgRect: CGRect) -> CGRect {
        CGRect(
            x: cgRect.minX,
            y: primaryScreenHeight - cgRect.minY - cgRect.height,
            width: cgRect.width,
            height: cgRect.height
        )
    }

    static func cgRect(fromAppKit rect: CGRect) -> CGRect {
        CGRect(
            x: rect.minX,
            y: primaryScreenHeight - rect.maxY,
            width: rect.width,
            height: rect.height
        )
    }

    /// 按相交面积判定窗口归属屏幕，处理窗口跨屏的情况
    static func display(containingCGRect cgRect: CGRect, in displays: [DisplayShortcut]) -> DisplayShortcut? {
        let rect = appKitRect(fromCG: cgRect)
        var bestDisplay: DisplayShortcut?
        var bestArea: CGFloat = 0

        for display in displays {
            let intersection = display.frame.intersection(rect)
            guard !intersection.isNull else { continue }
            let area = intersection.width * intersection.height
            if area > bestArea {
                bestArea = area
                bestDisplay = display
            }
        }

        return bestDisplay
    }

    /// 指针所在屏幕。location 使用 CGEvent.location（左上原点），需先换算再与 NSScreen.frame 比较
    static func display(containingCGPoint location: CGPoint, in displays: [DisplayShortcut]) -> DisplayShortcut? {
        let point = CGPoint(x: location.x, y: primaryScreenHeight - location.y)
        return displays.first(where: { $0.frame.contains(point) })
    }

    /// 指针落点：窗口中心（CG 坐标，可直接交给 CGWarpMouseCursorPosition），并夹在目标屏可见范围内
    static func cursorTargetPoint(forCGRect bounds: CGRect, in display: DisplayShortcut) -> CGPoint {
        let visible = cgRect(fromAppKit: display.visibleFrame)
        return CGPoint(
            x: min(max(bounds.midX, visible.minX), visible.maxX),
            y: min(max(bounds.midY, visible.minY), visible.maxY)
        )
    }
}

@MainActor
final class ScreenOverlayManager {
    private var windows: [CGDirectDisplayID: NSPanel] = [:]
    private var cursorIndicatorPanel: NSPanel?
    private var cursorRestoreTask: Task<Void, Never>?
    private var hiddenCursorDisplayID: CGDirectDisplayID?
    private var pointerStyleIndex = 0
    private var hideTask: Task<Void, Never>?

    func showLabels(for displays: [DisplayShortcut], shortcuts: [CGDirectDisplayID: ShortcutKey]) {
        hide()

        for display in displays {
            let panel = makePanel(for: display, shortcut: shortcuts[display.displayID])
            windows[display.displayID] = panel
            panel.orderFrontRegardless()
        }

        hideTask = Task {
            try? await Task.sleep(for: .seconds(3))
            await MainActor.run {
                self.hide()
            }
        }
    }

    func hide() {
        hideTask?.cancel()
        hideTask = nil
        windows.values.forEach { $0.orderOut(nil) }
        windows.removeAll()
    }

    func showCursorIndicator(on display: DisplayShortcut, at point: CGPoint) {
        dismissCursorIndicator()

        // 每次切换屏幕轮换一种指针样式，让变化更显眼
        pointerStyleIndex = (pointerStyleIndex + 1) % CursorPointerStyle.allCases.count
        let style = CursorPointerStyle.allCases[pointerStyleIndex]

        // 隐藏系统指针，用自定义图片指针替代，方便看清落点位置
        if CGDisplayHideCursor(display.displayID) == .success {
            hiddenCursorDisplayID = display.displayID
        }

        let panelSize = CGSize(width: 160, height: 160)

        // CGEvent 使用左上角原点（Y 向下），AppKit 使用左下角原点（Y 向上），需转换。
        // 基准必须是 origin (0,0) 的主屏高度（NSScreen.main 是 key window 所在屏，多屏下会算错）
        let appKitPoint = CGPoint(x: point.x, y: GlobalDisplaySpace.primaryScreenHeight - point.y)

        var origin = CGPoint(x: appKitPoint.x - panelSize.width / 2, y: appKitPoint.y - panelSize.height / 2)
        origin.x = min(max(origin.x, display.frame.minX), max(display.frame.minX, display.frame.maxX - panelSize.width))
        origin.y = min(max(origin.y, display.frame.minY), max(display.frame.minY, display.frame.maxY - panelSize.height))

        let panel = NSPanel(
            contentRect: CGRect(origin: origin, size: panelSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.cursorWindow)))
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.isFloatingPanel = true

        // anchor 是相对于 panel contentView 的 SwiftUI 坐标（左上角原点，Y 向下）
        let anchor = CGPoint(
            x: appKitPoint.x - origin.x,
            y: panelSize.height - (appKitPoint.y - origin.y)
        )
        panel.contentView = NSHostingView(rootView: CursorIndicatorView(style: style, anchor: anchor))
        panel.orderFrontRegardless()
        cursorIndicatorPanel = panel

        // 鼠标一旦移动即移除图片指针；若未移动，1 秒后自动恢复系统指针
        cursorRestoreTask = Task { [weak self] in
            let deadline = Date().addingTimeInterval(1)
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(33))
                if Task.isCancelled { break }
                let location = CGEvent(source: nil)?.location ?? .zero
                let moved = abs(location.x - point.x) > 2 || abs(location.y - point.y) > 2
                if moved || Date() >= deadline {
                    break
                }
            }
            guard !Task.isCancelled else { return }
            self?.dismissCursorIndicator()
        }
    }

    private func dismissCursorIndicator() {
        cursorRestoreTask?.cancel()
        cursorRestoreTask = nil
        cursorIndicatorPanel?.orderOut(nil)
        cursorIndicatorPanel = nil
        if let displayID = hiddenCursorDisplayID {
            CGDisplayShowCursor(displayID)
            hiddenCursorDisplayID = nil
        }
    }

    private func makePanel(for display: DisplayShortcut, shortcut: ShortcutKey?) -> NSPanel {
        let panel = NSPanel(
            contentRect: display.frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.screenSaverWindow)))
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.isFloatingPanel = true
        panel.contentView = NSHostingView(rootView: ScreenOverlayView(display: display, shortcut: shortcut))
        panel.setFrame(display.frame, display: true)
        return panel
    }
}

private enum CursorIndicatorMetrics {
    static let pointerSize = CGSize(width: 54, height: 72)
    static let initialScale: CGFloat = 0.88
    static let visibleScale: CGFloat = 1.28
    /// 指针尖端在 MousePointerShape 内的比例位置（与 path 起点一致）
    static let tipRatio = CGPoint(x: 0.16, y: 0.06)
}

/// 切换屏幕时使用的图片指针样式，每次跳转轮换
private enum CursorPointerStyle: CaseIterable {
    case highlightYellow
    case oceanBlue
    case mintGreen
    case coralPink

    var fill: Color {
        switch self {
        case .highlightYellow:
            return Color(red: 1.0, green: 0.84, blue: 0.2)
        case .oceanBlue:
            return Color(red: 0.35, green: 0.78, blue: 1.0)
        case .mintGreen:
            return Color(red: 0.42, green: 0.9, blue: 0.62)
        case .coralPink:
            return Color(red: 1.0, green: 0.51, blue: 0.55)
        }
    }

    var stroke: Color {
        .black.opacity(0.45)
    }

    var halo: Color {
        fill.opacity(0.9)
    }
}

private struct ScreenOverlayView: View {
    let display: DisplayShortcut
    let shortcut: ShortcutKey?

    var body: some View {
        ZStack {
            Color.black.opacity(0.2)

            VStack(spacing: 24) {
                Text(shortcut?.displayName ?? "未设置快捷键")
                    .font(.system(size: 80, weight: .heavy, design: .rounded))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 60)
                    .padding(.vertical, 20)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 40, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 40, style: .continuous)
                            .stroke(Color.white.opacity(0.2), lineWidth: 1)
                    )
                    .shadow(color: Color.black.opacity(0.2), radius: 30, x: 0, y: 15)

                VStack(spacing: 8) {
                    Text(display.name)
                        .font(.system(size: 28, weight: .bold, design: .rounded))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 24)
                        .padding(.vertical, 10)
                        .background(.ultraThinMaterial, in: Capsule())

                    if display.isPrimary {
                        Text("主屏幕")
                            .font(.system(size: 18, weight: .bold, design: .rounded))
                            .foregroundStyle(.yellow)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 6)
                            .background(Color.yellow.opacity(0.2), in: Capsule())
                    }
                }
            }
        }
    }
}

private struct CursorIndicatorView: View {
    let style: CursorPointerStyle
    let anchor: CGPoint

    @State private var pointerScale: CGFloat = CursorIndicatorMetrics.initialScale
    @State private var pointerOpacity: Double = 0
    @State private var haloScale: CGFloat = 0.4
    @State private var haloOpacity: Double = 0.9

    var body: some View {
        let tipLocal = CGPoint(
            x: CursorIndicatorMetrics.pointerSize.width * CursorIndicatorMetrics.tipRatio.x,
            y: CursorIndicatorMetrics.pointerSize.height * CursorIndicatorMetrics.tipRatio.y
        )

        ZStack {
            // 落点位置的高亮圆圈，扩散后淡出，方便定位
            Circle()
                .stroke(style.halo, lineWidth: 3)
                .frame(width: 48, height: 48)
                .scaleEffect(haloScale)
                .opacity(haloOpacity)
                .position(anchor)

            MousePointerShape()
                .fill(style.fill)
                .overlay {
                    MousePointerShape()
                        .stroke(style.stroke, lineWidth: 3)
                }
                .shadow(color: style.fill.opacity(0.55), radius: 10, x: 0, y: 4)
                .frame(width: CursorIndicatorMetrics.pointerSize.width, height: CursorIndicatorMetrics.pointerSize.height)
                .scaleEffect(pointerScale, anchor: .topLeading)
                .opacity(pointerOpacity)
                // 让指针尖端精确对准真实光标落点
                .offset(x: anchor.x - tipLocal.x, y: anchor.y - tipLocal.y)
                .frame(
                    maxWidth: .infinity,
                    maxHeight: .infinity,
                    alignment: .topLeading
                )
        }
        .onAppear {
                withAnimation(.spring(response: 0.22, dampingFraction: 0.7)) {
                    pointerScale = CursorIndicatorMetrics.visibleScale
                    pointerOpacity = 1
                }
                withAnimation(.easeOut(duration: 0.5)) {
                    haloScale = 1.8
                    haloOpacity = 0
                }
            }
    }
}

/// nonisolated：Shape 一致性要求成员不被 MainActor 隔离（Swift 6 #ConformanceIsolation）
private nonisolated struct MousePointerShape: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.minX + rect.width * 0.16, y: rect.minY + rect.height * 0.06))
        path.addLine(to: CGPoint(x: rect.minX + rect.width * 0.16, y: rect.minY + rect.height * 0.86))
        path.addLine(to: CGPoint(x: rect.minX + rect.width * 0.37, y: rect.minY + rect.height * 0.64))
        path.addLine(to: CGPoint(x: rect.minX + rect.width * 0.5, y: rect.minY + rect.height * 0.94))
        path.addLine(to: CGPoint(x: rect.minX + rect.width * 0.64, y: rect.minY + rect.height * 0.88))
        path.addLine(to: CGPoint(x: rect.minX + rect.width * 0.51, y: rect.minY + rect.height * 0.58))
        path.addLine(to: CGPoint(x: rect.minX + rect.width * 0.82, y: rect.minY + rect.height * 0.58))
        path.closeSubpath()
        return path
    }
}

@MainActor
final class MouseDanceStore: ObservableObject {
    @Published private(set) var displays: [DisplayShortcut] = []
    @Published private(set) var totalScreenCount = 0
    @Published private(set) var statusMessage = "等待初始化..."
    @Published private(set) var hasMarkedScreens = false
    @Published private(set) var lastMarkedAt: Date?
    @Published private(set) var launchAtLoginEnabled = false

    /// 切换 App 时，若焦点落到另一块屏幕，指针自动跟随跳转到该 App 的最前窗口
    @Published var cursorFollowsAppSwitch = false {
        didSet {
            guard cursorFollowsAppSwitch != oldValue else { return }
            UserDefaults.standard.set(cursorFollowsAppSwitch, forKey: Self.cursorFollowStorageKey)
            if !previewMode {
                statusMessage = cursorFollowsAppSwitch
                    ? "已开启指针跟随：切换到其他屏幕上的 App 时，指针会自动跳到其最前窗口。"
                    : "已关闭指针跟随。"
            }
        }
    }

    @Published private(set) var shortcutErrors: [String] = []
    @Published private(set) var screenShortcuts: [CGDirectDisplayID: ShortcutKey] = [:]
    @Published var toggleShortcut: ShortcutKey? {
        didSet {
            saveToggleShortcut()
            refreshHotKeys()
        }
    }

    private var clearedDisplays: Set<CGDirectDisplayID>
    private var isRecording = false
    private let overlayManager = ScreenOverlayManager()
    private lazy var hotKeys = GlobalHotKeys { [weak self] action in
        switch action {
        case .toggle: self?.toggleScreen()
        case .screen(let id): self?.jumpToScreen(displayID: id)
        }
    }

    // 录制时释放组合键，让输入框也能收到已注册的快捷键。
    func setRecording(_ recording: Bool) {
        guard recording != isRecording else { return }
        isRecording = recording
        refreshHotKeys()
    }

    private func refreshHotKeys() {
        guard hasStarted, !previewMode else { return }
        if isRecording {
            hotKeys.unregisterAll()
            return
        }
        var bindings: [(ShortcutKey, GlobalHotKeys.Action)] = []
        if let toggleShortcut { bindings.append((toggleShortcut, .toggle)) }
        for display in displays {
            if let shortcut = screenShortcuts[display.displayID] {
                bindings.append((shortcut, .screen(display.displayID)))
            }
        }
        shortcutErrors = hotKeys.replace(with: bindings)
    }

    private var screenObserver: NSObjectProtocol?
    private var windowCloseObserver: NSObjectProtocol?
    private var activationObserver: NSObjectProtocol?
    private var appActivationObserver: NSObjectProtocol?
    private var cursorFollowTask: Task<Void, Never>?
    private var hasStarted = false
    private let previewMode: Bool
    private var lastActiveDisplayID: CGDirectDisplayID?

    private static let shortcutsStorageKey = "mouseDance.screenShortcuts"
    private static let clearedDisplaysKey = "mouseDance.clearedDisplays"
    private static let toggleShortcutStorageKey = "mouseDance.toggleShortcut"
    private static let cursorFollowStorageKey = "mouseDance.cursorFollowsAppSwitch"
    /// 目标窗口可能仍在另一屏的另一个 Space 中，Space 过渡动画需数百毫秒；
    /// 按递增间隔重试（首个元素为立即尝试，无等待），总覆盖约 1 秒
    private static let cursorFollowRetryDelays: [Int] = [0, 80, 150, 250, 400]

    init(previewMode: Bool = false) {
        self.previewMode = previewMode
        self.screenShortcuts = Self.loadScreenShortcuts()
        self.clearedDisplays = Set(UserDefaults.standard.array(forKey: Self.clearedDisplaysKey) as? [CGDirectDisplayID] ?? [])
        self.toggleShortcut = Self.loadToggleShortcut()
        self.launchAtLoginEnabled = SMAppService.mainApp.status == .enabled
        self.cursorFollowsAppSwitch = UserDefaults.standard.bool(forKey: Self.cursorFollowStorageKey)
        // 清理已移除的窗口切换器功能残留的偏好设置
        UserDefaults.standard.removeObject(forKey: "mouseDance.switcher.enabled")

        if previewMode {
            displays = Self.previewDisplays
            totalScreenCount = displays.count
            statusMessage = "预览模式"
            hasMarkedScreens = true
            lastMarkedAt = Date()
        }
    }

    func binding(for displayID: CGDirectDisplayID) -> Binding<ShortcutKey?> {
        Binding(
            get: { self.screenShortcuts[displayID] },
            set: { shortcut in
                self.screenShortcuts[displayID] = shortcut
                if shortcut == nil {
                    self.clearedDisplays.insert(displayID)
                } else {
                    self.clearedDisplays.remove(displayID)
                }
                UserDefaults.standard.set(Array(self.clearedDisplays), forKey: Self.clearedDisplaysKey)
                self.saveScreenShortcuts()
                self.refreshHotKeys()
            }
        )
    }

    /// 开机自启动开关绑定
    var launchAtLoginBinding: Binding<Bool> {
        Binding(
            get: { self.launchAtLoginEnabled },
            set: { self.setLaunchAtLogin($0) }
        )
    }

    func refreshLaunchAtLoginState() {
        launchAtLoginEnabled = SMAppService.mainApp.status == .enabled
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        guard !previewMode else { return }
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            statusMessage = enabled
                ? "已开启开机自启动，登录后 MouseDance 将自动在菜单栏运行。"
                : "已关闭开机自启动。"
        } catch {
            statusMessage = (enabled ? "开启" : "关闭") + "开机自启动失败：\(error.localizedDescription)"
        }
        refreshLaunchAtLoginState()
    }

    func start() {
        guard !previewMode else { return }
        guard !hasStarted else { return }
        hasStarted = true

        refreshScreens(updateStatus: false)

        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor [self] in
                self.refreshScreens(updateStatus: false)
                self.statusMessage = "检测到显示器变化，可点击「重新标记屏幕」同步最新编号。"
            }
        }

        activationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshLaunchAtLoginState()
            }
        }

        // 监听系统级 App 切换（⌘Tab / 点程序坞 / activate()），用于指针跟随
        appActivationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            let activatedPID = app.processIdentifier
            let activatedName = app.localizedName
            MainActor.assumeIsolated {
                self?.handleActivatedApplication(processIdentifier: activatedPID, name: activatedName)
            }
        }

        windowCloseObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification,
            object: nil,
            queue: .main
        ) { _ in
            // 观察者以 .main 队列投递，闭包本身是 nonisolated @Sendable，
            // 需显式回到 MainActor 才能访问 AppKit 状态；用 assumeIsolated 保持原有同步时序
            MainActor.assumeIsolated {
                let normalWindows = NSApp.windows.filter { window in
                    window.styleMask.contains(.titled) && !(window is NSPanel)
                }
                if normalWindows.isEmpty {
                    AppDelegate.applyAccessoryPreference(true)
                }
            }
        }
    }

    func relabelScreens() {
        refreshScreens(updateStatus: false)
        guard !displays.isEmpty else {
            statusMessage = "当前没有可标记的活动显示器。"
            return
        }

        overlayManager.showLabels(for: displays, shortcuts: screenShortcuts)
        hasMarkedScreens = true
        lastMarkedAt = Date()

        statusMessage = "屏幕标记完成。"
    }

    func jumpToDisplay(_ display: DisplayShortcut) {
        let currentLocation = CGEvent(source: nil)?.location ?? .zero
        // currentLocation 是 CG 坐标（左上原点），displays.frame 是 AppKit 坐标，必须换算后再判定归属屏幕
        let sourceDisplay = GlobalDisplaySpace.display(containingCGPoint: currentLocation, in: displays)

        if sourceDisplay?.displayID == display.displayID {
            statusMessage = "鼠标已在当前屏幕：\(display.name)。"
            return
        }

        if let sourceDisplay {
            lastActiveDisplayID = sourceDisplay.displayID
        }

        let jumpResult = ScreenJumpService.jumpCursor(to: display, from: sourceDisplay, currentLocation: currentLocation)
        if jumpResult.error == .success {
            overlayManager.showCursorIndicator(on: display, at: jumpResult.targetPoint)
            statusMessage = "鼠标已跳转到屏幕：\(display.name)。"
        } else {
            statusMessage = "鼠标跳转失败，系统返回：\(jumpResult.error.rawValue)。"
        }
    }

    /// App 被激活时判断是否需要让指针跨屏跟随
    private func handleActivatedApplication(processIdentifier pid: pid_t, name: String?) {
        guard cursorFollowsAppSwitch, displays.count > 1 else { return }
        guard pid != ProcessInfo.processInfo.processIdentifier else { return }

        cursorFollowTask?.cancel()
        cursorFollowTask = Task { @MainActor [weak self] in
            await self?.followCursor(toActivatedProcess: pid, name: name)
        }
    }

    private func followCursor(toActivatedProcess pid: pid_t, name: String?) async {
        // 目标窗口可能仍在另一块屏幕的另一个 Space 上，Space 过渡动画需要数百毫秒，
        // 因此按递增间隔重试，覆盖整段过渡时间
        for (attempt, delay) in Self.cursorFollowRetryDelays.enumerated() {
            if attempt > 0 {
                try? await Task.sleep(for: .milliseconds(delay))
                if Task.isCancelled { return }
                // 用户已经切到别的 App，放弃本次跟随
                if NSWorkspace.shared.frontmostApplication?.processIdentifier != pid { return }
            }
            if followCursorOnce(toActivatedProcess: pid, name: name) { return }
        }
    }

    /// 返回 true 表示已得出结论（跳转成功、无需跳转或跳转失败），false 表示窗口尚未就绪需重试
    @discardableResult
    private func followCursorOnce(toActivatedProcess pid: pid_t, name: String?) -> Bool {
        guard let window = FrontmostWindowQuery.frontmostWindow(of: pid),
              let targetDisplay = GlobalDisplaySpace.display(containingCGRect: window.bounds, in: displays) else {
            return false
        }

        let currentLocation = CGEvent(source: nil)?.location ?? .zero
        guard let sourceDisplay = GlobalDisplaySpace.display(containingCGPoint: currentLocation, in: displays) else {
            return true
        }
        // 指针已经在目标 App 所在的屏幕上，无需跟随
        guard sourceDisplay.displayID != targetDisplay.displayID else {
            return true
        }

        lastActiveDisplayID = sourceDisplay.displayID

        let targetPoint = GlobalDisplaySpace.cursorTargetPoint(forCGRect: window.bounds, in: targetDisplay)
        let warpError = CGWarpMouseCursorPosition(targetPoint)
        guard warpError == .success else {
            statusMessage = "指针跟随失败，系统拒绝了跳转请求。"
            return true
        }

        overlayManager.showCursorIndicator(on: targetDisplay, at: targetPoint)
        let appName = name ?? "目标 App"
        statusMessage = "指针已跟随 \(appName) 跳转到屏幕：\(targetDisplay.name)。"
        return true
    }

    private func jumpToScreen(displayID: CGDirectDisplayID) {
        guard let target = displays.first(where: { $0.displayID == displayID }) else {
            return
        }
        jumpToDisplay(target)
    }

    private func toggleScreen() {
        let currentLocation = CGEvent(source: nil)?.location ?? .zero
        guard let source = GlobalDisplaySpace.display(containingCGPoint: currentLocation, in: displays) else { return }
        
        let currentDisplayID = source.displayID
        let targetDisplayID: CGDirectDisplayID
        
        if let lastID = lastActiveDisplayID, lastID != currentDisplayID, displays.contains(where: { $0.displayID == lastID }) {
            targetDisplayID = lastID
        } else {
            guard displays.count > 1 else { return }
            if let index = displays.firstIndex(where: { $0.displayID == currentDisplayID }) {
                let nextIndex = (index + 1) % displays.count
                targetDisplayID = displays[nextIndex].displayID
            } else {
                targetDisplayID = displays[0].displayID
            }
        }
        
        jumpToScreen(displayID: targetDisplayID)
    }

    private func refreshScreens(updateStatus: Bool) {
        let mainDisplayID = NSScreen.main?.mouseDanceDisplayID
        let allScreens = NSScreen.screens.sorted { lhs, rhs in
            if lhs.frame.minX != rhs.frame.minX {
                return lhs.frame.minX < rhs.frame.minX
            }
            if lhs.frame.minY != rhs.frame.minY {
                return lhs.frame.minY > rhs.frame.minY
            }
            return lhs.localizedName < rhs.localizedName
        }

        totalScreenCount = allScreens.count

        var newDisplays: [DisplayShortcut] = []
        var shortcuts = screenShortcuts
        for (index, screen) in allScreens.enumerated() {
            guard let displayID = screen.mouseDanceDisplayID else { continue }
            newDisplays.append(DisplayShortcut(
                number: index + 1,
                displayID: displayID,
                name: screen.localizedName,
                frame: screen.frame,
                visibleFrame: screen.visibleFrame,
                isPrimary: displayID == mainDisplayID,
                scaleFactor: screen.backingScaleFactor,
                isBuiltin: CGDisplayIsBuiltin(displayID) != 0
            ))

            if shortcuts[displayID] == nil, !clearedDisplays.contains(displayID) {
                shortcuts[displayID] = .defaultScreen(at: index)
            }
        }

        if shortcuts != screenShortcuts {
            screenShortcuts = shortcuts
            saveScreenShortcuts()
        }
        displays = newDisplays
        refreshHotKeys()

        if updateStatus {
            statusMessage = displays.isEmpty
                ? "当前没有活动显示器。"
                : "已刷新显示器列表，共识别到 \(totalScreenCount) 块屏幕。"
        }
    }

    private func saveScreenShortcuts() {
        guard let data = try? JSONEncoder().encode(screenShortcuts) else { return }
        UserDefaults.standard.set(data, forKey: Self.shortcutsStorageKey)
    }

    private func saveToggleShortcut() {
        // 显式清除时保存 JSON null，与从未配置过的默认值区分。
        guard let data = try? JSONEncoder().encode(toggleShortcut) else { return }
        UserDefaults.standard.set(data, forKey: Self.toggleShortcutStorageKey)
    }

    private static func loadScreenShortcuts() -> [CGDirectDisplayID: ShortcutKey] {
        guard let data = UserDefaults.standard.data(forKey: shortcutsStorageKey),
              let dict = try? JSONDecoder().decode([CGDirectDisplayID: ShortcutKey].self, from: data) else {
            return [:]
        }
        return dict.filter { $0.value.canRegister }
    }

    private static func loadToggleShortcut() -> ShortcutKey? {
        guard let data = UserDefaults.standard.data(forKey: toggleShortcutStorageKey) else {
            return .defaultToggle
        }
        do {
            guard let shortcut = try JSONDecoder().decode(ShortcutKey?.self, from: data) else { return nil }
            if let key = shortcut.specialShortcut { return .doubleTap(key) }
            return shortcut.canRegister ? shortcut : .defaultToggle
        } catch {
            return .defaultToggle
        }
    }

    private static let previewDisplays: [DisplayShortcut] = [
        DisplayShortcut(
            number: 1,
            displayID: 1,
            name: "内建视网膜显示屏",
            frame: CGRect(x: 0, y: 0, width: 2560, height: 1440),
            visibleFrame: CGRect(x: 0, y: 0, width: 2560, height: 1400),
            isPrimary: true,
            scaleFactor: 2,
            isBuiltin: true
        ),
        DisplayShortcut(
            number: 2,
            displayID: 2,
            name: "LG UltraFine",
            frame: CGRect(x: 2560, y: 0, width: 3840, height: 2160),
            visibleFrame: CGRect(x: 2560, y: 0, width: 3840, height: 2120),
            isPrimary: false,
            scaleFactor: 2,
            isBuiltin: false
        ),
    ]
}

extension NSScreen {
    var mouseDanceDisplayID: CGDirectDisplayID? {
        guard let screenNumber = deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
            return nil
        }
        return CGDirectDisplayID(screenNumber.uint32Value)
    }
}
