import AppKit
import SwiftUI

struct ShortcutKey: Codable, Hashable {
    var modifiers: ModifierMask
    var keyCode: UInt16
    var keyString: String
    var specialShortcut: DoubleTapKey? = nil

    static func doubleTap(_ key: DoubleTapKey) -> Self {
        let mask = ModifierMask(command: key == .command, option: key == .option,
                                control: key == .control, shift: key == .shift)
        return Self(modifiers: mask, keyCode: key.keyCode, keyString: mask.displayName, specialShortcut: key)
    }

    var displayName: String {
        if let specialShortcut { return "双击 \(specialShortcut.symbol)" }
        let mods = modifiers.displayName
        if mods.isEmpty {
            return keyString
        }
        return "\(mods) + \(keyString)"
    }
}

extension ModifierMask {
    var symbols: [String] {
        var parts: [String] = []
        if control { parts.append("⌃") }
        if option { parts.append("⌥") }
        if shift { parts.append("⇧") }
        if command { parts.append("⌘") }
        return parts
    }
}

extension ShortcutKey {
    var keySymbols: [String] {
        if let specialShortcut { return [specialShortcut.symbol, specialShortcut.symbol] }
        var parts = modifiers.symbols
        let mappedKey: String
        switch keyString.uppercased() {
        case "ENTER": mappedKey = "↩"
        case "SPACE": mappedKey = "␣"
        case "TAB": mappedKey = "⇥"
        case "`": mappedKey = "反引号"
        case "ESC": mappedKey = "⎋"
        case "DELETE", "BACKSPACE": mappedKey = "⌫"
        case "←": mappedKey = "←"
        case "→": mappedKey = "→"
        case "↑": mappedKey = "↑"
        case "↓": mappedKey = "↓"
        default: mappedKey = keyString.uppercased()
        }
        parts.append(mappedKey)
        return parts
    }
}

final class ShortcutEventView: NSView {
    var onShortcutChanged: ((ShortcutKey?) -> Void)?
    var onRecordingStateChanged: ((Bool) -> Void)?
    var onModifiersChanged: ((ModifierMask?) -> Void)?
    var allowsDoubleTap = false
    private var doubleTap = ModifierDoubleTap()
    private var isRecording = false

    // 只在用户点击后录制，防止窗口打开时自动获得焦点并暂停全部快捷键。
    override var acceptsFirstResponder: Bool { isRecording }

    override func mouseDown(with event: NSEvent) {
        guard let window, !isRecording else { return }
        doubleTap = ModifierDoubleTap()
        _ = doubleTap.update(event.modifierFlags, at: event.timestamp, interrupted: true)
        isRecording = true
        guard window.makeFirstResponder(self) else {
            isRecording = false
            return
        }
        NotificationCenter.default.addObserver(self, selector: #selector(windowLostFocus),
                                               name: NSWindow.didResignKeyNotification, object: window)
        onRecordingStateChanged?(true)
    }

    @objc private func windowLostFocus() {
        finishRecording()
    }

    private func finishRecording() {
        guard isRecording else { return }
        isRecording = false
        NotificationCenter.default.removeObserver(self, name: NSWindow.didResignKeyNotification, object: window)
        onModifiersChanged?(nil)
        onRecordingStateChanged?(false)
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow !== window { finishRecording() }
        super.viewWillMove(toWindow: newWindow)
    }

    override func resignFirstResponder() -> Bool {
        finishRecording()
        return true
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard isRecording, event.type == .keyDown else { return super.performKeyEquivalent(with: event) }
        keyDown(with: event)
        return true
    }

    override func keyDown(with event: NSEvent) {
        guard isRecording else {
            super.keyDown(with: event)
            return
        }
        _ = doubleTap.update(event.modifierFlags, at: event.timestamp, interrupted: true)
        switch event.keyCode {
        case 53: break // Esc 取消
        case 51: onShortcutChanged?(nil) // Delete 清除
        default:
            let shortcut = ShortcutKey(modifiers: modifierMask(from: event.modifierFlags),
                                       keyCode: event.keyCode, keyString: keyString(for: event))
            guard shortcut.canRegister else {
                NSSound.beep()
                return
            }
            onShortcutChanged?(shortcut)
        }
        finishRecording()
        window?.makeFirstResponder(nil)
    }

    override func flagsChanged(with event: NSEvent) {
        guard isRecording else { return }
        let mask = modifierMask(from: event.modifierFlags)
        onModifiersChanged?(mask.isEmpty ? nil : mask)
        guard allowsDoubleTap, let key = doubleTap.update(event.modifierFlags, at: event.timestamp) else { return }
        onShortcutChanged?(.doubleTap(key))
        finishRecording()
        window?.makeFirstResponder(nil)
    }

    private func keyString(for event: NSEvent) -> String {
        switch event.keyCode {
        case 36: return "Enter"
        case 49: return "Space"
        case 48: return "Tab"
        case 123: return "←"
        case 124: return "→"
        case 125: return "↓"
        case 126: return "↑"
        default:
            return event.charactersIgnoringModifiers?.uppercased() ?? ""
        }
    }

    private func modifierMask(from flags: NSEvent.ModifierFlags) -> ModifierMask {
        let normalizedFlags = flags.intersection(.deviceIndependentFlagsMask)
        return ModifierMask(
            command: normalizedFlags.contains(.command),
            option: normalizedFlags.contains(.option),
            control: normalizedFlags.contains(.control),
            shift: normalizedFlags.contains(.shift)
        )
    }
}

struct ShortcutEventRepresentable: NSViewRepresentable {
    @Binding var shortcut: ShortcutKey?
    @Binding var isRecording: Bool
    @Binding var currentModifiers: ModifierMask?
    let allowsDoubleTap: Bool

    @EnvironmentObject private var store: MouseDanceStore

    func makeNSView(context: Context) -> ShortcutEventView {
        ShortcutEventView()
    }

    func updateNSView(_ view: ShortcutEventView, context: Context) {
        view.allowsDoubleTap = allowsDoubleTap
        view.onShortcutChanged = { self.shortcut = $0 }
        view.onRecordingStateChanged = { recording in
            self.store.setRecording(recording)
            self.isRecording = recording
        }
        view.onModifiersChanged = { self.currentModifiers = $0 }
    }
}

struct KeyCapView: View {
    let text: String
    let isActive: Bool

    var body: some View {
        Text(text)
            .font(.system(size: 14, weight: .semibold, design: .rounded))
            .foregroundStyle(isActive ? Color.accentColor : .primary)
            .frame(minWidth: 26, minHeight: 26)
            .padding(.horizontal, 6)
            .background(.thickMaterial, in: .rect(cornerRadius: 6, style: .continuous))
            .background(
                Color.accentColor.opacity(isActive ? 0.2 : 0),
                in: .rect(cornerRadius: 6, style: .continuous)
            )
    }
}

struct ShortcutRecorderView: View {
    @Binding var shortcut: ShortcutKey?
    @Binding var isRecording: Bool

    var allowsDoubleTap = false
    @State private var currentModifiers: ModifierMask? = nil

    /// 录制时为玻璃着色 accent，交互态玻璃自带悬停反馈
    private var wellGlass: Glass {
        let base = Glass.regular.interactive()
        return isRecording ? base.tint(Color.accentColor.opacity(0.35)) : base
    }

    var body: some View {
        ZStack {
            // Invisible event handler covering the whole area
            ShortcutEventRepresentable(
                shortcut: $shortcut,
                isRecording: $isRecording,
                currentModifiers: $currentModifiers,
                allowsDoubleTap: allowsDoubleTap
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            // Visual overlay
            HStack(spacing: 4) {
                if isRecording {
                    if let mods = currentModifiers, !mods.isEmpty {
                        ForEach(Array(mods.symbols.enumerated()), id: \.offset) { _, symbol in
                            KeyCapView(text: symbol, isActive: true)
                                .transition(.scale.combined(with: .opacity))
                        }
                    }
                    Text(currentModifiers == nil ? (allowsDoubleTap ? "双击修饰键或按组合键" : "请按组合键") : "…")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(Color.accentColor)
                        .padding(.horizontal, 4)
                        .opacity(0.8)
                } else if let shortcut = shortcut {
                    ForEach(Array(shortcut.keySymbols.enumerated()), id: \.offset) { _, symbol in
                        KeyCapView(text: symbol, isActive: false)
                            .transition(.scale.combined(with: .opacity))
                    }
                } else {
                    Text("点击录制")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 4)
                }
            }
            .padding(6)
            .frame(maxWidth: .infinity, minHeight: 40, alignment: .center)
            .glassEffect(wellGlass, in: .rect(cornerRadius: 10, style: .continuous))
            .animation(.easeInOut(duration: 0.2), value: isRecording)
            .animation(.easeInOut(duration: 0.2), value: currentModifiers)
            .animation(.easeInOut(duration: 0.2), value: shortcut)
            .allowsHitTesting(false) // Let clicks pass through to ShortcutEventRepresentable
        }
    }
}
