import Carbon.HIToolbox
import CoreGraphics

extension ModifierMask {
    var carbonFlags: UInt32 {
        var flags: UInt32 = 0
        if command { flags |= UInt32(cmdKey) }
        if option { flags |= UInt32(optionKey) }
        if control { flags |= UInt32(controlKey) }
        if shift { flags |= UInt32(shiftKey) }
        return flags
    }
}

extension ShortcutKey {
    static let defaultToggle = ShortcutKey(
        modifiers: .recommended, keyCode: UInt16(kVK_ANSI_Grave), keyString: "`"
    )

    static func defaultScreen(at index: Int) -> ShortcutKey? {
        let digits = [kVK_ANSI_1, kVK_ANSI_2, kVK_ANSI_3, kVK_ANSI_4, kVK_ANSI_5,
                      kVK_ANSI_6, kVK_ANSI_7, kVK_ANSI_8, kVK_ANSI_9, kVK_ANSI_0]
        guard digits.indices.contains(index) else { return nil }
        return ShortcutKey(modifiers: .recommended, keyCode: UInt16(digits[index]), keyString: String((index + 1) % 10))
    }

    // 只有普通组合键交给 Carbon 注册。
    var canRegister: Bool {
        specialShortcut == nil && (modifiers.command || modifiers.control || modifiers.option)
            && !(54...63).contains(keyCode)
    }
}

/// 普通组合键由系统注册，双击修饰键独立识别。
@MainActor
final class GlobalHotKeys {
    enum Action: Equatable {
        case toggle
        case screen(CGDirectDisplayID)
    }

    private static let signature: OSType = 0x4D444E43 // MDNC
    private let modifierMonitor = ModifierTapMonitor()
    private var handler: EventHandlerRef?
    private var registrations: [UInt32: (ref: EventHotKeyRef, action: Action)] = [:]
    private var nextID: UInt32 = 0
    private let onPress: (Action) -> Void

    init(onPress: @escaping (Action) -> Void) {
        self.onPress = onPress
    }

    isolated deinit {
        unregisterAll()
        if let handler { RemoveEventHandler(handler) }
    }

    func unregisterAll() {
        modifierMonitor.stop()
        for entry in registrations.values { UnregisterEventHotKey(entry.ref) }
        registrations.removeAll()
    }

    private func installHandler() -> Bool {
        if handler != nil { return true }
        var type = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let result = InstallEventHandler(GetApplicationEventTarget(), { _, event, context in
            guard let event, let context else { return OSStatus(eventNotHandledErr) }
            var hotKey = EventHotKeyID()
            let result = GetEventParameter(event, EventParamName(kEventParamDirectObject),
                                           EventParamType(typeEventHotKeyID), nil,
                                           MemoryLayout<EventHotKeyID>.size, nil, &hotKey)
            guard result == noErr else { return result }
            // 应用事件目标在主事件循环中同步派发。
            let owner = Unmanaged<GlobalHotKeys>.fromOpaque(context).takeUnretainedValue()
            return MainActor.assumeIsolated {
                guard hotKey.signature == GlobalHotKeys.signature,
                      let entry = owner.registrations[hotKey.id] else { return OSStatus(eventNotHandledErr) }
                owner.onPress(entry.action)
                return noErr
            }
        }, 1, &type, Unmanaged.passUnretained(self).toOpaque(), &handler)
        return result == noErr
    }

    func replace(with bindings: [(ShortcutKey, Action)]) -> [String] {
        unregisterAll()
        guard !bindings.isEmpty else { return [] }

        var errors: [String] = []
        var used: [UInt16: Set<ModifierMask>] = [:]
        for (shortcut, action) in bindings {
            if action == .toggle, let key = shortcut.specialShortcut {
                modifierMonitor.start(key: key) { [weak self] in self?.onPress(.toggle) }
                continue
            }
            let name = shortcut.displayName
            guard shortcut.canRegister else {
                errors.append("\(name) 需要搭配 ⌘、⌥ 或 ⌃。")
                continue
            }
            guard used[shortcut.keyCode, default: []].insert(shortcut.modifiers).inserted else {
                errors.append("\(name) 重复，仅第一项生效。")
                continue
            }

            guard installHandler() else {
                errors.append("无法注册 \(name)，请重新启动 MouseDance。")
                continue
            }

            // 每次注册分配新 ID，避免队列中的旧事件被映射到另一块屏幕。
            nextID &+= 1
            let id = EventHotKeyID(signature: Self.signature, id: nextID)
            var ref: EventHotKeyRef?
            let result = RegisterEventHotKey(UInt32(shortcut.keyCode), shortcut.modifiers.carbonFlags,
                                             id, GetApplicationEventTarget(), 0, &ref)
            if result == noErr, let ref {
                registrations[id.id] = (ref, action)
            } else {
                errors.append("\(name) 无法注册（\(result)），请换一个组合键。")
            }
        }
        return errors
    }
}
