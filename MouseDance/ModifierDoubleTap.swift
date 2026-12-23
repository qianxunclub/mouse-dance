import AppKit
import Carbon.HIToolbox

// 保留旧版 specialShortcut 的编码值，已有的双击设置无需重新录制。
enum DoubleTapKey: String, Codable, CaseIterable {
    case command = "doubleCommand"
    case option = "doubleOption"
    case control = "doubleControl"
    case shift = "doubleShift"

    var flag: NSEvent.ModifierFlags {
        switch self {
        case .command: .command
        case .option: .option
        case .control: .control
        case .shift: .shift
        }
    }

    var symbol: String {
        switch self {
        case .command: "⌘"
        case .option: "⌥"
        case .control: "⌃"
        case .shift: "⇧"
        }
    }

    var keyCode: UInt16 {
        switch self {
        case .command: UInt16(kVK_Command)
        case .option: UInt16(kVK_Option)
        case .control: UInt16(kVK_Control)
        case .shift: UInt16(kVK_Shift)
        }
    }
}

/// 录制和实际切换都要求两次独立的短按，第二次松开后才触发。
struct ModifierDoubleTap {
    private static let relevant: NSEvent.ModifierFlags = [.command, .option, .control, .shift, .function]
    private static let maxPress: TimeInterval = 0.25
    private static let maxGap: TimeInterval = 0.30
    private var previous: NSEvent.ModifierFlags = []
    private var press: (key: DoubleTapKey, time: TimeInterval)?
    private var firstTap: (key: DoubleTapKey, time: TimeInterval)?

    mutating func update(_ flags: NSEvent.ModifierFlags, at now: TimeInterval,
                         interrupted: Bool = false) -> DoubleTapKey? {
        let current = flags.intersection(Self.relevant)
        defer { previous = current }
        if interrupted {
            press = nil
            firstTap = nil
            return nil
        }
        guard previous != current else { return nil }

        if current.isEmpty {
            defer { press = nil }
            guard let press, now - press.time <= Self.maxPress else {
                firstTap = nil
                return nil
            }
            if let firstTap, firstTap.key == press.key, press.time - firstTap.time <= Self.maxGap {
                self.firstTap = nil
                return press.key
            }
            firstTap = (press.key, now)
        } else if previous.isEmpty, let key = DoubleTapKey.allCases.first(where: { $0.flag == current }) {
            press = (key, now)
        } else {
            // 两个修饰键交叠时，必须等全部松开才能重新开始。
            press = nil
            firstTap = nil
        }
        return nil
    }
}

/// 仅在用户选择双击时采样。按键计数只用于排除组合键，不读取其他按键的内容。
@MainActor
final class ModifierTapMonitor {
    private let readFlags: () -> NSEvent.ModifierFlags
    private var timer: Timer?
    private var detector = ModifierDoubleTap()
    private var activity: UInt32 = 0

    init(readFlags: @escaping () -> NSEvent.ModifierFlags = { NSEvent.modifierFlags }) {
        self.readFlags = readFlags
    }

    private static var inputCount: UInt32 {
        CGEventSource.counterForEventType(.combinedSessionState, eventType: .keyDown)
            &+ CGEventSource.counterForEventType(.combinedSessionState, eventType: .leftMouseDown)
            &+ CGEventSource.counterForEventType(.combinedSessionState, eventType: .rightMouseDown)
            &+ CGEventSource.counterForEventType(.combinedSessionState, eventType: .otherMouseDown)
    }

    func start(key: DoubleTapKey, onMatch: @escaping @MainActor () -> Void) {
        stop()
        activity = Self.inputCount
        // 开始监听时已经按住的修饰键不能算作一次点击。
        _ = detector.update(readFlags(), at: ProcessInfo.processInfo.systemUptime, interrupted: true)
        let timer = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let flags = self.readFlags()
                let count = Self.inputCount
                let interrupted = count != self.activity || NSEvent.pressedMouseButtons != 0
                self.activity = count
                if self.detector.update(flags, at: ProcessInfo.processInfo.systemUptime, interrupted: interrupted) == key {
                    onMatch()
                }
            }
        }
        self.timer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        detector = ModifierDoubleTap()
    }

    isolated deinit { stop() }
}
